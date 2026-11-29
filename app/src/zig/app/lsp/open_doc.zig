const std = @import("std");
const editor = @import("../../editor/document.zig");
const types = @import("types.zig");
const uri_mod = @import("uri.zig");

const Document = editor.Document;
const PieceTable = editor.PieceTable;
const Allocator = std.mem.Allocator;
const Position = types.Position;
const Range = types.Range;
const Diagnostic = types.Diagnostic;

pub const Change = struct {
    range: Range,
    offset: usize,
    len: usize,
};

pub const OpenDoc = struct {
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

    pub fn deinit(self: *OpenDoc) void {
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

    pub fn resetChanges(self: *OpenDoc) void {
        self.changes.clearRetainingCapacity();
        self.text.clearRetainingCapacity();
        self.collapsed = false;
    }

    pub fn beforeChange(context: *anyopaque, table: *const PieceTable, start: usize, end: usize, text: []const u8) void {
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

pub const ContentChanges = struct {
    opened: *const OpenDoc,

    pub fn jsonStringify(self: ContentChanges, out: *std.json.Stringify) !void {
        try out.beginArray();
        for (self.opened.changes.items) |change| {
            try out.write(.{ .range = change.range, .text = self.opened.text.items[change.offset..][0..change.len] });
        }
        try out.endArray();
    }
};
