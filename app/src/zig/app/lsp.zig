const std = @import("std");
const builtin = @import("builtin");
const editor = @import("../editor/document.zig");
const formatter = @import("formatter.zig");
const trust_mod = @import("workspace_trust.zig");
const types = @import("lsp/types.zig");
const uri_mod = @import("lsp/uri.zig");
const json_rpc = @import("lsp/json_rpc.zig");
const completion = @import("lsp/completion.zig");
const open_doc = @import("lsp/open_doc.zig");
const responses = @import("lsp/responses.zig");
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
pub const max_doc_servers = types.max_doc_servers;
pub const utf16ToOffset = uri_mod.utf16ToOffset;
pub const uriToWindowsPath = uri_mod.uriToWindowsPath;

const Language = types.Language;
const Position = types.Position;
const Range = types.Range;
const Capabilities = types.Capabilities;
const PositionCache = uri_mod.PositionCache;
const ExplicitNull = json_rpc.ExplicitNull;
const NullArray = json_rpc.NullArray;
const Raw = json_rpc.Raw;
const DocText = json_rpc.DocText;
const Ranked = completion.Ranked;
const OpenDoc = open_doc.OpenDoc;
const ServerAttachment = open_doc.ServerAttachment;
const ContentChanges = open_doc.ContentChanges;

pub const LinterStatus = struct {
    token: u32,
    status: Status,
};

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
    doc_id: u32,
    revision: u64,
    head: usize,
};

const ReadyDoc = struct {
    opened: *OpenDoc,
    att: *ServerAttachment,
    session: *Session,
};

const LinterProbeCache = struct {
    const Entry = struct {
        base_dir: []u8,
        ceiling: []u8,
        kind: ServerKind,
        is_linter: bool,
        root: ?[]u8,
        last_used: u64,

        fn deinit(self: *Entry, gpa: Allocator) void {
            gpa.free(self.base_dir);
            gpa.free(self.ceiling);
            if (self.root) |r| gpa.free(r);
        }
    };

    entries: [128]Entry = undefined,
    len: usize = 0,
    clock: u64 = 0,

    fn deinit(self: *LinterProbeCache, gpa: Allocator) void {
        for (self.entries[0..self.len]) |*e| e.deinit(gpa);
        self.len = 0;
        self.clock = 0;
    }

    const Lookup = union(enum) {
        miss,
        hit: ?[]const u8,
    };

    fn lookup(self: *LinterProbeCache, base_dir: []const u8, ceiling: []const u8, kind: ServerKind, is_linter: bool) Lookup {
        for (self.entries[0..self.len]) |*e| {
            if (e.kind == kind and e.is_linter == is_linter and uri_mod.sameRoot(e.base_dir, base_dir) and uri_mod.sameRoot(e.ceiling, ceiling)) {
                self.clock +%= 1;
                e.last_used = self.clock;
                return .{ .hit = if (e.root) |r| r else null };
            }
        }
        return .miss;
    }

    fn insert(self: *LinterProbeCache, gpa: Allocator, base_dir: []const u8, ceiling: []const u8, kind: ServerKind, is_linter: bool, root: ?[]const u8) void {
        for (self.entries[0..self.len]) |*e| {
            if (e.kind == kind and e.is_linter == is_linter and uri_mod.sameRoot(e.base_dir, base_dir) and uri_mod.sameRoot(e.ceiling, ceiling)) {
                const new_root: ?[]u8 = if (root) |r| (gpa.dupe(u8, r) catch return) else null;
                if (e.root) |old_root| gpa.free(old_root);
                e.root = new_root;
                self.clock +%= 1;
                e.last_used = self.clock;
                return;
            }
        }
        const dup_base = gpa.dupe(u8, base_dir) catch return;
        const dup_ceil = gpa.dupe(u8, ceiling) catch {
            gpa.free(dup_base);
            return;
        };
        const dup_root: ?[]u8 = if (root) |r| (gpa.dupe(u8, r) catch {
            gpa.free(dup_ceil);
            gpa.free(dup_base);
            return;
        }) else null;

        self.clock +%= 1;
        const slot_idx: usize = if (self.len < self.entries.len) blk: {
            defer self.len += 1;
            break :blk self.len;
        } else blk: {
            var oldest: usize = 0;
            for (self.entries[1..self.len], 1..) |e, i| {
                if (e.last_used < self.entries[oldest].last_used) oldest = i;
            }
            self.entries[oldest].deinit(gpa);
            break :blk oldest;
        };
        self.entries[slot_idx] = .{
            .base_dir = dup_base,
            .ceiling = dup_ceil,
            .kind = kind,
            .is_linter = is_linter,
            .root = dup_root,
            .last_used = self.clock,
        };
    }
};

const BlockedRootCache = struct {
    const Entry = struct {
        kind: ServerKind,
        root: []u8,
        last_used: u64,
    };

    entries: [32]Entry = undefined,
    len: usize = 0,
    clock: u64 = 0,

    fn deinit(self: *BlockedRootCache, gpa: Allocator) void {
        for (self.entries[0..self.len]) |e| gpa.free(e.root);
        self.len = 0;
        self.clock = 0;
    }

    fn contains(self: *BlockedRootCache, kind: ServerKind, root: []const u8) bool {
        for (self.entries[0..self.len]) |*e| {
            if (e.kind == kind and uri_mod.sameRoot(e.root, root)) {
                self.clock +%= 1;
                e.last_used = self.clock;
                return true;
            }
        }
        return false;
    }

    fn insert(self: *BlockedRootCache, gpa: Allocator, kind: ServerKind, root: []const u8) void {
        for (self.entries[0..self.len]) |*e| {
            if (e.kind == kind and uri_mod.sameRoot(e.root, root)) {
                self.clock +%= 1;
                e.last_used = self.clock;
                return;
            }
        }
        const dup = gpa.dupe(u8, root) catch return;
        self.clock +%= 1;
        const slot_idx: usize = if (self.len < self.entries.len) blk: {
            defer self.len += 1;
            break :blk self.len;
        } else blk: {
            var oldest: usize = 0;
            for (self.entries[1..self.len], 1..) |e, i| {
                if (e.last_used < self.entries[oldest].last_used) oldest = i;
            }
            gpa.free(self.entries[oldest].root);
            break :blk oldest;
        };
        self.entries[slot_idx] = .{
            .kind = kind,
            .root = dup,
            .last_used = self.clock,
        };
    }

    fn remove(self: *BlockedRootCache, gpa: Allocator, kind: ServerKind, root: []const u8) void {
        for (self.entries[0..self.len], 0..) |e, i| {
            if (e.kind == kind and uri_mod.sameRoot(e.root, root)) {
                gpa.free(e.root);
                self.len -= 1;
                if (i < self.len) self.entries[i] = self.entries[self.len];
                return;
            }
        }
    }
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
    blocked_roots: BlockedRootCache = .{},
    probe_cache: LinterProbeCache = .{},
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

    fn sessionStatus(session: *const Session) ?Status {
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

    pub fn statusFor(self: *const Manager, doc: *const Document) ?Status {
        const opened = self.findDocConst(doc) orelse return null;
        const primary = opened.primaryConst() orelse return null;
        const session = self.findSessionConst(primary.token) orelse return null;
        return sessionStatus(session);
    }

    pub fn linterStatusesFor(self: *const Manager, doc: *const Document, out: []LinterStatus) []LinterStatus {
        const opened = self.findDocConst(doc) orelse return out[0..0];
        var count: usize = 0;
        for (opened.sliceConst()) |att| {
            if (!att.kind.isLinter() or count >= out.len) continue;
            const session = self.findSessionConst(att.token) orelse continue;
            const status = sessionStatus(session) orelse continue;
            out[count] = .{ .token = att.token, .status = status };
            count += 1;
        }
        return out[0..count];
    }

    pub fn sessionRootFor(self: *const Manager, doc: *const Document) ?[]const u8 {
        const opened = self.findDocConst(doc) orelse return null;
        const primary = opened.primaryConst() orelse return null;
        const session = self.findSessionConst(primary.token) orelse return null;
        return session.root;
    }

    pub fn serverPathForToken(self: *const Manager, token: u32, out: []u8) []const u8 {
        if (builtin.is_test) return "";
        const session = self.findSessionConst(token) orelse return "";
        const len = platform_mod.c.sweep_lsp_server_path(session.handle, out.ptr, out.len);
        return out[0..len];
    }

    pub fn serverPathFor(self: *const Manager, doc: *const Document, out: []u8) []const u8 {
        const opened = self.findDocConst(doc) orelse return "";
        const primary = opened.primaryConst() orelse return "";
        return self.serverPathForToken(primary.token, out);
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
            if (opened.primaryConst()) |primary| {
                if (self.findSessionConst(primary.token)) |session| {
                    if (session.phase == .ready) {
                        return session.caps.completion and session.caps.hasTrigger(&.{ch});
                    }
                }
            }
        }
        // A trigger typed during startup still needs to be queued until initialize replies.
        return std.mem.indexOfScalar(u8, ".@:\"/'`<#*[]>", ch) != null;
    }

    pub fn isSignatureTrigger(self: *const Manager, doc: *const Document, ch: u8) bool {
        if (ch == '(' or ch == ',') return true;
        const opened = self.findDocConst(doc) orelse return false;
        const primary = opened.primaryConst() orelse return false;
        const session = self.findSessionConst(primary.token) orelse return false;
        return session.caps.hasSigTrigger(&.{ch});
    }

    pub fn takeDefinition(self: *Manager, gpa: Allocator) ?DefinitionTarget {
        const res = self.def_result orelse return null;
        self.def_result = null;
        _ = gpa;
        return res;
    }

    pub fn cancelDefinition(self: *Manager, gpa: Allocator) void {
        if (self.pending_def) |pd| self.cancelRequest(gpa, pd.token, pd.id);
        self.pending_def = null;
        if (self.def_result) |*dr| dr.deinit(gpa);
        self.def_result = null;
    }

    fn resetTransientState(self: *Manager, gpa: Allocator) void {
        self.clear(gpa);
        self.dismissSignatureHelp();
        self.dismissHover();
        if (self.def_result) |*dr| dr.deinit(gpa);
        self.def_result = null;
        self.pending_def = null;
        self.blocked_roots.deinit(gpa);
        self.probe_cache.deinit(gpa);
        for (self.docs.items) |opened| opened.deinit();
        self.docs.clearRetainingCapacity();
        for (self.sessions.items) |*session| session.deinit(gpa);
        self.sessions.clearRetainingCapacity();
    }

    pub fn restartAll(self: *Manager, gpa: Allocator) void {
        self.resetTransientState(gpa);
        self.failure = null;
        self.failure_text_len = 0;
    }

    pub fn deinit(self: *Manager, gpa: Allocator) void {
        self.resetTransientState(gpa);
        self.docs.deinit(gpa);
        self.sessions.deinit(gpa);
        self.items.deinit(gpa);
        self.outbound.deinit(gpa);
        self.* = .{};
    }

    pub fn visible(self: *const Manager, doc: *const Document) bool {
        const context = self.display_context orelse return false;
        return self.items.items.len != 0 and context.matches(doc);
    }

    fn hasLocalEmmet(self: *const Manager, doc: *const Document) bool {
        return self.visible(doc) and self.display_context.?.token == 0 and self.items.items[0].selection != null;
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

    fn cancelRequest(self: *Manager, gpa: Allocator, token: u32, id: u31) void {
        if (self.findSession(token)) |session| {
            self.notify(gpa, session.handle, "$/cancelRequest", .{ .id = id }) catch {};
        }
    }

    pub fn cancelPending(self: *Manager, gpa: Allocator) void {
        if (self.pending) |pending| {
            self.pending = null;
            if (pending.id) |id| self.cancelRequest(gpa, pending.context.token, id);
        }
    }

    fn cancelResolve(self: *Manager, gpa: Allocator) void {
        if (self.pending_resolve) |pr| {
            self.pending_resolve = null;
            self.cancelRequest(gpa, pr.token, pr.id);
        }
    }

    pub fn clear(self: *Manager, gpa: Allocator) void {
        self.cancelPending(gpa);
        self.cancelResolve(gpa);
        self.hide();
    }

    pub fn setLocalCompletions(
        self: *Manager,
        gpa: Allocator,
        doc: *const Document,
        caret: usize,
        items_arena: std.heap.ArenaAllocator,
        local_items: []const Item,
    ) void {
        self.clear(gpa);
        if (local_items.len == 0) {
            var arena = items_arena;
            arena.deinit();
            return;
        }
        self.items.ensureTotalCapacity(gpa, local_items.len) catch {
            var arena = items_arena;
            arena.deinit();
            return;
        };
        self.items.appendSliceAssumeCapacity(local_items);
        self.item_storage = items_arena;
        self.selected = 0;
        self.is_incomplete = true;
        self.display_context = .{
            .doc = doc,
            .token = 0,
            .revision = doc.table.revision,
            .caret = caret,
        };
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
        if (!responses.retargetCompletions(doc, context.caret, caret, &self.items)) {
            self.hide();
            return false;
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

    fn sessionHasDocs(self: *const Manager, token: u32) bool {
        for (self.docs.items) |opened| {
            if (opened.findByTokenConst(token) != null) return true;
        }
        return false;
    }

    pub fn forget(self: *Manager, gpa: Allocator, doc: *Document) void {
        if (self.pending != null and self.pending.?.context.doc == doc) self.clear(gpa);
        if (self.display_context != null and self.display_context.?.doc == doc) self.hide();
        if (self.sig_doc == doc or (self.pending_sig != null and self.pending_sig.?.doc == doc)) self.dismissSignatureHelp();
        if (self.hover_doc == doc or (self.pending_hover != null and self.pending_hover.?.doc == doc)) self.dismissHover();
        if (self.pending_def) |pd| {
            if (pd.doc_id == doc.id) self.cancelDefinition(gpa);
        }
        for (self.docs.items, 0..) |opened, index| {
            if (opened.doc != doc) continue;
            _ = self.docs.swapRemove(index);
            var tokens: [types.max_doc_servers]u32 = undefined;
            const token_count = opened.attachment_len;
            for (opened.sliceConst(), 0..) |att, i| {
                tokens[i] = att.token;
                if (att.opened) {
                    if (self.findSession(att.token)) |session| {
                        if (session.caps.open_close) {
                            self.notify(gpa, session.handle, "textDocument/didClose", .{ .textDocument = .{ .uri = opened.uri } }) catch {};
                        }
                    }
                }
            }
            opened.deinit();
            for (tokens[0..token_count]) |token| {
                if (!self.sessionHasDocs(token)) self.retire(gpa, token);
            }
            return;
        }
    }

    pub fn syncDeadline(self: *const Manager, doc: *const Document, now: i64, pending: ?i64) i64 {
        // Bound latency during continuous typing, but debounce expensive full snapshots.
        if (self.findDocConst(doc)) |opened| {
            if (opened.hasIncrementalSync()) return pending orelse now + 40;
        }
        return now + 120;
    }

    pub fn hasDiagnosticAt(self: *const Manager, doc: *const Document, offset: usize) bool {
        for (self.diagnosticsFor(doc)) |d| {
            if (d.start > offset) break;
            if (offset <= @max(d.end, d.start + 1)) return true;
        }
        return false;
    }

    const PullMode = enum { none, defer_pull, immediate_pull };

    pub fn noteDocEdited(self: *Manager, doc: *const Document, now: i64) void {
        const opened = self.findDoc(@constCast(doc)) orelse return;
        var has_full = false;
        var has_pull = false;
        for (opened.sliceConst()) |att| {
            if (!att.opened) continue;
            const session = self.findSessionConst(att.token) orelse continue;
            if (session.phase != .ready) continue;
            if (session.caps.sync == .full) has_full = true;
            if (session.caps.diagnostic_provider) has_pull = true;
        }
        opened.full_sync_deadline = if (has_full) now + 120 else 0;
        opened.diag_pull_deadline = if (has_pull) now + 250 else 0;
    }

    pub fn nextPendingWakeMs(self: *const Manager) ?i64 {
        var earliest: ?i64 = null;
        for (self.docs.items) |opened| {
            if (opened.full_sync_deadline != 0) {
                earliest = if (earliest) |e| @min(e, opened.full_sync_deadline) else opened.full_sync_deadline;
            }
            if (opened.diag_pull_deadline != 0) {
                earliest = if (earliest) |e| @min(e, opened.diag_pull_deadline) else opened.diag_pull_deadline;
            }
        }
        return earliest;
    }

    pub fn flushPending(self: *Manager, gpa: Allocator, now: i64) void {
        for (self.docs.items) |opened| {
            const full_due = opened.full_sync_deadline != 0 and now >= opened.full_sync_deadline;
            const pull_due = opened.diag_pull_deadline != 0 and now >= opened.diag_pull_deadline;
            if (full_due or pull_due) self.flushDocAt(gpa, opened.doc, now);
        }
    }

    pub fn flushDoc(self: *Manager, gpa: Allocator, doc: *Document) void {
        const opened = self.findDoc(doc) orelse return;
        opened.full_sync_deadline = 0;
        opened.diag_pull_deadline = 0;
        for (opened.slice()) |*att| {
            if (!att.opened) continue;
            const session = self.findSession(att.token) orelse continue;
            if (session.phase != .ready) continue;
            self.flush(gpa, session, opened, att, .immediate_pull) catch {};
        }
    }

    pub fn flushDocAt(self: *Manager, gpa: Allocator, doc: *Document, now: i64) void {
        const opened = self.findDoc(doc) orelse return;
        var any_full_pending = false;
        const pull_due = opened.diag_pull_deadline != 0 and now >= opened.diag_pull_deadline;
        for (opened.slice()) |*att| {
            if (!att.opened) continue;
            const session = self.findSession(att.token) orelse continue;
            if (session.phase != .ready) continue;
            if (att.synced_revision != doc.table.revision and session.caps.sync != .none) {
                if (session.caps.sync == .full and opened.full_sync_deadline != 0 and now < opened.full_sync_deadline) {
                    any_full_pending = true;
                } else {
                    self.flush(gpa, session, opened, att, .defer_pull) catch continue;
                }
            }
            if (pull_due and att.diag_pull_pending) {
                att.diag_pull_pending = false;
                self.requestDiagnostics(gpa, session, opened, att);
            }
        }
        if (!any_full_pending) opened.full_sync_deadline = 0;
        if (pull_due) opened.diag_pull_deadline = 0;
    }

    pub fn reloaded(self: *Manager, gpa: Allocator, doc: *Document) void {
        if (self.pending != null and self.pending.?.context.doc == doc) self.clear(gpa);
        if (self.display_context != null and self.display_context.?.doc == doc) self.hide();
        if (self.sig_doc == doc or (self.pending_sig != null and self.pending_sig.?.doc == doc)) self.dismissSignatureHelp();
        if (self.hover_doc == doc or (self.pending_hover != null and self.pending_hover.?.doc == doc)) self.dismissHover();
        const opened = self.findDoc(doc) orelse return;
        opened.clearAllDiagnostics();
        for (opened.slice()) |*att| {
            att.resetChanges();
            att.collapsed = true;
        }
        self.flushDoc(gpa, doc);
    }

    pub fn saved(self: *Manager, gpa: Allocator, doc: *Document) void {
        const opened = self.findDoc(doc) orelse return;
        opened.full_sync_deadline = 0;
        opened.diag_pull_deadline = 0;
        for (opened.slice()) |*att| {
            if (!att.opened) continue;
            const session = self.findSession(att.token) orelse continue;
            if (session.phase != .ready) continue;
            self.flush(gpa, session, opened, att, .none) catch continue;
            if (session.caps.save) {
                self.notify(gpa, session.handle, "textDocument/didSave", .{
                    .textDocument = .{ .uri = opened.uri },
                    .text = if (session.caps.include_text) DocText{ .table = &doc.table } else null,
                }) catch {};
            }
            if (session.caps.diagnostic_provider) {
                att.diag_pull_pending = false;
                self.requestDiagnostics(gpa, session, opened, att);
            }
        }
    }

    fn sessionIsBiome(session: *const Session) bool {
        if (session.kind == .biome) return true;
        if (!builtin.is_test) {
            var buf: [32]u8 = undefined;
            const n = lspServerName(session.handle, &buf);
            if (n > 0) return std.ascii.eqlIgnoreCase(buf[0..@min(n, buf.len)], "biome");
        }
        return false;
    }

    fn cachedProjectRoot(self: *Manager, gpa: Allocator, base_dir: []const u8, ceiling: []const u8, kind: ServerKind) []const u8 {
        switch (self.probe_cache.lookup(base_dir, ceiling, kind, false)) {
            .hit => |root| if (root) |r| return r,
            .miss => {},
        }
        const found = uri_mod.findProjectRoot(base_dir, ceiling, kind);
        self.probe_cache.insert(gpa, base_dir, ceiling, kind, false, found);
        return found;
    }

    fn cachedLinterRoot(self: *Manager, gpa: Allocator, base_dir: []const u8, ceiling: []const u8, kind: ServerKind) ?[]const u8 {
        switch (self.probe_cache.lookup(base_dir, ceiling, kind, true)) {
            .hit => |root| return root,
            .miss => {},
        }
        const found = uri_mod.findLinterRoot(base_dir, ceiling, kind);
        self.probe_cache.insert(gpa, base_dir, ceiling, kind, true, found);
        return found;
    }

    pub fn activate(self: *Manager, gpa: Allocator, doc: *Document, workspace: ?[]const u8) void {
        const path = doc.path orelse return;
        const lang = types.language(path) orelse return;
        if (doc.usesLargeFileMode()) return;
        const trust = self.trust orelse return;
        trust.ensureLoaded(gpa);
        var scratch: trust_mod.Paths = .{};
        const granted = trust.authorize(workspace, path, false, &scratch) catch return;
        const opened = self.ensureDocShell(gpa, doc, granted, lang) catch return;
        const base_dir = std.fs.path.dirnameWindows(granted.path) orelse {
            if (opened.attachment_len == 0) self.removeEmptyDoc(opened);
            return;
        };

        if (opened.primary() == null) {
            const root = self.cachedProjectRoot(gpa, base_dir, granted.folder, lang.kind);
            if (self.ensureSessionAtRoot(gpa, lang.kind, root, false)) |token| {
                _ = opened.addAttachment(token, lang.kind);
            } else |_| {}
        }

        if (!opened.companions_probed) {
            const primary_is_biome = if (opened.primaryConst()) |primary|
                if (self.findSessionConst(primary.token)) |s| sessionIsBiome(s) else false
            else
                false;

            for (uri_mod.companionLinters(lang)) |linter_kind| {
                if (opened.attachment_len >= types.max_doc_servers) break;
                var already_attached = false;
                for (opened.sliceConst()) |att| {
                    if (att.kind == linter_kind) {
                        already_attached = true;
                        break;
                    }
                }
                if (already_attached) continue;
                if (linter_kind == .biome and primary_is_biome) continue;
                const linter_root = self.cachedLinterRoot(gpa, base_dir, granted.folder, linter_kind) orelse continue;
                const token = self.ensureSessionAtRoot(gpa, linter_kind, linter_root, false) catch continue;
                _ = opened.addAttachment(token, linter_kind);
            }
            opened.companions_probed = true;
        }

        if (opened.attachment_len == 0) {
            self.removeEmptyDoc(opened);
            return;
        }
        for (opened.slice()) |*att| {
            const session = self.findSession(att.token) orelse continue;
            if (session.phase == .ready) self.open(gpa, session, opened, att) catch {};
        }
    }

    pub fn request(self: *Manager, gpa: Allocator, doc: *Document, workspace: ?[]const u8, trigger: ?[]const u8) !void {
        try self.beginRequest(gpa, doc, workspace, trigger, false);
    }

    pub fn requestExplicit(self: *Manager, gpa: Allocator, doc: *Document, workspace: ?[]const u8) !void {
        try self.beginRequest(gpa, doc, workspace, null, true);
    }

    fn beginRequest(self: *Manager, gpa: Allocator, doc: *Document, workspace: ?[]const u8, trigger: ?[]const u8, explicit: bool) !void {
        self.cancelPending(gpa);
        if (explicit and !self.hasLocalEmmet(doc)) self.hide();
        const path = doc.path orelse return;
        const lang = types.language(path) orelse return;
        const selection = doc.cursors.primarySelection();
        if (doc.cursors.items.items.len != 1 or !selection.isEmpty()) return;
        const report_failure = explicit and !self.hasLocalEmmet(doc);
        if (explicit) self.failure = null;
        const ready = self.ensureDocPrimary(gpa, doc, path, workspace, lang, explicit) catch |err| {
            if (err == error.WorkspaceRestricted) return;
            if (report_failure) self.failure = lang.kind;
            return err;
        };
        errdefer {
            self.pending = null;
            if (report_failure) self.failure = lang.kind;
        }
        self.pending = .{
            .context = .{ .doc = doc, .token = ready.att.token, .revision = doc.table.revision, .caret = selection.head },
            .trigger = if (trigger) |text| if (text.len == 1) text[0] else null else null,
            .explicit = explicit,
        };
        if (ready.session.phase == .ready) try self.submit(gpa, ready.session, ready.opened, ready.att);
    }

    fn prepareReadyDoc(self: *Manager, gpa: Allocator, doc: *Document, workspace: ?[]const u8, explicit: bool) ?ReadyDoc {
        const path = doc.path orelse return null;
        const lang = types.language(path) orelse return null;
        return self.ensureDocPrimary(gpa, doc, path, workspace, lang, explicit) catch null;
    }

    fn sendDocRequest(self: *Manager, gpa: Allocator, ready: ReadyDoc, method: []const u8, params: anytype) ?u31 {
        self.open(gpa, ready.session, ready.opened, ready.att) catch return null;
        self.flush(gpa, ready.session, ready.opened, ready.att, .defer_pull) catch return null;
        const id = ready.session.nextId();
        self.send(gpa, ready.session.handle, .{
            .jsonrpc = "2.0",
            .id = id,
            .method = method,
            .params = params,
        }) catch return null;
        return id;
    }

    pub fn requestSignatureHelp(
        self: *Manager,
        gpa: Allocator,
        doc: *Document,
        workspace: ?[]const u8,
        trigger: ?[]const u8,
        is_retrigger: bool,
    ) void {
        if (doc.cursors.items.items.len != 1) return;
        const ready = self.prepareReadyDoc(gpa, doc, workspace, false) orelse return;
        if (ready.session.phase != .ready or !ready.session.caps.signature_help) return;
        if (self.pending_sig) |ps| {
            self.cancelRequest(gpa, ps.token, ps.id);
            self.pending_sig = null;
        }
        const caret = doc.cursors.primarySelection().head;
        const pos = uri_mod.positionAt(&doc.table, caret) orelse return;
        const trig_char: ?[]const u8 = if (trigger) |t| if (t.len == 1 and ready.session.caps.hasSigTrigger(t)) t else null else null;
        const id = self.sendDocRequest(gpa, ready, "textDocument/signatureHelp", .{
            .textDocument = .{ .uri = ready.opened.uri },
            .position = pos,
            .context = .{
                .triggerKind = @as(u8, if (trig_char != null) 2 else 1),
                .triggerCharacter = trig_char,
                .isRetrigger = is_retrigger,
            },
        }) orelse return;
        self.pending_sig = .{ .token = ready.att.token, .id = id, .doc = doc, .line = pos.line };
    }

    pub fn requestHover(self: *Manager, gpa: Allocator, doc: *Document, workspace: ?[]const u8, offset: usize) void {
        const ready = self.prepareReadyDoc(gpa, doc, workspace, false) orelse return;
        if (ready.session.phase != .ready or !ready.session.caps.hover) return;
        if (self.pending_hover) |ph| {
            if (ph.token == ready.att.token and ph.doc == doc and ph.revision == doc.table.revision and ph.offset == offset) return;
            self.cancelRequest(gpa, ph.token, ph.id);
            self.pending_hover = null;
        }
        const pos = uri_mod.positionAt(&doc.table, offset) orelse return;
        const id = self.sendDocRequest(gpa, ready, "textDocument/hover", .{
            .textDocument = .{ .uri = ready.opened.uri },
            .position = pos,
        }) orelse return;
        self.pending_hover = .{ .token = ready.att.token, .id = id, .doc = doc, .revision = doc.table.revision, .offset = offset };
    }

    pub fn requestDefinition(self: *Manager, gpa: Allocator, doc: *Document, workspace: ?[]const u8, offset: usize, explicit: bool) void {
        self.cancelDefinition(gpa);
        const ready = self.prepareReadyDoc(gpa, doc, workspace, explicit) orelse return;
        if (ready.session.phase != .ready or !ready.session.caps.definition) {
            if (explicit) {
                self.def_result = .{ .path = &.{}, .line = 0, .character = 0, .empty_explicit = true };
            }
            return;
        }
        const pos = uri_mod.positionAt(&doc.table, offset) orelse return;
        const id = self.sendDocRequest(gpa, ready, "textDocument/definition", .{
            .textDocument = .{ .uri = ready.opened.uri },
            .position = pos,
        }) orelse return;
        self.pending_def = .{
            .token = ready.att.token,
            .id = id,
            .explicit = explicit,
            .doc_id = doc.id,
            .revision = doc.table.revision,
            .head = doc.cursors.primarySelection().head,
        };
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
            .starting => return self.handleInitializeResponse(gpa, tmp, session, token, id, envelope, active_doc),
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

    fn handleInitializeResponse(
        self: *Manager,
        gpa: Allocator,
        tmp: Allocator,
        session: *Session,
        token: u32,
        id: usize,
        envelope: json_rpc.Envelope,
        active_doc: ?*Document,
    ) bool {
        if (id != types.initialize_id) return false;
        const result = envelope.result orelse {
            const active = if (active_doc) |doc| self.findDoc(doc) else null;
            if (active != null and active.?.findByTokenConst(token) != null) {
                if (envelope.failure) |raw| self.recordInitializeError(tmp, session.kind, raw);
            }
            return self.lose(gpa, token, active_doc);
        };
        session.caps = json_rpc.parseCapabilities(gpa, tmp, result) catch return self.lose(gpa, token, active_doc);
        self.notify(gpa, session.handle, "initialized", struct {}{}) catch return self.lose(gpa, token, active_doc);
        session.phase = .ready;
        self.blocked_roots.remove(gpa, session.kind, session.root);
        if (session.kind == .json and sessionIsBiome(session)) {
            for (self.docs.items) |opened| {
                if (opened.findByTokenConst(token) == null) continue;
                var biome_token: ?u32 = null;
                for (opened.sliceConst()) |att| {
                    if (att.kind == .biome) {
                        biome_token = att.token;
                        break;
                    }
                }
                if (biome_token) |bt| {
                    if (self.findSession(bt)) |bs| {
                        if (bs.caps.open_close) {
                            self.notify(gpa, bs.handle, "textDocument/didClose", .{ .textDocument = .{ .uri = opened.uri } }) catch {};
                        }
                    }
                    _ = opened.removeAttachment(bt);
                    if (!self.sessionHasDocs(bt)) self.retire(gpa, bt);
                }
            }
        }
        for (self.docs.items) |opened| {
            if (opened.findByToken(token)) |att| {
                self.open(gpa, session, opened, att) catch {};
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
        const att = opened.findByToken(token) orelse return false;
        self.submit(gpa, session, opened, att) catch {
            self.pending = null;
            if (pending.explicit) self.failure = session.kind;
            return pending.explicit;
        };
        return false;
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
                const has_emmet = self.hasLocalEmmet(doc);
                const result = result_opt orelse {
                    if (has_emmet) return false;
                    self.hide();
                    if (pending.explicit) self.failure = session.kind;
                    return pending.explicit or had_items;
                };
                self.show(gpa, tmp, result, doc, pending.context) catch {
                    if (has_emmet) return false;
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
                const doc = active_doc orelse return false;
                if (pd.doc_id != doc.id or pd.revision != doc.table.revision or
                    pd.head != doc.cursors.primarySelection().head) return false;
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
        for (self.docs.items) |opened| {
            const att = opened.findByToken(token) orelse continue;
            const diag_id = att.pending_diag_id orelse continue;
            if (diag_id != id) continue;
            att.pending_diag_id = null;
            if (att.pending_diag_revision != opened.doc.table.revision) return false;
            const result = result_opt orelse return false;
            return self.handlePullDiagnostics(gpa, tmp, session, token, opened, att, result, active_doc);
        }
        return false;
    }

    fn handlePullDiagnostics(
        self: *const Manager,
        gpa: Allocator,
        tmp: Allocator,
        session: *const Session,
        token: u32,
        opened: *OpenDoc,
        att: *ServerAttachment,
        result: []const u8,
        active_doc: ?*Document,
    ) bool {
        if (result.len == 0 or result[0] != '{') return false;
        const fields = json_rpc.objectFields(tmp, result, struct {
            kind: ?[]const u8 = null,
            resultId: ?[]const u8 = null,
            items: ?[]const u8 = null,
        }) catch return false;
        const kind = json_rpc.optionalString(tmp, fields.kind, 32) orelse return false;
        if (json_rpc.optionalString(tmp, fields.resultId, 128)) |rid| {
            att.setDiagResultId(rid);
        } else if (std.mem.eql(u8, kind, "full")) {
            att.setDiagResultId(null);
        }
        if (std.mem.eql(u8, kind, "unchanged")) return false;
        if (!std.mem.eql(u8, kind, "full")) return false;
        const items_raw = fields.items orelse return false;
        var fallback_buf: [32]u8 = undefined;
        const fallback_source = self.diagnosticFallbackSource(token, &fallback_buf);
        opened.diagnostics.clearRetainingCapacity();
        responses.parseDiagnostics(gpa, tmp, &att.diagnostics, &att.diag_arena, opened.doc, items_raw, fallback_source, session.kind.isLinter());
        opened.rebuildDiagnostics();
        return active_doc != null and opened.doc == active_doc.?;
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
        const fields = json_rpc.objectFields(tmp, params, struct { uri: ?[]const u8 = null, version: ?[]const u8 = null, diagnostics: ?[]const u8 = null }) catch return false;
        const uri = json_rpc.optionalString(tmp, fields.uri, 4096) orelse return false;
        const match = self.findDocByUri(tmp, token, uri) orelse return false;
        // Local edits may already have shifted the markers before didChange is sent.
        if (json_rpc.optionalUInt(fields.version)) |version| {
            if (version != match.att.version or match.att.synced_revision != match.opened.doc.table.revision) return false;
        }
        const diags_raw = fields.diagnostics orelse return false;
        const session = self.findSessionConst(token) orelse return false;
        var fallback_buf: [32]u8 = undefined;
        const fallback_source = self.diagnosticFallbackSource(token, &fallback_buf);
        // Clear merged shallow copies before replacing the attachment's arena.
        match.opened.diagnostics.clearRetainingCapacity();
        match.att.setDiagResultId(null);
        responses.parseDiagnostics(gpa, tmp, &match.att.diagnostics, &match.att.diag_arena, match.opened.doc, diags_raw, fallback_source, session.kind.isLinter());
        match.opened.rebuildDiagnostics();
        return active_doc != null and match.opened.doc == active_doc.?;
    }

    fn applyResolvedItem(self: *Manager, tmp: Allocator, pr: PendingResolve, result: []const u8) bool {
        const ctx = self.display_context orelse return false;
        if (ctx.token != pr.token or pr.item_index >= self.items.items.len) return false;
        const item = &self.items.items[pr.item_index];
        if (!std.mem.eql(u8, item.label, pr.item_label)) return false;
        const storage = if (self.item_storage) |*arena| arena else return false;
        const allow_extra_edits = ctx.doc.table.revision == (self.initial_context orelse ctx).revision;
        return responses.applyResolvedItem(tmp, storage.allocator(), item, ctx.doc, allow_extra_edits, result);
    }

    fn showSignatureHelp(self: *Manager, gpa: Allocator, tmp: Allocator, result: []const u8, doc: *const Document, line: usize) bool {
        self.dismissSignatureHelp();
        var storage: ?std.heap.ArenaAllocator = null;
        const sh = responses.parseSignatureHelp(gpa, tmp, result, &storage) orelse return false;
        self.sig_storage = storage;
        self.sig_help = sh;
        self.sig_doc = doc;
        self.sig_line = line;
        return true;
    }

    fn showHover(self: *Manager, gpa: Allocator, tmp: Allocator, result: []const u8, doc: *const Document, offset: usize) bool {
        var storage: ?std.heap.ArenaAllocator = null;
        const info = responses.parseHover(gpa, tmp, result, doc, offset, &storage) orelse return false;
        self.dismissHover();
        self.hover_storage = storage;
        self.hover_doc = doc;
        self.hover_info = info;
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

    const DocMatch = struct { opened: *OpenDoc, att: *ServerAttachment };

    fn findDocByUri(self: *Manager, tmp: Allocator, token: u32, uri: []const u8) ?DocMatch {
        for (self.docs.items) |opened| {
            if (std.ascii.eqlIgnoreCase(opened.uri, uri)) {
                if (opened.findByToken(token)) |att| return .{ .opened = opened, .att = att };
            }
        }
        const path = uri_mod.uriToWindowsPath(tmp, uri) catch return null;
        for (self.docs.items) |opened| {
            if (std.ascii.eqlIgnoreCase(opened.path_lower, path)) {
                if (opened.findByToken(token)) |att| return .{ .opened = opened, .att = att };
            }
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

    fn removeEmptyDoc(self: *Manager, target: *OpenDoc) void {
        for (self.docs.items, 0..) |opened, index| {
            if (opened == target) {
                _ = self.docs.swapRemove(index);
                opened.deinit();
                return;
            }
        }
    }

    fn ensureDocShell(self: *Manager, gpa: Allocator, doc: *Document, granted: trust_mod.Authorization, lang: Language) !*OpenDoc {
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
        opened.* = .{
            .doc = doc,
            .uri = uri,
            .path_lower = path_lower,
            .workspace = workspace_copy,
            .language_id = lang.id,
            .gpa = gpa,
        };
        self.docs.appendAssumeCapacity(opened);
        return opened;
    }

    fn ensureDocPrimary(self: *Manager, gpa: Allocator, doc: *Document, path: []const u8, workspace: ?[]const u8, lang: Language, explicit: bool) !ReadyDoc {
        if (doc.usesLargeFileMode()) return error.WorkspaceRestricted;
        const trust = self.trust orelse return error.WorkspaceRestricted;
        trust.ensureLoaded(gpa);
        var scratch: trust_mod.Paths = .{};
        const granted = try trust.authorize(workspace, path, false, &scratch);
        const opened = try self.ensureDocShell(gpa, doc, granted, lang);
        const base_dir = std.fs.path.dirnameWindows(granted.path) orelse {
            if (opened.attachment_len == 0) self.removeEmptyDoc(opened);
            return error.InvalidPath;
        };
        const att = opened.primary() orelse blk: {
            const root = self.cachedProjectRoot(gpa, base_dir, granted.folder, lang.kind);
            const token = self.ensureSessionAtRoot(gpa, lang.kind, root, explicit) catch |err| {
                if (opened.attachment_len == 0) self.removeEmptyDoc(opened);
                return err;
            };
            break :blk opened.addAttachment(token, lang.kind) orelse {
                if (opened.attachment_len == 0) self.removeEmptyDoc(opened);
                return error.TooManyLanguageServers;
            };
        };
        const session = self.findSession(att.token) orelse return error.LanguageServerUnavailable;
        return .{ .opened = opened, .att = att, .session = session };
    }

    fn ensureSessionAtRoot(self: *Manager, gpa: Allocator, kind: ServerKind, root: []const u8, explicit: bool) !u32 {
        for (self.sessions.items) |session| {
            if (session.kind == kind and (session.phase == .starting or session.phase == .ready) and uri_mod.sameRoot(session.root, root))
                return session.token;
        }
        if (!explicit and self.blocked_roots.contains(kind, root)) {
            return error.LanguageServerUnavailable;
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
        // Let ZLS discover Zig from the environment prepared by the launch worker.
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
                    .workspace = .{
                        .workspaceFolders = true,
                        .configuration = true,
                        .diagnostics = .{ .refreshSupport = true },
                    },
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
                        .diagnostic = .{ .dynamicRegistration = false },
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
            self.blocked_roots.insert(gpa, session.kind, session.root);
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
            const opened = self.docs.items[index];
            const had_diags = if (opened.findByTokenConst(token)) |att| att.diagnostics.items.len > 0 else false;
            if (opened.removeAttachment(token)) {
                if (had_diags and active_doc != null and opened.doc == active_doc.?) repaint = true;
                if (opened.attachment_len == 0) {
                    self.docs.swapRemove(index).deinit();
                }
            }
        }
        self.removeSession(gpa, token);
        return repaint;
    }

    fn submit(self: *Manager, gpa: Allocator, session: *Session, opened: *OpenDoc, att: *ServerAttachment) !void {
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
        try self.open(gpa, session, opened, att);
        try self.flush(gpa, session, opened, att, .defer_pull);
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

    fn open(self: *Manager, gpa: Allocator, session: *Session, opened: *OpenDoc, att: *ServerAttachment) !void {
        if (att.opened) return;
        const doc = opened.doc;
        if (doc.usesLargeFileMode()) return error.DocumentTooLarge;
        const end = if (session.caps.sync == .incremental)
            uri_mod.positionAt(&doc.table, doc.table.totalBytes()) orelse return error.InvalidPosition
        else
            types.zero_position;
        if (session.caps.open_close) {
            try self.notify(gpa, session.handle, "textDocument/didOpen", .{
                .textDocument = .{ .uri = opened.uri, .languageId = opened.language_id, .version = att.version, .text = DocText{ .table = &doc.table } },
            });
        } else if (doc.isDirty() and session.caps.sync != .none) {
            // Without didOpen, the server starts from disk. Seed it before using incremental ranges.
            try self.notify(gpa, session.handle, "textDocument/didChange", .{
                .textDocument = .{ .uri = opened.uri, .version = att.version },
                .contentChanges = &.{.{ .text = DocText{ .table = &doc.table } }},
            });
        }
        att.incremental = session.caps.sync == .incremental;
        if (doc.table.change_observer == null) {
            doc.table.change_observer = .{ .context = opened, .before = OpenDoc.beforeChange };
        }
        att.opened = true;
        att.synced_revision = doc.table.revision;
        att.synced_end = end;
        self.requestDiagnostics(gpa, session, opened, att);
    }

    fn flush(self: *Manager, gpa: Allocator, session: *Session, opened: *OpenDoc, att: *ServerAttachment, pull_mode: PullMode) !void {
        if (opened.doc.usesLargeFileMode()) return error.DocumentTooLarge;
        const table = &opened.doc.table;
        if (session.caps.sync == .none or att.synced_revision == table.revision) return;
        const id = .{ .uri = opened.uri, .version = att.version +| 1 };
        if (session.caps.sync == .full) {
            try self.notify(gpa, session.handle, "textDocument/didChange", .{
                .textDocument = id,
                .contentChanges = &.{.{ .text = DocText{ .table = table } }},
            });
        } else {
            const end = uri_mod.positionAt(table, table.totalBytes()) orelse return error.InvalidPosition;
            if (att.collapsed or att.changes.items.len == 0) {
                try self.notify(gpa, session.handle, "textDocument/didChange", .{
                    .textDocument = id,
                    .contentChanges = &.{.{ .range = Range{ .start = types.zero_position, .end = att.synced_end }, .text = DocText{ .table = table } }},
                });
            } else {
                try self.notify(gpa, session.handle, "textDocument/didChange", .{
                    .textDocument = id,
                    .contentChanges = ContentChanges{ .att = att },
                });
            }
            att.synced_end = end;
            att.resetChanges();
        }
        att.version = id.version;
        att.synced_revision = table.revision;
        switch (pull_mode) {
            .none => att.diag_pull_pending = false,
            .defer_pull => if (session.caps.diagnostic_provider) {
                att.diag_pull_pending = true;
                if (opened.diag_pull_deadline == 0 and !builtin.is_test) {
                    opened.diag_pull_deadline = @as(i64, @intCast(platform_mod.c.sweep_tick_ms())) + 250;
                }
            },
            .immediate_pull => {
                att.diag_pull_pending = false;
                self.requestDiagnostics(gpa, session, opened, att);
            },
        }
    }

    fn requestDiagnostics(self: *Manager, gpa: Allocator, session: *Session, opened: *OpenDoc, att: *ServerAttachment) void {
        if (session.phase != .ready or !session.caps.diagnostic_provider or !att.opened) return;
        if (att.pending_diag_id) |old_id| {
            self.cancelRequest(gpa, att.token, old_id);
            att.pending_diag_id = null;
        }
        const id = session.nextId();
        self.send(gpa, session.handle, .{
            .jsonrpc = "2.0",
            .id = id,
            .method = "textDocument/diagnostic",
            .params = .{
                .textDocument = .{ .uri = opened.uri },
                .previousResultId = att.diagResultId(),
            },
        }) catch return;
        att.pending_diag_id = id;
        att.pending_diag_revision = opened.doc.table.revision;
    }

    const ConfigArray = struct {
        len: usize,
        item_json: []const u8,

        pub fn jsonStringify(self: ConfigArray, out: *std.json.Stringify) !void {
            try out.beginArray();
            for (0..self.len) |_| {
                try out.beginWriteRaw();
                try out.writer.writeAll(self.item_json);
                out.endWriteRaw();
            }
            try out.endArray();
        }
    };

    fn answer(self: *Manager, gpa: Allocator, tmp: Allocator, session: *Session, method: []const u8, id: []const u8, params: ?[]const u8) !void {
        const reply_id: Raw = .{ .bytes = id };
        if (std.mem.eql(u8, method, "workspace/workspaceFolders")) {
            try self.send(gpa, session.handle, .{ .jsonrpc = "2.0", .id = reply_id, .result = &.{.{ .uri = session.root_uri, .name = uri_mod.folderName(session.root) }} });
        } else if (std.mem.eql(u8, method, "workspace/configuration")) {
            const fields = try json_rpc.objectFields(tmp, params orelse return, struct { items: ?[]const u8 = null });
            const count = try json_rpc.arraySize(tmp, fields.items orelse return, 256);
            if (session.kind == .eslint) {
                try self.send(gpa, session.handle, .{
                    .jsonrpc = "2.0",
                    .id = reply_id,
                    .result = ConfigArray{ .len = count, .item_json = "{\"validate\":\"on\",\"workingDirectory\":{\"mode\":\"auto\"},\"quiet\":false}" },
                });
            } else if (session.kind.isLinter()) {
                try self.send(gpa, session.handle, .{
                    .jsonrpc = "2.0",
                    .id = reply_id,
                    .result = ConfigArray{ .len = count, .item_json = "{}" },
                });
            } else {
                try self.send(gpa, session.handle, .{ .jsonrpc = "2.0", .id = reply_id, .result = NullArray{ .len = count } });
            }
        } else if (std.mem.eql(u8, method, "workspace/diagnostic/refresh")) {
            try self.send(gpa, session.handle, .{ .jsonrpc = "2.0", .id = reply_id, .result = ExplicitNull{} });
            if (session.phase == .ready and session.caps.diagnostic_provider) {
                for (self.docs.items) |opened| {
                    if (opened.findByToken(session.token)) |att| {
                        self.requestDiagnostics(gpa, session, opened, att);
                    }
                }
            }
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
            if (self.outbound.capacity > 1024 * 1024) {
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
        if (!self.hasLocalEmmet(doc)) self.hide();
        if (!try responses.populateCompletions(gpa, tmp, result, doc, context.caret, &self.items, &self.item_storage, &self.is_incomplete)) return;
        self.display_context = context;
        self.initial_context = context;
        if (self.items.items[0].selection != null) self.is_incomplete = true;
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
    var opened: OpenDoc = .{ .doc = &doc, .gpa = allocator, .uri = "", .path_lower = "", .workspace = null, .language_id = "zig" };
    _ = opened.addAttachment(1, .zig).?;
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
        .uri = try allocator.dupe(u8, "file:///C:/proj/main.zig"),
        .path_lower = try allocator.dupe(u8, "c:\\proj\\main.zig"),
        .workspace = null,
        .language_id = "zig",
        .gpa = allocator,
    };
    const att = opened.addAttachment(7, .zig).?;
    try mgr.docs.append(allocator, opened);

    const params =
        \\{"uri":"file:///C:/proj/main.zig","diagnostics":[{"range":{"start":{"line":0,"character":10},"end":{"line":0,"character":13}},"severity":1,"source":"zig-lint","message":"undeclared identifier"},{"range":{"start":{"line":0,"character":16},"end":{"line":0,"character":19}},"severity":2,"message":"unused variable"}]}
    ;
    try std.testing.expect(mgr.handleDiagnostics(allocator, scratch.allocator(), 7, params, &doc));
    const diags = mgr.diagnosticsFor(&doc);
    try std.testing.expectEqual(@as(usize, 2), diags.len);
    try std.testing.expectEqualStrings("zig-lint", diags[0].source);
    try std.testing.expectEqualStrings("zls", diags[1].source);

    try std.testing.expect(mgr.hasDiagnosticAt(&doc, 11));
    try std.testing.expect(!mgr.hasDiagnosticAt(&doc, 15));
    try std.testing.expectEqual(130, mgr.syncDeadline(&doc, 10, 40));
    att.opened = true;
    att.incremental = true;
    doc.table.change_observer = .{ .context = opened, .before = OpenDoc.beforeChange };
    try std.testing.expectEqual(50, mgr.syncDeadline(&doc, 10, null));
    try std.testing.expectEqual(50, mgr.syncDeadline(&doc, 35, 50));
    att.version = 2;
    att.synced_revision = doc.table.revision;
    const stale =
        \\{"uri":"file:///C:/proj/main.zig","version":1,"diagnostics":[]}
    ;
    try std.testing.expect(!mgr.handleDiagnostics(allocator, scratch.allocator(), 7, stale, &doc));
    try std.testing.expectEqual(2, mgr.diagnosticsFor(&doc).len);
    const current =
        \\{"uri":"file:///C:/proj/main.zig","version":2,"diagnostics":[]}
    ;
    try std.testing.expect(mgr.handleDiagnostics(allocator, scratch.allocator(), 7, current, &doc));
    try doc.insertText(allocator, "a", 10);
    try std.testing.expect(!mgr.handleDiagnostics(allocator, scratch.allocator(), 7, current, &doc));
}

test "LSP batches consecutive typing without replacing the full document" {
    const gpa = std.testing.allocator;
    var doc = try Document.initFromFileBytes(gpa, 1, "main.zig", "");
    defer doc.deinit(gpa);
    var opened: OpenDoc = .{ .doc = &doc, .gpa = gpa, .uri = "", .path_lower = "", .workspace = null, .language_id = "zig" };
    const att = opened.addAttachment(1, .zig).?;
    att.opened = true;
    att.incremental = true;
    defer att.deinit(gpa);
    doc.table.change_observer = .{ .context = &opened, .before = OpenDoc.beforeChange };
    for (0..types.max_changes + 1) |i| try doc.insertText(gpa, "ą", @intCast(i));
    try std.testing.expect(!att.collapsed);
    try std.testing.expectEqual(1, att.changes.items.len);
    try std.testing.expectEqual(2 * (types.max_changes + 1), att.text.items.len);
    try std.testing.expectEqual(att.text.items.len, att.changes.items[0].len);
}

test "LSP merges primary server and companion linter diagnostics with deduplication" {
    const allocator = std.testing.allocator;
    var doc = try Document.initFromFileBytes(allocator, 1, "C:\\proj\\index.ts", "const unused = 1;\nconst z = 42;\n");
    defer doc.deinit(allocator);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();

    var mgr: Manager = .{};
    defer mgr.deinit(allocator);
    try mgr.sessions.append(allocator, .{
        .kind = .typescript,
        .token = 1,
        .handle = undefined,
        .root = try allocator.dupe(u8, "C:\\proj"),
        .root_uri = try allocator.dupe(u8, "file:///C:/proj"),
    });
    try mgr.sessions.append(allocator, .{
        .kind = .oxlint,
        .token = 2,
        .handle = undefined,
        .root = try allocator.dupe(u8, "C:\\proj"),
        .root_uri = try allocator.dupe(u8, "file:///C:/proj"),
    });

    const opened = try allocator.create(OpenDoc);
    opened.* = .{
        .doc = &doc,
        .uri = try allocator.dupe(u8, "file:///C:/proj/index.ts"),
        .path_lower = try allocator.dupe(u8, "c:\\proj\\index.ts"),
        .workspace = null,
        .language_id = "typescript",
        .gpa = allocator,
    };
    _ = opened.addAttachment(1, .typescript).?;
    _ = opened.addAttachment(2, .oxlint).?;
    try mgr.docs.append(allocator, opened);

    const ts_params =
        \\{"uri":"file:///C:/proj/index.ts","diagnostics":[{"range":{"start":{"line":0,"character":6},"end":{"line":0,"character":12}},"severity":2,"code":6133,"source":"typescript","message":"'unused' is declared but its value is never read."},{"range":{"start":{"line":1,"character":6},"end":{"line":1,"character":7}},"severity":1,"code":2322,"source":"typescript","message":"Type 'number' is not assignable to type 'string'."}]}
    ;
    try std.testing.expect(mgr.handleDiagnostics(allocator, scratch.allocator(), 1, ts_params, &doc));

    const ox_params =
        \\{"uri":"file:///C:/proj/index.ts","diagnostics":[{"range":{"start":{"line":0,"character":6},"end":{"line":0,"character":12}},"severity":2,"code":"eslint(no-unused-vars)","source":"oxc","message":"Identifier 'unused' is declared but never used."}]}
    ;
    try std.testing.expect(mgr.handleDiagnostics(allocator, scratch.allocator(), 2, ox_params, &doc));

    const diags = mgr.diagnosticsFor(&doc);
    try std.testing.expectEqual(@as(usize, 2), diags.len);
    try std.testing.expectEqualStrings("oxlint", diags[0].source);
    try std.testing.expect(diags[0].from_linter);
    try std.testing.expectEqualStrings("eslint(no-unused-vars)", diags[0].code);
    try std.testing.expectEqualStrings("ts", diags[1].source);
    try std.testing.expect(!diags[1].from_linter);

    // Losing oxlint removes only its diagnostics and restores ts diagnostics that were deduplicated.
    try std.testing.expect(mgr.lose(allocator, 2, &doc));
    const remaining = mgr.diagnosticsFor(&doc);
    try std.testing.expectEqual(@as(usize, 2), remaining.len);
    try std.testing.expectEqualStrings("ts", remaining[0].source);
    try std.testing.expectEqualStrings("ts", remaining[1].source);
}

test "definition results are discarded after the source caret moves" {
    const allocator = std.testing.allocator;
    var doc = try Document.initFromFileBytes(allocator, 1, "C:\\proj\\main.zig", "const x = foo;\n");
    defer doc.deinit(allocator);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var mgr: Manager = .{};
    defer mgr.deinit(allocator);
    var session: Session = .{ .kind = .zig, .token = 7, .handle = undefined, .root = undefined, .root_uri = undefined };
    const def_json =
        \\{"uri":"file:///C:/proj/lib.zig","range":{"start":{"line":0,"character":0},"end":{"line":0,"character":3}}}
    ;
    mgr.pending_def = .{
        .token = 7,
        .id = 3,
        .explicit = true,
        .doc_id = doc.id,
        .revision = doc.table.revision,
        .head = doc.cursors.primarySelection().head,
    };
    try doc.cursors.setSingle(allocator, .{ .anchor = 6, .head = 6 });
    try std.testing.expect(!mgr.handleReadyResponse(allocator, scratch.allocator(), &session, 7, 3, def_json, &doc));
    try std.testing.expect(mgr.def_result == null);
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

test "LSP merges completion items into an existing Emmet suggestion" {
    const gpa = std.testing.allocator;
    var doc = try Document.initFromFileBytes(gpa, 1, "index.html", "div");
    defer doc.deinit(gpa);
    try doc.cursors.setSingle(gpa, editor.Selection.caret(3));
    var mgr: Manager = .{};
    defer mgr.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    const owned = arena.allocator();
    const edits = try owned.dupe(Edit, &.{.{ .start = 0, .end = 3, .text = "<div></div>" }});
    mgr.setLocalCompletions(gpa, &doc, 3, arena, &.{.{
        .kind = 15,
        .label = "div",
        .selection = editor.Selection.caret(5),
        .edits = edits,
        .primary = 0,
    }});
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const ctx: Context = .{ .doc = &doc, .token = 1, .revision = doc.table.revision, .caret = 3 };
    try mgr.show(gpa, scratch.allocator(), "[]", &doc, ctx);
    try std.testing.expectEqual(@as(usize, 1), mgr.items.items.len);
    try mgr.show(gpa, scratch.allocator(), "[{\"label\":\"divider\",\"documentation\":\"A separator\"}]", &doc, ctx);
    try std.testing.expect(mgr.visible(&doc));
    try std.testing.expectEqual(@as(usize, 2), mgr.items.items.len);
    try std.testing.expectEqualStrings("A separator", mgr.items.items[1].documentation);
    const item = mgr.items.items[0];
    try doc.applyTextEditsWithSelection(gpa, item.edits, item.primary, item.selection, 1);
    try std.testing.expectEqual(@as(usize, 5), doc.cursors.primarySelection().head);
    try std.testing.expect(try doc.undo(gpa));
    const text = try doc.exportBytes(gpa);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("div", text);
}

test "LSP clamps zero severity, preserves long rule codes, and shifts full-sync diagnostics" {
    const allocator = std.testing.allocator;
    var doc = try Document.initFromFileBytes(allocator, 1, "C:\\proj\\app.ts", "const x = foo;\n");
    defer doc.deinit(allocator);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();

    var mgr: Manager = .{};
    defer mgr.deinit(allocator);
    try mgr.sessions.append(allocator, .{
        .kind = .eslint,
        .token = 3,
        .handle = undefined,
        .root = try allocator.dupe(u8, "C:\\proj"),
        .root_uri = try allocator.dupe(u8, "file:///C:/proj"),
    });
    const opened = try allocator.create(OpenDoc);
    opened.* = .{
        .doc = &doc,
        .uri = try allocator.dupe(u8, "file:///C:/proj/app.ts"),
        .path_lower = try allocator.dupe(u8, "c:\\proj\\app.ts"),
        .workspace = null,
        .language_id = "typescript",
        .gpa = allocator,
    };
    const att = opened.addAttachment(3, .eslint).?;
    att.opened = true;
    att.incremental = false;
    try mgr.docs.append(allocator, opened);
    doc.table.change_observer = .{ .context = opened, .before = OpenDoc.beforeChange };

    // 74-char scoped rule code (> 64 and <= 96) and out-of-range severity 0.
    const long_code = "@typescript-eslint/no-unsafe-member-access-and-very-long-rule-identifier-x";
    const params =
        \\{"uri":"file:///C:/proj/app.ts","diagnostics":[{"range":{"start":{"line":0,"character":10},"end":{"line":0,"character":13}},"severity":0,"code":"@typescript-eslint/no-unsafe-member-access-and-very-long-rule-identifier-x","source":"eslint","message":"Unsafe member access."}]}
    ;
    try std.testing.expect(mgr.handleDiagnostics(allocator, scratch.allocator(), 3, params, &doc));
    const diags = mgr.diagnosticsFor(&doc);
    try std.testing.expectEqual(@as(usize, 1), diags.len);
    try std.testing.expectEqual(@as(u8, 1), diags[0].severity);
    try std.testing.expectEqualStrings(long_code, diags[0].code);
    try std.testing.expectEqual(@as(usize, 10), diags[0].start);

    // Full-sync attachment still shifts diagnostic offsets on local edits without queueing incremental changes.
    try doc.insertText(allocator, "/*pad*/", 0);
    try std.testing.expectEqual(@as(usize, 17), mgr.diagnosticsFor(&doc)[0].start);
    try std.testing.expectEqual(@as(usize, 0), att.changes.items.len);
    try std.testing.expect(!opened.hasIncrementalSync());
}

test "LSP 3.17 pull diagnostics parse diagnosticProvider, apply full reports, and honor unchanged" {
    const allocator = std.testing.allocator;
    var doc = try Document.initFromFileBytes(allocator, 1, "C:\\proj\\index.ts", "const x: any = 1;\n");
    defer doc.deinit(allocator);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();

    var caps = try json_rpc.parseCapabilities(allocator, scratch.allocator(),
        \\{"capabilities":{"textDocumentSync":{"openClose":true,"change":1},"diagnosticProvider":{"interFileDependencies":false,"workspaceDiagnostics":false}}}
    );
    defer caps.deinit(allocator);
    try std.testing.expect(caps.diagnostic_provider);

    var mgr: Manager = .{};
    defer mgr.deinit(allocator);
    try mgr.sessions.append(allocator, .{
        .kind = .oxlint,
        .token = 9,
        .handle = undefined,
        .root = try allocator.dupe(u8, "C:\\proj"),
        .root_uri = try allocator.dupe(u8, "file:///C:/proj"),
        .phase = .ready,
        .caps = caps,
    });
    mgr.sessions.items[0].caps = .{};

    const opened = try allocator.create(OpenDoc);
    opened.* = .{
        .doc = &doc,
        .uri = try allocator.dupe(u8, "file:///C:/proj/index.ts"),
        .path_lower = try allocator.dupe(u8, "c:\\proj\\index.ts"),
        .workspace = null,
        .language_id = "typescript",
        .gpa = allocator,
    };
    const att = opened.addAttachment(9, .oxlint).?;
    att.opened = true;
    att.pending_diag_id = 41;
    att.pending_diag_revision = doc.table.revision;
    try mgr.docs.append(allocator, opened);

    const full_resp =
        \\{"kind":"full","resultId":"rev-1","items":[{"range":{"start":{"line":0,"character":9},"end":{"line":0,"character":12}},"severity":2,"code":"typescript(no-explicit-any)","source":"oxc","message":"Unexpected any. Specify a different type."}]}
    ;
    try std.testing.expect(mgr.handleReadyResponse(allocator, scratch.allocator(), &mgr.sessions.items[0], 9, 41, full_resp, &doc));
    try std.testing.expect(att.pending_diag_id == null);
    try std.testing.expectEqualStrings("rev-1", att.diagResultId().?);
    const diags = mgr.diagnosticsFor(&doc);
    try std.testing.expectEqual(@as(usize, 1), diags.len);
    try std.testing.expect(diags[0].from_linter);
    try std.testing.expectEqualStrings("oxlint", diags[0].source);
    try std.testing.expectEqualStrings("typescript(no-explicit-any)", diags[0].code);

    att.pending_diag_id = 42;
    att.pending_diag_revision = doc.table.revision;
    const unchanged_resp =
        \\{"kind":"unchanged","resultId":"rev-1"}
    ;
    try std.testing.expect(!mgr.handleReadyResponse(allocator, scratch.allocator(), &mgr.sessions.items[0], 9, 42, unchanged_resp, &doc));
    try std.testing.expectEqual(@as(usize, 1), mgr.diagnosticsFor(&doc).len);
}

test "LinterProbeCache separates project and linter probes and evicts LRU entries" {
    const gpa = std.testing.allocator;
    var cache: LinterProbeCache = .{};
    defer cache.deinit(gpa);

    cache.insert(gpa, "C:\\repo\\pkg1", "C:\\repo", .typescript, false, "C:\\repo\\pkg1");
    cache.insert(gpa, "C:\\repo\\pkg1", "C:\\repo", .typescript, true, null);
    try std.testing.expectEqualStrings("C:\\repo\\pkg1", cache.lookup("C:\\repo\\pkg1", "C:\\repo", .typescript, false).hit.?);
    try std.testing.expectEqual(@as(?[]const u8, null), cache.lookup("C:\\repo\\pkg1", "C:\\repo", .typescript, true).hit);

    var buf: [64]u8 = undefined;
    for (0..130) |i| {
        const dir = try std.fmt.bufPrint(&buf, "C:\\repo\\sub{d}", .{i});
        cache.insert(gpa, dir, "C:\\repo", .eslint, true, dir);
    }
    try std.testing.expectEqual(@as(usize, 128), cache.len);
    // Entry 0..1 were evicted when inserting 130 entries plus the initial 2.
    try std.testing.expect(cache.lookup("C:\\repo\\pkg1", "C:\\repo", .typescript, false) == .miss);
    try std.testing.expectEqualStrings("C:\\repo\\sub129", cache.lookup("C:\\repo\\sub129", "C:\\repo", .eslint, true).hit.?);
}

test "BlockedRootCache tracks multiple monorepo roots per kind and removes unblocked roots" {
    const gpa = std.testing.allocator;
    var blocked: BlockedRootCache = .{};
    defer blocked.deinit(gpa);

    blocked.insert(gpa, .eslint, "C:\\repo\\app-a");
    blocked.insert(gpa, .eslint, "C:\\repo\\app-b");
    try std.testing.expect(blocked.contains(.eslint, "C:\\repo\\app-a"));
    try std.testing.expect(blocked.contains(.eslint, "C:\\repo\\app-b"));
    try std.testing.expect(!blocked.contains(.oxlint, "C:\\repo\\app-a"));

    blocked.remove(gpa, .eslint, "C:\\repo\\app-a");
    try std.testing.expect(!blocked.contains(.eslint, "C:\\repo\\app-a"));
    try std.testing.expect(blocked.contains(.eslint, "C:\\repo\\app-b"));

    var buf: [64]u8 = undefined;
    for (0..35) |i| {
        const root = try std.fmt.bufPrint(&buf, "C:\\repo\\pkg-{d}", .{i});
        blocked.insert(gpa, .eslint, root);
    }
    try std.testing.expectEqual(@as(usize, 32), blocked.len);
    try std.testing.expect(blocked.contains(.eslint, "C:\\repo\\pkg-34"));
}
