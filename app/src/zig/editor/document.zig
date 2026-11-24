const std = @import("std");
const pt = @import("piece_table.zig");
const cursor = @import("cursor.zig");
const history = @import("history.zig");
const syntax = @import("syntax.zig");
const search = @import("search.zig");

pub const PieceTable = pt.PieceTable;
pub const LineEnding = pt.LineEnding;
pub const Selection = cursor.Selection;
pub const CursorSet = cursor.CursorSet;
pub const History = history.History;
pub const EditOp = history.EditOp;
pub const EditKind = history.EditKind;
pub const Language = syntax.Language;
pub const SyntaxCache = syntax.SyntaxCache;
pub const SearchState = search.SearchState;
pub const TextEdit = struct { start: usize, end: usize, text: []const u8 };

pub const Document = struct {
    id: u32,
    table: PieceTable,
    cursors: CursorSet,
    history: History,
    syntax_cache: SyntaxCache,
    search: SearchState,
    language: Language,
    path: ?[]u8,
    display_name: []u8,
    scroll_y: f32,
    target_scroll_y: f32,
    scroll_x: f32,
    target_scroll_x: f32,
    max_line_w: f32,
    tab_size: u8,
    insert_spaces: bool,

    pub fn initEmpty(gpa: std.mem.Allocator, id: u32, name: []const u8) !Document {
        const display = try gpa.dupe(u8, name);
        errdefer gpa.free(display);
        var cursors = try CursorSet.init(gpa);
        errdefer cursors.deinit(gpa);
        var syntax_cache = SyntaxCache.init();
        errdefer syntax_cache.deinit(gpa);
        try syntax_cache.ensureLineCount(gpa, 1);

        return .{
            .id = id,
            .table = PieceTable.initEmpty(),
            .cursors = cursors,
            .history = History.init(),
            .syntax_cache = syntax_cache,
            .search = SearchState.init(),
            .language = .plain,
            .path = null,
            .display_name = display,
            .scroll_y = 0,
            .target_scroll_y = 0,
            .scroll_x = 0,
            .target_scroll_x = 0,
            .max_line_w = 0,
            .tab_size = 4,
            .insert_spaces = true,
        };
    }

    pub fn initFromFileBytes(gpa: std.mem.Allocator, id: u32, path_in: ?[]const u8, bytes: []const u8) !Document {
        var table = try PieceTable.initFromBytes(gpa, bytes);
        errdefer table.deinit(gpa);

        var cursors = try CursorSet.init(gpa);
        errdefer cursors.deinit(gpa);

        var syntax_cache = SyntaxCache.init();
        errdefer syntax_cache.deinit(gpa);
        try syntax_cache.ensureLineCount(gpa, table.lineCount());

        const path_owned: ?[]u8 = if (path_in) |p| try gpa.dupe(u8, p) else null;
        errdefer if (path_owned) |p| gpa.free(p);

        const name_slice = if (path_in) |p| baseName(p) else "untitled";
        const display = try gpa.dupe(u8, name_slice);
        errdefer gpa.free(display);

        const lang: Language = if (path_in) |p| Language.fromPath(p) else .plain;

        return .{
            .id = id,
            .table = table,
            .cursors = cursors,
            .history = History.init(),
            .syntax_cache = syntax_cache,
            .search = SearchState.init(),
            .language = lang,
            .path = path_owned,
            .display_name = display,
            .scroll_y = 0,
            .target_scroll_y = 0,
            .scroll_x = 0,
            .target_scroll_x = 0,
            .max_line_w = 0,
            .tab_size = 4,
            .insert_spaces = true,
        };
    }

    pub fn deinit(self: *Document, gpa: std.mem.Allocator) void {
        self.table.deinit(gpa);
        self.cursors.deinit(gpa);
        self.history.deinit(gpa);
        self.syntax_cache.deinit(gpa);
        self.search.deinit(gpa);
        if (self.path) |p| gpa.free(p);
        gpa.free(self.display_name);
        self.* = undefined;
    }

    pub fn isDirty(self: *const Document) bool {
        return self.history.isDirty();
    }

    pub fn markSaved(self: *Document) void {
        self.history.markSaved();
    }

    pub fn setFilePath(self: *Document, gpa: std.mem.Allocator, new_path: []const u8) !void {
        const p = try gpa.dupe(u8, new_path);
        errdefer gpa.free(p);
        const name = try gpa.dupe(u8, baseName(new_path));
        if (self.path) |old| gpa.free(old);
        gpa.free(self.display_name);
        self.path = p;
        self.display_name = name;
        self.language = Language.fromPath(new_path);
        self.syntax_cache.reset();
        try self.syntax_cache.ensureLineCount(gpa, self.table.lineCount());
    }

    pub fn exportBytes(self: *const Document, gpa: std.mem.Allocator) ![]u8 {
        return self.table.toOwnedBytes(gpa);
    }

    pub fn lineCount(self: *const Document) usize {
        return self.table.lineCount();
    }

    fn invalidateFromOffset(self: *Document, gpa: std.mem.Allocator, offset: usize) !void {
        const line = self.table.offsetToLineCol(offset).line;
        try self.syntax_cache.ensureLineCount(gpa, self.table.lineCount());
        self.syntax_cache.invalidateFrom(line);
    }

    pub fn insertText(self: *Document, gpa: std.mem.Allocator, text: []const u8, timestamp_ms: i64) !void {
        if (text.len == 0) return;
        const before_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(before_cursors);
        const before_primary = self.cursors.primary;

        var ops: std.ArrayList(EditOp) = .empty;
        errdefer {
            for (ops.items) |op| op.deinit(gpa);
            ops.deinit(gpa);
        }

        // Apply from end to start so earlier offsets remain valid.
        const count = self.cursors.items.items.len;
        var min_line: usize = std.math.maxInt(usize);

        // We record ops in ascending offset order after computing each cursor's adjusted offset,
        // or apply backwards and compute final positions cleanly.
        var i = count;
        while (i > 0) {
            i -= 1;
            const sel = self.cursors.items.items[i];
            const s = sel.start();
            const e = sel.end();
            const del = try self.table.copyRangeAlloc(gpa, s, e);
            errdefer if (del.len > 0) gpa.free(del);
            if (e > s) try self.table.delete(gpa, s, e - s);
            try self.table.insert(gpa, s, text);
            const ins = try gpa.dupe(u8, text);
            errdefer gpa.free(ins);

            try ops.append(gpa, .{
                .offset = s,
                .deleted = del,
                .inserted = ins,
            });
            const lc = self.table.offsetToLineCol(s);
            min_line = @min(min_line, lc.line);
        }

        // Reverse ops to ascending order so undo/redo replay is consistent.
        std.mem.reverse(EditOp, ops.items);

        // Update cursor positions in ascending order.
        var cumulative_delta: isize = 0;
        for (self.cursors.items.items, 0..) |*sel, c_idx| {
            const orig = before_cursors[c_idx];
            const s = orig.start();
            const e = orig.end();
            const new_pos = @as(usize, @intCast(@as(isize, @intCast(s)) + cumulative_delta)) + text.len;
            sel.* = Selection.caret(new_pos);
            cumulative_delta += @as(isize, @intCast(text.len)) - @as(isize, @intCast(e - s));
        }
        self.cursors.normalize();

        const after_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(after_cursors);

        const kind: EditKind = if (text.len <= 4 and !std.mem.containsAtLeast(u8, text, 1, "\n")) .typing else .other;
        const line_hint = if (min_line == std.math.maxInt(usize)) 0 else min_line;
        try self.history.record(gpa, ops.items, before_cursors, before_primary, after_cursors, self.cursors.primary, kind, timestamp_ms, line_hint);
        ops.deinit(gpa);

        try self.syntax_cache.ensureLineCount(gpa, self.table.lineCount());
        self.syntax_cache.invalidateFrom(line_hint);
    }

    pub fn insertNewline(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        const prim = self.cursors.primarySelection();
        const lc = self.table.offsetToLineCol(prim.start());
        const range = self.table.lineRange(lc.line);
        const eol = self.table.line_ending.bytes();

        // Preserve leading indentation up to caret.
        var indent_end = range.start;
        const limit = @min(prim.start(), range.end);
        while (indent_end < limit) {
            const b = self.table.byteAt(indent_end) orelse break;
            if (b != ' ' and b != '\t') break;
            indent_end += 1;
        }
        const indent_len = indent_end - range.start;
        const buf = try gpa.alloc(u8, eol.len + indent_len);
        defer gpa.free(buf);
        @memcpy(buf[0..eol.len], eol);
        if (indent_len > 0) {
            _ = self.table.copyRange(range.start, indent_end, buf[eol.len..]);
        }
        try self.insertText(gpa, buf, timestamp_ms);
    }

    pub fn backspace(self: *Document, gpa: std.mem.Allocator, word: bool, timestamp_ms: i64) !void {
        const before_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(before_cursors);
        const before_primary = self.cursors.primary;

        var ops: std.ArrayList(EditOp) = .empty;
        errdefer {
            for (ops.items) |op| op.deinit(gpa);
            ops.deinit(gpa);
        }

        var min_line: usize = std.math.maxInt(usize);
        var i = self.cursors.items.items.len;
        var deltas = try gpa.alloc(usize, self.cursors.items.items.len);
        defer gpa.free(deltas);
        var starts = try gpa.alloc(usize, self.cursors.items.items.len);
        defer gpa.free(starts);

        while (i > 0) {
            i -= 1;
            const sel = self.cursors.items.items[i];
            var s = sel.start();
            const e = sel.end();
            if (s == e) {
                if (s == 0) {
                    starts[i] = 0;
                    deltas[i] = 0;
                    continue;
                }
                s = if (word) cursor.prevWordOffset(&self.table, s) else blk: {
                    var prev = cursor.prevCharOffset(&self.table, s);
                    if (prev > 0 and self.table.byteAt(prev) == '\n' and self.table.byteAt(prev - 1) == '\r') {
                        prev -= 1;
                    }
                    break :blk prev;
                };
            }
            const len = e - s;
            starts[i] = s;
            deltas[i] = len;
            if (len > 0) {
                const del = try self.table.copyRangeAlloc(gpa, s, e);
                errdefer gpa.free(del);
                try self.table.delete(gpa, s, len);
                try ops.append(gpa, .{
                    .offset = s,
                    .deleted = del,
                    .inserted = &.{},
                });
                const lc = self.table.offsetToLineCol(s);
                min_line = @min(min_line, lc.line);
            }
        }

        if (ops.items.len == 0) {
            ops.deinit(gpa);
            return;
        }
        std.mem.reverse(EditOp, ops.items);

        var removed_so_far: usize = 0;
        for (self.cursors.items.items, 0..) |*sel, c_idx| {
            const new_pos = starts[c_idx] - removed_so_far;
            sel.* = Selection.caret(new_pos);
            removed_so_far += deltas[c_idx];
        }
        self.cursors.normalize();

        const after_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(after_cursors);

        const line_hint = if (min_line == std.math.maxInt(usize)) 0 else min_line;
        try self.history.record(gpa, ops.items, before_cursors, before_primary, after_cursors, self.cursors.primary, .delete, timestamp_ms, line_hint);
        ops.deinit(gpa);

        try self.syntax_cache.ensureLineCount(gpa, self.table.lineCount());
        self.syntax_cache.invalidateFrom(line_hint);
    }

    pub fn deleteForward(self: *Document, gpa: std.mem.Allocator, word: bool, timestamp_ms: i64) !void {
        const before_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(before_cursors);
        const before_primary = self.cursors.primary;

        var ops: std.ArrayList(EditOp) = .empty;
        errdefer {
            for (ops.items) |op| op.deinit(gpa);
            ops.deinit(gpa);
        }

        var min_line: usize = std.math.maxInt(usize);
        var deltas = try gpa.alloc(usize, self.cursors.items.items.len);
        defer gpa.free(deltas);
        var starts = try gpa.alloc(usize, self.cursors.items.items.len);
        defer gpa.free(starts);

        var i = self.cursors.items.items.len;
        while (i > 0) {
            i -= 1;
            const sel = self.cursors.items.items[i];
            const s = sel.start();
            var e = sel.end();
            if (s == e) {
                const total = self.table.totalBytes();
                if (e >= total) {
                    starts[i] = s;
                    deltas[i] = 0;
                    continue;
                }
                e = if (word) cursor.nextWordOffset(&self.table, e) else blk: {
                    if (self.table.byteAt(e) == '\r' and e + 1 < total and self.table.byteAt(e + 1) == '\n') {
                        break :blk e + 2;
                    }
                    break :blk cursor.nextCharOffset(&self.table, e);
                };
            }
            const len = e - s;
            starts[i] = s;
            deltas[i] = len;
            if (len > 0) {
                const del = try self.table.copyRangeAlloc(gpa, s, e);
                errdefer gpa.free(del);
                try self.table.delete(gpa, s, len);
                try ops.append(gpa, .{
                    .offset = s,
                    .deleted = del,
                    .inserted = &.{},
                });
                const lc = self.table.offsetToLineCol(s);
                min_line = @min(min_line, lc.line);
            }
        }

        if (ops.items.len == 0) {
            ops.deinit(gpa);
            return;
        }
        std.mem.reverse(EditOp, ops.items);

        var removed_so_far: usize = 0;
        for (self.cursors.items.items, 0..) |*sel, c_idx| {
            sel.* = Selection.caret(starts[c_idx] - removed_so_far);
            removed_so_far += deltas[c_idx];
        }
        self.cursors.normalize();

        const after_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(after_cursors);

        const line_hint = if (min_line == std.math.maxInt(usize)) 0 else min_line;
        try self.history.record(gpa, ops.items, before_cursors, before_primary, after_cursors, self.cursors.primary, .delete, timestamp_ms, line_hint);
        ops.deinit(gpa);

        try self.syntax_cache.ensureLineCount(gpa, self.table.lineCount());
        self.syntax_cache.invalidateFrom(line_hint);
    }

    pub fn indentOrTab(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        if (!self.insert_spaces) {
            try self.insertText(gpa, "\t", timestamp_ms);
            return;
        }
        var spaces: [16]u8 = undefined;
        const count = @min(@as(usize, self.tab_size), spaces.len);
        @memset(spaces[0..count], ' ');
        try self.insertText(gpa, spaces[0..count], timestamp_ms);
    }

    pub fn outdentLines(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        const prim = self.cursors.primarySelection();
        const start_line = self.table.offsetToLineCol(prim.start()).line;
        const end_line = self.table.offsetToLineCol(prim.end()).line;

        const before_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(before_cursors);
        const before_primary = self.cursors.primary;

        var ops: std.ArrayList(EditOp) = .empty;
        errdefer {
            for (ops.items) |op| op.deinit(gpa);
            ops.deinit(gpa);
        }

        var total_removed: usize = 0;
        var line = end_line + 1;
        while (line > start_line) {
            line -= 1;
            const range = self.table.lineRange(line);
            var remove_count: usize = 0;
            if (self.table.byteAt(range.start) == '\t') {
                remove_count = 1;
            } else {
                while (remove_count < self.tab_size and range.start + remove_count < range.end) {
                    if (self.table.byteAt(range.start + remove_count) != ' ') break;
                    remove_count += 1;
                }
            }
            if (remove_count > 0) {
                const del = try self.table.copyRangeAlloc(gpa, range.start, range.start + remove_count);
                errdefer gpa.free(del);
                try self.table.delete(gpa, range.start, remove_count);
                try ops.append(gpa, .{
                    .offset = range.start,
                    .deleted = del,
                    .inserted = &.{},
                });
                total_removed += remove_count;
            }
        }
        if (ops.items.len == 0) {
            ops.deinit(gpa);
            return;
        }
        std.mem.reverse(EditOp, ops.items);

        for (self.cursors.items.items) |*sel| {
            sel.anchor -|= total_removed;
            sel.head -|= total_removed;
        }
        const after_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(after_cursors);
        try self.history.record(gpa, ops.items, before_cursors, before_primary, after_cursors, self.cursors.primary, .other, timestamp_ms, start_line);
        ops.deinit(gpa);
        try self.invalidateFromOffset(gpa, self.table.lineRange(start_line).start);
    }

    pub fn deleteLines(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        const prim = self.cursors.primarySelection();
        const start_line = self.table.offsetToLineCol(prim.start()).line;
        const end_line = self.table.offsetToLineCol(prim.end()).line;
        var del_start = self.table.lineRange(start_line).start;
        const del_end = self.table.lineRange(end_line).end_with_eol;
        if (del_start == del_end and del_start > 0) {
            // Deleting the trailing empty line removes the preceding EOL.
            const prev = self.table.lineRange(start_line - 1);
            del_start = prev.end;
        }
        if (del_start >= del_end) return;

        const before_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(before_cursors);
        const del = try self.table.copyRangeAlloc(gpa, del_start, del_end);
        errdefer gpa.free(del);
        try self.table.delete(gpa, del_start, del_end - del_start);

        const next_pos = @min(del_start, self.table.totalBytes());
        try self.cursors.setSingle(gpa, Selection.caret(next_pos));
        const after_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(after_cursors);

        try self.history.record(gpa, &.{.{
            .offset = del_start,
            .deleted = del,
            .inserted = &.{},
        }}, before_cursors, 0, after_cursors, 0, .other, timestamp_ms, start_line);
        try self.invalidateFromOffset(gpa, next_pos);
    }

    pub fn duplicateLines(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        const prim = self.cursors.primarySelection();
        const start_line = self.table.offsetToLineCol(prim.start()).line;
        const end_line = self.table.offsetToLineCol(prim.end()).line;
        const r_start = self.table.lineRange(start_line);
        const r_end = self.table.lineRange(end_line);

        const slice = try self.table.copyRangeAlloc(gpa, r_start.start, r_end.end);
        defer gpa.free(slice);
        const eol = self.table.line_ending.bytes();
        const ins = try gpa.alloc(u8, eol.len + slice.len);
        errdefer gpa.free(ins);
        @memcpy(ins[0..eol.len], eol);
        @memcpy(ins[eol.len..], slice);

        const before_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(before_cursors);
        try self.table.insert(gpa, r_end.end, ins);
        try self.cursors.setSingle(gpa, Selection.caret(r_end.end + ins.len));
        const after_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(after_cursors);

        try self.history.record(gpa, &.{.{
            .offset = r_end.end,
            .deleted = &.{},
            .inserted = ins,
        }}, before_cursors, 0, after_cursors, 0, .other, timestamp_ms, start_line);
        try self.invalidateFromOffset(gpa, r_end.end);
    }

    pub fn duplicateLinesUp(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        const prim = self.cursors.primarySelection();
        const start_line = self.table.offsetToLineCol(prim.start()).line;
        const end_line = self.table.offsetToLineCol(prim.end()).line;
        const r_start = self.table.lineRange(start_line);
        const r_end = self.table.lineRange(end_line);

        const slice = try self.table.copyRangeAlloc(gpa, r_start.start, r_end.end);
        defer gpa.free(slice);
        const eol = self.table.line_ending.bytes();
        const ins = try gpa.alloc(u8, slice.len + eol.len);
        errdefer gpa.free(ins);
        @memcpy(ins[0..slice.len], slice);
        @memcpy(ins[slice.len..], eol);

        const before_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(before_cursors);
        try self.table.insert(gpa, r_start.start, ins);
        const after_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(after_cursors);

        try self.history.record(gpa, &.{.{
            .offset = r_start.start,
            .deleted = &.{},
            .inserted = ins,
        }}, before_cursors, 0, after_cursors, 0, .other, timestamp_ms, start_line);
        try self.invalidateFromOffset(gpa, r_start.start);
    }

    pub fn insertLineBelow(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        const prim = self.cursors.primarySelection();
        const lc = self.table.offsetToLineCol(prim.head);
        const r = self.table.lineRange(lc.line);
        try self.cursors.setSingle(gpa, Selection.caret(r.end));
        try self.insertNewline(gpa, timestamp_ms);
    }

    pub fn insertLineAbove(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        const prim = self.cursors.primarySelection();
        const lc = self.table.offsetToLineCol(prim.head);
        const r = self.table.lineRange(lc.line);
        const eol = self.table.line_ending.bytes();

        var indent_end = r.start;
        while (indent_end < r.end) {
            const b = self.table.byteAt(indent_end) orelse break;
            if (b != ' ' and b != '\t') break;
            indent_end += 1;
        }
        const indent_len = indent_end - r.start;
        const ins = try gpa.alloc(u8, indent_len + eol.len);
        errdefer gpa.free(ins);
        if (indent_len > 0) {
            _ = self.table.copyRange(r.start, indent_end, ins[0..indent_len]);
        }
        @memcpy(ins[indent_len..], eol);

        const before_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(before_cursors);
        try self.table.insert(gpa, r.start, ins);
        try self.cursors.setSingle(gpa, Selection.caret(r.start + indent_len));
        const after_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(after_cursors);

        try self.history.record(gpa, &.{.{
            .offset = r.start,
            .deleted = &.{},
            .inserted = ins,
        }}, before_cursors, 0, after_cursors, 0, .other, timestamp_ms, lc.line);
        try self.invalidateFromOffset(gpa, r.start);
    }

    pub fn moveLinesUp(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        const prim = self.cursors.primarySelection();
        const start_line = self.table.offsetToLineCol(prim.start()).line;
        const end_line = self.table.offsetToLineCol(prim.end()).line;
        if (start_line == 0) return;

        const prev_r = self.table.lineRange(start_line - 1);
        const cur_start = self.table.lineRange(start_line);
        const cur_end = self.table.lineRange(end_line);
        const eol = self.table.line_ending.bytes();

        const prev_text = try self.table.copyRangeAlloc(gpa, prev_r.start, prev_r.end);
        defer gpa.free(prev_text);
        const cur_text = try self.table.copyRangeAlloc(gpa, cur_start.start, cur_end.end);
        defer gpa.free(cur_text);

        const total_span = cur_end.end - prev_r.start;
        const combined = try gpa.alloc(u8, cur_text.len + eol.len + prev_text.len);
        errdefer gpa.free(combined);
        @memcpy(combined[0..cur_text.len], cur_text);
        @memcpy(combined[cur_text.len .. cur_text.len + eol.len], eol);
        @memcpy(combined[cur_text.len + eol.len ..], prev_text);

        const before_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(before_cursors);
        const del = try self.table.copyRangeAlloc(gpa, prev_r.start, cur_end.end);
        errdefer gpa.free(del);
        try self.table.delete(gpa, prev_r.start, total_span);
        try self.table.insert(gpa, prev_r.start, combined);

        const shift = cur_start.start - prev_r.start;
        try self.cursors.setSingle(gpa, .{
            .anchor = prim.anchor - shift,
            .head = prim.head - shift,
        });
        const after_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(after_cursors);

        try self.history.record(gpa, &.{.{
            .offset = prev_r.start,
            .deleted = del,
            .inserted = combined,
        }}, before_cursors, 0, after_cursors, 0, .other, timestamp_ms, start_line - 1);
        try self.invalidateFromOffset(gpa, prev_r.start);
    }

    pub fn moveLinesDown(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        const prim = self.cursors.primarySelection();
        const start_line = self.table.offsetToLineCol(prim.start()).line;
        const end_line = self.table.offsetToLineCol(prim.end()).line;
        if (end_line + 1 >= self.table.lineCount()) return;

        const cur_start = self.table.lineRange(start_line);
        const cur_end = self.table.lineRange(end_line);
        const next_r = self.table.lineRange(end_line + 1);
        const eol = self.table.line_ending.bytes();

        const cur_text = try self.table.copyRangeAlloc(gpa, cur_start.start, cur_end.end);
        defer gpa.free(cur_text);
        const next_text = try self.table.copyRangeAlloc(gpa, next_r.start, next_r.end);
        defer gpa.free(next_text);

        const total_span = next_r.end - cur_start.start;
        const combined = try gpa.alloc(u8, next_text.len + eol.len + cur_text.len);
        errdefer gpa.free(combined);
        @memcpy(combined[0..next_text.len], next_text);
        @memcpy(combined[next_text.len .. next_text.len + eol.len], eol);
        @memcpy(combined[next_text.len + eol.len ..], cur_text);

        const before_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(before_cursors);
        const del = try self.table.copyRangeAlloc(gpa, cur_start.start, next_r.end);
        errdefer gpa.free(del);
        try self.table.delete(gpa, cur_start.start, total_span);
        try self.table.insert(gpa, cur_start.start, combined);

        const shift = next_text.len + eol.len;
        try self.cursors.setSingle(gpa, .{
            .anchor = prim.anchor + shift,
            .head = prim.head + shift,
        });
        const after_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(after_cursors);

        try self.history.record(gpa, &.{.{
            .offset = cur_start.start,
            .deleted = del,
            .inserted = combined,
        }}, before_cursors, 0, after_cursors, 0, .other, timestamp_ms, start_line);
        try self.invalidateFromOffset(gpa, cur_start.start);
    }

    pub fn toggleLineComment(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        const prefix = self.language.lineCommentPrefix() orelse "//";
        const prim = self.cursors.primarySelection();
        const start_line = self.table.offsetToLineCol(prim.start()).line;
        const end_line = self.table.offsetToLineCol(prim.end()).line;

        // Check whether all non-empty lines already start with the comment prefix.
        var all_commented = true;
        var any_non_empty = false;
        for (start_line..end_line + 1) |line_idx| {
            const range = self.table.lineRange(line_idx);
            var p = range.start;
            while (p < range.end and (self.table.byteAt(p) == ' ' or self.table.byteAt(p) == '\t')) : (p += 1) {}
            if (p == range.end) continue;
            any_non_empty = true;
            if (p + prefix.len > range.end) {
                all_commented = false;
                break;
            }
            var buf: [8]u8 = undefined;
            _ = self.table.copyRange(p, p + prefix.len, &buf);
            if (!std.mem.eql(u8, buf[0..prefix.len], prefix)) {
                all_commented = false;
                break;
            }
        }
        if (!any_non_empty) all_commented = false;

        const before_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(before_cursors);
        var ops: std.ArrayList(EditOp) = .empty;
        errdefer {
            for (ops.items) |op| op.deinit(gpa);
            ops.deinit(gpa);
        }

        var line = end_line + 1;
        while (line > start_line) {
            line -= 1;
            const range = self.table.lineRange(line);
            var p = range.start;
            while (p < range.end and (self.table.byteAt(p) == ' ' or self.table.byteAt(p) == '\t')) : (p += 1) {}
            if (all_commented) {
                if (p == range.end) continue;
                var rem = prefix.len;
                if (p + rem < range.end and self.table.byteAt(p + rem) == ' ') rem += 1;
                const del = try self.table.copyRangeAlloc(gpa, p, p + rem);
                errdefer gpa.free(del);
                try self.table.delete(gpa, p, rem);
                try ops.append(gpa, .{ .offset = p, .deleted = del, .inserted = &.{} });
            } else {
                const ins_slice = try std.fmt.allocPrint(gpa, "{s} ", .{prefix});
                errdefer gpa.free(ins_slice);
                try self.table.insert(gpa, p, ins_slice);
                try ops.append(gpa, .{ .offset = p, .deleted = &.{}, .inserted = ins_slice });
            }
        }

        if (ops.items.len == 0) {
            ops.deinit(gpa);
            return;
        }
        std.mem.reverse(EditOp, ops.items);

        const after_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(after_cursors);
        try self.history.record(gpa, ops.items, before_cursors, self.cursors.primary, after_cursors, self.cursors.primary, .other, timestamp_ms, start_line);
        ops.deinit(gpa);
        try self.invalidateFromOffset(gpa, self.table.lineRange(start_line).start);
    }

    pub fn copyText(self: *const Document, gpa: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);

        const prim = self.cursors.primarySelection();
        if (self.cursors.items.items.len == 1 and prim.isEmpty()) {
            const lc = self.table.offsetToLineCol(prim.head);
            const range = self.table.lineRange(lc.line);
            const line_bytes = try self.table.copyRangeAlloc(gpa, range.start, range.end_with_eol);
            defer gpa.free(line_bytes);
            try out.appendSlice(gpa, line_bytes);
            return out.toOwnedSlice(gpa);
        }

        for (self.cursors.items.items, 0..) |sel, idx| {
            if (idx > 0) try out.appendSlice(gpa, self.table.line_ending.bytes());
            if (!sel.isEmpty()) {
                const part = try self.table.copyRangeAlloc(gpa, sel.start(), sel.end());
                defer gpa.free(part);
                try out.appendSlice(gpa, part);
            }
        }
        return out.toOwnedSlice(gpa);
    }

    pub fn cutText(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) ![]u8 {
        const text = try self.copyText(gpa);
        errdefer gpa.free(text);

        const prim = self.cursors.primarySelection();
        if (self.cursors.items.items.len == 1 and prim.isEmpty()) {
            try self.deleteLines(gpa, timestamp_ms);
        } else {
            try self.backspace(gpa, false, timestamp_ms);
        }
        return text;
    }

    pub fn pasteText(self: *Document, gpa: std.mem.Allocator, text: []const u8, timestamp_ms: i64) !void {
        if (text.len == 0) return;
        try self.insertText(gpa, text, timestamp_ms);
    }

    pub fn selectNextOccurrence(self: *Document, gpa: std.mem.Allocator) !bool {
        return self.cursors.selectNextOccurrence(gpa, &self.table);
    }

    pub fn selectAllOccurrences(self: *Document, gpa: std.mem.Allocator) !usize {
        return self.cursors.selectAllOccurrences(gpa, &self.table);
    }

    // Edits are in original byte coordinates, sorted and non-overlapping.
    pub fn applyTextEdits(self: *Document, gpa: std.mem.Allocator, edits: []const TextEdit, primary: usize, timestamp_ms: i64) !void {
        if (primary >= edits.len) return error.InvalidTextEdit;
        var previous_end: usize = 0;
        var inserted_bytes: usize = 0;
        var inserted_lines: usize = 0;
        var delta_before_primary: isize = 0;
        for (edits, 0..) |edit, i| {
            if (edit.start < previous_end or edit.end < edit.start or edit.end > self.table.totalBytes())
                return error.InvalidTextEdit;
            previous_end = edit.end;
            inserted_bytes += edit.text.len;
            inserted_lines += std.mem.count(u8, edit.text, "\n");
            if (i < primary) delta_before_primary += @as(isize, @intCast(edit.text.len)) - @as(isize, @intCast(edit.end - edit.start));
        }

        const position = @as(usize, @intCast(@as(isize, @intCast(edits[primary].start)) + delta_before_primary)) + edits[primary].text.len;
        const after = Selection.caret(position);
        try self.commitTextEdits(gpa, edits, inserted_bytes, inserted_lines, &.{after}, 0, timestamp_ms);
    }

    /// Apply a formatter's output as one undo step, leaving shared prefix/suffix
    /// bytes in the piece table and retaining cursor positions where possible.
    pub fn applyFormatted(self: *Document, gpa: std.mem.Allocator, before: []const u8, after: []const u8, timestamp_ms: i64) !bool {
        var start = std.mem.indexOfDiff(u8, before, after) orelse return false;
        while (!textBoundary(before, start) or !textBoundary(after, start)) start -= 1;
        var old_end = before.len;
        var new_end = after.len;
        while (old_end > start and new_end > start and before[old_end - 1] == after[new_end - 1]) {
            old_end -= 1;
            new_end -= 1;
        }
        while (!textBoundary(before, old_end) or !textBoundary(after, new_end)) {
            old_end += 1;
            new_end += 1;
        }

        var local: [8]Selection = undefined;
        const count = self.cursors.items.items.len;
        const mapped = if (count <= local.len) local[0..count] else try gpa.alloc(Selection, count);
        defer if (count > local.len) gpa.free(mapped);
        const first_line = self.table.offsetToLineCol(start).line;
        var mapper: FormatCursorMap = .{
            .text = after,
            .start = start,
            .old_end = old_end,
            .new_end = new_end,
            .line = first_line,
            .line_start = self.table.lineRange(first_line).start,
        };
        for (self.cursors.items.items, mapped) |sel, *out| {
            const lo = mapper.offset(&self.table, sel.start());
            const hi = if (sel.isEmpty()) lo else mapper.offset(&self.table, sel.end());
            out.* = if (sel.anchor <= sel.head) .{ .anchor = lo, .head = hi } else .{ .anchor = hi, .head = lo };
        }
        var cursors: CursorSet = .{ .items = .fromOwnedSlice(mapped), .primary = self.cursors.primary };
        cursors.normalize();

        const text = after[start..new_end];
        try self.commitTextEdits(gpa, &.{.{ .start = start, .end = old_end, .text = text }}, text.len, std.mem.count(u8, text, "\n"), cursors.items.items, cursors.primary, timestamp_ms);
        if (std.mem.findScalar(u8, after, '\n')) |end| {
            self.table.line_ending = if (end > 0 and after[end - 1] == '\r') .crlf else .lf;
        }
        return true;
    }

    fn commitTextEdits(
        self: *Document,
        gpa: std.mem.Allocator,
        edits: []const TextEdit,
        inserted_bytes: usize,
        inserted_lines: usize,
        after: []const Selection,
        after_primary: usize,
        timestamp_ms: i64,
    ) !void {
        // Reserve before recording; the edit phase cannot allocate or partially apply.
        try self.table.add.ensureUnusedCapacity(gpa, inserted_bytes);
        try self.table.pieces.ensureUnusedCapacity(gpa, 3 * edits.len);
        try self.syntax_cache.states.ensureTotalCapacity(gpa, self.table.lineCount() + inserted_lines);
        const line_hint = self.table.offsetToLineCol(edits[0].start).line;

        const ops = try gpa.alloc(EditOp, edits.len);
        errdefer gpa.free(ops);
        var prepared: usize = 0;
        errdefer for (ops[0..prepared]) |op| op.deinit(gpa);
        while (prepared < edits.len) : (prepared += 1) {
            const edit = edits[edits.len - 1 - prepared];
            const deleted = try self.table.copyRangeAlloc(gpa, edit.start, edit.end);
            errdefer if (deleted.len != 0) gpa.free(deleted);
            ops[prepared] = .{
                .offset = edit.start,
                .deleted = deleted,
                .inserted = try gpa.dupe(u8, edit.text),
            };
        }
        try self.history.recordOwned(gpa, .fromOwnedSlice(ops), self.cursors.items.items, self.cursors.primary, after, after_primary, .other, timestamp_ms, line_hint);
        var index = edits.len;
        while (index != 0) {
            index -= 1;
            const edit = edits[index];
            self.table.delete(gpa, edit.start, edit.end - edit.start) catch unreachable;
            self.table.insert(gpa, edit.start, edit.text) catch unreachable;
        }
        self.cursors.restoreSlice(gpa, after, after_primary) catch unreachable;
        self.syntax_cache.ensureLineCount(gpa, self.table.lineCount()) catch unreachable;
        self.syntax_cache.invalidateFrom(line_hint);
    }

    pub fn replaceCurrent(self: *Document, gpa: std.mem.Allocator, replacement: []const u8, timestamp_ms: i64) !bool {
        const active_idx = self.search.active_match orelse return false;
        if (active_idx >= self.search.matches.items.len) return false;
        const m = self.search.matches.items[active_idx];
        try self.cursors.setSingle(gpa, .{ .anchor = m.start, .head = m.end });
        try self.insertText(gpa, replacement, timestamp_ms);
        try self.search.findAll(gpa, &self.table, m.start + replacement.len);
        return true;
    }

    pub fn replaceAll(self: *Document, gpa: std.mem.Allocator, replacement: []const u8, timestamp_ms: i64) !usize {
        if (self.search.matches.items.len == 0) return 0;
        const count = self.search.matches.items.len;

        const before_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(before_cursors);
        const before_primary = self.cursors.primary;

        var ops: std.ArrayList(EditOp) = .empty;
        errdefer {
            for (ops.items) |op| op.deinit(gpa);
            ops.deinit(gpa);
        }

        var i = count;
        while (i > 0) {
            i -= 1;
            const m = self.search.matches.items[i];
            const del = try self.table.copyRangeAlloc(gpa, m.start, m.end);
            errdefer gpa.free(del);
            try self.table.delete(gpa, m.start, m.end - m.start);
            try self.table.insert(gpa, m.start, replacement);
            const ins = try gpa.dupe(u8, replacement);
            errdefer gpa.free(ins);
            try ops.append(gpa, .{ .offset = m.start, .deleted = del, .inserted = ins });
        }
        std.mem.reverse(EditOp, ops.items);

        const after_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(after_cursors);
        try self.history.record(gpa, ops.items, before_cursors, before_primary, after_cursors, self.cursors.primary, .other, timestamp_ms, 0);
        ops.deinit(gpa);

        self.syntax_cache.reset();
        try self.syntax_cache.ensureLineCount(gpa, self.table.lineCount());
        try self.search.findAll(gpa, &self.table, self.cursors.primarySelection().head);
        return count;
    }

    pub fn undo(self: *Document, gpa: std.mem.Allocator) !bool {
        const ok = try self.history.undo(gpa, &self.table, &self.cursors);
        if (ok) {
            self.syntax_cache.reset();
            try self.syntax_cache.ensureLineCount(gpa, self.table.lineCount());
        }
        return ok;
    }

    pub fn redo(self: *Document, gpa: std.mem.Allocator) !bool {
        const ok = try self.history.redo(gpa, &self.table, &self.cursors);
        if (ok) {
            self.syntax_cache.reset();
            try self.syntax_cache.ensureLineCount(gpa, self.table.lineCount());
        }
        return ok;
    }

    fn baseName(path: []const u8) []const u8 {
        var i = path.len;
        while (i > 0) : (i -= 1) {
            if (path[i - 1] == '/' or path[i - 1] == '\\') return path[i..];
        }
        return path;
    }
};

fn textBoundary(bytes: []const u8, offset: usize) bool {
    return offset == 0 or offset == bytes.len or
        (bytes[offset] & 0xc0 != 0x80 and !(bytes[offset - 1] == '\r' and bytes[offset] == '\n'));
}

const FormatCursorMap = struct {
    text: []const u8,
    start: usize,
    old_end: usize,
    new_end: usize,
    line: usize,
    line_start: usize,
    line_end: ?usize = null,

    // Called in ascending order: scan each formatted line at most once.
    fn offset(self: *FormatCursorMap, old: *const PieceTable, pos: usize) usize {
        if (pos <= self.start) return pos;
        if (pos >= self.old_end) return self.new_end + (pos - self.old_end);
        const lc = old.offsetToLineCol(pos);
        var end = self.line_end orelse self.nextLineEnd();
        while (self.line < lc.line and end < self.new_end) {
            self.line += 1;
            self.line_start = end + 1;
            end = self.nextLineEnd();
        }
        var mapped = std.math.clamp(self.line_start + @min(lc.col, end - self.line_start), self.start, self.new_end);
        while (!textBoundary(self.text, mapped)) mapped -= 1;
        return mapped;
    }

    fn nextLineEnd(self: *FormatCursorMap) usize {
        const end = if (std.mem.findScalar(u8, self.text[self.line_start..self.new_end], '\n')) |i|
            self.line_start + i
        else
            self.new_end;
        self.line_end = end;
        return end;
    }
};

test "formatting keeps cursors around the change and undo restores bytes and dirty state" {
    const gpa = std.testing.allocator;
    const before = "let x= 'é';\r\n  x  ++;\r\n";
    const after = "let x = 'ê';\n  x++;\n";
    var doc = try Document.initFromFileBytes(gpa, 1, "main.js", before);
    defer doc.deinit(gpa);
    try doc.cursors.setSingle(gpa, Selection.caret(4));
    try doc.cursors.addCursor(gpa, .{ .anchor = before.len, .head = before.len - 2 });

    try std.testing.expect(try doc.applyFormatted(gpa, before, after, 1000));
    doc.markSaved();
    try std.testing.expectEqual(@as(usize, 4), doc.cursors.items.items[0].head);
    try std.testing.expectEqual(after.len, doc.cursors.primarySelection().anchor);
    try std.testing.expect(try doc.undo(gpa));
    const undone = try doc.exportBytes(gpa);
    defer gpa.free(undone);
    try std.testing.expectEqualStrings(before, undone);
    try std.testing.expect(doc.isDirty());
    try std.testing.expectEqual(before.len - 2, doc.cursors.primarySelection().head);
    try std.testing.expect(try doc.redo(gpa));
    const redone = try doc.exportBytes(gpa);
    defer gpa.free(redone);
    try std.testing.expectEqualStrings(after, redone);
    try std.testing.expect(!doc.isDirty());
}

test "document multi-cursor editing, comment toggle, line move, replaceAll, undo/redo" {
    const gpa = std.testing.allocator;
    var doc = try Document.initFromFileBytes(gpa, 1, "main.zig", "const a = foo;\nconst b = foo;");
    defer doc.deinit(gpa);

    try std.testing.expectEqual(Language.zig, doc.language);

    // Ctrl+D twice to select both 'foo' and replace both at once.
    try doc.cursors.setSingle(gpa, Selection.caret(10));
    try std.testing.expect(try doc.selectNextOccurrence(gpa));
    try std.testing.expect(try doc.selectNextOccurrence(gpa));
    try doc.insertText(gpa, "bar", 1000);

    const after_mc = try doc.exportBytes(gpa);
    defer gpa.free(after_mc);
    try std.testing.expectEqualStrings("const a = bar;\nconst b = bar;", after_mc);

    try std.testing.expect(try doc.undo(gpa));
    const after_undo = try doc.exportBytes(gpa);
    defer gpa.free(after_undo);
    try std.testing.expectEqualStrings("const a = foo;\nconst b = foo;", after_undo);

    // Toggle line comment on line 0
    try doc.cursors.setSingle(gpa, Selection.caret(0));
    try doc.toggleLineComment(gpa, 2000);
    const commented = try doc.exportBytes(gpa);
    defer gpa.free(commented);
    try std.testing.expectEqualStrings("// const a = foo;\nconst b = foo;", commented);

    // Move line 0 down
    try doc.moveLinesDown(gpa, 3000);
    const moved = try doc.exportBytes(gpa);
    defer gpa.free(moved);
    try std.testing.expectEqualStrings("const b = foo;\n// const a = foo;", moved);

    // Search & replaceAll
    try doc.search.setQuery(gpa, "foo");
    try doc.search.findAll(gpa, &doc.table, 0);
    const replaced = try doc.replaceAll(gpa, "baz", 4000);
    try std.testing.expectEqual(@as(usize, 2), replaced);
    const after_rep = try doc.exportBytes(gpa);
    defer gpa.free(after_rep);
    try std.testing.expectEqualStrings("const b = baz;\n// const a = baz;", after_rep);
}

test "completion applies original ranges and undoes edits as one action" {
    const gpa = std.testing.allocator;
    const initial = "head\r\n😀pri();\r\ntail";
    var doc = try Document.initFromFileBytes(gpa, 1, "main.java", initial);
    defer doc.deinit(gpa);
    const prefix = std.mem.indexOf(u8, initial, "pri").?;
    const tail = std.mem.indexOf(u8, initial, "tail").?;
    try doc.cursors.setSingle(gpa, Selection.caret(prefix + 3));

    try doc.applyTextEdits(gpa, &.{
        .{ .start = 0, .end = 0, .text = "import a;\r\n" },
        .{ .start = prefix, .end = prefix + 3, .text = "print" },
        .{ .start = tail, .end = tail + 4, .text = "" },
    }, 1, 1000);
    const completed = try doc.exportBytes(gpa);
    defer gpa.free(completed);
    try std.testing.expectEqualStrings("import a;\r\nhead\r\n😀print();\r\n", completed);
    try std.testing.expectEqual("import a;\r\n".len + prefix + "print".len, doc.cursors.primarySelection().head);

    try std.testing.expect(try doc.undo(gpa));
    const undone = try doc.exportBytes(gpa);
    defer gpa.free(undone);
    try std.testing.expectEqualStrings(initial, undone);
    try std.testing.expectEqual(prefix + 3, doc.cursors.primarySelection().head);

    try std.testing.expect(try doc.redo(gpa));
    const redone = try doc.exportBytes(gpa);
    defer gpa.free(redone);
    try std.testing.expectEqualStrings(completed, redone);
}
