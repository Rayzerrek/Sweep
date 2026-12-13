const std = @import("std");

pub const SplitAxis = enum {
    horizontal, // side-by-side (left | right)
    vertical, // top / bottom
};

pub const min_pane_width: f32 = 120.0;
pub const min_pane_height: f32 = 72.0;

pub fn minSizeForAxis(axis: SplitAxis) f32 {
    return switch (axis) {
        .horizontal => min_pane_width,
        .vertical => min_pane_height,
    };
}

pub fn fitSplitRatio(area: Rect, axis: SplitAxis, preferred_ratio: f32, gap: f32) ?f32 {
    const eff_gap = @max(gap, 1.0);
    const min_size = minSizeForAxis(axis);
    const span = if (axis == .horizontal) area.width else area.height;
    const usable = span - eff_gap;
    if (usable < min_size * 2.0) return null;

    const lo = @max(@as(f32, 0.15), min_size / usable);
    const hi = @min(@as(f32, 0.85), 1.0 - min_size / usable);
    if (lo > hi) return null;

    const clamped = std.math.clamp(preferred_ratio, lo, hi);
    const first = @round(usable * clamped);
    const second = usable - first;
    if (first < min_size or second < min_size) return null;
    return clamped;
}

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

/// Postorder so terminal subtrees can be omitted without renumbering any child
/// links. An editor's position, not its runtime pane ID, identifies focus.
pub const EditorLayout = struct {
    pub const Node = union(enum) {
        editor: struct { tab: ?u32 },
        split: struct { axis: SplitAxis, ratio: f32 },
    };

    nodes: []const Node = &.{},
    focused: ?usize = null,

    pub fn validate(self: EditorLayout) !void {
        if (self.focused) |index| {
            if (index >= self.nodes.len or self.nodes[index] != .editor) return error.InvalidEditorLayout;
        }
        if (self.nodes.len == 0) return;
        var remaining = self.nodes.len;
        try self.validateNode(&remaining, 0);
        if (remaining != 0) return error.InvalidEditorLayout;
    }

    fn validateNode(self: EditorLayout, remaining: *usize, depth: usize) error{InvalidEditorLayout}!void {
        if (remaining.* == 0 or depth > 128) return error.InvalidEditorLayout;
        remaining.* -= 1;
        switch (self.nodes[remaining.*]) {
            .editor => {},
            .split => |split| {
                if (!std.math.isFinite(split.ratio) or split.ratio < 0.15 or split.ratio > 0.85) return error.InvalidEditorLayout;
                try self.validateNode(remaining, depth + 1);
                try self.validateNode(remaining, depth + 1);
            },
        }
    }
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
            bounds: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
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

    pub fn exportEditorLayout(self: *const PaneTree, gpa: std.mem.Allocator) !EditorLayout {
        var nodes: std.ArrayList(EditorLayout.Node) = .empty;
        defer nodes.deinit(gpa);
        var focused: ?usize = null;
        _ = try appendEditorLayout(self.root, gpa, self.focused_pane_id, &nodes, &focused);
        return .{ .nodes = try nodes.toOwnedSlice(gpa), .focused = focused };
    }

    fn appendEditorLayout(
        node_opt: ?*const SplitNode,
        gpa: std.mem.Allocator,
        focused_pane: u32,
        nodes: *std.ArrayList(EditorLayout.Node),
        focused: *?usize,
    ) std.mem.Allocator.Error!bool {
        const node = node_opt orelse return false;
        switch (node.kind) {
            .leaf => |leaf| {
                if (leaf.kind != .editor) return false;
                if (leaf.id == focused_pane) focused.* = nodes.items.len;
                try nodes.append(gpa, .{ .editor = .{ .tab = leaf.active_doc_id } });
                return true;
            },
            .branch => |branch| {
                const first = try appendEditorLayout(branch.first, gpa, focused_pane, nodes, focused);
                const second = try appendEditorLayout(branch.second, gpa, focused_pane, nodes, focused);
                if (first and second) try nodes.append(gpa, .{ .split = .{ .axis = branch.axis, .ratio = branch.ratio } });
                return first or second;
            },
        }
    }

    pub fn initEditorLayout(gpa: std.mem.Allocator, layout_state: EditorLayout, fallback_tab: ?u32) !PaneTree {
        try layout_state.validate();
        if (layout_state.nodes.len == 0) return initEditor(gpa, fallback_tab);
        var remaining = layout_state.nodes.len;
        const root = try buildEditorLayout(gpa, layout_state.nodes, &remaining, fallback_tab);
        return .{
            .root = root,
            .focused_pane_id = if (layout_state.focused) |index| @intCast(index + 1) else firstLeafId(root).?,
            .zoomed_pane_id = null,
            .next_id = @intCast(layout_state.nodes.len + 1),
        };
    }

    fn buildEditorLayout(
        gpa: std.mem.Allocator,
        nodes: []const EditorLayout.Node,
        remaining: *usize,
        fallback_tab: ?u32,
    ) std.mem.Allocator.Error!*SplitNode {
        const id: u32 = @intCast(remaining.*);
        remaining.* -= 1;
        const node = try gpa.create(SplitNode);
        errdefer gpa.destroy(node);
        switch (nodes[remaining.*]) {
            .editor => |editor| node.* = .{
                .id = id,
                .kind = .{ .leaf = .{ .id = id, .kind = .editor, .active_doc_id = editor.tab orelse fallback_tab } },
            },
            .split => |split| {
                const second = try buildEditorLayout(gpa, nodes, remaining, fallback_tab);
                errdefer second.destroy(gpa);
                const first = try buildEditorLayout(gpa, nodes, remaining, fallback_tab);
                node.* = .{ .id = id, .kind = .{ .branch = .{
                    .axis = split.axis,
                    .ratio = split.ratio,
                    .first = first,
                    .second = second,
                } } };
            },
        }
        return node;
    }

    pub fn deinit(self: *PaneTree, gpa: std.mem.Allocator) void {
        if (self.root) |r| r.destroy(gpa);
        self.* = undefined;
    }

    pub fn findLeaf(self: *const PaneTree, pane_id: u32) ?*PaneSlot {
        const node = findNodeWithLeaf(self.root, pane_id) orelse return null;
        return &node.kind.leaf;
    }

    pub fn focusedLeaf(self: *const PaneTree) ?*PaneSlot {
        return self.findLeaf(self.focused_pane_id);
    }

    pub fn collectLeaves(self: *const PaneTree, gpa: std.mem.Allocator, out: *std.ArrayList(*PaneSlot)) !void {
        out.clearRetainingCapacity();
        try collectIn(self.root, gpa, out);
    }

    pub fn countKind(self: *const PaneTree, kind: PaneKind) usize {
        return countKindIn(self.root, kind);
    }

    fn countKindIn(node_opt: ?*const SplitNode, kind: PaneKind) usize {
        const node = node_opt orelse return 0;
        return switch (node.kind) {
            .leaf => |leaf| @intFromBool(leaf.kind == kind),
            .branch => |b| countKindIn(b.first, kind) + countKindIn(b.second, kind),
        };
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

    fn splitRects(area: Rect, axis: SplitAxis, ratio: f32, gap: f32) struct {
        first: Rect,
        second: Rect,
        divider: Rect,
    } {
        if (axis == .horizontal) {
            const eff_gap = @min(@max(gap, 1.0), area.width);
            const usable = @max(area.width - eff_gap, 0.0);
            const w1 = @min(@round(usable * ratio), usable);
            const w2 = @max(usable - w1, 0.0);
            return .{
                .first = .{ .x = area.x, .y = area.y, .width = w1, .height = area.height },
                .second = .{ .x = area.x + w1 + eff_gap, .y = area.y, .width = w2, .height = area.height },
                .divider = .{ .x = area.x + w1, .y = area.y, .width = eff_gap, .height = area.height },
            };
        } else {
            const eff_gap = @min(@max(gap, 1.0), area.height);
            const usable = @max(area.height - eff_gap, 0.0);
            const h1 = @min(@round(usable * ratio), usable);
            const h2 = @max(usable - h1, 0.0);
            return .{
                .first = .{ .x = area.x, .y = area.y, .width = area.width, .height = h1 },
                .second = .{ .x = area.x, .y = area.y + h1 + eff_gap, .width = area.width, .height = h2 },
                .divider = .{ .x = area.x, .y = area.y + h1, .width = area.width, .height = eff_gap },
            };
        }
    }

    fn layoutNode(node_opt: ?*SplitNode, area: Rect, gap: f32) void {
        const node = node_opt orelse return;
        switch (node.kind) {
            .leaf => |*leaf| leaf.bounds = area,
            .branch => |*b| {
                b.bounds = area;
                const rects = splitRects(area, b.axis, b.ratio, gap);
                b.divider_rect = rects.divider;
                layoutNode(b.first, rects.first, gap);
                layoutNode(b.second, rects.second, gap);
            },
        }
    }

    pub fn unzoomedLeafBounds(self: *const PaneTree, area: Rect, gap: f32, pane_id: u32) ?Rect {
        return unzoomedLeafBoundsIn(self.root, area, gap, pane_id);
    }

    fn unzoomedLeafBoundsIn(node_opt: ?*const SplitNode, area: Rect, gap: f32, pane_id: u32) ?Rect {
        const node = node_opt orelse return null;
        switch (node.kind) {
            .leaf => |leaf| return if (leaf.id == pane_id) area else null,
            .branch => |b| {
                const rects = splitRects(area, b.axis, b.ratio, gap);
                if (unzoomedLeafBoundsIn(b.first, rects.first, gap, pane_id)) |r| return r;
                return unzoomedLeafBoundsIn(b.second, rects.second, gap, pane_id);
            },
        }
    }

    fn minExtent(node_opt: ?*const SplitNode, axis: SplitAxis, gap: f32) f32 {
        const node = node_opt orelse return minSizeForAxis(axis);
        switch (node.kind) {
            .leaf => return minSizeForAxis(axis),
            .branch => |b| {
                const first_min = minExtent(b.first, axis, gap);
                const second_min = minExtent(b.second, axis, gap);
                if (b.axis == axis) {
                    return first_min + @max(gap, 1.0) + second_min;
                }
                return @max(first_min, second_min);
            },
        }
    }

    pub fn dragDivider(self: *PaneTree, branch_id: u32, x: f32, y: f32, gap: f32) ?SplitAxis {
        const branch = self.findBranch(branch_id) orelse return null;
        const b = &branch.kind.branch;
        const span = if (b.axis == .horizontal) b.bounds.width else b.bounds.height;
        const eff_gap = @min(@max(gap, 1.0), span);
        const usable = @max(span - eff_gap, 1.0);
        const raw = if (b.axis == .horizontal)
            (x - b.bounds.x - eff_gap * 0.5) / usable
        else
            (y - b.bounds.y - eff_gap * 0.5) / usable;

        const min_first = minExtent(b.first, b.axis, gap);
        const min_second = minExtent(b.second, b.axis, gap);
        const lo = @max(@as(f32, 0.15), min_first / usable);
        const hi = @min(@as(f32, 0.85), 1.0 - min_second / usable);
        b.ratio = if (lo <= hi) std.math.clamp(raw, lo, hi) else std.math.clamp(raw, 0.15, 0.85);
        return b.axis;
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
                if (b.divider_rect.width > 0 and b.divider_rect.height > 0) {
                    const expanded = Rect{
                        .x = b.divider_rect.x - pad,
                        .y = b.divider_rect.y - pad,
                        .width = b.divider_rect.width + pad * 2,
                        .height = b.divider_rect.height + pad * 2,
                    };
                    if (expanded.contains(px, py)) return node.id;
                }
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

test "editor layout drops terminal branches and retains split ratio and focus" {
    const gpa = std.testing.allocator;
    var tree = try PaneTree.initEditor(gpa, 1);
    defer tree.deinit(gpa);
    const terminal = try tree.splitPane(gpa, 1, .vertical, 0.74, .terminal, null, 47);
    _ = try tree.splitPane(gpa, terminal, .horizontal, 0.5, .terminal, null, 48);
    const second = try tree.splitPane(gpa, 1, .horizontal, 0.63, .editor, 2, null);
    const third = try tree.splitPane(gpa, second, .vertical, 0.31, .editor, 3, null);
    tree.focused_pane_id = third;

    const saved = try tree.exportEditorLayout(gpa);
    defer gpa.free(saved.nodes);
    try std.testing.expectEqual(@as(usize, 5), saved.nodes.len);
    var restored = try PaneTree.initEditorLayout(gpa, saved, null);
    defer restored.deinit(gpa);
    try std.testing.expectEqual(@as(?u32, 3), restored.focusedLeaf().?.active_doc_id);
    const saved_again = try restored.exportEditorLayout(gpa);
    defer gpa.free(saved_again.nodes);
    try std.testing.expectEqualDeep(saved, saved_again);
}

test "editor layout rejects malformed trees, out-of-range ratios, and invalid focus" {
    const gpa = std.testing.allocator;
    const missing_child: EditorLayout = .{ .nodes = &.{ .{ .editor = .{ .tab = 1 } }, .{ .split = .{ .axis = .horizontal, .ratio = 0.5 } } } };
    try std.testing.expectError(error.InvalidEditorLayout, missing_child.validate());

    const trailing_node: EditorLayout = .{ .nodes = &.{ .{ .editor = .{ .tab = 1 } }, .{ .editor = .{ .tab = 2 } } } };
    try std.testing.expectError(error.InvalidEditorLayout, trailing_node.validate());

    const bad_ratio: EditorLayout = .{ .nodes = &.{
        .{ .editor = .{ .tab = 1 } },
        .{ .editor = .{ .tab = 2 } },
        .{ .split = .{ .axis = .vertical, .ratio = 0.9 } },
    } };
    try std.testing.expectError(error.InvalidEditorLayout, bad_ratio.validate());

    const focus_on_split: EditorLayout = .{
        .nodes = &.{
            .{ .editor = .{ .tab = 1 } },
            .{ .editor = .{ .tab = 2 } },
            .{ .split = .{ .axis = .horizontal, .ratio = 0.5 } },
        },
        .focused = 2,
    };
    try std.testing.expectError(error.InvalidEditorLayout, focus_on_split.validate());

    var fallback = try PaneTree.initEditorLayout(gpa, .{}, 9);
    defer fallback.deinit(gpa);
    try std.testing.expectEqual(@as(?u32, 9), fallback.focusedLeaf().?.active_doc_id);
}

test "pane tree counts leaves by kind" {
    const gpa = std.testing.allocator;
    var tree = try PaneTree.initEditor(gpa, 1);
    defer tree.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 1), tree.countKind(.editor));
    try std.testing.expectEqual(@as(usize, 0), tree.countKind(.terminal));

    const term_pane = try tree.splitPane(gpa, 1, .vertical, 0.7, .terminal, null, 1);
    try std.testing.expectEqual(@as(usize, 1), tree.countKind(.editor));
    try std.testing.expectEqual(@as(usize, 1), tree.countKind(.terminal));

    const second_editor = try tree.splitPane(gpa, 1, .horizontal, 0.5, .editor, 2, null);
    try std.testing.expectEqual(@as(usize, 2), tree.countKind(.editor));
    try std.testing.expectEqual(@as(usize, 1), tree.countKind(.terminal));

    try std.testing.expect(tree.closePane(gpa, second_editor));
    try std.testing.expect(tree.closePane(gpa, term_pane));
    try std.testing.expectEqual(@as(usize, 1), tree.countKind(.editor));
    try std.testing.expectEqual(@as(usize, 0), tree.countKind(.terminal));
}

test "pane tree layout never overflows parent bounds on small areas" {
    const gpa = std.testing.allocator;
    var tree = try PaneTree.initEditor(gpa, 1);
    defer tree.deinit(gpa);

    var cur: u32 = 1;
    for (0..6) |i| {
        cur = try tree.splitPane(gpa, cur, .vertical, 0.74, .terminal, null, @intCast(i + 1));
    }

    const area = Rect{ .x = 10, .y = 20, .width = 300, .height = 180 };
    tree.layout(area, 6);

    var leaves: std.ArrayList(*PaneSlot) = .empty;
    defer leaves.deinit(gpa);
    try tree.collectLeaves(gpa, &leaves);
    for (leaves.items) |leaf| {
        try std.testing.expect(leaf.bounds.x >= area.x);
        try std.testing.expect(leaf.bounds.y >= area.y);
        try std.testing.expect(leaf.bounds.x + leaf.bounds.width <= area.x + area.width + 0.01);
        try std.testing.expect(leaf.bounds.y + leaf.bounds.height <= area.y + area.height + 0.01);
        try std.testing.expect(leaf.bounds.width >= 0);
        try std.testing.expect(leaf.bounds.height >= 0);
    }
}

test "fitSplitRatio adjusts for short panes and rejects impossible splits" {
    const big = Rect{ .x = 0, .y = 0, .width = 800, .height = 600 };
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), fitSplitRatio(big, .horizontal, 0.5, 6).?, 0.001);

    // 200px tall area with 6px gap => 194px usable. 0.74 would leave ~50px (< 72),
    // so ratio is adjusted down to keep both panes >= 72px.
    const short = Rect{ .x = 0, .y = 0, .width = 800, .height = 200 };
    const adjusted = fitSplitRatio(short, .vertical, 0.74, 6).?;
    const usable_short: f32 = 200.0 - 6.0;
    const h1 = @round(usable_short * adjusted);
    const h2 = usable_short - h1;
    try std.testing.expect(h1 >= min_pane_height);
    try std.testing.expect(h2 >= min_pane_height);

    // Too small to split either axis.
    const too_narrow = Rect{ .x = 0, .y = 0, .width = 240, .height = 400 };
    try std.testing.expect(fitSplitRatio(too_narrow, .horizontal, 0.5, 6) == null);
    const too_short = Rect{ .x = 0, .y = 0, .width = 800, .height = 140 };
    try std.testing.expect(fitSplitRatio(too_short, .vertical, 0.5, 6) == null);
}

test "unzoomedLeafBounds returns real bounds while zoomed" {
    const gpa = std.testing.allocator;
    var tree = try PaneTree.initEditor(gpa, 1);
    defer tree.deinit(gpa);

    const term = try tree.splitPane(gpa, 1, .vertical, 0.74, .terminal, null, 1);
    const area = Rect{ .x = 240, .y = 48, .width = 1000, .height = 700 };
    tree.layout(area, 6);
    const real_term_bounds = tree.findLeaf(term).?.bounds;

    tree.zoomed_pane_id = 1;
    tree.layout(area, 6);

    const computed = tree.unzoomedLeafBounds(area, 6, term).?;
    try std.testing.expectEqual(real_term_bounds, computed);
}

test "dragDivider uses branch bounds and enforces child minimum extents" {
    const gpa = std.testing.allocator;
    var tree = try PaneTree.initEditor(gpa, 1);
    defer tree.deinit(gpa);

    // Editor on top (74%), two side-by-side terminals on bottom (50% / 50%).
    const t1 = try tree.splitPane(gpa, 1, .vertical, 0.74, .terminal, null, 1);
    const t2 = try tree.splitPane(gpa, t1, .horizontal, 0.5, .terminal, null, 2);

    const area = Rect{ .x = 200, .y = 50, .width = 800, .height = 600 };
    tree.layout(area, 6);

    // Find the nested horizontal branch (t1 | t2) and drag its divider to x = 400
    // (25% into the 800px wide branch starting at x=200).
    const root_branch = &tree.root.?.kind.branch;
    const nested_branch_id = root_branch.second.id;
    const axis = tree.dragDivider(nested_branch_id, 400, 500, 6).?;
    try std.testing.expectEqual(SplitAxis.horizontal, axis);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), tree.findBranch(nested_branch_id).?.kind.branch.ratio, 0.01);

    // Dragging the top/bottom divider far down should clamp so t1 and t2 keep >= min_pane_height.
    _ = tree.dragDivider(tree.root.?.id, 500, 645, 6);
    tree.layout(area, 6);
    try std.testing.expect(tree.findLeaf(t1).?.bounds.height >= min_pane_height);
    try std.testing.expect(tree.findLeaf(t2).?.bounds.height >= min_pane_height);
}
