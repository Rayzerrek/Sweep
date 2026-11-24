const std = @import("std");
const cursor = @import("cursor.zig");
const Selection = cursor.Selection;
const CursorSet = cursor.CursorSet;

pub const History = struct {
    const Snapshot = struct {
        selections: union(enum) {
            single: Selection,
            multiple: []Selection,
        },
        primary: usize,

        fn slice(self: *const Snapshot) []const Selection {
            return switch (self.selections) {
                .single => |*sel| sel[0..1],
                .multiple => |items| items,
            };
        }

        fn deinit(self: Snapshot, gpa: std.mem.Allocator) void {
            if (self.selections == .multiple) gpa.free(self.selections.multiple);
        }

        fn matches(self: *const Snapshot, cursors: *const CursorSet) bool {
            const items = self.slice();
            if (self.primary != cursors.primary or items.len != cursors.items.items.len) return false;
            for (items, cursors.items.items) |a, b| {
                if (a.anchor != b.anchor or a.head != b.head) return false;
            }
            return true;
        }
    };

    entries: std.ArrayList(Snapshot) = .empty,
    revision: u64 = 0,

    fn syncRevision(self: *History, gpa: std.mem.Allocator, revision: u64) void {
        if (revision == self.revision) return;
        for (self.entries.items) |entry| entry.deinit(gpa);
        self.entries.clearRetainingCapacity();
        self.revision = revision;
    }

    pub fn deinit(self: *History, gpa: std.mem.Allocator) void {
        for (self.entries.items) |entry| entry.deinit(gpa);
        self.entries.deinit(gpa);
    }

    pub fn remember(self: *History, gpa: std.mem.Allocator, revision: u64, cursors: *const CursorSet) !void {
        self.syncRevision(gpa, revision);
        const len = self.entries.items.len;
        if (len != 0 and self.entries.items[len - 1].matches(cursors)) return;
        if (len == 50) self.entries.orderedRemove(0).deinit(gpa);
        try self.entries.ensureUnusedCapacity(gpa, 1);
        const items = cursors.items.items;
        self.entries.appendAssumeCapacity(.{
            .selections = if (items.len == 1) .{ .single = items[0] } else .{ .multiple = try cursors.cloneSlice(gpa) },
            .primary = cursors.primary,
        });
    }

    pub fn undo(self: *History, gpa: std.mem.Allocator, revision: u64, cursors: *CursorSet) !void {
        self.syncRevision(gpa, revision);
        while (self.entries.pop()) |entry| {
            defer entry.deinit(gpa);
            if (entry.matches(cursors)) continue;
            try cursors.restoreSlice(gpa, entry.slice(), entry.primary);
            return;
        }
    }
};

test "cursor undo restores multiple selections and stops at edits" {
    const gpa = std.testing.allocator;
    var cursors = try CursorSet.init(gpa);
    defer cursors.deinit(gpa);
    var history: History = .{};
    defer history.deinit(gpa);
    try history.remember(gpa, 1, &cursors);
    try cursors.addCursor(gpa, Selection.caret(5));
    try history.remember(gpa, 1, &cursors);
    try cursors.setSingle(gpa, .{ .anchor = 8, .head = 6 });
    try history.remember(gpa, 1, &cursors);
    try history.undo(gpa, 1, &cursors);
    try std.testing.expectEqual(@as(usize, 2), cursors.items.items.len);
    try std.testing.expectEqual(@as(usize, 5), cursors.primarySelection().head);
    try history.undo(gpa, 2, &cursors);
    try std.testing.expectEqual(@as(usize, 5), cursors.primarySelection().head);
}
