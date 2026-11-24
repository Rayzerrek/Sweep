const std = @import("std");
const flate = std.compress.flate;

pub const magic = "SWPK0001";

pub const EntryView = struct {
    name: []const u8,
    uncompressed_size: u64,
    crc32: u32,
    compressed: []const u8,
};

pub const ParsedArchive = struct {
    version: []const u8,
    entries_offset: usize,
    entry_count: u32,
};

fn readIntAt(data: []const u8, offset: *usize, comptime T: type) !T {
    const size = @sizeOf(T);
    if (offset.* + size > data.len) return error.TruncatedArchive;
    const val = std.mem.readInt(T, data[offset.*..][0..size], .little);
    offset.* += size;
    return val;
}

fn readBytesAt(data: []const u8, offset: *usize, len: usize) ![]const u8 {
    if (offset.* + len > data.len) return error.TruncatedArchive;
    const slice = data[offset.*..][0..len];
    offset.* += len;
    return slice;
}

pub fn parseHeader(data: []const u8) !ParsedArchive {
    if (data.len < magic.len + 2 + 4) return error.InvalidArchive;
    if (!std.mem.eql(u8, data[0..magic.len], magic)) return error.InvalidMagic;
    var offset: usize = magic.len;
    const ver_len = try readIntAt(data, &offset, u16);
    const version = try readBytesAt(data, &offset, ver_len);
    const entry_count = try readIntAt(data, &offset, u32);
    return .{
        .version = version,
        .entries_offset = offset,
        .entry_count = entry_count,
    };
}

pub fn nextEntry(data: []const u8, offset: *usize) !EntryView {
    const name_len = try readIntAt(data, offset, u16);
    const name = try readBytesAt(data, offset, name_len);
    const uncompressed_size = try readIntAt(data, offset, u64);
    const compressed_size = try readIntAt(data, offset, u64);
    const crc32 = try readIntAt(data, offset, u32);
    const comp_len = std.math.cast(usize, compressed_size) orelse return error.EntryTooLarge;
    const compressed = try readBytesAt(data, offset, comp_len);
    return .{
        .name = name,
        .uncompressed_size = uncompressed_size,
        .crc32 = crc32,
        .compressed = compressed,
    };
}

pub fn isSafeEntryName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (std.mem.indexOfScalar(u8, name, '/') != null) return false;
    if (std.mem.indexOfScalar(u8, name, '\\') != null) return false;
    if (std.mem.indexOfScalar(u8, name, ':') != null) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return true;
}

pub fn decompressEntry(gpa: std.mem.Allocator, entry: EntryView) ![]u8 {
    const expected_len = std.math.cast(usize, entry.uncompressed_size) orelse return error.EntryTooLarge;
    var in_reader: std.Io.Reader = .fixed(entry.compressed);
    var decomp_buf: [flate.max_window_len]u8 = undefined;
    var decomp: flate.Decompress = .init(&in_reader, .zlib, &decomp_buf);

    const out = try gpa.alloc(u8, expected_len);
    errdefer gpa.free(out);

    var total: usize = 0;
    while (total < expected_len) {
        const n = try decomp.reader.readSliceShort(out[total..]);
        if (n == 0) break;
        total += n;
    }
    if (total != expected_len) return error.SizeMismatch;
    if (std.hash.Crc32.hash(out) != entry.crc32) return error.ChecksumMismatch;
    return out;
}

fn trimTrailingSeps(s: []const u16) []const u16 {
    var end = s.len;
    while (end > 0 and (s[end - 1] == '\\' or s[end - 1] == '/')) : (end -= 1) {}
    return s[0..end];
}

fn asciiEqlIgnoreCaseUtf16(a: []const u16, b: []const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        const la = if (ca >= 'A' and ca <= 'Z') ca + 32 else ca;
        const lb = if (cb >= 'A' and cb <= 'Z') cb + 32 else cb;
        if (la != lb) return false;
    }
    return true;
}

pub fn computeUpdatedPathUtf16(
    gpa: std.mem.Allocator,
    existing: []const u16,
    install_dir: []const u16,
    should_add: bool,
) ![]u16 {
    const target = trimTrailingSeps(install_dir);
    var out: std.ArrayList(u16) = .empty;
    errdefer out.deinit(gpa);

    var found = false;
    var it = std.mem.splitScalar(u16, existing, ';');
    while (it.next()) |raw_part| {
        const part = std.mem.trim(u16, raw_part, &[_]u16{ ' ', '\t', 0 });
        if (part.len == 0) continue;
        const norm = trimTrailingSeps(part);
        if (target.len > 0 and asciiEqlIgnoreCaseUtf16(norm, target)) {
            if (should_add and !found) {
                if (out.items.len > 0) try out.append(gpa, ';');
                try out.appendSlice(gpa, target);
                found = true;
            }
            continue;
        }
        if (out.items.len > 0) try out.append(gpa, ';');
        try out.appendSlice(gpa, part);
    }

    if (should_add and !found and target.len > 0) {
        if (out.items.len > 0) try out.append(gpa, ';');
        try out.appendSlice(gpa, target);
    }

    return out.toOwnedSlice(gpa);
}

pub fn defaultConfigLua(theme_choice: u32) []const u8 {
    return if (theme_choice == 1)
        \\return {
        \\  editor = {
        \\    theme = "light",
        \\  },
        \\}
        \\
    else
        \\return {
        \\  editor = {
        \\    theme = "dark",
        \\  },
        \\}
        \\
    ;
}

test "computeUpdatedPathUtf16 adds, deduplicates, and removes cleanly" {
    const gpa = std.testing.allocator;
    const existing = std.unicode.utf8ToUtf16LeStringLiteral("C:\\Windows\\System32;C:\\Tools\\;");
    const target = std.unicode.utf8ToUtf16LeStringLiteral("C:\\Users\\kacpe\\AppData\\Local\\Programs\\Sweep\\");

    const added = try computeUpdatedPathUtf16(gpa, existing, target, true);
    defer gpa.free(added);
    const added_utf8 = try std.unicode.utf16LeToUtf8Alloc(gpa, added);
    defer gpa.free(added_utf8);
    try std.testing.expectEqualStrings(
        "C:\\Windows\\System32;C:\\Tools\\;C:\\Users\\kacpe\\AppData\\Local\\Programs\\Sweep",
        added_utf8,
    );

    const target_lower = std.unicode.utf8ToUtf16LeStringLiteral("c:\\users\\kacpe\\appdata\\local\\programs\\sweep");
    const deduped = try computeUpdatedPathUtf16(gpa, added, target_lower, true);
    defer gpa.free(deduped);
    const deduped_utf8 = try std.unicode.utf16LeToUtf8Alloc(gpa, deduped);
    defer gpa.free(deduped_utf8);
    try std.testing.expectEqualStrings(
        "C:\\Windows\\System32;C:\\Tools\\;c:\\users\\kacpe\\appdata\\local\\programs\\sweep",
        deduped_utf8,
    );

    const removed = try computeUpdatedPathUtf16(gpa, deduped, target, false);
    defer gpa.free(removed);
    const removed_utf8 = try std.unicode.utf16LeToUtf8Alloc(gpa, removed);
    defer gpa.free(removed_utf8);
    try std.testing.expectEqualStrings("C:\\Windows\\System32;C:\\Tools\\", removed_utf8);
}

test "archive header and entry round trip" {
    const gpa = std.testing.allocator;
    const sample = "hello sweep installer payload!";
    var comp_out: std.Io.Writer.Allocating = try .initCapacity(gpa, 256);
    defer comp_out.deinit();
    var comp_buf: [flate.max_window_len]u8 = undefined;
    var comp = try flate.Compress.init(&comp_out.writer, &comp_buf, .zlib, .default);
    try comp.writer.writeAll(sample);
    try comp.finish();

    var archive: std.Io.Writer.Allocating = try .initCapacity(gpa, 512);
    defer archive.deinit();
    try archive.writer.writeAll(magic);
    try archive.writer.writeInt(u16, 5, .little);
    try archive.writer.writeAll("0.1.0");
    try archive.writer.writeInt(u32, 1, .little);
    try archive.writer.writeInt(u16, 8, .little);
    try archive.writer.writeAll("test.txt");
    try archive.writer.writeInt(u64, sample.len, .little);
    try archive.writer.writeInt(u64, comp_out.written().len, .little);
    try archive.writer.writeInt(u32, std.hash.Crc32.hash(sample), .little);
    try archive.writer.writeAll(comp_out.written());

    const hdr = try parseHeader(archive.written());
    try std.testing.expectEqualStrings("0.1.0", hdr.version);
    try std.testing.expectEqual(@as(u32, 1), hdr.entry_count);

    var off = hdr.entries_offset;
    const entry = try nextEntry(archive.written(), &off);
    try std.testing.expect(isSafeEntryName(entry.name));
    const unpacked = try decompressEntry(gpa, entry);
    defer gpa.free(unpacked);
    try std.testing.expectEqualStrings(sample, unpacked);
}

test "isSafeEntryName rejects traversal and separators" {
    try std.testing.expect(isSafeEntryName("sweep.exe"));
    try std.testing.expect(!isSafeEntryName(""));
    try std.testing.expect(!isSafeEntryName("../sweep.exe"));
    try std.testing.expect(!isSafeEntryName("sub\\sweep.exe"));
    try std.testing.expect(!isSafeEntryName("C:sweep.exe"));
}
