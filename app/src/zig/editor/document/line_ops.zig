const std = @import("std");
const pt = @import("../piece_table.zig");
const cursor = @import("../cursor.zig");
const visual_col = @import("../visual_col.zig");
const doc_mod = @import("../document.zig");
const text_edit = @import("text_edit.zig");

const Document = doc_mod.Document;
const LineEnding = pt.LineEnding;
const Selection = cursor.Selection;
const TextEdit = text_edit.TextEdit;
const TextEditMap = text_edit.TextEditMap;

pub const IndentAction = enum { tab, indent, outdent };
pub const LineSpan = struct { first: usize, last: usize };
pub const LineGroup = struct { lines: LineSpan, next: usize };

pub fn selectedLines(doc: *const Document, sel: Selection) LineSpan {
    const first = doc.table.offsetToLineCol(sel.start()).line;
    const end = doc.table.offsetToLineCol(sel.end());
    // A selection ending in column 1 reaches the preceding line, not this one.
    return .{ .first = first, .last = if (end.line > first and end.col == 0) end.line - 1 else end.line };
}

pub fn lineGroup(doc: *const Document, start: usize) LineGroup {
    const sels = doc.cursors.items.items;
    var lines = selectedLines(doc, sels[start]);
    var i = start + 1;
    while (i < sels.len) : (i += 1) {
        const next = selectedLines(doc, sels[i]);
        if (next.first > lines.last) break;
        lines.last = @max(lines.last, next.last);
    }
    return .{ .lines = lines, .next = i };
}

pub fn leadingWhitespace(doc: *const Document, line: pt.LineRange, tab_size: usize, indent_byte: u8) struct { end: usize, columns: usize, matching_prefix: usize } {
    var p = line.start;
    var columns: usize = 0;
    var prefix: usize = 0;
    while (p < line.end) : (p += 1) {
        const byte = doc.table.byteAt(p).?;
        if (!isIndentByte(byte)) break;
        if (byte == indent_byte and prefix == p - line.start) prefix += 1;
        columns = nextIndentColumn(columns, byte, tab_size);
    }
    return .{ .end = p, .columns = columns, .matching_prefix = prefix };
}

pub fn indentAtColumn(doc: *const Document, start: usize, end: usize, tab_size: usize, column: usize) usize {
    var p = start;
    var current: usize = 0;
    while (p < end and current < column) : (p += 1) {
        current = nextIndentColumn(current, doc.table.byteAt(p).?, tab_size);
        if (current > column) break;
    }
    return p;
}

pub fn isIndentByte(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

pub fn nextIndentColumn(column: usize, byte: u8, tab_size: usize) usize {
    return column + if (byte == '\t') tab_size - column % tab_size else 1;
}

fn tabIndentsLines(sel: Selection, line: pt.LineRange) bool {
    return !sel.isEmpty() and (sel.end() > line.end or (sel.start() == line.start and sel.end() == line.end));
}

fn visibleColumn(doc: *const Document, gpa: std.mem.Allocator, start: usize, end: usize) !usize {
    if (doc.table.contiguousSlice(start, end)) |bytes| return visual_col.visualColAtByte(bytes, bytes.len, doc.tab_size);
    var local: [512]u8 = undefined;
    const len = end - start;
    const bytes = if (len <= local.len) local[0..len] else try gpa.alloc(u8, len);
    defer if (len > local.len) gpa.free(bytes);
    _ = doc.table.copyRange(start, end, bytes);
    return visual_col.visualColAtByte(bytes, len, doc.tab_size);
}

pub fn editIndentation(doc: *Document, gpa: std.mem.Allocator, timestamp_ms: i64, action: IndentAction) !void {
    var edits: std.ArrayList(TextEdit) = .empty;
    defer edits.deinit(gpa);
    const tab_size: usize = @max(doc.tab_size, 1);
    const indent_byte: u8 = if (doc.insert_spaces) ' ' else '\t';
    const indent_buffer: [256]u8 = @splat(indent_byte);
    defer for (edits.items) |edit| {
        if (edit.text.len > indent_buffer.len) gpa.free(edit.text);
    };

    var next_line: usize = 0;
    var needs_sort = false;
    for (doc.cursors.items.items) |sel| {
        const line = doc.table.offsetToLineCol(sel.start()).line;
        const range = doc.table.lineRange(line);
        if (action == .tab and !tabIndentsLines(sel, range)) {
            const count = if (doc.insert_spaces)
                tab_size - (try visibleColumn(doc, gpa, range.start, sel.start()) % tab_size)
            else
                1;
            if (edits.getLastOrNull()) |last| needs_sort = needs_sort or last.end > sel.start();
            try edits.append(gpa, .{ .start = sel.start(), .end = sel.end(), .text = indent_buffer[0..count] });
            continue;
        }

        const lines = selectedLines(doc, sel);
        for (@max(lines.first, next_line)..lines.last + 1) |line_idx| {
            const lr = doc.table.lineRange(line_idx);
            if (lr.start == lr.end and (action == .outdent or lines.first != lines.last)) continue;
            const leading = leadingWhitespace(doc, lr, tab_size, indent_byte);
            if (action == .outdent and leading.end == lr.start) continue;
            const stops = if (action == .outdent)
                (leading.columns - 1) / tab_size
            else
                leading.columns / tab_size + 1;
            const target_len = stops * (if (doc.insert_spaces) tab_size else 1);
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
        std.mem.sort(TextEdit, edits.items, {}, text_edit.textEditLessThan);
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
    const count = doc.cursors.items.items.len;
    const after = if (count <= local.len) local[0..count] else try gpa.alloc(Selection, count);
    defer if (count > local.len) gpa.free(after);
    var mapper: TextEditMap = .{ .edits = edits.items };
    for (doc.cursors.items.items, after) |sel, *mapped| {
        const range = doc.table.lineRange(doc.table.offsetToLineCol(sel.start()).line);
        if (action == .tab and !tabIndentsLines(sel, range)) {
            mapped.* = Selection.caret(mapper.offset(sel.end(), .after));
        } else if (sel.isEmpty()) {
            if (leadingWhitespace(doc, range, tab_size, indent_byte).end == range.end) {
                var line_mapper = mapper;
                mapped.* = Selection.caret(line_mapper.offset(range.end, .after));
            } else {
                mapped.* = Selection.caret(mapper.offset(sel.head, .after));
            }
        } else {
            mapped.* = mapper.selection(sel, .before, text_edit.lineEndAffinity(doc, sel));
        }
    }
    try text_edit.commitMappedTextEdits(doc, gpa, edits.items, after, timestamp_ms);
}

pub fn deleteLines(doc: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
    const prim = doc.cursors.primarySelection();
    const start_line = doc.table.offsetToLineCol(prim.start()).line;
    const end_line = doc.table.offsetToLineCol(prim.end()).line;
    var del_start = doc.table.lineRange(start_line).start;
    const del_end = doc.table.lineRange(end_line).end_with_eol;
    if (del_start == del_end and del_start > 0) {
        del_start = doc.table.lineRange(start_line - 1).end;
    }
    if (del_start >= del_end) return;

    const next_pos = @min(del_start, doc.table.totalBytes() - (del_end - del_start));
    try text_edit.commitTextEdits(doc, gpa, &.{.{ .start = del_start, .end = del_end, .text = "" }}, 0, &.{Selection.caret(next_pos)}, 0, .other, timestamp_ms);
}

pub fn copyLines(doc: *Document, gpa: std.mem.Allocator, timestamp_ms: i64, down: bool) !void {
    const sels = doc.cursors.items.items;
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
    var i: usize = 0;
    while (i < sels.len) {
        const group = lineGroup(doc, i);
        const first = doc.table.lineRange(group.lines.first);
        const last = doc.table.lineRange(group.lines.last);
        const len = last.end - first.start;
        const eol_len = if (last.end_with_eol > last.end)
            last.end_with_eol - last.end
        else
            doc.lineEnding().bytes().len;
        const text = try gpa.alloc(u8, len + eol_len);
        errdefer gpa.free(text);
        const source_dst = if (down) text[0..len] else text[eol_len..];
        const eol_dst = if (down) text[len..] else text[0..eol_len];
        _ = doc.table.copyRange(first.start, last.end, source_dst);
        if (last.end_with_eol > last.end) {
            _ = doc.table.copyRange(last.end, last.end_with_eol, eol_dst);
        } else {
            @memcpy(eol_dst, doc.lineEnding().bytes());
        }
        const at = if (down) first.start else last.end;
        try edits.append(gpa, .{ .start = at, .end = at, .text = text });

        const shift = inserted_bytes + if (down) text.len else 0;
        for (sels[i..group.next], after[i..group.next]) |sel, *mapped| {
            mapped.* = .{ .anchor = sel.anchor + shift, .head = sel.head + shift };
        }
        inserted_bytes += text.len;
        i = group.next;
    }
    try text_edit.commitTextEdits(doc, gpa, edits.items, inserted_bytes, after, doc.cursors.primary, .other, timestamp_ms);
}

pub fn insertLineBelow(doc: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
    const prim = doc.cursors.primarySelection();
    const lc = doc.table.offsetToLineCol(prim.head);
    const r = doc.table.lineRange(lc.line);
    try doc.cursors.setSingle(gpa, Selection.caret(r.end));
    try doc.insertNewline(gpa, timestamp_ms);
}

pub fn insertLineAbove(doc: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
    const prim = doc.cursors.primarySelection();
    const r = doc.table.lineRange(doc.table.offsetToLineCol(prim.head).line);
    const eol = doc.lineEnding().bytes();

    var indent_end = r.start;
    while (indent_end < r.end) {
        const b = doc.table.byteAt(indent_end) orelse break;
        if (b != ' ' and b != '\t') break;
        indent_end += 1;
    }
    const indent_len = indent_end - r.start;
    const total = indent_len + eol.len;
    var local: [256]u8 = undefined;
    const ins = if (total <= local.len) local[0..total] else try gpa.alloc(u8, total);
    defer if (total > local.len) gpa.free(ins);
    if (indent_len > 0) _ = doc.table.copyRange(r.start, indent_end, ins[0..indent_len]);
    @memcpy(ins[indent_len..], eol);

    try text_edit.commitTextEdits(doc, gpa, &.{.{ .start = r.start, .end = r.start, .text = ins }}, ins.len, &.{Selection.caret(r.start + indent_len)}, 0, .other, timestamp_ms);
}

pub fn moveLines(doc: *Document, gpa: std.mem.Allocator, timestamp_ms: i64, down: bool) !void {
    const prim = doc.cursors.primarySelection();
    const start_line = doc.table.offsetToLineCol(prim.start()).line;
    const end_line = doc.table.offsetToLineCol(prim.end()).line;
    if (!down and start_line == 0) return;
    if (down and end_line + 1 >= doc.table.lineCount()) return;

    const cur_start = doc.table.lineRange(start_line);
    const cur_end = doc.table.lineRange(end_line);
    const eol = doc.lineEnding().bytes();

    const first_start: usize, const first_end: usize, const second_start: usize, const second_end: usize = if (down)
        .{ cur_start.start, cur_end.end, doc.table.lineRange(end_line + 1).start, doc.table.lineRange(end_line + 1).end }
    else blk: {
        const prev = doc.table.lineRange(start_line - 1);
        break :blk .{ prev.start, prev.end, cur_start.start, cur_end.end };
    };
    const first_len = first_end - first_start;
    const second_len = second_end - second_start;

    const combined = try gpa.alloc(u8, second_len + eol.len + first_len);
    defer gpa.free(combined);
    _ = doc.table.copyRange(second_start, second_end, combined[0..second_len]);
    @memcpy(combined[second_len..][0..eol.len], eol);
    _ = doc.table.copyRange(first_start, first_end, combined[second_len + eol.len ..]);

    const after_sel: Selection = if (down) .{
        .anchor = prim.anchor + second_len + eol.len,
        .head = prim.head + second_len + eol.len,
    } else .{
        .anchor = prim.anchor - (second_start - first_start),
        .head = prim.head - (second_start - first_start),
    };
    try text_edit.commitTextEdits(doc, gpa, &.{.{ .start = first_start, .end = second_end, .text = combined }}, combined.len, &.{after_sel}, 0, .other, timestamp_ms);
}

pub fn trimTrailingWhitespace(doc: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
    var edits: std.ArrayList(TextEdit) = .empty;
    defer edits.deinit(gpa);
    for (0..doc.table.lineCount()) |line| {
        const range = doc.table.lineRange(line);
        var start = range.end;
        while (start > range.start and isIndentByte(doc.table.byteAt(start - 1).?)) start -= 1;
        if (start < range.end) try edits.append(gpa, .{ .start = start, .end = range.end, .text = "" });
    }
    try text_edit.applyTrackedTextEdits(doc, gpa, edits.items, timestamp_ms);
}

pub fn convertLineEndings(doc: *Document, gpa: std.mem.Allocator, target: LineEnding, timestamp_ms: i64) !void {
    doc.table.line_ending = target;
    const raw = try doc.exportBytes(gpa);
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
    const orig_head = doc.cursors.primarySelection().head;
    var new_head: usize = 0;
    var head_set = false;
    var i: usize = 0;
    const eol = target.bytes();
    while (i < raw.len) {
        const hit = std.mem.indexOfAnyPos(u8, raw, i, "\r\n") orelse {
            if (!head_set and orig_head >= i and orig_head < raw.len) {
                new_head = out.items.len + (orig_head - i);
                head_set = true;
            }
            try out.appendSlice(gpa, raw[i..]);
            break;
        };
        if (!head_set and orig_head >= i and orig_head < hit) {
            new_head = out.items.len + (orig_head - i);
            head_set = true;
        }
        if (hit > i) try out.appendSlice(gpa, raw[i..hit]);
        if (raw[hit] == '\r' and hit + 1 < raw.len and raw[hit + 1] == '\n') {
            if (!head_set and (orig_head == hit or orig_head == hit + 1)) {
                new_head = out.items.len;
                head_set = true;
            }
            try out.appendSlice(gpa, eol);
            i = hit + 2;
        } else if (raw[hit] == '\n') {
            if (!head_set and orig_head == hit) {
                new_head = out.items.len;
                head_set = true;
            }
            try out.appendSlice(gpa, eol);
            i = hit + 1;
        } else {
            if (!head_set and orig_head == hit) {
                new_head = out.items.len;
                head_set = true;
            }
            try out.append(gpa, raw[hit]);
            i = hit + 1;
        }
    }
    if (!head_set or orig_head >= raw.len) new_head = out.items.len;

    const edits = [_]TextEdit{.{ .start = 0, .end = raw.len, .text = out.items }};
    try text_edit.applyTextEditsWithSelection(doc, gpa, &edits, 0, .{ .anchor = new_head, .head = new_head }, timestamp_ms);
}

pub fn replaceCurrent(doc: *Document, gpa: std.mem.Allocator, replacement: []const u8, timestamp_ms: i64) !bool {
    const active_idx = doc.search.active_match orelse return false;
    if (active_idx >= doc.search.matches.items.len) return false;
    const m = doc.search.matches.items[active_idx];
    try doc.cursors.setSingle(gpa, .{ .anchor = m.start, .head = m.end });
    try doc.insertText(gpa, replacement, timestamp_ms);
    try doc.search.findAll(gpa, &doc.table, m.start + replacement.len);
    return true;
}

pub fn replaceAll(doc: *Document, gpa: std.mem.Allocator, replacement: []const u8, timestamp_ms: i64) !usize {
    const matches = doc.search.matches.items;
    if (matches.len == 0) return 0;

    const edits = try gpa.alloc(TextEdit, matches.len);
    defer gpa.free(edits);
    for (matches, edits) |m, *ed| {
        ed.* = .{ .start = m.start, .end = m.end, .text = replacement };
    }
    try text_edit.commitTextEdits(doc, gpa, edits, matches.len * replacement.len, doc.cursors.items.items, doc.cursors.primary, .other, timestamp_ms);
    try doc.search.findAll(gpa, &doc.table, doc.cursors.primarySelection().head);
    return matches.len;
}
