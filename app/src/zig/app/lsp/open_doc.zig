const std = @import("std");
const editor = @import("../../editor/document.zig");
const types = @import("types.zig");
const uri_mod = @import("uri.zig");
const diagnostics_mod = @import("diagnostics.zig");

const Document = editor.Document;
const PieceTable = editor.PieceTable;
const Allocator = std.mem.Allocator;
const Position = types.Position;
const Range = types.Range;
const Diagnostic = types.Diagnostic;
const ServerKind = types.ServerKind;

pub const Change = struct {
    range: Range,
    offset: usize,
    len: usize,
};

pub const ServerAttachment = struct {
    token: u32,
    kind: ServerKind,
    opened: bool = false,
    incremental: bool = false,
    version: i32 = 1,
    synced_revision: u64 = 0,
    synced_end: Position = types.zero_position,
    changes: std.ArrayList(Change) = .empty,
    text: std.ArrayList(u8) = .empty,
    collapsed: bool = false,
    insertion_end: ?usize = null,
    diag_arena: ?std.heap.ArenaAllocator = null,
    diagnostics: std.ArrayList(Diagnostic) = .empty,
    pending_diag_id: ?u31 = null,
    pending_diag_revision: u64 = 0,
    diag_result_id_buf: [128]u8 = undefined,
    diag_result_id_len: u8 = 0,
    diag_pull_pending: bool = false,

    pub fn deinit(self: *ServerAttachment, gpa: Allocator) void {
        self.diagnostics.deinit(gpa);
        if (self.diag_arena) |*arena| arena.deinit();
        self.changes.deinit(gpa);
        self.text.deinit(gpa);
    }

    pub fn resetChanges(self: *ServerAttachment) void {
        self.changes.clearRetainingCapacity();
        self.text.clearRetainingCapacity();
        self.collapsed = false;
        self.insertion_end = null;
    }

    pub fn clearDiagnostics(self: *ServerAttachment) void {
        self.diagnostics.clearRetainingCapacity();
        if (self.diag_arena) |*arena| arena.deinit();
        self.diag_arena = null;
        self.pending_diag_id = null;
        self.diag_result_id_len = 0;
        self.diag_pull_pending = false;
    }

    pub fn diagResultId(self: *const ServerAttachment) ?[]const u8 {
        if (self.diag_result_id_len == 0) return null;
        return self.diag_result_id_buf[0..self.diag_result_id_len];
    }

    pub fn setDiagResultId(self: *ServerAttachment, id: ?[]const u8) void {
        const s = id orelse {
            self.diag_result_id_len = 0;
            return;
        };
        if (s.len == 0 or s.len > self.diag_result_id_buf.len) {
            self.diag_result_id_len = 0;
            return;
        }
        @memcpy(self.diag_result_id_buf[0..s.len], s);
        self.diag_result_id_len = @intCast(s.len);
    }

    pub fn queueChange(self: *ServerAttachment, gpa: Allocator, table: *const PieceTable, start: usize, end: usize, text: []const u8) !void {
        var cached_first: ?Position = null;
        var cached_last: ?Position = null;
        return self.queueChangeCached(gpa, table, start, end, text, &cached_first, &cached_last);
    }

    pub fn queueChangeCached(
        self: *ServerAttachment,
        gpa: Allocator,
        table: *const PieceTable,
        start: usize,
        end: usize,
        text: []const u8,
        cached_first: *?Position,
        cached_last: *?Position,
    ) !void {
        if (text.len > types.max_change_text - self.text.items.len or !std.unicode.utf8ValidateSlice(text)) return error.ChangeTooLarge;
        // Adjacent typing extends the last insertion in its original UTF-16 range.
        if (start == end and self.insertion_end == start) {
            try self.text.appendSlice(gpa, text);
            self.changes.items[self.changes.items.len - 1].len += text.len;
            self.insertion_end = start + text.len;
            return;
        }
        if (self.changes.items.len >= types.max_changes) return error.ChangeTooLarge;
        const first = cached_first.* orelse blk: {
            const pos = uri_mod.positionAt(table, start) orelse return error.InvalidPosition;
            cached_first.* = pos;
            break :blk pos;
        };
        const last = if (start == end) first else cached_last.* orelse blk: {
            const pos = uri_mod.positionAt(table, end) orelse return error.InvalidPosition;
            cached_last.* = pos;
            break :blk pos;
        };
        const offset = self.text.items.len;
        try self.text.appendSlice(gpa, text);
        try self.changes.append(gpa, .{ .range = .{ .start = first, .end = last }, .offset = offset, .len = text.len });
        self.insertion_end = if (start == end) start + text.len else null;
    }
};

pub const OpenDoc = struct {
    doc: *Document,
    uri: []const u8,
    path_lower: []const u8,
    workspace: ?[]const u8,
    language_id: []const u8,
    gpa: Allocator,
    attachments: [types.max_doc_servers]ServerAttachment = undefined,
    attachment_len: usize = 0,
    companions_probed: bool = false,
    full_sync_deadline: i64 = 0,
    diag_pull_deadline: i64 = 0,
    // Holds shallow copies of Diagnostic entries whose message/source/code slices live in
    // each attachment's diag_arena. Always call rebuildDiagnostics() or clear this list
    // before mutating or freeing any attachment's diag_arena.
    diagnostics: std.ArrayList(Diagnostic) = .empty,
    error_count: u16 = 0,
    warning_count: u16 = 0,

    pub fn deinit(self: *OpenDoc) void {
        const gpa = self.gpa;
        if (self.doc.table.change_observer) |observer| {
            if (observer.context == @as(*anyopaque, @ptrCast(self))) self.doc.table.change_observer = null;
        }
        self.diagnostics.deinit(gpa);
        for (self.slice()) |*att| att.deinit(gpa);
        if (self.workspace) |ws| gpa.free(ws);
        gpa.free(self.path_lower);
        gpa.free(self.uri);
        gpa.destroy(self);
    }

    pub fn slice(self: *OpenDoc) []ServerAttachment {
        return self.attachments[0..self.attachment_len];
    }

    pub fn sliceConst(self: *const OpenDoc) []const ServerAttachment {
        return self.attachments[0..self.attachment_len];
    }

    pub fn primary(self: *OpenDoc) ?*ServerAttachment {
        for (self.slice()) |*att| {
            if (!att.kind.isLinter()) return att;
        }
        return null;
    }

    pub fn primaryConst(self: *const OpenDoc) ?*const ServerAttachment {
        for (self.sliceConst()) |*att| {
            if (!att.kind.isLinter()) return att;
        }
        return null;
    }

    pub fn findByToken(self: *OpenDoc, token: u32) ?*ServerAttachment {
        for (self.slice()) |*att| {
            if (att.token == token) return att;
        }
        return null;
    }

    pub fn findByTokenConst(self: *const OpenDoc, token: u32) ?*const ServerAttachment {
        for (self.sliceConst()) |*att| {
            if (att.token == token) return att;
        }
        return null;
    }

    pub fn addAttachment(self: *OpenDoc, token: u32, kind: ServerKind) ?*ServerAttachment {
        if (self.findByToken(token)) |existing| return existing;
        if (self.attachment_len >= types.max_doc_servers) return null;
        const slot = &self.attachments[self.attachment_len];
        slot.* = .{ .token = token, .kind = kind };
        self.attachment_len += 1;
        return slot;
    }

    pub fn removeAttachment(self: *OpenDoc, token: u32) bool {
        for (self.slice(), 0..) |*att, idx| {
            if (att.token != token) continue;
            // Clear merged shallow references before releasing the attachment's arena.
            self.diagnostics.clearRetainingCapacity();
            att.deinit(self.gpa);
            var i = idx;
            while (i + 1 < self.attachment_len) : (i += 1) {
                self.attachments[i] = self.attachments[i + 1];
            }
            self.attachment_len -= 1;
            self.rebuildDiagnostics();
            return true;
        }
        return false;
    }

    pub fn clearAllDiagnostics(self: *OpenDoc) void {
        self.diagnostics.clearRetainingCapacity();
        self.error_count = 0;
        self.warning_count = 0;
        for (self.slice()) |*att| att.clearDiagnostics();
    }

    pub fn rebuildDiagnostics(self: *OpenDoc) void {
        var lists: [types.max_doc_servers][]const Diagnostic = undefined;
        for (self.sliceConst(), 0..) |att, i| {
            lists[i] = att.diagnostics.items;
        }
        const counts = diagnostics_mod.mergeDeduplicate(self.gpa, lists[0..self.attachment_len], &self.diagnostics);
        self.error_count = counts.errors;
        self.warning_count = counts.warnings;
    }

    pub fn hasIncrementalSync(self: *const OpenDoc) bool {
        if (self.doc.table.change_observer == null) return false;
        for (self.sliceConst()) |att| {
            if (att.opened and att.incremental and !att.collapsed) return true;
        }
        return false;
    }

    pub fn beforeChange(context: *anyopaque, table: *const PieceTable, start: usize, end: usize, text: []const u8) void {
        const self: *OpenDoc = @ptrCast(@alignCast(context));
        var has_diags = self.diagnostics.items.len != 0;
        var has_inc = false;
        for (self.sliceConst()) |att| {
            if (att.diagnostics.items.len != 0) has_diags = true;
            if (att.opened and att.incremental and !att.collapsed) has_inc = true;
            if (has_diags and has_inc) break;
        }
        if (!has_diags and !has_inc) return;

        if (has_diags) {
            const delta: isize = @as(isize, @intCast(text.len)) - @as(isize, @intCast(end - start));
            const delta_lines: isize = @as(isize, @intCast(std.mem.count(u8, text, "\n"))) -
                @as(isize, @intCast(uri_mod.countNewlinesInRange(table, start, end)));
            const edit_line = table.offsetToLineCol(start).line;
            shiftDiagSlice(self.diagnostics.items, start, end, text.len, delta, delta_lines, edit_line);
            for (self.slice()) |*att| {
                shiftDiagSlice(att.diagnostics.items, start, end, text.len, delta, delta_lines, edit_line);
            }
        }
        if (!has_inc) return;
        var cached_first: ?Position = null;
        var cached_last: ?Position = null;
        for (self.slice()) |*att| {
            if (!att.opened or !att.incremental or att.collapsed) continue;
            att.queueChangeCached(self.gpa, table, start, end, text, &cached_first, &cached_last) catch {
                // Keep incremental protocol semantics: replace the last transmitted range at flush.
                att.resetChanges();
                att.collapsed = true;
            };
        }
    }
};

fn shiftDiagSlice(
    items: []Diagnostic,
    start: usize,
    end: usize,
    text_len: usize,
    delta: isize,
    delta_lines: isize,
    edit_line: usize,
) void {
    for (items) |*d| {
        if (end <= d.start) {
            d.start = @intCast(@max(0, @as(isize, @intCast(d.start)) + delta));
            d.end = @intCast(@max(@as(isize, @intCast(d.start)), @as(isize, @intCast(d.end)) + delta));
            if (d.line >= edit_line) {
                const nl = @as(isize, @intCast(d.line)) + delta_lines;
                d.line = @intCast(@max(0, nl));
            }
        } else if (start < d.end) {
            if (start < d.start) {
                d.start = start + text_len;
            }
            const new_end = @as(isize, @intCast(d.end)) + delta;
            d.end = @intCast(@max(@as(isize, @intCast(d.start)), new_end));
        }
    }
}

pub const ContentChanges = struct {
    att: *const ServerAttachment,

    pub fn jsonStringify(self: ContentChanges, out: *std.json.Stringify) !void {
        try out.beginArray();
        for (self.att.changes.items) |change| {
            try out.write(.{ .range = change.range, .text = self.att.text.items[change.offset..][0..change.len] });
        }
        try out.endArray();
    }
};
