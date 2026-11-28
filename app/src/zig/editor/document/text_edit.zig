const std = @import("std");
const pt = @import("../piece_table.zig");
const cursor = @import("../cursor.zig");
const history = @import("../history.zig");
const doc_mod = @import("../document.zig");

const Document = doc_mod.Document;
const PieceTable = pt.PieceTable;
const Selection = cursor.Selection;
const CursorSet = cursor.CursorSet;
const EditOp = history.EditOp;

pub const TextEdit = struct { start: usize, end: usize, text: []const u8 };
pub const PrimarySelection = struct { anchor: usize, head: usize };

pub fn textEditLessThan(_: void, a: TextEdit, b: TextEdit) bool {
    return if (a.start == b.start) a.end > b.end else a.start < b.start;
}

/// Maps sorted cursor endpoints across ascending, non-overlapping text edits in original coordinates.
pub const TextEditMap = struct {
    pub const Affinity = enum { before, after };

    edits: []const TextEdit,
    index: usize = 0,
    inserted: usize = 0,
    removed: usize = 0,

    pub fn offset(self: *TextEditMap, pos: usize, affinity: Affinity) usize {
        while (self.index < self.edits.len) : (self.index += 1) {
            const edit = self.edits[self.index];
            if (pos < edit.start) break;
            if (pos == edit.start and edit.start == edit.end) {
                var mapped = self.shifted(pos);
                if (affinity == .after) {
                    for (self.edits[self.index..]) |insertion| {
                        if (insertion.start != pos or insertion.end != pos) break;
                        mapped += insertion.text.len;
                    }
                }
                return mapped;
            }
            if (pos < edit.end) {
                const within = if (affinity == .after) edit.text.len else @min(pos - edit.start, edit.text.len);
                return self.shifted(edit.start) + within;
            }
            self.inserted += edit.text.len;
            self.removed += edit.end - edit.start;
        }
        return self.shifted(pos);
    }

    pub fn shifted(self: *const TextEditMap, pos: usize) usize {
        return pos - self.removed + self.inserted;
    }

    pub fn selection(self: *TextEditMap, sel: Selection, start: Affinity, end: Affinity) Selection {
        const lo = self.offset(sel.start(), start);
        const hi = if (sel.isEmpty()) lo else self.offset(sel.end(), end);
        return if (sel.anchor <= sel.head) .{ .anchor = lo, .head = hi } else .{ .anchor = hi, .head = lo };
    }
};

pub fn textBoundary(bytes: []const u8, offset: usize) bool {
    return offset == 0 or offset == bytes.len or
        (bytes[offset] & 0xc0 != 0x80 and !(bytes[offset - 1] == '\r' and bytes[offset] == '\n'));
}

pub const FormatCursorMap = struct {
    text: []const u8,
    start: usize,
    old_end: usize,
    new_end: usize,
    line: usize,
    line_start: usize,
    line_end: ?usize = null,

    // Called in ascending order: scan each formatted line at most once.
    pub fn offset(self: *FormatCursorMap, old: *const PieceTable, pos: usize) usize {
        if (pos <= self.start) return pos;
        if (pos >= self.old_end) return self.new_end + (pos - self.old_end);
        const lc = old.offsetToLineCol(pos);
        var end = self.line_end orelse self.nextLineEnd();
        while (self.line < lc.line and end < self.new_end) {
            self.line += 1;
            self.line_start = end + 1;
            end = self.nextLineEnd();
        }
        var mapped = std.math.clamp(self.line_start + @min(lc.col, end - self.line_start), self.start, self.new_end);
        while (!textBoundary(self.text, mapped)) mapped -= 1;
        return mapped;
    }

    fn nextLineEnd(self: *FormatCursorMap) usize {
        const end = if (std.mem.findScalar(u8, self.text[self.line_start..self.new_end], '\n')) |i|
            self.line_start + i
        else
            self.new_end;
        self.line_end = end;
        return end;
    }
};

pub fn applyTextEditsWithSelection(
    doc: *Document,
    gpa: std.mem.Allocator,
    edits: []const TextEdit,
    primary: usize,
    primary_sel: ?PrimarySelection,
    timestamp_ms: i64,
) !void {
    if (primary >= edits.len) return error.InvalidTextEdit;
    var previous_end: usize = 0;
    var inserted_bytes: usize = 0;
    var inserted_lines: usize = 0;
    var delta_before_primary: isize = 0;
    for (edits, 0..) |edit, i| {
        if (edit.start < previous_end or edit.end < edit.start or edit.end > doc.table.totalBytes())
            return error.InvalidTextEdit;
        previous_end = edit.end;
        inserted_bytes += edit.text.len;
        inserted_lines += std.mem.count(u8, edit.text, "\n");
        if (i < primary) delta_before_primary += @as(isize, @intCast(edit.text.len)) - @as(isize, @intCast(edit.end - edit.start));
    }

    const base_pos = @as(usize, @intCast(@as(isize, @intCast(edits[primary].start)) + delta_before_primary));
    const after = if (primary_sel) |ps| Selection{
        .anchor = base_pos + @min(ps.anchor, edits[primary].text.len),
        .head = base_pos + @min(ps.head, edits[primary].text.len),
    } else Selection.caret(base_pos + edits[primary].text.len);
    try commitTextEdits(doc, gpa, edits, inserted_bytes, inserted_lines, &.{after}, 0, timestamp_ms);
}

pub fn applyFormatted(doc: *Document, gpa: std.mem.Allocator, before: []const u8, after: []const u8, timestamp_ms: i64) !bool {
    var start = std.mem.indexOfDiff(u8, before, after) orelse return false;
    while (!textBoundary(before, start) or !textBoundary(after, start)) start -= 1;
    var old_end = before.len;
    var new_end = after.len;
    while (old_end > start and new_end > start and before[old_end - 1] == after[new_end - 1]) {
        old_end -= 1;
        new_end -= 1;
    }
    while (!textBoundary(before, old_end) or !textBoundary(after, new_end)) {
        old_end += 1;
        new_end += 1;
    }

    var local: [8]Selection = undefined;
    const count = doc.cursors.items.items.len;
    const mapped = if (count <= local.len) local[0..count] else try gpa.alloc(Selection, count);
    defer if (count > local.len) gpa.free(mapped);
    const first_line = doc.table.offsetToLineCol(start).line;
    var mapper: FormatCursorMap = .{
        .text = after,
        .start = start,
        .old_end = old_end,
        .new_end = new_end,
        .line = first_line,
        .line_start = doc.table.lineRange(first_line).start,
    };
    for (doc.cursors.items.items, mapped) |sel, *out| {
        const lo = mapper.offset(&doc.table, sel.start());
        const hi = if (sel.isEmpty()) lo else mapper.offset(&doc.table, sel.end());
        out.* = if (sel.anchor <= sel.head) .{ .anchor = lo, .head = hi } else .{ .anchor = hi, .head = lo };
    }
    var cursors: CursorSet = .{ .items = .fromOwnedSlice(mapped), .primary = doc.cursors.primary };
    cursors.normalize();

    const text = after[start..new_end];
    try commitTextEdits(doc, gpa, &.{.{ .start = start, .end = old_end, .text = text }}, text.len, std.mem.count(u8, text, "\n"), cursors.items.items, cursors.primary, timestamp_ms);
    if (std.mem.findScalar(u8, after, '\n')) |end| {
        doc.table.line_ending = if (end > 0 and after[end - 1] == '\r') .crlf else .lf;
    }
    return true;
}

pub fn commitTextEdits(
    doc: *Document,
    gpa: std.mem.Allocator,
    edits: []const TextEdit,
    inserted_bytes: usize,
    inserted_lines: usize,
    after: []const Selection,
    after_primary: usize,
    timestamp_ms: i64,
) !void {
    // Reserve before recording; the edit phase cannot allocate or partially apply.
    try doc.table.add.ensureUnusedCapacity(gpa, inserted_bytes);
    try doc.table.pieces.ensureUnusedCapacity(gpa, 3 * edits.len);
    try doc.syntax_cache.states.ensureTotalCapacity(gpa, doc.table.lineCount() + inserted_lines);
    const line_hint = doc.table.offsetToLineCol(edits[0].start).line;

    const ops = try gpa.alloc(EditOp, edits.len);
    errdefer gpa.free(ops);
    var prepared: usize = 0;
    errdefer for (ops[0..prepared]) |op| op.deinit(gpa);
    while (prepared < edits.len) : (prepared += 1) {
        const edit = edits[edits.len - 1 - prepared];
        const deleted = try doc.table.copyRangeAlloc(gpa, edit.start, edit.end);
        errdefer if (deleted.len != 0) gpa.free(deleted);
        ops[prepared] = .{
            .offset = edit.start,
            .deleted = deleted,
            .inserted = try gpa.dupe(u8, edit.text),
        };
    }
    try doc.history.recordOwned(gpa, .fromOwnedSlice(ops), doc.cursors.items.items, doc.cursors.primary, after, after_primary, .other, timestamp_ms, line_hint);
    var index = edits.len;
    while (index != 0) {
        index -= 1;
        const edit = edits[index];
        doc.table.delete(gpa, edit.start, edit.end - edit.start) catch unreachable;
        doc.table.insert(gpa, edit.start, edit.text) catch unreachable;
    }
    doc.cursors.restoreSlice(gpa, after, after_primary) catch unreachable;
    doc.syntax_cache.invalidateFrom(line_hint);
}

pub fn lineEndAffinity(doc: *const Document, sel: Selection) TextEditMap.Affinity {
    return if (!sel.isEmpty() and doc.table.offsetToLineCol(sel.end()).col == 0) .before else .after;
}

pub fn applyTrackedTextEdits(doc: *Document, gpa: std.mem.Allocator, edits: []const TextEdit, timestamp_ms: i64) !void {
    if (edits.len == 0) return;
    const sels = doc.cursors.items.items;
    var local: [8]Selection = undefined;
    const after = if (sels.len <= local.len) local[0..sels.len] else try gpa.alloc(Selection, sels.len);
    defer if (sels.len > local.len) gpa.free(after);
    var mapper: TextEditMap = .{ .edits = edits };
    for (sels, after) |sel, *mapped| mapped.* = mapper.selection(sel, .after, lineEndAffinity(doc, sel));
    try commitMappedTextEdits(doc, gpa, edits, after, timestamp_ms);
}

pub fn commitMappedTextEdits(doc: *Document, gpa: std.mem.Allocator, edits: []const TextEdit, after: []Selection, timestamp_ms: i64) !void {
    var inserted_bytes: usize = 0;
    var inserted_lines: usize = 0;
    for (edits) |edit| {
        inserted_bytes += edit.text.len;
        inserted_lines += std.mem.count(u8, edit.text, "\n");
    }
    var mapped: CursorSet = .{ .items = .fromOwnedSlice(after), .primary = doc.cursors.primary };
    mapped.normalize();
    try commitTextEdits(doc, gpa, edits, inserted_bytes, inserted_lines, mapped.items.items, mapped.primary, timestamp_ms);
}
