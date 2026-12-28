const std = @import("std");
const PieceTable = @import("piece_table.zig").PieceTable;
const visual = @import("visual_col.zig");
const Allocator = std.mem.Allocator;

pub const continuation_indent = 2;

pub fn supports(table: *const PieceTable) bool {
    // Limit synchronous cold reflow, independent of the longest individual line.
    return table.totalBytes() < 8 * 1024 * 1024 and table.lineCount() <= 100_000;
}

pub const Row = struct {
    index: usize,
    line: usize,
    start: usize,
    end: usize,
    end_with_eol: usize,
    continuation: bool = false,
    last: bool = true,
    indent_cols: u16 = 0,

    pub fn indent(self: Row) usize {
        return if (self.continuation) self.indent_cols else 0;
    }

    pub fn containsCaret(self: Row, offset: usize) bool {
        return offset >= self.start and (offset < self.end or
            (self.last and (offset == self.end or offset < self.end_with_eol)));
    }
};

pub const View = struct {
    table: *const PieceTable,
    cache: ?*const Cache,

    pub fn count(self: View) usize {
        return self.table.lineCount() + if (self.cache) |cache| cache.breaks.items.len else @as(usize, 0);
    }

    /// Column limit every wrapped row fits within, continuation indent included; null when unwrapped.
    pub fn wrapColumns(self: View) ?usize {
        const cache = self.cache orelse return null;
        return cache.key.?.cols;
    }

    pub fn rowAt(self: View, index_in: usize) Row {
        const index = @min(index_in, self.count() - 1);
        if (self.cache) |cache| {
            // Every sparse entry starts at logical line + preceding wrap breaks.
            var lo: usize = 0;
            var hi: usize = cache.lines.items.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const item = cache.lines.items[mid];
                if (@as(usize, item.line) + item.first <= index) lo = mid + 1 else hi = mid;
            }
            if (lo != 0) {
                const item = cache.lines.items[lo - 1];
                const within = index - item.line - item.first;
                if (within <= item.count) return cache.wrappedRow(self.table, item, within);
                return logicalRow(self.table, index, index - item.first - item.count);
            }
        }
        return logicalRow(self.table, index, index);
    }

    pub fn rowForOffset(self: View, offset: usize) Row {
        const lc = self.table.offsetToLineCol(offset);
        if (self.cache) |cache| {
            const i = cache.lowerBound(lc.line);
            const first = cache.firstBreak(i);
            if (i < cache.lines.items.len and cache.lines.items[i].line == lc.line) {
                const item = cache.lines.items[i];
                const breaks = cache.breaks.items[first..][0..item.count];
                var lo: usize = 0;
                var hi: usize = breaks.len;
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    if (breaks[mid] <= lc.col) lo = mid + 1 else hi = mid;
                }
                return cache.wrappedRow(self.table, item, lo);
            }
            return logicalRow(self.table, lc.line + first, lc.line);
        }
        return logicalRow(self.table, lc.line, lc.line);
    }
};

fn logicalRow(table: *const PieceTable, index: usize, line: usize) Row {
    const range = table.lineRange(line);
    return .{ .index = index, .line = line, .start = range.start, .end = range.end, .end_with_eol = range.end_with_eol };
}

const Entry = struct { line: u32, first: u32, count: u32, indent: u16 = continuation_indent };
const Dirty = struct { start: usize, old_end: usize, new_end: usize };
const Key = struct { cols: usize, tab_size: u8 };

const Cache = struct {
    key: ?Key = null,
    used: u64 = 0,
    dirty: ?Dirty = null,
    lines: std.ArrayList(Entry) = .empty,
    breaks: std.ArrayList(u32) = .empty,

    fn lowerBound(self: *const Cache, line: usize) usize {
        var lo: usize = 0;
        var hi = self.lines.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.lines.items[mid].line < line) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    fn firstBreak(self: *const Cache, line_index: usize) usize {
        return if (line_index < self.lines.items.len) self.lines.items[line_index].first else self.breaks.items.len;
    }

    fn wrappedRow(self: *const Cache, table: *const PieceTable, item: Entry, within: usize) Row {
        const range = table.lineRange(item.line);
        const first: usize = item.first;
        const last = within == item.count;
        const end = if (last) range.end else range.start + self.breaks.items[first + within];
        return .{
            .index = @as(usize, item.line) + first + within,
            .line = item.line,
            .start = if (within == 0) range.start else range.start + self.breaks.items[first + within - 1],
            .end = end,
            .end_with_eol = if (last) range.end_with_eol else end,
            .continuation = within != 0,
            .last = last,
            .indent_cols = item.indent,
        };
    }

    fn changed(self: *Cache, start: usize, old_end: usize, new_end: usize) void {
        // Compose edits in the current coordinates. Before/after the dirty span,
        // unchanged lines retain their cached relative break offsets.
        self.dirty = if (self.dirty) |d| .{
            .start = @min(d.start, start),
            .old_end = d.old_end + (old_end -| d.new_end),
            .new_end = @max(d.new_end, old_end) - old_end + new_end,
        } else .{ .start = start, .old_end = old_end, .new_end = new_end };
    }

    fn rebuild(self: *Cache, gpa: Allocator, table: *const PieceTable, scratch: *Scratch) !void {
        const d = self.dirty orelse return;
        const key = self.key.?;
        const from = self.lowerBound(d.start);
        const to = self.lowerBound(d.old_end);
        const first = self.firstBreak(from);
        const last = self.firstBreak(to);
        scratch.lines.clearRetainingCapacity();
        scratch.breaks.clearRetainingCapacity();
        defer if (scratch.bytes.capacity > 64 * 1024) scratch.bytes.clearAndFree(gpa);
        const guaranteed_fit = key.cols / @max(key.tab_size, 1);
        const end = if (table.revision == 0 and !table.original_newlines_are_blocks and table.original_max_line_bytes <= guaranteed_fit) d.start else d.new_end;
        for (d.start..end) |line| {
            const range = table.lineRange(line);
            const len = range.end - range.start;
            if (len <= guaranteed_fit) continue;
            const bytes = table.contiguousSlice(range.start, range.end) orelse blk: {
                try scratch.bytes.resize(gpa, len);
                _ = table.copyRange(range.start, range.end, scratch.bytes.items);
                break :blk scratch.bytes.items;
            };
            var lead_cols: usize = 0;
            var first_non_ws: usize = bytes.len;
            for (bytes, 0..) |b, i| {
                if (b == ' ') {
                    lead_cols += 1;
                } else if (b == '\t') {
                    const tab = @max(key.tab_size, 1);
                    lead_cols += tab - (lead_cols % tab);
                } else {
                    first_non_ws = i;
                    break;
                }
            }
            const max_indent = if (key.cols > 12) @min(key.cols / 2, key.cols - 8) else @min(continuation_indent, key.cols -| 1);
            const wrap_indent: u16 = if (first_non_ws == bytes.len) 0 else @intCast(@min(lead_cols + continuation_indent, max_indent));
            const first_new = scratch.breaks.items.len;
            var pos: usize = 0;
            var cols = key.cols;
            while (pos < bytes.len) {
                const fit = visual.fittingPrefix(bytes[pos..], cols, key.tab_size);
                if (fit == 0 or pos + fit == bytes.len) break;
                const split = chooseWrapSplit(bytes[pos..], fit, if (pos == 0) first_non_ws else 0);
                pos += split;
                try scratch.breaks.append(gpa, @intCast(pos));
                cols = @max(1, key.cols - wrap_indent);
            }
            const n = scratch.breaks.items.len - first_new;
            if (n != 0) try scratch.lines.append(gpa, .{
                .line = @intCast(line),
                .first = @intCast(first + first_new),
                .count = @intCast(n),
                .indent = wrap_indent,
            });
        }

        try self.lines.ensureUnusedCapacity(gpa, scratch.lines.items.len -| (to - from));
        try self.breaks.ensureUnusedCapacity(gpa, scratch.breaks.items.len -| (last - first));
        self.lines.replaceRangeAssumeCapacity(from, to - from, scratch.lines.items);
        self.breaks.replaceRangeAssumeCapacity(first, last - first, scratch.breaks.items);
        const new_last = first + scratch.breaks.items.len;
        if (d.old_end != d.new_end or last != new_last) {
            for (self.lines.items[from + scratch.lines.items.len ..]) |*item| {
                item.line = @intCast(item.line - d.old_end + d.new_end);
                item.first = @intCast(item.first - last + new_last);
            }
        }
        self.dirty = null;
    }
};

fn leadingIndentCols(bytes: []const u8, tab_size: u8) usize {
    var col: usize = 0;
    const tab = @max(@as(usize, tab_size), 1);
    for (bytes) |b| {
        if (b == ' ') {
            col += 1;
        } else if (b == '\t') {
            col += tab - (col % tab);
        } else {
            break;
        }
    }
    return col;
}

fn isWrapDelimiter(b: u8) bool {
    return switch (b) {
        ',', ';', ':', '(', '[', '{', '/', '\\', '.', '=', '?', '&', '|', '+', '-', '*', '<', '>' => true,
        else => false,
    };
}

fn chooseWrapSplit(slice: []const u8, fit: usize, min_ws_after: usize) usize {
    if (fit <= 1) return fit;
    const half = fit / 2;
    // Tier 1: whitespace in the right half, skipping leading indentation on row 0.
    var split = fit;
    while (split > half) : (split -= 1) {
        const b = slice[split - 1];
        if ((b == ' ' or b == '\t') and split - 1 > min_ws_after) return split;
    }
    // Tier 2: code/path delimiter in the right half.
    split = fit;
    while (split > half) : (split -= 1) {
        if (isWrapDelimiter(slice[split - 1]) and split - 1 >= min_ws_after) return split;
    }
    // Tier 1b: earlier whitespace down to one third of the row before hard-wrapping.
    const third = @max(@as(usize, 1), fit / 3);
    split = half;
    while (split > third) : (split -= 1) {
        const b = slice[split - 1];
        if ((b == ' ' or b == '\t') and split - 1 > min_ws_after) return split;
    }
    // Tier 3: hard wrap when no clean boundary is nearby.
    return fit;
}

const Scratch = struct {
    bytes: std.ArrayList(u8) = .empty,
    lines: std.ArrayList(Entry) = .empty,
    breaks: std.ArrayList(u32) = .empty,
};

pub const CacheSet = struct {
    slots: [3]Cache = @splat(.{}),
    clock: u64 = 0,
    scratch: Scratch = .{},

    pub fn deinit(self: *CacheSet, gpa: Allocator) void {
        for (&self.slots) |*slot| {
            slot.lines.deinit(gpa);
            slot.breaks.deinit(gpa);
        }
        self.scratch.bytes.deinit(gpa);
        self.scratch.lines.deinit(gpa);
        self.scratch.breaks.deinit(gpa);
    }

    pub fn hasCache(self: *const CacheSet) bool {
        return self.clock != 0;
    }

    pub fn changed(self: *CacheSet, start: usize, old_end: usize, new_end: usize) void {
        for (&self.slots) |*slot| {
            if (slot.key != null) slot.changed(start, old_end, new_end);
        }
    }

    pub fn prepare(table: *PieceTable, gpa: Allocator, cols: ?u16, tab_size: u8) View {
        const width = cols orelse return .{ .table = table, .cache = null };
        const self = &table.wrap_cache;
        const key: Key = .{ .cols = @max(width, continuation_indent + 1), .tab_size = tab_size };
        var slot = &self.slots[0];
        for (&self.slots) |*candidate| {
            if (candidate.key != null and std.meta.eql(candidate.key.?, key)) {
                slot = candidate;
                break;
            }
            if (candidate.used < slot.used) slot = candidate;
        }
        self.clock +%= 1;
        slot.used = self.clock;
        if (slot.key == null or !std.meta.eql(slot.key.?, key)) {
            slot.key = key;
            slot.lines.clearRetainingCapacity();
            slot.breaks.clearRetainingCapacity();
            slot.dirty = .{ .start = 0, .old_end = 0, .new_end = table.lineCount() };
        }
        slot.rebuild(gpa, table, &self.scratch) catch return .{ .table = table, .cache = null };
        return .{ .table = table, .cache = slot };
    }
};

test "soft wrap maps tabs, Unicode and CRLF without adding logical lines" {
    const gpa = std.testing.allocator;
    var table = try PieceTable.initFromBytes(gpa, "a\r\n\t😀word-long\r\nz\n");
    defer table.deinit(gpa);
    const view = CacheSet.prepare(&table, gpa, 8, 4);
    try std.testing.expectEqual(@as(usize, 4), table.lineCount());
    try std.testing.expectEqual(@as(usize, 6), view.count());
    const first = view.rowAt(1);
    const second = view.rowAt(2);
    try std.testing.expectEqual(@as(usize, 1), second.line);
    try std.testing.expect(second.continuation and !first.last);
    try std.testing.expectEqual(first.end, second.start);
    try std.testing.expectEqual(second, view.rowForOffset(second.start));
    try std.testing.expect(!first.containsCaret(second.start));
    try std.testing.expect(view.rowAt(3).last);
    try std.testing.expectEqual(@as(usize, 2), view.rowAt(4).line);
}

test "incremental wraps equal a cold layout after batched edits and across widths" {
    const gpa = std.testing.allocator;
    var table = try PieceTable.initFromBytes(gpa, "abc long line here\nshort\n  abc def long tail\nlast row and more\n");
    defer table.deinit(gpa);
    const widths = [_]u16{ 8, 12, 24 };
    for (widths) |width| _ = CacheSet.prepare(&table, gpa, width, 4);
    try table.insert(gpa, 4, "word\n");
    try table.delete(gpa, table.lineRange(3).start, 7);
    try table.insert(gpa, 0, "prefix ");
    try table.delete(gpa, table.lineRange(2).end, 1);
    const bytes = try table.toOwnedBytes(gpa);
    defer gpa.free(bytes);
    var cold = try PieceTable.initFromBytes(gpa, bytes);
    defer cold.deinit(gpa);
    for (widths) |width| {
        const warm = CacheSet.prepare(&table, gpa, width, 4);
        const fresh = CacheSet.prepare(&cold, gpa, width, 4);
        try std.testing.expectEqual(fresh.count(), warm.count());
        for (0..fresh.count()) |row| try std.testing.expectEqual(fresh.rowAt(row), warm.rowAt(row));
        for (0..bytes.len + 1) |offset| try std.testing.expectEqual(fresh.rowForOffset(offset), warm.rowForOffset(offset));
    }
}

test "incremental wrapping agrees with cold layout after mixed line edits" {
    const gpa = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xface);
    const rand = prng.random();
    var table = try PieceTable.initFromBytes(gpa, "a whole wrapped line\nmore words and things\n");
    defer table.deinit(gpa);
    for (0..120) |_| {
        _ = CacheSet.prepare(&table, gpa, 8, 4);
        for (0..4) |_| {
            const start = rand.uintLessThan(usize, table.totalBytes() + 1);
            if (rand.boolean()) {
                try table.insert(gpa, start, if (rand.boolean()) "ab\tcd\r\n" else "abcdefghijkl");
            } else {
                try table.delete(gpa, start, rand.uintLessThan(usize, 20));
            }
        }
        const bytes = try table.toOwnedBytes(gpa);
        defer gpa.free(bytes);
        var cold = try PieceTable.initFromBytes(gpa, bytes);
        defer cold.deinit(gpa);
        const warm = CacheSet.prepare(&table, gpa, 8, 4);
        const expected = CacheSet.prepare(&cold, gpa, 8, 4);
        try std.testing.expectEqual(expected.count(), warm.count());
        for (0..warm.count()) |row| try std.testing.expectEqual(expected.rowAt(row), warm.rowAt(row));
    }
}

test "a long unbroken identifier remains reachable past the initial draw limit" {
    const gpa = std.testing.allocator;
    const bytes = try gpa.alloc(u8, 70_000);
    @memset(bytes, 'x');
    var table = PieceTable.initFromOwnedBytes(gpa, bytes) catch |err| {
        gpa.free(bytes);
        return err;
    };
    defer table.deinit(gpa);
    const view = CacheSet.prepare(&table, gpa, 80, 4);
    const row = view.rowForOffset(68_211);
    try std.testing.expectEqual(@as(usize, 0), row.line);
    try std.testing.expect(row.continuation and row.containsCaret(68_211));
    try std.testing.expectEqual(row, view.rowAt(row.index));
    try std.testing.expectEqual(@as(usize, 70_000), view.rowAt(view.count() - 1).end);
}

test "minimum wrap width makes progress across wide glyphs, tabs, and combining marks" {
    const gpa = std.testing.allocator;
    const text = "a\u{0301}😀\t😀b";
    var table = try PieceTable.initFromBytes(gpa, text);
    defer table.deinit(gpa);
    const view = CacheSet.prepare(&table, gpa, 3, 4);
    try std.testing.expect(view.count() >= 4);
    var expected_start: usize = 0;
    for (0..view.count()) |i| {
        const r = view.rowAt(i);
        try std.testing.expectEqual(expected_start, r.start);
        try std.testing.expect(r.end > r.start);
        try std.testing.expect(std.unicode.utf8ValidateSlice(text[r.start..r.end]));
        expected_start = r.end;
    }
    try std.testing.expectEqual(text.len, expected_start);
}

test "smart wrap breaks at code and path delimiters" {
    const gpa = std.testing.allocator;
    const call = "foo.bar(alpha,beta,gamma)";
    var call_table = try PieceTable.initFromBytes(gpa, call);
    defer call_table.deinit(gpa);
    const call_view = CacheSet.prepare(&call_table, gpa, 16, 4);
    try std.testing.expect(call_view.count() >= 2);
    const r0 = call_view.rowAt(0);
    const r1 = call_view.rowAt(1);
    try std.testing.expect(isWrapDelimiter(call[r0.end - 1]));
    try std.testing.expectEqual(r0.end, r1.start);

    const path = "C:\\Users\\dev\\projects\\sweep\\src\\main.zig";
    var path_table = try PieceTable.initFromBytes(gpa, path);
    defer path_table.deinit(gpa);
    const path_view = CacheSet.prepare(&path_table, gpa, 24, 4);
    try std.testing.expect(path_view.count() >= 2);
    const pr0 = path_view.rowAt(0);
    try std.testing.expectEqual(@as(u8, '\\'), path[pr0.end - 1]);
}

test "smart wrap applies hanging continuation indent and clamps deep nesting" {
    const gpa = std.testing.allocator;
    const indented = "    alpha beta gamma delta epsilon";
    var table = try PieceTable.initFromBytes(gpa, indented);
    defer table.deinit(gpa);
    const view = CacheSet.prepare(&table, gpa, 20, 4);
    try std.testing.expect(view.count() >= 2);
    try std.testing.expectEqual(@as(usize, 0), view.rowAt(0).indent());
    try std.testing.expectEqual(@as(usize, 6), view.rowAt(1).indent());
    try std.testing.expectEqual(@as(u8, ' '), indented[view.rowAt(0).end - 1]);

    const deep = "                alpha beta gamma delta";
    var deep_table = try PieceTable.initFromBytes(gpa, deep);
    defer deep_table.deinit(gpa);
    const deep_view = CacheSet.prepare(&deep_table, gpa, 20, 4);
    try std.testing.expect(deep_view.count() >= 2);
    // Deep indentation is clamped to min(cols / 2, cols - 8) = 10.
    try std.testing.expectEqual(@as(usize, 10), deep_view.rowAt(1).indent());
}

test "smart wrap handles whitespace-only lines, narrow widths, and Polish UTF-8" {
    const gpa = std.testing.allocator;
    const spaces: [64]u8 = @splat(' ');
    var ws_table = try PieceTable.initFromBytes(gpa, &spaces);
    defer ws_table.deinit(gpa);
    for ([_]u16{ 3, 4, 12, 13 }) |cols| {
        const view = CacheSet.prepare(&ws_table, gpa, cols, 4);
        try std.testing.expect(view.count() >= 2);
        try std.testing.expectEqual(@as(usize, 0), view.rowAt(1).indent());
        try std.testing.expectEqual(spaces.len, view.rowAt(view.count() - 1).end);
    }

    const polish = "    zażółć gęślą jaźń,śćiągnij/ścieżka\\plik.zig";
    var pl_table = try PieceTable.initFromBytes(gpa, polish);
    defer pl_table.deinit(gpa);
    for ([_]u16{ 3, 4, 12, 13 }) |cols| {
        const view = CacheSet.prepare(&pl_table, gpa, cols, 4);
        var pos: usize = 0;
        for (0..view.count()) |i| {
            const r = view.rowAt(i);
            try std.testing.expectEqual(pos, r.start);
            try std.testing.expect(std.unicode.utf8ValidateSlice(polish[r.start..r.end]));
            pos = r.end;
        }
        try std.testing.expectEqual(polish.len, pos);
    }
}
