const std = @import("std");
const PieceTable = @import("../editor/piece_table.zig").PieceTable;
const CursorSet = @import("../editor/cursor.zig").CursorSet;
const visual_col = @import("../editor/visual_col.zig");
const wrap = @import("../editor/wrap.zig");
const Rect = @import("../workspace/pane_tree.zig").Rect;
const Allocator = std.mem.Allocator;

pub const text_top: f32 = 4;
pub const max_row_bytes = 4096;

pub const EditorView = struct {
    rows: wrap.View,
    viewport: Rect,
    code_x: f32,
    cell_w: f32,
    cell_h: f32,
    scroll_x: f32,
    scroll_y: f32,
    tab_size: u8,

    pub fn rowX(self: EditorView, row: wrap.Row) f32 {
        return self.code_x + @as(f32, @floatFromInt(row.indent())) * self.cell_w;
    }

    pub fn rowY(self: EditorView, row: usize) f32 {
        return self.viewport.y + text_top + @as(f32, @floatFromInt(row)) * self.cell_h - self.scroll_y;
    }

    pub fn pointAt(self: EditorView, offset: usize, gpa: Allocator, scratch: *std.ArrayList(u8)) struct { x: f32, y: f32 } {
        const row = self.rows.rowForOffset(offset);
        const col = self.columnAt(row, offset, gpa, scratch);
        return .{ .x = self.rowX(row) + @as(f32, @floatFromInt(col)) * self.cell_w - self.scroll_x, .y = self.rowY(row.index) };
    }

    pub fn columnAt(self: EditorView, row: wrap.Row, offset: usize, gpa: Allocator, scratch: *std.ArrayList(u8)) usize {
        const end = boundedEnd(self.rows.table, row.start, @min(offset, row.end), max_row_bytes);
        const bytes = readSpan(self.rows.table, row.start, end, gpa, scratch) catch return end - row.start;
        return visual_col.visualSpanWidth(bytes, 0, self.tab_size);
    }

    fn offsetOnRow(self: EditorView, row: wrap.Row, column: usize, keep_row: bool, gpa: Allocator, scratch: *std.ArrayList(u8)) usize {
        const end = boundedEnd(self.rows.table, row.start, row.end, max_row_bytes);
        const bytes = readSpan(self.rows.table, row.start, end, gpa, scratch) catch return row.start;
        var byte = visual_col.byteOffsetAtVisualCol(bytes, column, self.tab_size);
        // Vertical movement must not skip the target row just because a shared
        // boundary is painted at the start of the next row.
        if (keep_row and !row.last and row.start + byte == row.end and byte != 0) {
            byte -= 1;
            while (byte != 0 and bytes[byte] & 0xC0 == 0x80) byte -= 1;
        }
        return row.start + byte;
    }

    pub fn offsetAt(self: EditorView, x: f32, y: f32, gpa: Allocator, scratch: *std.ArrayList(u8)) usize {
        const row_pos = @max(0, y - self.viewport.y - text_top + self.scroll_y) / self.cell_h;
        const row = self.rows.rowAt(@intFromFloat(@floor(row_pos)));
        const col = @max(0, x - self.rowX(row) + self.scroll_x) / self.cell_w;
        return self.offsetOnRow(row, @intFromFloat(@round(col)), false, gpa, scratch);
    }

    pub fn moveVertical(self: EditorView, cursors: *CursorSet, delta: isize, extend: bool, gpa: Allocator, scratch: *std.ArrayList(u8)) void {
        if (self.rows.cache == null) return cursors.moveVertical(self.rows.table, delta, extend);
        for (cursors.items.items) |*sel| {
            const row = self.rows.rowForOffset(sel.head);
            const col = sel.preferred_col orelse row.indent() + self.columnAt(row, sel.head, gpa, scratch);
            const target = self.rows.rowAt(@intCast(@max(0, @as(isize, @intCast(row.index)) + delta)));
            if (target.index != row.index) sel.head = self.offsetOnRow(target, col -| target.indent(), true, gpa, scratch);
            if (!extend) sel.anchor = sel.head;
            sel.preferred_col = col;
        }
        cursors.normalize();
    }
};

pub fn readSpan(table: *const PieceTable, start: usize, end: usize, gpa: Allocator, scratch: *std.ArrayList(u8)) ![]const u8 {
    return table.contiguousSlice(start, end) orelse blk: {
        try scratch.resize(gpa, end - start);
        _ = table.copyRange(start, end, scratch.items);
        break :blk scratch.items;
    };
}

pub fn boundedEnd(table: *const PieceTable, start: usize, end: usize, limit: usize) usize {
    if (end - start <= limit) return end;
    var clipped = start + limit;
    while (clipped > start and (table.byteAt(clipped) orelse 0) & 0xC0 == 0x80) clipped -= 1;
    return clipped;
}

test "EditorView vertical movement keeps target wrapped row on multibyte boundary" {
    const gpa = std.testing.allocator;
    var table = try PieceTable.initFromBytes(gpa, "abcdefghij\n1234😀56789\nend");
    defer table.deinit(gpa);
    const rows = wrap.CacheSet.prepare(&table, gpa, 8, 4);
    const view: EditorView = .{
        .rows = rows,
        .viewport = .{ .x = 0, .y = 0, .width = 200, .height = 200 },
        .code_x = 40,
        .cell_w = 8,
        .cell_h = 16,
        .scroll_x = 0,
        .scroll_y = 0,
        .tab_size = 4,
    };
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(gpa);
    var cursors = try CursorSet.init(gpa);
    defer cursors.deinit(gpa);

    // Start near the right edge of logical line 0, then move down through wrapped line 1.
    try cursors.setSingle(gpa, .caret(7));
    view.moveVertical(&cursors, 1, false, gpa, &scratch);
    const r1 = rows.rowForOffset(cursors.primarySelection().head);
    try std.testing.expectEqual(@as(usize, 1), r1.index);
    // Moving down onto the first wrapped row of line 1 must stay on that row
    // and land on a valid UTF-8 codepoint boundary.
    view.moveVertical(&cursors, 1, false, gpa, &scratch);
    const head2 = cursors.primarySelection().head;
    const r2 = rows.rowForOffset(head2);
    try std.testing.expectEqual(@as(usize, 2), r2.index);
    try std.testing.expect((table.byteAt(head2) orelse 0) & 0xC0 != 0x80);
    // Point -> offset round-trip on a continuation row.
    const pt = view.pointAt(head2, gpa, &scratch);
    try std.testing.expectEqual(head2, view.offsetAt(pt.x, pt.y + view.cell_h * 0.5, gpa, &scratch));
}
