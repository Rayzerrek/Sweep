const std = @import("std");
const builtin = @import("builtin");
const editor = @import("../editor/document.zig");
const snippet = @import("snippet.zig");
const formatter = @import("formatter.zig");
const trust_mod = @import("workspace_trust.zig");
const types = @import("lsp/types.zig");
const uri_mod = @import("lsp/uri.zig");
const json_rpc = @import("lsp/json_rpc.zig");
const completion = @import("lsp/completion.zig");
const platform_mod = if (builtin.is_test) struct {} else @import("../windows/platform.zig");
const LspHandle = if (builtin.is_test) opaque {} else platform_mod.c.SweepLsp;

const Document = editor.Document;
const PieceTable = editor.PieceTable;
const Allocator = std.mem.Allocator;

pub const Edit = types.Edit;
pub const ServerKind = types.ServerKind;
pub const supports = types.supports;
pub const Item = types.Item;
pub const Diagnostic = types.Diagnostic;
pub const ParamSpan = types.ParamSpan;
pub const SignatureItem = types.SignatureItem;
pub const SignatureHelp = types.SignatureHelp;
pub const HoverInfo = types.HoverInfo;
pub const DefinitionTarget = types.DefinitionTarget;
pub const ByteRange = types.ByteRange;
pub const Status = types.Status;
pub const utf16ToOffset = uri_mod.utf16ToOffset;
pub const uriToWindowsPath = uri_mod.uriToWindowsPath;

const Language = types.Language;
const Position = types.Position;
const Range = types.Range;
const Capabilities = types.Capabilities;
const PositionCache = uri_mod.PositionCache;
const Json = json_rpc.Json;
const ExplicitNull = json_rpc.ExplicitNull;
const NullArray = json_rpc.NullArray;
const Raw = json_rpc.Raw;
const DocText = json_rpc.DocText;
const Candidate = completion.Candidate;
const Ranked = completion.Ranked;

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

const Session = struct {
    kind: ServerKind,
    token: u32,
    handle: *LspHandle,
    root: []const u8,
    root_uri: []const u8,
    phase: enum { starting, ready, shutdown, exiting } = .starting,
    caps: Capabilities = .{},
    last_id: u31 = types.shutdown_id,

    fn nextId(self: *Session) u31 {
        self.last_id = if (self.last_id == std.math.maxInt(u31)) types.shutdown_id + 1 else self.last_id + 1;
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
    synced_end: Position = types.zero_position,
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
            @as(isize, @intCast(uri_mod.countNewlinesInRange(table, start, end)));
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
        if (self.changes.items.len >= types.max_changes or text.len > types.max_change_text - self.text.items.len or
            !std.unicode.utf8ValidateSlice(text)) return error.ChangeTooLarge;
        const first = uri_mod.positionAt(table, start) orelse return error.InvalidPosition;
        const last = if (start == end) first else uri_mod.positionAt(table, end) orelse return error.InvalidPosition;
        const offset = self.text.items.len;
        try self.text.appendSlice(self.gpa, text);
        try self.changes.append(self.gpa, .{ .range = .{ .start = first, .end = last }, .offset = offset, .len = text.len });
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
    blocked_roots: [types.kind_count]?[]u8 = @splat(null),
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
        if (types.wordByte(ch)) return false;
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

    pub fn currentPrefix(self: *const Manager, doc: *const Document, out: *[types.max_prefix]u8) []const u8 {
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
                if (!types.wordByte(b)) {
                    self.hide();
                    return false;
                }
            }
        }
        const caret_line = doc.table.offsetToLineCol(caret).line;
        const line = doc.table.lineRange(caret_line);
        const delta: isize = @as(isize, @intCast(caret)) - @as(isize, @intCast(prev_caret));
        var kept: usize = 0;
        var scores: [types.max_items]struct { tier: u8, score: i32 } = undefined;
        var prefix_buf: [types.max_prefix]u8 = undefined;
        const prefix_start = @max(line.start, caret -| types.max_prefix);
        const prefix_len = doc.table.copyRange(prefix_start, caret, &prefix_buf);
        for (self.items.items) |item| {
            if (item.primary >= item.edits.len) continue;
            var mutable_item = item;
            const pe = &mutable_item.edits[mutable_item.primary];
            if (pe.start < prefix_start or pe.start > caret) continue;
            const match_target = if (item.filter_text.len > 0) item.filter_text else item.label;
            var tier: u8 = 0;
            var score: i32 = 0;
            if (!completion.rankFilter(prefix_buf[0..prefix_len], match_target, caret - pe.start, &tier, &score)) continue;
            scores[kept] = .{ .tier = tier, .score = score };
            const suffix = pe.end -| prev_caret;
            pe.end = @min(caret + suffix, line.end);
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
        const lang = types.language(path) orelse return;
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
        const lang = types.language(path) orelse return;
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
        const lang = types.language(path) orelse return;
        if (doc.cursors.items.items.len != 1) return;
        const caret = doc.cursors.primarySelection().head;
        const opened = self.ensureDoc(gpa, doc, path, workspace, lang, false) catch return;
        const session = self.findSession(opened.token) orelse return;
        if (session.phase != .ready or !session.caps.signature_help) return;
        if (self.pending_sig) |ps| {
            self.notify(gpa, session.handle, "$/cancelRequest", .{ .id = ps.id }) catch {};
            self.pending_sig = null;
        }
        const pos = uri_mod.positionAt(&doc.table, caret) orelse return;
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
        const lang = types.language(path) orelse return;
        const opened = self.ensureDoc(gpa, doc, path, workspace, lang, false) catch return;
        const session = self.findSession(opened.token) orelse return;
        if (session.phase != .ready or !session.caps.hover) return;
        if (self.pending_hover) |ph| {
            if (ph.token == opened.token and ph.doc == doc and ph.revision == doc.table.revision and ph.offset == offset) return;
            self.notify(gpa, session.handle, "$/cancelRequest", .{ .id = ph.id }) catch {};
            self.pending_hover = null;
        }
        const pos = uri_mod.positionAt(&doc.table, offset) orelse return;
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
        const lang = types.language(path) orelse return;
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
        const pos = uri_mod.positionAt(&doc.table, offset) orelse return;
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
        if (message.len > types.max_frame) return false;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const tmp = scratch.allocator();
        const envelope = json_rpc.readEnvelope(tmp, message) catch return false;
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
        const id = json_rpc.jsonUInt(envelope.id orelse return false) orelse return false;
        switch (session.phase) {
            .starting => {
                if (id != types.initialize_id) return false;
                const result = envelope.result orelse {
                    const active = if (active_doc) |doc| self.findDoc(doc) else null;
                    if (active != null and active.?.token == token) {
                        if (envelope.failure) |raw| self.recordInitializeError(tmp, session.kind, raw);
                    }
                    return self.lose(gpa, token, active_doc);
                };
                session.caps = json_rpc.parseCapabilities(gpa, tmp, result) catch return self.lose(gpa, token, active_doc);
                self.notify(gpa, session.handle, "initialized", struct {}{}) catch return self.lose(gpa, token, active_doc);
                session.phase = .ready;
                const blocked = &self.blocked_roots[@backingInt(session.kind)];
                if (blocked.*) |root| {
                    if (uri_mod.sameRoot(root, session.root)) {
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
            .ready => return self.handleReadyResponse(gpa, tmp, session, token, id, envelope.result, active_doc),
            .shutdown => {
                if (id != types.shutdown_id) return false;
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

    fn handleReadyResponse(
        self: *Manager,
        gpa: Allocator,
        tmp: Allocator,
        session: *Session,
        token: u32,
        id: usize,
        result_opt: ?[]const u8,
        active_doc: ?*Document,
    ) bool {
        if (self.pending) |pending| {
            if (pending.context.token == token and id == (pending.id orelse 0)) {
                self.pending = null;
                const doc = active_doc orelse return false;
                if (!pending.context.matches(doc)) return false;
                const had_items = self.items.items.len != 0;
                const result = result_opt orelse {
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
                const result = result_opt orelse return false;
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
                const result = result_opt orelse {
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
                const result = result_opt orelse return false;
                return self.showHover(gpa, tmp, result, doc, ph.offset);
            }
        }
        if (self.pending_def) |pd| {
            if (pd.token == token and id == pd.id) {
                self.pending_def = null;
                if (self.def_result) |*dr| dr.deinit(gpa);
                self.def_result = null;
                if (result_opt) |raw| {
                    if (completion.parseDefinition(gpa, tmp, raw)) |target| {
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
        const fields = json_rpc.objectFields(tmp, params, struct { uri: ?[]const u8 = null, diagnostics: ?[]const u8 = null }) catch return false;
        const uri = json_rpc.optionalString(tmp, fields.uri, 4096) orelse return false;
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
        while (count < types.max_diagnostics) : (count += 1) {
            if (json.take(.array_end) catch true) break;
            const raw = json.value(true) catch break;
            if (raw.len == 0 or raw[0] != '{') continue;
            const df = json_rpc.objectFields(tmp, raw, struct {
                range: ?[]const u8 = null,
                severity: ?[]const u8 = null,
                source: ?[]const u8 = null,
                message: ?[]const u8 = null,
            }) catch continue;
            const range_wire = json_rpc.parseRange(tmp, df.range orelse continue) catch continue orelse continue;
            const br = positions.range(range_wire) orelse continue;
            const msg_raw = json_rpc.optionalString(tmp, df.message, 512) orelse continue;
            const msg_clean = completion.cleanDetail(msg_raw);
            if (msg_clean.len == 0) continue;
            const src_raw = json_rpc.optionalString(tmp, df.source, 64) orelse "";
            const src_clean = completion.cleanDetail(src_raw);
            const src_effective = if (src_clean.len > 0) src_clean else fallback_source;
            const sev: u8 = @intCast(@min(json_rpc.optionalUInt(df.severity) orelse 1, 4));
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
        const fields = json_rpc.objectFields(tmp, result, struct {
            detail: ?[]const u8 = null,
            documentation: ?[]const u8 = null,
            additionalTextEdits: ?[]const u8 = null,
        }) catch return false;

        var changed = false;
        if (json_rpc.optionalString(tmp, fields.detail, 160)) |d| {
            const clean = completion.cleanDetail(d);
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
            if (completion.extractDocString(tmp, doc_raw)) |doc_text| {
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
                if (completion.addEdits(tmp, &positions, extra, &cand) catch false) {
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
        const fields = json_rpc.objectFields(tmp, result, struct {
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
            const sf = json_rpc.objectFields(tmp, raw, struct {
                label: ?[]const u8 = null,
                documentation: ?[]const u8 = null,
                parameters: ?[]const u8 = null,
                activeParameter: ?[]const u8 = null,
            }) catch continue;
            const label_raw = json_rpc.optionalString(tmp, sf.label, 512) orelse continue;
            const label = completion.cleanDetail(label_raw);
            if (label.len == 0) continue;
            const owned_label = owned.dupe(u8, label) catch continue;
            var doc_str: []const u8 = "";
            if (sf.documentation) |dr| {
                if (completion.extractDocString(tmp, dr)) |dt| {
                    doc_str = snippet.cleanMarkdown(owned, dt, 384) catch "";
                }
            }
            var params_list: std.ArrayList(ParamSpan) = .empty;
            if (sf.parameters) |pr| {
                completion.parseSigParams(tmp, owned, owned_label, pr, &params_list) catch {};
            }
            const item_active_p: ?u32 = if (json_rpc.optionalUInt(sf.activeParameter)) |ap| @intCast(ap) else null;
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
        const active_sig = @min(json_rpc.optionalUInt(fields.activeSignature) orelse 0, sigs.items.len - 1);
        const top_param = json_rpc.optionalUInt(fields.activeParameter);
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
        const fields = json_rpc.objectFields(tmp, result, struct {
            contents: ?[]const u8 = null,
            range: ?[]const u8 = null,
        }) catch return false;
        const contents = fields.contents orelse return false;
        const raw_text = completion.extractHoverContents(tmp, contents) orelse return false;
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
            if (json_rpc.parseRange(tmp, rw) catch null) |r| {
                var positions: PositionCache = .{ .table = &doc.table };
                br = positions.range(r);
            }
        }
        if (br == null) {
            const lc = doc.table.offsetToLineCol(offset);
            const line_r = doc.table.lineRange(lc.line);
            br = completion.fallbackRange(&doc.table, line_r.start, line_r.end, offset);
        }
        self.hover_doc = doc;
        self.hover_info = .{ .text = cleaned, .range = br.?, .offset = offset };
        return true;
    }

    fn recordInitializeError(self: *Manager, tmp: Allocator, kind: ServerKind, raw: []const u8) void {
        const details = json_rpc.objectFields(tmp, raw, struct { message: ?[]const u8 = null }) catch return;
        const message = json_rpc.optionalString(tmp, details.message, 4096) orelse return;
        if (message.len == 0) return;
        var len: usize = @min(message.len, self.failure_text.len);
        len = std.mem.indexOfAny(u8, message[0..len], "\x00\r\n") orelse len;
        while (len != 0 and len < message.len and uri_mod.isContinuation(message[len])) len -= 1;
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
        const path = uri_mod.uriToWindowsPath(tmp, uri) catch return null;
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
            if (uri_mod.sameWorkspace(opened.workspace, granted.folder) and std.mem.eql(u8, opened.path_lower, granted.path)) return opened;
            self.forget(gpa, doc);
        }
        const absolute = granted.path;
        const uri = try uri_mod.fileUri(gpa, absolute);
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
        const root = uri_mod.findProjectRoot(base_dir, granted.folder, kind);
        for (self.sessions.items) |session| {
            if (session.kind == kind and (session.phase == .starting or session.phase == .ready) and uri_mod.sameRoot(session.root, root))
                return session.token;
        }
        if (!explicit) {
            if (self.blocked_roots[@backingInt(kind)]) |blocked| {
                if (uri_mod.sameRoot(blocked, root)) return error.LanguageServerUnavailable;
            }
        }
        if (self.sessions.items.len >= types.max_sessions) {
            for (self.sessions.items, 0..) |session, index| {
                if (session.phase == .shutdown or session.phase == .exiting) {
                    var retired = self.sessions.swapRemove(index);
                    retired.deinit(gpa);
                    break;
                }
            }
            if (self.sessions.items.len >= types.max_sessions) return error.TooManyLanguageServers;
        }
        try self.sessions.ensureUnusedCapacity(gpa, 1);
        const owned_root = try gpa.dupe(u8, root);
        errdefer gpa.free(owned_root);
        const root_uri = try uri_mod.fileUri(gpa, root);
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
            .id = types.initialize_id,
            .method = "initialize",
            .params = .{
                .processId = ExplicitNull{},
                .clientInfo = .{ .name = "Sweep" },
                .rootUri = root_uri,
                .initializationOptions = options,
                .workspaceFolders = &.{.{ .uri = root_uri, .name = uri_mod.folderName(root) }},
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
        self.send(gpa, session.handle, .{ .jsonrpc = "2.0", .id = types.shutdown_id, .method = "shutdown" }) catch {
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
        const position = uri_mod.positionAt(&opened.doc.table, pending.context.caret) orelse return error.InvalidPosition;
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
            uri_mod.positionAt(&doc.table, doc.table.totalBytes()) orelse return error.InvalidPosition
        else
            types.zero_position;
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
            const end = uri_mod.positionAt(table, table.totalBytes()) orelse return error.InvalidPosition;
            if (opened.collapsed or opened.changes.items.len == 0) {
                try self.notify(gpa, session.handle, "textDocument/didChange", .{
                    .textDocument = id,
                    .contentChanges = &.{.{ .range = Range{ .start = types.zero_position, .end = opened.synced_end }, .text = DocText{ .table = table } }},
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
            try self.send(gpa, session.handle, .{ .jsonrpc = "2.0", .id = reply_id, .result = &.{.{ .uri = session.root_uri, .name = uri_mod.folderName(session.root) }} });
        } else if (std.mem.eql(u8, method, "workspace/configuration")) {
            const fields = try json_rpc.objectFields(tmp, params orelse return, struct { items: ?[]const u8 = null });
            const count = try json_rpc.arraySize(tmp, fields.items orelse return, 256);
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
            if (self.outbound.capacity > types.max_change_text) {
                self.outbound.deinit(gpa);
                self.outbound = .empty;
            }
        }
        try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer);
        const bytes = out.written();
        if (bytes.len > types.max_frame) return error.LanguageServerMessageTooLarge;
        if (!lspSend(handle, bytes)) return error.LanguageServerSendFailed;
    }

    fn show(self: *Manager, gpa: Allocator, tmp: Allocator, result: []const u8, doc: *const Document, context: Context) !void {
        var parsed: Ranked = .{};
        var is_incomplete = false;
        try completion.bestCompletions(tmp, result, &doc.table, context.caret, &parsed, &is_incomplete);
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
            if (needed > types.max_retained_text - text_bytes) continue;
            const edits = try owned.dupe(Edit, candidate.edits[0..candidate.edit_count]);
            for (edits) |*edit| edit.text = try owned.dupe(u8, edit.text);
            const raw_copy = if (candidate.raw_item.len > 0 and candidate.raw_item.len <= 8192 and text_bytes + needed + candidate.raw_item.len <= types.max_retained_text)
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

test "LSP language detection supports all 11 families" {
    try std.testing.expectEqual(ServerKind.cpp, types.language("src/main.cpp").?.kind);
    try std.testing.expectEqualStrings("cpp", types.language("src/main.cpp").?.id);
    try std.testing.expectEqualStrings("c", types.language("include/header.c").?.id);
    try std.testing.expectEqual(ServerKind.cpp, types.language("include/header.h").?.kind);
    try std.testing.expectEqual(ServerKind.typescript, types.language("index.tsx").?.kind);
    const svelte = types.language("src\\routes\\+page.SVELTE").?;
    try std.testing.expectEqual(ServerKind.svelte, svelte.kind);
    try std.testing.expectEqualStrings("svelte", svelte.id);
    try std.testing.expectEqual(ServerKind.python, types.language("app.py").?.kind);
    try std.testing.expectEqual(ServerKind.zig, types.language("build.zig").?.kind);
    try std.testing.expectEqual(ServerKind.rust, types.language("lib.rs").?.kind);
    try std.testing.expectEqual(ServerKind.go, types.language("main.go").?.kind);
    try std.testing.expectEqual(ServerKind.lua, types.language("init.lua").?.kind);
    try std.testing.expectEqual(ServerKind.json, types.language("package.json").?.kind);
    try std.testing.expectEqual(ServerKind.html, types.language("index.html").?.kind);
    try std.testing.expectEqual(ServerKind.css, types.language("styles.scss").?.kind);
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
    try completion.bestCompletions(scratch.allocator(), response, &table, 3, &ranked, &incomplete);
    try std.testing.expect(incomplete);
    try std.testing.expectEqual(@as(usize, 4), ranked.len);
    try std.testing.expectEqualStrings("const_cast", ranked.items[ranked.order[0]].label);
    try std.testing.expectEqualStrings("", ranked.items[ranked.order[0]].detail);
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
    const caps = try json_rpc.parseCapabilities(allocator, scratch.allocator(),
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
    try std.testing.expectEqual(Position{ .line = 0, .character = 3 }, uri_mod.positionAt(&table, 5).?);
    try std.testing.expectEqual(Position{ .line = 0, .character = 4 }, uri_mod.positionAt(&table, 6).?);
    try std.testing.expect(uri_mod.positionAt(&table, 7) == null);
    try std.testing.expectEqual(Position{ .line = 1, .character = 1 }, uri_mod.positionAt(&table, 10).?);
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
    var def = (try completion.parseDefinition(allocator, scratch.allocator(), def_json)).?;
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
