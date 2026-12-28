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

    var path_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer path_arena.deinit();
    var files: std.ArrayList([]const u8) = .empty;
    var collector = Collector{ .arena = path_arena.allocator(), .io = io, .cancelled = cancelled, .files = &files };
    try collector.walk(root, 0, 0);

    if (files.items.len == 0) return .{ .limited = collector.limited };

    var state = ParallelState{
        .io = io,
        .root = root,
        .query = query,
        .cancelled = cancelled,
        .files = files.items,
        .result_arena = arena,
        .limited = collector.limited,
    };

    const worker_count: usize = if (files.items.len < 8)
        1
    else
        @min(@max(std.Thread.getCpuCount() catch 4, 2), @min(@as(usize, 8), files.items.len / 4));

    if (worker_count <= 1) {
        state.worker();
    } else {
        var threads: [8]std.Thread = undefined;
        var spawned: usize = 0;
        for (0..worker_count - 1) |_| {
            threads[spawned] = std.Thread.spawn(.{}, ParallelState.worker, .{&state}) catch break;
            spawned += 1;
        }
        state.worker();
        for (threads[0..spawned]) |t| t.join();
    }

    if (state.err) |e| return e;
    if (cancelled.load(.acquire)) return error.Cancelled;
    if (state.ranked.items.len > 1) {
        std.mem.sort(RankedMatch, state.ranked.items, {}, struct {
            fn lt(_: void, a: RankedMatch, b: RankedMatch) bool {
                if (a.file_idx != b.file_idx) return a.file_idx < b.file_idx;
                if (a.match.line != b.match.line) return a.match.line < b.match.line;
                return a.match.column < b.match.column;
            }
        }.lt);
    }
    var out_matches: std.ArrayList(Match) = .empty;
    try out_matches.ensureTotalCapacity(arena, state.ranked.items.len);
    for (state.ranked.items) |rm| out_matches.appendAssumeCapacity(rm.match);
    return .{ .matches = out_matches, .limited = state.limited };
}

const Collector = struct {
    arena: Allocator,
    io: std.Io,
    cancelled: *const Cancelled,
    files: *std.ArrayList([]const u8),
    path: [4096]u8 = undefined,
    entries: usize = 0,
    limited: bool = false,

    fn walk(self: *Collector, dir: std.Io.Dir, prefix: usize, depth: usize) anyerror!void {
        var iter = dir.iterate();
        while (true) {
            if (self.cancelled.load(.acquire)) return error.Cancelled;
            if (self.limited) return;
            const entry = (try iter.next(self.io)) orelse return;
            if (self.entries == max_entries) {
                self.limited = true;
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
                    const rel = try self.arena.dupe(u8, self.path[0..end]);
                    try self.files.append(self.arena, rel);
                },
                else => {},
            }
        }
    }
};

const RankedMatch = struct { file_idx: usize, match: Match };
const LocalMatch = struct { line: usize, column: usize, preview: []const u8 };

const ParallelState = struct {
    io: std.Io,
    root: std.Io.Dir,
    query: []const u8,
    cancelled: *const Cancelled,
    files: []const []const u8,
    result_arena: Allocator,
    next_index: std.atomic.Value(usize) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    read_budget: std.atomic.Value(usize) = .init(max_total_bytes),
    mutex: std.Io.Mutex = .init,
    ranked: std.ArrayList(RankedMatch) = .empty,
    limited: bool = false,
    err: ?anyerror = null,

    fn worker(self: *ParallelState) void {
        var buffer = std.heap.page_allocator.alloc(u8, 64 * 1024) catch |e| {
            self.recordError(e);
            return;
        };
        defer std.heap.page_allocator.free(buffer);

        var local_matches: std.ArrayList(LocalMatch) = .empty;
        defer local_matches.deinit(std.heap.page_allocator);

        while (true) {
            if (self.cancelled.load(.acquire) or self.stop.load(.acquire)) return;
            const idx = self.next_index.fetchAdd(1, .monotonic);
            if (idx >= self.files.len) return;
            const rel_path = self.files[idx];
            self.scanFile(rel_path, &buffer, &local_matches);
            if (local_matches.items.len > 0 and !self.cancelled.load(.acquire) and !self.stop.load(.acquire)) {
                self.flushMatches(idx, rel_path, local_matches.items);
            }
            local_matches.clearRetainingCapacity();
        }
    }

    fn recordError(self: *ParallelState, e: anyerror) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.err == null) self.err = e;
        self.stop.store(true, .release);
    }

    fn flushMatches(self: *ParallelState, file_idx: usize, rel_path: []const u8, batch: []const LocalMatch) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.err != null or self.cancelled.load(.acquire)) return;
        if (self.ranked.items.len >= max_results) {
            self.limited = true;
            self.stop.store(true, .release);
            return;
        }
        const path_owned = self.result_arena.dupe(u8, rel_path) catch |e| {
            if (self.err == null) self.err = e;
            self.stop.store(true, .release);
            return;
        };
        for (batch) |m| {
            if (self.ranked.items.len >= max_results) {
                self.limited = true;
                self.stop.store(true, .release);
                return;
            }
            const preview_owned = self.result_arena.dupe(u8, m.preview) catch |e| {
                if (self.err == null) self.err = e;
                self.stop.store(true, .release);
                return;
            };
            self.ranked.append(self.result_arena, .{
                .file_idx = file_idx,
                .match = .{
                    .path = path_owned,
                    .line = m.line,
                    .column = m.column,
                    .preview = preview_owned,
                },
            }) catch |e| {
                if (self.err == null) self.err = e;
                self.stop.store(true, .release);
                return;
            };
            if (self.ranked.items.len == max_results) {
                self.limited = true;
                self.stop.store(true, .release);
                return;
            }
        }
    }

    fn scanFile(self: *ParallelState, rel_path: []const u8, buffer: *[]u8, out: *std.ArrayList(LocalMatch)) void {
        const file = self.root.openFile(self.io, rel_path, .{ .follow_symlinks = false }) catch return;
        defer file.close(self.io);
        const info = file.stat(self.io) catch return;
        if (info.kind != .file or info.size > max_file_bytes) return;
        const size: usize = @intCast(info.size);
        if (size == 0) return;

        // Reserve read budget atomically.
        const need = size + 1;
        var cur = self.read_budget.load(.monotonic);
        while (true) {
            if (need > cur) {
                self.mutex.lockUncancelable(self.io);
                self.limited = true;
                self.mutex.unlock(self.io);
                self.stop.store(true, .release);
                return;
            }
            if (self.read_budget.cmpxchgWeak(cur, cur - need, .monotonic, .monotonic)) |prev| {
                cur = prev;
            } else break;
        }

        if (need > buffer.len) {
            const next_cap = @min(max_file_bytes + 1, @max(need, buffer.len * 2));
            const next_buf = std.heap.page_allocator.alloc(u8, next_cap) catch |e| {
                self.recordError(e);
                return;
            };
            std.heap.page_allocator.free(buffer.*);
            buffer.* = next_buf;
        }

        const n = file.readPositionalAll(self.io, buffer.*[0..need], 0) catch return;
        if (n != size) return;
        const bytes = buffer.*[0..n];
        const first_hit = std.mem.find(u8, bytes, self.query) orelse return;
        if (std.mem.findScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes)) return;
        var hit = first_hit;
        var line_no = std.mem.countScalar(u8, bytes[0..hit], '\n');
        var line_start: usize = if (std.mem.findScalarLast(u8, bytes[0..hit], '\n')) |nl| nl + 1 else 0;
        while (true) {
            if (self.cancelled.load(.acquire) or self.stop.load(.acquire)) return;
            const line_end = std.mem.findScalarPos(u8, bytes, hit, '\n') orelse bytes.len;
            const raw = bytes[line_start..line_end];
            const line = if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
            const column = hit - line_start;
            if (column + self.query.len <= line.len) {
                var start = column -| 32;
                while (start < column and (line[start] & 0xc0) == 0x80) start += 1;
                var end = @min(start + 180, line.len);
                while (end < line.len and (line[end] & 0xc0) == 0x80) end -= 1;
                out.append(std.heap.page_allocator, .{
                    .line = line_no,
                    .column = column,
                    .preview = line[start..end],
                }) catch |e| {
                    self.recordError(e);
                    return;
                };
                if (out.items.len == max_results) return;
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
