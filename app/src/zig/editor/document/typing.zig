const std = @import("std");
const cursor = @import("../cursor.zig");
const history = @import("../history.zig");
const auto_edit = @import("../auto_edit.zig");
const doc_mod = @import("../document.zig");

const Document = doc_mod.Document;
const Selection = cursor.Selection;
const EditOp = history.EditOp;
const EditKind = history.EditKind;

const inline_cursor_cap = 8;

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
    doc: *Document,
    gpa: std.mem.Allocator,
    edits: []const CursorEdit,
    kind: EditKind,
    timestamp_ms: i64,
) !void {
    if (edits.len == 0) return;

    const before_cursors = try doc.cursors.cloneSlice(gpa);
    defer gpa.free(before_cursors);
    const before_primary = doc.cursors.primary;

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
        const del = try doc.table.copyRangeAlloc(gpa, ed.start, ed.end);
        errdefer if (del.len > 0) gpa.free(del);
        if (ed.end > ed.start) try doc.table.delete(gpa, ed.start, ed.end - ed.start);
        if (ed.text.len > 0) try doc.table.insert(gpa, ed.start, ed.text);
        const ins: []u8 = if (ed.text.len > 0) try gpa.dupe(u8, ed.text) else &.{};
        errdefer if (ins.len > 0) gpa.free(ins);

        try ops.append(gpa, .{
            .offset = ed.start,
            .deleted = del,
            .inserted = ins,
        });
        const lc = doc.table.offsetToLineCol(ed.start);
        min_line = @min(min_line, lc.line);
    }

    var cumulative_delta: isize = 0;
    if (doc.cursors.items.items.len == edits.len) {
        for (doc.cursors.items.items, edits) |*sel, ed| {
            const base = @as(usize, @intCast(@as(isize, @intCast(ed.start)) + cumulative_delta));
            sel.* = .{
                .anchor = base + ed.anchor_rel,
                .head = base + ed.head_rel,
            };
            cumulative_delta += @as(isize, @intCast(ed.text.len)) - @as(isize, @intCast(ed.end - ed.start));
        }
        doc.cursors.normalize();
    }

    const after_cursors = try doc.cursors.cloneSlice(gpa);
    defer gpa.free(after_cursors);

    const line_hint = if (min_line == std.math.maxInt(usize)) 0 else min_line;
    try doc.history.record(gpa, ops.items, before_cursors, before_primary, after_cursors, doc.cursors.primary, kind, timestamp_ms, line_hint);
    ops.deinit(gpa);

    doc.syntax_cache.invalidateFrom(line_hint);
}

pub fn typeText(doc: *Document, gpa: std.mem.Allocator, text: []const u8, timestamp_ms: i64) !void {
    if (text.len == 0) return;
    if (text.len != 1 or doc.usesLargeFileMode() or (!doc.auto_closing_brackets and !doc.auto_indent)) {
        try insertText(doc, gpa, text, timestamp_ms);
        return;
    }

    const ch = text[0];
    const cursors = doc.cursors.items.items;
    if (cursors.len == 0) {
        try insertText(doc, gpa, text, timestamp_ms);
        return;
    }

    var all_non_empty = true;
    var all_empty = true;
    for (cursors) |sel| {
        if (sel.isEmpty()) all_non_empty = false else all_empty = false;
    }

    // 1. Selection surround (e.g. selecting `foo` and typing `"` or `(`)
    if (doc.auto_closing_brackets and all_non_empty) {
        if (auto_edit.surroundCloseFor(ch)) |close_ch| {
            var local_edits: [inline_cursor_cap]CursorEdit = undefined;
            const edits = if (cursors.len <= local_edits.len) local_edits[0..cursors.len] else try gpa.alloc(CursorEdit, cursors.len);
            defer if (cursors.len > local_edits.len) gpa.free(edits);

            var local_bufs: [inline_cursor_cap][]u8 = undefined;
            const bufs = if (cursors.len <= local_bufs.len) local_bufs[0..cursors.len] else try gpa.alloc([]u8, cursors.len);
            defer {
                for (bufs) |b| if (b.len > 0) gpa.free(b);
                if (cursors.len > local_bufs.len) gpa.free(bufs);
            }
            @memset(bufs, &.{});

            for (cursors, 0..) |sel, idx| {
                const s = sel.start();
                const e = sel.end();
                const sel_len = e - s;
                const buf = try gpa.alloc(u8, sel_len + 2);
                buf[0] = ch;
                if (sel_len > 0) _ = doc.table.copyRange(s, e, buf[1 .. 1 + sel_len]);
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
            try applyCursorEdits(doc, gpa, edits, .other, timestamp_ms);
            return;
        }
    }

    if (all_empty) {
        var max_line: usize = 0;
        for (cursors) |sel| {
            max_line = @max(max_line, doc.table.offsetToLineCol(sel.head).line);
        }
        try doc.ensureSyntaxStateBefore(gpa, max_line);

        // 2. Closing character overtype
        if (doc.auto_closing_brackets and auto_edit.isClosingChar(ch)) {
            var all_skip = true;
            for (cursors) |sel| {
                const line_idx = doc.table.offsetToLineCol(sel.head).line;
                const st = doc.syntax_cache.stateBeforeLine(line_idx);
                if (!auto_edit.shouldSkipClosing(&doc.table, doc.language, st, sel.head, ch)) {
                    all_skip = false;
                    break;
                }
            }
            if (all_skip) {
                for (cursors) |*sel| {
                    sel.* = Selection.caret(sel.head + 1);
                }
                doc.cursors.normalize();
                return;
            }
        }

        // 3. Electric outdent on `}`, `]`, `)` when preceded only by indentation
        if (doc.auto_indent and (ch == '}' or ch == ']' or ch == ')')) {
            var local_plans: [inline_cursor_cap]?auto_edit.ElectricOutdentPlan = undefined;
            const plans = if (cursors.len <= local_plans.len) local_plans[0..cursors.len] else try gpa.alloc(?auto_edit.ElectricOutdentPlan, cursors.len);
            defer if (cursors.len > local_plans.len) gpa.free(plans);
            var any_outdent = false;
            for (cursors, 0..) |sel, idx| {
                const line_idx = doc.table.offsetToLineCol(sel.head).line;
                const st = doc.syntax_cache.stateBeforeLine(line_idx);
                plans[idx] = auto_edit.computeElectricOutdent(&doc.table, doc.language, st, sel.head, ch, doc.tab_size);
                if (plans[idx] != null) any_outdent = true;
            }
            if (any_outdent) {
                var local_edits: [inline_cursor_cap]CursorEdit = undefined;
                const edits = if (cursors.len <= local_edits.len) local_edits[0..cursors.len] else try gpa.alloc(CursorEdit, cursors.len);
                defer if (cursors.len > local_edits.len) gpa.free(edits);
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
                try applyCursorEdits(doc, gpa, edits, .other, timestamp_ms);
                return;
            }
        }

        // 4. Opening pair / triple-quote auto-close
        if (doc.auto_closing_brackets) {
            const line0 = doc.table.offsetToLineCol(cursors[0].head).line;
            const st0 = doc.syntax_cache.stateBeforeLine(line0);
            const first_act = auto_edit.classifyAutoClose(&doc.table, doc.language, st0, cursors[0].head, ch);
            if (first_act != .none) {
                var all_match = true;
                for (cursors[1..]) |sel| {
                    const ln = doc.table.offsetToLineCol(sel.head).line;
                    const st = doc.syntax_cache.stateBeforeLine(ln);
                    const act = auto_edit.classifyAutoClose(&doc.table, doc.language, st, sel.head, ch);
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
                    var local_edits: [inline_cursor_cap]CursorEdit = undefined;
                    const edits = if (cursors.len <= local_edits.len) local_edits[0..cursors.len] else try gpa.alloc(CursorEdit, cursors.len);
                    defer if (cursors.len > local_edits.len) gpa.free(edits);
                    for (cursors, 0..) |sel, idx| {
                        edits[idx] = .{
                            .start = sel.head,
                            .end = sel.head,
                            .text = ins_slice,
                            .anchor_rel = 1,
                            .head_rel = 1,
                        };
                    }
                    try applyCursorEdits(doc, gpa, edits, .typing, timestamp_ms);
                    return;
                }
            }
        }
    }

    try insertText(doc, gpa, text, timestamp_ms);
}

pub fn insertText(doc: *Document, gpa: std.mem.Allocator, text: []const u8, timestamp_ms: i64) !void {
    if (text.len == 0) return;
    const before_cursors = try doc.cursors.cloneSlice(gpa);
    defer gpa.free(before_cursors);
    const before_primary = doc.cursors.primary;

    var ops: std.ArrayList(EditOp) = .empty;
    errdefer {
        for (ops.items) |op| op.deinit(gpa);
        ops.deinit(gpa);
    }

    // Apply from end to start so earlier offsets remain valid.
    const count = doc.cursors.items.items.len;
    var min_line: usize = std.math.maxInt(usize);

    var i = count;
    while (i > 0) {
        i -= 1;
        const sel = doc.cursors.items.items[i];
        const s = sel.start();
        const e = sel.end();
        const del = try doc.table.copyRangeAlloc(gpa, s, e);
        errdefer if (del.len > 0) gpa.free(del);
        if (e > s) try doc.table.delete(gpa, s, e - s);
        try doc.table.insert(gpa, s, text);
        const ins = try gpa.dupe(u8, text);
        errdefer gpa.free(ins);

        try ops.append(gpa, .{
            .offset = s,
            .deleted = del,
            .inserted = ins,
        });
        const lc = doc.table.offsetToLineCol(s);
        min_line = @min(min_line, lc.line);
    }

    std.mem.reverse(EditOp, ops.items);

    var cumulative_delta: isize = 0;
    for (doc.cursors.items.items, 0..) |*sel, c_idx| {
        const orig = before_cursors[c_idx];
        const s = orig.start();
        const e = orig.end();
        const new_pos = @as(usize, @intCast(@as(isize, @intCast(s)) + cumulative_delta)) + text.len;
        sel.* = Selection.caret(new_pos);
        cumulative_delta += @as(isize, @intCast(text.len)) - @as(isize, @intCast(e - s));
    }
    doc.cursors.normalize();

    const after_cursors = try doc.cursors.cloneSlice(gpa);
    defer gpa.free(after_cursors);

    const kind: EditKind = if (text.len <= 4 and !std.mem.containsAtLeast(u8, text, 1, "\n")) .typing else .other;
    const line_hint = if (min_line == std.math.maxInt(usize)) 0 else min_line;
    try doc.history.record(gpa, ops.items, before_cursors, before_primary, after_cursors, doc.cursors.primary, kind, timestamp_ms, line_hint);
    ops.deinit(gpa);

    doc.syntax_cache.invalidateFrom(line_hint);
}

pub fn insertNewline(doc: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
    if (!doc.auto_indent and doc.cursors.items.items.len == 1) {
        const prim = doc.cursors.primarySelection();
        const lc = doc.table.offsetToLineCol(prim.start());
        const range = doc.table.lineRange(lc.line);
        const eol = doc.table.line_ending.bytes();

        var indent_end = range.start;
        const limit = @min(prim.start(), range.end);
        while (indent_end < limit) {
            const b = doc.table.byteAt(indent_end) orelse break;
            if (b != ' ' and b != '\t') break;
            indent_end += 1;
        }
        const indent_len = indent_end - range.start;
        var local_buf: [256]u8 = undefined;
        const total = eol.len + indent_len;
        const buf = if (total <= local_buf.len) local_buf[0..total] else try gpa.alloc(u8, total);
        defer if (total > local_buf.len) gpa.free(buf);
        @memcpy(buf[0..eol.len], eol);
        if (indent_len > 0) {
            _ = doc.table.copyRange(range.start, indent_end, buf[eol.len..]);
        }
        try insertText(doc, gpa, buf, timestamp_ms);
        return;
    }

    const cursors = doc.cursors.items.items;
    if (cursors.len == 0) return;

    var max_line: usize = 0;
    for (cursors) |sel| {
        max_line = @max(max_line, doc.table.offsetToLineCol(sel.start()).line);
    }
    try doc.ensureSyntaxStateBefore(gpa, max_line);

    var local_plans: [inline_cursor_cap]auto_edit.NewlinePlan = undefined;
    const plans = if (cursors.len <= local_plans.len) local_plans[0..cursors.len] else try gpa.alloc(auto_edit.NewlinePlan, cursors.len);
    defer if (cursors.len > local_plans.len) gpa.free(plans);

    var local_edits: [inline_cursor_cap]CursorEdit = undefined;
    const edits = if (cursors.len <= local_edits.len) local_edits[0..cursors.len] else try gpa.alloc(CursorEdit, cursors.len);
    defer if (cursors.len > local_edits.len) gpa.free(edits);

    for (cursors, 0..) |sel, idx| {
        const lc = doc.table.offsetToLineCol(sel.start());
        const st = doc.syntax_cache.stateBeforeLine(lc.line);
        plans[idx] = auto_edit.computeNewlinePlan(
            &doc.table,
            doc.language,
            st,
            sel.start(),
            sel.end(),
            doc.tab_size,
            doc.insert_spaces,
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

    try applyCursorEdits(doc, gpa, edits, .other, timestamp_ms);
}

pub fn backspace(doc: *Document, gpa: std.mem.Allocator, word: bool, timestamp_ms: i64) !void {
    const before_cursors = try doc.cursors.cloneSlice(gpa);
    defer gpa.free(before_cursors);
    const before_primary = doc.cursors.primary;

    var ops: std.ArrayList(EditOp) = .empty;
    errdefer {
        for (ops.items) |op| op.deinit(gpa);
        ops.deinit(gpa);
    }

    const count = doc.cursors.items.items.len;
    var min_line: usize = std.math.maxInt(usize);

    var local_deltas: [inline_cursor_cap]usize = undefined;
    var local_starts: [inline_cursor_cap]usize = undefined;
    var local_ends: [inline_cursor_cap]usize = undefined;
    const deltas = if (count <= inline_cursor_cap) local_deltas[0..count] else try gpa.alloc(usize, count);
    defer if (count > inline_cursor_cap) gpa.free(deltas);
    const starts = if (count <= inline_cursor_cap) local_starts[0..count] else try gpa.alloc(usize, count);
    defer if (count > inline_cursor_cap) gpa.free(starts);
    const ends = if (count <= inline_cursor_cap) local_ends[0..count] else try gpa.alloc(usize, count);
    defer if (count > inline_cursor_cap) gpa.free(ends);

    for (doc.cursors.items.items, 0..) |sel, idx| {
        var s = sel.start();
        var e = sel.end();
        if (s == e) {
            if (s == 0) {
                starts[idx] = 0;
                ends[idx] = 0;
                continue;
            }
            if (word) {
                s = cursor.prevWordOffset(&doc.table, s);
            } else if (doc.auto_closing_brackets and auto_edit.isDeletableEmptyPair(&doc.table, s)) {
                s = s - 1;
                e = e + 1;
            } else if (doc.auto_indent and doc.insert_spaces) {
                if (auto_edit.leadingSpaceBackspaceLen(&doc.table, s, doc.tab_size)) |snap| {
                    s = s - snap;
                } else {
                    s = prevCharOrCrlf(doc, s);
                }
            } else {
                s = prevCharOrCrlf(doc, s);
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
            const del = try doc.table.copyRangeAlloc(gpa, s, e);
            errdefer gpa.free(del);
            try doc.table.delete(gpa, s, len);
            try ops.append(gpa, .{
                .offset = s,
                .deleted = del,
                .inserted = &.{},
            });
            const lc = doc.table.offsetToLineCol(s);
            min_line = @min(min_line, lc.line);
        }
    }

    if (ops.items.len == 0) {
        ops.deinit(gpa);
        return;
    }

    var removed_so_far: usize = 0;
    for (doc.cursors.items.items, 0..) |*sel, c_idx| {
        const new_pos = starts[c_idx] - removed_so_far;
        sel.* = Selection.caret(new_pos);
        removed_so_far += deltas[c_idx];
    }
    doc.cursors.normalize();

    const after_cursors = try doc.cursors.cloneSlice(gpa);
    defer gpa.free(after_cursors);

    const line_hint = if (min_line == std.math.maxInt(usize)) 0 else min_line;
    try doc.history.record(gpa, ops.items, before_cursors, before_primary, after_cursors, doc.cursors.primary, .delete, timestamp_ms, line_hint);
    ops.deinit(gpa);

    doc.syntax_cache.invalidateFrom(line_hint);
}

fn prevCharOrCrlf(doc: *const Document, s: usize) usize {
    var prev = cursor.prevCharOffset(&doc.table, s);
    if (prev > 0 and doc.table.byteAt(prev) == '\n' and doc.table.byteAt(prev - 1) == '\r') {
        prev -= 1;
    }
    return prev;
}

pub fn deleteForward(doc: *Document, gpa: std.mem.Allocator, word: bool, timestamp_ms: i64) !void {
    const before_cursors = try doc.cursors.cloneSlice(gpa);
    defer gpa.free(before_cursors);
    const before_primary = doc.cursors.primary;

    var ops: std.ArrayList(EditOp) = .empty;
    errdefer {
        for (ops.items) |op| op.deinit(gpa);
        ops.deinit(gpa);
    }

    const count = doc.cursors.items.items.len;
    var min_line: usize = std.math.maxInt(usize);
    var local_deltas: [inline_cursor_cap]usize = undefined;
    var local_starts: [inline_cursor_cap]usize = undefined;
    const deltas = if (count <= inline_cursor_cap) local_deltas[0..count] else try gpa.alloc(usize, count);
    defer if (count > inline_cursor_cap) gpa.free(deltas);
    const starts = if (count <= inline_cursor_cap) local_starts[0..count] else try gpa.alloc(usize, count);
    defer if (count > inline_cursor_cap) gpa.free(starts);

    var i = count;
    while (i > 0) {
        i -= 1;
        const sel = doc.cursors.items.items[i];
        const s = sel.start();
        var e = sel.end();
        if (s == e) {
            const total = doc.table.totalBytes();
            if (e >= total) {
                starts[i] = s;
                deltas[i] = 0;
                continue;
            }
            e = if (word) cursor.nextWordOffset(&doc.table, e) else blk: {
                if (doc.table.byteAt(e) == '\r' and e + 1 < total and doc.table.byteAt(e + 1) == '\n') {
                    break :blk e + 2;
                }
                break :blk cursor.nextCharOffset(&doc.table, e);
            };
        }
        const len = e - s;
        starts[i] = s;
        deltas[i] = len;
        if (len > 0) {
            const del = try doc.table.copyRangeAlloc(gpa, s, e);
            errdefer gpa.free(del);
            try doc.table.delete(gpa, s, len);
            try ops.append(gpa, .{
                .offset = s,
                .deleted = del,
                .inserted = &.{},
            });
            const lc = doc.table.offsetToLineCol(s);
            min_line = @min(min_line, lc.line);
        }
    }

    if (ops.items.len == 0) {
        ops.deinit(gpa);
        return;
    }
    std.mem.reverse(EditOp, ops.items);

    var removed_so_far: usize = 0;
    for (doc.cursors.items.items, 0..) |*sel, c_idx| {
        sel.* = Selection.caret(starts[c_idx] - removed_so_far);
        removed_so_far += deltas[c_idx];
    }
    doc.cursors.normalize();

    const after_cursors = try doc.cursors.cloneSlice(gpa);
    defer gpa.free(after_cursors);

    const line_hint = if (min_line == std.math.maxInt(usize)) 0 else min_line;
    try doc.history.record(gpa, ops.items, before_cursors, before_primary, after_cursors, doc.cursors.primary, .delete, timestamp_ms, line_hint);
    ops.deinit(gpa);

    doc.syntax_cache.invalidateFrom(line_hint);
}

pub fn copyText(doc: *const Document, gpa: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    const prim = doc.cursors.primarySelection();
    if (doc.cursors.items.items.len == 1 and prim.isEmpty()) {
        const lc = doc.table.offsetToLineCol(prim.head);
        const range = doc.table.lineRange(lc.line);
        const line_bytes = try doc.table.copyRangeAlloc(gpa, range.start, range.end_with_eol);
        defer gpa.free(line_bytes);
        try out.appendSlice(gpa, line_bytes);
        return out.toOwnedSlice(gpa);
    }

    for (doc.cursors.items.items, 0..) |sel, idx| {
        if (idx > 0) try out.appendSlice(gpa, doc.table.line_ending.bytes());
        if (!sel.isEmpty()) {
            const part = try doc.table.copyRangeAlloc(gpa, sel.start(), sel.end());
            defer gpa.free(part);
            try out.appendSlice(gpa, part);
        }
    }
    return out.toOwnedSlice(gpa);
}

pub fn cutText(doc: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) ![]u8 {
    const text = try copyText(doc, gpa);
    errdefer gpa.free(text);

    const prim = doc.cursors.primarySelection();
    if (doc.cursors.items.items.len == 1 and prim.isEmpty()) {
        try doc.deleteLines(gpa, timestamp_ms);
    } else {
        try backspace(doc, gpa, false, timestamp_ms);
    }
    return text;
}
