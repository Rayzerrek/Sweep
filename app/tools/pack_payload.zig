const std = @import("std");
const flate = std.compress.flate;

pub const magic = "SWPK0001";

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 4) {
        std.debug.print("usage: pack_payload <out_bin> <version> <name=path>...\n", .{});
        return error.InvalidArguments;
    }

    const out_path = args[1];
    const version = args[2];
    const entries_args = args[3..];

    var archive: std.Io.Writer.Allocating = try .initCapacity(gpa, 1024 * 1024);
    defer archive.deinit();

    try archive.writer.writeAll(magic);
    try archive.writer.writeInt(u16, @intCast(version.len), .little);
    try archive.writer.writeAll(version);
    try archive.writer.writeInt(u32, @intCast(entries_args.len), .little);

    var comp_buf: [flate.max_window_len]u8 = undefined;

    for (entries_args) |spec| {
        const eq_idx = std.mem.indexOfScalar(u8, spec, '=') orelse return error.InvalidEntrySpec;
        const entry_name = spec[0..eq_idx];
        const src_path = spec[eq_idx + 1 ..];

        const raw = try std.Io.Dir.cwd().readFileAlloc(io, src_path, gpa, .limited(64 * 1024 * 1024));
        defer gpa.free(raw);

        const crc = std.hash.Crc32.hash(raw);

        var comp_out: std.Io.Writer.Allocating = try .initCapacity(gpa, @max(4096, raw.len / 2));
        defer comp_out.deinit();

        var comp = try flate.Compress.init(&comp_out.writer, &comp_buf, .zlib, .default);
        try comp.writer.writeAll(raw);
        try comp.finish();

        const compressed = comp_out.written();

        try archive.writer.writeInt(u16, @intCast(entry_name.len), .little);
        try archive.writer.writeAll(entry_name);
        try archive.writer.writeInt(u64, raw.len, .little);
        try archive.writer.writeInt(u64, compressed.len, .little);
        try archive.writer.writeInt(u32, crc, .little);
        try archive.writer.writeAll(compressed);
    }

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = archive.written() });
}
