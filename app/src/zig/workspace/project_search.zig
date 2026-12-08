const std = @import("std");
const FileTree = @import("file_tree.zig").FileTree;
const Allocator = std.mem.Allocator;

pub const Match = struct { path: []const u8, line: usize, column: usize, preview: []const u8 };
pub const Results = struct { matches: std.ArrayList(Match) = .empty, limited: bool = false };
const Cancelled = std.atomic.Value(bool);
const max_file_bytes = 1024 * 1024;
const max_total_bytes = 64 * max_file_bytes;
const max_entries = 20_000;
const max_results = 200;

/// The caller owns an arena for the results and opens root for iteration.
pub fn scan(arena: Allocator, io: std.Io, root: std.Io.Dir, query: []const u8, cancelled: *const Cancelled) !Results {
    if (cancelled.load(.acquire)) return error.Cancelled;
    if (query.len == 0 or std.mem.indexOfAny(u8, query, "\r\n") != null) return .{};
    const buffer = try std.heap.page_allocator.alloc(u8, max_file_bytes + 1);
    defer std.heap.page_allocator.free(buffer);
    var scanner = Scanner{ .arena = arena, .io = io, .query = query, .cancelled = cancelled, .buffer = buffer };
    try scanner.walk(root, 0, 0);
    return scanner.results;
}

const Scanner = struct {
    arena: Allocator,
    io: std.Io,
    query: []const u8,
    cancelled: *const Cancelled,
    buffer: []u8,
    path: [4096]u8 = undefined,
    entries: usize = 0,
    read_budget: usize = max_total_bytes,
    results: Results = .{},

    fn walk(self: *Scanner, dir: std.Io.Dir, prefix: usize, depth: usize) anyerror!void {
        var iter = dir.iterate();
        while (true) {
            if (self.cancelled.load(.acquire)) return error.Cancelled;
            if (self.results.limited) return;
            const entry = (try iter.next(self.io)) orelse return;
            if (self.entries == max_entries) {
                self.results.limited = true;
                return;
            }
            self.entries += 1;
            const end = prefix + entry.name.len;
            if (end >= self.path.len or !std.unicode.utf8ValidateSlice(entry.name)) continue;
            @memcpy(self.path[prefix..end], entry.name);
            switch (entry.kind) {
                .directory => {
                    if (depth == FileTree.max_depth or FileTree.shouldSkipDir(entry.name)) continue;
                    const child = dir.openDir(self.io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
                    defer child.close(self.io);
                    self.path[end] = std.fs.path.sep;
                    self.walk(child, end + 1, depth + 1) catch |err| switch (err) {
                        error.Cancelled, error.OutOfMemory => return err,
                        else => continue,
                    };
                },
                .file => {
                    if (std.ascii.eqlIgnoreCase(entry.name, ".git")) continue;
                    try self.scanFile(dir, entry.name, self.path[0..end]);
                },
                else => {},
            }
        }
    }

    fn scanFile(self: *Scanner, dir: std.Io.Dir, name: []const u8, path: []const u8) !void {
        const file = dir.openFile(self.io, name, .{ .follow_symlinks = false }) catch return;
        defer file.close(self.io);
        const info = file.stat(self.io) catch return;
        if (info.kind != .file or info.size > max_file_bytes) return;
        const size: usize = @intCast(info.size);
        if (size == 0) return;
        if (size + 1 > self.read_budget) {
            self.results.limited = true;
            return;
        }
        self.read_budget -= size + 1;
        const n = file.readPositionalAll(self.io, self.buffer[0 .. size + 1], 0) catch return;
        if (n != size) return;
        const bytes = self.buffer[0..n];
        const first_hit = std.mem.find(u8, bytes, self.query) orelse return;
        if (std.mem.findScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes)) return;
        var hit = first_hit;
        var line_no = std.mem.countScalar(u8, bytes[0..hit], '\n');
        var line_start: usize = if (std.mem.findScalarLast(u8, bytes[0..hit], '\n')) |nl| nl + 1 else 0;
        var saved_path: ?[]const u8 = null;
        while (true) {
            if (self.cancelled.load(.acquire)) return error.Cancelled;
            const line_end = std.mem.findScalarPos(u8, bytes, hit, '\n') orelse bytes.len;
            const raw = bytes[line_start..line_end];
            const line = if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
            const column = hit - line_start;
            if (column + self.query.len <= line.len) {
                if (saved_path == null) saved_path = try self.arena.dupe(u8, path);
                var start = column -| 32;
                while (start < column and (line[start] & 0xc0) == 0x80) start += 1;
                var end = @min(start + 180, line.len);
                while (end < line.len and (line[end] & 0xc0) == 0x80) end -= 1;
                try self.results.matches.append(self.arena, .{
                    .path = saved_path.?,
                    .line = line_no,
                    .column = column,
                    .preview = try self.arena.dupe(u8, line[start..end]),
                });
                if (self.results.matches.items.len == max_results) {
                    self.results.limited = true;
                    return;
                }
            }
            if (line_end == bytes.len) break;
            const next_start = line_end + 1;
            const next_hit = std.mem.findPos(u8, bytes, next_start, self.query) orelse break;
            line_no += 1 + std.mem.countScalar(u8, bytes[next_start..next_hit], '\n');
            line_start = if (std.mem.findScalarLast(u8, bytes[next_start..next_hit], '\n')) |rel| next_start + rel + 1 else next_start;
            hit = next_hit;
        }
    }
};

test "finds literal text with a relative path and byte position" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDir(io, "src", .default_dir);
    const path = "src" ++ std.fs.path.sep_str ++ "code.txt";
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "nothing\r\né Needle[ twice Needle[\r\nneedle[\n" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cancelled: Cancelled = .init(false);
    const result = try scan(arena.allocator(), io, tmp.dir, "Needle[", &cancelled);
    try std.testing.expectEqual(@as(usize, 1), result.matches.items.len);
    try std.testing.expectEqualStrings(path, result.matches.items[0].path);
    try std.testing.expectEqual(@as(usize, 1), result.matches.items[0].line);
    try std.testing.expectEqual(@as(usize, 3), result.matches.items[0].column);
    try std.testing.expectEqualStrings("é Needle[ twice Needle[", result.matches.items[0].preview);
}

test "stops when the result budget is exhausted" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    var bytes: [200 * 6]u8 = undefined;
    for (0..200) |i| @memcpy(bytes[i * 6 ..][0..6], "match\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "many.txt", .data = &bytes });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cancelled: Cancelled = .init(false);
    const result = try scan(arena.allocator(), io, tmp.dir, "match", &cancelled);
    try std.testing.expectEqual(@as(usize, max_results), result.matches.items.len);
    try std.testing.expect(result.limited);
}

test "does not search ignored directories or non-UTF-8 text" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDir(io, "node_modules", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules" ++ std.fs.path.sep_str ++ "dep.txt", .data = "match" });
    try tmp.dir.writeFile(io, .{ .sub_path = "binary", .data = "match\x00" });
    try tmp.dir.writeFile(io, .{ .sub_path = "invalid", .data = "match\xff" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cancelled: Cancelled = .init(false);
    const result = try scan(arena.allocator(), io, tmp.dir, "match", &cancelled);
    try std.testing.expectEqual(@as(usize, 0), result.matches.items.len);
}

test "cancellation wins before traversal" {
    const cancelled: Cancelled = .init(true);
    try std.testing.expectError(error.Cancelled, scan(std.testing.allocator, std.testing.io, std.Io.Dir.cwd(), "match", &cancelled));
}
