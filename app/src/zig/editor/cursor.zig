const std = @import("std");
const pt = @import("piece_table.zig");
const PieceTable = pt.PieceTable;

pub const Selection = struct {
    anchor: usize,
    head: usize,
    preferred_col: ?usize = null,

    pub fn caret(offset: usize) Selection {
        return .{ .anchor = offset, .head = offset, .preferred_col = null };
    }

    pub fn start(self: Selection) usize {
        return @min(self.anchor, self.head);
    }

    pub fn end(self: Selection) usize {
        return @max(self.anchor, self.head);
    }

    pub fn isEmpty(self: Selection) bool {
        return self.anchor == self.head;
    }

    pub fn overlapsOrTouches(a: Selection, b: Selection) bool {
        if (a.isEmpty() and b.isEmpty()) return a.head == b.head;
        return a.start() <= b.end() and b.start() <= a.end();
    }
};

pub const CursorSet = struct {
    items: std.ArrayList(Selection),
    primary: usize,

    pub fn init(gpa: std.mem.Allocator) !CursorSet {
        var items: std.ArrayList(Selection) = .empty;
        try items.append(gpa, Selection.caret(0));
        return .{ .items = items, .primary = 0 };
    }

    pub fn deinit(self: *CursorSet, gpa: std.mem.Allocator) void {
        self.items.deinit(gpa);
        self.* = undefined;
    }

    pub fn cloneSlice(self: *const CursorSet, gpa: std.mem.Allocator) ![]Selection {
        return gpa.dupe(Selection, self.items.items);
    }

    pub fn restoreSlice(self: *CursorSet, gpa: std.mem.Allocator, saved: []const Selection, primary_idx: usize) !void {
        self.items.clearRetainingCapacity();
        try self.items.appendSlice(gpa, saved);
        if (self.items.items.len == 0) {
            try self.items.append(gpa, Selection.caret(0));
            self.primary = 0;
        } else {
            self.primary = @min(primary_idx, self.items.items.len - 1);
        }
    }

    pub fn primarySelection(self: *const CursorSet) Selection {
        if (self.items.items.len == 0) return Selection.caret(0);
        return self.items.items[@min(self.primary, self.items.items.len - 1)];
    }

    pub fn setSingle(self: *CursorSet, gpa: std.mem.Allocator, sel: Selection) !void {
        self.items.clearRetainingCapacity();
        try self.items.append(gpa, sel);
        self.primary = 0;
    }

    pub fn collapseToPrimary(self: *CursorSet) void {
        if (self.items.items.len <= 1) return;
        const p = self.primarySelection();
        self.items.items[0] = p;
        self.items.items.len = 1;
        self.primary = 0;
    }

    pub fn addCursor(self: *CursorSet, gpa: std.mem.Allocator, sel: Selection) !void {
        try self.items.append(gpa, sel);
        self.primary = self.items.items.len - 1;
        self.normalize();
    }

    pub fn normalize(self: *CursorSet) void {
        const len = self.items.items.len;
        if (len <= 1) {
            self.primary = 0;
            return;
        }

        const tracked = self.primarySelection();

        // Insertion sort (cursor counts are small and mostly sorted).
        var i: usize = 1;
        while (i < len) : (i += 1) {
            const key = self.items.items[i];
            var j = i;
            while (j > 0 and lessThan(key, self.items.items[j - 1])) : (j -= 1) {
                self.items.items[j] = self.items.items[j - 1];
            }
            self.items.items[j] = key;
        }

        var write_idx: usize = 0;
        var primary_idx: usize = 0;
        for (self.items.items) |cur| {
            if (write_idx == 0) {
                self.items.items[0] = cur;
                if (cur.start() == tracked.start() and cur.end() == tracked.end()) {
                    primary_idx = 0;
                }
                write_idx = 1;
                continue;
            }
            var prev = &self.items.items[write_idx - 1];
            if (prev.overlapsOrTouches(cur)) {
                const new_start = @min(prev.start(), cur.start());
                const new_end = @max(prev.end(), cur.end());
                if (prev.head >= prev.anchor) {
                    prev.anchor = new_start;
                    prev.head = new_end;
                } else {
                    prev.anchor = new_end;
                    prev.head = new_start;
                }
                if (cur.start() == tracked.start() and cur.end() == tracked.end()) {
                    primary_idx = write_idx - 1;
                }
            } else {
                self.items.items[write_idx] = cur;
                if (cur.start() == tracked.start() and cur.end() == tracked.end()) {
                    primary_idx = write_idx;
                }
                write_idx += 1;
            }
        }
        self.items.items.len = write_idx;
        self.primary = @min(primary_idx, write_idx - 1);
    }

    fn lessThan(a: Selection, b: Selection) bool {
        if (a.start() != b.start()) return a.start() < b.start();
        return a.end() < b.end();
    }

    pub fn moveLeft(self: *CursorSet, table: *const PieceTable, extend: bool) void {
        for (self.items.items) |*sel| {
            if (!extend and !sel.isEmpty()) {
                const pos = sel.start();
                sel.* = Selection.caret(pos);
            } else {
                const new_head = prevCharOffset(table, sel.head);
                sel.head = new_head;
                if (!extend) sel.anchor = new_head;
                sel.preferred_col = null;
            }
        }
        self.normalize();
    }

    pub fn moveRight(self: *CursorSet, table: *const PieceTable, extend: bool) void {
        for (self.items.items) |*sel| {
            if (!extend and !sel.isEmpty()) {
                const pos = sel.end();
                sel.* = Selection.caret(pos);
            } else {
                const new_head = nextCharOffset(table, sel.head);
                sel.head = new_head;
                if (!extend) sel.anchor = new_head;
                sel.preferred_col = null;
            }
        }
        self.normalize();
    }

    pub fn moveWordLeft(self: *CursorSet, table: *const PieceTable, extend: bool) void {
        for (self.items.items) |*sel| {
            const new_head = prevWordOffset(table, sel.head);
            sel.head = new_head;
            if (!extend) sel.anchor = new_head;
            sel.preferred_col = null;
        }
        self.normalize();
    }

    pub fn moveWordRight(self: *CursorSet, table: *const PieceTable, extend: bool) void {
        for (self.items.items) |*sel| {
            const new_head = nextWordOffset(table, sel.head);
            sel.head = new_head;
            if (!extend) sel.anchor = new_head;
            sel.preferred_col = null;
        }
        self.normalize();
    }

    pub fn moveVertical(self: *CursorSet, table: *const PieceTable, delta_lines: isize, extend: bool) void {
        const total_lines = table.lineCount();
        for (self.items.items) |*sel| {
            const lc = table.offsetToLineCol(sel.head);
            const target_col = sel.preferred_col orelse lc.col;
            const signed_line = @as(isize, @intCast(lc.line)) + delta_lines;
            const new_line: usize = if (signed_line < 0)
                0
            else if (@as(usize, @intCast(signed_line)) >= total_lines)
                total_lines - 1
            else
                @intCast(signed_line);

            const range = table.lineRange(new_line);
            const raw_offset = range.start + @min(target_col, range.end - range.start);
            const new_head = clampUtf8Boundary(table, raw_offset);
            sel.head = new_head;
            if (!extend) sel.anchor = new_head;
            sel.preferred_col = target_col;
        }
        self.normalize();
    }

    pub fn moveHome(self: *CursorSet, table: *const PieceTable, extend: bool) void {
        for (self.items.items) |*sel| {
            const lc = table.offsetToLineCol(sel.head);
            const range = table.lineRange(lc.line);
            var first_non_ws = range.start;
            while (first_non_ws < range.end) {
                const b = table.byteAt(first_non_ws) orelse break;
                if (b != ' ' and b != '\t') break;
                first_non_ws += 1;
            }
            const new_head = if (sel.head == first_non_ws and first_non_ws != range.start)
                range.start
            else
                first_non_ws;
            sel.head = new_head;
            if (!extend) sel.anchor = new_head;
            sel.preferred_col = null;
        }
        self.normalize();
    }

    pub fn moveEnd(self: *CursorSet, table: *const PieceTable, extend: bool) void {
        for (self.items.items) |*sel| {
            const lc = table.offsetToLineCol(sel.head);
            const range = table.lineRange(lc.line);
            sel.head = range.end;
            if (!extend) sel.anchor = range.end;
            sel.preferred_col = null;
        }
        self.normalize();
    }

    pub fn moveDocStart(self: *CursorSet, gpa: std.mem.Allocator, extend: bool) !void {
        const anchor = if (extend) self.primarySelection().anchor else 0;
        try self.setSingle(gpa, .{ .anchor = anchor, .head = 0 });
    }

    pub fn moveDocEnd(self: *CursorSet, gpa: std.mem.Allocator, table: *const PieceTable, extend: bool) !void {
        const total = table.totalBytes();
        const anchor = if (extend) self.primarySelection().anchor else total;
        try self.setSingle(gpa, .{ .anchor = anchor, .head = total });
    }

    pub fn selectAll(self: *CursorSet, gpa: std.mem.Allocator, table: *const PieceTable) !void {
        try self.setSingle(gpa, .{ .anchor = 0, .head = table.totalBytes() });
    }

    pub fn selectWordAt(self: *CursorSet, gpa: std.mem.Allocator, table: *const PieceTable, offset_in: usize) !void {
        const total = table.totalBytes();
        if (total == 0) {
            try self.setSingle(gpa, Selection.caret(0));
            return;
        }
        const offset = @min(offset_in, total);
        var s = offset;
        var e = offset;
        while (s > 0) {
            const b = table.byteAt(s - 1) orelse break;
            if (!isWordByte(b)) break;
            s -= 1;
        }
        while (e < total) {
            const b = table.byteAt(e) orelse break;
            if (!isWordByte(b)) break;
            e += 1;
        }
        try self.setSingle(gpa, .{ .anchor = s, .head = e });
    }

    pub fn selectLineAt(self: *CursorSet, gpa: std.mem.Allocator, table: *const PieceTable, line_idx: usize) !void {
        const range = table.lineRange(line_idx);
        try self.setSingle(gpa, .{ .anchor = range.start, .head = range.end_with_eol });
    }

    /// Sublime-style Ctrl+D: if primary has no selection, select its word; otherwise find next occurrence and add cursor.
    pub fn selectNextOccurrence(self: *CursorSet, gpa: std.mem.Allocator, table: *const PieceTable) !bool {
        const prim = self.primarySelection();
        if (prim.isEmpty()) {
            const total = table.totalBytes();
            var s = prim.head;
            var e = prim.head;
            while (s > 0) {
                const b = table.byteAt(s - 1) orelse break;
                if (!isWordByte(b)) break;
                s -= 1;
            }
            while (e < total) {
                const b = table.byteAt(e) orelse break;
                if (!isWordByte(b)) break;
                e += 1;
            }
            if (e > s) {
                self.items.items[@min(self.primary, self.items.items.len - 1)] = .{ .anchor = s, .head = e };
                self.normalize();
                return true;
            }
            return false;
        }

        const needle = try table.copyRangeAlloc(gpa, prim.start(), prim.end());
        defer gpa.free(needle);
        if (needle.len == 0) return false;

        const haystack = try table.toOwnedBytes(gpa);
        defer gpa.free(haystack);

        const last_end = self.items.items[self.items.items.len - 1].end();
        const found_pos = std.mem.indexOfPos(u8, haystack, last_end, needle) orelse
            std.mem.indexOfPos(u8, haystack, 0, needle) orelse return false;

        // Do not add if an existing cursor already covers this range.
        for (self.items.items) |cur| {
            if (cur.start() == found_pos and cur.end() == found_pos + needle.len) {
                return false;
            }
        }

        try self.addCursor(gpa, .{ .anchor = found_pos, .head = found_pos + needle.len });
        return true;
    }

    pub fn addCursorVertical(self: *CursorSet, gpa: std.mem.Allocator, table: *const PieceTable, delta_lines: isize) !void {
        const prim = self.primarySelection();
        const lc = table.offsetToLineCol(prim.head);
        const total = table.lineCount();
        const signed = @as(isize, @intCast(lc.line)) + delta_lines;
        if (signed < 0 or @as(usize, @intCast(signed)) >= total) return;
        const target_line: usize = @intCast(signed);
        const target_col = prim.preferred_col orelse lc.col;
        const range = table.lineRange(target_line);
        const off = clampUtf8Boundary(table, range.start + @min(target_col, range.end - range.start));
        try self.addCursor(gpa, .{ .anchor = off, .head = off, .preferred_col = target_col });
    }

    pub fn selectLines(self: *CursorSet, gpa: std.mem.Allocator, table: *const PieceTable) !void {
        const prim = self.primarySelection();
        const start_line = table.offsetToLineCol(prim.start()).line;
        var end_line = table.offsetToLineCol(prim.end()).line;
        const end_r = table.lineRange(end_line);
        // If already ending at start of next line (after EOL), extend by 1 line cleanly.
        if (!prim.isEmpty() and prim.end() == end_r.start and end_line > start_line) {
            // already covers through previous line's EOL; add current line
            end_line = @min(end_line, table.lineCount() - 1);
        }
        const s = table.lineRange(start_line).start;
        const e = table.lineRange(end_line).end_with_eol;
        try self.setSingle(gpa, .{ .anchor = s, .head = e });
    }

    pub fn selectAllOccurrences(self: *CursorSet, gpa: std.mem.Allocator, table: *const PieceTable) !usize {
        if (self.primarySelection().isEmpty()) {
            if (!try self.selectNextOccurrence(gpa, table)) return 0;
        }
        const prim = self.primarySelection();
        const needle = try table.copyRangeAlloc(gpa, prim.start(), prim.end());
        defer gpa.free(needle);
        if (needle.len == 0) return 0;

        const haystack = try table.toOwnedBytes(gpa);
        defer gpa.free(haystack);

        self.items.clearRetainingCapacity();
        var pos: usize = 0;
        var primary_idx: usize = 0;
        while (std.mem.indexOfPos(u8, haystack, pos, needle)) |found| {
            if (found == prim.start()) primary_idx = self.items.items.len;
            try self.items.append(gpa, .{ .anchor = found, .head = found + needle.len });
            pos = found + needle.len;
        }
        if (self.items.items.len == 0) {
            try self.items.append(gpa, prim);
            self.primary = 0;
            return 0;
        }
        self.primary = primary_idx;
        return self.items.items.len;
    }
};

pub fn isWordByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_' or b >= 0x80;
}

pub fn prevCharOffset(table: *const PieceTable, offset: usize) usize {
    if (offset == 0) return 0;
    var pos = offset - 1;
    // Skip UTF-8 continuation bytes (10xxxxxx).
    while (pos > 0) {
        const b = table.byteAt(pos) orelse break;
        if ((b & 0xC0) != 0x80) break;
        pos -= 1;
    }
    return pos;
}

pub fn nextCharOffset(table: *const PieceTable, offset: usize) usize {
    const total = table.totalBytes();
    if (offset >= total) return total;
    var pos = offset + 1;
    while (pos < total) {
        const b = table.byteAt(pos) orelse break;
        if ((b & 0xC0) != 0x80) break;
        pos += 1;
    }
    return pos;
}

pub fn clampUtf8Boundary(table: *const PieceTable, offset: usize) usize {
    const total = table.totalBytes();
    if (offset >= total) return total;
    var pos = offset;
    while (pos > 0) {
        const b = table.byteAt(pos) orelse break;
        if ((b & 0xC0) != 0x80) break;
        pos -= 1;
    }
    return pos;
}

pub fn prevWordOffset(table: *const PieceTable, offset: usize) usize {
    var pos = offset;
    if (pos == 0) return 0;
    while (pos > 0) {
        const b = table.byteAt(pos - 1) orelse break;
        if (b != ' ' and b != '\t') break;
        pos -= 1;
    }
    if (pos == 0) return 0;
    const first = table.byteAt(pos - 1) orelse return pos;
    if (first == '\n' or first == '\r') {
        pos -= 1;
        if (first == '\n' and pos > 0 and table.byteAt(pos - 1) == '\r') pos -= 1;
        return pos;
    }
    const want_word = isWordByte(first);
    while (pos > 0) {
        const b = table.byteAt(pos - 1) orelse break;
        if (b == '\n' or b == '\r' or b == ' ' or b == '\t') break;
        if (isWordByte(b) != want_word) break;
        pos -= 1;
    }
    return pos;
}

pub fn nextWordOffset(table: *const PieceTable, offset: usize) usize {
    const total = table.totalBytes();
    var pos = offset;
    if (pos >= total) return total;
    const first = table.byteAt(pos) orelse return total;
    if (first == '\r' or first == '\n') {
        if (first == '\r' and pos + 1 < total and table.byteAt(pos + 1) == '\n') return pos + 2;
        return pos + 1;
    }
    if (first != ' ' and first != '\t') {
        const want_word = isWordByte(first);
        while (pos < total) {
            const b = table.byteAt(pos) orelse break;
            if (b == '\n' or b == '\r' or b == ' ' or b == '\t') break;
            if (isWordByte(b) != want_word) break;
            pos += 1;
        }
    }
    while (pos < total) {
        const b = table.byteAt(pos) orelse break;
        if (b != ' ' and b != '\t') break;
        pos += 1;
    }
    return pos;
}

test "cursor sorting merging and smart home" {
    const gpa = std.testing.allocator;
    var table = try PieceTable.initFromBytes(gpa, "    foo bar foo\nbaz");
    defer table.deinit(gpa);

    var cs = try CursorSet.init(gpa);
    defer cs.deinit(gpa);

    try cs.addCursor(gpa, Selection.caret(10));
    try cs.addCursor(gpa, Selection.caret(4));
    try cs.addCursor(gpa, .{ .anchor = 4, .head = 7 });
    // Initial caret(0) + merged [4, 7] + caret(10) = 3 cursors.
    try std.testing.expectEqual(@as(usize, 3), cs.items.items.len);

    // Smart Home: caret at 7 -> 4 (first non-ws) -> 0 (col 0).
    try cs.setSingle(gpa, Selection.caret(7));
    cs.moveHome(&table, false);
    try std.testing.expectEqual(@as(usize, 4), cs.primarySelection().head);
    cs.moveHome(&table, false);
    try std.testing.expectEqual(@as(usize, 0), cs.primarySelection().head);
}

test "cursor Ctrl+D select next occurrence and utf8" {
    const gpa = std.testing.allocator;
    var table = try PieceTable.initFromBytes(gpa, "let x = foo + foo + bar;\n// zażółć");
    defer table.deinit(gpa);

    var cs = try CursorSet.init(gpa);
    defer cs.deinit(gpa);

    try cs.setSingle(gpa, Selection.caret(9));
    try std.testing.expect(try cs.selectNextOccurrence(gpa, &table));
    try std.testing.expectEqual(@as(usize, 8), cs.primarySelection().start());
    try std.testing.expectEqual(@as(usize, 11), cs.primarySelection().end());

    try std.testing.expect(try cs.selectNextOccurrence(gpa, &table));
    try std.testing.expectEqual(@as(usize, 2), cs.items.items.len);
    try std.testing.expectEqual(@as(usize, 14), cs.items.items[1].start());

    // No 3rd occurrence of "foo"
    try std.testing.expect(!try cs.selectNextOccurrence(gpa, &table));

    // UTF-8 stepping across 'ż' (2 bytes)
    const z_pos = table.totalBytes() - "ć".len;
    try cs.setSingle(gpa, Selection.caret(z_pos));
    cs.moveRight(&table, false);
    try std.testing.expectEqual(table.totalBytes(), cs.primarySelection().head);
    cs.moveLeft(&table, false);
    try std.testing.expectEqual(z_pos, cs.primarySelection().head);
}
