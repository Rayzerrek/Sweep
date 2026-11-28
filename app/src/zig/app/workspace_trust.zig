const std = @import("std");
const builtin = @import("builtin");
const platform = if (builtin.is_test) struct {} else @import("../windows/platform.zig");
const Allocator = std.mem.Allocator;
const max_bytes = 1024 * 1024;
const max_path_bytes = 4096;
const Stored = struct { version: u32, folders: []const []const u8 };

pub const PathBuffer = [max_path_bytes]u8;
pub const Paths = struct {
    folder: PathBuffer = undefined,
    file: PathBuffer = undefined,
};

pub const Authorization = struct {
    folder: []const u8,
    path: []const u8,
};

pub const Store = struct {
    folders: std.ArrayList([]const u8) = .empty,
    loaded: bool = true,

    pub fn ensureLoaded(self: *Store, gpa: Allocator) void {
        if (self.loaded) return;
        // A failed load stays restricted, as it does with an empty store.
        self.* = if (builtin.is_test) .{} else load(gpa) catch .{};
    }

    pub fn load(gpa: Allocator) !Store {
        comptime {
            std.debug.assert(max_bytes == platform.c.SWEEP_WORKSPACE_TRUST_MAX_BYTES);
            std.debug.assert(max_path_bytes == platform.c.SWEEP_WORKSPACE_TRUST_PATH_BYTES);
        }
        var ptr: [*c]u8 = null;
        var len: usize = 0;
        switch (platform.c.sweep_read_workspace_trust(&ptr, &len)) {
            0 => return .{},
            1 => {},
            else => return error.TrustReadFailed,
        }
        defer platform.c.sweep_free_buffer(ptr);
        const parsed = try decode(gpa, ptr[0..len]);
        defer parsed.deinit();
        var store: Store = .{};
        errdefer store.deinit(gpa);
        for (parsed.value.folders) |folder| {
            if (store.isTrusted(folder)) continue;
            try store.folders.ensureUnusedCapacity(gpa, 1);
            store.folders.appendAssumeCapacity(try gpa.dupe(u8, folder));
        }
        return store;
    }

    pub fn deinit(self: *Store, gpa: Allocator) void {
        for (self.folders.items) |folder| gpa.free(folder);
        self.folders.deinit(gpa);
    }

    fn indexOf(self: *const Store, folder: []const u8) ?usize {
        for (self.folders.items, 0..) |known, i| {
            if (sameFolder(known, folder)) return i;
        }
        return null;
    }

    pub fn isTrusted(self: *const Store, folder: []const u8) bool {
        return self.indexOf(folder) != null;
    }

    pub fn approve(self: *Store, gpa: Allocator, folder: []const u8) !void {
        if (self.isTrusted(folder)) return;
        try self.folders.ensureUnusedCapacity(gpa, 1);
        self.folders.appendAssumeCapacity(try gpa.dupe(u8, folder));
        errdefer gpa.free(self.folders.pop().?);
        try self.persist(gpa);
    }

    // Revocation remains effective in memory if the disk write fails.
    pub fn revoke(self: *Store, gpa: Allocator, folder: []const u8) !void {
        if (self.indexOf(folder)) |index| gpa.free(self.folders.swapRemove(index));
        try self.persist(gpa);
    }

    fn persist(self: *const Store, gpa: Allocator) !void {
        const bytes = try std.json.Stringify.valueAlloc(gpa, Stored{ .version = 1, .folders = self.folders.items }, .{});
        defer gpa.free(bytes);
        if (bytes.len > max_bytes or !platform.c.sweep_write_workspace_trust(bytes.ptr, bytes.len)) return error.TrustWriteFailed;
    }

    pub fn authorize(self: *const Store, workspace: ?[]const u8, path: []const u8, allow_missing: bool, scratch: *Paths) !Authorization {
        if (self.folders.items.len == 0) return error.WorkspaceRestricted;
        const folder = effectiveFolder(workspace, path, &scratch.folder) catch return error.WorkspaceRestricted;
        if (!self.isTrusted(folder)) return error.WorkspaceRestricted;
        const final = finalFile(path, allow_missing, &scratch.file) catch return error.WorkspaceRestricted;
        if (!containsPath(folder, final)) return error.WorkspaceRestricted;
        return .{ .folder = folder, .path = final };
    }
};

pub fn effectiveFolder(workspace: ?[]const u8, path: ?[]const u8, out: *PathBuffer) ![]const u8 {
    const folder = workspace orelse std.fs.path.dirnameWindows(path orelse return error.NoFolder) orelse return error.NoFolder;
    return finalPath(folder, true, out);
}

pub fn matchesFile(canonical: []const u8, path: []const u8) bool {
    var buf: PathBuffer = undefined;
    const current = finalFile(path, true, &buf) catch return false;
    return std.mem.eql(u8, canonical, current);
}

pub fn containsFile(folder: []const u8, path: []const u8) bool {
    var buf: PathBuffer = undefined;
    const current = finalPath(path, false, &buf) catch return false;
    return containsPath(folder, current);
}

fn finalFile(path: []const u8, allow_missing: bool, out: *PathBuffer) ![]const u8 {
    return finalPath(path, false, out) catch |err| {
        if (err != error.MissingFile or !allow_missing) return err;
        // A first save has no file handle yet; require an existing, resolved
        // parent, then append one unambiguous leaf (never a dangling link).
        const leaf = std.fs.path.basenameWindows(path);
        try validateComponent(leaf);
        const parent_path = std.fs.path.dirnameWindows(path) orelse return error.InvalidTrustPath;
        const parent = try finalPath(parent_path, true, out);
        const end = std.mem.trimEnd(u8, parent, "\\").len;
        if (end + 1 + leaf.len >= out.len) return error.InvalidTrustPath;
        out[end] = '\\';
        @memcpy(out[end + 1 ..][0..leaf.len], leaf);
        return out[0 .. end + 1 + leaf.len];
    };
}

fn finalPath(path: []const u8, directory: bool, out: *PathBuffer) ![]const u8 {
    if (builtin.is_test) return error.InvalidTrustPath;
    if (path.len >= max_path_bytes or std.mem.indexOfScalar(u8, path, 0) != null or !std.unicode.utf8ValidateSlice(path)) return error.InvalidTrustPath;
    var len: usize = 0;
    switch (platform.c.sweep_final_path(path.ptr, path.len, directory, out, out.len, &len)) {
        1 => {},
        2 => return error.MissingFile,
        else => return error.InvalidTrustPath,
    }
    const final = out[0..len];
    try validatePath(final);
    return final;
}

pub fn sameFolder(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, std.mem.trimEnd(u8, a, "\\"), std.mem.trimEnd(u8, b, "\\"));
}

pub fn containsPath(folder: []const u8, path: []const u8) bool {
    // Handle normalization gives on-disk spelling. Do not case-fold path
    // components: Windows can enable case-sensitive names per directory.
    const prefix = std.mem.trimEnd(u8, folder, "\\");
    return path.len > prefix.len + 1 and path[prefix.len] == '\\' and std.mem.startsWith(u8, path, prefix);
}

fn validatePath(path: []const u8) !void {
    if (path.len >= max_path_bytes or !std.unicode.utf8ValidateSlice(path)) return error.InvalidTrustPath;
    const unc = std.mem.startsWith(u8, path, "\\\\");
    const tail = if (unc)
        path[2..]
    else if (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and path[1] == ':' and path[2] == '\\')
        path[3..]
    else
        return error.InvalidTrustPath;
    const trimmed = std.mem.trimEnd(u8, tail, "\\");
    if (trimmed.len == 0 and !unc) return;
    var parts = std.mem.splitScalar(u8, trimmed, '\\');
    if (unc) {
        try validateComponent(parts.next() orelse return error.InvalidTrustPath);
        try validateComponent(parts.next() orelse return error.InvalidTrustPath);
    }
    while (parts.next()) |part| try validateComponent(part);
}

fn validateComponent(part: []const u8) !void {
    if (part.len == 0 or part[part.len - 1] == '.' or part[part.len - 1] == ' ') return error.InvalidTrustPath;
    for (part) |c| {
        if (c < 32 or std.mem.indexOfScalar(u8, "<>:\"/\\|?*", c) != null) return error.InvalidTrustPath;
    }
}

fn decode(gpa: Allocator, bytes: []const u8) !std.json.Parsed(Stored) {
    if (bytes.len > max_bytes) return error.TrustFileTooLarge;
    const parsed = try std.json.parseFromSlice(Stored, gpa, bytes, .{ .max_value_len = max_path_bytes });
    errdefer parsed.deinit();
    if (parsed.value.version != 1) return error.UnsupportedTrustVersion;
    for (parsed.value.folders) |folder| try validatePath(folder);
    return parsed;
}

test "workspace trust requires an exact canonical folder or a descendant" {
    try std.testing.expect(sameFolder("C:\\project", "C:\\project\\"));
    try std.testing.expect(!sameFolder("C:\\project", "C:\\project\\child"));
    try std.testing.expect(containsPath("C:\\project", "C:\\project\\child\\main.zig"));
    try std.testing.expect(containsPath("C:\\", "C:\\main.zig"));
    try std.testing.expect(!containsPath("C:\\project", "C:\\project-other\\main.zig"));
    try std.testing.expect(!containsPath("C:\\project", "C:\\Project\\main.zig"));
    try std.testing.expect(!containsPath("C:\\project", "D:\\outside\\main.zig"));
}

test "missing or malformed workspace trust grants no approvals" {
    const gpa = std.testing.allocator;
    const empty: Store = .{};
    try std.testing.expect(!empty.isTrusted("C:\\project"));
    try std.testing.expectError(error.InvalidTrustPath, decode(gpa, "{\"version\":1,\"folders\":[\"C:\\\\project\",\"relative\"]}"));
    try std.testing.expectError(error.InvalidTrustPath, decode(gpa, "{\"version\":1,\"folders\":[\"C:\\\\project\\\\..\"]}"));
    try std.testing.expectError(error.UnsupportedTrustVersion, decode(gpa, "{\"version\":2,\"folders\":[]}"));
    const parsed = try decode(gpa, "{\"version\":1,\"folders\":[\"C:\\\\project\"]}");
    defer parsed.deinit();
    try std.testing.expectEqualStrings("C:\\project", parsed.value.folders[0]);
}
