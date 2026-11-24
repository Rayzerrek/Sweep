const std = @import("std");

pub const CreateTarget = union(enum) {
    root,
    node: usize,
    selection: ?usize,
};

pub const TreeNode = struct {
    name: []const u8,
    full_path: []u8,
    rel_path: []const u8,
    is_dir: bool,
    expanded: bool,
    depth: u16,
    parent: ?usize,
};

pub const FileTree = struct {
    root_path: ?[]u8,
    nodes: std.ArrayList(TreeNode),
    visible_indices: std.ArrayList(usize),
    flat_files: std.ArrayList(usize),

    pub fn init() FileTree {
        return .{
            .root_path = null,
            .nodes = .empty,
            .visible_indices = .empty,
            .flat_files = .empty,
        };
    }

    pub fn deinit(self: *FileTree, gpa: std.mem.Allocator) void {
        self.clear(gpa);
        self.nodes.deinit(gpa);
        self.visible_indices.deinit(gpa);
        self.flat_files.deinit(gpa);
        self.* = undefined;
    }

    pub fn clear(self: *FileTree, gpa: std.mem.Allocator) void {
        for (self.nodes.items) |node| {
            gpa.free(node.full_path);
        }
        self.nodes.clearRetainingCapacity();
        self.visible_indices.clearRetainingCapacity();
        self.flat_files.clearRetainingCapacity();
        if (self.root_path) |r| {
            gpa.free(r);
            self.root_path = null;
        }
    }

    pub fn setRoot(self: *FileTree, gpa: std.mem.Allocator, root: []const u8) !void {
        self.clear(gpa);
        self.root_path = try gpa.dupe(u8, root);
    }

    pub fn addNode(
        self: *FileTree,
        gpa: std.mem.Allocator,
        name: []const u8,
        full_path: []const u8,
        rel_path: []const u8,
        is_dir: bool,
        depth: u16,
        parent: ?usize,
    ) !usize {
        std.debug.assert(std.mem.endsWith(u8, full_path, rel_path) and std.mem.endsWith(u8, full_path, name));
        const idx = self.nodes.items.len;
        const full_c = try gpa.dupe(u8, full_path);
        errdefer gpa.free(full_c);
        const name_c = full_c[full_c.len - name.len ..];
        const rel_c = full_c[full_c.len - rel_path.len ..];
        if (!is_dir) try self.flat_files.ensureUnusedCapacity(gpa, 1);

        try self.nodes.append(gpa, .{
            .name = name_c,
            .full_path = full_c,
            .rel_path = rel_c,
            .is_dir = is_dir,
            .expanded = depth == 0,
            .depth = depth,
            .parent = parent,
        });
        if (!is_dir) self.flat_files.appendAssumeCapacity(idx);
        return idx;
    }

    pub fn rebuildVisible(self: *FileTree, gpa: std.mem.Allocator) !void {
        self.visible_indices.clearRetainingCapacity();
        for (self.nodes.items, 0..) |node, idx| {
            if (self.isNodeVisible(node)) {
                try self.visible_indices.append(gpa, idx);
            }
        }
    }

    fn isNodeVisible(self: *const FileTree, node: TreeNode) bool {
        var cur = node.parent;
        while (cur) |p_idx| {
            if (p_idx >= self.nodes.items.len) break;
            const p = self.nodes.items[p_idx];
            if (!p.expanded) return false;
            cur = p.parent;
        }
        return true;
    }

    pub fn toggleDir(self: *FileTree, gpa: std.mem.Allocator, node_idx: usize) !void {
        if (node_idx >= self.nodes.items.len) return;
        if (!self.nodes.items[node_idx].is_dir) return;
        self.nodes.items[node_idx].expanded = !self.nodes.items[node_idx].expanded;
        try self.rebuildVisible(gpa);
    }

    pub fn resolveParentDir(self: *const FileTree, target: CreateTarget) ?usize {
        const idx = switch (target) {
            .root => return null,
            .node => |i| i,
            .selection => |sel_opt| sel_opt orelse return null,
        };
        if (idx >= self.nodes.items.len) return null;
        const n = self.nodes.items[idx];
        return if (n.is_dir) idx else n.parent;
    }

    pub fn expandAncestors(self: *FileTree, gpa: std.mem.Allocator, dir_idx: usize) !void {
        var changed = false;
        var cur: ?usize = dir_idx;
        while (cur) |idx| {
            if (idx >= self.nodes.items.len) break;
            if (self.nodes.items[idx].is_dir and !self.nodes.items[idx].expanded) {
                self.nodes.items[idx].expanded = true;
                changed = true;
            }
            cur = self.nodes.items[idx].parent;
        }
        if (changed) {
            try self.rebuildVisible(gpa);
        }
    }

    pub fn shouldSkipDir(name: []const u8) bool {
        return std.mem.eql(u8, name, ".git") or
            std.mem.eql(u8, name, ".zig-cache") or
            std.mem.eql(u8, name, "zig-out") or
            std.mem.eql(u8, name, "node_modules") or
            std.mem.eql(u8, name, ".pixi") or
            std.mem.eql(u8, name, "target") or
            std.mem.eql(u8, name, ".vs") or
            std.mem.eql(u8, name, "__pycache__");
    }
};

test "file tree expand collapse visibility" {
    const gpa = std.testing.allocator;
    var tree = FileTree.init();
    defer tree.deinit(gpa);

    try tree.setRoot(gpa, "C:\\proj");
    const src_idx = try tree.addNode(gpa, "src", "C:\\proj\\src", "src", true, 0, null);
    _ = try tree.addNode(gpa, "main.zig", "C:\\proj\\src\\main.zig", "src\\main.zig", false, 1, src_idx);
    _ = try tree.addNode(gpa, "README.md", "C:\\proj\\README.md", "README.md", false, 0, null);

    try tree.rebuildVisible(gpa);
    try std.testing.expectEqual(@as(usize, 3), tree.visible_indices.items.len);
    try std.testing.expectEqual(@as(usize, 2), tree.flat_files.items.len);

    try tree.toggleDir(gpa, src_idx);
    try std.testing.expectEqual(@as(usize, 2), tree.visible_indices.items.len);
}

test "file tree create target resolution and ancestor expansion" {
    const gpa = std.testing.allocator;
    var tree = FileTree.init();
    defer tree.deinit(gpa);

    try tree.setRoot(gpa, "C:\\proj");
    const src_idx = try tree.addNode(gpa, "src", "C:\\proj\\src", "src", true, 0, null);
    const sub_idx = try tree.addNode(gpa, "sub", "C:\\proj\\src\\sub", "src\\sub", true, 1, src_idx);
    const sub_file_idx = try tree.addNode(gpa, "a.zig", "C:\\proj\\src\\sub\\a.zig", "src\\sub\\a.zig", false, 2, sub_idx);
    const root_file_idx = try tree.addNode(gpa, "README.md", "C:\\proj\\README.md", "README.md", false, 0, null);

    // Explicit .root always resolves to null even if subfolders exist or are selected.
    try std.testing.expectEqual(@as(?usize, null), tree.resolveParentDir(.root));
    // Folder node resolves to itself.
    try std.testing.expectEqual(@as(?usize, sub_idx), tree.resolveParentDir(.{ .node = sub_idx }));
    // Nested file resolves to its parent folder.
    try std.testing.expectEqual(@as(?usize, sub_idx), tree.resolveParentDir(.{ .node = sub_file_idx }));
    // Root-level file resolves to null (workspace root).
    try std.testing.expectEqual(@as(?usize, null), tree.resolveParentDir(.{ .node = root_file_idx }));
    // Selection behaves identically when present or null.
    try std.testing.expectEqual(@as(?usize, sub_idx), tree.resolveParentDir(.{ .selection = sub_file_idx }));
    try std.testing.expectEqual(@as(?usize, null), tree.resolveParentDir(.{ .selection = null }));

    // Collapse src and sub, then expandAncestors(sub_idx) -> expands both and updates visible_indices.
    tree.nodes.items[src_idx].expanded = false;
    tree.nodes.items[sub_idx].expanded = false;
    try tree.rebuildVisible(gpa);
    try std.testing.expectEqual(@as(usize, 2), tree.visible_indices.items.len); // src, README.md

    try tree.expandAncestors(gpa, sub_idx);
    try std.testing.expect(tree.nodes.items[src_idx].expanded);
    try std.testing.expect(tree.nodes.items[sub_idx].expanded);
    try std.testing.expectEqual(@as(usize, 4), tree.visible_indices.items.len);
}
