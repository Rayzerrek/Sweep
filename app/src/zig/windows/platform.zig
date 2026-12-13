const std = @import("std");
pub const c = @import("sweep_platform");

pub const Rect = c.SweepRect;
pub const ChromePalette = c.SweepChromePalette;
pub const DialogItem = c.SweepDialogItem;
pub const DialogRequest = c.SweepDialogRequest;
pub const UserSettings = c.SweepUserSettings;
pub const WindowCallbacks = c.SweepWindowCallbacks;
pub const Pty = c.SweepPty;
pub const DirEntry = c.SweepDirEntry;

pub fn text(slice: []const u8) c.SweepText {
    return .{
        .bytes = if (slice.len > 0) slice.ptr else null,
        .length = slice.len,
    };
}

pub fn tickMs() i64 {
    return @intCast(c.sweep_tick_ms());
}

pub fn timeMs() f64 {
    return c.sweep_time_ms();
}

pub const FileStamp = struct {
    size: u64,
    write_time: u64,
};

const Win32FileAttrData = extern struct {
    dwFileAttributes: u32,
    ftCreationTime: extern struct { dwLowDateTime: u32, dwHighDateTime: u32 },
    ftLastAccessTime: extern struct { dwLowDateTime: u32, dwHighDateTime: u32 },
    ftLastWriteTime: extern struct { dwLowDateTime: u32, dwHighDateTime: u32 },
    nFileSizeHigh: u32,
    nFileSizeLow: u32,
};

extern "kernel32" fn GetFileAttributesExW(
    lpFileName: [*:0]const u16,
    fInfoLevelId: u32,
    lpFileInformation: *Win32FileAttrData,
) callconv(.winapi) i32;

pub fn fileStamp(path: []const u8) ?FileStamp {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return null;
    var wide_buf: [4096]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(&wide_buf, path) catch return null;
    if (n >= wide_buf.len) return null;
    wide_buf[n] = 0;
    var data: Win32FileAttrData = undefined;
    if (GetFileAttributesExW(@ptrCast(&wide_buf), 0, &data) == 0) return null;
    // Symlinks need target verification via the normal reload path.
    if ((data.dwFileAttributes & 0x400) != 0) return null;
    return .{
        .size = (@as(u64, data.nFileSizeHigh) << 32) | data.nFileSizeLow,
        .write_time = (@as(u64, data.ftLastWriteTime.dwHighDateTime) << 32) | data.ftLastWriteTime.dwLowDateTime,
    };
}

extern "kernel32" fn GetFullPathNameW(path: [*:0]const u16, cap: u32, out: [*]u16, part: ?*?[*]u16) callconv(.winapi) u32;

pub fn absolutePath(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(gpa, path);
    defer gpa.free(wide);
    var small: [1024]u16 = undefined;
    const needed = GetFullPathNameW(wide, small.len, &small, null);
    if (needed == 0) return error.InvalidPath;
    if (needed < small.len) return decodeAbsolute(gpa, small[0..needed]);
    const long = try gpa.alloc(u16, needed);
    defer gpa.free(long);
    const written = GetFullPathNameW(wide, needed, long.ptr, null);
    if (written == 0 or written >= needed) return error.InvalidPath;
    return decodeAbsolute(gpa, long[0..written]);
}

fn decodeAbsolute(gpa: std.mem.Allocator, wide: []const u16) ![]u8 {
    const raw = try std.unicode.utf16LeToUtf8Alloc(gpa, wide);
    if (std.ascii.startsWithIgnoreCase(raw, "\\\\?\\UNC\\")) {
        defer gpa.free(raw);
        return std.mem.concat(gpa, u8, &.{ "\\\\", raw[8..] });
    }
    if (std.mem.startsWith(u8, raw, "\\\\?\\") and raw.len > 5 and raw[5] == ':') {
        defer gpa.free(raw);
        return gpa.dupe(u8, raw[4..]);
    }
    for (raw) |*byte| {
        if (byte.* == '/') byte.* = '\\';
    }
    return raw;
}

pub const FileContents = enum { bytes, text, stable_text };

pub fn readFileAlloc(gpa: std.mem.Allocator, path: []const u8, contents: FileContents) ![]u8 {
    var ptr: ?[*]u8 = null;
    var len: usize = 0;
    switch (c.sweep_read_file(path.ptr, path.len, contents != .bytes, contents == .stable_text, @ptrCast(&ptr), &len)) {
        c.SWEEP_FILE_READ_OK => {},
        c.SWEEP_FILE_TOO_LARGE => return error.FileTooLarge,
        c.SWEEP_FILE_CONTAINS_NUL => return error.UnsupportedTextFile,
        else => return error.FileOpenFailed,
    }
    if (len == 0) return &.{};
    const bytes = ptr.?[0..len];
    errdefer c.sweep_free_buffer(ptr);
    if (contents != .bytes and !std.unicode.utf8ValidateSlice(bytes)) return error.UnsupportedTextFile;
    // For byte-aligned allocations the app's C allocator also frees with libc free().
    if (gpa.vtable == std.heap.c_allocator.vtable) return bytes;
    const copy = try gpa.dupe(u8, bytes);
    c.sweep_free_buffer(ptr);
    return copy;
}

pub fn writeFile(path: []const u8, bytes: []const u8) !void {
    const data_ptr: [*c]const u8 = if (bytes.len > 0) bytes.ptr else null;
    if (!c.sweep_write_file(path.ptr, path.len, data_ptr, bytes.len)) {
        return error.FileWriteFailed;
    }
}

pub fn writeClipboard(bytes: []const u8) void {
    const data_ptr: [*c]const u8 = if (bytes.len > 0) bytes.ptr else null;
    _ = c.sweep_clipboard_write(data_ptr, bytes.len);
}

pub fn drawRect(x: f32, y: f32, w: f32, h: f32, rgb: u32, alpha: u8) void {
    c.sweep_draw_rect(x, y, w, h, rgb, alpha);
}

pub fn drawRoundedRect(x: f32, y: f32, w: f32, h: f32, radius: f32, stroke: f32, rgb: u32, alpha: u8) void {
    c.sweep_draw_rounded_rect(x, y, w, h, radius, stroke, rgb, alpha);
}

pub fn drawLine(x1: f32, y1: f32, x2: f32, y2: f32, stroke: f32, round_caps: bool, rgb: u32, alpha: u8) void {
    c.sweep_draw_line(x1, y1, x2, y2, stroke, round_caps, rgb, alpha);
}

pub fn drawRoundedGradient(x: f32, y: f32, w: f32, h: f32, radius: f32, top_rgb: u32, bot_rgb: u32, alpha: u8) void {
    c.sweep_draw_rounded_gradient(x, y, w, h, radius, top_rgb, bot_rgb, alpha);
}

pub fn drawEllipse(cx: f32, cy: f32, rx: f32, ry: f32, stroke: f32, rgb: u32, alpha: u8) void {
    c.sweep_draw_ellipse(cx, cy, rx, ry, stroke, rgb, alpha);
}

pub fn measureTextUi(utf8: []const u8, style_flags: u32) f32 {
    if (utf8.len == 0) return 0;
    return c.sweep_measure_text_ui(utf8.ptr, utf8.len, style_flags);
}

pub fn drawTextUi(x: f32, y: f32, max_w: f32, h: f32, utf8: []const u8, style_flags: u32, rgb: u32, alpha: u8) void {
    if (utf8.len == 0) return;
    c.sweep_draw_text_ui(x, y, max_w, h, utf8.ptr, utf8.len, style_flags, rgb, alpha);
}

pub fn drawTextCode(x: f32, y: f32, max_w: f32, h: f32, utf8: []const u8, style_flags: u32, rgb: u32, alpha: u8, use_terminal_font: bool) void {
    if (utf8.len == 0) return;
    c.sweep_draw_text_code(x, y, max_w, h, utf8.ptr, utf8.len, style_flags, rgb, alpha, use_terminal_font);
}

pub fn pushClip(x: f32, y: f32, w: f32, h: f32) void {
    c.sweep_push_clip(x, y, w, h);
}

pub fn popClip() void {
    c.sweep_pop_clip();
}
