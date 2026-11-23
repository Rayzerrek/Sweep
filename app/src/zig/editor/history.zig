const std = @import("std");
const pt = @import("piece_table.zig");
const cursor = @import("cursor.zig");
const PieceTable = pt.PieceTable;
const Selection = cursor.Selection;
const CursorSet = cursor.CursorSet;

pub const EditKind = enum {
    typing,
    delete,
    other,
};

pub const EditOp = struct {
    offset: usize,
    deleted: []u8,
    inserted: []u8,

    pub fn deinit(self: EditOp, gpa: std.mem.Allocator) void {
        if (self.deleted.len > 0) gpa.free(self.deleted);
        if (self.inserted.len > 0) gpa.free(self.inserted);
    }
};

pub const UndoGroup = struct {
    ops: std.ArrayList(EditOp),
    before_cursors: []Selection,
    before_primary: usize,
    after_cursors: []Selection,
    after_primary: usize,
    kind: EditKind,
    timestamp_ms: i64,
    line_hint: usize,
    before_seq: u64,
    after_seq: u64,

    pub fn deinit(self: *UndoGroup, gpa: std.mem.Allocator) void {
        for (self.ops.items) |op| op.deinit(gpa);
        self.ops.deinit(gpa);
        if (self.before_cursors.len > 0) gpa.free(self.before_cursors);
        if (self.after_cursors.len > 0) gpa.free(self.after_cursors);
    }
};

pub const History = struct {
    undo_stack: std.ArrayList(UndoGroup),
    redo_stack: std.ArrayList(UndoGroup),
    current_seq: u64,
    saved_seq: u64,
    next_seq: u64,
    max_entries: usize,

    pub fn init() History {
        return .{
            .undo_stack = .empty,
            .redo_stack = .empty,
            .current_seq = 0,
            .saved_seq = 0,
            .next_seq = 1,
            .max_entries = 1000,
        };
    }

    pub fn deinit(self: *History, gpa: std.mem.Allocator) void {
        clearStack(&self.undo_stack, gpa);
        clearStack(&self.redo_stack, gpa);
        self.* = undefined;
    }

    fn clearStack(stack: *std.ArrayList(UndoGroup), gpa: std.mem.Allocator) void {
        for (stack.items) |*g| g.deinit(gpa);
        stack.deinit(gpa);
    }

    pub fn isDirty(self: *const History) bool {
        return self.current_seq != self.saved_seq;
    }

    pub fn markSaved(self: *History) void {
        self.saved_seq = self.current_seq;
    }

    pub fn clear(self: *History, gpa: std.mem.Allocator) void {
        for (self.undo_stack.items) |*g| g.deinit(gpa);
        self.undo_stack.clearRetainingCapacity();
        for (self.redo_stack.items) |*g| g.deinit(gpa);
        self.redo_stack.clearRetainingCapacity();
        self.current_seq = 0;
        self.saved_seq = 0;
        self.next_seq = 1;
    }

    pub fn record(
        self: *History,
        gpa: std.mem.Allocator,
        ops_in: []const EditOp,
        before_cursors: []const Selection,
        before_primary: usize,
        after_cursors: []const Selection,
        after_primary: usize,
        kind: EditKind,
        timestamp_ms: i64,
        line_hint: usize,
    ) !void {
        // Coalesce contiguous single-op typing within 500ms on the same line, never across a save point.
        if (kind == .typing and self.current_seq != self.saved_seq and ops_in.len == 1 and self.undo_stack.items.len > 0) {
            var last = &self.undo_stack.items[self.undo_stack.items.len - 1];
            const dt = timestamp_ms - last.timestamp_ms;
            if (last.kind == kind and dt >= 0 and dt <= 500 and last.line_hint == line_hint and last.ops.items.len == 1) {
                const new_op = ops_in[0];
                var prev_op = &last.ops.items[0];
                if (new_op.deleted.len == 0 and prev_op.deleted.len == 0 and
                    new_op.offset == prev_op.offset + prev_op.inserted.len and
                    !std.mem.containsAtLeast(u8, new_op.inserted, 1, "\n"))
                {
                    const after = try gpa.dupe(Selection, after_cursors);
                    errdefer gpa.free(after);
                    const combined = try gpa.alloc(u8, prev_op.inserted.len + new_op.inserted.len);
                    @memcpy(combined[0..prev_op.inserted.len], prev_op.inserted);
                    @memcpy(combined[prev_op.inserted.len..], new_op.inserted);
                    gpa.free(prev_op.inserted);
                    prev_op.inserted = combined;
                    gpa.free(new_op.inserted);

                    if (last.after_cursors.len > 0) gpa.free(last.after_cursors);
                    last.after_cursors = after;
                    last.after_primary = after_primary;
                    last.timestamp_ms = timestamp_ms;
                    self.clearRedo(gpa);
                    return;
                }
            }
        }

        var ops: std.ArrayList(EditOp) = .empty;
        errdefer ops.deinit(gpa);
        try ops.appendSlice(gpa, ops_in);
        try self.recordOwned(gpa, ops, before_cursors, before_primary, after_cursors, after_primary, kind, timestamp_ms, line_hint);
    }

    // The caller transfers the operation array and its texts only on success.
    pub fn recordOwned(
        self: *History,
        gpa: std.mem.Allocator,
        ops: std.ArrayList(EditOp),
        before_cursors: []const Selection,
        before_primary: usize,
        after_cursors: []const Selection,
        after_primary: usize,
        kind: EditKind,
        timestamp_ms: i64,
        line_hint: usize,
    ) !void {
        const bc = try gpa.dupe(Selection, before_cursors);
        errdefer gpa.free(bc);
        const ac = try gpa.dupe(Selection, after_cursors);
        errdefer gpa.free(ac);

        try self.undo_stack.ensureUnusedCapacity(gpa, 1);
        self.clearRedo(gpa);

        const before_seq = self.current_seq;
        const after_seq = self.next_seq;
        self.next_seq += 1;
        self.current_seq = after_seq;

        self.undo_stack.appendAssumeCapacity(.{
            .ops = ops,
            .before_cursors = bc,
            .before_primary = before_primary,
            .after_cursors = ac,
            .after_primary = after_primary,
            .kind = kind,
            .timestamp_ms = timestamp_ms,
            .line_hint = line_hint,
            .before_seq = before_seq,
            .after_seq = after_seq,
        });

        if (self.undo_stack.items.len > self.max_entries) {
            var evicted = self.undo_stack.orderedRemove(0);
            evicted.deinit(gpa);
        }
    }

    fn clearRedo(self: *History, gpa: std.mem.Allocator) void {
        for (self.redo_stack.items) |*group| group.deinit(gpa);
        self.redo_stack.clearRetainingCapacity();
    }

    pub fn undo(self: *History, gpa: std.mem.Allocator, table: *PieceTable, cursors: *CursorSet) !bool {
        if (self.undo_stack.items.len == 0) return false;
        var group = self.undo_stack.pop().?;
        errdefer group.deinit(gpa);

        // Apply inverse operations in reverse order.
        var i = group.ops.items.len;
        while (i > 0) {
            i -= 1;
            const op = group.ops.items[i];
            if (op.inserted.len > 0) {
                try table.delete(gpa, op.offset, op.inserted.len);
            }
            if (op.deleted.len > 0) {
                try table.insert(gpa, op.offset, op.deleted);
            }
        }

        try cursors.restoreSlice(gpa, group.before_cursors, group.before_primary);
        self.current_seq = group.before_seq;
        try self.redo_stack.append(gpa, group);
        return true;
    }

    pub fn redo(self: *History, gpa: std.mem.Allocator, table: *PieceTable, cursors: *CursorSet) !bool {
        if (self.redo_stack.items.len == 0) return false;
        var group = self.redo_stack.pop().?;
        errdefer group.deinit(gpa);

        for (group.ops.items) |op| {
            if (op.deleted.len > 0) {
                try table.delete(gpa, op.offset, op.deleted.len);
            }
            if (op.inserted.len > 0) {
                try table.insert(gpa, op.offset, op.inserted);
            }
        }

        try cursors.restoreSlice(gpa, group.after_cursors, group.after_primary);
        self.current_seq = group.after_seq;
        try self.undo_stack.append(gpa, group);
        return true;
    }
};

test "history typing coalescing and undo/redo dirty tracking" {
    const gpa = std.testing.allocator;
    var table = PieceTable.initEmpty();
    defer table.deinit(gpa);
    var cs = try CursorSet.init(gpa);
    defer cs.deinit(gpa);
    var hist = History.init();
    defer hist.deinit(gpa);

    try std.testing.expect(!hist.isDirty());

    // Type 'a' then 'b' within 100ms -> coalesces into 1 undo group.
    try table.insert(gpa, 0, "a");
    try hist.record(gpa, &.{.{
        .offset = 0,
        .deleted = &.{},
        .inserted = try gpa.dupe(u8, "a"),
    }}, &.{Selection.caret(0)}, 0, &.{Selection.caret(1)}, 0, .typing, 1000, 0);

    try table.insert(gpa, 1, "b");
    try hist.record(gpa, &.{.{
        .offset = 1,
        .deleted = &.{},
        .inserted = try gpa.dupe(u8, "b"),
    }}, &.{Selection.caret(1)}, 0, &.{Selection.caret(2)}, 0, .typing, 1100, 0);

    try std.testing.expectEqual(@as(usize, 1), hist.undo_stack.items.len);
    try std.testing.expect(hist.isDirty());

    try std.testing.expect(try hist.undo(gpa, &table, &cs));
    try std.testing.expectEqual(@as(usize, 0), table.totalBytes());
    try std.testing.expect(!hist.isDirty());

    try std.testing.expect(try hist.redo(gpa, &table, &cs));
    const out = try table.toOwnedBytes(gpa);
    defer gpa.free(out);
    try std.testing.expectEqualStrings("ab", out);
    hist.markSaved();
    try std.testing.expect(!hist.isDirty());
}
