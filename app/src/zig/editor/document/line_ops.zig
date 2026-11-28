const std = @import("std");
const pt = @import("../piece_table.zig");
const cursor = @import("../cursor.zig");
const history = @import("../history.zig");
const visual_col = @import("../visual_col.zig");
const doc_mod = @import("../document.zig");
const text_edit = @import("text_edit.zig");

const Document = doc_mod.Document;
const LineEnding = pt.LineEnding;
const Selection = cursor.Selection;
const EditOp = history.EditOp;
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
        const prev = doc.table.lineRange(start_line - 1);
        del_start = prev.end;
    }
    if (del_start >= del_end) return;

    const before_cursors = try doc.cursors.cloneSlice(gpa);
    defer gpa.free(before_cursors);
    const del = try doc.table.copyRangeAlloc(gpa, del_start, del_end);
    errdefer gpa.free(del);
    try doc.table.delete(gpa, del_start, del_end - del_start);

    const next_pos = @min(del_start, doc.table.totalBytes());
    try doc.cursors.setSingle(gpa, Selection.caret(next_pos));
    const after_cursors = try doc.cursors.cloneSlice(gpa);
    defer gpa.free(after_cursors);

    try doc.history.record(gpa, &.{.{
        .offset = del_start,
        .deleted = del,
        .inserted = &.{},
    }}, before_cursors, 0, after_cursors, 0, .other, timestamp_ms, start_line);
    doc.invalidateFromOffset(next_pos);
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
    var inserted_lines: usize = 0;
    var i: usize = 0;
    while (i < sels.len) {
        const group = lineGroup(doc, i);
        const first = doc.table.lineRange(group.lines.first);
        const last = doc.table.lineRange(group.lines.last);
        const len = last.end - first.start;
        const eol_len = if (last.end_with_eol > last.end)
            last.end_with_eol - last.end
        else
            doc.table.line_ending.bytes().len;
        const text = try gpa.alloc(u8, len + eol_len);
        errdefer gpa.free(text);
        const source_dst = if (down) text[0..len] else text[eol_len..];
        const eol_dst = if (down) text[len..] else text[0..eol_len];
        _ = doc.table.copyRange(first.start, last.end, source_dst);
        if (last.end_with_eol > last.end) {
            _ = doc.table.copyRange(last.end, last.end_with_eol, eol_dst);
        } else {
            @memcpy(eol_dst, doc.table.line_ending.bytes());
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
    try text_edit.commitTextEdits(doc, gpa, edits.items, inserted_bytes, inserted_lines, after, doc.cursors.primary, timestamp_ms);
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
    const lc = doc.table.offsetToLineCol(prim.head);
    const r = doc.table.lineRange(lc.line);
    const eol = doc.table.line_ending.bytes();

    var indent_end = r.start;
    while (indent_end < r.end) {
        const b = doc.table.byteAt(indent_end) orelse break;
        if (b != ' ' and b != '\t') break;
        indent_end += 1;
    }
    const indent_len = indent_end - r.start;
    const ins = try gpa.alloc(u8, indent_len + eol.len);
    errdefer gpa.free(ins);
    if (indent_len > 0) {
        _ = doc.table.copyRange(r.start, indent_end, ins[0..indent_len]);
    }
    @memcpy(ins[indent_len..], eol);

    const before_cursors = try doc.cursors.cloneSlice(gpa);
    defer gpa.free(before_cursors);
    try doc.table.insert(gpa, r.start, ins);
    try doc.cursors.setSingle(gpa, Selection.caret(r.start + indent_len));
    const after_cursors = try doc.cursors.cloneSlice(gpa);
    defer gpa.free(after_cursors);

    try doc.history.record(gpa, &.{.{
        .offset = r.start,
        .deleted = &.{},
        .inserted = ins,
    }}, before_cursors, 0, after_cursors, 0, .other, timestamp_ms, lc.line);
    doc.invalidateFromOffset(r.start);
}

pub fn moveLinesUp(doc: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
    const prim = doc.cursors.primarySelection();
    const start_line = doc.table.offsetToLineCol(prim.start()).line;
    const end_line = doc.table.offsetToLineCol(prim.end()).line;
    if (start_line == 0) return;

    const prev_r = doc.table.lineRange(start_line - 1);
    const cur_start = doc.table.lineRange(start_line);
    const cur_end = doc.table.lineRange(end_line);
    const eol = doc.table.line_ending.bytes();

    const prev_text = try doc.table.copyRangeAlloc(gpa, prev_r.start, prev_r.end);
    defer gpa.free(prev_text);
    const cur_text = try doc.table.copyRangeAlloc(gpa, cur_start.start, cur_end.end);
    defer gpa.free(cur_text);

    const total_span = cur_end.end - prev_r.start;
    const combined = try gpa.alloc(u8, cur_text.len + eol.len + prev_text.len);
    errdefer gpa.free(combined);
    @memcpy(combined[0..cur_text.len], cur_text);
    @memcpy(combined[cur_text.len .. cur_text.len + eol.len], eol);
    @memcpy(combined[cur_text.len + eol.len ..], prev_text);

    const before_cursors = try doc.cursors.cloneSlice(gpa);
    defer gpa.free(before_cursors);
    const del = try doc.table.copyRangeAlloc(gpa, prev_r.start, cur_end.end);
    errdefer gpa.free(del);
    try doc.table.delete(gpa, prev_r.start, total_span);
    try doc.table.insert(gpa, prev_r.start, combined);

    const shift = cur_start.start - prev_r.start;
    try doc.cursors.setSingle(gpa, .{
        .anchor = prim.anchor - shift,
        .head = prim.head - shift,
    });
    const after_cursors = try doc.cursors.cloneSlice(gpa);
    defer gpa.free(after_cursors);

    try doc.history.record(gpa, &.{.{
        .offset = prev_r.start,
        .deleted = del,
        .inserted = combined,
    }}, before_cursors, 0, after_cursors, 0, .other, timestamp_ms, start_line - 1);
    doc.invalidateFromOffset(prev_r.start);
}

pub fn moveLinesDown(doc: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !void {
    const prim = doc.cursors.primarySelection();
    const start_line = doc.table.offsetToLineCol(prim.start()).line;
    const end_line = doc.table.offsetToLineCol(prim.end()).line;
    if (end_line + 1 >= doc.table.lineCount()) return;

    const cur_start = doc.table.lineRange(start_line);
    const cur_end = doc.table.lineRange(end_line);
    const next_r = doc.table.lineRange(end_line + 1);
    const eol = doc.table.line_ending.bytes();

    const cur_text = try doc.table.copyRangeAlloc(gpa, cur_start.start, cur_end.end);
    defer gpa.free(cur_text);
    const next_text = try doc.table.copyRangeAlloc(gpa, next_r.start, next_r.end);
    defer gpa.free(next_text);

    const total_span = next_r.end - cur_start.start;
    const combined = try gpa.alloc(u8, next_text.len + eol.len + cur_text.len);
    errdefer gpa.free(combined);
    @memcpy(combined[0..next_text.len], next_text);
    @memcpy(combined[next_text.len .. next_text.len + eol.len], eol);
    @memcpy(combined[next_text.len + eol.len ..], cur_text);

    const before_cursors = try doc.cursors.cloneSlice(gpa);
    defer gpa.free(before_cursors);
    const del = try doc.table.copyRangeAlloc(gpa, cur_start.start, next_r.end);
    errdefer gpa.free(del);
    try doc.table.delete(gpa, cur_start.start, total_span);
    try doc.table.insert(gpa, cur_start.start, combined);

    const shift = next_text.len + eol.len;
    try doc.cursors.setSingle(gpa, .{
        .anchor = prim.anchor + shift,
        .head = prim.head + shift,
    });
    const after_cursors = try doc.cursors.cloneSlice(gpa);
    defer gpa.free(after_cursors);

    try doc.history.record(gpa, &.{.{
        .offset = cur_start.start,
        .deleted = del,
        .inserted = combined,
    }}, before_cursors, 0, after_cursors, 0, .other, timestamp_ms, start_line);
    doc.invalidateFromOffset(cur_start.start);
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
    if (doc.search.matches.items.len == 0) return 0;
    const count = doc.search.matches.items.len;

    const before_cursors = try doc.cursors.cloneSlice(gpa);
    defer gpa.free(before_cursors);
    const before_primary = doc.cursors.primary;

    var ops: std.ArrayList(EditOp) = .empty;
    errdefer {
        for (ops.items) |op| op.deinit(gpa);
        ops.deinit(gpa);
    }

    var i = count;
    while (i > 0) {
        i -= 1;
        const m = doc.search.matches.items[i];
        const del = try doc.table.copyRangeAlloc(gpa, m.start, m.end);
        errdefer gpa.free(del);
        try doc.table.delete(gpa, m.start, m.end - m.start);
        try doc.table.insert(gpa, m.start, replacement);
        const ins = try gpa.dupe(u8, replacement);
        errdefer gpa.free(ins);
        try ops.append(gpa, .{ .offset = m.start, .deleted = del, .inserted = ins });
    }
    std.mem.reverse(EditOp, ops.items);

    const after_cursors = try doc.cursors.cloneSlice(gpa);
    defer gpa.free(after_cursors);
    try doc.history.record(gpa, ops.items, before_cursors, before_primary, after_cursors, doc.cursors.primary, .other, timestamp_ms, 0);
    ops.deinit(gpa);

    doc.syntax_cache.reset();
    try doc.search.findAll(gpa, &doc.table, doc.cursors.primarySelection().head);
    return count;
}
