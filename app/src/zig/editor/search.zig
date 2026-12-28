const std = @import("std");
const pt = @import("piece_table.zig");
const cursor = @import("cursor.zig");
const PieceTable = pt.PieceTable;

pub const MatchRange = struct {
    start: usize,
    end: usize,
};

pub const SearchOptions = struct {
    case_sensitive: bool = false,
    whole_word: bool = false,
};

pub const SearchState = struct {
    query: std.ArrayList(u8),
    options: SearchOptions,
    matches: std.ArrayList(MatchRange),
    active_match: ?usize,
    scanned: ?struct { table: *const PieceTable, revision: u64, options: SearchOptions } = null,

    pub fn init() SearchState {
        return .{
            .query = .empty,
            .options = .{},
            .matches = .empty,
            .active_match = null,
        };
    }

    pub fn deinit(self: *SearchState, gpa: std.mem.Allocator) void {
        self.query.deinit(gpa);
        self.matches.deinit(gpa);
        self.* = undefined;
    }

    pub fn setQuery(self: *SearchState, gpa: std.mem.Allocator, text: []const u8) !void {
        if (std.mem.eql(u8, self.query.items, text)) return;
        try self.query.ensureTotalCapacity(gpa, text.len);
        self.query.clearRetainingCapacity();
        self.query.appendSliceAssumeCapacity(text);
        self.scanned = null;
    }

    pub fn clear(self: *SearchState) void {
        self.matches.clearRetainingCapacity();
        self.active_match = null;
        self.scanned = null;
    }

    pub fn findAll(self: *SearchState, gpa: std.mem.Allocator, table: *const PieceTable, caret_offset: usize) !void {
        const current = if (self.scanned) |scan|
            scan.table == table and scan.revision == table.revision and std.meta.eql(scan.options, self.options)
        else
            false;
        if (!current) {
            self.clear();
            errdefer self.clear();
            try self.collectMatches(gpa, table);
            self.scanned = .{ .table = table, .revision = table.revision, .options = self.options };
        }

        // The same matches may be reused with a different caret position.
        const count = self.matches.items.len;
        var chosen = self.firstMatchEndingAfter(caret_offset);
        if (chosen < count and self.matches.items[chosen].start < caret_offset) chosen += 1;
        self.active_match = if (chosen < count) chosen else if (count != 0) 0 else null;
    }

    fn collectMatches(self: *SearchState, gpa: std.mem.Allocator, table: *const PieceTable) !void {
        const needle = self.query.items;
        if (needle.len == 0 or needle.len > table.totalBytes()) return;

        if (table.singleSlice()) |haystack| {
            try self.collectInSlice(gpa, haystack, needle);
            return;
        }

        // Stream piece slices with a rolling tail buffer so edited files stay O(N)
        // with zero per-boundary copyRange lookups.
        const max_overlap = needle.len - 1;
        var join_stack: [512]u8 = undefined;
        const join_heap = if (2 * max_overlap > join_stack.len) try gpa.alloc(u8, 2 * max_overlap) else null;
        defer if (join_heap) |buf| gpa.free(buf);
        const join_buf = join_heap orelse join_stack[0 .. 2 * max_overlap];

        var tail_stack: [256]u8 = undefined;
        const tail_heap = if (max_overlap > tail_stack.len) try gpa.alloc(u8, max_overlap) else null;
        defer if (tail_heap) |buf| gpa.free(buf);
        const tail_buf = tail_heap orelse tail_stack[0..max_overlap];
        var tail_len: usize = 0;

        var next_match_start: usize = 0;
        for (table.pieces.items) |piece| {
            const slice = table.pieceSlice(piece);
            if (slice.len == 0) continue;

            if (tail_len > 0) {
                const tail_doc_start = piece.doc_offset - tail_len;
                const right_len = @min(slice.len, max_overlap);
                const win_len = tail_len + right_len;
                @memcpy(join_buf[0..tail_len], tail_buf[0..tail_len]);
                @memcpy(join_buf[tail_len..win_len], slice[0..right_len]);
                const window = join_buf[0..win_len];
                var pos = next_match_start -| tail_doc_start;
                while (pos + needle.len <= window.len) {
                    const rel = findInSlice(window, pos, needle, self.options.case_sensitive) orelse break;
                    const doc_start = tail_doc_start + rel;
                    if (doc_start >= piece.doc_offset) break;
                    if (wordOkTable(table, doc_start, needle.len, self.options.whole_word)) {
                        try self.matches.append(gpa, .{ .start = doc_start, .end = doc_start + needle.len });
                        pos = rel + needle.len;
                        next_match_start = doc_start + needle.len;
                    } else {
                        pos = rel + 1;
                        next_match_start = doc_start + 1;
                    }
                }
                if (slice.len < max_overlap) {
                    // Carry the unconsumed tail + short piece forward for multi-piece needles.
                    const keep_from = @max(next_match_start -| tail_doc_start, win_len -| max_overlap);
                    const next_tail_len = win_len - keep_from;
                    @memcpy(tail_buf[0..next_tail_len], window[keep_from..win_len]);
                    tail_len = next_tail_len;
                    continue;
                }
                tail_len = 0;
            }

            if (slice.len >= needle.len) {
                var pos = next_match_start -| piece.doc_offset;
                while (findInSlice(slice, pos, needle, self.options.case_sensitive)) |rel| {
                    const doc_start = piece.doc_offset + rel;
                    if (wordOkTable(table, doc_start, needle.len, self.options.whole_word)) {
                        try self.matches.append(gpa, .{ .start = doc_start, .end = doc_start + needle.len });
                        pos = rel + needle.len;
                        next_match_start = doc_start + needle.len;
                    } else {
                        pos = rel + 1;
                        next_match_start = doc_start + 1;
                    }
                }
            }

            if (max_overlap > 0) {
                const keep_from = @max(next_match_start -| piece.doc_offset, slice.len -| max_overlap);
                tail_len = slice.len - keep_from;
                if (tail_len > 0) @memcpy(tail_buf[0..tail_len], slice[keep_from..]);
            }
        }
    }

    fn collectInSlice(self: *SearchState, gpa: std.mem.Allocator, haystack: []const u8, needle: []const u8) !void {
        var pos: usize = 0;
        while (pos + needle.len <= haystack.len) {
            const found = findInSlice(haystack, pos, needle, self.options.case_sensitive) orelse break;
            if (wordOk(haystack, found, needle.len, self.options.whole_word)) {
                try self.matches.append(gpa, .{ .start = found, .end = found + needle.len });
                pos = found + needle.len;
            } else {
                pos = found + 1;
            }
        }
    }

    fn wordOkTable(table: *const PieceTable, start: usize, len: usize, whole_word: bool) bool {
        if (!whole_word) return true;
        const left_ok = start == 0 or !cursor.isWordByte(table.byteAt(start - 1).?);
        const right_ok = start + len == table.totalBytes() or !cursor.isWordByte(table.byteAt(start + len).?);
        return left_ok and right_ok;
    }

    /// Returns the first match that has not ended at `offset`, or the match count.
    pub fn firstMatchEndingAfter(self: *const SearchState, offset: usize) usize {
        // findAll appends non-overlapping matches in document order.
        const matches = self.matches.items;
        var lo: usize = 0;
        var hi = matches.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (matches[mid].end <= offset) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return lo;
    }

    fn wordOk(haystack: []const u8, start: usize, len: usize, whole_word: bool) bool {
        if (!whole_word) return true;
        const left_ok = start == 0 or !cursor.isWordByte(haystack[start - 1]);
        const right_ok = start + len == haystack.len or !cursor.isWordByte(haystack[start + len]);
        return left_ok and right_ok;
    }

    pub fn nextMatch(self: *SearchState) ?MatchRange {
        if (self.matches.items.len == 0) return null;
        if (self.active_match) |idx| {
            self.active_match = (idx + 1) % self.matches.items.len;
        } else {
            self.active_match = 0;
        }
        return self.matches.items[self.active_match.?];
    }

    pub fn prevMatch(self: *SearchState) ?MatchRange {
        if (self.matches.items.len == 0) return null;
        if (self.active_match) |idx| {
            self.active_match = if (idx == 0) self.matches.items.len - 1 else idx - 1;
        } else {
            self.active_match = self.matches.items.len - 1;
        }
        return self.matches.items[self.active_match.?];
    }
};

fn findFirstByteCI(haystack: []const u8, pos: usize, limit: usize, first_lo: u8, first_hi: u8) ?usize {
    if (first_lo == first_hi) {
        return std.mem.indexOfScalarPos(u8, haystack[0..limit], pos, first_lo);
    }
    var i = pos;
    const Vec = @Vector(16, u8);
    const mask: Vec = @splat(0x20);
    const target: Vec = @splat(first_lo);
    while (i + 16 <= limit) : (i += 16) {
        const chunk: Vec = haystack[i..][0..16].*;
        const eq = (chunk | mask) == target;
        if (@reduce(.Or, eq)) {
            const bits: u16 = @bitCast(eq);
            return i + @ctz(bits);
        }
    }
    while (i < limit) : (i += 1) {
        const b = haystack[i];
        if (b == first_lo or b == first_hi) return i;
    }
    return null;
}

fn findInSlice(haystack: []const u8, pos: usize, needle: []const u8, case_sensitive: bool) ?usize {
    if (needle.len == 0 or pos + needle.len > haystack.len) return null;
    if (case_sensitive) return std.mem.indexOfPos(u8, haystack, pos, needle);
    const first_lo = std.ascii.toLower(needle[0]);
    const first_hi = std.ascii.toUpper(needle[0]);
    const limit = haystack.len - needle.len + 1;
    var cur = pos;
    while (cur < limit) {
        const found = findFirstByteCI(haystack, cur, limit, first_lo, first_hi) orelse return null;
        if (needle.len == 1 or std.ascii.eqlIgnoreCase(haystack[found + 1 .. found + needle.len], needle[1..])) {
            return found;
        }
        cur = found + 1;
    }
    return null;
}

/// Piece-streaming literal search over `[from, end_limit)` without copying the document.
pub fn findNextLiteral(table: *const PieceTable, from: usize, end_limit: usize, needle: []const u8) ?usize {
    const limit = @min(end_limit, table.totalBytes());
    if (needle.len == 0 or from >= limit or limit - from < needle.len) return null;
    if (table.singleSlice()) |slice| {
        return std.mem.indexOfPos(u8, slice[0..limit], from, needle);
    }

    const pieces = table.pieces.items;
    var lo: usize = 0;
    var hi = pieces.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (pieces[mid].doc_offset <= from) lo = mid + 1 else hi = mid;
    }
    var pi = if (lo > 0) lo - 1 else 0;
    const max_overlap = needle.len - 1;
    var join_stack: [512]u8 = undefined;
    var tail_stack: [256]u8 = undefined;
    var heap_join: ?[]u8 = null;
    var heap_tail: ?[]u8 = null;
    defer if (heap_join) |buf| std.heap.page_allocator.free(buf);
    defer if (heap_tail) |buf| std.heap.page_allocator.free(buf);
    var tail_len: usize = 0;
    const tail_buf = if (max_overlap <= tail_stack.len)
        tail_stack[0..max_overlap]
    else blk: {
        heap_tail = std.heap.page_allocator.alloc(u8, max_overlap) catch return null;
        break :blk heap_tail.?;
    };
    const join_buf = if (2 * max_overlap <= join_stack.len)
        join_stack[0 .. 2 * max_overlap]
    else blk: {
        heap_join = std.heap.page_allocator.alloc(u8, 2 * max_overlap) catch return null;
        break :blk heap_join.?;
    };

    while (pi < pieces.len) : (pi += 1) {
        const piece = pieces[pi];
        if (piece.doc_offset >= limit) break;
        const p_end = @min(piece.doc_offset + piece.len, limit);
        const start_in = from -| piece.doc_offset;
        const end_in = p_end - piece.doc_offset;
        if (end_in <= start_in) continue;
        const slice = table.pieceSlice(piece)[start_in..end_in];
        const slice_doc_start = piece.doc_offset + start_in;

        if (tail_len > 0) {
            const right_len = @min(slice.len, max_overlap);
            const win_len = tail_len + right_len;
            @memcpy(join_buf[0..tail_len], tail_buf[0..tail_len]);
            @memcpy(join_buf[tail_len..win_len], slice[0..right_len]);
            if (std.mem.indexOf(u8, join_buf[0..win_len], needle)) |rel| {
                const hit = slice_doc_start - tail_len + rel;
                if (hit + needle.len <= limit) return hit;
            }
            if (slice.len < max_overlap) {
                const keep_from = win_len -| max_overlap;
                const next_len = win_len - keep_from;
                @memcpy(tail_buf[0..next_len], join_buf[keep_from..win_len]);
                tail_len = next_len;
                continue;
            }
            tail_len = 0;
        }

        if (slice.len >= needle.len) {
            if (std.mem.indexOf(u8, slice, needle)) |rel| {
                return slice_doc_start + rel;
            }
        }
        if (max_overlap > 0) {
            const keep_from = slice.len -| max_overlap;
            tail_len = slice.len - keep_from;
            if (tail_len > 0) @memcpy(tail_buf[0..tail_len], slice[keep_from..]);
        }
    }
    return null;
}

test "search case-insensitive whole-word and wrap navigation" {
    const gpa = std.testing.allocator;
    var table = try PieceTable.initFromBytes(gpa, "Foo foo_bar FOO foo");
    defer table.deinit(gpa);

    var s = SearchState.init();
    defer s.deinit(gpa);

    try s.setQuery(gpa, "foo");
    try s.findAll(gpa, &table, 0);
    try std.testing.expectEqual(@as(usize, 4), s.matches.items.len);

    s.options.whole_word = true;
    try s.findAll(gpa, &table, 0);
    try std.testing.expectEqual(@as(usize, 3), s.matches.items.len);

    s.options.case_sensitive = true;
    try s.findAll(gpa, &table, 0);
    try std.testing.expectEqual(@as(usize, 1), s.matches.items.len);
    try std.testing.expectEqual(@as(usize, 16), s.matches.items[0].start);

    const prev = s.prevMatch().?;
    try std.testing.expectEqual(@as(usize, 16), prev.start);

    // Non-alpha prefix and case-sensitive match after fragmenting PieceTable.
    try table.insert(gpa, 3, " foo_2 ");
    s.options.whole_word = false;
    s.options.case_sensitive = true;
    try s.setQuery(gpa, "_2");
    try s.findAll(gpa, &table, 0);
    try std.testing.expectEqual(@as(usize, 1), s.matches.items.len);
}

test "search reuses matches until query, options or document change" {
    const gpa = std.testing.allocator;
    var table = try PieceTable.initFromBytes(gpa, "foo foo_bar FOO");
    defer table.deinit(gpa);
    try table.insert(gpa, 0, "> ");
    try std.testing.expect(table.singleSlice() == null);

    var s = SearchState.init();
    defer s.deinit(gpa);
    try s.setQuery(gpa, "foo");
    try s.findAll(gpa, &table, 0);
    try std.testing.expectEqual(@as(usize, 3), s.matches.items.len);
    try std.testing.expectEqual(@as(?usize, 0), s.active_match);

    // An uncached search would need to allocate a contiguous copy of the edited table.
    try s.setQuery(std.testing.failing_allocator, "foo");
    try s.findAll(std.testing.failing_allocator, &table, 3);
    try std.testing.expectEqual(@as(?usize, 1), s.active_match);

    s.options.whole_word = true;
    try s.findAll(gpa, &table, 0);
    try std.testing.expectEqual(@as(usize, 2), s.matches.items.len);

    try table.insert(gpa, 0, "foo ");
    try s.findAll(gpa, &table, 0);
    try std.testing.expectEqual(@as(usize, 3), s.matches.items.len);
    try std.testing.expectEqual(@as(usize, 0), s.matches.items[0].start);

    try s.setQuery(gpa, "missing");
    try s.findAll(gpa, &table, 0);
    try s.findAll(std.testing.failing_allocator, &table, 0);
    try std.testing.expectEqual(@as(usize, 0), s.matches.items.len);
    try std.testing.expectEqual(@as(?usize, null), s.active_match);

    s.clear();
    // Streaming search finds missing text on an edited table without allocating a full copy.
    try s.findAll(std.testing.failing_allocator, &table, 0);
    try std.testing.expectEqual(@as(usize, 0), s.matches.items.len);
    try std.testing.expectEqual(@as(?usize, null), s.active_match);
    try s.setQuery(gpa, "foo");
    try s.findAll(gpa, &table, 0);
    try std.testing.expectEqual(@as(usize, 3), s.matches.items.len);
}

test "search highlight lookup retains matches crossing a line boundary" {
    const gpa = std.testing.allocator;
    var table = try PieceTable.initFromBytes(gpa, "x y\r\nx y\r\nx y");
    defer table.deinit(gpa);

    var s = SearchState.init();
    defer s.deinit(gpa);

    try s.setQuery(gpa, "y\r\nx");
    try s.findAll(gpa, &table, 0);
    try std.testing.expectEqual(@as(usize, 2), s.matches.items.len);
    try std.testing.expectEqual(@as(usize, 0), s.firstMatchEndingAfter(table.lineRange(1).start));
    try std.testing.expectEqual(@as(usize, 1), s.firstMatchEndingAfter(6));
    try std.testing.expectEqual(@as(usize, 1), s.firstMatchEndingAfter(table.lineRange(2).start));
    try std.testing.expectEqual(@as(usize, 2), s.firstMatchEndingAfter(11));

    s.clear();
    try std.testing.expectEqual(@as(usize, 0), s.firstMatchEndingAfter(11));
}
