const std = @import("std");
const platform = @import("../windows/platform.zig");
const Allocator = std.mem.Allocator;

pub const max_bytes = 1024 * 1024;
pub const max_path_bytes = 32767;

pub const Tab = struct { path: []const u8, caret: usize };
pub const Session = struct {
    folder: ?[]const u8 = null,
    tabs: []const Tab = &.{},
    active: ?usize = null,
};

const schema_version = 1;
const Stored = struct { version: u32, session: Session };

/// Returns null when no session file exists. The caller owns the parsed arena.
pub fn load(gpa: Allocator) !?std.json.Parsed(Session) {
    comptime std.debug.assert(max_bytes == platform.c.SWEEP_SESSION_MAX_BYTES);
    var ptr: [*c]u8 = null;
    var len: usize = 0;
    switch (platform.c.sweep_read_session(&ptr, &len)) {
        0 => return null,
        1 => {},
        else => return error.SessionReadFailed,
    }
    defer platform.c.sweep_free_buffer(ptr);
    return try decode(gpa, ptr[0..len]);
}

pub fn save(gpa: Allocator, state: Session) !void {
    const bytes = try encode(gpa, state);
    defer gpa.free(bytes);
    if (!platform.c.sweep_write_session(bytes.ptr, bytes.len)) return error.SessionWriteFailed;
}

pub fn absolutePath(gpa: Allocator, path: []const u8) ![]u8 {
    if (path.len > max_path_bytes) return error.SessionPathTooLong;
    const result = try platform.absolutePath(gpa, path);
    errdefer gpa.free(result);
    try checkAbsolutePath(result);
    return result;
}

fn decode(gpa: Allocator, bytes: []const u8) !std.json.Parsed(Session) {
    if (bytes.len > max_bytes) return error.SessionTooLarge;
    const parsed = try std.json.parseFromSlice(Stored, gpa, bytes, .{
        .allocate = .alloc_always,
        .max_value_len = max_path_bytes,
    });
    errdefer parsed.deinit();
    if (parsed.value.version != schema_version) return error.UnsupportedSessionVersion;
    try validate(parsed.value.session);
    return .{ .arena = parsed.arena, .value = parsed.value.session };
}

fn validate(state: Session) !void {
    if (state.active) |active| {
        if (active >= state.tabs.len) return error.InvalidSession;
    }
    if (state.folder) |folder| try checkAbsolutePath(folder);
    for (state.tabs) |tab| try checkAbsolutePath(tab.path);
}

fn checkPathBytes(path: []const u8) !void {
    if (path.len > max_path_bytes) return error.SessionPathTooLong;
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null or !std.unicode.utf8ValidateSlice(path)) {
        return error.InvalidPath;
    }
}

fn checkAbsolutePath(path: []const u8) !void {
    try checkPathBytes(path);
    // A backslash without a drive still depends on the process's current drive.
    switch (std.fs.path.getWin32PathType(u8, path)) {
        .drive_absolute, .unc_absolute => {},
        else => return error.InvalidPath,
    }
}

fn encode(gpa: Allocator, state: Session) ![]u8 {
    try validate(state);
    const bytes = try std.json.Stringify.valueAlloc(gpa, Stored{ .version = schema_version, .session = state }, .{});
    if (bytes.len > max_bytes) {
        gpa.free(bytes);
        return error.SessionTooLarge;
    }
    return bytes;
}

test "session round trip owns its paths and rejects invalid state" {
    const gpa = std.testing.allocator;
    const state: Session = .{
        .folder = "C:\\work",
        .tabs = &.{ .{ .path = "C:\\work\\résumé.zig", .caret = 1234 }, .{ .path = "\\\\server\\share\\notes.txt", .caret = 0 } },
        .active = 1,
    };
    const encoded = try encode(gpa, state);
    defer gpa.free(encoded);
    const parsed = try decode(gpa, encoded);
    defer parsed.deinit();
    @memset(encoded, 0);
    try std.testing.expectEqualDeep(state, parsed.value);
    try std.testing.expectError(error.UnsupportedSessionVersion, decode(gpa, "{\"version\":2,\"session\":{}}"));
    try std.testing.expectError(error.InvalidPath, decode(gpa, "{\"version\":1,\"session\":{\"folder\":\"C:work\"}}"));
    try std.testing.expectError(error.InvalidSession, decode(gpa, "{\"version\":1,\"session\":{\"active\":0}}"));
    var big_path: [32000]u8 = @splat('a');
    big_path[0..3].* = "C:\\".*;
    const oversized_tabs: [40]Tab = @splat(.{ .path = &big_path, .caret = 0 });
    try std.testing.expectError(error.SessionTooLarge, encode(gpa, .{ .tabs = &oversized_tabs }));
}
