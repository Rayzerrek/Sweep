const std = @import("std");
const editor = @import("../editor/document.zig");
const fuzzy = @import("../workspace/fuzzy.zig");
const platform = @import("../windows/platform.zig").c;
const absolutePath = @import("../windows/platform.zig").absolutePath;
const LspHandle = if (@import("builtin").is_test) opaque {} else platform.SweepLsp;

const Document = editor.Document;
const PieceTable = editor.PieceTable;
const Allocator = std.mem.Allocator;
pub const Edit = editor.TextEdit;

const max_frame = 8 * 1024 * 1024; // Matches the native transport.
const max_sessions = 16;
const max_changes = 256;
const max_change_text = 256 * 1024;
const max_items = 64;
const max_examined_items = 4096;
const max_prefix = 512;
const max_extra_edits = 32;
const max_edit_text = 32 * 1024;
const max_retained_text = 512 * 1024;
const initialize_id = 1;
const shutdown_id = 2;

pub const ServerKind = enum(u32) {
    typescript,
    python,
    java,
    zig,
    cpp,

    pub fn label(self: ServerKind) []const u8 {
        return switch (self) {
            .typescript => "TypeScript / JavaScript",
            .python => "Python",
            .java => "Java",
            .zig => "Zig",
            .cpp => "C / C++",
        };
    }

    pub fn shortLabel(self: ServerKind) []const u8 {
        return switch (self) {
            .typescript => "ts-ls",
            .python => "python",
            .java => "jdtls",
            .zig => "zls",
            .cpp => "clangd",
        };
    }
};

const Language = struct { kind: ServerKind, id: []const u8 };

fn language(path: []const u8) ?Language {
    const ext = std.fs.path.extension(std.fs.path.basenameWindows(path));
    for ([_]struct { []const u8, ServerKind, []const u8 }{
        .{ ".ts", .typescript, "typescript" },
        .{ ".mts", .typescript, "typescript" },
        .{ ".cts", .typescript, "typescript" },
        .{ ".tsx", .typescript, "typescriptreact" },
        .{ ".js", .typescript, "javascript" },
        .{ ".mjs", .typescript, "javascript" },
        .{ ".cjs", .typescript, "javascript" },
        .{ ".jsx", .typescript, "javascriptreact" },
        .{ ".py", .python, "python" },
        .{ ".pyi", .python, "python" },
        .{ ".pyw", .python, "python" },
        .{ ".java", .java, "java" },
        .{ ".zig", .zig, "zig" },
        .{ ".zon", .zig, "zig" },
        .{ ".c", .cpp, "c" },
        .{ ".h", .cpp, "cpp" },
        .{ ".cpp", .cpp, "cpp" },
        .{ ".hpp", .cpp, "cpp" },
        .{ ".cc", .cpp, "cpp" },
        .{ ".cxx", .cpp, "cpp" },
        .{ ".hh", .cpp, "cpp" },
        .{ ".ipp", .cpp, "cpp" },
        .{ ".ixx", .cpp, "cpp" },
        .{ ".cppm", .cpp, "cpp" },
        .{ ".inl", .cpp, "cpp" },
    }) |entry| {
        if (std.ascii.eqlIgnoreCase(ext, entry[0])) return .{ .kind = entry[1], .id = entry[2] };
    }
    return null;
}

pub fn supports(path: []const u8) bool {
    return language(path) != null;
}

pub const Item = struct {
    kind: u8,
    label: []const u8,
    detail: []const u8 = "",
    edits: []Edit,
    primary: usize,
};

const Position = struct { line: usize, character: usize };
const Range = struct { start: Position, end: Position };
const ByteRange = struct { start: usize, end: usize };
const zero_position: Position = .{ .line = 0, .character = 0 };
const SyncKind = enum { none, full, incremental };

const Capabilities = struct {
    sync: SyncKind = .none,
    open_close: bool = false,
    save: bool = false,
    include_text: bool = false,
    completion: bool = false,
    triggers: std.ArrayList([]u8) = .empty,

    fn deinit(self: *Capabilities, gpa: Allocator) void {
        for (self.triggers.items) |text| gpa.free(text);
        self.triggers.deinit(gpa);
    }

    fn hasTrigger(self: *const Capabilities, text: []const u8) bool {
        for (self.triggers.items) |trigger| {
            if (std.mem.eql(u8, trigger, text)) return true;
        }
        return false;
    }
};

const Session = struct {
    kind: ServerKind,
    token: u32,
    handle: *LspHandle,
    root: []const u8,
    root_uri: []const u8,
    phase: enum { starting, ready, shutdown, exiting } = .starting,
    caps: Capabilities = .{},
    last_id: u31 = shutdown_id,

    fn deinit(self: *Session, gpa: Allocator) void {
        platform.sweep_lsp_stop(self.handle);
        self.caps.deinit(gpa);
        gpa.free(self.root);
        gpa.free(self.root_uri);
    }
};

const Change = struct { range: Range, offset: usize, len: usize };

const OpenDoc = struct {
    doc: *Document,
    token: u32,
    uri: []const u8,
    workspace: ?[]const u8,
    language_id: []const u8,
    gpa: Allocator,
    opened: bool = false,
    version: i32 = 1,
    synced_revision: u64 = 0,
    synced_end: Position = zero_position,
    changes: std.ArrayList(Change) = .empty,
    text: std.ArrayList(u8) = .empty,
    collapsed: bool = false,

    fn deinit(self: *OpenDoc) void {
        const gpa = self.gpa;
        if (self.doc.table.change_observer) |observer| {
            if (observer.context == @as(*anyopaque, @ptrCast(self))) self.doc.table.change_observer = null;
        }
        self.changes.deinit(gpa);
        self.text.deinit(gpa);
        if (self.workspace) |ws| gpa.free(ws);
        gpa.free(self.uri);
        gpa.destroy(self);
    }

    fn resetChanges(self: *OpenDoc) void {
        self.changes.clearRetainingCapacity();
        self.text.clearRetainingCapacity();
        self.collapsed = false;
    }

    fn beforeChange(context: *anyopaque, table: *const PieceTable, start: usize, end: usize, text: []const u8) void {
        const self: *OpenDoc = @ptrCast(@alignCast(context));
        if (self.collapsed) return;
        self.queueChange(table, start, end, text) catch {
            // Keep incremental protocol semantics: replace the last transmitted range at flush.
            self.resetChanges();
            self.collapsed = true;
        };
    }

    fn queueChange(self: *OpenDoc, table: *const PieceTable, start: usize, end: usize, text: []const u8) !void {
        if (self.changes.items.len >= max_changes or text.len > max_change_text - self.text.items.len or
            !std.unicode.utf8ValidateSlice(text)) return error.ChangeTooLarge;
        const first = positionAt(table, start) orelse return error.InvalidPosition;
        const last = if (start == end) first else positionAt(table, end) orelse return error.InvalidPosition;
        const offset = self.text.items.len;
        try self.text.appendSlice(self.gpa, text);
        try self.changes.append(self.gpa, .{ .range = .{ .start = first, .end = last }, .offset = offset, .len = text.len });
    }
};

const Context = struct {
    doc: *const Document,
    token: u32,
    revision: u64,
    caret: usize,

    fn matches(self: Context, doc: *const Document) bool {
        if (self.doc != doc or doc.table.revision != self.revision or doc.cursors.items.items.len != 1) return false;
        const selection = doc.cursors.primarySelection();
        return selection.isEmpty() and selection.head == self.caret;
    }
};

const Pending = struct {
    context: Context,
    id: ?u31 = null,
    trigger: ?u8 = null,
    explicit: bool,
};

pub const Status = struct {
    phase: enum { starting, ready },
    name_buf: [24]u8 = undefined,
    name_len: usize = 0,

    pub fn name(self: *const Status) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

const kind_count = @typeInfo(ServerKind).@"enum".field_names.len;

pub const Manager = struct {
    items: std.ArrayList(Item) = .empty,
    selected: usize = 0,
    item_storage: ?std.heap.ArenaAllocator = null,
    display_context: ?Context = null,
    pending: ?Pending = null,
    failure: ?ServerKind = null,
    failure_text: [192]u8 = undefined,
    failure_text_len: usize = 0,
    blocked_roots: [kind_count]?[]u8 = @splat(null),
    workspace_tools: bool = true,
    search_paths: [4096]u8 = undefined,
    search_paths_len: usize = 0,
    sessions: std.ArrayList(Session) = .empty,
    docs: std.ArrayList(*OpenDoc) = .empty,
    token: u32 = 0,
    outbound: std.ArrayList(u8) = .empty,

    pub fn setSearchPaths(self: *Manager, paths: []const u8) void {
        const len = @min(paths.len, self.search_paths.len);
        if (len > 0) @memcpy(self.search_paths[0..len], paths[0..len]);
        self.search_paths_len = len;
    }

    pub fn statusFor(self: *const Manager, doc: *const Document) ?Status {
        const opened = self.findDocConst(doc) orelse return null;
        const session = self.findSessionConst(opened.token) orelse return null;
        const phase: @FieldType(Status, "phase") = switch (session.phase) {
            .starting => .starting,
            .ready => .ready,
            else => return null,
        };
        var out: Status = .{ .phase = phase };
        const n = platform.sweep_lsp_server_name(session.handle, &out.name_buf, out.name_buf.len);
        if (n > 0) {
            out.name_len = @min(n, out.name_buf.len);
        } else {
            const fallback = session.kind.shortLabel();
            const flen = @min(fallback.len, out.name_buf.len);
            @memcpy(out.name_buf[0..flen], fallback[0..flen]);
            out.name_len = flen;
        }
        return out;
    }

    pub fn restartAll(self: *Manager, gpa: Allocator) void {
        self.clear(gpa);
        for (&self.blocked_roots) |*slot| {
            if (slot.*) |path| gpa.free(path);
            slot.* = null;
        }
        while (self.docs.items.len > 0) {
            const opened = self.docs.pop().?;
            opened.deinit();
        }
        for (self.sessions.items) |*session| session.deinit(gpa);
        self.sessions.clearRetainingCapacity();
    }

    pub fn deinit(self: *Manager, gpa: Allocator) void {
        self.clear(gpa);
        for (self.docs.items) |doc| doc.deinit();
        self.docs.deinit(gpa);
        for (self.sessions.items) |*session| session.deinit(gpa);
        self.sessions.deinit(gpa);
        for (self.blocked_roots) |root| if (root) |path| gpa.free(path);
        self.items.deinit(gpa);
        self.outbound.deinit(gpa);
        self.* = .{};
    }

    pub fn visible(self: *const Manager, doc: *const Document) bool {
        const context = self.display_context orelse return false;
        return self.items.items.len != 0 and context.matches(doc);
    }

    pub fn takeFailure(self: *Manager) ?ServerKind {
        defer self.failure_text_len = 0;
        const failure = self.failure;
        self.failure = null;
        return failure;
    }

    pub fn failureMessage(self: *const Manager) []const u8 {
        return self.failure_text[0..self.failure_text_len];
    }

    fn hide(self: *Manager) void {
        self.display_context = null;
        self.selected = 0;
        self.items.clearRetainingCapacity();
        if (self.item_storage) |*storage| storage.deinit();
        self.item_storage = null;
    }

    pub fn cancelPending(self: *Manager, gpa: Allocator) void {
        if (self.pending) |pending| {
            self.pending = null;
            if (pending.id) |id| {
                if (self.findSession(pending.context.token)) |session| {
                    self.notify(gpa, session.handle, "$/cancelRequest", .{ .id = id }) catch {};
                }
            }
        }
    }

    pub fn clear(self: *Manager, gpa: Allocator) void {
        self.cancelPending(gpa);
        self.hide();
    }

    pub fn retargetToCaret(self: *Manager, doc: *const Document) bool {
        const context = self.display_context orelse return false;
        if (context.doc != doc or doc.cursors.items.items.len != 1 or self.items.items.len == 0) {
            self.hide();
            return false;
        }
        const selection = doc.cursors.primarySelection();
        if (!selection.isEmpty()) {
            self.hide();
            return false;
        }
        const caret = selection.head;
        if (caret > 0 and caret >= context.caret) {
            if (doc.table.byteAt(caret - 1)) |b| {
                if (!wordByte(b)) {
                    self.hide();
                    return false;
                }
            }
        }
        const caret_line = doc.table.offsetToLineCol(caret).line;
        var kept: usize = 0;
        var scores: [max_items]struct { tier: u8, score: i32 } = undefined;
        var prefix_buf: [max_prefix]u8 = undefined;
        for (self.items.items) |item| {
            if (item.primary >= item.edits.len) continue;
            var mutable_item = item;
            const pe = &mutable_item.edits[mutable_item.primary];
            if (caret < pe.start or caret - pe.start > max_prefix) continue;
            if (doc.table.offsetToLineCol(pe.start).line != caret_line) continue;
            const plen = caret - pe.start;
            if (plen > 0) {
                _ = doc.table.copyRange(pe.start, caret, prefix_buf[0..plen]);
                var valid_word = true;
                for (prefix_buf[0..plen]) |b| {
                    if (!wordByte(b)) {
                        valid_word = false;
                        break;
                    }
                }
                if (!valid_word) continue;
                const sc = fuzzy.matchScore(prefix_buf[0..plen], item.label) orelse continue;
                if (plen >= 2 and sc < 0) continue;
                const tier: u8 = if (std.mem.startsWith(u8, item.label, prefix_buf[0..plen]))
                    0
                else if (item.label.len >= plen and std.ascii.eqlIgnoreCase(item.label[0..plen], prefix_buf[0..plen]))
                    1
                else
                    2;
                scores[kept] = .{ .tier = tier, .score = sc };
            } else {
                scores[kept] = .{ .tier = 0, .score = 0 };
            }
            pe.end = caret;
            self.items.items[kept] = mutable_item;
            kept += 1;
        }
        self.items.items.len = kept;
        if (kept == 0) {
            self.hide();
            return false;
        }
        // Stable insertion sort on at most 64 surviving items.
        for (1..kept) |i| {
            const cur_item = self.items.items[i];
            const cur_sc = scores[i];
            var j = i;
            while (j > 0) {
                const prev_sc = scores[j - 1];
                const better = (cur_sc.tier < prev_sc.tier) or
                    (cur_sc.tier == prev_sc.tier and cur_sc.score > prev_sc.score);
                if (!better) break;
                self.items.items[j] = self.items.items[j - 1];
                scores[j] = scores[j - 1];
                j -= 1;
            }
            self.items.items[j] = cur_item;
            scores[j] = cur_sc;
        }
        self.selected = 0;
        self.display_context = .{
            .doc = doc,
            .token = context.token,
            .revision = doc.table.revision,
            .caret = caret,
        };
        return true;
    }

    pub fn forget(self: *Manager, gpa: Allocator, doc: *Document) void {
        if (self.pending != null and self.pending.?.context.doc == doc) self.clear(gpa);
        if (self.display_context != null and self.display_context.?.doc == doc) self.hide();
        for (self.docs.items, 0..) |opened, index| {
            if (opened.doc != doc) continue;
            _ = self.docs.swapRemove(index);
            const token = opened.token;
            if (self.findSession(token)) |session| {
                if (opened.opened and session.caps.open_close) {
                    self.notify(gpa, session.handle, "textDocument/didClose", .{ .textDocument = .{ .uri = opened.uri } }) catch {};
                }
            }
            opened.deinit();
            for (self.docs.items) |other| {
                if (other.token == token) return;
            }
            self.retire(gpa, token);
            return;
        }
    }

    pub fn saved(self: *Manager, gpa: Allocator, doc: *Document) void {
        const opened = self.findDoc(doc) orelse return;
        if (!opened.opened) return;
        const session = self.findSession(opened.token) orelse return;
        self.flush(gpa, session, opened) catch return;
        if (!session.caps.save) return;
        self.notify(gpa, session.handle, "textDocument/didSave", .{
            .textDocument = .{ .uri = opened.uri },
            .text = if (session.caps.include_text) DocText{ .table = &doc.table } else null,
        }) catch {};
    }

    pub fn activate(self: *Manager, gpa: Allocator, doc: *Document, workspace: ?[]const u8) void {
        const path = doc.path orelse return;
        const lang = language(path) orelse return;
        const opened = self.ensureDoc(gpa, doc, path, workspace, lang, false) catch return;
        const session = self.findSession(opened.token) orelse return;
        if (session.phase == .ready) self.open(gpa, session, opened) catch {};
    }

    pub fn request(self: *Manager, gpa: Allocator, doc: *Document, workspace: ?[]const u8, trigger: ?[]const u8) !void {
        try self.beginRequest(gpa, doc, workspace, trigger, false);
    }

    pub fn requestExplicit(self: *Manager, gpa: Allocator, doc: *Document, workspace: ?[]const u8) !void {
        try self.beginRequest(gpa, doc, workspace, null, true);
    }

    fn beginRequest(self: *Manager, gpa: Allocator, doc: *Document, workspace: ?[]const u8, trigger: ?[]const u8, explicit: bool) !void {
        self.cancelPending(gpa);
        if (explicit) self.hide();
        const path = doc.path orelse return;
        const lang = language(path) orelse return;
        const selection = doc.cursors.primarySelection();
        if (doc.cursors.items.items.len != 1 or !selection.isEmpty()) return;
        if (explicit) self.failure = null;
        errdefer {
            self.pending = null;
            if (explicit) self.failure = lang.kind;
        }
        const opened = try self.ensureDoc(gpa, doc, path, workspace, lang, explicit);
        const session = self.findSession(opened.token).?;
        self.pending = .{
            .context = .{ .doc = doc, .token = opened.token, .revision = doc.table.revision, .caret = selection.head },
            .trigger = if (trigger) |text| if (text.len == 1) text[0] else null else null,
            .explicit = explicit,
        };
        if (session.phase == .ready) try self.submit(gpa, session, opened);
    }

    pub fn receive(self: *Manager, gpa: Allocator, token: u32, bytes: ?[]const u8, active_doc: ?*Document) bool {
        const session = self.findSession(token) orelse return false;
        const message = bytes orelse return self.lose(gpa, token, active_doc);
        if (message.len > max_frame) return false;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const tmp = scratch.allocator();
        const envelope = readEnvelope(tmp, message) catch return false;
        if (envelope.method) |method| {
            if (envelope.id) |id| self.answer(gpa, tmp, session, method, id, envelope.params) catch {};
            return false;
        }
        const id = jsonUInt(envelope.id orelse return false) orelse return false;
        switch (session.phase) {
            .starting => {
                if (id != initialize_id) return false;
                const result = envelope.result orelse {
                    const active = if (active_doc) |doc| self.findDoc(doc) else null;
                    if (active != null and active.?.token == token) {
                        if (envelope.failure) |raw| self.recordInitializeError(tmp, session.kind, raw);
                    }
                    return self.lose(gpa, token, active_doc);
                };
                session.caps = parseCapabilities(gpa, tmp, result) catch return self.lose(gpa, token, active_doc);
                self.notify(gpa, session.handle, "initialized", struct {}{}) catch return self.lose(gpa, token, active_doc);
                session.phase = .ready;
                const blocked = &self.blocked_roots[@backingInt(session.kind)];
                if (blocked.*) |root| {
                    if (sameRoot(root, session.root)) {
                        gpa.free(root);
                        blocked.* = null;
                    }
                }
                if (active_doc) |doc| {
                    if (self.findDoc(doc)) |opened| {
                        if (opened.token == token) self.open(gpa, session, opened) catch {};
                    }
                }
                const pending = self.pending orelse return false;
                if (pending.context.token != token) return false;
                const doc = active_doc orelse {
                    self.pending = null;
                    return false;
                };
                if (!pending.context.matches(doc)) {
                    self.pending = null;
                    return false;
                }
                const opened = self.findDoc(doc) orelse return false;
                self.submit(gpa, session, opened) catch {
                    self.pending = null;
                    if (pending.explicit) self.failure = session.kind;
                    return pending.explicit;
                };
                return false;
            },
            .ready => {
                const pending = self.pending orelse return false;
                if (pending.context.token != token or id != (pending.id orelse return false)) return false;
                self.pending = null;
                const doc = active_doc orelse return false;
                if (!pending.context.matches(doc)) return false;
                const had_items = self.items.items.len != 0;
                const result = envelope.result orelse {
                    self.hide();
                    if (pending.explicit) self.failure = session.kind;
                    return pending.explicit or had_items;
                };
                self.show(gpa, tmp, result, doc, pending.context) catch {
                    self.hide();
                    if (pending.explicit) self.failure = session.kind;
                    return pending.explicit or had_items;
                };
                return self.items.items.len != 0 or had_items;
            },
            .shutdown => {
                if (id != shutdown_id) return false;
                self.send(gpa, session.handle, .{ .jsonrpc = "2.0", .method = "exit" }) catch {
                    self.removeSession(gpa, token);
                    return false;
                };
                session.phase = .exiting;
                return false;
            },
            .exiting => return false,
        }
    }

    fn recordInitializeError(self: *Manager, tmp: Allocator, kind: ServerKind, raw: []const u8) void {
        const details = objectFields(tmp, raw, struct { message: ?[]const u8 = null }) catch return;
        const message = optionalString(tmp, details.message, 4096) orelse return;
        if (message.len == 0) return;
        var len: usize = @min(message.len, self.failure_text.len);
        len = std.mem.indexOfAny(u8, message[0..len], "\x00\r\n") orelse len;
        while (len != 0 and len < message.len and isContinuation(message[len])) len -= 1;
        @memcpy(self.failure_text[0..len], message[0..len]);
        self.failure_text_len = len;
        self.failure = kind;
    }

    fn findDoc(self: *Manager, doc: *const Document) ?*OpenDoc {
        for (self.docs.items) |opened| {
            if (opened.doc == doc) return opened;
        }
        return null;
    }

    fn findDocConst(self: *const Manager, doc: *const Document) ?*const OpenDoc {
        for (self.docs.items) |opened| {
            if (opened.doc == doc) return opened;
        }
        return null;
    }

    fn findSession(self: *Manager, token: u32) ?*Session {
        for (self.sessions.items) |*session| {
            if (session.token == token) return session;
        }
        return null;
    }

    fn findSessionConst(self: *const Manager, token: u32) ?*const Session {
        for (self.sessions.items) |*session| {
            if (session.token == token) return session;
        }
        return null;
    }

    fn ensureDoc(self: *Manager, gpa: Allocator, doc: *Document, path: []const u8, workspace: ?[]const u8, lang: Language, explicit: bool) !*OpenDoc {
        if (self.findDoc(doc)) |opened| {
            if (sameWorkspace(opened.workspace, workspace)) return opened;
            self.forget(gpa, doc);
        }
        const absolute = try absolutePath(gpa, path);
        defer gpa.free(absolute);
        const workspace_path = if (workspace) |ws| try absolutePath(gpa, ws) else null;
        defer if (workspace_path) |ws| gpa.free(ws);
        const base_dir = std.fs.path.dirnameWindows(absolute) orelse return error.InvalidPath;
        const ceiling: ?[]const u8 = if (workspace_path) |ws|
            if (containsPath(ws, absolute)) ws else null
        else
            null;
        const root = findProjectRoot(base_dir, ceiling, lang.kind);
        const uri = try fileUri(gpa, absolute);
        errdefer gpa.free(uri);
        const workspace_copy = if (workspace) |ws| try gpa.dupe(u8, ws) else null;
        errdefer if (workspace_copy) |ws| gpa.free(ws);
        const opened = try gpa.create(OpenDoc);
        errdefer gpa.destroy(opened);
        try self.docs.ensureUnusedCapacity(gpa, 1);
        const token = try self.ensureSession(gpa, lang.kind, root, explicit);
        opened.* = .{ .doc = doc, .token = token, .uri = uri, .workspace = workspace_copy, .language_id = lang.id, .gpa = gpa };
        self.docs.appendAssumeCapacity(opened);
        return opened;
    }

    fn ensureSession(self: *Manager, gpa: Allocator, kind: ServerKind, root: []const u8, explicit: bool) !u32 {
        for (self.sessions.items) |session| {
            if (session.kind == kind and (session.phase == .starting or session.phase == .ready) and sameRoot(session.root, root))
                return session.token;
        }
        if (!explicit) {
            if (self.blocked_roots[@backingInt(kind)]) |blocked| {
                if (sameRoot(blocked, root)) return error.LanguageServerUnavailable;
            }
        }
        if (self.sessions.items.len >= max_sessions) {
            for (self.sessions.items, 0..) |session, index| {
                if (session.phase == .shutdown or session.phase == .exiting) {
                    var retired = self.sessions.swapRemove(index);
                    retired.deinit(gpa);
                    break;
                }
            }
            if (self.sessions.items.len >= max_sessions) return error.TooManyLanguageServers;
        }
        try self.sessions.ensureUnusedCapacity(gpa, 1);
        const owned_root = try gpa.dupe(u8, root);
        errdefer gpa.free(owned_root);
        const root_uri = try fileUri(gpa, root);
        errdefer gpa.free(root_uri);
        self.token +%= 1;
        if (self.token == 0) self.token = 1;
        const token = self.token;
        const search_ptr: [*c]const u8 = if (self.search_paths_len > 0) &self.search_paths else null;
        const handle = platform.sweep_lsp_start(@backingInt(kind), token, root.ptr, root.len, self.workspace_tools, search_ptr, self.search_paths_len) orelse return error.LanguageServerStartFailed;
        errdefer platform.sweep_lsp_stop(handle);
        const TsOptions = struct { disableAutomaticTypingAcquisition: bool = true };
        try self.send(gpa, handle, .{
            .jsonrpc = "2.0",
            .id = initialize_id,
            .method = "initialize",
            .params = .{
                .processId = ExplicitNull{},
                .clientInfo = .{ .name = "Sweep" },
                .rootUri = root_uri,
                .initializationOptions = @as(?TsOptions, if (kind == .typescript) .{} else null),
                .workspaceFolders = &.{.{ .uri = root_uri, .name = folderName(root) }},
                .capabilities = .{
                    .general = .{ .positionEncodings = &.{"utf-16"} },
                    .workspace = .{ .workspaceFolders = true, .configuration = true },
                    .textDocument = .{
                        .synchronization = .{ .didSave = true },
                        .completion = .{ .completionItem = .{ .snippetSupport = false, .insertReplaceSupport = true } },
                    },
                },
            },
        });
        self.sessions.appendAssumeCapacity(.{ .kind = kind, .token = token, .handle = handle, .root = owned_root, .root_uri = root_uri });
        return token;
    }

    fn retire(self: *Manager, gpa: Allocator, token: u32) void {
        const session = self.findSession(token) orelse return;
        if (session.phase != .ready) {
            self.removeSession(gpa, token);
            return;
        }
        self.send(gpa, session.handle, .{ .jsonrpc = "2.0", .id = shutdown_id, .method = "shutdown" }) catch {
            self.removeSession(gpa, token);
            return;
        };
        session.phase = .shutdown;
    }

    fn removeSession(self: *Manager, gpa: Allocator, token: u32) void {
        for (self.sessions.items, 0..) |session, i| {
            if (session.token != token) continue;
            var removed = self.sessions.swapRemove(i);
            removed.deinit(gpa);
            return;
        }
    }

    fn lose(self: *Manager, gpa: Allocator, token: u32, active_doc: ?*Document) bool {
        const session = self.findSession(token).?;
        if (session.phase == .starting) {
            if (gpa.dupe(u8, session.root)) |path| {
                const blocked = &self.blocked_roots[@backingInt(session.kind)];
                if (blocked.*) |previous| gpa.free(previous);
                blocked.* = path;
            } else |_| {}
        }
        var repaint = false;
        if (self.pending) |pending| {
            if (pending.context.token == token) {
                self.pending = null;
                if (pending.explicit and active_doc != null and pending.context.matches(active_doc.?)) {
                    self.failure = session.kind;
                    repaint = true;
                }
            }
        }
        if (self.display_context) |context| {
            if (context.token == token) {
                self.hide();
                repaint = true;
            }
        }
        var index = self.docs.items.len;
        while (index != 0) {
            index -= 1;
            if (self.docs.items[index].token == token) self.docs.swapRemove(index).deinit();
        }
        self.removeSession(gpa, token);
        return repaint;
    }

    fn submit(self: *Manager, gpa: Allocator, session: *Session, opened: *OpenDoc) !void {
        if (!session.caps.completion) return error.CompletionUnsupported;
        const pending = &self.pending.?;
        if (!pending.explicit) {
            if (pending.trigger) |ch| {
                const trigger_slice: []const u8 = &.{ch};
                if (!session.caps.hasTrigger(trigger_slice)) {
                    self.pending = null;
                    return;
                }
                if (ch == '>') {
                    const ok_arrow = pending.context.caret >= 2 and opened.doc.table.byteAt(pending.context.caret - 2) == '-';
                    if (!ok_arrow) {
                        self.pending = null;
                        return;
                    }
                }
            }
        }
        const position = positionAt(&opened.doc.table, pending.context.caret) orelse return error.InvalidPosition;
        try self.open(gpa, session, opened);
        try self.flush(gpa, session, opened);
        const trigger_text: []const u8 = if (pending.trigger) |byte| &.{byte} else "";
        const trigger = trigger_text.len != 0 and session.caps.hasTrigger(trigger_text);
        session.last_id = if (session.last_id == std.math.maxInt(u31)) shutdown_id + 1 else session.last_id + 1;
        try self.send(gpa, session.handle, .{
            .jsonrpc = "2.0",
            .id = session.last_id,
            .method = "textDocument/completion",
            .params = .{
                .textDocument = .{ .uri = opened.uri },
                .position = position,
                .context = .{ .triggerKind = @as(u8, if (trigger) 2 else 1), .triggerCharacter = if (trigger) trigger_text else null },
            },
        });
        pending.id = session.last_id;
    }

    fn open(self: *Manager, gpa: Allocator, session: *Session, opened: *OpenDoc) !void {
        if (opened.opened) return;
        const doc = opened.doc;
        const end = if (session.caps.sync == .incremental)
            positionAt(&doc.table, doc.table.totalBytes()) orelse return error.InvalidPosition
        else
            zero_position;
        if (session.caps.open_close) {
            try self.notify(gpa, session.handle, "textDocument/didOpen", .{
                .textDocument = .{ .uri = opened.uri, .languageId = opened.language_id, .version = opened.version, .text = DocText{ .table = &doc.table } },
            });
        } else if (doc.isDirty() and session.caps.sync != .none) {
            // Without didOpen, the server starts from disk. Seed it before using incremental ranges.
            try self.notify(gpa, session.handle, "textDocument/didChange", .{
                .textDocument = .{ .uri = opened.uri, .version = opened.version },
                .contentChanges = &.{.{ .text = DocText{ .table = &doc.table } }},
            });
        }
        if (session.caps.sync == .incremental) {
            doc.table.change_observer = .{ .context = opened, .before = OpenDoc.beforeChange };
        }
        opened.opened = true;
        opened.synced_revision = doc.table.revision;
        opened.synced_end = end;
    }

    fn flush(self: *Manager, gpa: Allocator, session: *Session, opened: *OpenDoc) !void {
        const table = &opened.doc.table;
        if (session.caps.sync == .none or opened.synced_revision == table.revision) return;
        const id = .{ .uri = opened.uri, .version = opened.version +| 1 };
        if (session.caps.sync == .full) {
            try self.notify(gpa, session.handle, "textDocument/didChange", .{
                .textDocument = id,
                .contentChanges = &.{.{ .text = DocText{ .table = table } }},
            });
        } else {
            const end = positionAt(table, table.totalBytes()) orelse return error.InvalidPosition;
            if (opened.collapsed or opened.changes.items.len == 0) {
                try self.notify(gpa, session.handle, "textDocument/didChange", .{
                    .textDocument = id,
                    .contentChanges = &.{.{ .range = Range{ .start = zero_position, .end = opened.synced_end }, .text = DocText{ .table = table } }},
                });
            } else {
                try self.notify(gpa, session.handle, "textDocument/didChange", .{
                    .textDocument = id,
                    .contentChanges = ContentChanges{ .opened = opened },
                });
            }
            opened.synced_end = end;
            opened.resetChanges();
        }
        opened.version = id.version;
        opened.synced_revision = table.revision;
    }

    fn answer(self: *Manager, gpa: Allocator, tmp: Allocator, session: *Session, method: []const u8, id: []const u8, params: ?[]const u8) !void {
        const reply_id: Raw = .{ .bytes = id };
        if (std.mem.eql(u8, method, "workspace/workspaceFolders")) {
            try self.send(gpa, session.handle, .{ .jsonrpc = "2.0", .id = reply_id, .result = &.{.{ .uri = session.root_uri, .name = folderName(session.root) }} });
        } else if (std.mem.eql(u8, method, "workspace/configuration")) {
            const fields = try objectFields(tmp, params orelse return, struct { items: ?[]const u8 = null });
            const count = try arraySize(tmp, fields.items orelse return, 256);
            try self.send(gpa, session.handle, .{ .jsonrpc = "2.0", .id = reply_id, .result = NullArray{ .len = count } });
        } else if (std.mem.eql(u8, method, "window/workDoneProgress/create") or std.mem.eql(u8, method, "window/showMessageRequest")) {
            try self.send(gpa, session.handle, .{ .jsonrpc = "2.0", .id = reply_id, .result = ExplicitNull{} });
        } else {
            try self.send(gpa, session.handle, .{ .jsonrpc = "2.0", .id = reply_id, .@"error" = .{ .code = -32601, .message = "Method not supported" } });
        }
    }

    fn notify(self: *Manager, gpa: Allocator, handle: *LspHandle, method: []const u8, params: anytype) !void {
        try self.send(gpa, handle, .{ .jsonrpc = "2.0", .method = method, .params = params });
    }

    fn send(self: *Manager, gpa: Allocator, handle: *LspHandle, value: anytype) !void {
        self.outbound.clearRetainingCapacity();
        var out = std.Io.Writer.Allocating.fromArrayList(gpa, &self.outbound);
        defer {
            self.outbound = out.toArrayList();
            if (self.outbound.capacity > max_change_text) {
                self.outbound.deinit(gpa);
                self.outbound = .empty;
            }
        }
        try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer);
        const bytes = out.written();
        if (bytes.len > max_frame) return error.LanguageServerMessageTooLarge;
        if (!platform.sweep_lsp_send(handle, bytes.ptr, bytes.len)) return error.LanguageServerSendFailed;
    }

    fn show(self: *Manager, gpa: Allocator, tmp: Allocator, result: []const u8, doc: *const Document, context: Context) !void {
        var parsed: Ranked = .{};
        try bestCompletions(tmp, result, &doc.table, context.caret, &parsed);
        self.hide();
        if (parsed.len == 0) return;
        self.item_storage = .init(gpa);
        const owned = if (self.item_storage) |*storage| storage.allocator() else unreachable;
        try self.items.ensureUnusedCapacity(gpa, parsed.len);
        var text_bytes: usize = 0;
        for (parsed.order[0..parsed.len]) |slot| {
            const candidate = &parsed.items[slot];
            var needed = candidate.label.len + candidate.detail.len;
            for (candidate.edits[0..candidate.edit_count]) |edit| needed += edit.text.len;
            if (needed > max_retained_text - text_bytes) continue;
            const edits = try owned.dupe(Edit, candidate.edits[0..candidate.edit_count]);
            for (edits) |*edit| edit.text = try owned.dupe(u8, edit.text);
            self.items.appendAssumeCapacity(.{
                .kind = candidate.kind,
                .label = try owned.dupe(u8, candidate.label),
                .detail = if (candidate.detail.len != 0) try owned.dupe(u8, candidate.detail) else "",
                .edits = edits,
                .primary = candidate.primary,
            });
            text_bytes += needed;
        }
        self.display_context = context;
    }
};

const ExplicitNull = struct {
    pub fn jsonStringify(_: ExplicitNull, out: *std.json.Stringify) !void {
        try out.write(null);
    }
};

const NullArray = struct {
    len: usize,

    pub fn jsonStringify(self: NullArray, out: *std.json.Stringify) !void {
        try out.beginArray();
        for (0..self.len) |_| try out.write(null);
        try out.endArray();
    }
};

const Raw = struct {
    bytes: []const u8,

    pub fn jsonStringify(self: Raw, out: *std.json.Stringify) !void {
        try out.beginWriteRaw();
        try out.writer.writeAll(self.bytes);
        out.endWriteRaw();
    }
};

const ContentChanges = struct {
    opened: *const OpenDoc,

    pub fn jsonStringify(self: ContentChanges, out: *std.json.Stringify) !void {
        try out.beginArray();
        for (self.opened.changes.items) |change| {
            try out.write(.{ .range = change.range, .text = self.opened.text.items[change.offset..][0..change.len] });
        }
        try out.endArray();
    }
};

const DocText = struct {
    table: *const PieceTable,

    pub fn jsonStringify(self: DocText, out: *std.json.Stringify) !void {
        if (self.table.totalBytes() > max_frame) return error.WriteFailed;
        try out.beginWriteRaw();
        try out.writer.writeByte('"');
        var border: [4]u8 = undefined;
        var border_len: usize = 0;
        var border_need: usize = 0;
        for (self.table.pieces.items) |piece| {
            var bytes = pieceBytes(self.table, piece);
            if (border_len != 0) {
                const count = @min(border_need - border_len, bytes.len);
                @memcpy(border[border_len..][0..count], bytes[0..count]);
                border_len += count;
                bytes = bytes[count..];
                if (border_len < border_need) continue;
                if (!std.unicode.utf8ValidateSlice(border[0..border_len])) return error.WriteFailed;
                try out.writer.writeAll(border[0..border_len]);
                border_len = 0;
            }
            if (bytes.len != 0 and bytes[bytes.len - 1] >= 0x80) {
                var start = bytes.len - 1;
                while (start > 0 and bytes.len - start < 4 and isContinuation(bytes[start])) start -= 1;
                const need = std.unicode.utf8ByteSequenceLength(bytes[start]) catch return error.WriteFailed;
                if (need > bytes.len - start) {
                    border_len = bytes.len - start;
                    border_need = need;
                    @memcpy(border[0..border_len], bytes[start..]);
                    bytes = bytes[0..start];
                }
            }
            if (!std.unicode.utf8ValidateSlice(bytes)) return error.WriteFailed;
            while (bytes.len != 0) {
                const count = @min(bytes.len, 32 * 1024);
                try std.json.Stringify.encodeJsonStringChars(bytes[0..count], .{}, out.writer);
                if (out.writer.end > max_frame) return error.WriteFailed;
                bytes = bytes[count..];
            }
        }
        if (border_len != 0) return error.WriteFailed;
        try out.writer.writeByte('"');
        out.endWriteRaw();
    }
};

const Piece = @import("../editor/piece_table.zig").Piece;

fn pieceBytes(table: *const PieceTable, piece: Piece) []const u8 {
    const source: []const u8 = switch (piece.source) {
        .original => table.original,
        .add => table.add.items,
    };
    return source[piece.start..][0..piece.len];
}

const RangeIterator = struct {
    table: *const PieceTable,
    piece: usize = 0,
    skip: usize,
    remaining: usize,

    fn init(table: *const PieceTable, start: usize, end: usize) RangeIterator {
        return .{ .table = table, .skip = start, .remaining = end - start };
    }

    fn next(self: *RangeIterator) ?[]const u8 {
        if (self.remaining == 0) return null;
        const pieces = self.table.pieces.items;
        while (self.piece < pieces.len) {
            const piece = pieces[self.piece];
            self.piece += 1;
            if (self.skip >= piece.len) {
                self.skip -= piece.len;
                continue;
            }
            const size = @min(self.remaining, piece.len - self.skip);
            const span = pieceBytes(self.table, piece)[self.skip..][0..size];
            self.remaining -= size;
            self.skip = 0;
            return span;
        }
        unreachable;
    }
};

fn isContinuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

fn positionAt(table: *const PieceTable, offset: usize) ?Position {
    if (offset > table.totalBytes()) return null;
    if (table.byteAt(offset)) |byte| {
        if (isContinuation(byte)) return null;
        if (byte == '\n' and offset != 0 and table.byteAt(offset - 1) == '\r') return null;
    }
    const loc = table.offsetToLineCol(offset);
    var iter = RangeIterator.init(table, offset - loc.col, offset);
    var units: usize = 0;
    while (iter.next()) |part| {
        for (part) |byte| {
            if (!isContinuation(byte)) units += if (byte >= 0xf0) @as(usize, 2) else 1;
        }
    }
    return .{ .line = loc.line, .character = units };
}

const PositionCache = struct {
    table: *const PieceTable,
    entries: [16]struct { pos: Position, offset: usize } = undefined,
    count: usize = 0,
    next_slot: usize = 0,

    fn offset(self: *PositionCache, pos: Position) ?usize {
        if (pos.line >= self.table.lineCount()) return null;
        for (self.entries[0..self.count]) |entry| {
            if (entry.pos.line == pos.line and entry.pos.character == pos.character) return entry.offset;
        }
        const found = self.findOffset(pos) orelse return null;
        self.entries[self.next_slot] = .{ .pos = pos, .offset = found };
        self.next_slot = (self.next_slot + 1) % self.entries.len;
        self.count = @min(self.count + 1, self.entries.len);
        return found;
    }

    fn findOffset(self: *const PositionCache, pos: Position) ?usize {
        const line = self.table.lineRange(pos.line);
        var remain = pos.character;
        var at = line.start;
        var iter = RangeIterator.init(self.table, line.start, line.end);
        while (iter.next()) |part| {
            for (part) |byte| {
                defer at += 1;
                if (isContinuation(byte)) continue;
                if (remain == 0) return at;
                const units: usize = if (byte >= 0xf0) 2 else 1;
                if (remain < units) return null; // Inside a UTF-16 surrogate pair.
                remain -= units;
            }
        }
        return line.end; // LSP clamps columns past the end of the line.
    }

    fn range(self: *PositionCache, from: Range) ?ByteRange {
        const start = self.offset(from.start) orelse return null;
        const end = self.offset(from.end) orelse return null;
        if (start > end) return null;
        return .{ .start = start, .end = end };
    }
};

fn sameWorkspace(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |first| {
        return std.ascii.eqlIgnoreCase(first, b orelse return false);
    }
    return b == null;
}

fn sameRoot(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.mem.trimEnd(u8, a, "\\"), std.mem.trimEnd(u8, b, "\\"));
}

fn containsPath(root: []const u8, path: []const u8) bool {
    const base = std.mem.trimEnd(u8, root, "\\");
    return path.len > base.len and path[base.len] == '\\' and std.ascii.eqlIgnoreCase(base, path[0..base.len]);
}

fn hasMarker(dir: []const u8, marker: []const u8) bool {
    var buf: [4096]u8 = undefined;
    const trimmed = std.mem.trimEnd(u8, dir, "\\");
    if (trimmed.len + 1 + marker.len > buf.len) return false;
    @memcpy(buf[0..trimmed.len], trimmed);
    buf[trimmed.len] = '\\';
    @memcpy(buf[trimmed.len + 1 ..][0..marker.len], marker);
    const total = trimmed.len + 1 + marker.len;
    return platform.sweep_path_exists(&buf, total);
}

fn hasLanguageMarker(dir: []const u8, kind: ServerKind) bool {
    const markers: []const []const u8 = switch (kind) {
        .typescript => &.{ "tsconfig.json", "jsconfig.json", "package.json" },
        .python => &.{ "pyrightconfig.json", "pyproject.toml", "setup.py" },
        .zig => &.{ "build.zig", "build.zig.zon" },
        .cpp => &.{ "compile_commands.json", ".clangd", "compile_flags.txt", "CMakeLists.txt" },
        .java => &.{ "pom.xml", "build.gradle", "build.gradle.kts" },
    };
    for (markers) |marker| {
        if (hasMarker(dir, marker)) return true;
    }
    return false;
}

fn findProjectRoot(base_dir: []const u8, ceiling: ?[]const u8, kind: ServerKind) []const u8 {
    var cur = base_dir;
    for (0..16) |_| {
        if (hasLanguageMarker(cur, kind)) return cur;
        if (ceiling) |c| {
            if (sameRoot(cur, c)) return c;
        } else if (hasMarker(cur, ".git")) {
            return cur;
        }
        cur = std.fs.path.dirnameWindows(cur) orelse break;
    }
    return ceiling orelse base_dir;
}

fn fileUri(gpa: Allocator, path: []const u8) ![]u8 {
    const unc = std.mem.startsWith(u8, path, "\\\\");
    if (std.mem.startsWith(u8, path, "\\\\.\\") or std.mem.startsWith(u8, path, "\\\\?\\")) return error.InvalidPath;
    if (!unc and (path.len < 3 or !std.ascii.isAlphabetic(path[0]) or path[1] != ':' or path[2] != '\\')) return error.InvalidPath;
    const prefix = if (unc) "file://" else "file:///";
    const bytes = if (unc) path[2..] else path;
    var len: usize = prefix.len;
    for (bytes, 0..) |c, i| len += if (uriByte(c, !unc and i == 1)) @as(usize, 1) else 3;
    const out = try gpa.alloc(u8, len);
    var index: usize = prefix.len;
    @memcpy(out[0..index], prefix);
    const hex = "0123456789ABCDEF";
    for (bytes, 0..) |c, i| {
        if (uriByte(c, !unc and i == 1)) {
            out[index] = if (c == '\\') '/' else c;
            index += 1;
        } else {
            out[index..][0..3].* = .{ '%', hex[c >> 4], hex[c & 0xf] };
            index += 3;
        }
    }
    return out;
}

fn uriByte(c: u8, drive_colon: bool) bool {
    return std.ascii.isAlphanumeric(c) or switch (c) {
        '-', '.', '_', '~', '\\' => true,
        ':' => drive_colon,
        else => false,
    };
}

fn folderName(path: []const u8) []const u8 {
    const name = std.fs.path.basenameWindows(path);
    return if (name.len == 0) path else name;
}

const Json = struct {
    scanner: std.json.Scanner,
    diagnostics: std.json.Diagnostics = .{},
    bytes: []const u8,
    tmp: Allocator,

    fn init(tmp: Allocator, bytes: []const u8) Json {
        return .{ .scanner = .initCompleteInput(tmp, bytes), .bytes = bytes, .tmp = tmp };
    }

    fn bind(self: *Json) void {
        self.scanner.enableDiagnostics(&self.diagnostics);
    }

    fn peek(self: *Json) !std.json.TokenType {
        return self.scanner.peekNextTokenType() catch |err| switch (err) {
            error.BufferUnderrun => unreachable,
            else => |e| return e,
        };
    }

    fn take(self: *Json, wanted: std.json.TokenType) !bool {
        if (try self.peek() != wanted) return false;
        _ = try self.scanner.next();
        return true;
    }

    fn key(self: *Json) !?[]const u8 {
        switch (try self.peek()) {
            .object_end => {
                _ = try self.scanner.next();
                return null;
            },
            .string => {},
            else => return error.InvalidJson,
        }
        const token = try self.scanner.nextAllocMax(self.tmp, .alloc_if_needed, 256);
        return switch (token) {
            .string, .allocated_string => |name| name,
            else => unreachable,
        };
    }

    fn value(self: *Json, keep: bool) ![]const u8 {
        switch (try self.peek()) {
            .object_end, .array_end, .end_of_document => return error.InvalidJson,
            else => {},
        }
        const start = self.diagnostics.getByteOffset();
        try self.scanner.skipValue();
        return if (keep) self.bytes[@intCast(start)..@intCast(self.diagnostics.getByteOffset())] else "";
    }
};

fn objectFields(tmp: Allocator, bytes: []const u8, comptime Fields: type) !Fields {
    var json = Json.init(tmp, bytes);
    json.bind();
    defer json.scanner.deinit();
    var result: Fields = .{};
    if (!try json.take(.object_begin)) return error.InvalidJson;
    while (try json.key()) |key| {
        var found = false;
        inline for (@typeInfo(Fields).@"struct".field_names) |name| {
            if (std.mem.eql(u8, key, name)) {
                @field(result, name) = try json.value(true);
                found = true;
            }
        }
        if (!found) _ = try json.value(false);
    }
    return result;
}

fn arraySize(tmp: Allocator, raw: []const u8, limit: usize) !usize {
    var json = Json.init(tmp, raw);
    json.bind();
    defer json.scanner.deinit();
    if (!try json.take(.array_begin)) return error.InvalidJson;
    var len: usize = 0;
    while (!try json.take(.array_end)) {
        if (len == limit) return error.ValueTooLong;
        _ = try json.value(false);
        len += 1;
    }
    return len;
}

const Envelope = struct {
    id: ?[]const u8 = null,
    method: ?[]const u8 = null,
    result: ?[]const u8 = null,
    failure: ?[]const u8 = null,
    params: ?[]const u8 = null,
};

fn readEnvelope(tmp: Allocator, bytes: []const u8) !Envelope {
    var json = Json.init(tmp, bytes);
    json.bind();
    defer json.scanner.deinit();
    if (!try json.take(.object_begin)) return error.InvalidJson;
    var result: Envelope = .{};
    while (try json.key()) |key| {
        if (std.mem.eql(u8, key, "id")) {
            switch (try json.peek()) {
                .string, .number => result.id = try json.value(true),
                else => _ = try json.value(false),
            }
        } else if (std.mem.eql(u8, key, "method")) {
            result.method = jsonString(tmp, try json.value(true), 256);
            if (result.method) |method| {
                // Unsolicited diagnostics/progress can be big; never materialize their payloads.
                if (std.mem.eql(u8, method, "textDocument/publishDiagnostics") or
                    std.mem.eql(u8, method, "window/logMessage") or std.mem.eql(u8, method, "$/progress") or
                    std.mem.eql(u8, method, "telemetry/event")) return .{};
            }
        } else if (std.mem.eql(u8, key, "result")) {
            result.result = try json.value(true);
        } else if (std.mem.eql(u8, key, "error")) {
            result.failure = try json.value(true);
        } else if (std.mem.eql(u8, key, "params")) {
            result.params = try json.value(true);
        } else {
            _ = try json.value(false);
        }
    }
    return result;
}

fn jsonString(tmp: Allocator, raw: []const u8, limit: usize) ?[]const u8 {
    if (raw.len < 2 or raw.len > limit * 6 + 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return null;
    const body = raw[1 .. raw.len - 1];
    // Strings have already been validated by Json.value.
    if (std.mem.indexOfScalar(u8, body, '\\') == null) return if (body.len <= limit) body else null;
    var scanner = std.json.Scanner.initCompleteInput(tmp, raw);
    defer scanner.deinit();
    return switch (scanner.nextAllocMax(tmp, .alloc_if_needed, limit) catch return null) {
        .string, .allocated_string => |text| if (text.len <= limit) text else null,
        else => null,
    };
}

fn jsonUInt(raw: []const u8) ?usize {
    if (raw.len == 0 or raw.len > 20) return null;
    for (raw) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
    }
    return std.fmt.parseInt(usize, raw, 10) catch null;
}

fn optionalString(tmp: Allocator, raw: ?[]const u8, limit: usize) ?[]const u8 {
    return if (raw) |value| jsonString(tmp, value, limit) else null;
}

fn optionalUInt(raw: ?[]const u8) ?usize {
    return if (raw) |value| jsonUInt(value) else null;
}

fn isTrue(raw: ?[]const u8) bool {
    return if (raw) |value| std.mem.eql(u8, value, "true") else false;
}

fn syncKind(raw: ?[]const u8) SyncKind {
    return switch (optionalUInt(raw) orelse 0) {
        1 => .full,
        2 => .incremental,
        else => .none,
    };
}

fn parseCapabilities(gpa: Allocator, tmp: Allocator, result: []const u8) !Capabilities {
    const outer = try objectFields(tmp, result, struct { capabilities: ?[]const u8 = null });
    const fields = try objectFields(tmp, outer.capabilities orelse return error.InvalidCapabilities, struct {
        positionEncoding: ?[]const u8 = null,
        textDocumentSync: ?[]const u8 = null,
        completionProvider: ?[]const u8 = null,
    });
    if (fields.positionEncoding != null) {
        const encoding = optionalString(tmp, fields.positionEncoding, 16) orelse return error.InvalidCapabilities;
        if (!std.mem.eql(u8, encoding, "utf-16")) return error.UnsupportedPositionEncoding;
    }
    var caps: Capabilities = .{};
    errdefer caps.deinit(gpa);
    if (fields.textDocumentSync) |raw| {
        if (raw[0] == '{') {
            const sync = try objectFields(tmp, raw, struct {
                openClose: ?[]const u8 = null,
                change: ?[]const u8 = null,
                save: ?[]const u8 = null,
            });
            caps.open_close = isTrue(sync.openClose);
            caps.sync = syncKind(sync.change);
            if (sync.save) |save| {
                if (save[0] == '{') {
                    const options = try objectFields(tmp, save, struct { includeText: ?[]const u8 = null });
                    caps.save = true;
                    caps.include_text = isTrue(options.includeText);
                } else {
                    caps.save = isTrue(save);
                }
            }
        } else {
            caps.sync = syncKind(raw);
            caps.open_close = caps.sync != .none;
        }
    }
    if (fields.completionProvider) |raw| {
        if (raw[0] != '{') return caps;
        caps.completion = true;
        const completion = try objectFields(tmp, raw, struct { triggerCharacters: ?[]const u8 = null });
        if (completion.triggerCharacters) |triggers| {
            var json = Json.init(tmp, triggers);
            json.bind();
            defer json.scanner.deinit();
            if (!try json.take(.array_begin)) return error.InvalidCapabilities;
            while (!try json.take(.array_end)) {
                const trigger = jsonString(tmp, try json.value(true), 8) orelse continue;
                if (trigger.len == 0 or caps.triggers.items.len >= 32) continue;
                const owned = try gpa.dupe(u8, trigger);
                errdefer gpa.free(owned);
                try caps.triggers.append(gpa, owned);
            }
        }
    }
    return caps;
}

const WireEdit = struct {
    range: ?[]const u8 = null,
    insert: ?[]const u8 = null,
    replace: ?[]const u8 = null,
    newText: ?[]const u8 = null,
};

const Candidate = struct {
    kind: u8,
    tier: u8,
    preselect: bool,
    score: i32,
    label: []const u8,
    detail: []const u8,
    sort_text: []const u8,
    edit_count: usize,
    primary: usize,
    edits: [max_extra_edits + 1]Edit,
};

const Ranked = struct {
    // Move only byte-sized indices when inserting into the sorted result.
    items: [max_items]Candidate = undefined,
    order: [max_items]u8 = undefined,
    len: usize = 0,

    fn lessThan(a: *const Candidate, b: *const Candidate) bool {
        if (a.tier != b.tier) return a.tier < b.tier;
        if (a.preselect != b.preselect) return a.preselect;
        if (a.tier <= 1) {
            const ord = std.mem.order(u8, a.sort_text, b.sort_text);
            if (ord != .eq) return ord == .lt;
            if (a.score != b.score) return a.score > b.score;
            return a.label.len < b.label.len;
        }
        if (a.score != b.score) return a.score > b.score;
        return std.mem.order(u8, a.sort_text, b.sort_text) == .lt;
    }

    fn insertion(self: *const Ranked, cand: *const Candidate) usize {
        var low: usize = 0;
        var high: usize = self.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (lessThan(cand, &self.items[self.order[mid]])) {
                high = mid;
            } else {
                low = mid + 1;
            }
        }
        return low;
    }

    fn put(self: *Ranked, at: usize, candidate: *const Candidate) void {
        const slot = if (self.len < max_items) blk: {
            defer self.len += 1;
            break :blk @as(u8, @intCast(self.len));
        } else self.order[max_items - 1];
        @memmove(self.order[at + 1 .. self.len], self.order[at .. self.len - 1]);
        self.order[at] = slot;
        const entry = &self.items[slot];
        entry.kind = candidate.kind;
        entry.tier = candidate.tier;
        entry.preselect = candidate.preselect;
        entry.score = candidate.score;
        entry.label = candidate.label;
        entry.detail = candidate.detail;
        entry.sort_text = candidate.sort_text;
        entry.edit_count = candidate.edit_count;
        entry.primary = candidate.primary;
        @memcpy(entry.edits[0..candidate.edit_count], candidate.edits[0..candidate.edit_count]);
    }
};

fn cleanLabel(raw: []const u8) []const u8 {
    var s = raw;
    if (std.mem.startsWith(u8, s, "\xe2\x80\xa2")) s = s[3..];
    return std.mem.trimStart(u8, s, " ");
}

fn cleanDetail(raw: []const u8) []const u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.indexOfAny(u8, s, "\r\n")) |nl| s = s[0..nl];
    return s;
}

const DefaultEdit = struct {
    range: ?ByteRange = null,
    format: usize = 1,
};

fn bestCompletions(tmp: Allocator, response: []const u8, table: *const PieceTable, caret: usize, ranked: *Ranked) !void {
    var positions: PositionCache = .{ .table = table };
    const caret_position = positionAt(table, caret) orelse return error.InvalidPosition;
    const line = table.lineRange(caret_position.line);
    var defaults: DefaultEdit = .{};
    const array = switch (response[0]) {
        'n' => return,
        '[' => response,
        '{' => blk: {
            const list = try objectFields(tmp, response, struct { items: ?[]const u8 = null, itemDefaults: ?[]const u8 = null });
            if (list.itemDefaults) |raw| {
                const fields = try objectFields(tmp, raw, struct { editRange: ?[]const u8 = null, insertTextFormat: ?[]const u8 = null });
                defaults.format = optionalUInt(fields.insertTextFormat) orelse 1;
                if (fields.editRange) |range| {
                    const shape = try objectFields(tmp, range, struct { start: ?[]const u8 = null, insert: ?[]const u8 = null, replace: ?[]const u8 = null });
                    const edit: WireEdit = if (shape.start != null)
                        .{ .range = range }
                    else
                        .{ .insert = shape.insert, .replace = shape.replace };
                    defaults.range = try primaryRange(tmp, &positions, edit, caret_position.line, caret) orelse return error.InvalidCompletion;
                }
            }
            break :blk list.items orelse return error.InvalidCompletion;
        },
        else => return error.InvalidCompletion,
    };
    const fallback = fallbackRange(table, line.start, line.end, caret);
    const prefix_start = caret -| @as(usize, max_prefix);
    var prefix_buf: [max_prefix]u8 = undefined;
    const prefix_size = table.copyRange(@max(prefix_start, line.start), caret, &prefix_buf);
    const prefix = prefix_buf[0..prefix_size];
    var json = Json.init(tmp, array);
    json.bind();
    defer json.scanner.deinit();
    if (!try json.take(.array_begin)) return error.InvalidCompletion;
    var examined: usize = 0;
    while (examined < max_examined_items and !try json.take(.array_end)) : (examined += 1) {
        const raw = try json.value(true);
        if (raw[0] != '{') continue;
        const fields = try objectFields(tmp, raw, struct {
            label: ?[]const u8 = null,
            labelDetails: ?[]const u8 = null,
            kind: ?[]const u8 = null,
            detail: ?[]const u8 = null,
            preselect: ?[]const u8 = null,
            sortText: ?[]const u8 = null,
            filterText: ?[]const u8 = null,
            insertText: ?[]const u8 = null,
            insertTextFormat: ?[]const u8 = null,
            textEdit: ?[]const u8 = null,
            textEditText: ?[]const u8 = null,
            additionalTextEdits: ?[]const u8 = null,
        });
        const raw_label = optionalString(tmp, fields.label, 512) orelse continue;
        const label = cleanLabel(raw_label);
        if (label.len == 0 or std.mem.indexOfAny(u8, label, "\x00\r\n") != null) continue;
        const format = optionalUInt(fields.insertTextFormat) orelse defaults.format;
        if (format != 1) continue; // Never insert a snippet as literal text.
        const sort_text = optionalString(tmp, fields.sortText, 512) orelse label;
        const is_preselect = isTrue(fields.preselect);
        var range = defaults.range orelse fallback;
        const filter = cleanLabel(optionalString(tmp, fields.filterText, 512) orelse label);
        var text: []const u8 = undefined;
        var tier: u8 = 0;
        var score: i32 = 0;
        if (fields.textEdit) |wire| {
            if (wire[0] != '{') continue;
            const edit = try objectFields(tmp, wire, WireEdit);
            range = try primaryRange(tmp, &positions, edit, caret_position.line, caret) orelse continue;
            if (!rankFilter(prefix, filter, caret - range.start, &tier, &score)) continue;
            text = optionalString(tmp, edit.newText, max_edit_text) orelse continue;
        } else {
            if (!rankFilter(prefix, filter, caret - range.start, &tier, &score)) continue;
            const insertion = if (defaults.range != null) fields.textEditText orelse fields.insertText else fields.insertText;
            text = if (insertion) |value| jsonString(tmp, value, max_edit_text) orelse continue else label;
        }

        var detail: []const u8 = "";
        if (optionalString(tmp, fields.detail, 120)) |d| {
            detail = cleanDetail(d);
        }
        if (detail.len == 0) {
            if (fields.labelDetails) |ld| {
                if (ld.len != 0 and ld[0] == '{') {
                    const LabelDetails = struct { detail: ?[]const u8 = null, description: ?[]const u8 = null };
                    const ld_fields = objectFields(tmp, ld, LabelDetails) catch LabelDetails{};
                    if (optionalString(tmp, ld_fields.detail, 80)) |d| {
                        detail = cleanDetail(d);
                    } else if (optionalString(tmp, ld_fields.description, 80)) |d| {
                        detail = cleanDetail(d);
                    }
                }
            }
        }

        var candidate: Candidate = .{
            .kind = @intCast(@min(optionalUInt(fields.kind) orelse 0, 255)),
            .tier = tier,
            .preselect = is_preselect,
            .score = score,
            .label = label,
            .detail = detail,
            .sort_text = sort_text,
            .edit_count = 1,
            .primary = 0,
            .edits = undefined,
        };
        const rank = ranked.insertion(&candidate);
        if (rank == max_items) continue;
        candidate.edits[0] = .{ .start = range.start, .end = range.end, .text = text };
        if (fields.additionalTextEdits) |extra| {
            if (!try addEdits(tmp, &positions, extra, &candidate)) continue;
        }
        ranked.put(rank, &candidate);
    }
}

fn rankFilter(before_caret: []const u8, filter: []const u8, units: usize, out_tier: *u8, out_score: *i32) bool {
    if (units == 0 or units > before_caret.len) {
        out_tier.* = 0;
        out_score.* = 0;
        return true;
    }
    const typed = before_caret[before_caret.len - units ..];
    const score = fuzzy.matchScore(typed, filter) orelse return false;
    if (typed.len >= 2 and score < 0) return false;
    out_tier.* = if (std.mem.startsWith(u8, filter, typed))
        0
    else if (filter.len >= typed.len and std.ascii.eqlIgnoreCase(filter[0..typed.len], typed))
        1
    else
        2;
    out_score.* = score;
    return true;
}

fn parsePosition(tmp: Allocator, bytes: []const u8) !?Position {
    if (bytes[0] != '{') return null;
    const fields = try objectFields(tmp, bytes, struct { line: ?[]const u8 = null, character: ?[]const u8 = null });
    return .{
        .line = optionalUInt(fields.line) orelse return null,
        .character = optionalUInt(fields.character) orelse return null,
    };
}

fn parseRange(tmp: Allocator, raw: []const u8) !?Range {
    if (raw[0] != '{') return null;
    const fields = try objectFields(tmp, raw, struct { start: ?[]const u8 = null, end: ?[]const u8 = null });
    const start = try parsePosition(tmp, fields.start orelse return null) orelse return null;
    const end = try parsePosition(tmp, fields.end orelse return null) orelse return null;
    if (start.line > end.line or (start.line == end.line and start.character > end.character)) return null;
    return .{ .start = start, .end = end };
}

fn primaryRange(tmp: Allocator, positions: *PositionCache, edit: WireEdit, caret_line: usize, caret: usize) !?ByteRange {
    const raw = edit.range orelse edit.replace orelse return null;
    const replace = try parseRange(tmp, raw) orelse return null;
    if (replace.start.line != caret_line or replace.end.line != caret_line) return null;
    const range = positions.range(replace) orelse return null;
    if (range.start > caret or range.end < caret) return null;
    if (edit.range == null) {
        const insert = try parseRange(tmp, edit.insert orelse return null) orelse return null;
        if (insert.start.line != caret_line or insert.end.line != caret_line or
            insert.start.character != replace.start.character or insert.end.character > replace.end.character) return null;
        const insertion = positions.range(insert) orelse return null;
        if (insertion.end < caret) return null;
    }
    return range;
}

fn addEdits(tmp: Allocator, positions: *PositionCache, bytes: []const u8, candidate: *Candidate) !bool {
    var json = Json.init(tmp, bytes);
    json.bind();
    defer json.scanner.deinit();
    if (!try json.take(.array_begin)) return false;
    var text_bytes = candidate.edits[0].text.len;
    while (!try json.take(.array_end)) {
        if (candidate.edit_count == candidate.edits.len) return false;
        const raw = try json.value(true);
        if (raw[0] != '{') return false;
        const fields = try objectFields(tmp, raw, WireEdit);
        const range = try parseRange(tmp, fields.range orelse return false) orelse return false;
        const normalized = positions.range(range) orelse return false;
        const text = optionalString(tmp, fields.newText, max_edit_text) orelse return false;
        if (text.len > max_retained_text - text_bytes) return false;
        text_bytes += text.len;
        const edit = Edit{ .start = normalized.start, .end = normalized.end, .text = text };
        var i = candidate.edit_count;
        while (i > 0 and candidate.edits[i - 1].start > edit.start) : (i -= 1) {
            candidate.edits[i] = candidate.edits[i - 1];
        }
        if (i == 0 or i <= candidate.primary) candidate.primary += 1;
        candidate.edits[i] = edit;
        candidate.edit_count += 1;
    }
    const edits = candidate.edits[0..candidate.edit_count];
    for (edits[1..], edits[0 .. edits.len - 1]) |current, previous| {
        if (previous.end > current.start or previous.start == current.start) return false;
    }
    return true;
}

fn fallbackRange(table: *const PieceTable, line_start: usize, line_end: usize, caret: usize) ByteRange {
    var buf: [2 * max_prefix]u8 = undefined;
    const start = @max(line_start, caret -| @as(usize, max_prefix));
    const end = @min(line_end, caret +| max_prefix);
    const len = table.copyRange(start, end, &buf);
    var first = caret - start;
    var last = first;
    while (first > 0 and wordByte(buf[first - 1])) first -= 1;
    while (last < len and wordByte(buf[last])) last += 1;
    // Don't apply a partial replacement on an identifier longer than our local lookaround.
    if ((first == 0 and start != line_start and wordByte(table.byteAt(start - 1).?)) or
        (last == len and end != line_end and wordByte(table.byteAt(end).?)))
        return .{ .start = caret, .end = caret };
    return .{ .start = start + first, .end = start + last };
}

fn wordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c >= 0x80;
}

test "LSP language detection supports TS/JS, Python, Java, Zig, and C/C++" {
    try std.testing.expectEqual(ServerKind.cpp, language("src/main.cpp").?.kind);
    try std.testing.expectEqualStrings("cpp", language("src/main.cpp").?.id);
    try std.testing.expectEqualStrings("c", language("include/header.c").?.id);
    try std.testing.expectEqual(ServerKind.cpp, language("include/header.h").?.kind);
    try std.testing.expectEqual(ServerKind.typescript, language("index.tsx").?.kind);
    try std.testing.expectEqual(ServerKind.python, language("app.py").?.kind);
    try std.testing.expectEqual(ServerKind.zig, language("build.zig").?.kind);
}

test "LSP ranking prefers prefix matches, cleans clangd bullets, and captures detail" {
    const allocator = std.testing.allocator;
    var table = try PieceTable.initFromBytes(allocator, "con");
    defer table.deinit(allocator);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var ranked: Ranked = .{};
    const response =
        \\{"items":[
        \\  {"label":"AbortController","kind":7,"sortText":"00"},
        \\  {"label":"•console","kind":6,"sortText":"05","labelDetails":{"detail":" Console"}},
        \\  {"label":"const_cast","kind":14,"sortText":"02","detail":"keyword"}
        \\]}
    ;
    try bestCompletions(scratch.allocator(), response, &table, 3, &ranked);
    try std.testing.expectEqual(@as(usize, 3), ranked.len);
    try std.testing.expectEqualStrings("const_cast", ranked.items[ranked.order[0]].label);
    try std.testing.expectEqualStrings("keyword", ranked.items[ranked.order[0]].detail);
    try std.testing.expectEqualStrings("console", ranked.items[ranked.order[1]].label);
    try std.testing.expectEqualStrings("Console", ranked.items[ranked.order[1]].detail);
    try std.testing.expectEqualStrings("AbortController", ranked.items[ranked.order[2]].label);
}

test "LSP live retarget filters items and updates primary edit end" {
    const allocator = std.testing.allocator;
    var doc = try Document.initFromFileBytes(allocator, 1, "main.ts", "con");
    defer doc.deinit(allocator);
    try doc.cursors.setSingle(allocator, editor.Selection.caret(3));

    var mgr: Manager = .{};
    defer {
        mgr.hide();
        mgr.items.deinit(allocator);
        mgr.outbound.deinit(allocator);
    }
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();

    const response =
        \\{"items":[
        \\  {"label":"console","kind":6},
        \\  {"label":"const","kind":14},
        \\  {"label":"connect","kind":2}
        \\]}
    ;
    try mgr.show(allocator, scratch.allocator(), response, &doc, .{
        .doc = &doc,
        .token = 1,
        .revision = doc.table.revision,
        .caret = 3,
    });
    try std.testing.expectEqual(@as(usize, 3), mgr.items.items.len);

    try doc.insertText(allocator, "s", 100);
    try std.testing.expect(mgr.retargetToCaret(&doc));
    try std.testing.expectEqual(@as(usize, 2), mgr.items.items.len);
    try std.testing.expectEqualStrings("console", mgr.items.items[0].label);
    try std.testing.expectEqualStrings("const", mgr.items.items[1].label);
    try std.testing.expectEqual(@as(usize, 4), mgr.items.items[0].edits[0].end);
    try std.testing.expectEqual(@as(usize, 4), mgr.items.items[1].edits[0].end);
}

test "LSP positions count surrogate pairs and exclude CRLF" {
    const allocator = std.testing.allocator;
    var table = try PieceTable.initFromBytes(allocator, "x😀y\r\năβ");
    defer table.deinit(allocator);
    try std.testing.expectEqual(Position{ .line = 0, .character = 3 }, positionAt(&table, 5).?);
    try std.testing.expectEqual(Position{ .line = 0, .character = 4 }, positionAt(&table, 6).?);
    try std.testing.expect(positionAt(&table, 7) == null);
    try std.testing.expectEqual(Position{ .line = 1, .character = 1 }, positionAt(&table, 10).?);
    var positions: PositionCache = .{ .table = &table };
    try std.testing.expect(positions.offset(.{ .line = 0, .character = 2 }) == null);
    try std.testing.expectEqual(@as(usize, 5), positions.offset(.{ .line = 0, .character = 3 }).?);
    try std.testing.expectEqual(@as(usize, 6), positions.offset(.{ .line = 0, .character = 8 }).?);
}

test "LSP completion normalizes replace ranges and additional edits" {
    const allocator = std.testing.allocator;
    var table = try PieceTable.initFromBytes(allocator, "import here\r\nfooSuffix");
    defer table.deinit(allocator);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var ranked: Ranked = .{};
    const response =
        \\{"items":[
        \\  {"label":"foobar","sortText":"03"},
        \\  {"label":"fooSnippet","sortText":"00","insertText":"foo${1}","insertTextFormat":2},
        \\  {"label":"wrong","sortText":"01"},
        \\  {"label":"fooImport","kind":3,"sortText":"02","textEdit":{"newText":"fooImport",
        \\    "insert":{"start":{"line":1,"character":0},"end":{"line":1,"character":3}},
        \\    "replace":{"start":{"line":1,"character":0},"end":{"line":1,"character":9}}},
        \\    "additionalTextEdits":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":0}},"newText":"using\r\n"}]}
        \\]}
    ;
    try bestCompletions(scratch.allocator(), response, &table, 16, &ranked);
    try std.testing.expectEqual(@as(usize, 2), ranked.len);
    const first = &ranked.items[ranked.order[0]];
    try std.testing.expectEqualStrings("fooImport", first.label);
    try std.testing.expectEqual(@as(u8, 3), first.kind);
    try std.testing.expectEqual(@as(usize, 2), first.edit_count);
    try std.testing.expectEqual(@as(usize, 1), first.primary);
    try std.testing.expectEqualStrings("using\r\n", first.edits[0].text);
    try std.testing.expectEqual(@as(usize, 13), first.edits[1].start);
    try std.testing.expectEqual(@as(usize, 22), first.edits[1].end);
    const second = &ranked.items[ranked.order[1]];
    try std.testing.expectEqualStrings("foobar", second.label);
    try std.testing.expectEqual(first.edits[1].end, second.edits[0].end);
}
