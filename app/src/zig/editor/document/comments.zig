const std = @import("std");
const cursor = @import("../cursor.zig");
const doc_mod = @import("../document.zig");
const text_edit = @import("text_edit.zig");
const line_ops = @import("line_ops.zig");

const Document = doc_mod.Document;
const Selection = cursor.Selection;
const TextEdit = text_edit.TextEdit;
const TextEditMap = text_edit.TextEditMap;

pub const CommentAction = enum { toggle, add, remove };

const BlockTokens = struct {
    open: []const u8,
    close: []const u8,
    empty: []const u8,

    fn init(comptime open: []const u8, comptime close: []const u8) BlockTokens {
        return .{ .open = open ++ " ", .close = " " ++ close, .empty = open ++ "  " ++ close };
    }
};

const BlockCommentRange = struct {
    open_start: usize,
    open_end: usize,
    close_start: usize,
    close_end: usize,
};

pub fn editLineComments(doc: *Document, gpa: std.mem.Allocator, timestamp_ms: i64, action: CommentAction) !void {
    const prefix = lineCommentPrefix(doc) orelse {
        try editBlockComments(doc, gpa, timestamp_ms, action);
        return;
    };
    var comment: [8]u8 = undefined;
    @memcpy(comment[0..prefix.len], prefix);
    comment[prefix.len] = ' ';
    const insertion = comment[0 .. prefix.len + 1];
    const tab_size: usize = @max(doc.tab_size, 1);
    var edits: std.ArrayList(TextEdit) = .empty;
    defer edits.deinit(gpa);
    var i: usize = 0;
    while (i < doc.cursors.items.items.len) {
        const group = line_ops.lineGroup(doc, i);
        i = group.next;
        var min_indent: usize = std.math.maxInt(usize);
        var min_blank_indent: usize = std.math.maxInt(usize);
        var all_commented = true;
        for (group.lines.first..group.lines.last + 1) |line| {
            const range = doc.table.lineRange(line);
            const leading = line_ops.leadingWhitespace(doc, range, tab_size, ' ');
            if (leading.end == range.end) {
                min_blank_indent = @min(min_blank_indent, leading.columns);
                continue;
            }
            min_indent = @min(min_indent, leading.columns);
            if (action == .toggle and !matchesAt(doc, leading.end, range.end, prefix)) all_commented = false;
        }
        const only_blank = min_indent == std.math.maxInt(usize);
        const remove = action == .remove or (action == .toggle and !only_blank and all_commented);
        if (only_blank and action != .toggle) continue;
        const min_column = if (only_blank) min_blank_indent else min_indent;
        const target_column = min_column - min_column % tab_size;
        for (group.lines.first..group.lines.last + 1) |line| {
            const range = doc.table.lineRange(line);
            const leading = line_ops.leadingWhitespace(doc, range, tab_size, ' ');
            if (!only_blank and leading.end == range.end) continue;
            if (remove) {
                if (!matchesAt(doc, leading.end, range.end, prefix)) continue;
                var end = leading.end + prefix.len;
                if (end < range.end and doc.table.byteAt(end) == ' ') end += 1;
                try edits.append(gpa, .{ .start = leading.end, .end = end, .text = "" });
            } else {
                const at = line_ops.indentAtColumn(doc, range.start, leading.end, tab_size, target_column);
                try edits.append(gpa, .{ .start = at, .end = at, .text = insertion });
            }
        }
    }
    try text_edit.applyTrackedTextEdits(doc, gpa, edits.items, timestamp_ms);
}

pub fn editBlockComments(doc: *Document, gpa: std.mem.Allocator, timestamp_ms: i64, line_action: ?CommentAction) !void {
    const tokens = blockCommentTokens(doc) orelse return;
    var edits: std.ArrayList(TextEdit) = .empty;
    defer edits.deinit(gpa);
    const sels = doc.cursors.items.items;
    var i: usize = 0;
    while (i < sels.len) {
        const target = if (line_action != null) blk: {
            const group = line_ops.lineGroup(doc, i);
            i = group.next;
            const first = doc.table.lineRange(group.lines.first);
            const last = doc.table.lineRange(group.lines.last);
            break :blk Selection{
                .anchor = line_ops.leadingWhitespace(doc, first, @max(doc.tab_size, 1), ' ').end,
                .head = last.end,
            };
        } else blk: {
            defer i += 1;
            break :blk sels[i];
        };
        const action = line_action orelse .toggle;
        if (action != .add) {
            if (findBlockComment(doc, target, tokens)) |block| {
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
    try text_edit.commitMappedTextEdits(doc, gpa, edits.items, after, timestamp_ms);
}

fn findBlockComment(doc: *const Document, sel: Selection, tokens: BlockTokens) ?BlockCommentRange {
    const first = doc.table.lineRange(doc.table.offsetToLineCol(sel.start()).line);
    const last = doc.table.lineRange(doc.table.offsetToLineCol(sel.end()).line);
    const open_len = tokens.open.len - 1;
    const close_len = tokens.close.len - 1;
    const open_token = tokens.open[0..open_len];
    const close_token = tokens.close[1..];
    const open_start = findToken(doc, first.start, @min(first.end, sel.start() + 2 * open_len), open_token, true) orelse return null;
    var open_end = open_start + open_len;
    const search_close = @max(last.start, @max(open_end, sel.end() -| close_len));
    const close_start = findToken(doc, search_close, last.end, close_token, false) orelse return null;
    if (first.start == last.start) {
        if (findToken(doc, open_end, close_start, close_token, false) != null) return null;
    } else {
        if (findToken(doc, open_end, first.end, close_token, false) != null or
            findToken(doc, last.start, close_start, close_token, false) != null) return null;
    }
    if (open_end < close_start and doc.table.byteAt(open_end) == ' ') open_end += 1;
    return .{
        .open_start = open_start,
        .open_end = open_end,
        .close_start = if (close_start > open_end and doc.table.byteAt(close_start - 1) == ' ') close_start - 1 else close_start,
        .close_end = close_start + close_len,
    };
}

fn fileExtension(doc: *const Document) []const u8 {
    const name = doc.display_name;
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return "";
    return name[dot + 1 ..];
}

fn lineCommentPrefix(doc: *const Document) ?[]const u8 {
    const ext = fileExtension(doc);
    if (doc.language == .html_css and (std.ascii.eqlIgnoreCase(ext, "scss") or std.ascii.eqlIgnoreCase(ext, "less"))) return "//";
    if (doc.language == .json) return if (std.ascii.eqlIgnoreCase(ext, "toml")) "#" else "//";
    if (doc.language == .shell and (std.ascii.eqlIgnoreCase(ext, "bat") or std.ascii.eqlIgnoreCase(ext, "cmd"))) return "@REM ";
    return doc.language.lineCommentPrefix();
}

fn blockCommentTokens(doc: *const Document) ?BlockTokens {
    return switch (doc.language) {
        .c_cpp, .rust, .go, .ts_js, .java, .jsonc, .hlsl => BlockTokens.init("/*", "*/"),
        .json => if (std.ascii.eqlIgnoreCase(fileExtension(doc), "toml")) null else BlockTokens.init("/*", "*/"),
        .lua => BlockTokens.init("--[[", "]]"),
        .markdown => BlockTokens.init("<!--", "-->"),
        .html_css => blk: {
            const ext = fileExtension(doc);
            if (std.ascii.eqlIgnoreCase(ext, "css") or std.ascii.eqlIgnoreCase(ext, "scss") or std.ascii.eqlIgnoreCase(ext, "less")) {
                break :blk BlockTokens.init("/*", "*/");
            }
            break :blk BlockTokens.init("<!--", "-->");
        },
        .shell => blk: {
            const ext = fileExtension(doc);
            break :blk if (std.ascii.eqlIgnoreCase(ext, "ps1") or std.ascii.eqlIgnoreCase(ext, "psm1"))
                BlockTokens.init("<#", "#>")
            else
                null;
        },
        .plain, .zig, .python, .svelte => null,
    };
}

fn matchesAt(doc: *const Document, offset: usize, end: usize, token: []const u8) bool {
    if (offset > end or token.len > end - offset) return false;
    for (token, 0..) |byte, i| {
        if (std.ascii.toLower(doc.table.byteAt(offset + i).?) != std.ascii.toLower(byte)) return false;
    }
    return true;
}

fn findToken(doc: *const Document, start: usize, end: usize, token: []const u8, reverse: bool) ?usize {
    if (start >= end or token.len > end - start) return null;
    if (doc.table.contiguousSlice(start, end)) |bytes| {
        const found = if (reverse) std.mem.lastIndexOf(u8, bytes, token) else std.mem.indexOf(u8, bytes, token);
        return if (found) |i| start + i else null;
    }
    var i: usize = 0;
    const last = end - token.len;
    while (i <= last - start) : (i += 1) {
        const at = if (reverse) last - i else start + i;
        if (matchesAt(doc, at, end, token)) return at;
    }
    return null;
}
