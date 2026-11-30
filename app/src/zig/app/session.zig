const std = @import("std");
const platform = @import("../windows/platform.zig");
const Document = @import("../editor/document.zig").Document;
const EditorLayout = @import("../workspace/pane_tree.zig").EditorLayout;
const Allocator = std.mem.Allocator;

pub const max_bytes = 1024 * 1024;
pub const max_path_bytes = 32767;

pub const max_recovery_bytes = platform.c.SWEEP_RECOVERY_MAX_BYTES;
pub const max_tab_id = std.math.maxInt(u32) / 2;
pub const Recovery = struct {
    key: Document.RecoveryKey,
    /// Digest of the bytes last read or saved at path, not of the dirty text.
    base: ?Document.Digest = null,
};
pub const Tab = struct {
    id: u32 = 0, // v1 did not store an ID.
    path: ?[]const u8 = null,
    name: ?[]const u8 = null,
    caret: usize = 0,
    scroll_x: ?f32 = null,
    scroll_y: ?f32 = null,
    wrap_columns: ?u16 = null,
    recovery: ?Recovery = null,

    pub fn view(self: Tab) Document.View {
        const cols = self.wrap_columns orelse 0;
        return .{ .caret = self.caret, .scroll_x = self.scroll_x, .scroll_y = self.scroll_y, .wrap_columns = if (cols >= 3 and cols <= 4096) cols else null };
    }
};
pub const Session = struct {
    folder: ?[]const u8 = null,
    tabs: []const Tab = &.{},
    active: ?u32 = null,
    layout: EditorLayout = .{},
};

const schema_version = 2;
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

pub const Buffer = struct {
    bytes: []const u8,

    pub fn deinit(self: Buffer) void {
        platform.c.sweep_free_buffer(@constCast(self.bytes.ptr));
    }
};

pub fn readRecovery(key: Document.RecoveryKey) !?Buffer {
    var ptr: [*c]u8 = null;
    var len: usize = 0;
    switch (platform.c.sweep_read_recovery(&key, &ptr, &len)) {
        0 => return null,
        1 => return .{ .bytes = ptr[0..len] },
        else => return error.RecoveryReadFailed,
    }
}

pub fn writeRecovery(bytes: []const u8) !Document.RecoveryKey {
    var key: Document.RecoveryKey = undefined;
    comptime std.debug.assert(key.len == platform.c.SWEEP_RECOVERY_KEY_BYTES);
    if (!platform.c.sweep_write_recovery(bytes.ptr, bytes.len, &key)) return error.RecoveryWriteFailed;
    return key;
}

pub fn removeRecovery(key: Document.RecoveryKey) void {
    platform.c.sweep_remove_recovery(&key);
}

pub fn pruneRecovery(keys: []const Document.RecoveryKey) void {
    platform.c.sweep_prune_recovery(@ptrCast(keys.ptr), keys.len);
}

pub fn digest(bytes: []const u8) Document.Digest {
    var hash: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(bytes, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}

pub fn recoveryDisposition(base: ?Document.Digest, disk: []const u8, on_disk: Document.Digest, snapshot: []const u8) enum { already_saved, named, detached } {
    if (std.mem.eql(u8, disk, snapshot)) return .already_saved;
    if (base) |expected| {
        if (std.mem.eql(u8, &expected, &on_disk)) return .named;
    }
    return .detached;
}

fn decode(gpa: Allocator, bytes: []const u8) !std.json.Parsed(Session) {
    if (bytes.len > max_bytes) return error.SessionTooLarge;
    const parsed = try std.json.parseFromSlice(Stored, gpa, bytes, .{
        .allocate = .alloc_always,
        .max_value_len = max_path_bytes,
    });
    errdefer parsed.deinit();
    var state = parsed.value.session;
    switch (parsed.value.version) {
        1 => {
            if (state.active) |index| {
                if (index >= state.tabs.len) return error.InvalidSession;
                state.active = index + 1;
            }
            const tabs = try parsed.arena.allocator().dupe(Tab, state.tabs);
            for (tabs, 1..) |*tab, id| {
                if (tab.path == null) return error.InvalidSession;
                tab.id = @intCast(id);
            }
            state.tabs = tabs;
        },
        schema_version => {},
        else => return error.UnsupportedSessionVersion,
    }
    try validate(gpa, state);
    return .{ .arena = parsed.arena, .value = state };
}

fn validate(gpa: Allocator, state: Session) !void {
    if (state.folder) |folder| try checkAbsolutePath(folder);
    var ids: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer ids.deinit(gpa);
    var keys: std.AutoHashMapUnmanaged(Document.RecoveryKey, void) = .empty;
    defer keys.deinit(gpa);
    for (state.tabs) |tab| {
        if (tab.id == 0 or tab.id > max_tab_id or (try ids.getOrPut(gpa, tab.id)).found_existing) return error.InvalidSession;
        if (tab.path) |path| try checkAbsolutePath(path);
        if (tab.name) |name| try checkPathBytes(name);
        for ([_]?f32{ tab.scroll_x, tab.scroll_y }) |scroll| {
            if (scroll) |value| {
                if (!std.math.isFinite(value) or value < 0) return error.InvalidSession;
            }
        }
        if (tab.recovery) |recovery| {
            if (!isHex(&recovery.key) or (try keys.getOrPut(gpa, recovery.key)).found_existing) return error.InvalidSession;
            if (recovery.base) |base| {
                if (tab.path == null or !isHex(&base)) return error.InvalidSession;
            }
        }
    }
    if (state.active) |id| {
        if (!ids.contains(id)) return error.InvalidSession;
    }
    try state.layout.validate();
    for (state.layout.nodes) |node| {
        if (node == .editor) {
            if (node.editor.tab) |id| {
                if (!ids.contains(id)) return error.InvalidSession;
            }
        }
    }
}

fn isHex(text: []const u8) bool {
    for (text) |c| {
        if (!(c >= '0' and c <= '9') and !(c >= 'a' and c <= 'f')) return false;
    }
    return true;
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
    try validate(gpa, state);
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
        .tabs = &.{
            .{ .id = 7, .path = "C:\\work\\résumé.zig", .caret = 1234, .scroll_x = 32, .scroll_y = 256, .recovery = .{
                .key = "00000000000000000000000000000001".*,
                .base = digest("original"),
            } },
            .{ .id = 2, .name = "untitled", .caret = 1, .recovery = .{ .key = "00000000000000000000000000000002".* } },
        },
        .active = 7,
        .layout = .{
            .nodes = &.{ .{ .editor = .{ .tab = 2 } }, .{ .editor = .{ .tab = 7 } }, .{ .split = .{ .axis = .vertical, .ratio = 0.65 } } },
            .focused = 1,
        },
    };
    const encoded = try encode(gpa, state);
    defer gpa.free(encoded);
    const parsed = try decode(gpa, encoded);
    defer parsed.deinit();
    @memset(encoded, 0);
    try std.testing.expectEqualDeep(state, parsed.value);
    try std.testing.expectError(error.UnsupportedSessionVersion, decode(gpa, "{\"version\":3,\"session\":{}}"));
    try std.testing.expectError(error.InvalidPath, decode(gpa, "{\"version\":1,\"session\":{\"folder\":\"C:work\"}}"));
    try std.testing.expectError(error.InvalidSession, decode(gpa, "{\"version\":1,\"session\":{\"active\":0}}"));
    var big_path: [32000]u8 = @splat('a');
    big_path[0..3].* = "C:\\".*;
    var oversized_tabs: [40]Tab = undefined;
    for (&oversized_tabs, 1..) |*tab, id| tab.* = .{ .id = @intCast(id), .path = &big_path };
    try std.testing.expectError(error.SessionTooLarge, encode(gpa, .{ .tabs = &oversized_tabs }));
}

test "v1 indexes migrate to tab identities and old caret state is retained" {
    const legacy =
        \\{"version":1,"session":{"folder":"C:\\work","tabs":[{"path":"C:\\work\\a","caret":6},{"path":"C:\\work\\b","caret":91}],"active":1}}
    ;
    const parsed = try decode(std.testing.allocator, legacy);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(?u32, 2), parsed.value.active);
    try std.testing.expectEqual(@as(u32, 1), parsed.value.tabs[0].id);
    try std.testing.expectEqual(@as(usize, 91), parsed.value.tabs[1].caret);
    try std.testing.expectEqual(@as(?f32, null), parsed.value.tabs[1].scroll_y);
}

test "manifest rejects invalid recovery keys and unknown pane tabs" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidSession, encode(gpa, .{
        .tabs = &.{.{ .id = 1, .recovery = .{ .key = "../00000000000000000000000000000".* } }},
    }));
    try std.testing.expectError(error.InvalidSession, encode(gpa, .{
        .layout = .{ .nodes = &.{.{ .editor = .{ .tab = 5 } }} },
    }));
    try std.testing.expectError(error.InvalidSession, encode(gpa, .{
        .tabs = &.{ .{ .id = 1, .name = "a" }, .{ .id = 1, .name = "b" } },
    }));
    try std.testing.expectError(error.InvalidSession, encode(gpa, .{
        .tabs = &.{
            .{ .id = 1, .name = "a", .recovery = .{ .key = "00000000000000000000000000000001".* } },
            .{ .id = 2, .name = "b", .recovery = .{ .key = "00000000000000000000000000000001".* } },
        },
    }));
    try std.testing.expectError(error.InvalidSession, encode(gpa, .{
        .tabs = &.{.{ .id = 1, .name = "untitled", .recovery = .{
            .key = "00000000000000000000000000000001".*,
            .base = digest("x"),
        } }},
    }));
    try std.testing.expectError(error.InvalidSession, encode(gpa, .{
        .tabs = &.{.{ .id = 1, .name = "untitled", .scroll_y = -1.0 }},
    }));
    try std.testing.expectError(error.InvalidSession, decode(gpa, "{\"version\":1,\"session\":{\"tabs\":[{\"caret\":0}]}}"));
}

test "a named recovery stays detached if the disk differs from its baseline" {
    const original = digest("original");
    try std.testing.expect(recoveryDisposition(original, "original", original, "dirty") == .named);
    try std.testing.expect(recoveryDisposition(original, "external", digest("external"), "dirty") == .detached);
    try std.testing.expect(recoveryDisposition(original, "dirty", digest("dirty"), "dirty") == .already_saved);
    try std.testing.expect(recoveryDisposition(null, "original", original, "dirty") == .detached);
}
