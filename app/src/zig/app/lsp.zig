const std = @import("std");
const builtin = @import("builtin");
const editor = @import("../editor/document.zig");
const fuzzy = @import("../workspace/fuzzy.zig");
const snippet = @import("snippet.zig");
const formatter = @import("formatter.zig");
const trust_mod = @import("workspace_trust.zig");
const platform_mod = if (builtin.is_test) struct {} else @import("../windows/platform.zig");
const LspHandle = if (builtin.is_test) opaque {} else platform_mod.c.SweepLsp;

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
const max_diagnostics = 256;
const initialize_id = 1;
const shutdown_id = 2;

fn lspStart(kind: u32, token: u32, root: []const u8, workspace_tools: bool, search_paths: []const u8) ?*LspHandle {
    if (builtin.is_test) return null;
    const search_ptr: [*c]const u8 = if (search_paths.len > 0) search_paths.ptr else null;
    return platform_mod.c.sweep_lsp_start(kind, token, root.ptr, root.len, workspace_tools, search_ptr, search_paths.len);
}

fn lspStop(handle: *LspHandle) void {
    if (builtin.is_test) return;
    platform_mod.c.sweep_lsp_stop(handle);
}

fn lspSend(handle: *LspHandle, bytes: []const u8) bool {
    if (builtin.is_test) return false;
    return platform_mod.c.sweep_lsp_send(handle, bytes.ptr, bytes.len);
}

fn lspServerName(handle: *LspHandle, out: []u8) usize {
    if (builtin.is_test) return 0;
    return platform_mod.c.sweep_lsp_server_name(handle, out.ptr, out.len);
}

fn lspPathExists(path: []const u8) bool {
    if (builtin.is_test) return false;
    return platform_mod.c.sweep_path_exists(path.ptr, path.len);
}

pub const ServerKind = enum(u32) {
    typescript = 0,
    python = 1,
    java = 2,
    zig = 3,
    cpp = 4,
    rust = 5,
    go = 6,
    lua = 7,
    json = 8,
    html = 9,
    css = 10,
    svelte = 11,

    pub fn label(self: ServerKind) []const u8 {
        return switch (self) {
            .typescript => "TypeScript / JavaScript",
            .python => "Python",
            .java => "Java",
            .zig => "Zig",
            .cpp => "C / C++",
            .rust => "Rust",
            .go => "Go",
            .lua => "Lua",
            .json => "JSON",
            .html => "HTML",
            .css => "CSS",
            .svelte => "Svelte",
        };
    }

    pub fn shortLabel(self: ServerKind) []const u8 {
        return switch (self) {
            .typescript => "ts-ls",
            .python => "python",
            .java => "jdtls",
            .zig => "zls",
            .cpp => "clangd",
            .rust => "rust-analyzer",
            .go => "gopls",
            .lua => "lua-ls",
            .json => "json-ls",
            .html => "html-ls",
            .css => "css-ls",
            .svelte => "svelte-ls",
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
        .{ ".rs", .rust, "rust" },
        .{ ".go", .go, "go" },
        .{ ".lua", .lua, "lua" },
        .{ ".json", .json, "json" },
        .{ ".jsonc", .json, "jsonc" },
        .{ ".html", .html, "html" },
        .{ ".htm", .html, "html" },
        .{ ".css", .css, "css" },
        .{ ".scss", .css, "scss" },
        .{ ".less", .css, "less" },
        .{ ".svelte", .svelte, "svelte" },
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
    insert_format: u8 = 1,
    deprecated: bool = false,
    resolved: bool = false,
    label: []const u8,
    label_detail: []const u8 = "",
    detail: []const u8 = "",
    documentation: []const u8 = "",
    filter_text: []const u8 = "",
    raw_item: []const u8 = "",
    edits: []Edit,
    primary: usize,
};

pub const Diagnostic = struct {
    start: usize,
    end: usize,
    line: u32,
    severity: u8,
    source: []const u8 = "",
    message: []const u8,
};

pub const ParamSpan = struct {
    start: u32,
    end: u32,
};

pub const SignatureItem = struct {
    label: []const u8,
    documentation: []const u8,
    params: []ParamSpan,
    active_param: ?u32 = null,
};

pub const SignatureHelp = struct {
    signatures: []SignatureItem,
    active_signature: usize,
    active_parameter: usize,
};

pub const HoverInfo = struct {
    text: []const u8,
    range: ByteRange,
    offset: usize,
};

pub const DefinitionTarget = struct {
    path: []u8,
    line: usize,
    character: usize,
    empty_explicit: bool = false,

    pub fn deinit(self: *DefinitionTarget, gpa: Allocator) void {
        if (self.path.len > 0) gpa.free(self.path);
        self.* = .{ .path = &.{}, .line = 0, .character = 0, .empty_explicit = false };
    }
};

const Position = struct { line: usize, character: usize };
const Range = struct { start: Position, end: Position };
pub const ByteRange = struct { start: usize, end: usize };
const zero_position: Position = .{ .line = 0, .character = 0 };
const SyncKind = enum { none, full, incremental };

const Capabilities = struct {
    sync: SyncKind = .none,
    open_close: bool = false,
    save: bool = false,
    include_text: bool = false,
    completion: bool = false,
    completion_resolve: bool = false,
    triggers: std.ArrayList([]u8) = .empty,
    signature_help: bool = false,
    sig_triggers: std.ArrayList([]u8) = .empty,
    sig_retriggers: std.ArrayList([]u8) = .empty,
    hover: bool = false,
    definition: bool = false,

    fn deinit(self: *Capabilities, gpa: Allocator) void {
        for (self.triggers.items) |text| gpa.free(text);
        self.triggers.deinit(gpa);
        for (self.sig_triggers.items) |text| gpa.free(text);
        self.sig_triggers.deinit(gpa);
        for (self.sig_retriggers.items) |text| gpa.free(text);
        self.sig_retriggers.deinit(gpa);
    }

    fn hasTrigger(self: *const Capabilities, text: []const u8) bool {
        for (self.triggers.items) |trigger| {
            if (std.mem.eql(u8, trigger, text)) return true;
        }
        return false;
    }

    fn hasSigTrigger(self: *const Capabilities, text: []const u8) bool {
        for (self.sig_triggers.items) |trigger| {
            if (std.mem.eql(u8, trigger, text)) return true;
        }
        for (self.sig_retriggers.items) |trigger| {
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

    fn nextId(self: *Session) u31 {
        self.last_id = if (self.last_id == std.math.maxInt(u31)) shutdown_id + 1 else self.last_id + 1;
        return self.last_id;
    }

    fn deinit(self: *Session, gpa: Allocator) void {
        lspStop(self.handle);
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
    path_lower: []const u8,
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
    diag_arena: ?std.heap.ArenaAllocator = null,
    diagnostics: std.ArrayList(Diagnostic) = .empty,
    error_count: u16 = 0,
    warning_count: u16 = 0,

    fn deinit(self: *OpenDoc) void {
        const gpa = self.gpa;
        if (self.doc.table.change_observer) |observer| {
            if (observer.context == @as(*anyopaque, @ptrCast(self))) self.doc.table.change_observer = null;
        }
        self.diagnostics.deinit(gpa);
        if (self.diag_arena) |*arena| arena.deinit();
        self.changes.deinit(gpa);
        self.text.deinit(gpa);
        if (self.workspace) |ws| gpa.free(ws);
        gpa.free(self.path_lower);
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
        self.shiftDiagnostics(table, start, end, text);
        if (self.collapsed) return;
        self.queueChange(table, start, end, text) catch {
            // Keep incremental protocol semantics: replace the last transmitted range at flush.
            self.resetChanges();
            self.collapsed = true;
        };
    }

    fn shiftDiagnostics(self: *OpenDoc, table: *const PieceTable, start: usize, end: usize, text: []const u8) void {
        if (self.diagnostics.items.len == 0) return;
        const removed = end - start;
        const delta: isize = @as(isize, @intCast(text.len)) - @as(isize, @intCast(removed));
        const delta_lines: isize = @as(isize, @intCast(std.mem.count(u8, text, "\n"))) -
            @as(isize, @intCast(countNewlinesInRange(table, start, end)));
        const edit_line = table.offsetToLineCol(start).line;
        for (self.diagnostics.items) |*d| {
            if (end <= d.start) {
                d.start = @intCast(@max(0, @as(isize, @intCast(d.start)) + delta));
                d.end = @intCast(@max(@as(isize, @intCast(d.start)), @as(isize, @intCast(d.end)) + delta));
                if (d.line >= edit_line) {
                    const nl = @as(isize, @intCast(d.line)) + delta_lines;
                    d.line = @intCast(@max(0, nl));
                }
            } else if (start < d.end) {
                if (start < d.start) {
                    d.start = start + text.len;
                }
                const new_end = @as(isize, @intCast(d.end)) + delta;
                d.end = @intCast(@max(@as(isize, @intCast(d.start)), new_end));
            }
        }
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

fn countNewlinesInRange(table: *const PieceTable, start: usize, end: usize) usize {
    if (start >= end) return 0;
    var iter = RangeIterator.init(table, start, end);
    var count: usize = 0;
    while (iter.next()) |part| {
        count += std.mem.count(u8, part, "\n");
    }
    return count;
}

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

const PendingResolve = struct {
    token: u32,
    id: u31,
    item_index: usize,
    item_label: []const u8,
};

const PendingSig = struct {
    token: u32,
    id: u31,
    doc: *const Document,
    line: usize,
};

const PendingHover = struct {
    token: u32,
    id: u31,
    doc: *const Document,
    revision: u64,
    offset: usize,
};

const PendingDef = struct {
    token: u32,
    id: u31,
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
    is_incomplete: bool = false,
    item_storage: ?std.heap.ArenaAllocator = null,
    display_context: ?Context = null,
    initial_context: ?Context = null,
    pending: ?Pending = null,
    pending_resolve: ?PendingResolve = null,

    sig_help: ?SignatureHelp = null,
    sig_storage: ?std.heap.ArenaAllocator = null,
    sig_doc: ?*const Document = null,
    sig_line: usize = 0,
    pending_sig: ?PendingSig = null,

    hover_info: ?HoverInfo = null,
    hover_storage: ?std.heap.ArenaAllocator = null,
    hover_doc: ?*const Document = null,
    pending_hover: ?PendingHover = null,

    pending_def: ?PendingDef = null,
    def_result: ?DefinitionTarget = null,

    failure: ?ServerKind = null,
    failure_text: [192]u8 = undefined,
    failure_text_len: usize = 0,
    blocked_roots: [kind_count]?[]u8 = @splat(null),
    workspace_tools: bool = true,
    trust: ?*trust_mod.Store = null,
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
        const n = lspServerName(session.handle, &out.name_buf);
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

    pub fn diagnosticsFor(self: *const Manager, doc: *const Document) []const Diagnostic {
        const opened = self.findDocConst(doc) orelse return &.{};
        return opened.diagnostics.items;
    }

    pub fn diagnosticCounts(self: *const Manager, doc: *const Document) struct { errors: u16, warnings: u16 } {
        const opened = self.findDocConst(doc) orelse return .{ .errors = 0, .warnings = 0 };
        return .{ .errors = opened.error_count, .warnings = opened.warning_count };
    }

    pub fn signatureFor(self: *const Manager, doc: *const Document) ?SignatureHelp {
        const sh = self.sig_help orelse return null;
        if (self.sig_doc != doc or doc.cursors.items.items.len != 1) return null;
        const line = doc.table.offsetToLineCol(doc.cursors.primarySelection().head).line;
        if (line != self.sig_line) return null;
        return sh;
    }

    pub fn hoverFor(self: *const Manager, doc: *const Document) ?HoverInfo {
        if (self.hover_doc != doc) return null;
        return self.hover_info;
    }

    pub fn isCompletionTrigger(self: *const Manager, doc: *const Document, ch: u8) bool {
        // Identifier characters already schedule an invoked completion.
        if (wordByte(ch)) return false;
        if (self.findDocConst(doc)) |opened| {
            if (self.findSessionConst(opened.token)) |session| {
                if (session.phase == .ready) {
                    return session.caps.completion and session.caps.hasTrigger(&.{ch});
                }
            }
        }
        // A trigger typed during startup still needs to be queued until initialize replies.
        return std.mem.indexOfScalar(u8, ".@:\"/'`<#*[]>", ch) != null;
    }

    pub fn isSignatureTrigger(self: *const Manager, doc: *const Document, ch: u8) bool {
        if (ch == '(' or ch == ',') return true;
        const opened = self.findDocConst(doc) orelse return false;
        const session = self.findSessionConst(opened.token) orelse return false;
        return session.caps.hasSigTrigger(&.{ch});
    }

    pub fn takeDefinition(self: *Manager, gpa: Allocator) ?DefinitionTarget {
        const res = self.def_result orelse return null;
        self.def_result = null;
        _ = gpa;
        return res;
    }

    pub fn restartAll(self: *Manager, gpa: Allocator) void {
        self.clear(gpa);
        self.dismissSignatureHelp();
        self.dismissHover();
        if (self.def_result) |*dr| dr.deinit(gpa);
        self.def_result = null;
        self.pending_def = null;
        self.failure = null;
        self.failure_text_len = 0;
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
        self.dismissSignatureHelp();
        self.dismissHover();
        if (self.def_result) |*dr| dr.deinit(gpa);
        self.def_result = null;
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

    pub fn currentPrefix(self: *const Manager, doc: *const Document, out: *[max_prefix]u8) []const u8 {
        const ctx = self.display_context orelse return "";
        if (ctx.doc != doc or self.items.items.len == 0) return "";
        const sel_idx = @min(self.selected, self.items.items.len - 1);
        const item = self.items.items[sel_idx];
        if (item.primary >= item.edits.len) return "";
        const pe = item.edits[item.primary];
        const caret = doc.cursors.primarySelection().head;
        if (caret <= pe.start or caret - pe.start > out.len) return "";
        const plen = caret - pe.start;
        _ = doc.table.copyRange(pe.start, caret, out[0..plen]);
        return out[0..plen];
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
        self.initial_context = null;
        self.pending_resolve = null;
        self.selected = 0;
        self.is_incomplete = false;
        self.items.clearRetainingCapacity();
        if (self.item_storage) |*storage| storage.deinit();
        self.item_storage = null;
    }

    pub fn dismissSignatureHelp(self: *Manager) void {
        self.pending_sig = null;
        self.sig_help = null;
        self.sig_doc = null;
        if (self.sig_storage) |*s| s.deinit();
        self.sig_storage = null;
    }

    pub fn dismissHover(self: *Manager) void {
        self.pending_hover = null;
        self.hover_info = null;
        self.hover_doc = null;
        if (self.hover_storage) |*s| s.deinit();
        self.hover_storage = null;
    }

    pub fn setLocalHover(self: *Manager, gpa: Allocator, doc: *const Document, offset: usize, range: ByteRange, msg: []const u8) void {
        self.dismissHover();
        if (msg.len == 0) return;
        self.hover_storage = .init(gpa);
        const owned = self.hover_storage.?.allocator();
        const copy = owned.dupe(u8, msg) catch {
            self.dismissHover();
            return;
        };
        self.hover_doc = doc;
        self.hover_info = .{ .text = copy, .range = range, .offset = offset };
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

    fn cancelResolve(self: *Manager, gpa: Allocator) void {
        if (self.pending_resolve) |pr| {
            self.pending_resolve = null;
            if (self.findSession(pr.token)) |session| {
                self.notify(gpa, session.handle, "$/cancelRequest", .{ .id = pr.id }) catch {};
            }
        }
    }

    pub fn clear(self: *Manager, gpa: Allocator) void {
        self.cancelPending(gpa);
        self.cancelResolve(gpa);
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
        const prev_caret = context.caret;
        if (caret > 0 and caret >= prev_caret) {
            if (doc.table.byteAt(caret - 1)) |b| {
                if (!wordByte(b)) {
                    self.hide();
                    return false;
                }
            }
        }
        const caret_line = doc.table.offsetToLineCol(caret).line;
        const line = doc.table.lineRange(caret_line);
        const delta: isize = @as(isize, @intCast(caret)) - @as(isize, @intCast(prev_caret));
        var kept: usize = 0;
        var scores: [max_items]struct { tier: u8, score: i32 } = undefined;
        var prefix_buf: [max_prefix]u8 = undefined;
        const prefix_start = @max(line.start, caret -| max_prefix);
        const prefix_len = doc.table.copyRange(prefix_start, caret, &prefix_buf);
        for (self.items.items) |item| {
            if (item.primary >= item.edits.len) continue;
            var mutable_item = item;
            const pe = &mutable_item.edits[mutable_item.primary];
            if (pe.start < prefix_start or pe.start > caret) continue;
            const match_target = if (item.filter_text.len > 0) item.filter_text else item.label;
            var tier: u8 = 0;
            var score: i32 = 0;
            if (!rankFilter(prefix_buf[0..prefix_len], match_target, caret - pe.start, &tier, &score)) continue;
            scores[kept] = .{ .tier = tier, .score = score };
            const suffix = pe.end -| prev_caret;
            pe.end = @min(caret + suffix, line.end);
            // Shift any additional edits that appear after the previous caret position.
            for (mutable_item.edits, 0..) |*ed, ei| {
                if (ei == mutable_item.primary) continue;
                if (ed.start >= prev_caret) {
                    const ns = @as(isize, @intCast(ed.start)) + delta;
                    const ne = @as(isize, @intCast(ed.end)) + delta;
                    if (ns >= 0 and ne >= ns) {
                        ed.start = @intCast(ns);
                        ed.end = @intCast(ne);
                    }
                }
            }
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
        self.pending_resolve = null;
        self.selected = 0;
        self.display_context = .{
            .doc = doc,
            .token = context.token,
            .revision = doc.table.revision,
            .caret = caret,
        };
        return true;
    }

    pub fn resolveSelected(self: *Manager, gpa: Allocator) void {
        const ctx = self.display_context orelse return;
        if (self.items.items.len == 0 or self.selected >= self.items.items.len) return;
        const item = &self.items.items[self.selected];
        if (item.resolved or item.raw_item.len == 0) return;
        const session = self.findSession(ctx.token) orelse return;
        if (session.phase != .ready or !session.caps.completion_resolve) return;
        if (self.pending_resolve) |pr| {
            if (pr.token == ctx.token and pr.item_index == self.selected and std.mem.eql(u8, pr.item_label, item.label)) return;
            self.cancelResolve(gpa);
        }
        const id = session.nextId();
        self.send(gpa, session.handle, .{
            .jsonrpc = "2.0",
            .id = id,
            .method = "completionItem/resolve",
            .params = Raw{ .bytes = item.raw_item },
        }) catch return;
        self.pending_resolve = .{
            .token = ctx.token,
            .id = id,
            .item_index = self.selected,
            .item_label = item.label,
        };
    }

    pub fn forget(self: *Manager, gpa: Allocator, doc: *Document) void {
        if (self.pending != null and self.pending.?.context.doc == doc) self.clear(gpa);
        if (self.display_context != null and self.display_context.?.doc == doc) self.hide();
        if (self.sig_doc == doc or (self.pending_sig != null and self.pending_sig.?.doc == doc)) self.dismissSignatureHelp();
        if (self.hover_doc == doc or (self.pending_hover != null and self.pending_hover.?.doc == doc)) self.dismissHover();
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

    pub fn flushDoc(self: *Manager, gpa: Allocator, doc: *Document) void {
        const opened = self.findDoc(doc) orelse return;
        if (!opened.opened) return;
        const session = self.findSession(opened.token) orelse return;
        if (session.phase != .ready) return;
        self.flush(gpa, session, opened) catch {};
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
        const opened = self.ensureDoc(gpa, doc, path, workspace, lang, explicit) catch |err| {
            if (err == error.WorkspaceRestricted) return;
            if (explicit) self.failure = lang.kind;
            return err;
        };
        errdefer {
            self.pending = null;
            if (explicit) self.failure = lang.kind;
        }
        const session = self.findSession(opened.token).?;
        self.pending = .{
            .context = .{ .doc = doc, .token = opened.token, .revision = doc.table.revision, .caret = selection.head },
            .trigger = if (trigger) |text| if (text.len == 1) text[0] else null else null,
            .explicit = explicit,
        };
        if (session.phase == .ready) try self.submit(gpa, session, opened);
    }

    pub fn requestSignatureHelp(
        self: *Manager,
        gpa: Allocator,
        doc: *Document,
        workspace: ?[]const u8,
        trigger: ?[]const u8,
        is_retrigger: bool,
    ) void {
        const path = doc.path orelse return;
        const lang = language(path) orelse return;
        if (doc.cursors.items.items.len != 1) return;
        const caret = doc.cursors.primarySelection().head;
        const opened = self.ensureDoc(gpa, doc, path, workspace, lang, false) catch return;
        const session = self.findSession(opened.token) orelse return;
        if (session.phase != .ready or !session.caps.signature_help) return;
        if (self.pending_sig) |ps| {
            self.notify(gpa, session.handle, "$/cancelRequest", .{ .id = ps.id }) catch {};
            self.pending_sig = null;
        }
        const pos = positionAt(&doc.table, caret) orelse return;
        self.open(gpa, session, opened) catch return;
        self.flush(gpa, session, opened) catch return;
        const id = session.nextId();
        const trig_char: ?[]const u8 = if (trigger) |t| if (t.len == 1 and session.caps.hasSigTrigger(t)) t else null else null;
        self.send(gpa, session.handle, .{
            .jsonrpc = "2.0",
            .id = id,
            .method = "textDocument/signatureHelp",
            .params = .{
                .textDocument = .{ .uri = opened.uri },
                .position = pos,
                .context = .{
                    .triggerKind = @as(u8, if (trig_char != null) 2 else 1),
                    .triggerCharacter = trig_char,
                    .isRetrigger = is_retrigger,
                },
            },
        }) catch return;
        self.pending_sig = .{ .token = opened.token, .id = id, .doc = doc, .line = pos.line };
    }

    pub fn requestHover(self: *Manager, gpa: Allocator, doc: *Document, workspace: ?[]const u8, offset: usize) void {
        const path = doc.path orelse return;
        const lang = language(path) orelse return;
        const opened = self.ensureDoc(gpa, doc, path, workspace, lang, false) catch return;
        const session = self.findSession(opened.token) orelse return;
        if (session.phase != .ready or !session.caps.hover) return;
        if (self.pending_hover) |ph| {
            if (ph.token == opened.token and ph.doc == doc and ph.revision == doc.table.revision and ph.offset == offset) return;
            self.notify(gpa, session.handle, "$/cancelRequest", .{ .id = ph.id }) catch {};
            self.pending_hover = null;
        }
        const pos = positionAt(&doc.table, offset) orelse return;
        self.open(gpa, session, opened) catch return;
        self.flush(gpa, session, opened) catch return;
        const id = session.nextId();
        self.send(gpa, session.handle, .{
            .jsonrpc = "2.0",
            .id = id,
            .method = "textDocument/hover",
            .params = .{
                .textDocument = .{ .uri = opened.uri },
                .position = pos,
            },
        }) catch return;
        self.pending_hover = .{ .token = opened.token, .id = id, .doc = doc, .revision = doc.table.revision, .offset = offset };
    }

    pub fn requestDefinition(self: *Manager, gpa: Allocator, doc: *Document, workspace: ?[]const u8, offset: usize, explicit: bool) void {
        const path = doc.path orelse return;
        const lang = language(path) orelse return;
        const opened = self.ensureDoc(gpa, doc, path, workspace, lang, explicit) catch return;
        const session = self.findSession(opened.token) orelse return;
        if (session.phase != .ready or !session.caps.definition) {
            if (explicit) {
                if (self.def_result) |*dr| dr.deinit(gpa);
                self.def_result = .{ .path = &.{}, .line = 0, .character = 0, .empty_explicit = true };
            }
            return;
        }
        if (self.pending_def) |pd| {
            if (self.findSession(pd.token)) |ps| {
                self.notify(gpa, ps.handle, "$/cancelRequest", .{ .id = pd.id }) catch {};
            }
            self.pending_def = null;
        }
        const pos = positionAt(&doc.table, offset) orelse return;
        self.open(gpa, session, opened) catch return;
        self.flush(gpa, session, opened) catch return;
        const id = session.nextId();
        self.send(gpa, session.handle, .{
            .jsonrpc = "2.0",
            .id = id,
            .method = "textDocument/definition",
            .params = .{
                .textDocument = .{ .uri = opened.uri },
                .position = pos,
            },
        }) catch return;
        self.pending_def = .{ .token = opened.token, .id = id, .explicit = explicit };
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
            if (envelope.id) |id| {
                self.answer(gpa, tmp, session, method, id, envelope.params) catch {};
                return false;
            }
            if (std.mem.eql(u8, method, "textDocument/publishDiagnostics")) {
                if (envelope.params) |params| {
                    return self.handleDiagnostics(gpa, tmp, token, params, active_doc);
                }
            }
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
                if (self.pending) |pending| {
                    if (pending.context.token == token and id == (pending.id orelse 0)) {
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
                        if (self.items.items.len != 0) self.resolveSelected(gpa);
                        return self.items.items.len != 0 or had_items;
                    }
                }
                if (self.pending_resolve) |pr| {
                    if (pr.token == token and id == pr.id) {
                        self.pending_resolve = null;
                        const result = envelope.result orelse return false;
                        return self.applyResolvedItem(tmp, pr, result);
                    }
                }
                if (self.pending_sig) |ps| {
                    if (ps.token == token and id == ps.id) {
                        self.pending_sig = null;
                        const doc = active_doc orelse return false;
                        if (ps.doc != doc or doc.cursors.items.items.len != 1) return false;
                        const cur_line = doc.table.offsetToLineCol(doc.cursors.primarySelection().head).line;
                        if (cur_line != ps.line) return false;
                        const had_sig = self.sig_help != null;
                        const result = envelope.result orelse {
                            self.dismissSignatureHelp();
                            return had_sig;
                        };
                        return self.showSignatureHelp(gpa, tmp, result, doc, cur_line) or had_sig;
                    }
                }
                if (self.pending_hover) |ph| {
                    if (ph.token == token and id == ph.id) {
                        self.pending_hover = null;
                        const doc = active_doc orelse return false;
                        if (ph.doc != doc or ph.revision != doc.table.revision) return false;
                        const result = envelope.result orelse return false;
                        return self.showHover(gpa, tmp, result, doc, ph.offset);
                    }
                }
                if (self.pending_def) |pd| {
                    if (pd.token == token and id == pd.id) {
                        self.pending_def = null;
                        if (self.def_result) |*dr| dr.deinit(gpa);
                        self.def_result = null;
                        if (envelope.result) |raw| {
                            if (parseDefinition(gpa, tmp, raw)) |target| {
                                self.def_result = target;
                                return true;
                            } else |_| {}
                        }
                        if (pd.explicit) {
                            self.def_result = .{ .path = &.{}, .line = 0, .character = 0, .empty_explicit = true };
                            return true;
                        }
                        return false;
                    }
                }
                return false;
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

    fn diagnosticFallbackSource(self: *const Manager, token: u32, buf: *[32]u8) []const u8 {
        const session = self.findSessionConst(token) orelse return "";
        if (!builtin.is_test) {
            const n = lspServerName(session.handle, buf);
            if (n > 0) return buf[0..@min(n, buf.len)];
        }
        return session.kind.shortLabel();
    }

    fn handleDiagnostics(self: *Manager, gpa: Allocator, tmp: Allocator, token: u32, params: []const u8, active_doc: ?*Document) bool {
        const fields = objectFields(tmp, params, struct { uri: ?[]const u8 = null, diagnostics: ?[]const u8 = null }) catch return false;
        const uri = optionalString(tmp, fields.uri, 4096) orelse return false;
        const opened = self.findDocByUri(tmp, token, uri) orelse return false;
        const diags_raw = fields.diagnostics orelse return false;

        if (opened.diag_arena) |*a| a.deinit();
        opened.diag_arena = .init(gpa);
        opened.diagnostics.clearRetainingCapacity();
        opened.error_count = 0;
        opened.warning_count = 0;

        var fallback_buf: [32]u8 = undefined;
        const fallback_source = self.diagnosticFallbackSource(token, &fallback_buf);

        const arena = opened.diag_arena.?.allocator();
        var json = Json.init(tmp, diags_raw);
        json.bind();
        defer json.scanner.deinit();
        if (!(json.take(.array_begin) catch return false)) return false;

        var positions: PositionCache = .{ .table = &opened.doc.table };
        var count: usize = 0;
        while (count < max_diagnostics) : (count += 1) {
            if (json.take(.array_end) catch true) break;
            const raw = json.value(true) catch break;
            if (raw.len == 0 or raw[0] != '{') continue;
            const df = objectFields(tmp, raw, struct {
                range: ?[]const u8 = null,
                severity: ?[]const u8 = null,
                source: ?[]const u8 = null,
                message: ?[]const u8 = null,
            }) catch continue;
            const range_wire = parseRange(tmp, df.range orelse continue) catch continue orelse continue;
            const br = positions.range(range_wire) orelse continue;
            const msg_raw = optionalString(tmp, df.message, 512) orelse continue;
            const msg_clean = cleanDetail(msg_raw);
            if (msg_clean.len == 0) continue;
            const src_raw = optionalString(tmp, df.source, 64) orelse "";
            const src_clean = cleanDetail(src_raw);
            const src_effective = if (src_clean.len > 0) src_clean else fallback_source;
            const sev: u8 = @intCast(@min(optionalUInt(df.severity) orelse 1, 4));
            const owned_msg = arena.dupe(u8, msg_clean) catch break;
            const owned_src = if (src_effective.len > 0) (arena.dupe(u8, src_effective) catch break) else "";
            opened.diagnostics.append(gpa, .{
                .start = br.start,
                .end = br.end,
                .line = @intCast(range_wire.start.line),
                .severity = sev,
                .source = owned_src,
                .message = owned_msg,
            }) catch break;
            if (sev == 1) opened.error_count +|= 1 else if (sev == 2) opened.warning_count +|= 1;
        }
        const Cmp = struct {
            fn less(_: void, a: Diagnostic, b: Diagnostic) bool {
                if (a.start != b.start) return a.start < b.start;
                return a.severity < b.severity;
            }
        };
        std.mem.sort(Diagnostic, opened.diagnostics.items, {}, Cmp.less);
        return active_doc != null and opened.doc == active_doc.?;
    }

    fn applyResolvedItem(self: *Manager, tmp: Allocator, pr: PendingResolve, result: []const u8) bool {
        const ctx = self.display_context orelse return false;
        if (ctx.token != pr.token or pr.item_index >= self.items.items.len) return false;
        const item = &self.items.items[pr.item_index];
        if (!std.mem.eql(u8, item.label, pr.item_label)) return false;
        const storage = &(self.item_storage orelse return false);
        const owned = storage.allocator();

        if (result.len == 0 or result[0] != '{') return false;
        const fields = objectFields(tmp, result, struct {
            detail: ?[]const u8 = null,
            documentation: ?[]const u8 = null,
            additionalTextEdits: ?[]const u8 = null,
        }) catch return false;

        var changed = false;
        if (optionalString(tmp, fields.detail, 160)) |d| {
            const clean = cleanDetail(d);
            if (clean.len > 0 and !std.mem.eql(u8, clean, item.label) and !(item.kind == 14 and std.mem.eql(u8, clean, "keyword"))) {
                if (!std.mem.eql(u8, clean, item.detail)) {
                    if (owned.dupe(u8, clean)) |dup| {
                        item.detail = dup;
                        changed = true;
                    } else |_| {}
                }
            }
        }
        if (fields.documentation) |doc_raw| {
            if (extractDocString(tmp, doc_raw)) |doc_text| {
                const cleaned = snippet.cleanMarkdown(owned, doc_text, 1024) catch "";
                if (cleaned.len > 0 and !std.mem.eql(u8, cleaned, item.documentation)) {
                    item.documentation = cleaned;
                    changed = true;
                }
            }
        }
        if (fields.additionalTextEdits) |extra| {
            if (item.edits.len == 1 and ctx.doc.table.revision == (self.initial_context orelse ctx).revision) {
                var cand: Candidate = .{
                    .kind = item.kind,
                    .insert_format = item.insert_format,
                    .deprecated = item.deprecated,
                    .tier = 0,
                    .preselect = false,
                    .score = 0,
                    .label = item.label,
                    .label_detail = item.label_detail,
                    .detail = item.detail,
                    .documentation = item.documentation,
                    .filter_text = item.filter_text,
                    .sort_text = "",
                    .raw_item = "",
                    .edit_count = 1,
                    .primary = 0,
                    .edits = undefined,
                };
                cand.edits[0] = item.edits[0];
                var positions: PositionCache = .{ .table = &ctx.doc.table };
                if (addEdits(tmp, &positions, extra, &cand) catch false) {
                    if (cand.edit_count > 1) {
                        if (owned.dupe(Edit, cand.edits[0..cand.edit_count])) |new_edits| {
                            var ok = true;
                            for (new_edits, 0..) |*ed, ei| {
                                if (ei == cand.primary) continue;
                                ed.text = owned.dupe(u8, ed.text) catch {
                                    ok = false;
                                    break;
                                };
                            }
                            if (ok) {
                                item.edits = new_edits;
                                item.primary = cand.primary;
                                changed = true;
                            }
                        } else |_| {}
                    }
                }
            }
        }
        item.resolved = true;
        return changed;
    }

    fn showSignatureHelp(self: *Manager, gpa: Allocator, tmp: Allocator, result: []const u8, doc: *const Document, line: usize) bool {
        self.dismissSignatureHelp();
        if (result.len == 0 or result[0] != '{') return false;
        const fields = objectFields(tmp, result, struct {
            signatures: ?[]const u8 = null,
            activeSignature: ?[]const u8 = null,
            activeParameter: ?[]const u8 = null,
        }) catch return false;
        const sigs_raw = fields.signatures orelse return false;
        var json = Json.init(tmp, sigs_raw);
        json.bind();
        defer json.scanner.deinit();
        if (!(json.take(.array_begin) catch return false)) return false;

        self.sig_storage = .init(gpa);
        errdefer self.dismissSignatureHelp();
        const owned = self.sig_storage.?.allocator();

        var sigs: std.ArrayList(SignatureItem) = .empty;
        while (sigs.items.len < 12) {
            if (json.take(.array_end) catch true) break;
            const raw = json.value(true) catch break;
            if (raw.len == 0 or raw[0] != '{') continue;
            const sf = objectFields(tmp, raw, struct {
                label: ?[]const u8 = null,
                documentation: ?[]const u8 = null,
                parameters: ?[]const u8 = null,
                activeParameter: ?[]const u8 = null,
            }) catch continue;
            const label_raw = optionalString(tmp, sf.label, 512) orelse continue;
            const label = cleanDetail(label_raw);
            if (label.len == 0) continue;
            const owned_label = owned.dupe(u8, label) catch continue;
            var doc_str: []const u8 = "";
            if (sf.documentation) |dr| {
                if (extractDocString(tmp, dr)) |dt| {
                    doc_str = snippet.cleanMarkdown(owned, dt, 384) catch "";
                }
            }
            var params_list: std.ArrayList(ParamSpan) = .empty;
            if (sf.parameters) |pr| {
                parseSigParams(tmp, owned, owned_label, pr, &params_list) catch {};
            }
            const item_active_p: ?u32 = if (optionalUInt(sf.activeParameter)) |ap| @intCast(ap) else null;
            sigs.append(owned, .{
                .label = owned_label,
                .documentation = doc_str,
                .params = params_list.items,
                .active_param = item_active_p,
            }) catch break;
        }
        if (sigs.items.len == 0) {
            self.dismissSignatureHelp();
            return false;
        }
        const active_sig = @min(optionalUInt(fields.activeSignature) orelse 0, sigs.items.len - 1);
        const top_param = optionalUInt(fields.activeParameter);
        const active_param: usize = sigs.items[active_sig].active_param orelse (top_param orelse 0);
        self.sig_help = .{
            .signatures = sigs.items,
            .active_signature = active_sig,
            .active_parameter = active_param,
        };
        self.sig_doc = doc;
        self.sig_line = line;
        return true;
    }

    fn showHover(self: *Manager, gpa: Allocator, tmp: Allocator, result: []const u8, doc: *const Document, offset: usize) bool {
        if (result.len == 0 or result[0] == 'n') return false;
        if (result[0] != '{') return false;
        const fields = objectFields(tmp, result, struct {
            contents: ?[]const u8 = null,
            range: ?[]const u8 = null,
        }) catch return false;
        const contents = fields.contents orelse return false;
        const raw_text = extractHoverContents(tmp, contents) orelse return false;
        if (raw_text.len == 0) return false;

        self.dismissHover();
        self.hover_storage = .init(gpa);
        const owned = self.hover_storage.?.allocator();
        const cleaned = snippet.cleanMarkdown(owned, raw_text, 2048) catch {
            self.dismissHover();
            return false;
        };
        if (cleaned.len == 0) {
            self.dismissHover();
            return false;
        }
        var br: ?ByteRange = null;
        if (fields.range) |rw| {
            if (parseRange(tmp, rw) catch null) |r| {
                var positions: PositionCache = .{ .table = &doc.table };
                br = positions.range(r);
            }
        }
        if (br == null) {
            const lc = doc.table.offsetToLineCol(offset);
            const line_r = doc.table.lineRange(lc.line);
            br = fallbackRange(&doc.table, line_r.start, line_r.end, offset);
        }
        self.hover_doc = doc;
        self.hover_info = .{ .text = cleaned, .range = br.?, .offset = offset };
        return true;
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

    fn findDocByUri(self: *Manager, tmp: Allocator, token: u32, uri: []const u8) ?*OpenDoc {
        for (self.docs.items) |opened| {
            if (opened.token == token and std.ascii.eqlIgnoreCase(opened.uri, uri)) return opened;
        }
        const path = uriToWindowsPath(tmp, uri) catch return null;
        for (self.docs.items) |opened| {
            if (opened.token == token and std.ascii.eqlIgnoreCase(opened.path_lower, path)) return opened;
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
        if (doc.usesLargeFileMode()) return error.WorkspaceRestricted;
        const trust = self.trust orelse return error.WorkspaceRestricted;
        trust.ensureLoaded(gpa);
        var scratch: trust_mod.Paths = .{};
        const granted = try trust.authorize(workspace, path, false, &scratch);
        if (self.findDoc(doc)) |opened| {
            if (sameWorkspace(opened.workspace, granted.folder) and std.mem.eql(u8, opened.path_lower, granted.path)) return opened;
            self.forget(gpa, doc);
        }
        const absolute = granted.path;
        const uri = try fileUri(gpa, absolute);
        errdefer gpa.free(uri);
        const path_lower = try gpa.dupe(u8, absolute);
        errdefer gpa.free(path_lower);
        const workspace_copy = try gpa.dupe(u8, granted.folder);
        errdefer gpa.free(workspace_copy);
        const opened = try gpa.create(OpenDoc);
        errdefer gpa.destroy(opened);
        try self.docs.ensureUnusedCapacity(gpa, 1);
        const token = try self.ensureSession(gpa, lang.kind, granted, explicit);
        opened.* = .{
            .doc = doc,
            .token = token,
            .uri = uri,
            .path_lower = path_lower,
            .workspace = workspace_copy,
            .language_id = lang.id,
            .gpa = gpa,
        };
        self.docs.appendAssumeCapacity(opened);
        return opened;
    }

    fn ensureSession(self: *Manager, gpa: Allocator, kind: ServerKind, granted: trust_mod.Authorization, explicit: bool) !u32 {
        const base_dir = std.fs.path.dirnameWindows(granted.path) orelse return error.InvalidPath;
        const root = findProjectRoot(base_dir, granted.folder, kind);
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
        const handle = lspStart(@backingInt(kind), token, root, self.workspace_tools, self.search_paths[0..self.search_paths_len]) orelse return error.LanguageServerStartFailed;
        errdefer lspStop(handle);
        const zig_exe = if (kind == .zig) try formatter.zigOverride(gpa) else null;
        defer if (zig_exe) |exe| gpa.free(exe);
        const InitOptions = struct {
            disableAutomaticTypingAcquisition: ?bool = null,
            zig_exe_path: ?[]const u8 = null,
        };
        const options: ?InitOptions = if (kind == .typescript)
            .{ .disableAutomaticTypingAcquisition = true }
        else if (zig_exe) |exe|
            .{ .zig_exe_path = exe }
        else
            null;
        try self.send(gpa, handle, .{
            .jsonrpc = "2.0",
            .id = initialize_id,
            .method = "initialize",
            .params = .{
                .processId = ExplicitNull{},
                .clientInfo = .{ .name = "Sweep" },
                .rootUri = root_uri,
                .initializationOptions = options,
                .workspaceFolders = &.{.{ .uri = root_uri, .name = folderName(root) }},
                .capabilities = .{
                    .general = .{ .positionEncodings = &.{"utf-16"} },
                    .workspace = .{ .workspaceFolders = true, .configuration = true },
                    .textDocument = .{
                        .synchronization = .{ .didSave = true },
                        .completion = .{
                            .completionItem = .{
                                .snippetSupport = true,
                                .insertReplaceSupport = true,
                                .labelDetailsSupport = true,
                                .deprecatedSupport = true,
                                .documentationFormat = &.{ "markdown", "plaintext" },
                                .resolveSupport = .{ .properties = &.{ "documentation", "detail", "additionalTextEdits" } },
                            },
                        },
                        .signatureHelp = .{
                            .signatureInformation = .{
                                .documentationFormat = &.{ "markdown", "plaintext" },
                                .parameterInformation = .{ .labelOffsetSupport = true },
                                .activeParameterSupport = true,
                            },
                        },
                        .hover = .{ .contentFormat = &.{ "markdown", "plaintext" } },
                        .definition = .{ .linkSupport = true },
                        .publishDiagnostics = .{ .relatedInformation = false },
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
        if (self.pending_resolve) |pr| {
            if (pr.token == token) self.pending_resolve = null;
        }
        if (self.pending_sig) |ps| {
            if (ps.token == token) self.dismissSignatureHelp();
        }
        if (self.pending_hover) |ph| {
            if (ph.token == token) self.dismissHover();
        }
        if (self.pending_def) |pd| {
            if (pd.token == token) self.pending_def = null;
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
                if (session.kind == .cpp and ch == '>') {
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
        const id = session.nextId();
        try self.send(gpa, session.handle, .{
            .jsonrpc = "2.0",
            .id = id,
            .method = "textDocument/completion",
            .params = .{
                .textDocument = .{ .uri = opened.uri },
                .position = position,
                .context = .{ .triggerKind = @as(u8, if (trigger) 2 else 1), .triggerCharacter = if (trigger) trigger_text else null },
            },
        });
        pending.id = id;
    }

    fn open(self: *Manager, gpa: Allocator, session: *Session, opened: *OpenDoc) !void {
        if (opened.opened) return;
        const doc = opened.doc;
        if (doc.usesLargeFileMode()) return error.DocumentTooLarge;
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
        if (opened.doc.usesLargeFileMode()) return error.DocumentTooLarge;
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
        } else if (std.mem.eql(u8, method, "window/workDoneProgress/create") or
            std.mem.eql(u8, method, "window/showMessageRequest") or
            std.mem.eql(u8, method, "client/registerCapability") or
            std.mem.eql(u8, method, "client/unregisterCapability"))
        {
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
        if (!lspSend(handle, bytes)) return error.LanguageServerSendFailed;
    }

    fn show(self: *Manager, gpa: Allocator, tmp: Allocator, result: []const u8, doc: *const Document, context: Context) !void {
        var parsed: Ranked = .{};
        var is_incomplete = false;
        try bestCompletions(tmp, result, &doc.table, context.caret, &parsed, &is_incomplete);
        self.hide();
        if (parsed.len == 0) return;
        self.is_incomplete = is_incomplete;
        self.item_storage = .init(gpa);
        const owned = if (self.item_storage) |*storage| storage.allocator() else unreachable;
        try self.items.ensureUnusedCapacity(gpa, parsed.len);
        var text_bytes: usize = 0;
        for (parsed.order[0..parsed.len]) |slot| {
            const candidate = &parsed.items[slot];
            var needed = candidate.label.len + candidate.label_detail.len + candidate.detail.len + candidate.documentation.len + candidate.filter_text.len;
            for (candidate.edits[0..candidate.edit_count]) |edit| needed += edit.text.len;
            if (needed > max_retained_text - text_bytes) continue;
            const edits = try owned.dupe(Edit, candidate.edits[0..candidate.edit_count]);
            for (edits) |*edit| edit.text = try owned.dupe(u8, edit.text);
            const raw_copy = if (candidate.raw_item.len > 0 and candidate.raw_item.len <= 8192 and text_bytes + needed + candidate.raw_item.len <= max_retained_text)
                try owned.dupe(u8, candidate.raw_item)
            else
                "";
            self.items.appendAssumeCapacity(.{
                .kind = candidate.kind,
                .insert_format = candidate.insert_format,
                .deprecated = candidate.deprecated,
                .resolved = candidate.documentation.len != 0,
                .label = try owned.dupe(u8, candidate.label),
                .label_detail = if (candidate.label_detail.len != 0) try owned.dupe(u8, candidate.label_detail) else "",
                .detail = if (candidate.detail.len != 0) try owned.dupe(u8, candidate.detail) else "",
                .documentation = if (candidate.documentation.len != 0) try owned.dupe(u8, candidate.documentation) else "",
                .filter_text = if (candidate.filter_text.len != 0) try owned.dupe(u8, candidate.filter_text) else "",
                .raw_item = raw_copy,
                .edits = edits,
                .primary = candidate.primary,
            });
            text_bytes += needed + raw_copy.len;
        }
        self.display_context = context;
        self.initial_context = context;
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

pub fn utf16ToOffset(table: *const PieceTable, line: usize, character: usize) ?usize {
    var cache: PositionCache = .{ .table = table };
    return cache.offset(.{ .line = line, .character = character });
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

fn sameWorkspace(a: ?[]const u8, b: []const u8) bool {
    return trust_mod.sameFolder(a orelse return false, b);
}

fn sameRoot(a: []const u8, b: []const u8) bool {
    return trust_mod.sameFolder(a, b);
}
fn hasMarker(dir: []const u8, marker: []const u8) bool {
    var buf: [4096]u8 = undefined;
    const trimmed = std.mem.trimEnd(u8, dir, "\\");
    if (trimmed.len + 1 + marker.len > buf.len) return false;
    @memcpy(buf[0..trimmed.len], trimmed);
    buf[trimmed.len] = '\\';
    @memcpy(buf[trimmed.len + 1 ..][0..marker.len], marker);
    const total = trimmed.len + 1 + marker.len;
    return lspPathExists(buf[0..total]);
}

fn hasLanguageMarker(dir: []const u8, kind: ServerKind) bool {
    const markers: []const []const u8 = switch (kind) {
        .typescript => &.{ "tsconfig.json", "jsconfig.json", "package.json" },
        .python => &.{ "pyrightconfig.json", "pyproject.toml", "setup.py" },
        .zig => &.{ "build.zig", "build.zig.zon" },
        .cpp => &.{ "compile_commands.json", ".clangd", "compile_flags.txt", "CMakeLists.txt" },
        .java => &.{ "pom.xml", "build.gradle", "build.gradle.kts" },
        .rust => &.{ "Cargo.toml", "rust-project.json" },
        .go => &.{ "go.work", "go.mod" },
        .lua => &.{ ".luarc.json", ".luarc.jsonc", "stylua.toml" },
        .json => &.{ "package.json", "tsconfig.json" },
        .html, .css => &.{"package.json"},
        .svelte => &.{ "svelte.config.js", "svelte.config.mjs", "svelte.config.cjs", "svelte.config.ts", "package.json" },
    };
    for (markers) |marker| {
        if (hasMarker(dir, marker)) return true;
    }
    return false;
}

fn findProjectRoot(base_dir: []const u8, ceiling: []const u8, kind: ServerKind) []const u8 {
    var cur = base_dir;
    for (0..16) |_| {
        if (sameRoot(cur, ceiling)) return ceiling;
        if (!trust_mod.containsPath(ceiling, cur)) break;
        if (hasLanguageMarker(cur, kind)) return cur;
        cur = std.fs.path.dirnameWindows(cur) orelse break;
    }
    return ceiling;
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

pub fn uriToWindowsPath(gpa: Allocator, uri: []const u8) ![]u8 {
    if (!std.ascii.startsWithIgnoreCase(uri, "file://")) return error.InvalidUri;
    var rest = uri[7..];
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);

    if (rest.len > 0 and rest[0] == '/') {
        rest = rest[1..];
    } else if (rest.len > 0) {
        try buf.appendSlice(gpa, "\\\\");
    }

    var i: usize = 0;
    while (i < rest.len) {
        if (rest[i] == '%') {
            if (i + 2 >= rest.len) return error.InvalidUri;
            const hi = hexVal(rest[i + 1]) orelse return error.InvalidUri;
            const lo = hexVal(rest[i + 2]) orelse return error.InvalidUri;
            const byte = (hi << 4) | lo;
            if (byte == 0) return error.InvalidUri;
            try buf.append(gpa, if (byte == '/') '\\' else byte);
            i += 3;
        } else {
            const byte = rest[i];
            if (byte == 0) return error.InvalidUri;
            try buf.append(gpa, if (byte == '/') '\\' else byte);
            i += 1;
        }
    }
    if (!std.unicode.utf8ValidateSlice(buf.items)) return error.InvalidUri;
    if (std.mem.startsWith(u8, buf.items, "\\\\.\\") or std.mem.startsWith(u8, buf.items, "\\\\?\\")) {
        return error.InvalidUri;
    }
    const items = buf.items;
    const is_drive = items.len >= 3 and std.ascii.isAlphabetic(items[0]) and items[1] == ':' and items[2] == '\\';
    const is_unc = items.len >= 5 and std.mem.startsWith(u8, items, "\\\\");
    if (!is_drive and !is_unc) return error.InvalidUri;
    return buf.toOwnedSlice(gpa);
}

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'A'...'F' => c - 'A' + 10,
        'a'...'f' => c - 'a' + 10,
        else => null,
    };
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
    var skip_params = false;
    while (try json.key()) |key| {
        if (std.mem.eql(u8, key, "id")) {
            switch (try json.peek()) {
                .string, .number => result.id = try json.value(true),
                else => _ = try json.value(false),
            }
        } else if (std.mem.eql(u8, key, "method")) {
            result.method = jsonString(tmp, try json.value(true), 256);
            if (result.method) |method| {
                if (std.mem.eql(u8, method, "window/logMessage") or
                    std.mem.eql(u8, method, "$/progress") or
                    std.mem.eql(u8, method, "telemetry/event")) return .{};
                if (std.mem.eql(u8, method, "textDocument/publishDiagnostics") and bytes.len > 512 * 1024) {
                    skip_params = true;
                }
            }
        } else if (std.mem.eql(u8, key, "result")) {
            result.result = try json.value(true);
        } else if (std.mem.eql(u8, key, "error")) {
            result.failure = try json.value(true);
        } else if (std.mem.eql(u8, key, "params")) {
            result.params = try json.value(!skip_params);
        } else {
            _ = try json.value(false);
        }
    }
    if (skip_params) return .{};
    return result;
}

fn jsonString(tmp: Allocator, raw: []const u8, limit: usize) ?[]const u8 {
    if (raw.len < 2 or raw.len > limit * 6 + 2 or raw[0] != '"' or raw[raw.len - 1] != '"') return null;
    const body = raw[1 .. raw.len - 1];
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

fn parseTriggerList(gpa: Allocator, tmp: Allocator, raw: []const u8, list: *std.ArrayList([]u8)) !void {
    var json = Json.init(tmp, raw);
    json.bind();
    defer json.scanner.deinit();
    if (!try json.take(.array_begin)) return;
    while (!try json.take(.array_end)) {
        const trigger = jsonString(tmp, try json.value(true), 8) orelse continue;
        if (trigger.len == 0 or list.items.len >= 32) continue;
        const owned = try gpa.dupe(u8, trigger);
        errdefer gpa.free(owned);
        try list.append(gpa, owned);
    }
}

fn providerEnabled(raw: ?[]const u8) bool {
    const v = raw orelse return false;
    return v.len > 0 and (std.mem.eql(u8, v, "true") or v[0] == '{');
}

fn parseCapabilities(gpa: Allocator, tmp: Allocator, result: []const u8) !Capabilities {
    const outer = try objectFields(tmp, result, struct { capabilities: ?[]const u8 = null });
    const fields = try objectFields(tmp, outer.capabilities orelse return error.InvalidCapabilities, struct {
        positionEncoding: ?[]const u8 = null,
        textDocumentSync: ?[]const u8 = null,
        completionProvider: ?[]const u8 = null,
        signatureHelpProvider: ?[]const u8 = null,
        hoverProvider: ?[]const u8 = null,
        definitionProvider: ?[]const u8 = null,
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
        if (raw[0] == '{') {
            caps.completion = true;
            const completion = try objectFields(tmp, raw, struct {
                triggerCharacters: ?[]const u8 = null,
                resolveProvider: ?[]const u8 = null,
            });
            caps.completion_resolve = isTrue(completion.resolveProvider);
            if (completion.triggerCharacters) |triggers| {
                try parseTriggerList(gpa, tmp, triggers, &caps.triggers);
            }
        }
    }
    if (fields.signatureHelpProvider) |raw| {
        if (raw[0] == '{') {
            caps.signature_help = true;
            const sh = try objectFields(tmp, raw, struct {
                triggerCharacters: ?[]const u8 = null,
                retriggerCharacters: ?[]const u8 = null,
            });
            if (sh.triggerCharacters) |triggers| {
                try parseTriggerList(gpa, tmp, triggers, &caps.sig_triggers);
            }
            if (sh.retriggerCharacters) |retriggers| {
                try parseTriggerList(gpa, tmp, retriggers, &caps.sig_retriggers);
            }
        }
    }
    caps.hover = providerEnabled(fields.hoverProvider);
    caps.definition = providerEnabled(fields.definitionProvider);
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
    insert_format: u8,
    deprecated: bool,
    tier: u8,
    preselect: bool,
    score: i32,
    label: []const u8,
    label_detail: []const u8,
    detail: []const u8,
    documentation: []const u8,
    filter_text: []const u8,
    sort_text: []const u8,
    raw_item: []const u8,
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
        entry.* = candidate.*;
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

fn extractDocString(tmp: Allocator, raw: []const u8) ?[]const u8 {
    if (raw.len == 0) return null;
    if (raw[0] == '"') return jsonString(tmp, raw, 4096);
    if (raw[0] == '{') {
        const fields = objectFields(tmp, raw, struct { value: ?[]const u8 = null }) catch return null;
        return optionalString(tmp, fields.value, 4096);
    }
    return null;
}

fn extractHoverContents(tmp: Allocator, raw: []const u8) ?[]const u8 {
    if (raw.len == 0) return null;
    if (raw[0] == '"') return jsonString(tmp, raw, 8192);
    if (raw[0] == '{') {
        const fields = objectFields(tmp, raw, struct { value: ?[]const u8 = null }) catch return null;
        return optionalString(tmp, fields.value, 8192);
    }
    if (raw[0] == '[') {
        var json = Json.init(tmp, raw);
        json.bind();
        defer json.scanner.deinit();
        if (!(json.take(.array_begin) catch return null)) return null;
        var combined: std.ArrayList(u8) = .empty;
        while (!(json.take(.array_end) catch true)) {
            const elem = json.value(true) catch break;
            const part = extractHoverContents(tmp, elem) orelse continue;
            if (part.len == 0) continue;
            if (combined.items.len > 0) combined.appendSlice(tmp, "\n\n") catch break;
            combined.appendSlice(tmp, part) catch break;
            if (combined.items.len >= 4096) break;
        }
        return if (combined.items.len > 0) combined.items else null;
    }
    return null;
}

fn parseSigParams(
    tmp: Allocator,
    owned: Allocator,
    sig_label: []const u8,
    raw: []const u8,
    out: *std.ArrayList(ParamSpan),
) !void {
    var json = Json.init(tmp, raw);
    json.bind();
    defer json.scanner.deinit();
    if (!try json.take(.array_begin)) return;
    while (!try json.take(.array_end)) {
        if (out.items.len >= 24) break;
        const p_raw = try json.value(true);
        if (p_raw.len == 0 or p_raw[0] != '{') continue;
        const pf = objectFields(tmp, p_raw, struct { label: ?[]const u8 = null }) catch continue;
        const lbl = pf.label orelse continue;
        if (lbl.len > 0 and lbl[0] == '[') {
            var arr = Json.init(tmp, lbl);
            arr.bind();
            defer arr.scanner.deinit();
            if (!(arr.take(.array_begin) catch continue)) continue;
            const p0 = optionalUInt(arr.value(true) catch null) orelse continue;
            const p1 = optionalUInt(arr.value(true) catch null) orelse continue;
            const b0 = utf16UnitToByte(sig_label, p0);
            const b1 = utf16UnitToByte(sig_label, p1);
            if (b1 > b0) try out.append(owned, .{ .start = @intCast(b0), .end = @intCast(b1) });
        } else if (lbl.len > 0 and lbl[0] == '"') {
            const sub = jsonString(tmp, lbl, 256) orelse continue;
            if (sub.len == 0) continue;
            if (std.mem.indexOf(u8, sig_label, sub)) |idx| {
                try out.append(owned, .{ .start = @intCast(idx), .end = @intCast(idx + sub.len) });
            }
        }
    }
}

fn utf16UnitToByte(utf8: []const u8, target_units: usize) usize {
    var units: usize = 0;
    var i: usize = 0;
    while (i < utf8.len) {
        if (units >= target_units) return i;
        const b = utf8[i];
        if (!isContinuation(b)) {
            units += if (b >= 0xF0) @as(usize, 2) else 1;
        }
        i += 1;
    }
    return utf8.len;
}

fn parseDefinition(gpa: Allocator, tmp: Allocator, raw: []const u8) !?DefinitionTarget {
    if (raw.len == 0 or raw[0] == 'n') return null;
    const obj = if (raw[0] == '[') blk: {
        var json = Json.init(tmp, raw);
        json.bind();
        defer json.scanner.deinit();
        if (!try json.take(.array_begin)) return null;
        if (try json.take(.array_end)) return null;
        break :blk try json.value(true);
    } else raw;
    if (obj.len == 0 or obj[0] != '{') return null;
    const fields = try objectFields(tmp, obj, struct {
        uri: ?[]const u8 = null,
        range: ?[]const u8 = null,
        targetUri: ?[]const u8 = null,
        targetSelectionRange: ?[]const u8 = null,
        targetRange: ?[]const u8 = null,
    });
    const uri_raw = fields.targetUri orelse fields.uri orelse return null;
    const uri = jsonString(tmp, uri_raw, 4096) orelse return null;
    const range_raw = fields.targetSelectionRange orelse fields.targetRange orelse fields.range orelse return null;
    const range = try parseRange(tmp, range_raw) orelse return null;
    const path = try uriToWindowsPath(gpa, uri);
    return .{
        .path = path,
        .line = range.start.line,
        .character = range.start.character,
        .empty_explicit = false,
    };
}

const DefaultEdit = struct {
    range: ?ByteRange = null,
    format: usize = 1,
};

fn bestCompletions(
    tmp: Allocator,
    response: []const u8,
    table: *const PieceTable,
    caret: usize,
    ranked: *Ranked,
    out_incomplete: *bool,
) !void {
    out_incomplete.* = false;
    var positions: PositionCache = .{ .table = table };
    const caret_position = positionAt(table, caret) orelse return error.InvalidPosition;
    const line = table.lineRange(caret_position.line);
    var defaults: DefaultEdit = .{};
    const array = switch (response[0]) {
        'n' => return,
        '[' => response,
        '{' => blk: {
            const list = try objectFields(tmp, response, struct {
                isIncomplete: ?[]const u8 = null,
                items: ?[]const u8 = null,
                itemDefaults: ?[]const u8 = null,
            });
            out_incomplete.* = isTrue(list.isIncomplete);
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
            documentation: ?[]const u8 = null,
            deprecated: ?[]const u8 = null,
            tags: ?[]const u8 = null,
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
        var label = cleanLabel(raw_label);
        if (label.len == 0 or std.mem.indexOfAny(u8, label, "\x00\r\n") != null) continue;
        const format = optionalUInt(fields.insertTextFormat) orelse defaults.format;
        if (format != 1 and format != 2) continue;
        const kind: u8 = @intCast(@min(optionalUInt(fields.kind) orelse 0, 255));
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

        var label_detail: []const u8 = "";
        var detail: []const u8 = "";
        if (fields.labelDetails) |ld| {
            if (ld.len != 0 and ld[0] == '{') {
                const LabelDetails = struct { detail: ?[]const u8 = null, description: ?[]const u8 = null };
                const ld_fields = objectFields(tmp, ld, LabelDetails) catch LabelDetails{};
                if (optionalString(tmp, ld_fields.detail, 96)) |d| {
                    label_detail = cleanDetail(d);
                }
                if (optionalString(tmp, ld_fields.description, 120)) |d| {
                    detail = cleanDetail(d);
                }
            }
        }
        if (optionalString(tmp, fields.detail, 160)) |d| {
            const cleaned = cleanDetail(d);
            if (cleaned.len != 0) detail = cleaned;
        }
        // Smart clangd signature split when label is "func(args)" and filter is "func".
        if (label_detail.len == 0 and filter.len > 0 and filter.len < label.len and label[filter.len] == '(' and
            std.mem.startsWith(u8, label, filter))
        {
            label_detail = label[filter.len..];
            label = label[0..filter.len];
        }
        if (std.mem.eql(u8, detail, label) or (kind == 14 and std.mem.eql(u8, detail, "keyword"))) {
            detail = "";
        }

        var documentation: []const u8 = "";
        if (fields.documentation) |doc_raw| {
            if (extractDocString(tmp, doc_raw)) |doc_text| {
                documentation = snippet.cleanMarkdown(tmp, doc_text, 1024) catch "";
            }
        }

        const is_deprecated = isTrue(fields.deprecated) or hasDeprecatedTag(tmp, fields.tags);

        var candidate: Candidate = .{
            .kind = kind,
            .insert_format = @intCast(format),
            .deprecated = is_deprecated,
            .tier = tier,
            .preselect = is_preselect,
            .score = score,
            .label = label,
            .label_detail = label_detail,
            .detail = detail,
            .documentation = documentation,
            .filter_text = filter,
            .sort_text = sort_text,
            .raw_item = raw,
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

fn hasDeprecatedTag(tmp: Allocator, raw_opt: ?[]const u8) bool {
    const raw = raw_opt orelse return false;
    if (raw.len == 0 or raw[0] != '[') return false;
    var json = Json.init(tmp, raw);
    json.bind();
    defer json.scanner.deinit();
    if (!(json.take(.array_begin) catch return false)) return false;
    while (!(json.take(.array_end) catch true)) {
        const val = json.value(true) catch break;
        if (optionalUInt(val) == 1) return true;
    }
    return false;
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
    if ((first == 0 and start != line_start and wordByte(table.byteAt(start - 1).?)) or
        (last == len and end != line_end and wordByte(table.byteAt(end).?)))
        return .{ .start = caret, .end = caret };
    return .{ .start = start + first, .end = start + last };
}

fn wordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c >= 0x80;
}

test "LSP language detection supports all 11 families" {
    try std.testing.expectEqual(ServerKind.cpp, language("src/main.cpp").?.kind);
    try std.testing.expectEqualStrings("cpp", language("src/main.cpp").?.id);
    try std.testing.expectEqualStrings("c", language("include/header.c").?.id);
    try std.testing.expectEqual(ServerKind.cpp, language("include/header.h").?.kind);
    try std.testing.expectEqual(ServerKind.typescript, language("index.tsx").?.kind);
    const svelte = language("src\\routes\\+page.SVELTE").?;
    try std.testing.expectEqual(ServerKind.svelte, svelte.kind);
    try std.testing.expectEqualStrings("svelte", svelte.id);
    try std.testing.expectEqual(ServerKind.python, language("app.py").?.kind);
    try std.testing.expectEqual(ServerKind.zig, language("build.zig").?.kind);
    try std.testing.expectEqual(ServerKind.rust, language("lib.rs").?.kind);
    try std.testing.expectEqual(ServerKind.go, language("main.go").?.kind);
    try std.testing.expectEqual(ServerKind.lua, language("init.lua").?.kind);
    try std.testing.expectEqual(ServerKind.json, language("package.json").?.kind);
    try std.testing.expectEqual(ServerKind.html, language("index.html").?.kind);
    try std.testing.expectEqual(ServerKind.css, language("styles.scss").?.kind);
}

test "LSP ranking prefers prefix matches, splits clangd signatures, and accepts snippets" {
    const allocator = std.testing.allocator;
    var table = try PieceTable.initFromBytes(allocator, "con");
    defer table.deinit(allocator);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var ranked: Ranked = .{};
    var incomplete = false;
    const response =
        \\{"isIncomplete":true,"items":[
        \\  {"label":"AbortController","kind":7,"sortText":"00"},
        \\  {"label":"•console","kind":6,"sortText":"05","labelDetails":{"detail":"(global)","description":"Console"}},
        \\  {"label":"const_cast","kind":14,"sortText":"02","detail":"keyword"},
        \\  {"label":"connect(int fd)","kind":3,"filterText":"connect","insertText":"connect(${1:fd})","insertTextFormat":2,"detail":"int","sortText":"03"}
        \\]}
    ;
    try bestCompletions(scratch.allocator(), response, &table, 3, &ranked, &incomplete);
    try std.testing.expect(incomplete);
    try std.testing.expectEqual(@as(usize, 4), ranked.len);
    try std.testing.expectEqualStrings("const_cast", ranked.items[ranked.order[0]].label);
    try std.testing.expectEqualStrings("", ranked.items[ranked.order[0]].detail); // suppressed redundant "keyword"
    try std.testing.expectEqualStrings("connect", ranked.items[ranked.order[1]].label);
    try std.testing.expectEqualStrings("(int fd)", ranked.items[ranked.order[1]].label_detail);
    try std.testing.expectEqual(@as(u8, 2), ranked.items[ranked.order[1]].insert_format);
    try std.testing.expectEqualStrings("console", ranked.items[ranked.order[2]].label);
    try std.testing.expectEqualStrings("(global)", ranked.items[ranked.order[2]].label_detail);
    try std.testing.expectEqualStrings("Console", ranked.items[ranked.order[2]].detail);
    try std.testing.expectEqualStrings("AbortController", ranked.items[ranked.order[3]].label);
}

test "LSP live retarget preserves suffix range and shifts trailing additional edits" {
    const allocator = std.testing.allocator;
    var doc = try Document.initFromFileBytes(allocator, 1, "main.ts", "conSuffix; // tail");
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
        \\  {"label":"console","kind":6,"textEdit":{"newText":"console","insert":{"start":{"line":0,"character":0},"end":{"line":0,"character":3}},"replace":{"start":{"line":0,"character":0},"end":{"line":0,"character":9}}},"additionalTextEdits":[{"range":{"start":{"line":0,"character":11},"end":{"line":0,"character":11}},"newText":"/*end*/"}]},
        \\  {"label":"const","kind":14}
        \\]}
    ;
    try mgr.show(allocator, scratch.allocator(), response, &doc, .{
        .doc = &doc,
        .token = 1,
        .revision = doc.table.revision,
        .caret = 3,
    });
    try std.testing.expectEqual(@as(usize, 2), mgr.items.items.len);

    try doc.insertText(allocator, "s", 100);
    try std.testing.expect(mgr.retargetToCaret(&doc));
    try std.testing.expectEqual(@as(usize, 2), mgr.items.items.len);
    try std.testing.expectEqualStrings("console", mgr.items.items[0].label);
    try std.testing.expectEqual(@as(usize, 10), mgr.items.items[0].edits[0].end);
    try std.testing.expectEqual(@as(usize, 12), mgr.items.items[0].edits[1].start);
}

test "ZLS completion triggers follow server capabilities after startup" {
    const allocator = std.testing.allocator;
    var doc = try Document.initFromFileBytes(allocator, 1, "main.zig", "");
    defer doc.deinit(allocator);

    var mgr: Manager = .{};
    try std.testing.expect(mgr.isCompletionTrigger(&doc, ']'));
    try std.testing.expect(!mgr.isCompletionTrigger(&doc, 'a'));
    var opened: OpenDoc = undefined;
    opened.doc = &doc;
    opened.token = 1;
    var docs = [_]*OpenDoc{&opened};
    mgr.docs = .initBuffer(&docs);
    mgr.docs.items.len = docs.len;

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const caps = try parseCapabilities(allocator, scratch.allocator(),
        \\{"capabilities":{"completionProvider":{"triggerCharacters":[".","@","]","\"","/"]}}}
    );
    var sessions = [_]Session{.{ .kind = .zig, .token = 1, .handle = undefined, .root = undefined, .root_uri = undefined, .phase = .ready, .caps = caps }};
    defer sessions[0].caps.deinit(allocator);
    mgr.sessions = .initBuffer(&sessions);
    mgr.sessions.items.len = sessions.len;
    try std.testing.expect(mgr.isCompletionTrigger(&doc, ']'));
    try std.testing.expect(mgr.isCompletionTrigger(&doc, '@'));
    try std.testing.expect(!mgr.isCompletionTrigger(&doc, ':'));
}

test "ZLS path suggestions stay visible while typing after a dot" {
    const allocator = std.testing.allocator;
    const source = "const foo = @import(\"my.\");";
    var doc = try Document.initFromFileBytes(allocator, 1, "main.zig", source);
    defer doc.deinit(allocator);
    const caret = std.mem.indexOfScalar(u8, source, '.').? + 1;
    try doc.cursors.setSingle(allocator, editor.Selection.caret(caret));

    var mgr: Manager = .{};
    defer mgr.deinit(allocator);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const response =
        \\[{"label":"my.file.zig","kind":17,"textEdit":{"newText":"my.file.zig","range":{"start":{"line":0,"character":21},"end":{"line":0,"character":24}}}}]
    ;
    try mgr.show(allocator, scratch.allocator(), response, &doc, .{ .doc = &doc, .token = 1, .revision = doc.table.revision, .caret = caret });
    try std.testing.expect(mgr.visible(&doc));

    try doc.insertText(allocator, "f", 100);
    try std.testing.expect(mgr.retargetToCaret(&doc));
    try std.testing.expect(mgr.visible(&doc));
    try std.testing.expectEqualStrings("my.file.zig", mgr.items.items[0].label);
    try std.testing.expectEqual(caret + 1, mgr.items.items[0].edits[0].end);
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

test "LSP URI decoding, diagnostics shifting, signature help, and definition parsing" {
    const allocator = std.testing.allocator;
    const p1 = try uriToWindowsPath(allocator, "file:///c%3A/Users/My%20Project/main.zig");
    defer allocator.free(p1);
    try std.testing.expectEqualStrings("c:\\Users\\My Project\\main.zig", p1);

    const p2 = try uriToWindowsPath(allocator, "file://server/share/src/lib.rs");
    defer allocator.free(p2);
    try std.testing.expectEqualStrings("\\\\server\\share\\src\\lib.rs", p2);

    var doc = try Document.initFromFileBytes(allocator, 1, "C:\\proj\\main.zig", "const x = foo(a, b);");
    defer doc.deinit(allocator);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();

    var mgr: Manager = .{};
    defer mgr.deinit(allocator);
    const sig_json =
        \\{"signatures":[{"label":"foo(a: i32, b: []const u8) void","parameters":[{"label":[4,10]},{"label":"b: []const u8"}]}],"activeSignature":0,"activeParameter":1}
    ;
    try std.testing.expect(mgr.showSignatureHelp(allocator, scratch.allocator(), sig_json, &doc, 0));
    const sh = mgr.signatureFor(&doc).?;
    try std.testing.expectEqual(@as(usize, 1), sh.active_parameter);
    try std.testing.expectEqualStrings("a: i32", sh.signatures[0].label[sh.signatures[0].params[0].start..sh.signatures[0].params[0].end]);
    try std.testing.expectEqualStrings("b: []const u8", sh.signatures[0].label[sh.signatures[0].params[1].start..sh.signatures[0].params[1].end]);

    const def_json =
        \\[{"targetUri":"file:///C:/proj/other.zig","targetSelectionRange":{"start":{"line":9,"character":4},"end":{"line":9,"character":7}}}]
    ;
    var def = (try parseDefinition(allocator, scratch.allocator(), def_json)).?;
    defer def.deinit(allocator);
    try std.testing.expectEqualStrings("C:\\proj\\other.zig", def.path);
    try std.testing.expectEqual(@as(usize, 9), def.line);
    try std.testing.expectEqual(@as(usize, 4), def.character);
}

test "LSP diagnostics preserve explicit source and fall back to server label" {
    const allocator = std.testing.allocator;
    var doc = try Document.initFromFileBytes(allocator, 1, "C:\\proj\\main.zig", "const x = foo + bar;\n");
    defer doc.deinit(allocator);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();

    var mgr: Manager = .{};
    defer mgr.deinit(allocator);
    try mgr.sessions.append(allocator, .{
        .kind = .zig,
        .token = 7,
        .handle = undefined,
        .root = try allocator.dupe(u8, "C:\\proj"),
        .root_uri = try allocator.dupe(u8, "file:///C:/proj"),
    });
    const opened = try allocator.create(OpenDoc);
    opened.* = .{
        .doc = &doc,
        .token = 7,
        .uri = try allocator.dupe(u8, "file:///C:/proj/main.zig"),
        .path_lower = try allocator.dupe(u8, "c:\\proj\\main.zig"),
        .workspace = null,
        .language_id = "zig",
        .gpa = allocator,
    };
    try mgr.docs.append(allocator, opened);

    const params =
        \\{"uri":"file:///C:/proj/main.zig","diagnostics":[{"range":{"start":{"line":0,"character":10},"end":{"line":0,"character":13}},"severity":1,"source":"zig-lint","message":"undeclared identifier"},{"range":{"start":{"line":0,"character":16},"end":{"line":0,"character":19}},"severity":2,"message":"unused variable"}]}
    ;
    try std.testing.expect(mgr.handleDiagnostics(allocator, scratch.allocator(), 7, params, &doc));
    const diags = mgr.diagnosticsFor(&doc);
    try std.testing.expectEqual(@as(usize, 2), diags.len);
    try std.testing.expectEqualStrings("zig-lint", diags[0].source);
    try std.testing.expectEqualStrings("zls", diags[1].source);
    mgr.sessions.items[0].caps.deinit(allocator);
    allocator.free(mgr.sessions.items[0].root);
    allocator.free(mgr.sessions.items[0].root_uri);
    mgr.sessions.clearRetainingCapacity();
}

test "untrusted documents cannot start automatic or explicit language server sessions" {
    const allocator = std.testing.allocator;
    var doc = try Document.initFromFileBytes(allocator, 1, "C:\\proj\\main.zig", "const x = 1;\n");
    defer doc.deinit(allocator);
    var trust: trust_mod.Store = .{};
    var mgr: Manager = .{ .trust = &trust };
    defer mgr.deinit(allocator);

    mgr.activate(allocator, &doc, "C:\\proj");
    try mgr.requestExplicit(allocator, &doc, "C:\\proj");
    try std.testing.expectEqual(@as(u32, 0), mgr.token);
    try std.testing.expectEqual(@as(usize, 0), mgr.sessions.items.len);
    try std.testing.expect(mgr.takeFailure() == null);
}
