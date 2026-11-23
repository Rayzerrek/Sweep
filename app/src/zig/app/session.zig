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
    var output: Output = .init(gpa);
    defer output.bytes.deinit();
    const bytes = try output.encode(state);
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

const Output = struct {
    bytes: std.Io.Writer.Allocating,
    write_error: error{ SessionTooLarge, OutOfMemory } = error.SessionTooLarge,

    fn init(gpa: Allocator) Output {
        var self: Output = .{ .bytes = .init(gpa) };
        self.bytes.writer.vtable = &.{ .drain = drain, .rebase = rebase, .flush = std.Io.Writer.noopFlush };
        return self;
    }

    fn encode(self: *Output, state: Session) ![]const u8 {
        try validate(state);
        std.json.Stringify.value(Stored{ .version = schema_version, .session = state }, .{}, &self.bytes.writer) catch
            return self.write_error;
        return self.bytes.written();
    }

    fn grow(writer: *std.Io.Writer, extra: usize) std.Io.Writer.Error!void {
        if (extra > max_bytes - writer.end) return error.WriteFailed;
        const bytes: *std.Io.Writer.Allocating = @fieldParentPtr("writer", writer);
        const self: *Output = @fieldParentPtr("bytes", bytes);
        const capacity = @min(max_bytes, std.ArrayList(u8).growCapacity(writer.end + extra));
        bytes.ensureTotalCapacityPrecise(capacity) catch {
            self.write_error = error.OutOfMemory;
            return error.WriteFailed;
        };
    }

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        try grow(writer, std.Io.Writer.countSplat(data, splat));
        return writer.writeSplat(data, splat);
    }

    fn rebase(writer: *std.Io.Writer, _: usize, extra: usize) std.Io.Writer.Error!void {
        try grow(writer, extra);
    }
};

test "session round trip owns its paths and rejects invalid state" {
    const gpa = std.testing.allocator;
    const state: Session = .{
        .folder = "C:\\work",
        .tabs = &.{ .{ .path = "C:\\work\\résumé.zig", .caret = 1234 }, .{ .path = "\\\\server\\share\\notes.txt", .caret = 0 } },
        .active = 1,
    };
    var output: Output = .init(gpa);
    defer output.bytes.deinit();
    const parsed = try decode(gpa, try output.encode(state));
    defer parsed.deinit();
    @memset(output.bytes.written(), 0);
    try std.testing.expectEqualDeep(state, parsed.value);
    try std.testing.expectError(error.UnsupportedSessionVersion, decode(gpa, "{\"version\":2,\"session\":{}}"));
    try std.testing.expectError(error.InvalidPath, decode(gpa, "{\"version\":1,\"session\":{\"folder\":\"C:work\"}}"));
    try std.testing.expectError(error.InvalidSession, decode(gpa, "{\"version\":1,\"session\":{\"active\":0}}"));
    try std.testing.expectError(error.WriteFailed, output.bytes.writer.splatByteAll(' ', max_bytes));
}
