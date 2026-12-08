const std = @import("std");
const cursor = @import("../cursor.zig");
const history = @import("../history.zig");
const auto_edit = @import("../auto_edit.zig");
const doc_mod = @import("../document.zig");
const text_edit = @import("text_edit.zig");

const Document = doc_mod.Document;
const Selection = cursor.Selection;
const CursorSet = cursor.CursorSet;
const EditKind = history.EditKind;
const TextEdit = text_edit.TextEdit;

const inline_cursor_cap = 8;

const CursorEdit = struct {
    start: usize,
    end: usize,
    text: []const u8,
    anchor_rel: usize,
    head_rel: usize,
};

fn applyCursorEdits(
    doc: *Document,
    gpa: std.mem.Allocator,
    edits: []const CursorEdit,
    kind: EditKind,
    timestamp_ms: i64,
) !void {
    if (edits.len == 0) return;

    var local_edits: [inline_cursor_cap]TextEdit = undefined;
    const text_edits = if (edits.len <= local_edits.len) local_edits[0..edits.len] else try gpa.alloc(TextEdit, edits.len);
    defer if (edits.len > local_edits.len) gpa.free(text_edits);

    var inserted_bytes: usize = 0;
    for (edits, text_edits) |ed, *te| {
        te.* = .{ .start = ed.start, .end = ed.end, .text = ed.text };
        inserted_bytes += ed.text.len;
    }

    const count = doc.cursors.items.items.len;
    var local_after: [inline_cursor_cap]Selection = undefined;
    const after_buf = if (count <= local_after.len) local_after[0..count] else try gpa.alloc(Selection, count);
    defer if (count > local_after.len) gpa.free(after_buf);

    if (count == edits.len) {
        var cumulative_delta: isize = 0;
        for (edits, after_buf) |ed, *sel| {
            const base = @as(usize, @intCast(@as(isize, @intCast(ed.start)) + cumulative_delta));
            sel.* = .{ .anchor = base + ed.anchor_rel, .head = base + ed.head_rel };
            cumulative_delta += @as(isize, @intCast(ed.text.len)) - @as(isize, @intCast(ed.end - ed.start));
        }
        var mapped: CursorSet = .{ .items = .fromOwnedSlice(after_buf), .primary = doc.cursors.primary };
        mapped.normalize();
        try text_edit.commitTextEdits(doc, gpa, text_edits, inserted_bytes, mapped.items.items, mapped.primary, kind, timestamp_ms);
    } else {
        try text_edit.commitTextEdits(doc, gpa, text_edits, inserted_bytes, doc.cursors.items.items, doc.cursors.primary, kind, timestamp_ms);
    }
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
    const cursors = doc.cursors.items.items;
    if (text.len == 0 or cursors.len == 0) return;
    var local: [inline_cursor_cap]CursorEdit = undefined;
    const edits = if (cursors.len <= local.len) local[0..cursors.len] else try gpa.alloc(CursorEdit, cursors.len);
    defer if (cursors.len > local.len) gpa.free(edits);
    for (cursors, edits) |sel, *ed| {
        ed.* = .{ .start = sel.start(), .end = sel.end(), .text = text, .anchor_rel = text.len, .head_rel = text.len };
    }
    const kind: EditKind = if (text.len <= 4 and !std.mem.containsAtLeast(u8, text, 1, "\n")) .typing else .other;
    try applyCursorEdits(doc, gpa, edits, kind, timestamp_ms);
}

fn newlineEndingAt(doc: *const Document, start: usize) []const u8 {
    const ending = doc.lineEnding();
    // Keep a bare CR separate from the delimiter so LF save normalization won't strip it.
    if (ending == .lf and start > 0 and doc.table.byteAt(start - 1) == '\r' and doc.table.byteAt(start) != '\n') {
        return "\r\n";
    }
    return ending.bytes();
}

pub fn insertNewline(doc: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
    if (!doc.auto_indent and doc.cursors.items.items.len == 1) {
        const prim = doc.cursors.primarySelection();
        const lc = doc.table.offsetToLineCol(prim.start());
        const range = doc.table.lineRange(lc.line);
        const eol = newlineEndingAt(doc, prim.start());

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
        plans[idx] = auto_edit.computeNewlinePlanWithEnding(
            &doc.table,
            doc.language,
            st,
            sel.start(),
            sel.end(),
            doc.tab_size,
            doc.insert_spaces,
            newlineEndingAt(doc, sel.start()),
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

fn commitDeletes(
    doc: *Document,
    gpa: std.mem.Allocator,
    starts: []const usize,
    ends: []const usize,
    timestamp_ms: i64,
) !void {
    const count = starts.len;
    var local_edits: [inline_cursor_cap]TextEdit = undefined;
    const edits = if (count <= local_edits.len) local_edits[0..count] else try gpa.alloc(TextEdit, count);
    defer if (count > local_edits.len) gpa.free(edits);

    var local_after: [inline_cursor_cap]Selection = undefined;
    const after = if (count <= local_after.len) local_after[0..count] else try gpa.alloc(Selection, count);
    defer if (count > local_after.len) gpa.free(after);

    var edit_count: usize = 0;
    var removed_so_far: usize = 0;
    for (starts, ends, after) |s, e, *sel| {
        const len = e -| s;
        if (len > 0) {
            edits[edit_count] = .{ .start = s, .end = e, .text = "" };
            edit_count += 1;
        }
        sel.* = Selection.caret(s - removed_so_far);
        removed_so_far += len;
    }
    if (edit_count == 0) return;

    var mapped: CursorSet = .{ .items = .fromOwnedSlice(after), .primary = doc.cursors.primary };
    mapped.normalize();
    try text_edit.commitTextEdits(doc, gpa, edits[0..edit_count], 0, mapped.items.items, mapped.primary, .delete, timestamp_ms);
}

pub fn backspace(doc: *Document, gpa: std.mem.Allocator, word: bool, timestamp_ms: i64) !void {
    const count = doc.cursors.items.items.len;
    if (count == 0) return;

    var local_starts: [inline_cursor_cap]usize = undefined;
    var local_ends: [inline_cursor_cap]usize = undefined;
    const starts = if (count <= inline_cursor_cap) local_starts[0..count] else try gpa.alloc(usize, count);
    defer if (count > inline_cursor_cap) gpa.free(starts);
    const ends = if (count <= inline_cursor_cap) local_ends[0..count] else try gpa.alloc(usize, count);
    defer if (count > inline_cursor_cap) gpa.free(ends);

    for (doc.cursors.items.items, 0..) |sel, idx| {
        var s = sel.start();
        var e = sel.end();
        if (s == e and s > 0) {
            if (word) {
                s = cursor.prevWordOffset(&doc.table, s);
            } else if (doc.auto_closing_brackets and auto_edit.isDeletableEmptyPair(&doc.table, s)) {
                s -= 1;
                e += 1;
            } else if (doc.auto_indent and doc.insert_spaces) {
                s = if (auto_edit.leadingSpaceBackspaceLen(&doc.table, s, doc.tab_size)) |snap| s - snap else prevCharOrCrlf(doc, s);
            } else {
                s = prevCharOrCrlf(doc, s);
            }
        }
        starts[idx] = s;
        ends[idx] = e;
    }

    // Clamp adjacent pair deletions so multi-cursor ranges never overlap.
    for (0..count - 1) |idx| {
        if (ends[idx] > starts[idx + 1]) ends[idx] = starts[idx + 1];
    }
    try commitDeletes(doc, gpa, starts, ends, timestamp_ms);
}

fn prevCharOrCrlf(doc: *const Document, s: usize) usize {
    var prev = cursor.prevCharOffset(&doc.table, s);
    if (prev > 0 and doc.table.byteAt(prev) == '\n' and doc.table.byteAt(prev - 1) == '\r') {
        prev -= 1;
    }
    return prev;
}

pub fn deleteForward(doc: *Document, gpa: std.mem.Allocator, word: bool, timestamp_ms: i64) !void {
    const count = doc.cursors.items.items.len;
    if (count == 0) return;

    var local_starts: [inline_cursor_cap]usize = undefined;
    var local_ends: [inline_cursor_cap]usize = undefined;
    const starts = if (count <= inline_cursor_cap) local_starts[0..count] else try gpa.alloc(usize, count);
    defer if (count > inline_cursor_cap) gpa.free(starts);
    const ends = if (count <= inline_cursor_cap) local_ends[0..count] else try gpa.alloc(usize, count);
    defer if (count > inline_cursor_cap) gpa.free(ends);

    const total = doc.table.totalBytes();
    for (doc.cursors.items.items, 0..) |sel, idx| {
        const s = sel.start();
        var e = sel.end();
        if (s == e and e < total) {
            e = if (word) cursor.nextWordOffset(&doc.table, e) else blk: {
                if (doc.table.byteAt(e) == '\r' and e + 1 < total and doc.table.byteAt(e + 1) == '\n') {
                    break :blk e + 2;
                }
                break :blk cursor.nextCharOffset(&doc.table, e);
            };
        }
        starts[idx] = s;
        ends[idx] = e;
    }

    for (0..count - 1) |idx| {
        if (ends[idx] > starts[idx + 1]) ends[idx] = starts[idx + 1];
    }
    try commitDeletes(doc, gpa, starts, ends, timestamp_ms);
}

pub fn copyText(doc: *const Document, gpa: std.mem.Allocator) ![]u8 {
    const sels = doc.cursors.items.items;
    const prim = doc.cursors.primarySelection();
    if (sels.len == 1 and prim.isEmpty()) {
        const lc = doc.table.offsetToLineCol(prim.head);
        const range = doc.table.lineRange(lc.line);
        return doc.table.copyRangeAlloc(gpa, range.start, range.end_with_eol);
    }

    const eol = doc.table.line_ending.bytes();
    var total: usize = if (sels.len > 1) (sels.len - 1) * eol.len else 0;
    for (sels) |sel| total += sel.end() - sel.start();

    const out = try gpa.alloc(u8, total);
    var pos: usize = 0;
    for (sels, 0..) |sel, idx| {
        if (idx > 0) {
            @memcpy(out[pos..][0..eol.len], eol);
            pos += eol.len;
        }
        const len = sel.end() - sel.start();
        if (len > 0) {
            _ = doc.table.copyRange(sel.start(), sel.end(), out[pos..][0..len]);
            pos += len;
        }
    }
    return out;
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
