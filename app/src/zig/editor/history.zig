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
    payload: []u8 = &.{},
    typing_buf: std.ArrayList(u8) = .empty,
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
        if (self.payload.len > 0) {
            gpa.free(self.payload);
        } else if (self.typing_buf.capacity > 0) {
            self.typing_buf.deinit(gpa);
        } else {
            for (self.ops.items) |op| op.deinit(gpa);
        }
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

    // The caller transfers ownership of `ops` (in descending offset order) and its texts only on success.
    pub fn record(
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
        return self.recordWithPayload(gpa, ops, &.{}, before_cursors, before_primary, after_cursors, after_primary, kind, timestamp_ms, line_hint);
    }

    pub fn recordWithPayload(
        self: *History,
        gpa: std.mem.Allocator,
        ops: std.ArrayList(EditOp),
        payload: []u8,
        before_cursors: []const Selection,
        before_primary: usize,
        after_cursors: []const Selection,
        after_primary: usize,
        kind: EditKind,
        timestamp_ms: i64,
        line_hint: usize,
    ) !void {
        // Coalesce contiguous single-op typing within 500ms on the same line, never across a save point.
        if (kind == .typing and self.current_seq != self.saved_seq and ops.items.len == 1 and self.undo_stack.items.len > 0) {
            var last = &self.undo_stack.items[self.undo_stack.items.len - 1];
            const dt = timestamp_ms - last.timestamp_ms;
            if (last.kind == kind and dt >= 0 and dt <= 500 and last.line_hint == line_hint and last.ops.items.len == 1) {
                const new_op = ops.items[0];
                var prev_op = &last.ops.items[0];
                if (new_op.deleted.len == 0 and prev_op.deleted.len == 0 and
                    new_op.offset == prev_op.offset + prev_op.inserted.len and
                    !std.mem.containsAtLeast(u8, new_op.inserted, 1, "\n"))
                {
                    const after = try gpa.dupe(Selection, after_cursors);
                    errdefer gpa.free(after);
                    if (last.typing_buf.capacity == 0) {
                        const old_len = prev_op.inserted.len;
                        try last.typing_buf.ensureTotalCapacity(gpa, @max(64, old_len + new_op.inserted.len));
                        last.typing_buf.appendSliceAssumeCapacity(prev_op.inserted);
                        const old_inserted = prev_op.inserted;
                        prev_op.inserted = last.typing_buf.items;
                        if (last.payload.len > 0) {
                            gpa.free(last.payload);
                            last.payload = &.{};
                        } else if (old_len > 0) {
                            gpa.free(old_inserted);
                        }
                    }
                    try last.typing_buf.appendSlice(gpa, new_op.inserted);
                    prev_op.inserted = last.typing_buf.items;
                    if (payload.len > 0) {
                        gpa.free(payload);
                    } else if (new_op.inserted.len > 0) {
                        gpa.free(new_op.inserted);
                    }
                    var mut_ops = ops;
                    mut_ops.deinit(gpa);

                    if (last.after_cursors.len > 0) gpa.free(last.after_cursors);
                    last.after_cursors = after;
                    last.after_primary = after_primary;
                    last.timestamp_ms = timestamp_ms;
                    self.clearRedo(gpa);
                    return;
                }
            }
        }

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
            .payload = payload,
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
        return (try self.undoEarliestOffset(gpa, table, cursors)) != null;
    }

    pub fn undoEarliestOffset(self: *History, gpa: std.mem.Allocator, table: *PieceTable, cursors: *CursorSet) !?usize {
        if (self.undo_stack.items.len == 0) return null;
        var group = self.undo_stack.pop().?;
        errdefer group.deinit(gpa);

        var earliest: usize = table.totalBytes();
        const ops = group.ops.items;
        if (ops.len > 1) {
            const batch = try gpa.alloc(PieceTable.BatchEdit, ops.len);
            defer gpa.free(batch);
            var delta: isize = 0;
            for (0..ops.len) |idx| {
                const op = ops[ops.len - 1 - idx];
                earliest = @min(earliest, op.offset);
                const start: usize = @intCast(@as(isize, @intCast(op.offset)) + delta);
                batch[idx] = .{
                    .start = start,
                    .end = start + op.inserted.len,
                    .text = op.deleted,
                };
                delta += @as(isize, @intCast(op.inserted.len)) - @as(isize, @intCast(op.deleted.len));
            }
            try table.applyBatchEdits(gpa, batch);
        } else {
            var i = ops.len;
            while (i > 0) {
                i -= 1;
                const op = ops[i];
                earliest = @min(earliest, op.offset);
                if (op.inserted.len > 0) {
                    try table.delete(gpa, op.offset, op.inserted.len);
                }
                if (op.deleted.len > 0) {
                    try table.insert(gpa, op.offset, op.deleted);
                }
            }
        }

        try cursors.restoreSlice(gpa, group.before_cursors, group.before_primary);
        self.current_seq = group.before_seq;
        try self.redo_stack.append(gpa, group);
        return earliest;
    }

    pub fn redo(self: *History, gpa: std.mem.Allocator, table: *PieceTable, cursors: *CursorSet) !bool {
        return (try self.redoEarliestOffset(gpa, table, cursors)) != null;
    }

    pub fn redoEarliestOffset(self: *History, gpa: std.mem.Allocator, table: *PieceTable, cursors: *CursorSet) !?usize {
        if (self.redo_stack.items.len == 0) return null;
        var group = self.redo_stack.pop().?;
        errdefer group.deinit(gpa);

        var earliest: usize = table.totalBytes();
        const ops = group.ops.items;
        if (ops.len > 1) {
            const batch = try gpa.alloc(PieceTable.BatchEdit, ops.len);
            defer gpa.free(batch);
            // `ops` is in descending original order; reversing gives ascending current coordinates.
            for (0..ops.len) |idx| {
                const op = ops[ops.len - 1 - idx];
                earliest = @min(earliest, op.offset);
                batch[idx] = .{
                    .start = op.offset,
                    .end = op.offset + op.deleted.len,
                    .text = op.inserted,
                };
            }
            try table.applyBatchEdits(gpa, batch);
        } else {
            for (ops) |op| {
                earliest = @min(earliest, op.offset);
                if (op.deleted.len > 0) {
                    try table.delete(gpa, op.offset, op.deleted.len);
                }
                if (op.inserted.len > 0) {
                    try table.insert(gpa, op.offset, op.inserted);
                }
            }
        }

        try cursors.restoreSlice(gpa, group.after_cursors, group.after_primary);
        self.current_seq = group.after_seq;
        try self.undo_stack.append(gpa, group);
        return earliest;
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
    var ops1: std.ArrayList(EditOp) = .empty;
    try ops1.append(gpa, .{ .offset = 0, .deleted = &.{}, .inserted = try gpa.dupe(u8, "a") });
    try hist.record(gpa, ops1, &.{Selection.caret(0)}, 0, &.{Selection.caret(1)}, 0, .typing, 1000, 0);

    try table.insert(gpa, 1, "b");
    var ops2: std.ArrayList(EditOp) = .empty;
    try ops2.append(gpa, .{ .offset = 1, .deleted = &.{}, .inserted = try gpa.dupe(u8, "b") });
    try hist.record(gpa, ops2, &.{Selection.caret(1)}, 0, &.{Selection.caret(2)}, 0, .typing, 1100, 0);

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
