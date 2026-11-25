const std = @import("std");
const platform = @import("../windows/platform.zig");
const FileTree = @import("../workspace/file_tree.zig").FileTree;
const Allocator = std.mem.Allocator;

/// Each thread owns one reference. Closing or replacing a workspace never waits
/// for directory I/O; only the UI thread may take a completed tree.
pub const ScanJob = struct {
    gpa: Allocator,
    tree: FileTree = .init(),
    refs: std.atomic.Value(u8) = .init(2),
    complete: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
    success: bool = false,
    wake_target: ?*anyopaque,

    pub fn start(gpa: Allocator, path: []const u8, wake_target: ?*anyopaque) !*ScanJob {
        const self = try gpa.create(ScanJob);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .wake_target = wake_target };
        errdefer self.tree.deinit(gpa);
        try self.tree.setRoot(gpa, path);
        const thread = try std.Thread.spawn(.{}, run, .{self});
        thread.detach();
        return self;
    }

    pub fn ready(self: *const ScanJob) bool {
        return self.complete.load(.acquire);
    }

    pub fn take(self: *ScanJob) ?FileTree {
        std.debug.assert(self.ready());
        if (!self.success) return null;
        const tree = self.tree;
        self.tree = .init();
        return tree;
    }

    pub fn cancel(self: *ScanJob) void {
        self.cancelled.store(true, .release);
        self.release();
    }

    pub fn release(self: *ScanJob) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            const gpa = self.gpa;
            self.tree.deinit(gpa);
            gpa.destroy(self);
        }
    }

    fn run(self: *ScanJob) void {
        defer self.release();
        self.success = blk: {
            walk(&self.tree, self.gpa, self.tree.root_path.?, "", 0, null, &self.cancelled) catch break :blk false;
            break :blk true;
        };
        self.complete.store(true, .release);
        if (self.wake_target) |target| {
            if (!self.cancelled.load(.acquire)) platform.c.sweep_window_post_workspace_index_done(target);
        }
    }
};

pub fn changeAffectsIndex(path: [*c]const u16, len: usize) callconv(.c) bool {
    return FileTree.changeAffectsIndex(path[0..len]);
}

pub fn scan(tree: *FileTree, gpa: Allocator, root: []const u8) !void {
    try walk(tree, gpa, root, "", 0, null, null);
}

fn walk(tree: *FileTree, gpa: Allocator, abs_dir: []const u8, rel_prefix: []const u8, depth: u16, parent: ?usize, cancelled: ?*const std.atomic.Value(bool)) !void {
    if (depth > FileTree.max_depth or tree.nodes.items.len > 4000) return;
    if (cancelled) |flag| if (flag.load(.acquire)) return error.Cancelled;

    var entries_ptr: ?[*]platform.DirEntry = null;
    var count: usize = 0;
    if (!platform.c.sweep_list_dir(abs_dir.ptr, abs_dir.len, @ptrCast(&entries_ptr), &count)) {
        if (parent == null) return error.WorkspaceReadFailed;
        return;
    }
    defer platform.c.sweep_free_dir_entries(entries_ptr, count);
    if (count == 0 or entries_ptr == null) return;

    const slice = entries_ptr.?[0..count];
    var dirs: std.ArrayList([]const u8) = .empty;
    defer dirs.deinit(gpa);
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(gpa);

    for (slice) |e| {
        if (e.name == null or e.name_len == 0) continue;
        const name = e.name[0..e.name_len];
        if (e.is_dir) {
            if (!FileTree.shouldSkipDir(name)) try dirs.append(gpa, name);
        } else {
            try files.append(gpa, name);
        }
    }

    const Less = struct {
        fn cmp(_: void, a: []const u8, b: []const u8) bool {
            return switch (std.ascii.orderIgnoreCase(a, b)) {
                .eq => std.mem.order(u8, a, b) == .lt,
                .lt => true,
                .gt => false,
            };
        }
    };
    std.mem.sort([]const u8, dirs.items, {}, Less.cmp);
    std.mem.sort([]const u8, files.items, {}, Less.cmp);

    var full_buf: [4096]u8 = undefined;
    const need_sep = abs_dir.len > 0 and abs_dir[abs_dir.len - 1] != '\\' and abs_dir[abs_dir.len - 1] != '/';
    const full_prefix_len = abs_dir.len + @as(usize, @intFromBool(need_sep));
    if (full_prefix_len >= full_buf.len) return;
    @memcpy(full_buf[0..abs_dir.len], abs_dir);
    if (need_sep) full_buf[abs_dir.len] = '\\';

    var rel_buf: [4096]u8 = undefined;
    const rel_prefix_len = if (rel_prefix.len == 0) 0 else rel_prefix.len + 1;
    if (rel_prefix.len > 0) {
        if (rel_prefix_len >= rel_buf.len) return;
        @memcpy(rel_buf[0..rel_prefix.len], rel_prefix);
        rel_buf[rel_prefix.len] = '\\';
    }

    for (dirs.items) |name| {
        if (tree.nodes.items.len > 4000) return;
        if (full_prefix_len + name.len > full_buf.len or rel_prefix_len + name.len > rel_buf.len) continue;
        @memcpy(full_buf[full_prefix_len .. full_prefix_len + name.len], name);
        const full = full_buf[0 .. full_prefix_len + name.len];
        @memcpy(rel_buf[rel_prefix_len .. rel_prefix_len + name.len], name);
        const rel = rel_buf[0 .. rel_prefix_len + name.len];
        const idx = try tree.addNode(gpa, name, full, rel, true, depth, parent);
        if (depth < FileTree.max_depth) try walk(tree, gpa, full, rel, depth + 1, idx, cancelled);
    }

    for (files.items) |name| {
        if (tree.nodes.items.len > 4000) return;
        if (full_prefix_len + name.len > full_buf.len or rel_prefix_len + name.len > rel_buf.len) continue;
        @memcpy(full_buf[full_prefix_len .. full_prefix_len + name.len], name);
        const full = full_buf[0 .. full_prefix_len + name.len];
        @memcpy(rel_buf[rel_prefix_len .. rel_prefix_len + name.len], name);
        const rel = rel_buf[0 .. rel_prefix_len + name.len];
        _ = try tree.addNode(gpa, name, full, rel, false, depth, parent);
    }
}
