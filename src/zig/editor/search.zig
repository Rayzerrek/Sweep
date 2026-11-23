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
        self.query.clearRetainingCapacity();
        try self.query.appendSlice(gpa, text);
    }

    pub fn clear(self: *SearchState) void {
        self.matches.clearRetainingCapacity();
        self.active_match = null;
    }

    pub fn findAll(self: *SearchState, gpa: std.mem.Allocator, table: *const PieceTable, caret_offset: usize) !void {
        self.matches.clearRetainingCapacity();
        self.active_match = null;
        if (self.query.items.len == 0) return;

        const haystack = try table.toOwnedBytes(gpa);
        defer gpa.free(haystack);

        const needle = self.query.items;
        if (needle.len > haystack.len) return;

        var pos: usize = 0;
        while (pos + needle.len <= haystack.len) {
            const matched = if (self.options.case_sensitive)
                std.mem.eql(u8, haystack[pos .. pos + needle.len], needle)
            else
                std.ascii.eqlIgnoreCase(haystack[pos .. pos + needle.len], needle);

            if (matched) {
                const word_ok = if (!self.options.whole_word)
                    true
                else blk: {
                    const left_ok = pos == 0 or !cursor.isWordByte(haystack[pos - 1]);
                    const right_ok = pos + needle.len == haystack.len or !cursor.isWordByte(haystack[pos + needle.len]);
                    break :blk left_ok and right_ok;
                };
                if (word_ok) {
                    try self.matches.append(gpa, .{ .start = pos, .end = pos + needle.len });
                    pos += needle.len;
                    continue;
                }
            }
            pos += 1;
        }

        if (self.matches.items.len > 0) {
            var chosen: usize = 0;
            for (self.matches.items, 0..) |m, idx| {
                if (m.start >= caret_offset) {
                    chosen = idx;
                    break;
                }
            }
            self.active_match = chosen;
        }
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
}
