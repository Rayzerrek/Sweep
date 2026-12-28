const std = @import("std");
const pt = @import("piece_table.zig");
const search_mod = @import("search.zig");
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
        if (saved.ptr != self.items.items.ptr) {
            self.items.clearRetainingCapacity();
            try self.items.appendSlice(gpa, saved);
        } else {
            self.items.items.len = saved.len;
        }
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

        // Fast O(C) sorted check; avoid O(C^2) insertion sort for large unsorted sets.
        var sorted = true;
        for (1..len) |idx| {
            if (lessThan(self.items.items[idx], self.items.items[idx - 1])) {
                sorted = false;
                break;
            }
        }
        if (!sorted) {
            if (len <= 32) {
                var i: usize = 1;
                while (i < len) : (i += 1) {
                    const key = self.items.items[i];
                    var j = i;
                    while (j > 0 and lessThan(key, self.items.items[j - 1])) : (j -= 1) {
                        self.items.items[j] = self.items.items[j - 1];
                    }
                    self.items.items[j] = key;
                }
            } else {
                const Cmp = struct {
                    fn lt(_: void, a: Selection, b: Selection) bool {
                        return lessThan(a, b);
                    }
                };
                std.mem.sort(Selection, self.items.items, {}, Cmp.lt);
            }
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
        try self.setSingle(gpa, wordAt(table, offset_in));
    }

    pub fn selectLineAt(self: *CursorSet, gpa: std.mem.Allocator, table: *const PieceTable, line_idx: usize) !void {
        const range = table.lineRange(line_idx);
        try self.setSingle(gpa, .{ .anchor = range.start, .head = range.end_with_eol });
    }

    /// Expand the caret's word, or add the next unselected literal match.
    pub fn selectNextOccurrence(self: *CursorSet, gpa: std.mem.Allocator, table: *const PieceTable) !bool {
        return self.advanceOccurrence(gpa, table, false);
    }

    /// Move the most recently added selection without changing the other selections.
    pub fn skipNextOccurrence(self: *CursorSet, gpa: std.mem.Allocator, table: *const PieceTable) !bool {
        return self.advanceOccurrence(gpa, table, true);
    }

    fn advanceOccurrence(self: *CursorSet, gpa: std.mem.Allocator, table: *const PieceTable, move: bool) !bool {
        const prim = self.primarySelection();
        if (prim.isEmpty()) {
            const word = wordAt(table, prim.head);
            if (word.isEmpty()) return false;
            self.items.items[self.primary] = word;
            self.normalize();
            return true;
        }

        const needle_len = prim.end() - prim.start();
        var needle_stack: [256]u8 = undefined;
        const needle_heap = if (needle_len > needle_stack.len) try gpa.alloc(u8, needle_len) else null;
        defer if (needle_heap) |buf| gpa.free(buf);
        const needle = if (needle_heap) |buf| buf else needle_stack[0..needle_len];
        _ = table.copyRange(prim.start(), prim.end(), needle);

        var index = self.primary + 1;
        const total = table.totalBytes();
        const next = self.findUnselected(table, needle, prim.end(), total, &index) orelse wrapped: {
            index = 0;
            break :wrapped self.findUnselected(table, needle, 0, prim.start(), &index) orelse return false;
        };
        if (move) {
            const items = self.items.items;
            const old = self.primary;
            if (index > old) {
                index -= 1;
                std.mem.copyForwards(Selection, items[old..index], items[old + 1 .. index + 1]);
            } else {
                std.mem.copyBackwards(Selection, items[index + 1 .. old + 1], items[index..old]);
            }
            items[index] = next;
        } else {
            try self.items.insert(gpa, index, next);
        }
        self.primary = index;
        return true;
    }

    fn findUnselected(self: *const CursorSet, table: *const PieceTable, needle: []const u8, from: usize, limit: usize, index: *usize) ?Selection {
        const items = self.items.items;
        var pos = from;
        search: while (search_mod.findNextLiteral(table, pos, limit, needle)) |start| {
            const end = start + needle.len;
            while (index.* < items.len) : (index.* += 1) {
                const cur = items[index.*];
                // Nonempty matches can abut without merging. Don't insert a
                // match where an existing caret already sits.
                if (cur.end() < start or (cur.end() == start and !cur.isEmpty())) continue;
                if (cur.start() > end or (cur.start() == end and !cur.isEmpty())) break;
                pos = @max(start + 1, cur.end() + @intFromBool(cur.isEmpty()));
                continue :search;
            }
            return .{ .anchor = start, .head = end };
        }
        return null;
    }

    pub fn insertCursorsAtLineEnds(self: *CursorSet, gpa: std.mem.Allocator, table: *const PieceTable) !void {
        var next: std.ArrayList(Selection) = .empty;
        defer next.deinit(gpa);
        var primary: usize = 0;
        for (self.items.items, 0..) |sel, idx| {
            if (sel.isEmpty()) continue;
            const start_line = table.offsetToLineCol(sel.start()).line;
            const end = table.offsetToLineCol(sel.end());
            // The final line gets a cursor at the selection endpoint, unless
            // the selection stops before any of that line's text.
            for (start_line..end.line + @intFromBool(end.col != 0)) |line| {
                const line_end = table.lineRange(line).end;
                const offset = @min(line_end, sel.end());
                if (next.items.len == 0 or next.items[next.items.len - 1].head != offset) {
                    try next.append(gpa, Selection.caret(offset));
                }
                if (idx == self.primary and line == start_line) primary = next.items.len - 1;
            }
        }
        if (next.items.len == 0) return;
        std.mem.swap(std.ArrayList(Selection), &self.items, &next);
        self.primary = primary;
    }

    pub fn jumpToBracket(self: *CursorSet, table: *const PieceTable) void {
        var changed = false;
        for (self.items.items) |*sel| {
            if (bracketDestination(table, sel.head)) |offset| {
                sel.* = Selection.caret(offset);
                changed = true;
            }
        }
        if (changed) self.normalize();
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
        const end_line = table.offsetToLineCol(prim.end()).line;
        const s = table.lineRange(start_line).start;
        const e = table.lineRange(end_line).end_with_eol;
        try self.setSingle(gpa, .{ .anchor = s, .head = e });
    }

    pub fn selectAllOccurrences(self: *CursorSet, gpa: std.mem.Allocator, table: *const PieceTable) !usize {
        const prim = self.primarySelection();
        return self.collectOccurrences(gpa, table, if (prim.isEmpty()) wordAt(table, prim.head) else prim, false);
    }

    pub fn selectAllWords(self: *CursorSet, gpa: std.mem.Allocator, table: *const PieceTable) !usize {
        return self.collectOccurrences(gpa, table, wordAt(table, self.primarySelection().head), true);
    }

    fn collectOccurrences(self: *CursorSet, gpa: std.mem.Allocator, table: *const PieceTable, source: Selection, whole_word: bool) !usize {
        if (source.isEmpty()) return 0;
        const needle_len = source.end() - source.start();
        var needle_stack: [256]u8 = undefined;
        const needle_heap = if (needle_len > needle_stack.len) try gpa.alloc(u8, needle_len) else null;
        defer if (needle_heap) |buf| gpa.free(buf);
        const needle = if (needle_heap) |buf| buf else needle_stack[0..needle_len];
        _ = table.copyRange(source.start(), source.end(), needle);

        const total = table.totalBytes();
        self.items.clearRetainingCapacity();
        self.primary = 0;
        var pos: usize = 0;
        while (search_mod.findNextLiteral(table, pos, total, needle)) |found| {
            const end = found + needle.len;
            if (whole_word and ((found > 0 and isWordByte(table.byteAt(found - 1).?)) or
                (end < total and isWordByte(table.byteAt(end).?))))
            {
                pos = found + 1;
                continue;
            }
            const idx = self.items.items.len;
            try self.items.append(gpa, .{ .anchor = found, .head = end });
            if (found == source.start()) self.primary = idx;
            pos = end;
        }
        return self.items.items.len;
    }
};

fn wordAt(table: *const PieceTable, offset_in: usize) Selection {
    const offset = @min(offset_in, table.totalBytes());
    var start = offset;
    var end = offset;
    while (start > 0 and isWordByte(table.byteAt(start - 1).?)) start -= 1;
    while (table.byteAt(end)) |byte| {
        if (!isWordByte(byte)) break;
        end += 1;
    }
    return .{ .anchor = start, .head = end };
}

fn bracketDestination(table: *const PieceTable, offset: usize) ?usize {
    // At a boundary prefer the bracket starting at the caret.
    if (matchingBracketAt(table, offset)) |match| return match;
    if (offset > 0) {
        if (matchingBracketAt(table, offset - 1)) |match| return match;
    }
    const open = scanBrackets(table, offset, .backward, true) orelse return null;
    const close = scanBrackets(table, offset, .forward, true) orelse return null;
    return if (otherBracket(open.byte) == close.byte) close.offset else null;
}

fn matchingBracketAt(table: *const PieceTable, offset: usize) ?usize {
    const byte = table.byteAt(offset) orelse return null;
    const other = otherBracket(byte) orelse return null;
    const match = (if (isOpeningBracket(byte))
        scanBrackets(table, offset + 1, .forward, true)
    else
        scanBrackets(table, offset, .backward, true)) orelse return null;
    return if (match.byte == other) match.offset else null;
}

fn otherBracket(byte: u8) ?u8 {
    return switch (byte) {
        '(' => ')',
        '[' => ']',
        '{' => '}',
        ')' => '(',
        ']' => '[',
        '}' => '{',
        else => null,
    };
}

fn isOpeningBracket(byte: u8) bool {
    return byte == '(' or byte == '[' or byte == '{';
}

const BracketDirection = enum { forward, backward };
const Bracket = struct { offset: usize, byte: u8 };

fn scanBrackets(table: *const PieceTable, from: usize, comptime direction: BracketDirection, comptime check_types: bool) ?Bracket {
    var expected: [128]u8 = undefined;
    var heap_expected: std.ArrayList(u8) = .empty;
    defer heap_expected.deinit(std.heap.page_allocator);

    const pieces = table.pieces.items;
    if (pieces.len == 0) return null;
    const total = table.totalBytes();
    var depth: usize = 0;
    var heap_overflowed = false;

    // Locate starting piece once instead of calling table.byteAt() per byte.
    const anchor = if (direction == .forward) from else if (from == 0) return null else from - 1;
    if (anchor >= total) return null;
    var lo: usize = 0;
    var hi: usize = pieces.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (pieces[mid].doc_offset <= anchor) lo = mid + 1 else hi = mid;
    }
    var pi = lo - 1;

    if (direction == .forward) {
        var in_piece = from - pieces[pi].doc_offset;
        while (pi < pieces.len) : (pi += 1) {
            const piece = pieces[pi];
            const slice = table.pieceSlice(piece);
            var i = in_piece;
            while (i < slice.len) : (i += 1) {
                const byte = slice[i];
                if (otherBracket(byte)) |mate| {
                    if (isOpeningBracket(byte)) {
                        if (check_types) {
                            if (depth < expected.len) {
                                expected[depth] = mate;
                            } else if (!heap_overflowed) {
                                heap_expected.append(std.heap.page_allocator, mate) catch {
                                    heap_overflowed = true;
                                };
                            }
                        }
                        depth += 1;
                    } else {
                        if (depth == 0) return .{ .offset = piece.doc_offset + i, .byte = byte };
                        depth -= 1;
                        if (check_types) {
                            const want = if (depth < expected.len)
                                expected[depth]
                            else if (!heap_overflowed and depth - expected.len < heap_expected.items.len)
                                heap_expected.pop().?
                            else blk: {
                                const pos = piece.doc_offset + i;
                                const prev = scanBrackets(table, pos, .backward, false) orelse return null;
                                break :blk otherBracket(prev.byte).?;
                            };
                            if (byte != want) return null;
                        }
                    }
                }
            }
            in_piece = 0;
        }
    } else {
        var in_piece = from - pieces[pi].doc_offset;
        while (true) {
            const piece = pieces[pi];
            const slice = table.pieceSlice(piece);
            var i = in_piece;
            while (i > 0) {
                i -= 1;
                const byte = slice[i];
                if (otherBracket(byte)) |mate| {
                    if (!isOpeningBracket(byte)) {
                        if (check_types) {
                            if (depth < expected.len) {
                                expected[depth] = mate;
                            } else if (!heap_overflowed) {
                                heap_expected.append(std.heap.page_allocator, mate) catch {
                                    heap_overflowed = true;
                                };
                            }
                        }
                        depth += 1;
                    } else {
                        if (depth == 0) return .{ .offset = piece.doc_offset + i, .byte = byte };
                        depth -= 1;
                        if (check_types) {
                            const want = if (depth < expected.len)
                                expected[depth]
                            else if (!heap_overflowed and depth - expected.len < heap_expected.items.len)
                                heap_expected.pop().?
                            else blk: {
                                const pos = piece.doc_offset + i;
                                const prev = scanBrackets(table, pos + 1, .forward, false) orelse return null;
                                break :blk otherBracket(prev.byte).?;
                            };
                            if (byte != want) return null;
                        }
                    }
                }
            }
            if (pi == 0) break;
            pi -= 1;
            in_piece = pieces[pi].len;
        }
    }
    return null;
}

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

test "line-end cursors skip the excluded line and keep the final selection column" {
    const gpa = std.testing.allocator;
    var table = try PieceTable.initFromBytes(gpa, "abc\r\n\r\nwxyz\r\nlast");
    defer table.deinit(gpa);
    var cs = try CursorSet.init(gpa);
    defer cs.deinit(gpa);

    try cs.setSingle(gpa, Selection.caret(2));
    try cs.insertCursorsAtLineEnds(gpa, &table);
    try std.testing.expectEqual(Selection.caret(2), cs.primarySelection());

    try cs.setSingle(gpa, .{ .anchor = 7, .head = 1 });
    try cs.addCursor(gpa, Selection.caret(13));
    try cs.addCursor(gpa, .{ .anchor = 8, .head = 9 });
    try cs.insertCursorsAtLineEnds(gpa, &table);
    try std.testing.expectEqualSlices(Selection, &.{
        Selection.caret(3), Selection.caret(5), Selection.caret(9),
    }, cs.items.items);
    try std.testing.expectEqual(Selection.caret(9), cs.primarySelection());
}

test "change all uses words rather than substring highlights" {
    const gpa = std.testing.allocator;
    var table = try PieceTable.initFromBytes(gpa, "foo foo_bar seafood Foo fo! ");
    defer table.deinit(gpa);
    try table.insert(gpa, 26, "o");
    var cs = try CursorSet.init(gpa);
    defer cs.deinit(gpa);

    try cs.setSingle(gpa, Selection.caret(25));
    try std.testing.expectEqual(@as(usize, 2), try cs.selectAllWords(gpa, &table));
    try std.testing.expectEqualSlices(Selection, &.{
        .{ .anchor = 0, .head = 3 }, .{ .anchor = 24, .head = 27 },
    }, cs.items.items);
    try std.testing.expectEqual(@as(usize, 1), cs.primary);
    try std.testing.expectEqual(@as(usize, 4), try cs.selectAllOccurrences(gpa, &table));

    try cs.setSingle(gpa, Selection.caret(28));
    try std.testing.expectEqual(@as(usize, 0), try cs.selectAllWords(gpa, &table));
    try std.testing.expectEqual(Selection.caret(28), cs.primarySelection());
}

test "skipping and adding occurrences follow the last selection across wrap" {
    const gpa = std.testing.allocator;
    var table = try PieceTable.initFromBytes(gpa, "foo foo foo foo");
    defer table.deinit(gpa);
    var cs = try CursorSet.init(gpa);
    defer cs.deinit(gpa);

    try cs.setSingle(gpa, Selection.caret(9));
    for ([_]usize{ 8, 12, 0 }) |offset| {
        try std.testing.expect(try cs.selectNextOccurrence(gpa, &table));
        try std.testing.expectEqual(offset, cs.primarySelection().start());
    }
    try std.testing.expect(try cs.skipNextOccurrence(gpa, &table));
    try std.testing.expectEqualSlices(Selection, &.{
        .{ .anchor = 4, .head = 7 }, .{ .anchor = 8, .head = 11 }, .{ .anchor = 12, .head = 15 },
    }, cs.items.items);
    try std.testing.expectEqual(@as(usize, 4), cs.primarySelection().start());
    try std.testing.expect(try cs.skipNextOccurrence(gpa, &table));
    try std.testing.expectEqual(@as(usize, 0), cs.primarySelection().start());
    try std.testing.expect(try cs.selectNextOccurrence(gpa, &table));
    try std.testing.expectEqual(@as(usize, 4), cs.primarySelection().start());
    try std.testing.expect(!try cs.skipNextOccurrence(gpa, &table));
    try std.testing.expectEqual(@as(usize, 4), cs.items.items.len);
}

test "adjacent occurrence selections remain separate through a skip" {
    const gpa = std.testing.allocator;
    var table = try PieceTable.initFromBytes(gpa, "aaaaaa");
    defer table.deinit(gpa);
    var cs = try CursorSet.init(gpa);
    defer cs.deinit(gpa);

    try cs.setSingle(gpa, .{ .anchor = 2, .head = 4 });
    try std.testing.expect(try cs.selectNextOccurrence(gpa, &table));
    try std.testing.expectEqual(@as(usize, 4), cs.primarySelection().start());
    try std.testing.expect(try cs.skipNextOccurrence(gpa, &table));
    try std.testing.expectEqualSlices(Selection, &.{
        .{ .anchor = 0, .head = 2 }, .{ .anchor = 2, .head = 4 },
    }, cs.items.items);
}

test "bracket jump finds the nearest enclosing pair and leaves unmatched selections intact" {
    const gpa = std.testing.allocator;
    var table = try PieceTable.initFromBytes(gpa, "{ a [ xyz (t) ] } xx (}");
    defer table.deinit(gpa);
    var cs = try CursorSet.init(gpa);
    defer cs.deinit(gpa);

    try cs.setSingle(gpa, Selection.caret(7));
    for ([_]usize{ 14, 4, 14 }) |offset| {
        cs.jumpToBracket(&table);
        try std.testing.expectEqual(Selection.caret(offset), cs.primarySelection());
    }
    try cs.setSingle(gpa, Selection.caret(0));
    cs.jumpToBracket(&table);
    try std.testing.expectEqual(Selection.caret(16), cs.primarySelection());
    try cs.setSingle(gpa, Selection.caret(13));
    cs.jumpToBracket(&table);
    try std.testing.expectEqual(Selection.caret(10), cs.primarySelection());

    const unmatched: Selection = .{ .anchor = 20, .head = 21, .preferred_col = 30 };
    try cs.setSingle(gpa, unmatched);
    cs.jumpToBracket(&table);
    try std.testing.expectEqual(unmatched, cs.primarySelection());
}

test "bracket jump checks nested bracket types even past the inline stack" {
    const gpa = std.testing.allocator;
    const open: [130]u8 = @splat('[');
    const close: [130]u8 = @splat(']');
    var table = try PieceTable.initFromBytes(gpa, "{" ++ open ++ "(x)" ++ close ++ "}");
    defer table.deinit(gpa);
    var cs = try CursorSet.init(gpa);
    defer cs.deinit(gpa);

    cs.jumpToBracket(&table);
    try std.testing.expectEqual(Selection.caret(table.totalBytes() - 1), cs.primarySelection());
    cs.jumpToBracket(&table);
    try std.testing.expectEqual(Selection.caret(0), cs.primarySelection());

    try table.delete(gpa, 1 + open.len + 2, 1);
    try table.insert(gpa, 1 + open.len + 2, "]");
    cs.jumpToBracket(&table);
    try std.testing.expectEqual(Selection.caret(0), cs.primarySelection());
}
