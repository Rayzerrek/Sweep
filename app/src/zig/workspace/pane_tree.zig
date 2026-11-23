const std = @import("std");

pub const SplitAxis = enum {
    horizontal, // side-by-side (left | right)
    vertical, // top / bottom
};

pub const Direction = enum {
    left,
    right,
    up,
    down,
};

pub const Rect = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,

    pub fn contains(self: Rect, px: f32, py: f32) bool {
        return px >= self.x and px < self.x + self.width and py >= self.y and py < self.y + self.height;
    }
};

pub const PaneKind = enum {
    editor,
    terminal,
};

pub const PaneSlot = struct {
    id: u32,
    kind: PaneKind,
    active_doc_id: ?u32 = null,
    terminal_id: ?u32 = null,
    bounds: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
};

pub const SplitNode = struct {
    id: u32,
    kind: union(enum) {
        leaf: PaneSlot,
        branch: struct {
            axis: SplitAxis,
            ratio: f32,
            first: *SplitNode,
            second: *SplitNode,
            divider_rect: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
        },
    },

    pub fn destroy(self: *SplitNode, gpa: std.mem.Allocator) void {
        switch (self.kind) {
            .leaf => {},
            .branch => |b| {
                b.first.destroy(gpa);
                b.second.destroy(gpa);
            },
        }
        gpa.destroy(self);
    }
};

pub const PaneTree = struct {
    root: ?*SplitNode,
    focused_pane_id: u32,
    zoomed_pane_id: ?u32,
    next_id: u32,

    pub fn initEditor(gpa: std.mem.Allocator, doc_id: ?u32) !PaneTree {
        const node = try gpa.create(SplitNode);
        node.* = .{
            .id = 1,
            .kind = .{
                .leaf = .{
                    .id = 1,
                    .kind = .editor,
                    .active_doc_id = doc_id,
                },
            },
        };
        return .{
            .root = node,
            .focused_pane_id = 1,
            .zoomed_pane_id = null,
            .next_id = 2,
        };
    }

    pub fn deinit(self: *PaneTree, gpa: std.mem.Allocator) void {
        if (self.root) |r| r.destroy(gpa);
        self.* = undefined;
    }

    pub fn findLeaf(self: *const PaneTree, pane_id: u32) ?*PaneSlot {
        return findLeafIn(self.root, pane_id);
    }

    fn findLeafIn(node_opt: ?*SplitNode, pane_id: u32) ?*PaneSlot {
        const node = node_opt orelse return null;
        switch (node.kind) {
            .leaf => |*leaf| return if (leaf.id == pane_id) leaf else null,
            .branch => |b| {
                if (findLeafIn(b.first, pane_id)) |found| return found;
                return findLeafIn(b.second, pane_id);
            },
        }
    }

    pub fn focusedLeaf(self: *const PaneTree) ?*PaneSlot {
        return self.findLeaf(self.focused_pane_id);
    }

    pub fn collectLeaves(self: *const PaneTree, gpa: std.mem.Allocator, out: *std.ArrayList(*PaneSlot)) !void {
        out.clearRetainingCapacity();
        try collectIn(self.root, gpa, out);
    }

    fn collectIn(node_opt: ?*SplitNode, gpa: std.mem.Allocator, out: *std.ArrayList(*PaneSlot)) !void {
        const node = node_opt orelse return;
        switch (node.kind) {
            .leaf => |*leaf| try out.append(gpa, leaf),
            .branch => |b| {
                try collectIn(b.first, gpa, out);
                try collectIn(b.second, gpa, out);
            },
        }
    }

    pub fn splitPane(
        self: *PaneTree,
        gpa: std.mem.Allocator,
        target_pane_id: u32,
        axis: SplitAxis,
        ratio: f32,
        new_kind: PaneKind,
        doc_id: ?u32,
        terminal_id: ?u32,
    ) !u32 {
        const target = findNodeWithLeaf(self.root, target_pane_id) orelse return error.PaneNotFound;
        const existing_leaf = target.kind.leaf;

        const first_child = try gpa.create(SplitNode);
        errdefer gpa.destroy(first_child);
        const second_child = try gpa.create(SplitNode);
        errdefer gpa.destroy(second_child);

        const new_pane_id = self.next_id;
        self.next_id += 1;
        const branch_id = self.next_id;
        self.next_id += 1;

        first_child.* = .{ .id = existing_leaf.id, .kind = .{ .leaf = existing_leaf } };
        second_child.* = .{
            .id = new_pane_id,
            .kind = .{
                .leaf = .{
                    .id = new_pane_id,
                    .kind = new_kind,
                    .active_doc_id = doc_id,
                    .terminal_id = terminal_id,
                },
            },
        };

        target.* = .{
            .id = branch_id,
            .kind = .{
                .branch = .{
                    .axis = axis,
                    .ratio = std.math.clamp(ratio, 0.15, 0.85),
                    .first = first_child,
                    .second = second_child,
                },
            },
        };
        self.zoomed_pane_id = null;
        self.focused_pane_id = new_pane_id;
        return new_pane_id;
    }

    pub fn closePane(self: *PaneTree, gpa: std.mem.Allocator, pane_id: u32) bool {
        if (self.root == null) return false;
        if (self.root.?.kind == .leaf) return false; // keep at least one pane

        if (removeLeaf(&self.root.?, gpa, pane_id)) {
            if (self.zoomed_pane_id == pane_id) self.zoomed_pane_id = null;
            if (self.findLeaf(self.focused_pane_id) == null) {
                self.focused_pane_id = firstLeafId(self.root) orelse 1;
            }
            return true;
        }
        return false;
    }

    fn removeLeaf(slot: **SplitNode, gpa: std.mem.Allocator, pane_id: u32) bool {
        const node = slot.*;
        switch (node.kind) {
            .leaf => return false,
            .branch => |*b| {
                if (b.first.kind == .leaf and b.first.kind.leaf.id == pane_id) {
                    const survivor = b.second;
                    gpa.destroy(b.first);
                    gpa.destroy(node);
                    slot.* = survivor;
                    return true;
                }
                if (b.second.kind == .leaf and b.second.kind.leaf.id == pane_id) {
                    const survivor = b.first;
                    gpa.destroy(b.second);
                    gpa.destroy(node);
                    slot.* = survivor;
                    return true;
                }
                if (removeLeaf(&b.first, gpa, pane_id)) return true;
                return removeLeaf(&b.second, gpa, pane_id);
            },
        }
    }

    fn firstLeafId(node_opt: ?*SplitNode) ?u32 {
        const node = node_opt orelse return null;
        return switch (node.kind) {
            .leaf => |l| l.id,
            .branch => |b| firstLeafId(b.first) orelse firstLeafId(b.second),
        };
    }

    fn findNodeWithLeaf(node_opt: ?*SplitNode, pane_id: u32) ?*SplitNode {
        const node = node_opt orelse return null;
        switch (node.kind) {
            .leaf => |l| return if (l.id == pane_id) node else null,
            .branch => |b| {
                if (findNodeWithLeaf(b.first, pane_id)) |f| return f;
                return findNodeWithLeaf(b.second, pane_id);
            },
        }
    }

    pub fn layout(self: *PaneTree, area: Rect, gap: f32) void {
        if (self.zoomed_pane_id) |zid| {
            if (self.findLeaf(zid)) |leaf| {
                leaf.bounds = area;
                return;
            }
            self.zoomed_pane_id = null;
        }
        layoutNode(self.root, area, gap);
    }

    fn layoutNode(node_opt: ?*SplitNode, area: Rect, gap: f32) void {
        const node = node_opt orelse return;
        switch (node.kind) {
            .leaf => |*leaf| leaf.bounds = area,
            .branch => |*b| {
                const eff_gap = @max(gap, 1.0);
                if (b.axis == .horizontal) {
                    const usable = @max(area.width - eff_gap, 40.0);
                    const w1 = @round(usable * b.ratio);
                    const w2 = @max(usable - w1, 20.0);
                    b.divider_rect = .{
                        .x = area.x + w1,
                        .y = area.y,
                        .width = eff_gap,
                        .height = area.height,
                    };
                    layoutNode(b.first, .{ .x = area.x, .y = area.y, .width = w1, .height = area.height }, gap);
                    layoutNode(b.second, .{ .x = area.x + w1 + eff_gap, .y = area.y, .width = w2, .height = area.height }, gap);
                } else {
                    const usable = @max(area.height - eff_gap, 40.0);
                    const h1 = @round(usable * b.ratio);
                    const h2 = @max(usable - h1, 20.0);
                    b.divider_rect = .{
                        .x = area.x,
                        .y = area.y + h1,
                        .width = area.width,
                        .height = eff_gap,
                    };
                    layoutNode(b.first, .{ .x = area.x, .y = area.y, .width = area.width, .height = h1 }, gap);
                    layoutNode(b.second, .{ .x = area.x, .y = area.y + h1 + eff_gap, .width = area.width, .height = h2 }, gap);
                }
            },
        }
    }

    pub fn hitTestPane(self: *const PaneTree, px: f32, py: f32) ?u32 {
        if (self.zoomed_pane_id) |zid| {
            if (self.findLeaf(zid)) |leaf| {
                if (leaf.bounds.contains(px, py)) return zid;
            }
            return null;
        }
        return hitTestLeaf(self.root, px, py);
    }

    fn hitTestLeaf(node_opt: ?*SplitNode, px: f32, py: f32) ?u32 {
        const node = node_opt orelse return null;
        switch (node.kind) {
            .leaf => |l| return if (l.bounds.contains(px, py)) l.id else null,
            .branch => |b| {
                if (hitTestLeaf(b.first, px, py)) |id| return id;
                return hitTestLeaf(b.second, px, py);
            },
        }
    }

    pub fn hitTestDivider(self: *const PaneTree, px: f32, py: f32, pad: f32) ?u32 {
        if (self.zoomed_pane_id != null) return null;
        return hitTestDividerIn(self.root, px, py, pad);
    }

    fn hitTestDividerIn(node_opt: ?*SplitNode, px: f32, py: f32, pad: f32) ?u32 {
        const node = node_opt orelse return null;
        switch (node.kind) {
            .leaf => return null,
            .branch => |b| {
                const expanded = Rect{
                    .x = b.divider_rect.x - pad,
                    .y = b.divider_rect.y - pad,
                    .width = b.divider_rect.width + pad * 2,
                    .height = b.divider_rect.height + pad * 2,
                };
                if (expanded.contains(px, py)) return node.id;
                if (hitTestDividerIn(b.first, px, py, pad)) |id| return id;
                return hitTestDividerIn(b.second, px, py, pad);
            },
        }
    }

    pub fn findBranch(self: *const PaneTree, branch_id: u32) ?*SplitNode {
        return findBranchIn(self.root, branch_id);
    }

    fn findBranchIn(node_opt: ?*SplitNode, branch_id: u32) ?*SplitNode {
        const node = node_opt orelse return null;
        switch (node.kind) {
            .leaf => return null,
            .branch => |b| {
                if (node.id == branch_id) return node;
                if (findBranchIn(b.first, branch_id)) |f| return f;
                return findBranchIn(b.second, branch_id);
            },
        }
    }

    pub fn focusDirection(self: *PaneTree, gpa: std.mem.Allocator, dir: Direction) !bool {
        const current = self.focusedLeaf() orelse return false;
        const cx = current.bounds.x + current.bounds.width * 0.5;
        const cy = current.bounds.y + current.bounds.height * 0.5;

        var leaves: std.ArrayList(*PaneSlot) = .empty;
        defer leaves.deinit(gpa);
        try self.collectLeaves(gpa, &leaves);

        var best_id: ?u32 = null;
        var best_dist: f32 = std.math.floatMax(f32);
        for (leaves.items) |leaf| {
            if (leaf.id == current.id) continue;
            const lx = leaf.bounds.x + leaf.bounds.width * 0.5;
            const ly = leaf.bounds.y + leaf.bounds.height * 0.5;
            const dx = lx - cx;
            const dy = ly - cy;
            const valid = switch (dir) {
                .left => dx < -1,
                .right => dx > 1,
                .up => dy < -1,
                .down => dy > 1,
            };
            if (!valid) continue;
            const primary = switch (dir) {
                .left, .right => @abs(dx),
                .up, .down => @abs(dy),
            };
            const secondary = switch (dir) {
                .left, .right => @abs(dy),
                .up, .down => @abs(dx),
            };
            const score = primary + secondary * 2.0;
            if (score < best_dist) {
                best_dist = score;
                best_id = leaf.id;
            }
        }
        if (best_id) |id| {
            self.focused_pane_id = id;
            return true;
        }
        return false;
    }
};

test "pane tree split layout focus and close" {
    const gpa = std.testing.allocator;
    var tree = try PaneTree.initEditor(gpa, 1);
    defer tree.deinit(gpa);

    const term_pane = try tree.splitPane(gpa, 1, .vertical, 0.7, .terminal, null, 1);
    tree.layout(.{ .x = 0, .y = 0, .width = 1000, .height = 700 }, 4);

    const p1 = tree.findLeaf(1).?;
    const p2 = tree.findLeaf(term_pane).?;
    try std.testing.expect(p1.bounds.height > p2.bounds.height);
    try std.testing.expect(p2.bounds.y > p1.bounds.y);

    try std.testing.expect(try tree.focusDirection(gpa, .up));
    try std.testing.expectEqual(@as(u32, 1), tree.focused_pane_id);

    try std.testing.expect(tree.closePane(gpa, term_pane));
    try std.testing.expect(tree.findLeaf(term_pane) == null);
}
