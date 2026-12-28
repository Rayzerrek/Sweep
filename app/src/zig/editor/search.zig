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
            try self.collectInSlice(gpa, haystack, 0, needle, table);
            return;
        }

        // Stream piece slices with a small boundary overlap buffer so edited files
        // never materialize a full contiguous copy during search.
        const max_overlap = needle.len - 1;
        var join_stack: [512]u8 = undefined;
        const join_heap = if (2 * max_overlap > join_stack.len) try gpa.alloc(u8, 2 * max_overlap) else null;
        defer if (join_heap) |buf| gpa.free(buf);
        const join_buf = join_heap orelse join_stack[0 .. 2 * max_overlap];

        const pieces = table.pieces.items;
        var next_match_start: usize = 0;

        for (pieces, 0..) |piece, pi| {
            const slice = table.pieceSlice(piece);
            if (slice.len >= needle.len) {
                const local_from = if (next_match_start > piece.doc_offset) next_match_start - piece.doc_offset else 0;
                if (local_from + needle.len <= slice.len) {
                    var pos = local_from;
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
            }

            // Check matches straddling the boundary after `piece`.
            if (needle.len > 1 and pi + 1 < pieces.len) {
                const boundary = piece.doc_offset + piece.len;
                const min_start = @max(next_match_start, boundary -| max_overlap);
                if (min_start < boundary) {
                    const left_len = boundary - min_start;
                    const right_len = @min(max_overlap, table.totalBytes() - boundary);
                    const total_len = left_len + right_len;
                    if (total_len >= needle.len) {
                        _ = table.copyRange(min_start, min_start + total_len, join_buf[0..total_len]);
                        const window = join_buf[0..total_len];
                        var pos: usize = 0;
                        while (pos + needle.len <= window.len and min_start + pos < boundary) {
                            const rel = findInSlice(window, pos, needle, self.options.case_sensitive) orelse break;
                            const doc_start = min_start + rel;
                            if (doc_start >= boundary) break;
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
                }
            }
        }
    }

    fn collectInSlice(self: *SearchState, gpa: std.mem.Allocator, haystack: []const u8, base_offset: usize, needle: []const u8, table: *const PieceTable) !void {
        _ = table;
        var pos: usize = 0;
        while (pos + needle.len <= haystack.len) {
            const found = findInSlice(haystack, pos, needle, self.options.case_sensitive) orelse break;
            if (wordOk(haystack, found, needle.len, self.options.whole_word)) {
                try self.matches.append(gpa, .{ .start = base_offset + found, .end = base_offset + found + needle.len });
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
        const idx = std.mem.indexOfScalarPos(u8, haystack[0..limit], pos, first_lo) orelse return null;
        return idx;
    }
    const is_alpha_pair = (first_hi | 0x20) == first_lo and first_lo >= 'a' and first_lo <= 'z';
    var i = pos;
    if (is_alpha_pair) {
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
    } else {
        const Vec = @Vector(16, u8);
        const lo_v: Vec = @splat(first_lo);
        const hi_v: Vec = @splat(first_hi);
        while (i + 16 <= limit) : (i += 16) {
            const chunk: Vec = haystack[i..][0..16].*;
            const eq = (chunk == lo_v) | (chunk == hi_v);
            if (@reduce(.Or, eq)) {
                const bits: u16 = @bitCast(eq);
                return i + @ctz(bits);
            }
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
    if (needle.len == 0 or from >= end_limit or end_limit - from < needle.len) return null;
    if (table.singleSlice()) |slice| {
        const end = @min(end_limit, slice.len);
        return std.mem.indexOfPos(u8, slice[0..end], from, needle);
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
    var heap_join: ?[]u8 = null;
    defer if (heap_join) |buf| std.heap.page_allocator.free(buf);

    while (pi < pieces.len) : (pi += 1) {
        const piece = pieces[pi];
        if (piece.doc_offset >= end_limit) break;
        const p_end = @min(piece.doc_offset + piece.len, end_limit);
        const start_in = if (from > piece.doc_offset) from - piece.doc_offset else 0;
        const end_in = p_end - piece.doc_offset;
        if (end_in > start_in) {
            const slice = table.pieceSlice(piece)[0..end_in];
            if (slice.len >= start_in + needle.len) {
                if (std.mem.indexOfPos(u8, slice, start_in, needle)) |rel| {
                    return piece.doc_offset + rel;
                }
            }
        }
        // Check boundary crossing into the next piece.
        if (needle.len > 1 and pi + 1 < pieces.len and p_end < end_limit) {
            const min_start = @max(from, p_end -| max_overlap);
            if (min_start < p_end) {
                const max_end = @min(end_limit, p_end + max_overlap);
                const total_len = max_end - min_start;
                if (total_len >= needle.len) {
                    const buf = if (total_len <= join_stack.len)
                        join_stack[0..total_len]
                    else blk: {
                        if (heap_join == null or heap_join.?.len < total_len) {
                            if (heap_join) |old| std.heap.page_allocator.free(old);
                            heap_join = std.heap.page_allocator.alloc(u8, total_len) catch return null;
                        }
                        break :blk heap_join.?[0..total_len];
                    };
                    _ = table.copyRange(min_start, max_end, buf);
                    if (std.mem.indexOf(u8, buf, needle)) |rel| {
                        const hit = min_start + rel;
                        if (hit < p_end and hit + needle.len <= end_limit) return hit;
                    }
                }
            }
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
