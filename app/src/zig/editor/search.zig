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

        const contiguous = table.singleSlice();
        const owned_haystack = if (contiguous == null) try table.toOwnedBytes(gpa) else null;
        defer if (owned_haystack) |buf| gpa.free(buf);
        const haystack = contiguous orelse owned_haystack.?;

        var pos: usize = 0;
        if (self.options.case_sensitive) {
            while (pos + needle.len <= haystack.len) {
                const found = std.mem.indexOfPos(u8, haystack, pos, needle) orelse break;
                if (wordOk(haystack, found, needle.len, self.options.whole_word)) {
                    try self.matches.append(gpa, .{ .start = found, .end = found + needle.len });
                    pos = found + needle.len;
                } else {
                    pos = found + 1;
                }
            }
        } else {
            const first_lo = std.ascii.toLower(needle[0]);
            const first_hi = std.ascii.toUpper(needle[0]);
            const first_chars = [_]u8{ first_lo, first_hi };
            while (pos + needle.len <= haystack.len) {
                const found = (if (first_lo == first_hi)
                    std.mem.indexOfScalarPos(u8, haystack, pos, first_lo)
                else
                    std.mem.indexOfAnyPos(u8, haystack, pos, &first_chars)) orelse break;
                if (found + needle.len > haystack.len) break;
                if (std.ascii.eqlIgnoreCase(haystack[found + 1 .. found + needle.len], needle[1..]) and
                    wordOk(haystack, found, needle.len, self.options.whole_word))
                {
                    try self.matches.append(gpa, .{ .start = found, .end = found + needle.len });
                    pos = found + needle.len;
                } else {
                    pos = found + 1;
                }
            }
        }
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
    try std.testing.expectError(error.OutOfMemory, s.findAll(std.testing.failing_allocator, &table, 0));
    try s.findAll(gpa, &table, 0);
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
