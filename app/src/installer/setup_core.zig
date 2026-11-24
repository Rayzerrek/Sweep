const std = @import("std");
const logic = @import("setup_logic.zig");
const payload_bytes = @embedFile("payload");

extern "kernel32" fn CreateFileW(
    lpFileName: [*:0]const u16,
    dwDesiredAccess: u32,
    dwShareMode: u32,
    lpSecurityAttributes: ?*anyopaque,
    dwCreationDisposition: u32,
    dwFlagsAndAttributes: u32,
    hTemplateFile: ?*anyopaque,
) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn WriteFile(
    hFile: *anyopaque,
    lpBuffer: [*]const u8,
    nNumberOfBytesToWrite: u32,
    lpNumberOfBytesWritten: ?*u32,
    lpOverlapped: ?*anyopaque,
) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(hObject: *anyopaque) callconv(.winapi) i32;

const GENERIC_WRITE: u32 = 0x40000000;
const CREATE_ALWAYS: u32 = 2;
const FILE_ATTRIBUTE_NORMAL: u32 = 0x80;
const INVALID_HANDLE_VALUE: ?*anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))));

fn writeWin32File(path_utf16_z: [*:0]const u16, bytes: []const u8) bool {
    const h = CreateFileW(path_utf16_z, GENERIC_WRITE, 0, null, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, null);
    if (h == null or h == INVALID_HANDLE_VALUE) return false;
    defer _ = CloseHandle(h.?);

    var written_total: usize = 0;
    while (written_total < bytes.len) {
        const chunk: u32 = @intCast(@min(bytes.len - written_total, 4 * 1024 * 1024));
        var written: u32 = 0;
        if (WriteFile(h.?, bytes.ptr + written_total, chunk, &written, null) == 0 or written == 0) {
            return false;
        }
        written_total += written;
    }
    return true;
}

pub export fn sweep_setup_current_version_utf8(out_buf: ?[*]u8, cap: usize) usize {
    const header = logic.parseHeader(payload_bytes) catch return 0;
    const dst = out_buf orelse return header.version.len;
    const n = @min(cap, header.version.len);
    if (n > 0) @memcpy(dst[0..n], header.version[0..n]);
    return header.version.len;
}

pub const ProgressFn = ?*const fn (ctx: ?*anyopaque, progress: f32, status_text: [*:0]const u16) callconv(.c) void;

pub export fn sweep_setup_extract_payload(
    install_dir_utf16: [*]const u16,
    install_dir_len: usize,
    out_total_bytes: ?*u64,
    progress_fn: ProgressFn,
    progress_ctx: ?*anyopaque,
) bool {
    const gpa = std.heap.c_allocator;
    const header = logic.parseHeader(payload_bytes) catch return false;
    var offset = header.entries_offset;
    var total_bytes: u64 = 0;

    const dir = install_dir_utf16[0..install_dir_len];
    const has_sep = dir.len > 0 and (dir[dir.len - 1] == '\\' or dir[dir.len - 1] == '/');

    var idx: u32 = 0;
    while (idx < header.entry_count) : (idx += 1) {
        const entry = logic.nextEntry(payload_bytes, &offset) catch return false;
        if (!logic.isSafeEntryName(entry.name)) return false;

        if (progress_fn) |cb| {
            const p = @as(f32, @floatFromInt(idx)) / @as(f32, @floatFromInt(@max(header.entry_count, 1)));
            var status_buf: [128]u16 = undefined;
            const prefix = std.unicode.utf8ToUtf16LeStringLiteral("Extracting ");
            const name_w = std.unicode.utf8ToUtf16LeAlloc(gpa, entry.name) catch null;
            defer if (name_w) |nw| gpa.free(nw);
            if (name_w) |nw| {
                const copy_len = @min(nw.len, status_buf.len - prefix.len - 4);
                @memcpy(status_buf[0..prefix.len], prefix);
                @memcpy(status_buf[prefix.len..][0..copy_len], nw[0..copy_len]);
                status_buf[prefix.len + copy_len] = '.';
                status_buf[prefix.len + copy_len + 1] = '.';
                status_buf[prefix.len + copy_len + 2] = '.';
                status_buf[prefix.len + copy_len + 3] = 0;
                cb(progress_ctx, 0.12 + p * 0.65, @ptrCast(&status_buf));
            }
        }

        const data = logic.decompressEntry(gpa, entry) catch return false;
        defer gpa.free(data);

        const name_w = std.unicode.utf8ToUtf16LeAlloc(gpa, entry.name) catch return false;
        defer gpa.free(name_w);

        const sep_len: usize = if (has_sep) 0 else 1;
        const full_path = gpa.alloc(u16, dir.len + sep_len + name_w.len + 1) catch return false;
        defer gpa.free(full_path);

        @memcpy(full_path[0..dir.len], dir);
        if (!has_sep) full_path[dir.len] = '\\';
        @memcpy(full_path[dir.len + sep_len ..][0..name_w.len], name_w);
        full_path[dir.len + sep_len + name_w.len] = 0;

        if (!writeWin32File(@ptrCast(full_path.ptr), data)) return false;
        total_bytes += data.len;
    }

    if (out_total_bytes) |out| out.* = total_bytes;
    return true;
}

pub export fn sweep_setup_update_path_string(
    existing_path: ?[*]const u16,
    existing_len: usize,
    install_dir: [*]const u16,
    install_dir_len: usize,
    should_add: bool,
    out_buf: [*]u16,
    out_cap: usize,
) usize {
    if (out_cap == 0) return 0;
    const gpa = std.heap.c_allocator;
    const existing = if (existing_path) |p| p[0..existing_len] else &[_]u16{};
    const dir = install_dir[0..install_dir_len];
    const updated = logic.computeUpdatedPathUtf16(gpa, existing, dir, should_add) catch {
        out_buf[0] = 0;
        return 0;
    };
    defer gpa.free(updated);

    const n = @min(updated.len, out_cap - 1);
    if (n > 0) @memcpy(out_buf[0..n], updated[0..n]);
    out_buf[n] = 0;
    return n;
}

pub export fn sweep_setup_default_config_lua(theme_choice: u32, out_buf: ?[*]u8, cap: usize) usize {
    const src = logic.defaultConfigLua(theme_choice);
    if (out_buf) |dst| {
        const n = @min(cap, src.len);
        if (n > 0) @memcpy(dst[0..n], src[0..n]);
    }
    return src.len;
}
