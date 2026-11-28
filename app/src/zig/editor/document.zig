const std = @import("std");
const pt = @import("piece_table.zig");
const cursor = @import("cursor.zig");
const history = @import("history.zig");
const syntax = @import("syntax.zig");
const auto_edit = @import("auto_edit.zig");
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
pub const visual_col = @import("visual_col.zig");
pub const TextEdit = struct { start: usize, end: usize, text: []const u8 };
pub const PrimarySelection = struct { anchor: usize, head: usize };

pub const Document = struct {
    pub const Digest = [64]u8;
    pub const RecoveryKey = [32]u8;
    pub const View = struct {
        caret: usize,
        scroll_x: ?f32,
        scroll_y: ?f32,
    };

    id: u32,
    table: PieceTable,
    cursors: CursorSet,
    history: History,
    cursor_undo: @import("cursor_undo.zig").History = .{},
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
    auto_closing_brackets: bool,
    auto_indent: bool,
    disk_digest: ?Digest = null,
    recovery_key: ?RecoveryKey = null,
    recovery_revision: u64 = 0,
    deferred_view: ?View = null,
    pending_view: ?View = null,

    pub fn initEmpty(gpa: std.mem.Allocator, id: u32, name: []const u8) !Document {
        const display = try gpa.dupe(u8, name);
        errdefer gpa.free(display);
        var cursors = try CursorSet.init(gpa);
        errdefer cursors.deinit(gpa);
        return .{
            .id = id,
            .table = PieceTable.initEmpty(),
            .cursors = cursors,
            .history = History.init(),
            .syntax_cache = SyntaxCache.init(),
            .search = SearchState.init(),
            .language = .plain,
            .path = null,
            .display_name = display,
            .scroll_y = 0,
            .target_scroll_y = 0,
            .scroll_x = 0,
            .target_scroll_x = 0,
            .max_line_w = 0,
            .tab_size = Language.plain.defaultTabSize(),
            .insert_spaces = true,
            .auto_closing_brackets = true,
            .auto_indent = true,
        };
    }

    pub fn initFromFileBytes(gpa: std.mem.Allocator, id: u32, path_in: ?[]const u8, bytes: []const u8) !Document {
        const owned = try gpa.dupe(u8, bytes);
        errdefer gpa.free(owned);
        return initFromOwnedFileBytes(gpa, id, path_in, owned);
    }

    /// Adopts the allocation on success, leaving ownership with the caller on error.
    pub fn initFromOwnedFileBytes(gpa: std.mem.Allocator, id: u32, path_in: ?[]const u8, bytes: []u8) !Document {
        var cursors = try CursorSet.init(gpa);
        errdefer cursors.deinit(gpa);

        const path_owned: ?[]u8 = if (path_in) |p| try gpa.dupe(u8, p) else null;
        errdefer if (path_owned) |p| gpa.free(p);

        const name_slice = if (path_in) |p| baseName(p) else "untitled";
        const display = try gpa.dupe(u8, name_slice);
        errdefer gpa.free(display);

        const lang: Language = if (path_in) |p| Language.fromPath(p) else .plain;

        return .{
            .id = id,
            .table = try PieceTable.initFromOwnedBytes(gpa, bytes),
            .cursors = cursors,
            .history = History.init(),
            .syntax_cache = SyntaxCache.init(),
            .search = SearchState.init(),
            .language = lang,
            .path = path_owned,
            .display_name = display,
            .scroll_y = 0,
            .target_scroll_y = 0,
            .scroll_x = 0,
            .target_scroll_x = 0,
            .max_line_w = 0,
            .tab_size = lang.defaultTabSize(),
            .insert_spaces = true,
            .auto_closing_brackets = true,
            .auto_indent = true,
        };
    }

    pub fn deinit(self: *Document, gpa: std.mem.Allocator) void {
        self.table.deinit(gpa);
        self.cursors.deinit(gpa);
        self.history.deinit(gpa);
        self.cursor_undo.deinit(gpa);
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

    /// A restored snapshot has no undo history, but still represents unsaved edits.
    pub fn markRecovered(self: *Document) void {
        self.history.current_seq = self.history.next_seq;
        self.history.next_seq += 1;
    }

    pub fn setFilePath(self: *Document, gpa: std.mem.Allocator, new_path: []const u8) !void {
        const p = try gpa.dupe(u8, new_path);
        errdefer gpa.free(p);
        const name = try gpa.dupe(u8, baseName(new_path));
        if (self.path) |old| gpa.free(old);
        gpa.free(self.display_name);
        self.path = p;
        self.display_name = name;
        const prev_default = self.language.defaultTabSize();
        self.language = Language.fromPath(new_path);
        if (self.tab_size == prev_default) {
            self.tab_size = self.language.defaultTabSize();
        }
        self.syntax_cache.reset();
    }

    /// Bound whole-document tooling independently of the detected language.
    pub fn usesLargeFileMode(self: *const Document) bool {
        return self.table.totalBytes() >= 8 * 1024 * 1024 or
            self.table.lineCount() > 100_000 or self.table.original_newlines_are_blocks or
            self.table.original_max_line_bytes > 64 * 1024;
    }

    pub fn exportBytes(self: *const Document, gpa: std.mem.Allocator) ![]u8 {
        return self.table.toOwnedBytes(gpa);
    }

    pub fn lineCount(self: *const Document) usize {
        return self.table.lineCount();
    }

    fn invalidateFromOffset(self: *Document, offset: usize) void {
        if (self.syntax_cache.dirty_from == 0) return;
        self.syntax_cache.invalidateFrom(self.table.offsetToLineCol(offset).line);
    }

    pub fn ensureSyntaxStateBefore(self: *Document, gpa: std.mem.Allocator, target_line: usize) !void {
        if (!self.language.tracksLineState() or self.usesLargeFileMode()) return;
        const limit = @min(target_line, self.table.lineCount());
        try self.syntax_cache.states.ensureTotalCapacity(gpa, limit);
        if (self.syntax_cache.dirty_from < limit) {
            var line_buf: [auto_edit.max_scan_line_bytes]u8 = undefined;
            var sl = self.syntax_cache.dirty_from;
            while (sl < limit) : (sl += 1) {
                const st_before = self.syntax_cache.stateBeforeLine(sl);
                const lr = self.table.lineRange(sl);
                const len = lr.end - lr.start;
                if (self.table.contiguousSlice(lr.start, lr.end)) |bytes| {
                    const st_after = syntax.advanceLineState(self.language, bytes, st_before);
                    try self.syntax_cache.recordEndState(gpa, sl, st_after);
                } else if (len <= line_buf.len) {
                    _ = self.table.copyRange(lr.start, lr.end, line_buf[0..len]);
                    const st_after = syntax.advanceLineState(self.language, line_buf[0..len], st_before);
                    try self.syntax_cache.recordEndState(gpa, sl, st_after);
                } else {
                    const alloc_buf = try self.table.copyRangeAlloc(gpa, lr.start, lr.end);
                    defer gpa.free(alloc_buf);
                    const st_after = syntax.advanceLineState(self.language, alloc_buf, st_before);
                    try self.syntax_cache.recordEndState(gpa, sl, st_after);
                }
            }
        }
    }

    const CursorEdit = struct {
        start: usize,
        end: usize,
        text: []const u8,
        anchor_rel: usize,
        head_rel: usize,
    };

    /// Applies ascending, non-overlapping per-cursor edits and records history in descending
    /// offset order so both undo and redo replay cleanly across multiple cursors.
    fn applyCursorEdits(
        self: *Document,
        gpa: std.mem.Allocator,
        edits: []const CursorEdit,
        kind: EditKind,
        timestamp_ms: i64,
    ) !void {
        if (edits.len == 0) return;

        const before_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(before_cursors);
        const before_primary = self.cursors.primary;

        var ops: std.ArrayList(EditOp) = .empty;
        errdefer {
            for (ops.items) |op| op.deinit(gpa);
            ops.deinit(gpa);
        }

        var min_line: usize = std.math.maxInt(usize);
        var i = edits.len;
        while (i > 0) {
            i -= 1;
            const ed = edits[i];
            const del = try self.table.copyRangeAlloc(gpa, ed.start, ed.end);
            errdefer if (del.len > 0) gpa.free(del);
            if (ed.end > ed.start) try self.table.delete(gpa, ed.start, ed.end - ed.start);
            if (ed.text.len > 0) try self.table.insert(gpa, ed.start, ed.text);
            const ins: []u8 = if (ed.text.len > 0) try gpa.dupe(u8, ed.text) else &.{};
            errdefer if (ins.len > 0) gpa.free(ins);

            try ops.append(gpa, .{
                .offset = ed.start,
                .deleted = del,
                .inserted = ins,
            });
            const lc = self.table.offsetToLineCol(ed.start);
            min_line = @min(min_line, lc.line);
        }

        var cumulative_delta: isize = 0;
        if (self.cursors.items.items.len == edits.len) {
            for (self.cursors.items.items, edits) |*sel, ed| {
                const base = @as(usize, @intCast(@as(isize, @intCast(ed.start)) + cumulative_delta));
                sel.* = .{
                    .anchor = base + ed.anchor_rel,
                    .head = base + ed.head_rel,
                };
                cumulative_delta += @as(isize, @intCast(ed.text.len)) - @as(isize, @intCast(ed.end - ed.start));
            }
            self.cursors.normalize();
        }

        const after_cursors = try self.cursors.cloneSlice(gpa);
        defer gpa.free(after_cursors);

        const line_hint = if (min_line == std.math.maxInt(usize)) 0 else min_line;
        try self.history.record(gpa, ops.items, before_cursors, before_primary, after_cursors, self.cursors.primary, kind, timestamp_ms, line_hint);
        ops.deinit(gpa);

        self.syntax_cache.invalidateFrom(line_hint);
    }

    pub fn typeText(self: *Document, gpa: std.mem.Allocator, text: []const u8, timestamp_ms: i64) !void {
        if (text.len == 0) return;
        if (text.len != 1 or self.usesLargeFileMode() or (!self.auto_closing_brackets and !self.auto_indent)) {
            try self.insertText(gpa, text, timestamp_ms);
            return;
        }

        const ch = text[0];
        const cursors = self.cursors.items.items;
        if (cursors.len == 0) {
            try self.insertText(gpa, text, timestamp_ms);
            return;
        }

        var all_non_empty = true;
        var all_empty = true;
        for (cursors) |sel| {
            if (sel.isEmpty()) all_non_empty = false else all_empty = false;
        }

        // 1. Selection surround (e.g. selecting `foo` and typing `"` or `(`)
        if (self.auto_closing_brackets and all_non_empty) {
            if (auto_edit.surroundCloseFor(ch)) |close_ch| {
                const edits = try gpa.alloc(CursorEdit, cursors.len);
                defer gpa.free(edits);
                const bufs = try gpa.alloc([]u8, cursors.len);
                defer {
                    for (bufs) |b| if (b.len > 0) gpa.free(b);
                    gpa.free(bufs);
                }
                @memset(bufs, &.{});

                for (cursors, 0..) |sel, idx| {
                    const s = sel.start();
                    const e = sel.end();
                    const sel_len = e - s;
                    const buf = try gpa.alloc(u8, sel_len + 2);
                    buf[0] = ch;
                    if (sel_len > 0) _ = self.table.copyRange(s, e, buf[1 .. 1 + sel_len]);
                    buf[1 + sel_len] = close_ch;
                    bufs[idx] = buf;
                    const forward = sel.head >= sel.anchor;
                    edits[idx] = .{
                        .start = s,
                        .end = e,
                        .text = buf,
                        .anchor_rel = if (forward) 1 else 1 + sel_len,
                        .head_rel = if (forward) 1 + sel_len else 1,
                    };
                }
                try self.applyCursorEdits(gpa, edits, .other, timestamp_ms);
                return;
            }
        }

        if (all_empty) {
            var max_line: usize = 0;
            for (cursors) |sel| {
                max_line = @max(max_line, self.table.offsetToLineCol(sel.head).line);
            }
            try self.ensureSyntaxStateBefore(gpa, max_line);

            // 2. Closing character overtype
            if (self.auto_closing_brackets and auto_edit.isClosingChar(ch)) {
                var all_skip = true;
                for (cursors) |sel| {
                    const line_idx = self.table.offsetToLineCol(sel.head).line;
                    const st = self.syntax_cache.stateBeforeLine(line_idx);
                    if (!auto_edit.shouldSkipClosing(&self.table, self.language, st, sel.head, ch)) {
                        all_skip = false;
                        break;
                    }
                }
                if (all_skip) {
                    for (cursors) |*sel| {
                        sel.* = Selection.caret(sel.head + 1);
                    }
                    self.cursors.normalize();
                    return;
                }
            }

            // 3. Electric outdent on `}`, `]`, `)` when preceded only by indentation
            if (self.auto_indent and (ch == '}' or ch == ']' or ch == ')')) {
                const plans = try gpa.alloc(?auto_edit.ElectricOutdentPlan, cursors.len);
                defer gpa.free(plans);
                var any_outdent = false;
                for (cursors, 0..) |sel, idx| {
                    const line_idx = self.table.offsetToLineCol(sel.head).line;
                    const st = self.syntax_cache.stateBeforeLine(line_idx);
                    plans[idx] = auto_edit.computeElectricOutdent(&self.table, self.language, st, sel.head, ch, self.tab_size);
                    if (plans[idx] != null) any_outdent = true;
                }
                if (any_outdent) {
                    const edits = try gpa.alloc(CursorEdit, cursors.len);
                    defer gpa.free(edits);
                    for (cursors, 0..) |sel, idx| {
                        if (plans[idx]) |*p| {
                            edits[idx] = .{
                                .start = p.edit_start,
                                .end = p.edit_end,
                                .text = p.text(),
                                .anchor_rel = p.len,
                                .head_rel = p.len,
                            };
                        } else {
                            edits[idx] = .{
                                .start = sel.head,
                                .end = sel.head,
                                .text = text,
                                .anchor_rel = 1,
                                .head_rel = 1,
                            };
                        }
                    }
                    try self.applyCursorEdits(gpa, edits, .other, timestamp_ms);
                    return;
                }
            }

            // 4. Opening pair / triple-quote auto-close
            if (self.auto_closing_brackets) {
                const line0 = self.table.offsetToLineCol(cursors[0].head).line;
                const st0 = self.syntax_cache.stateBeforeLine(line0);
                const first_act = auto_edit.classifyAutoClose(&self.table, self.language, st0, cursors[0].head, ch);
                if (first_act != .none) {
                    var all_match = true;
                    for (cursors[1..]) |sel| {
                        const ln = self.table.offsetToLineCol(sel.head).line;
                        const st = self.syntax_cache.stateBeforeLine(ln);
                        const act = auto_edit.classifyAutoClose(&self.table, self.language, st, sel.head, ch);
                        if (!std.meta.eql(act, first_act)) {
                            all_match = false;
                            break;
                        }
                    }
                    if (all_match) {
                        var pair_buf: [2]u8 = undefined;
                        var quad_buf: [4]u8 = undefined;
                        const ins_slice: []const u8 = switch (first_act) {
                            .none => unreachable,
                            .pair => |close_ch| blk: {
                                pair_buf = .{ ch, close_ch };
                                break :blk &pair_buf;
                            },
                            .triple_quote => |q| blk: {
                                quad_buf = .{ q, q, q, q };
                                break :blk &quad_buf;
                            },
                        };
                        const edits = try gpa.alloc(CursorEdit, cursors.len);
                        defer gpa.free(edits);
                        for (cursors, 0..) |sel, idx| {
                            edits[idx] = .{
                                .start = sel.head,
                                .end = sel.head,
                                .text = ins_slice,
                                .anchor_rel = 1,
                                .head_rel = 1,
                            };
                        }
                        try self.applyCursorEdits(gpa, edits, .typing, timestamp_ms);
                        return;
                    }
                }
            }
        }

        try self.insertText(gpa, text, timestamp_ms);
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

        self.syntax_cache.invalidateFrom(line_hint);
    }

    pub fn insertNewline(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        if (!self.auto_indent and self.cursors.items.items.len == 1) {
            const prim = self.cursors.primarySelection();
            const lc = self.table.offsetToLineCol(prim.start());
            const range = self.table.lineRange(lc.line);
            const eol = self.table.line_ending.bytes();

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
            return;
        }

        const cursors = self.cursors.items.items;
        if (cursors.len == 0) return;

        var max_line: usize = 0;
        for (cursors) |sel| {
            max_line = @max(max_line, self.table.offsetToLineCol(sel.start()).line);
        }
        try self.ensureSyntaxStateBefore(gpa, max_line);

        const plans = try gpa.alloc(auto_edit.NewlinePlan, cursors.len);
        defer gpa.free(plans);
        const edits = try gpa.alloc(CursorEdit, cursors.len);
        defer gpa.free(edits);

        for (cursors, 0..) |sel, idx| {
            const lc = self.table.offsetToLineCol(sel.start());
            const st = self.syntax_cache.stateBeforeLine(lc.line);
            plans[idx] = auto_edit.computeNewlinePlan(
                &self.table,
                self.language,
                st,
                sel.start(),
                sel.end(),
                self.tab_size,
                self.insert_spaces,
            );
        }

        // Guard against overlapping edit ranges if multiple cursors sit on the same line
        for (plans, 0..) |*p, idx| {
            if (idx + 1 < plans.len and p.edit_end > plans[idx + 1].edit_start) {
                p.edit_end = plans[idx + 1].edit_start;
            }
            edits[idx] = .{
                .start = p.edit_start,
                .end = p.edit_end,
                .text = p.text(),
                .anchor_rel = p.caret_rel,
                .head_rel = p.caret_rel,
            };
        }

        try self.applyCursorEdits(gpa, edits, .other, timestamp_ms);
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

        const count = self.cursors.items.items.len;
        var min_line: usize = std.math.maxInt(usize);
        var deltas = try gpa.alloc(usize, count);
        defer gpa.free(deltas);
        var starts = try gpa.alloc(usize, count);
        defer gpa.free(starts);
        var ends = try gpa.alloc(usize, count);
        defer gpa.free(ends);

        for (self.cursors.items.items, 0..) |sel, idx| {
            var s = sel.start();
            var e = sel.end();
            if (s == e) {
                if (s == 0) {
                    starts[idx] = 0;
                    ends[idx] = 0;
                    continue;
                }
                if (word) {
                    s = cursor.prevWordOffset(&self.table, s);
                } else if (self.auto_closing_brackets and auto_edit.isDeletableEmptyPair(&self.table, s)) {
                    s = s - 1;
                    e = e + 1;
                } else if (self.auto_indent and self.insert_spaces and auto_edit.leadingSpaceBackspaceLen(&self.table, s, self.tab_size) != null) {
                    const snap = auto_edit.leadingSpaceBackspaceLen(&self.table, s, self.tab_size).?;
                    s = s - snap;
                } else {
                    var prev = cursor.prevCharOffset(&self.table, s);
                    if (prev > 0 and self.table.byteAt(prev) == '\n' and self.table.byteAt(prev - 1) == '\r') {
                        prev -= 1;
                    }
                    s = prev;
                }
            }
            starts[idx] = s;
            ends[idx] = e;
        }
        // Clamp adjacent pair deletions so multi-cursor ranges never overlap.
        for (0..count) |idx| {
            if (idx + 1 < count and ends[idx] > starts[idx + 1]) {
                ends[idx] = starts[idx + 1];
            }
            deltas[idx] = ends[idx] -| starts[idx];
        }

        var i = count;
        while (i > 0) {
            i -= 1;
            const s = starts[i];
            const e = ends[i];
            const len = deltas[i];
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

        self.syntax_cache.invalidateFrom(line_hint);
    }

    const IndentAction = enum { tab, indent, outdent };

    pub fn indentOrTab(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        try self.editIndentation(gpa, timestamp_ms, .tab);
    }

    pub fn indentLines(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        try self.editIndentation(gpa, timestamp_ms, .indent);
    }

    pub fn outdentLines(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        try self.editIndentation(gpa, timestamp_ms, .outdent);
    }

    fn editIndentation(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64, action: IndentAction) !void {
        var edits: std.ArrayList(TextEdit) = .empty;
        defer edits.deinit(gpa);
        const tab_size: usize = @max(self.tab_size, 1);
        const indent_byte: u8 = if (self.insert_spaces) ' ' else '\t';
        const indent_buffer: [256]u8 = @splat(indent_byte);
        defer for (edits.items) |edit| {
            if (edit.text.len > indent_buffer.len) gpa.free(edit.text);
        };

        var next_line: usize = 0;
        var needs_sort = false;
        for (self.cursors.items.items) |sel| {
            const line = self.table.offsetToLineCol(sel.start()).line;
            const range = self.table.lineRange(line);
            if (action == .tab and !tabIndentsLines(sel, range)) {
                const count = if (self.insert_spaces)
                    tab_size - (try self.visibleColumn(gpa, range.start, sel.start()) % tab_size)
                else
                    1;
                if (edits.getLastOrNull()) |last| needs_sort = needs_sort or last.end > sel.start();
                try edits.append(gpa, .{ .start = sel.start(), .end = sel.end(), .text = indent_buffer[0..count] });
                continue;
            }

            const lines = self.selectedLines(sel);
            for (@max(lines.first, next_line)..lines.last + 1) |line_idx| {
                const lr = self.table.lineRange(line_idx);
                if (lr.start == lr.end and (action == .outdent or lines.first != lines.last)) continue;
                const leading = self.leadingWhitespace(lr, tab_size, indent_byte);
                if (action == .outdent and leading.end == lr.start) continue;
                const stops = if (action == .outdent)
                    (leading.columns - 1) / tab_size
                else
                    leading.columns / tab_size + 1;
                const target_len = stops * (if (self.insert_spaces) tab_size else 1);
                const keep = @min(target_len, leading.matching_prefix);
                const insert_len = target_len - keep;
                const edit_start = lr.start + keep;
                if (edits.getLastOrNull()) |last| needs_sort = needs_sort or last.end > edit_start;
                const text = if (insert_len <= indent_buffer.len) indent_buffer[0..insert_len] else blk: {
                    const big = try gpa.alloc(u8, insert_len);
                    @memset(big, indent_byte);
                    break :blk big;
                };
                errdefer if (insert_len > indent_buffer.len) gpa.free(text);
                try edits.append(gpa, .{ .start = edit_start, .end = leading.end, .text = text });
            }
            next_line = lines.last + 1;
        }
        if (edits.items.len == 0) return;
        if (needs_sort) {
            // A literal Tab and a line shift can target the same indentation.
            // Rebase both cursors against the resulting disjoint edits.
            std.mem.sort(TextEdit, edits.items, {}, textEditLessThan);
            var len: usize = 0;
            for (edits.items) |edit| {
                if (len != 0 and edit.start < edits.items[len - 1].end) {
                    if (edit.text.len > indent_buffer.len) gpa.free(edit.text);
                    continue;
                }
                edits.items[len] = edit;
                len += 1;
            }
            edits.items.len = len;
        }

        var local: [8]Selection = undefined;
        const count = self.cursors.items.items.len;
        const after = if (count <= local.len) local[0..count] else try gpa.alloc(Selection, count);
        defer if (count > local.len) gpa.free(after);
        var mapper: TextEditMap = .{ .edits = edits.items };
        for (self.cursors.items.items, after) |sel, *mapped| {
            const range = self.table.lineRange(self.table.offsetToLineCol(sel.start()).line);
            if (action == .tab and !tabIndentsLines(sel, range)) {
                mapped.* = Selection.caret(mapper.offset(sel.end(), .after));
            } else if (sel.isEmpty()) {
                if (self.leadingWhitespace(range, tab_size, indent_byte).end == range.end) {
                    // This cursor goes to the new end of the indentation; another
                    // selection on this line can still start before that offset.
                    var line_mapper = mapper;
                    mapped.* = Selection.caret(line_mapper.offset(range.end, .after));
                } else {
                    mapped.* = Selection.caret(mapper.offset(sel.head, .after));
                }
            } else {
                mapped.* = mapper.selection(sel, .before, self.lineEndAffinity(sel));
            }
        }
        try self.commitMappedTextEdits(gpa, edits.items, after, timestamp_ms);
    }

    fn tabIndentsLines(sel: Selection, line: pt.LineRange) bool {
        return !sel.isEmpty() and (sel.end() > line.end or (sel.start() == line.start and sel.end() == line.end));
    }

    fn visibleColumn(self: *const Document, gpa: std.mem.Allocator, start: usize, end: usize) !usize {
        if (self.table.contiguousSlice(start, end)) |bytes| return visual_col.visualColAtByte(bytes, bytes.len, self.tab_size);
        var local: [512]u8 = undefined;
        const len = end - start;
        const bytes = if (len <= local.len) local[0..len] else try gpa.alloc(u8, len);
        defer if (len > local.len) gpa.free(bytes);
        _ = self.table.copyRange(start, end, bytes);
        return visual_col.visualColAtByte(bytes, len, self.tab_size);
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
        self.invalidateFromOffset(next_pos);
    }

    pub fn duplicateLines(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        try self.copyLines(gpa, timestamp_ms, true);
    }

    pub fn duplicateLinesUp(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        try self.copyLines(gpa, timestamp_ms, false);
    }

    fn copyLines(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64, down: bool) !void {
        const sels = self.cursors.items.items;
        if (sels.len == 0) return;
        var edits: std.ArrayList(TextEdit) = .empty;
        defer {
            for (edits.items) |edit| gpa.free(edit.text);
            edits.deinit(gpa);
        }
        var local: [8]Selection = undefined;
        const after = if (sels.len <= local.len) local[0..sels.len] else try gpa.alloc(Selection, sels.len);
        defer if (sels.len > local.len) gpa.free(after);

        var inserted_bytes: usize = 0;
        var inserted_lines: usize = 0;
        var i: usize = 0;
        while (i < sels.len) {
            const group = self.lineGroup(i);
            const first = self.table.lineRange(group.lines.first);
            const last = self.table.lineRange(group.lines.last);
            const len = last.end - first.start;
            const eol_len = if (last.end_with_eol > last.end)
                last.end_with_eol - last.end
            else
                self.table.line_ending.bytes().len;
            const text = try gpa.alloc(u8, len + eol_len);
            errdefer gpa.free(text);
            const source_dst = if (down) text[0..len] else text[eol_len..];
            const eol_dst = if (down) text[len..] else text[0..eol_len];
            _ = self.table.copyRange(first.start, last.end, source_dst);
            if (last.end_with_eol > last.end) {
                _ = self.table.copyRange(last.end, last.end_with_eol, eol_dst);
            } else {
                @memcpy(eol_dst, self.table.line_ending.bytes());
            }
            const at = if (down) first.start else last.end;
            try edits.append(gpa, .{ .start = at, .end = at, .text = text });

            const shift = inserted_bytes + if (down) text.len else 0;
            for (sels[i..group.next], after[i..group.next]) |sel, *mapped| {
                mapped.* = .{ .anchor = sel.anchor + shift, .head = sel.head + shift };
            }
            inserted_bytes += text.len;
            inserted_lines += group.lines.last - group.lines.first + 1;
            i = group.next;
        }
        try self.commitTextEdits(gpa, edits.items, inserted_bytes, inserted_lines, after, self.cursors.primary, timestamp_ms);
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
        self.invalidateFromOffset(r.start);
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
        self.invalidateFromOffset(prev_r.start);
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
        self.invalidateFromOffset(cur_start.start);
    }

    const CommentAction = enum { toggle, add, remove };

    pub fn toggleLineComment(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        try self.editLineComments(gpa, timestamp_ms, .toggle);
    }

    pub fn setLineComment(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64, add: bool) !void {
        try self.editLineComments(gpa, timestamp_ms, if (add) .add else .remove);
    }

    fn editLineComments(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64, action: CommentAction) !void {
        const prefix = self.lineCommentPrefix() orelse {
            try self.editBlockComments(gpa, timestamp_ms, action);
            return;
        };
        var comment: [8]u8 = undefined;
        @memcpy(comment[0..prefix.len], prefix);
        comment[prefix.len] = ' ';
        const insertion = comment[0 .. prefix.len + 1];
        const tab_size: usize = @max(self.tab_size, 1);
        var edits: std.ArrayList(TextEdit) = .empty;
        defer edits.deinit(gpa);
        var i: usize = 0;
        while (i < self.cursors.items.items.len) {
            const group = self.lineGroup(i);
            i = group.next;
            var min_indent: usize = std.math.maxInt(usize);
            var min_blank_indent: usize = std.math.maxInt(usize);
            var all_commented = true;
            for (group.lines.first..group.lines.last + 1) |line| {
                const range = self.table.lineRange(line);
                const leading = self.leadingWhitespace(range, tab_size, ' ');
                if (leading.end == range.end) {
                    min_blank_indent = @min(min_blank_indent, leading.columns);
                    continue;
                }
                min_indent = @min(min_indent, leading.columns);
                if (action == .toggle and !self.matchesAt(leading.end, range.end, prefix)) all_commented = false;
            }
            const only_blank = min_indent == std.math.maxInt(usize);
            const remove = action == .remove or (action == .toggle and !only_blank and all_commented);
            if (only_blank and action != .toggle) continue;
            const min_column = if (only_blank) min_blank_indent else min_indent;
            const target_column = min_column - min_column % tab_size;
            for (group.lines.first..group.lines.last + 1) |line| {
                const range = self.table.lineRange(line);
                const leading = self.leadingWhitespace(range, tab_size, ' ');
                if (!only_blank and leading.end == range.end) continue;
                if (remove) {
                    if (!self.matchesAt(leading.end, range.end, prefix)) continue;
                    var end = leading.end + prefix.len;
                    if (end < range.end and self.table.byteAt(end) == ' ') end += 1;
                    try edits.append(gpa, .{ .start = leading.end, .end = end, .text = "" });
                } else {
                    const at = self.indentAtColumn(range.start, leading.end, tab_size, target_column);
                    try edits.append(gpa, .{ .start = at, .end = at, .text = insertion });
                }
            }
        }
        try self.applyTrackedTextEdits(gpa, edits.items, timestamp_ms);
    }

    pub fn toggleBlockComment(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        try self.editBlockComments(gpa, timestamp_ms, null);
    }

    fn editBlockComments(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64, line_action: ?CommentAction) !void {
        const tokens = self.blockCommentTokens() orelse return;
        var edits: std.ArrayList(TextEdit) = .empty;
        defer edits.deinit(gpa);
        const sels = self.cursors.items.items;
        var i: usize = 0;
        while (i < sels.len) {
            const target = if (line_action != null) blk: {
                const group = self.lineGroup(i);
                i = group.next;
                const first = self.table.lineRange(group.lines.first);
                const last = self.table.lineRange(group.lines.last);
                break :blk Selection{
                    .anchor = self.leadingWhitespace(first, @max(self.tab_size, 1), ' ').end,
                    .head = last.end,
                };
            } else blk: {
                defer i += 1;
                break :blk sels[i];
            };
            const action = line_action orelse .toggle;
            if (action != .add) {
                if (self.findBlockComment(target, tokens)) |block| {
                    // Two selections in the same comment must not remove its delimiters twice.
                    if (edits.getLastOrNull()) |last| if (block.open_start < last.end) continue;
                    if (block.open_end == block.close_start) {
                        try edits.append(gpa, .{ .start = block.open_start, .end = block.close_end, .text = "" });
                    } else {
                        try edits.append(gpa, .{ .start = block.open_start, .end = block.open_end, .text = "" });
                        try edits.append(gpa, .{ .start = block.close_start, .end = block.close_end, .text = "" });
                    }
                    continue;
                }
            }
            if (action == .remove) continue;
            if (edits.getLastOrNull()) |last| if (target.start() < last.end) continue;
            if (target.isEmpty()) {
                try edits.append(gpa, .{ .start = target.start(), .end = target.end(), .text = tokens.empty });
            } else {
                try edits.append(gpa, .{ .start = target.start(), .end = target.start(), .text = tokens.open });
                try edits.append(gpa, .{ .start = target.end(), .end = target.end(), .text = tokens.close });
            }
        }
        if (edits.items.len == 0) return;

        var local: [8]Selection = undefined;
        const after = if (sels.len <= local.len) local[0..sels.len] else try gpa.alloc(Selection, sels.len);
        defer if (sels.len > local.len) gpa.free(after);
        var mapper: TextEditMap = .{ .edits = edits.items };
        for (sels, after) |sel, *mapped| {
            if (sel.isEmpty()) {
                const before = mapper.offset(sel.head, .before);
                const after_token = mapper.offset(sel.head, .after);
                mapped.* = Selection.caret(if (after_token - before == tokens.empty.len) before + tokens.open.len else after_token);
            } else {
                mapped.* = mapper.selection(sel, .after, if (line_action == null) .before else .after);
            }
        }
        try self.commitMappedTextEdits(gpa, edits.items, after, timestamp_ms);
    }

    const BlockCommentRange = struct { open_start: usize, open_end: usize, close_start: usize, close_end: usize };

    fn findBlockComment(self: *const Document, sel: Selection, tokens: BlockTokens) ?BlockCommentRange {
        const first = self.table.lineRange(self.table.offsetToLineCol(sel.start()).line);
        const last = self.table.lineRange(self.table.offsetToLineCol(sel.end()).line);
        const open_len = tokens.open.len - 1;
        const close_len = tokens.close.len - 1;
        const open_token = tokens.open[0..open_len];
        const close_token = tokens.close[1..];
        const open_start = self.findToken(first.start, @min(first.end, sel.start() + 2 * open_len), open_token, true) orelse return null;
        var open_end = open_start + open_len;
        const search_close = @max(last.start, @max(open_end, sel.end() -| close_len));
        const close_start = self.findToken(search_close, last.end, close_token, false) orelse return null;
        if (first.start == last.start) {
            if (self.findToken(open_end, close_start, close_token, false) != null) return null;
        } else {
            if (self.findToken(open_end, first.end, close_token, false) != null or
                self.findToken(last.start, close_start, close_token, false) != null) return null;
        }
        if (open_end < close_start and self.table.byteAt(open_end) == ' ') open_end += 1;
        return .{
            .open_start = open_start,
            .open_end = open_end,
            .close_start = if (close_start > open_end and self.table.byteAt(close_start - 1) == ' ') close_start - 1 else close_start,
            .close_end = close_start + close_len,
        };
    }

    pub fn trimTrailingWhitespace(self: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
        var edits: std.ArrayList(TextEdit) = .empty;
        defer edits.deinit(gpa);
        for (0..self.table.lineCount()) |line| {
            const range = self.table.lineRange(line);
            var start = range.end;
            while (start > range.start and isIndentByte(self.table.byteAt(start - 1).?)) start -= 1;
            if (start < range.end) try edits.append(gpa, .{ .start = start, .end = range.end, .text = "" });
        }
        try self.applyTrackedTextEdits(gpa, edits.items, timestamp_ms);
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
        try self.applyTextEditsWithSelection(gpa, edits, primary, null, timestamp_ms);
    }

    pub fn applyTextEditsWithSelection(
        self: *Document,
        gpa: std.mem.Allocator,
        edits: []const TextEdit,
        primary: usize,
        primary_sel: ?PrimarySelection,
        timestamp_ms: i64,
    ) !void {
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

        const base_pos = @as(usize, @intCast(@as(isize, @intCast(edits[primary].start)) + delta_before_primary));
        const after = if (primary_sel) |ps| Selection{
            .anchor = base_pos + @min(ps.anchor, edits[primary].text.len),
            .head = base_pos + @min(ps.head, edits[primary].text.len),
        } else Selection.caret(base_pos + edits[primary].text.len);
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
        self.syntax_cache.invalidateFrom(line_hint);
    }

    pub fn convertLineEndings(self: *Document, gpa: std.mem.Allocator, target: LineEnding, timestamp_ms: i64) !void {
        self.table.line_ending = target;
        const raw = try self.exportBytes(gpa);
        defer gpa.free(raw);

        var needs_change = false;
        if (target == .lf) {
            needs_change = std.mem.indexOfScalar(u8, raw, '\r') != null;
        } else {
            for (raw, 0..) |b, i| {
                if (b == '\n' and (i == 0 or raw[i - 1] != '\r')) {
                    needs_change = true;
                    break;
                }
            }
        }
        if (!needs_change) return;

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try out.ensureTotalCapacity(gpa, if (target == .crlf) raw.len + raw.len / 16 else raw.len);
        const orig_head = self.cursors.primarySelection().head;
        var new_head: usize = 0;
        var i: usize = 0;
        while (i < raw.len) {
            if (i == orig_head) new_head = out.items.len;
            if (raw[i] == '\r' and i + 1 < raw.len and raw[i + 1] == '\n') {
                if (i + 1 == orig_head) new_head = out.items.len;
                try out.appendSlice(gpa, target.bytes());
                i += 2;
            } else if (raw[i] == '\n') {
                try out.appendSlice(gpa, target.bytes());
                i += 1;
            } else {
                try out.append(gpa, raw[i]);
                i += 1;
            }
        }
        if (orig_head >= raw.len) new_head = out.items.len;

        const edits = [_]TextEdit{.{ .start = 0, .end = raw.len, .text = out.items }};
        try self.applyTextEditsWithSelection(gpa, &edits, 0, .{ .anchor = new_head, .head = new_head }, timestamp_ms);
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
        try self.search.findAll(gpa, &self.table, self.cursors.primarySelection().head);
        return count;
    }

    pub fn undo(self: *Document, gpa: std.mem.Allocator) !bool {
        const ok = try self.history.undo(gpa, &self.table, &self.cursors);
        if (ok) self.syntax_cache.reset();
        return ok;
    }

    pub fn redo(self: *Document, gpa: std.mem.Allocator) !bool {
        const ok = try self.history.redo(gpa, &self.table, &self.cursors);
        if (ok) self.syntax_cache.reset();
        return ok;
    }

    const LineSpan = struct { first: usize, last: usize };
    const LineGroup = struct { lines: LineSpan, next: usize };

    fn selectedLines(self: *const Document, sel: Selection) LineSpan {
        const first = self.table.offsetToLineCol(sel.start()).line;
        const end = self.table.offsetToLineCol(sel.end());
        // A selection ending in column 1 reaches the preceding line, not this one.
        return .{ .first = first, .last = if (end.line > first and end.col == 0) end.line - 1 else end.line };
    }

    fn lineEndAffinity(self: *const Document, sel: Selection) TextEditMap.Affinity {
        return if (!sel.isEmpty() and self.table.offsetToLineCol(sel.end()).col == 0) .before else .after;
    }

    fn lineGroup(self: *const Document, start: usize) LineGroup {
        const sels = self.cursors.items.items;
        var lines = self.selectedLines(sels[start]);
        var i = start + 1;
        while (i < sels.len) : (i += 1) {
            const next = self.selectedLines(sels[i]);
            if (next.first > lines.last) break;
            lines.last = @max(lines.last, next.last);
        }
        return .{ .lines = lines, .next = i };
    }

    fn leadingWhitespace(self: *const Document, line: pt.LineRange, tab_size: usize, indent_byte: u8) struct { end: usize, columns: usize, matching_prefix: usize } {
        var p = line.start;
        var columns: usize = 0;
        var prefix: usize = 0;
        while (p < line.end) : (p += 1) {
            const byte = self.table.byteAt(p).?;
            if (!isIndentByte(byte)) break;
            if (byte == indent_byte and prefix == p - line.start) prefix += 1;
            columns = nextIndentColumn(columns, byte, tab_size);
        }
        return .{ .end = p, .columns = columns, .matching_prefix = prefix };
    }

    fn indentAtColumn(self: *const Document, start: usize, end: usize, tab_size: usize, column: usize) usize {
        var p = start;
        var current: usize = 0;
        while (p < end and current < column) : (p += 1) {
            current = nextIndentColumn(current, self.table.byteAt(p).?, tab_size);
            if (current > column) break;
        }
        return p;
    }

    fn fileExtension(self: *const Document) []const u8 {
        const name = self.display_name;
        const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return "";
        return name[dot + 1 ..];
    }

    fn lineCommentPrefix(self: *const Document) ?[]const u8 {
        const ext = self.fileExtension();
        if (self.language == .html_css and (std.ascii.eqlIgnoreCase(ext, "scss") or std.ascii.eqlIgnoreCase(ext, "less"))) return "//";
        if (self.language == .json) return if (std.ascii.eqlIgnoreCase(ext, "toml")) "#" else "//";
        if (self.language == .shell and (std.ascii.eqlIgnoreCase(ext, "bat") or std.ascii.eqlIgnoreCase(ext, "cmd"))) return "@REM ";
        return self.language.lineCommentPrefix();
    }

    const BlockTokens = struct {
        open: []const u8,
        close: []const u8,
        empty: []const u8,

        fn init(comptime open: []const u8, comptime close: []const u8) BlockTokens {
            return .{ .open = open ++ " ", .close = " " ++ close, .empty = open ++ "  " ++ close };
        }
    };

    fn blockCommentTokens(self: *const Document) ?BlockTokens {
        return switch (self.language) {
            .c_cpp, .rust, .go, .ts_js, .java, .jsonc, .hlsl => BlockTokens.init("/*", "*/"),
            .json => if (std.ascii.eqlIgnoreCase(self.fileExtension(), "toml")) null else BlockTokens.init("/*", "*/"),
            .lua => BlockTokens.init("--[[", "]]"),
            .markdown => BlockTokens.init("<!--", "-->"),
            .html_css => blk: {
                const ext = self.fileExtension();
                if (std.ascii.eqlIgnoreCase(ext, "css") or std.ascii.eqlIgnoreCase(ext, "scss") or std.ascii.eqlIgnoreCase(ext, "less")) {
                    break :blk BlockTokens.init("/*", "*/");
                }
                break :blk BlockTokens.init("<!--", "-->");
            },
            .shell => blk: {
                const ext = self.fileExtension();
                break :blk if (std.ascii.eqlIgnoreCase(ext, "ps1") or std.ascii.eqlIgnoreCase(ext, "psm1"))
                    BlockTokens.init("<#", "#>")
                else
                    null;
            },
            .plain, .zig, .python, .svelte => null,
        };
    }

    fn matchesAt(self: *const Document, offset: usize, end: usize, token: []const u8) bool {
        if (offset > end or token.len > end - offset) return false;
        for (token, 0..) |byte, i| {
            if (std.ascii.toLower(self.table.byteAt(offset + i).?) != std.ascii.toLower(byte)) return false;
        }
        return true;
    }

    fn findToken(self: *const Document, start: usize, end: usize, token: []const u8, reverse: bool) ?usize {
        if (start >= end or token.len > end - start) return null;
        if (self.table.contiguousSlice(start, end)) |bytes| {
            const found = if (reverse) std.mem.lastIndexOf(u8, bytes, token) else std.mem.indexOf(u8, bytes, token);
            return if (found) |i| start + i else null;
        }
        var i: usize = 0;
        const last = end - token.len;
        while (i <= last - start) : (i += 1) {
            const at = if (reverse) last - i else start + i;
            if (self.matchesAt(at, end, token)) return at;
        }
        return null;
    }

    fn applyTrackedTextEdits(self: *Document, gpa: std.mem.Allocator, edits: []const TextEdit, timestamp_ms: i64) !void {
        if (edits.len == 0) return;
        const sels = self.cursors.items.items;
        var local: [8]Selection = undefined;
        const after = if (sels.len <= local.len) local[0..sels.len] else try gpa.alloc(Selection, sels.len);
        defer if (sels.len > local.len) gpa.free(after);
        var mapper: TextEditMap = .{ .edits = edits };
        for (sels, after) |sel, *mapped| mapped.* = mapper.selection(sel, .after, self.lineEndAffinity(sel));
        try self.commitMappedTextEdits(gpa, edits, after, timestamp_ms);
    }

    fn commitMappedTextEdits(self: *Document, gpa: std.mem.Allocator, edits: []const TextEdit, after: []Selection, timestamp_ms: i64) !void {
        var inserted_bytes: usize = 0;
        var inserted_lines: usize = 0;
        for (edits) |edit| {
            inserted_bytes += edit.text.len;
            inserted_lines += std.mem.count(u8, edit.text, "\n");
        }
        var mapped: CursorSet = .{ .items = .fromOwnedSlice(after), .primary = self.cursors.primary };
        mapped.normalize();
        try self.commitTextEdits(gpa, edits, inserted_bytes, inserted_lines, mapped.items.items, mapped.primary, timestamp_ms);
    }

    fn baseName(path: []const u8) []const u8 {
        var i = path.len;
        while (i > 0) : (i -= 1) {
            if (path[i - 1] == '/' or path[i - 1] == '\\') return path[i..];
        }
        return path;
    }
};

fn isIndentByte(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

fn nextIndentColumn(column: usize, byte: u8, tab_size: usize) usize {
    return column + if (byte == '\t') tab_size - column % tab_size else 1;
}

fn textEditLessThan(_: void, a: TextEdit, b: TextEdit) bool {
    return if (a.start == b.start) a.end > b.end else a.start < b.start;
}

// Cursor endpoints and edits are both in ascending order in the original text.
const TextEditMap = struct {
    const Affinity = enum { before, after };

    edits: []const TextEdit,
    index: usize = 0,
    inserted: usize = 0,
    removed: usize = 0,

    fn offset(self: *TextEditMap, pos: usize, affinity: Affinity) usize {
        while (self.index < self.edits.len) : (self.index += 1) {
            const edit = self.edits[self.index];
            if (pos < edit.start) break;
            if (pos == edit.start and edit.start == edit.end) {
                var mapped = self.shifted(pos);
                if (affinity == .after) {
                    for (self.edits[self.index..]) |insertion| {
                        if (insertion.start != pos or insertion.end != pos) break;
                        mapped += insertion.text.len;
                    }
                }
                return mapped;
            }
            if (pos < edit.end) {
                const within = if (affinity == .after) edit.text.len else @min(pos - edit.start, edit.text.len);
                return self.shifted(edit.start) + within;
            }
            self.inserted += edit.text.len;
            self.removed += edit.end - edit.start;
        }
        return self.shifted(pos);
    }

    fn shifted(self: *const TextEditMap, pos: usize) usize {
        return pos - self.removed + self.inserted;
    }

    fn selection(self: *TextEditMap, sel: Selection, start: Affinity, end: Affinity) Selection {
        const lo = self.offset(sel.start(), start);
        const hi = if (sel.isEmpty()) lo else self.offset(sel.end(), end);
        return if (sel.anchor <= sel.head) .{ .anchor = lo, .head = hi } else .{ .anchor = hi, .head = lo };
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

test "syntax cache allocates only for the lexed prefix and skips large files" {
    const gpa = std.testing.allocator;
    var doc = try Document.initFromFileBytes(gpa, 1, "small.c", "/*\ncomment\n*/\n");
    defer doc.deinit(gpa);
    try std.testing.expectEqual(0, doc.syntax_cache.states.capacity);
    try doc.ensureSyntaxStateBefore(gpa, 2);
    try std.testing.expectEqual(2, doc.syntax_cache.states.items.len);
    doc.syntax_cache.invalidateFrom(1);
    try std.testing.expectEqual(1, doc.syntax_cache.states.items.len);
    try doc.ensureSyntaxStateBefore(gpa, 3);
    try std.testing.expectEqual(syntax.LexState.normal, doc.syntax_cache.stateBeforeLine(3));

    const bytes = try gpa.alloc(u8, 100_001);
    @memset(bytes, '\n');
    var large = Document.initFromOwnedFileBytes(gpa, 2, "large.c", bytes) catch |err| {
        gpa.free(bytes);
        return err;
    };
    defer large.deinit(gpa);
    try std.testing.expect(large.usesLargeFileMode());
    try large.ensureSyntaxStateBefore(gpa, large.lineCount() - 1);
    try std.testing.expectEqual(0, large.syntax_cache.states.capacity);
    try large.insertText(gpa, "edit", 0);
    try std.testing.expectEqualStrings("edit", large.table.contiguousSlice(0, 4).?);
}

test "a long line selects large file mode independently of file extension" {
    const gpa = std.testing.allocator;
    const bytes = try gpa.alloc(u8, 64 * 1024 + 1);
    @memset(bytes, 'x');
    var doc = Document.initFromOwnedFileBytes(gpa, 1, "test.unknown", bytes) catch |err| {
        gpa.free(bytes);
        return err;
    };
    defer doc.deinit(gpa);
    try std.testing.expectEqual(Language.plain, doc.language);
    try std.testing.expect(doc.usesLargeFileMode());
}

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

fn expectDocumentBytes(doc: *const Document, expected: []const u8) !void {
    const bytes = try doc.exportBytes(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings(expected, bytes);
}

test "line indentation uses tab stops and rebases disjoint reversed selections" {
    const gpa = std.testing.allocator;
    const before = " a\r\n\tb\r\n\r\nkeep\r\n  z";
    var doc = try Document.initFromFileBytes(gpa, 1, "main.zig", before);
    defer doc.deinit(gpa);
    try doc.cursors.setSingle(gpa, .{ .anchor = 10, .head = 0 });
    try doc.cursors.addCursor(gpa, Selection.caret(18));

    try doc.indentLines(gpa, 1);
    try expectDocumentBytes(&doc, "  a\r\n    b\r\n\r\nkeep\r\n    z");
    try std.testing.expectEqualSlices(Selection, &.{ .{ .anchor = 14, .head = 0 }, Selection.caret(24) }, doc.cursors.items.items);
    try std.testing.expectEqual(@as(usize, 1), doc.cursors.primary);
    try std.testing.expect(try doc.undo(gpa));
    try expectDocumentBytes(&doc, before);
    try std.testing.expectEqual(Selection.caret(18), doc.cursors.primarySelection());
    try std.testing.expect(try doc.redo(gpa));
    try std.testing.expectEqual(Selection.caret(24), doc.cursors.primarySelection());

    try doc.outdentLines(gpa, 2);
    try expectDocumentBytes(&doc, "a\r\n  b\r\n\r\nkeep\r\n  z");
    try std.testing.expectEqualSlices(Selection, &.{ .{ .anchor = 10, .head = 0 }, Selection.caret(18) }, doc.cursors.items.items);
}

test "Tab advances a caret and indents a full-line selection in the same action" {
    const gpa = std.testing.allocator;
    var doc = try Document.initFromFileBytes(gpa, 1, "main.zig", "abcd\nx\n  y");
    defer doc.deinit(gpa);
    try doc.cursors.setSingle(gpa, Selection.caret(1));
    try doc.cursors.addCursor(gpa, .{ .anchor = 6, .head = 5 });

    try doc.indentOrTab(gpa, 1);
    try expectDocumentBytes(&doc, "a bcd\n  x\n  y");
    try std.testing.expectEqualSlices(Selection, &.{ Selection.caret(2), .{ .anchor = 9, .head = 6 } }, doc.cursors.items.items);
    try std.testing.expect(try doc.undo(gpa));
    try expectDocumentBytes(&doc, "abcd\nx\n  y");
}

test "line comment toggles independently and explicit chords add or remove one prefix" {
    const gpa = std.testing.allocator;
    const before = "  aa\r\n    bb\r\n\r\nend\r\n// yes\r\nlast";
    const toggled = "  // aa\r\n  //   bb\r\n\r\nend\r\nyes\r\nlast";
    var doc = try Document.initFromFileBytes(gpa, 1, "main.zig", before);
    defer doc.deinit(gpa);
    try doc.cursors.setSingle(gpa, .{ .anchor = 16, .head = 2 });
    try doc.cursors.addCursor(gpa, Selection.caret(24));

    try doc.toggleLineComment(gpa, 1);
    try expectDocumentBytes(&doc, toggled);
    try std.testing.expectEqualSlices(Selection, &.{ .{ .anchor = 22, .head = 5 }, Selection.caret(27) }, doc.cursors.items.items);
    try doc.setLineComment(gpa, 2, true);
    try expectDocumentBytes(&doc, "  // // aa\r\n  // //   bb\r\n\r\nend\r\n// yes\r\nlast");
    try doc.setLineComment(gpa, 3, false);
    try expectDocumentBytes(&doc, toggled);
    try doc.toggleLineComment(gpa, 4);
    try expectDocumentBytes(&doc, before);
    try std.testing.expect(try doc.undo(gpa));
    try expectDocumentBytes(&doc, toggled);
}

test "block comment wraps independent selections and places a caret between tokens" {
    const gpa = std.testing.allocator;
    const before = "a + b + c";
    const wrapped = "a + /*  */b + /* c */";
    var doc = try Document.initFromFileBytes(gpa, 1, "main.css", before);
    defer doc.deinit(gpa);
    try doc.cursors.setSingle(gpa, Selection.caret(4));
    try doc.cursors.addCursor(gpa, .{ .anchor = 9, .head = 8 });

    try doc.toggleBlockComment(gpa, 1);
    try expectDocumentBytes(&doc, wrapped);
    try std.testing.expectEqualSlices(Selection, &.{ Selection.caret(7), .{ .anchor = 18, .head = 17 } }, doc.cursors.items.items);
    try doc.toggleBlockComment(gpa, 2);
    try expectDocumentBytes(&doc, before);
    try std.testing.expectEqualSlices(Selection, &.{ Selection.caret(4), .{ .anchor = 9, .head = 8 } }, doc.cursors.items.items);
    try std.testing.expect(try doc.undo(gpa));
    try expectDocumentBytes(&doc, wrapped);
}

test "trim trailing whitespace preserves CRLF and maps all cursor endpoints" {
    const gpa = std.testing.allocator;
    const before = "a \t\r\n\t\r\nb  ";
    var doc = try Document.initFromFileBytes(gpa, 1, null, before);
    defer doc.deinit(gpa);
    try doc.cursors.setSingle(gpa, Selection.caret(2));
    try doc.cursors.addCursor(gpa, .{ .anchor = 11, .head = 8 });

    try doc.trimTrailingWhitespace(gpa, 1);
    try expectDocumentBytes(&doc, "a\r\n\r\nb");
    try std.testing.expectEqualSlices(Selection, &.{ Selection.caret(1), .{ .anchor = 6, .head = 5 } }, doc.cursors.items.items);
    try std.testing.expect(try doc.undo(gpa));
    try expectDocumentBytes(&doc, before);
    try std.testing.expectEqual(Selection.caret(2), doc.cursors.items.items[0]);
}

test "copy lines preserves selection direction and columns on both copies" {
    const gpa = std.testing.allocator;
    const before = "ab\r\ncd\r\nef";
    const after = "ab\r\nab\r\ncd\r\nef\r\nef";
    var doc = try Document.initFromFileBytes(gpa, 1, null, before);
    defer doc.deinit(gpa);
    try doc.cursors.setSingle(gpa, .{ .anchor = 4, .head = 1 });
    try doc.cursors.addCursor(gpa, Selection.caret(9));

    try doc.duplicateLinesUp(gpa, 1);
    try expectDocumentBytes(&doc, after);
    try std.testing.expectEqualSlices(Selection, &.{ .{ .anchor = 4, .head = 1 }, Selection.caret(13) }, doc.cursors.items.items);
    try std.testing.expect(try doc.undo(gpa));
    try expectDocumentBytes(&doc, before);
    try doc.duplicateLines(gpa, 2);
    try expectDocumentBytes(&doc, after);
    try std.testing.expectEqualSlices(Selection, &.{ .{ .anchor = 8, .head = 5 }, Selection.caret(17) }, doc.cursors.items.items);
    try std.testing.expectEqual(@as(usize, 1), doc.cursors.primary);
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

test "per-language default indentation is 2 globally and 4 for Python" {
    const gpa = std.testing.allocator;
    var empty_doc = try Document.initEmpty(gpa, 1, "untitled");
    defer empty_doc.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 2), empty_doc.tab_size);

    try empty_doc.setFilePath(gpa, "script.py");
    try std.testing.expectEqual(Language.python, empty_doc.language);
    try std.testing.expectEqual(@as(u8, 4), empty_doc.tab_size);

    try empty_doc.setFilePath(gpa, "script.ts");
    try std.testing.expectEqual(Language.ts_js, empty_doc.language);
    try std.testing.expectEqual(@as(u8, 2), empty_doc.tab_size);

    var zig_doc = try Document.initFromFileBytes(gpa, 2, "main.zig", "const x = 1;");
    defer zig_doc.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 2), zig_doc.tab_size);

    var py_doc = try Document.initFromFileBytes(gpa, 3, "app.py", "def f():\n    pass\n");
    defer py_doc.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 4), py_doc.tab_size);

    var pyi_doc = try Document.initFromFileBytes(gpa, 4, "types.pyi", "x: int\n");
    defer pyi_doc.deinit(gpa);
    try std.testing.expectEqual(@as(u8, 4), pyi_doc.tab_size);
}

test "VS Code auto-brackets, surround, overtype skip, pair backspace, and multi-cursor undo/redo" {
    const gpa = std.testing.allocator;

    // Auto-pair, overtype skip, surround, pair backspace
    {
        var doc = try Document.initFromFileBytes(gpa, 1, "main.py", "");
        defer doc.deinit(gpa);

        try doc.typeText(gpa, "(", 100);
        var bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("()", bytes);
        gpa.free(bytes);
        try std.testing.expectEqual(@as(usize, 1), doc.cursors.primarySelection().head);

        // Type `"` inside parens -> `("")`
        try doc.typeText(gpa, "\"", 110);
        bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("(\"\")", bytes);
        gpa.free(bytes);
        try std.testing.expectEqual(@as(usize, 2), doc.cursors.primarySelection().head);

        // Backspace empty `""` pair -> `()`
        try doc.backspace(gpa, false, 120);
        bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("()", bytes);
        gpa.free(bytes);
        try std.testing.expectEqual(@as(usize, 1), doc.cursors.primarySelection().head);

        // Overtype `)` skips without modifying document
        const rev_before = doc.table.revision;
        try doc.typeText(gpa, ")", 130);
        try std.testing.expectEqual(rev_before, doc.table.revision);
        try std.testing.expectEqual(@as(usize, 2), doc.cursors.primarySelection().head);

        // Selection surround: select `()` and type `[` -> `[()]` keeping inner selected
        try doc.cursors.setSingle(gpa, .{ .anchor = 0, .head = 2 });
        try doc.typeText(gpa, "[", 200);
        bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("[()]", bytes);
        gpa.free(bytes);
        try std.testing.expectEqual(@as(usize, 1), doc.cursors.primarySelection().anchor);
        try std.testing.expectEqual(@as(usize, 3), doc.cursors.primarySelection().head);
    }

    // Python f-string interpolation `{|}` and triple quote `"""|"""`
    {
        var doc = try Document.initFromFileBytes(gpa, 2, "app.py", "s = f\"\"");
        defer doc.deinit(gpa);
        try doc.cursors.setSingle(gpa, Selection.caret(doc.table.totalBytes()));
        // Typing 3rd `"` completes triple quote `"""|"""` (`"s = f\"\"\"".len == 8`)
        try doc.typeText(gpa, "\"", 300);
        var bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("s = f\"\"\"\"\"\"", bytes);
        gpa.free(bytes);
        try std.testing.expectEqual(@as(usize, 8), doc.cursors.primarySelection().head);

        // Typing `{` inside f-string auto-closes `{|}`
        try doc.typeText(gpa, "{", 310);
        bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("s = f\"\"\"{}\"\"\"", bytes);
        gpa.free(bytes);
        try std.testing.expectEqual(@as(usize, 9), doc.cursors.primarySelection().head);
    }

    // Multi-cursor auto-pair + undo/redo exactness
    {
        var doc = try Document.initFromFileBytes(gpa, 3, "main.zig", "fn a\nfn b");
        defer doc.deinit(gpa);
        try doc.cursors.setSingle(gpa, Selection.caret(4));
        try doc.cursors.addCursor(gpa, Selection.caret(9));

        try doc.typeText(gpa, "(", 400);
        var bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("fn a()\nfn b()", bytes);
        gpa.free(bytes);

        try std.testing.expect(try doc.undo(gpa));
        bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("fn a\nfn b", bytes);
        gpa.free(bytes);

        try std.testing.expect(try doc.redo(gpa));
        bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("fn a()\nfn b()", bytes);
        gpa.free(bytes);
    }
}

test "smart auto-indent on newline, electric outdent, soft-tab backspace, and undo/redo" {
    const gpa = std.testing.allocator;

    // Split `{|}` in Zig -> Enter -> electric `}`
    {
        var doc = try Document.initFromFileBytes(gpa, 1, "main.zig", "fn foo() void {}");
        defer doc.deinit(gpa);
        try doc.cursors.setSingle(gpa, Selection.caret(15)); // between `{` and `}`
        try doc.insertNewline(gpa, 100);
        var bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("fn foo() void {\n  \n}", bytes);
        gpa.free(bytes);
        try std.testing.expectEqual(@as(usize, 18), doc.cursors.primarySelection().head);

        // Undo restores exact single line
        try std.testing.expect(try doc.undo(gpa));
        bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("fn foo() void {}", bytes);
        gpa.free(bytes);
    }

    // Electric outdent when typing `}` on indented line, plus soft-tab backspace
    {
        var doc = try Document.initFromFileBytes(gpa, 2, "main.py", "def f():");
        defer doc.deinit(gpa);
        try doc.cursors.setSingle(gpa, Selection.caret(8));
        try doc.insertNewline(gpa, 200);
        var bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("def f():\n    ", bytes);
        gpa.free(bytes);

        // Soft-tab backspace removes all 4 spaces to tab stop
        try doc.backspace(gpa, false, 210);
        bytes = try doc.exportBytes(gpa);
        try std.testing.expectEqualStrings("def f():\n", bytes);
        gpa.free(bytes);

        var doc_ts = try Document.initFromFileBytes(gpa, 3, "app.ts", "function f() {\n  ");
        defer doc_ts.deinit(gpa);
        try doc_ts.cursors.setSingle(gpa, Selection.caret(doc_ts.table.totalBytes()));
        try doc_ts.typeText(gpa, "}", 300);
        bytes = try doc_ts.exportBytes(gpa);
        try std.testing.expectEqualStrings("function f() {\n}", bytes);
        gpa.free(bytes);
    }
}
