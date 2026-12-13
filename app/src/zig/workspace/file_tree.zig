const std = @import("std");
const fuzzy = @import("fuzzy.zig");
const Language = @import("../editor/syntax.zig").Language;

pub const RankedFile = struct {
    node_idx: usize,
    score: i32,

    fn better(_: void, a: RankedFile, b: RankedFile) bool {
        // Files enter flat_files in node order; retain that order for equal scores.
        return if (a.score == b.score) a.node_idx < b.node_idx else a.score > b.score;
    }

    fn siftDown(heap: []RankedFile, start: usize) void {
        const entry = heap[start];
        var idx = start;
        while (idx < heap.len / 2) {
            var child = idx * 2 + 1;
            if (child + 1 < heap.len and better({}, heap[child], heap[child + 1])) child += 1;
            if (!better({}, entry, heap[child])) break;
            heap[idx] = heap[child];
            idx = child;
        }
        heap[idx] = entry;
    }
};

pub const CreateTarget = union(enum) {
    root,
    node: usize,
    selection: ?usize,
};

pub const FileIcon = enum {
    plain,
    zig,
    c,
    cpp,
    csharp,
    rust,
    go,
    js,
    ts,
    python,
    java,
    kotlin,
    lua,
    json,
    toml,
    markup,
    css,
    svelte,
    markdown,
    shell,
    hlsl,

    fn fromName(name: []const u8) FileIcon {
        const ext = std.fs.path.extension(name);
        const eq = std.ascii.eqlIgnoreCase;
        return switch (Language.fromPath(name)) {
            .c_cpp => if (eq(ext, ".cs")) .csharp else if (eq(ext, ".c") or eq(ext, ".h")) .c else .cpp,
            .ts_js => if (eq(ext, ".ts") or eq(ext, ".tsx") or eq(ext, ".mts") or eq(ext, ".cts")) .ts else .js,
            .html_css => if (eq(ext, ".css") or eq(ext, ".scss") or eq(ext, ".less")) .css else .markup,
            .java => if (eq(ext, ".java")) .java else .kotlin,
            .json => if (eq(ext, ".toml")) .toml else .json,
            .jsonc => .json,
            inline else => |lang| @field(FileIcon, @tagName(lang)),
        };
    }
};

test "tree icons distinguish languages sharing a syntax highlighter" {
    try std.testing.expectEqual(FileIcon.ts, FileIcon.fromName("app.TSX"));
    try std.testing.expectEqual(FileIcon.js, FileIcon.fromName("app.jsx"));
    try std.testing.expectEqual(FileIcon.cpp, FileIcon.fromName("main.hpp"));
    try std.testing.expectEqual(FileIcon.csharp, FileIcon.fromName("Main.cs"));
    try std.testing.expectEqual(FileIcon.css, FileIcon.fromName("theme.scss"));
    try std.testing.expectEqual(FileIcon.shell, FileIcon.fromName("Dockerfile"));
    try std.testing.expectEqual(FileIcon.plain, FileIcon.fromName("LICENSE"));
}

pub const TreeNode = struct {
    name: []const u8,
    full_path: []u8,
    rel_path: []const u8,
    is_dir: bool,
    expanded: bool,
    icon: FileIcon = .plain,
    depth: u16,
    parent: ?usize,
};

pub const FileTree = struct {
    pub const max_depth = 8;
    const ignored_dirs = .{ ".git", ".zig-cache", "zig-out", "node_modules", ".pixi", "target", ".vs", "__pycache__" };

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
        const copy = try gpa.dupe(u8, root);
        self.clear(gpa);
        self.root_path = copy;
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
            .icon = if (is_dir) .plain else FileIcon.fromName(name_c),
            .full_path = full_c,
            .rel_path = rel_c,
            .is_dir = is_dir,
            .expanded = false,
            .depth = depth,
            .parent = parent,
        });
        if (!is_dir) self.flat_files.appendAssumeCapacity(idx);
        return idx;
    }

    pub fn rankFiles(self: *const FileTree, query: []const u8, storage: []RankedFile) []RankedFile {
        const files = self.flat_files.items;
        const limit = @min(storage.len, files.len);
        if (limit == 0) return storage[0..0];
        const best = storage[0..limit];
        if (query.len == 0) {
            for (best, files[0..limit]) |*entry, idx| entry.* = .{ .node_idx = idx, .score = 0 };
            return best;
        }

        // Keep the worst retained result at the root so most matches need only one comparison.
        var len: usize = 0;
        for (files) |idx| {
            const node = &self.nodes.items[idx];
            const score = fuzzy.matchScoreWithBasename(query, node.rel_path, node.rel_path.len - node.name.len) orelse continue;
            const entry: RankedFile = .{ .node_idx = idx, .score = score };
            if (len < limit) {
                best[len] = entry;
                len += 1;
                if (len == limit and limit < files.len) {
                    var parent = len / 2;
                    while (parent > 0) {
                        parent -= 1;
                        RankedFile.siftDown(best, parent);
                    }
                }
            } else if (RankedFile.better({}, entry, best[0])) {
                best[0] = entry;
                RankedFile.siftDown(best, 0);
            }
        }
        std.mem.sortUnstable(RankedFile, best[0..len], {}, RankedFile.better);
        return best[0..len];
    }

    pub fn rebuildVisible(self: *FileTree, gpa: std.mem.Allocator) !void {
        self.visible_indices.clearRetainingCapacity();
        for (self.nodes.items, 0..) |node, idx| {
            if (self.isNodeVisible(node)) {
                try self.visible_indices.append(gpa, idx);
            }
        }
    }

    pub fn visibleSelection(self: *const FileTree, selection: ?usize) ?usize {
        var visible = selection orelse return null;
        if (visible >= self.nodes.items.len) return null;
        var cur = self.nodes.items[visible].parent;
        while (cur) |idx| {
            const parent = self.nodes.items[idx];
            if (!parent.expanded) visible = idx;
            cur = parent.parent;
        }
        return visible;
    }

    pub fn isNodeVisible(self: *const FileTree, node: TreeNode) bool {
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

    /// Places new folders at the top of `parent_node`'s children and new files
    /// right after all subfolders (and their expanded descendants), matching VS Code.
    pub fn inlineInsertVisibleIndex(self: *const FileTree, parent_node: ?usize, is_dir: bool) usize {
        var start_vis: usize = 0;
        var target_depth: u16 = 0;
        if (parent_node) |pid| {
            if (pid >= self.nodes.items.len) return 0;
            target_depth = self.nodes.items[pid].depth + 1;
            var found = false;
            for (self.visible_indices.items, 0..) |nidx, vi| {
                if (nidx == pid) {
                    start_vis = vi + 1;
                    found = true;
                    break;
                }
            }
            if (!found) return 0;
        }
        if (is_dir) return start_vis;

        var pos = start_vis;
        while (pos < self.visible_indices.items.len) : (pos += 1) {
            const node = self.nodes.items[self.visible_indices.items[pos]];
            if (node.depth < target_depth) break;
            if (node.depth == target_depth and !node.is_dir) break;
        }
        return pos;
    }

    pub fn sameStructure(self: *const FileTree, other: *const FileTree) bool {
        if (self.nodes.items.len != other.nodes.items.len) return false;
        for (self.nodes.items, other.nodes.items) |a, b| {
            if (a.is_dir != b.is_dir or !std.mem.eql(u8, a.rel_path, b.rel_path)) return false;
        }
        return true;
    }

    pub fn inheritView(self: *FileTree, gpa: std.mem.Allocator, previous: *const FileTree, selection: ?usize, extra_expand_rel: ?[]const u8) !?usize {
        var dirs: std.StringHashMapUnmanaged(bool) = .empty;
        defer dirs.deinit(gpa);
        for (previous.nodes.items) |node| {
            if (node.is_dir) try dirs.put(gpa, node.rel_path, node.expanded);
        }
        const selected = if (selection) |idx| previous.nodes.items[idx] else null;
        var next_selection: ?usize = null;
        for (self.nodes.items, 0..) |*node, idx| {
            if (selected) |old| {
                if (node.is_dir == old.is_dir and std.mem.eql(u8, node.rel_path, old.rel_path)) next_selection = idx;
            }
            if (!node.is_dir) continue;
            node.expanded = dirs.get(node.rel_path) orelse node.expanded;
            if (extra_expand_rel) |rel| {
                if (std.mem.eql(u8, rel, node.rel_path) or
                    (rel.len > node.rel_path.len and std.mem.startsWith(u8, rel, node.rel_path) and
                        (rel[node.rel_path.len] == '\\' or rel[node.rel_path.len] == '/')))
                {
                    node.expanded = true;
                }
            }
        }
        try self.rebuildVisible(gpa);
        return self.visibleSelection(next_selection);
    }

    pub fn shouldSkipDir(name: []const u8) bool {
        inline for (ignored_dirs) |dir| {
            if (std.mem.eql(u8, name, dir)) return true;
        }
        return false;
    }

    pub fn changeAffectsIndex(relative_path: []const u16) bool {
        var start: usize = 0;
        var depth: usize = 0;
        for (relative_path, 0..) |c, i| {
            if (c != '\\') continue;
            depth += 1;
            if (depth > max_depth) return false;
            inline for (ignored_dirs) |dir| {
                if (std.mem.eql(u16, relative_path[start..i], std.unicode.utf8ToUtf16LeStringLiteral(dir))) return false;
            }
            start = i + 1;
        }
        // Ignore Sweep's transient `<GUID>.tmp` staging files so saving never rescans the tree.
        if (isAtomicSaveTempName(relative_path[start..])) return false;
        // The notification does not distinguish files from directories in the final component.
        return true;
    }

    fn isAtomicSaveTempName(name: []const u16) bool {
        // StringFromGUID2 + ".tmp": `{XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX}.tmp` (42 code units).
        if (name.len != 42 or name[0] != '{' or name[37] != '}') return false;
        if (!std.mem.eql(u16, name[38..42], std.unicode.utf8ToUtf16LeStringLiteral(".tmp"))) return false;
        for (name[1..37], 0..) |ch, idx| {
            if (idx == 8 or idx == 13 or idx == 18 or idx == 23) {
                if (ch != '-') return false;
            } else {
                const is_hex = (ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f') or (ch >= 'A' and ch <= 'F');
                if (!is_hex) return false;
            }
        }
        return true;
    }
};

pub const Selection = struct {
    primary: ?usize = null,
    anchor: ?usize = null,
    items: std.ArrayList(usize) = .empty,

    pub fn deinit(self: *Selection, gpa: std.mem.Allocator) void {
        self.items.deinit(gpa);
        self.* = .{};
    }

    pub fn clear(self: *Selection) void {
        self.items.clearRetainingCapacity();
        self.primary = null;
        self.anchor = null;
    }

    pub fn count(self: *const Selection) usize {
        return self.items.items.len;
    }

    pub fn isEmpty(self: *const Selection) bool {
        return self.items.items.len == 0;
    }

    fn cmpUsize(key: usize, item: usize) std.math.Order {
        return std.math.order(key, item);
    }

    fn sortAndDedup(self: *Selection) void {
        if (self.items.items.len <= 1) return;
        std.mem.sortUnstable(usize, self.items.items, {}, std.sort.asc(usize));
        var write: usize = 1;
        for (self.items.items[1..]) |val| {
            if (val != self.items.items[write - 1]) {
                self.items.items[write] = val;
                write += 1;
            }
        }
        self.items.items.len = write;
    }

    fn insertSorted(self: *Selection, gpa: std.mem.Allocator, node_idx: usize) !void {
        const pos = std.sort.lowerBound(usize, self.items.items, node_idx, cmpUsize);
        if (pos < self.items.items.len and self.items.items[pos] == node_idx) return;
        try self.items.insert(gpa, pos, node_idx);
    }

    pub fn contains(self: *const Selection, node_idx: usize) bool {
        return std.sort.binarySearch(usize, self.items.items, node_idx, cmpUsize) != null;
    }

    pub fn setSingle(self: *Selection, gpa: std.mem.Allocator, node_idx: usize) !void {
        try self.items.ensureTotalCapacity(gpa, 1);
        self.items.clearRetainingCapacity();
        self.items.appendAssumeCapacity(node_idx);
        self.primary = node_idx;
        self.anchor = node_idx;
    }

    pub fn add(self: *Selection, gpa: std.mem.Allocator, node_idx: usize) !void {
        try self.insertSorted(gpa, node_idx);
        self.primary = node_idx;
        if (self.anchor == null) self.anchor = node_idx;
    }

    pub fn toggle(self: *Selection, gpa: std.mem.Allocator, node_idx: usize) !void {
        const pos = std.sort.lowerBound(usize, self.items.items, node_idx, cmpUsize);
        if (pos < self.items.items.len and self.items.items[pos] == node_idx) {
            _ = self.items.orderedRemove(pos);
            if (self.primary == node_idx) {
                self.primary = if (self.items.items.len > 0) self.items.items[self.items.items.len - 1] else null;
            }
            if (self.anchor == node_idx) {
                self.anchor = self.primary;
            }
        } else {
            try self.items.insert(gpa, pos, node_idx);
            self.primary = node_idx;
            self.anchor = node_idx;
        }
    }

    pub fn selectRange(self: *Selection, gpa: std.mem.Allocator, tree: *const FileTree, target_node: usize, additive: bool) !void {
        const vis = tree.visible_indices.items;
        const target_vis = std.mem.indexOfScalar(usize, vis, target_node) orelse return;
        const anchor_node = self.anchor orelse self.primary;
        const anchor_vis = if (anchor_node) |a| std.mem.indexOfScalar(usize, vis, a) else null;
        if (anchor_vis == null) {
            if (additive) try self.add(gpa, target_node) else try self.setSingle(gpa, target_node);
            return;
        }
        const lo = @min(anchor_vis.?, target_vis);
        const hi = @max(anchor_vis.?, target_vis);
        if (!additive) {
            self.items.clearRetainingCapacity();
        }
        try self.items.appendSlice(gpa, vis[lo .. hi + 1]);
        self.sortAndDedup();
        self.anchor = anchor_node;
        self.primary = target_node;
    }

    pub fn selectAllVisible(self: *Selection, gpa: std.mem.Allocator, tree: *const FileTree) !void {
        const vis = tree.visible_indices.items;
        self.items.clearRetainingCapacity();
        if (vis.len == 0) {
            self.primary = null;
            self.anchor = null;
            return;
        }
        try self.items.appendSlice(gpa, vis);
        self.sortAndDedup();
        if (self.primary == null or !self.contains(self.primary.?)) {
            self.primary = vis[vis.len - 1];
        }
        self.anchor = vis[0];
    }

    pub fn collapseToSingle(self: *Selection, gpa: std.mem.Allocator) void {
        if (self.items.items.len > 1) {
            if (self.primary) |p| self.setSingle(gpa, p) catch {};
        }
    }

    pub fn pruneHidden(self: *Selection, gpa: std.mem.Allocator, tree: *const FileTree) !void {
        var write_idx: usize = 0;
        for (self.items.items) |idx| {
            if (idx < tree.nodes.items.len and tree.isNodeVisible(tree.nodes.items[idx])) {
                self.items.items[write_idx] = idx;
                write_idx += 1;
            }
        }
        self.items.items.len = write_idx;

        const primary_valid = if (self.primary) |p|
            p < tree.nodes.items.len and tree.isNodeVisible(tree.nodes.items[p])
        else
            false;
        if (!primary_valid) {
            const mapped = tree.visibleSelection(self.primary);
            if (self.items.items.len == 0) {
                if (mapped) |m| {
                    try self.setSingle(gpa, m);
                    return;
                }
            }
            self.primary = if (self.items.items.len > 0) self.items.items[self.items.items.len - 1] else null;
        }

        const anchor_valid = if (self.anchor) |a|
            a < tree.nodes.items.len and tree.isNodeVisible(tree.nodes.items[a])
        else
            false;
        if (!anchor_valid) {
            self.anchor = self.primary;
        }
    }

    pub fn remapAfterRefresh(self: *Selection, gpa: std.mem.Allocator, previous: *const FileTree, next: *const FileTree) !void {
        var by_rel: std.StringHashMapUnmanaged(usize) = .empty;
        defer by_rel.deinit(gpa);
        try by_rel.ensureTotalCapacity(gpa, @intCast(next.nodes.items.len));
        for (next.nodes.items, 0..) |node, idx| {
            by_rel.putAssumeCapacity(node.rel_path, idx);
        }

        const Lookup = struct {
            fn find(prev: *const FileTree, nxt: *const FileTree, map: *const std.StringHashMapUnmanaged(usize), old_opt: ?usize) ?usize {
                const old_idx = old_opt orelse return null;
                if (old_idx >= prev.nodes.items.len) return null;
                const old_node = prev.nodes.items[old_idx];
                const new_idx = map.get(old_node.rel_path) orelse return null;
                if (nxt.nodes.items[new_idx].is_dir != old_node.is_dir) return null;
                return new_idx;
            }
        };

        var remapped: std.ArrayList(usize) = .empty;
        defer remapped.deinit(gpa);
        for (self.items.items) |old_idx| {
            if (Lookup.find(previous, next, &by_rel, old_idx)) |new_idx| {
                try remapped.append(gpa, new_idx);
            }
        }
        std.mem.swap(std.ArrayList(usize), &self.items, &remapped);
        self.sortAndDedup();

        self.primary = Lookup.find(previous, next, &by_rel, self.primary);
        self.anchor = Lookup.find(previous, next, &by_rel, self.anchor);
        try self.pruneHidden(gpa, next);
    }

    pub fn collectVisible(self: *const Selection, gpa: std.mem.Allocator, tree: *const FileTree, out: *std.ArrayList(usize)) !void {
        out.clearRetainingCapacity();
        for (tree.visible_indices.items) |idx| {
            if (self.contains(idx)) try out.append(gpa, idx);
        }
    }

    pub fn collectTopLevelVisible(self: *const Selection, gpa: std.mem.Allocator, tree: *const FileTree, out: *std.ArrayList(usize)) !void {
        out.clearRetainingCapacity();
        for (tree.visible_indices.items) |idx| {
            if (!self.contains(idx)) continue;
            var has_selected_ancestor = false;
            var cur = tree.nodes.items[idx].parent;
            while (cur) |p_idx| {
                if (self.contains(p_idx)) {
                    has_selected_ancestor = true;
                    break;
                }
                cur = tree.nodes.items[p_idx].parent;
            }
            if (!has_selected_ancestor) try out.append(gpa, idx);
        }
    }
};

/// Reject names that Win32 would normalize or interpret as something other than a file.
pub fn isSafeRelativeName(name: []const u8, allow_subpaths: bool) bool {
    if (!std.unicode.utf8ValidateSlice(name)) return false;
    if (!allow_subpaths and std.mem.indexOfAny(u8, name, "/\\") != null) return false;
    var it = std.mem.splitAny(u8, name, "/\\");
    while (it.next()) |seg| {
        if (seg.len == 0 or seg[seg.len - 1] == '.' or seg[seg.len - 1] == ' ') return false;
        if (std.mem.indexOfAny(u8, seg, "<>:\"|?*") != null) return false;
        for (seg) |ch| if (ch < 32) return false;

        const dot = std.mem.indexOfScalar(u8, seg, '.') orelse seg.len;
        const stem = std.mem.trimEnd(u8, seg[0..dot], " ");
        for ([_][]const u8{ "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$" }) |device| {
            if (std.ascii.eqlIgnoreCase(stem, device)) return false;
        }
        if (stem.len > 3 and (std.ascii.eqlIgnoreCase(stem[0..3], "COM") or std.ascii.eqlIgnoreCase(stem[0..3], "LPT"))) {
            const suffix = stem[3..];
            if (suffix.len == 1 and suffix[0] >= '1' and suffix[0] <= '9') return false;
            for ([_][]const u8{ "¹", "²", "³" }) |digit| {
                if (std.mem.eql(u8, suffix, digit)) return false;
            }
        }
    }
    return true;
}

test "file ranking matches stable full sort at and beyond the result cap" {
    const gpa = std.testing.allocator;
    var tree = FileTree.init();
    defer tree.deinit(gpa);

    const src = try tree.addNode(gpa, "src", "C:\\p\\src", "src", true, 0, null);
    for (0..400) |i| {
        var path_buf: [64]u8 = undefined;
        const stem = if (i < 200) "zfoo" else if (i % 2 == 0) "Foo" else "foo";
        const path = try std.fmt.bufPrint(&path_buf, "C:\\p\\src\\{s}{d:0>3}.zig", .{ stem, i });
        _ = try tree.addNode(gpa, path[9..], path, path[5..], false, 1, src);
    }

    const ScoreOnly = struct {
        fn less(_: void, a: RankedFile, b: RankedFile) bool {
            return a.score > b.score;
        }
    };
    for ([_][]const u8{ "", "foo", "Foo", "src\\f", "o0", "00.zig", "no match" }) |query| {
        var reference: std.ArrayList(RankedFile) = .empty;
        defer reference.deinit(gpa);
        for (tree.flat_files.items) |idx| {
            const score = fuzzy.matchScore(query, tree.nodes.items[idx].rel_path) orelse continue;
            try reference.append(gpa, .{ .node_idx = idx, .score = score });
        }
        std.mem.sort(RankedFile, reference.items, {}, ScoreOnly.less);

        var storage: [401]RankedFile = undefined;
        for ([_]usize{ 0, 1, 2, 128, 400, storage.len }) |cap| {
            const expected = reference.items[0..@min(reference.items.len, cap)];
            try std.testing.expectEqualSlices(RankedFile, expected, tree.rankFiles(query, storage[0..cap]));
        }
    }
}

test "file tree expand collapse visibility" {
    const gpa = std.testing.allocator;
    var tree = FileTree.init();
    defer tree.deinit(gpa);

    try tree.setRoot(gpa, "C:\\proj");
    const src_idx = try tree.addNode(gpa, "src", "C:\\proj\\src", "src", true, 0, null);
    const main_idx = try tree.addNode(gpa, "main.zig", "C:\\proj\\src\\main.zig", "src\\main.zig", false, 1, src_idx);
    const readme_idx = try tree.addNode(gpa, "README.md", "C:\\proj\\README.md", "README.md", false, 0, null);

    try tree.rebuildVisible(gpa);
    try std.testing.expectEqualSlices(usize, &.{ src_idx, readme_idx }, tree.visible_indices.items);
    try std.testing.expectEqual(@as(usize, 2), tree.flat_files.items.len);

    try tree.toggleDir(gpa, src_idx);
    try std.testing.expectEqualSlices(usize, &.{ src_idx, main_idx, readme_idx }, tree.visible_indices.items);
    try tree.toggleDir(gpa, src_idx);
    try std.testing.expectEqualSlices(usize, &.{ src_idx, readme_idx }, tree.visible_indices.items);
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

    try std.testing.expect(!tree.nodes.items[sub_idx].expanded);
    try tree.rebuildVisible(gpa);
    try std.testing.expectEqual(@as(usize, 2), tree.visible_indices.items.len); // src, README.md

    try tree.expandAncestors(gpa, sub_idx);
    try std.testing.expect(tree.nodes.items[src_idx].expanded);
    try std.testing.expect(tree.nodes.items[sub_idx].expanded);
    try std.testing.expectEqual(@as(usize, 4), tree.visible_indices.items.len);
}

test "refreshed file tree inherits live view state by path" {
    const gpa = std.testing.allocator;
    var previous: FileTree = .init();
    defer previous.deinit(gpa);
    var next: FileTree = .init();
    defer next.deinit(gpa);

    const src = try previous.addNode(gpa, "src", "C:\\proj\\src", "src", true, 0, null);
    const nested = try previous.addNode(gpa, "nested", "C:\\proj\\src\\nested", "src\\nested", true, 1, src);
    previous.nodes.items[nested].expanded = true;
    const selected = try previous.addNode(gpa, "file", "C:\\proj\\file", "file", false, 0, null);
    const removed = try previous.addNode(gpa, "removed", "C:\\proj\\removed", "removed", false, 0, null);

    const added = try next.addNode(gpa, "added", "C:\\proj\\added", "added", true, 0, null);
    const next_src = try next.addNode(gpa, "src", "C:\\proj\\src", "src", true, 0, null);
    const next_nested = try next.addNode(gpa, "nested", "C:\\proj\\src\\nested", "src\\nested", true, 1, next_src);
    const child = try next.addNode(gpa, "child", "C:\\proj\\src\\nested\\child", "src\\nested\\child", false, 2, next_nested);
    const next_selected = try next.addNode(gpa, "file", "C:\\proj\\file", "file", false, 0, null);

    try std.testing.expect(!previous.sameStructure(&next));
    try std.testing.expectEqual(@as(?usize, next_selected), try next.inheritView(gpa, &previous, selected, null));
    try std.testing.expect(!next.nodes.items[added].expanded);
    try std.testing.expect(!next.nodes.items[next_src].expanded);
    try std.testing.expect(next.nodes.items[next_nested].expanded);
    try std.testing.expectEqualSlices(usize, &.{ added, next_src, next_selected }, next.visible_indices.items);
    try std.testing.expectEqual(@as(?usize, next_src), next.visibleSelection(child));
    try std.testing.expectEqual(@as(?usize, null), try next.inheritView(gpa, &previous, removed, "src\\nested"));
    try std.testing.expectEqual(@as(?usize, child), next.visibleSelection(child));
    try std.testing.expectEqualSlices(usize, &.{ added, next_src, next_nested, child, next_selected }, next.visible_indices.items);
}

test "workspace notifications filter ignored ancestors and out-of-depth entries" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    try std.testing.expect(FileTree.changeAffectsIndex(wide("nowy folder\\żółć.txt")));
    try std.testing.expect(FileTree.changeAffectsIndex(wide(".git"))); // May be a file (e.g. a Git worktree).
    try std.testing.expect(!FileTree.changeAffectsIndex(wide("src\\node_modules\\pkg\\index.js")));
    try std.testing.expect(!FileTree.changeAffectsIndex(wide(".git\\objects\\pack")));
    try std.testing.expect(FileTree.changeAffectsIndex(wide("1\\2\\3\\4\\5\\6\\7\\8\\file")));
    try std.testing.expect(!FileTree.changeAffectsIndex(wide("1\\2\\3\\4\\5\\6\\7\\8\\9\\file")));
    try std.testing.expect(!FileTree.changeAffectsIndex(wide("{12345678-1234-1234-1234-123456789abc}.tmp")));
    try std.testing.expect(!FileTree.changeAffectsIndex(wide("src\\{12345678-1234-1234-1234-123456789ABC}.tmp")));
    try std.testing.expect(FileTree.changeAffectsIndex(wide("src\\notes.tmp")));
    try std.testing.expect(FileTree.changeAffectsIndex(wide("{short}.tmp")));
}

test "isSafeRelativeName blocks workspace-escaping paths" {
    try std.testing.expect(isSafeRelativeName("main.zig", false));
    try std.testing.expect(isSafeRelativeName("sub/main.zig", true));
    try std.testing.expect(isSafeRelativeName("sub\\nested\\main.zig", true));
    try std.testing.expect(!isSafeRelativeName("sub/main.zig", false));
    try std.testing.expect(!isSafeRelativeName("", true));
    try std.testing.expect(!isSafeRelativeName(".", true));
    try std.testing.expect(!isSafeRelativeName("..", true));
    try std.testing.expect(!isSafeRelativeName("..\\outside.txt", true));
    try std.testing.expect(!isSafeRelativeName("sub/../../outside.txt", true));
    try std.testing.expect(!isSafeRelativeName("/etc/passwd", true));
    try std.testing.expect(!isSafeRelativeName("\\Windows\\win.ini", true));
    try std.testing.expect(!isSafeRelativeName("C:\\evil.txt", true));
    try std.testing.expect(!isSafeRelativeName("C:rel.txt", true));
    try std.testing.expect(!isSafeRelativeName("sub//file.zig", true));
}

test "sidebar names reject Win32 aliases and invalid components" {
    for ([_][]const u8{ "sub/file.txt:stream", "sub/file.", "sub /file", "sub/.. /file", "a?b", "a\nb", "nul.txt", "sub/COM¹.log", "Lpt9" }) |name| {
        try std.testing.expect(!isSafeRelativeName(name, true));
    }
    for ([_][]const u8{ ".gitignore", "not NUL.txt", "COM10.log", "nowy folder/żółć.txt" }) |name| {
        try std.testing.expect(isSafeRelativeName(name, true));
    }
}

test "inlineInsertVisibleIndex places new files after subfolders and new folders at top" {
    const gpa = std.testing.allocator;
    var tree = FileTree.init();
    defer tree.deinit(gpa);

    const app_dir = try tree.addNode(gpa, "app", "C:\\p\\app", "app", true, 0, null);
    const src_dir = try tree.addNode(gpa, "src", "C:\\p\\app\\src", "app\\src", true, 1, app_dir);
    _ = try tree.addNode(gpa, "main.zig", "C:\\p\\app\\src\\main.zig", "app\\src\\main.zig", false, 2, src_dir);
    _ = try tree.addNode(gpa, "build.zig", "C:\\p\\app\\build.zig", "app\\build.zig", false, 1, app_dir);
    const docs_dir = try tree.addNode(gpa, "docs", "C:\\p\\docs", "docs", true, 0, null);
    _ = try tree.addNode(gpa, "README.md", "C:\\p\\README.md", "README.md", false, 0, null);

    try tree.expandAncestors(gpa, src_dir);
    // visible: [0: app, 1: src, 2: main.zig, 3: build.zig, 4: docs, 5: README.md]
    try std.testing.expectEqual(@as(usize, 0), tree.inlineInsertVisibleIndex(null, true));
    try std.testing.expectEqual(@as(usize, 5), tree.inlineInsertVisibleIndex(null, false));
    try std.testing.expectEqual(@as(usize, 1), tree.inlineInsertVisibleIndex(app_dir, true));
    try std.testing.expectEqual(@as(usize, 3), tree.inlineInsertVisibleIndex(app_dir, false));
    try std.testing.expectEqual(@as(usize, 5), tree.inlineInsertVisibleIndex(docs_dir, false));
}

test "sidebar multi-selection range, toggle, prune, refresh remap, and top-level deduplication" {
    const gpa = std.testing.allocator;
    var tree = FileTree.init();
    defer tree.deinit(gpa);

    const dir_a = try tree.addNode(gpa, "a", "C:\\p\\a", "a", true, 0, null);
    const file_a1 = try tree.addNode(gpa, "a1.zig", "C:\\p\\a\\a1.zig", "a\\a1.zig", false, 1, dir_a);
    const file_a2 = try tree.addNode(gpa, "a2.zig", "C:\\p\\a\\a2.zig", "a\\a2.zig", false, 1, dir_a);
    const file_b = try tree.addNode(gpa, "b.zig", "C:\\p\\b.zig", "b.zig", false, 0, null);
    const file_c = try tree.addNode(gpa, "c.zig", "C:\\p\\c.zig", "c.zig", false, 0, null);
    try tree.expandAncestors(gpa, dir_a);

    var sel: Selection = .{};
    defer sel.deinit(gpa);

    // Single selection and forward/backward range keeping anchor.
    try sel.setSingle(gpa, file_a1);
    try std.testing.expectEqual(@as(?usize, file_a1), sel.primary);
    try std.testing.expectEqual(@as(?usize, file_a1), sel.anchor);

    try sel.selectRange(gpa, &tree, file_b, false);
    try std.testing.expectEqualSlices(usize, &.{ file_a1, file_a2, file_b }, sel.items.items);
    try std.testing.expectEqual(@as(?usize, file_b), sel.primary);
    try std.testing.expectEqual(@as(?usize, file_a1), sel.anchor);

    // Backward range from same anchor re-anchors cleanly.
    try sel.selectRange(gpa, &tree, dir_a, false);
    try std.testing.expectEqualSlices(usize, &.{ dir_a, file_a1 }, sel.items.items);
    try std.testing.expectEqual(@as(?usize, dir_a), sel.primary);
    try std.testing.expectEqual(@as(?usize, file_a1), sel.anchor);

    // Ctrl+click toggles items and updates primary when primary is toggled off.
    try sel.toggle(gpa, file_c);
    try std.testing.expectEqual(@as(usize, 3), sel.count());
    try std.testing.expectEqual(@as(?usize, file_c), sel.primary);
    try sel.toggle(gpa, file_c);
    try std.testing.expectEqual(@as(usize, 2), sel.count());
    try std.testing.expectEqual(@as(?usize, file_a1), sel.primary);

    // Additive Ctrl+Shift range keeps existing selection and adds the new range.
    try sel.selectRange(gpa, &tree, file_c, true);
    try std.testing.expect(sel.contains(dir_a));
    try std.testing.expect(sel.contains(file_a1));
    try std.testing.expect(sel.contains(file_a2));
    try std.testing.expect(sel.contains(file_b));
    try std.testing.expect(sel.contains(file_c));

    // Top-level visible deduplicates children when parent dir is also selected.
    var top_level: std.ArrayList(usize) = .empty;
    defer top_level.deinit(gpa);
    try sel.collectTopLevelVisible(gpa, &tree, &top_level);
    try std.testing.expectEqualSlices(usize, &.{ dir_a, file_b, file_c }, top_level.items);

    // Collapsing dir_a prunes hidden children.
    try tree.toggleDir(gpa, dir_a);
    try sel.pruneHidden(gpa, &tree);
    try std.testing.expectEqualSlices(usize, &.{ dir_a, file_b, file_c }, sel.items.items);

    // Escape collapse-to-single keeps primary.
    sel.collapseToSingle(gpa);
    try std.testing.expectEqual(@as(usize, 1), sel.count());
    try std.testing.expectEqual(sel.primary.?, sel.items.items[0]);

    // Select all visible and remap after tree refresh.
    try sel.selectAllVisible(gpa, &tree);
    try std.testing.expectEqualSlices(usize, &.{ dir_a, file_b, file_c }, sel.items.items);

    var next = FileTree.init();
    defer next.deinit(gpa);
    const n_added = try next.addNode(gpa, "0.zig", "C:\\p\\0.zig", "0.zig", false, 0, null);
    const n_dir_a = try next.addNode(gpa, "a", "C:\\p\\a", "a", true, 0, null);
    _ = try next.addNode(gpa, "a1.zig", "C:\\p\\a\\a1.zig", "a\\a1.zig", false, 1, n_dir_a);
    // file_b removed in next; file_c retained.
    const n_file_c = try next.addNode(gpa, "c.zig", "C:\\p\\c.zig", "c.zig", false, 0, null);
    _ = try next.inheritView(gpa, &tree, sel.primary, null);
    try sel.remapAfterRefresh(gpa, &tree, &next);
    try std.testing.expect(!sel.contains(n_added));
    try std.testing.expectEqualSlices(usize, &.{ n_dir_a, n_file_c }, sel.items.items);
}
