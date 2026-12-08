const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

pub const Location = struct {
    path: []const u8,
    line: usize,
    col: usize,
};

pub const Direction = enum { back, forward };

const Jump = struct {
    from: Location,
    to: Location,

    fn deinit(self: Jump, gpa: Allocator) void {
        gpa.free(self.from.path);
        gpa.free(self.to.path);
    }
};

pub const History = struct {
    jumps: [64]Jump = undefined,
    start: usize = 0,
    len: usize = 0,
    cursor: usize = 0,

    pub fn deinit(self: *History, gpa: Allocator) void {
        for (0..self.len) |i| self.jumps[self.index(i)].deinit(gpa);
        self.* = .{};
    }

    fn index(self: *const History, logical: usize) usize {
        return (self.start + logical) % self.jumps.len;
    }

    pub fn record(self: *History, gpa: Allocator, from: Location, to: Location) !void {
        if (from.line == to.line and from.col == to.col and std.mem.eql(u8, from.path, to.path)) return;
        var jump: Jump = .{ .from = from, .to = to };
        jump.from.path = try gpa.dupe(u8, from.path);
        errdefer gpa.free(jump.from.path);
        jump.to.path = try gpa.dupe(u8, to.path);
        for (self.cursor..self.len) |i| self.jumps[self.index(i)].deinit(gpa);
        self.len = self.cursor;
        if (self.len == self.jumps.len) {
            self.jumps[self.start].deinit(gpa);
            self.start = self.index(1);
            self.len -= 1;
        }
        self.jumps[self.index(self.len)] = jump;
        self.len += 1;
        self.cursor = self.len;
    }

    pub fn step(self: *History, direction: Direction) ?Location {
        switch (direction) {
            .back => {
                if (self.cursor == 0) return null;
                self.cursor -= 1;
                return self.jumps[self.index(self.cursor)].from;
            },
            .forward => {
                if (self.cursor == self.len) return null;
                const target = self.jumps[self.index(self.cursor)].to;
                self.cursor += 1;
                return target;
            },
        }
    }
};

test "back and forward revisit both ends of each jump" {
    var history: History = .{};
    defer history.deinit(testing.allocator);
    try history.record(testing.allocator, .{ .path = "a.zig", .line = 4, .col = 3 }, .{ .path = "b.zig", .line = 8, .col = 2 });
    try history.record(testing.allocator, .{ .path = "b.zig", .line = 9, .col = 1 }, .{ .path = "c.zig", .line = 0, .col = 0 });
    try testing.expect(history.step(.forward) == null);
    try testing.expectEqualDeep(Location{ .path = "b.zig", .line = 9, .col = 1 }, history.step(.back).?);
    try testing.expectEqualDeep(Location{ .path = "a.zig", .line = 4, .col = 3 }, history.step(.back).?);
    try testing.expect(history.step(.back) == null);
    try testing.expectEqualDeep(Location{ .path = "b.zig", .line = 8, .col = 2 }, history.step(.forward).?);
    try testing.expectEqualDeep(Location{ .path = "c.zig", .line = 0, .col = 0 }, history.step(.forward).?);
}

test "a same-location jump leaves the forward branch intact" {
    var history: History = .{};
    defer history.deinit(testing.allocator);
    const from: Location = .{ .path = "a.zig", .line = 2, .col = 1 };
    const to: Location = .{ .path = "a.zig", .line = 3, .col = 1 };
    try history.record(testing.allocator, from, to);
    _ = history.step(.back);
    try history.record(testing.allocator, from, from);
    try testing.expectEqualDeep(to, history.step(.forward));
}

test "same-position jumps between case-sensitive siblings are retained" {
    var history: History = .{};
    defer history.deinit(testing.allocator);
    const from: Location = .{ .path = "a.zig", .line = 2, .col = 1 };
    const to: Location = .{ .path = "A.zig", .line = 2, .col = 1 };
    try history.record(testing.allocator, from, to);
    try testing.expectEqualDeep(@as(?Location, from), history.step(.back));
    try testing.expectEqualDeep(@as(?Location, to), history.step(.forward));
}

test "a new jump replaces the forward branch" {
    var history: History = .{};
    defer history.deinit(testing.allocator);
    const from: Location = .{ .path = "a.zig", .line = 0, .col = 0 };
    const first: Location = .{ .path = "b.zig", .line = 0, .col = 0 };
    const second: Location = .{ .path = "c.zig", .line = 0, .col = 0 };
    try history.record(testing.allocator, from, first);
    _ = history.step(.back);
    try history.record(testing.allocator, from, second);
    try testing.expect(history.step(.forward) == null);
    try testing.expectEqualDeep(from, history.step(.back));
    try testing.expectEqualDeep(second, history.step(.forward));
}

test "history owns its paths and evicts the oldest jumps at capacity" {
    var history: History = .{};
    defer history.deinit(testing.allocator);
    var path = "a.zig".*;
    for (0..history.jumps.len + 2) |i| {
        try history.record(testing.allocator, .{ .path = &path, .line = i, .col = 0 }, .{
            .path = &path,
            .line = i + 1,
            .col = 0,
        });
    }
    path[0] = 'b';
    var i = history.jumps.len + 1;
    while (history.step(.back)) |loc| : (i -= 1) {
        try testing.expectEqualStrings("a.zig", loc.path);
        try testing.expectEqual(i, loc.line);
    }
    try testing.expectEqual(@as(usize, 1), i);
}
