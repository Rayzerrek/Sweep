const std = @import("std");
const pt = @import("piece_table.zig");
const cursor = @import("cursor.zig");
const syntax = @import("syntax.zig");
const context = @import("auto_edit/context.zig");
const indent = @import("auto_edit/indent.zig");

const PieceTable = pt.PieceTable;
const Language = syntax.Language;
const LexState = syntax.LexState;

pub const max_scan_line_bytes = indent.max_scan_line_bytes;
pub const LineContext = context.LineContext;
pub const NewlinePlan = indent.NewlinePlan;
pub const ElectricOutdentPlan = indent.ElectricOutdentPlan;
pub const scanContextBefore = context.scanContextBefore;
pub const computeNewlinePlan = indent.computeNewlinePlan;
pub const computeElectricOutdent = indent.computeElectricOutdent;

pub const AutoCloseAction = union(enum) {
    none,
    pair: u8,
    triple_quote: u8,
};

pub fn surroundCloseFor(ch: u8) ?u8 {
    return switch (ch) {
        '(' => ')',
        '[' => ']',
        '{' => '}',
        '"' => '"',
        '\'' => '\'',
        '`' => '`',
        else => null,
    };
}

pub fn isClosingChar(ch: u8) bool {
    return switch (ch) {
        ')', ']', '}', '"', '\'', '`' => true,
        else => false,
    };
}

pub fn shouldSkipClosing(
    table: *const PieceTable,
    lang: Language,
    start_state: LexState,
    offset: usize,
    ch: u8,
) bool {
    if (!isClosingChar(ch)) return false;
    if (table.byteAt(offset) != ch) return false;

    const lc = table.offsetToLineCol(offset);
    const lr = table.lineRange(lc.line);
    const line_len = lr.end - lr.start;
    if (line_len > max_scan_line_bytes or offset < lr.start or offset > lr.end) return false;

    var buf: [max_scan_line_bytes]u8 = undefined;
    _ = table.copyRange(lr.start, lr.end, buf[0..line_len]);
    const line = buf[0..line_len];
    const col = offset - lr.start;

    const ctx = scanContextBefore(lang, start_state, line[0..col]);
    if (ctx.escaped) return false;

    if (ch == '"' or ch == '\'' or ch == '`') {
        return ctx.in_string and !ctx.is_triple_quote and ctx.string_quote == ch;
    }

    if (ctx.in_comment) return false;
    if (ctx.in_string) {
        // Allow skipping auto-inserted `}` inside `{|}` in format strings
        return ch == '}' and col > 0 and line[col - 1] == '{';
    }

    const open_ch: u8 = switch (ch) {
        ')' => '(',
        ']' => '[',
        '}' => '{',
        else => return false,
    };

    var open_count: usize = 0;
    var close_count: usize = 0;
    countLineBrackets(lang, start_state, line, open_ch, ch, &open_count, &close_count);
    return open_count <= close_count;
}

fn countLineBrackets(
    lang: Language,
    start_state: LexState,
    line: []const u8,
    open_ch: u8,
    close_ch: u8,
    out_open: *usize,
    out_close: *usize,
) void {
    var open_c: usize = 0;
    var close_c: usize = 0;
    var in_str: u8 = switch (start_state) {
        .ts_template, .go_raw_string => '`',
        .rust_raw_0, .rust_raw_1 => '"',
        else => 0,
    };
    var in_block = (start_state == .block_comment);
    var ts_depth: u8 = switch (start_state) {
        .ts_template_expr_1 => 1,
        .ts_template_expr_2 => 2,
        else => 0,
    };

    var i: usize = 0;
    while (i < line.len) {
        const c = line[i];
        if (in_block) {
            if (c == '*' and i + 1 < line.len and line[i + 1] == '/') {
                in_block = false;
                i += 2;
                continue;
            }
            i += 1;
            continue;
        }
        if (in_str != 0 and ts_depth == 0) {
            if (c == '\\' and i + 1 < line.len) {
                i += 2;
                continue;
            }
            if (lang == .ts_js and in_str == '`' and c == '$' and i + 1 < line.len and line[i + 1] == '{') {
                ts_depth = 1;
                if (open_ch == '{') open_c += 1;
                i += 2;
                continue;
            }
            if (c == in_str) in_str = 0;
            i += 1;
            continue;
        }
        if (ts_depth > 0) {
            if (c == '{') ts_depth += 1 else if (c == '}') ts_depth -= 1;
        }
        if (context.hasSlashLineComment(lang) and c == '/' and i + 1 < line.len and line[i + 1] == '/') break;
        if ((lang == .python or lang == .shell) and c == '#') break;
        if (context.hasSlashBlockComment(lang) and c == '/' and i + 1 < line.len and line[i + 1] == '*') {
            in_block = true;
            i += 2;
            continue;
        }
        if (c == '"' or c == '\'' or ((lang == .ts_js or lang == .go) and c == '`')) {
            in_str = c;
            i += 1;
            continue;
        }
        if (c == open_ch) open_c += 1 else if (c == close_ch) close_c += 1;
        i += 1;
    }
    out_open.* = open_c;
    out_close.* = close_c;
}

pub fn classifyAutoClose(
    table: *const PieceTable,
    lang: Language,
    start_state: LexState,
    offset: usize,
    ch: u8,
) AutoCloseAction {
    const close_ch = surroundCloseFor(ch) orelse return .none;
    if (ch == ')' or ch == ']' or ch == '}') return .none;

    const lc = table.offsetToLineCol(offset);
    const lr = table.lineRange(lc.line);
    const col = offset - lr.start;
    if (col > max_scan_line_bytes) return .none;

    var buf: [max_scan_line_bytes]u8 = undefined;
    if (col > 0) {
        _ = table.copyRange(lr.start, offset, buf[0..col]);
    }
    const before = buf[0..col];
    const next_byte = table.byteAt(offset);

    const is_quote = (ch == '"' or ch == '\'' or ch == '`');

    // Python / Java triple-quote completion: typing 3rd quote after 2 quotes
    if ((lang == .python and (ch == '"' or ch == '\'')) or (lang == .java and ch == '"')) {
        if (col >= 2 and before[col - 1] == ch and before[col - 2] == ch) {
            if (col == 2 or before[col - 3] != ch) {
                const ctx_before_pair = scanContextBefore(lang, start_state, before[0 .. col - 2]);
                if (!ctx_before_pair.in_comment and !ctx_before_pair.in_string and !ctx_before_pair.escaped) {
                    if (isQuoteNextAllowed(next_byte)) {
                        return .{ .triple_quote = ch };
                    }
                }
            }
        }
    }

    if (is_quote) {
        if (!isQuoteNextAllowed(next_byte)) return .none;
    } else {
        if (!isBracketNextAllowed(next_byte)) return .none;
    }

    const ctx = scanContextBefore(lang, start_state, before);
    if (ctx.escaped or ctx.in_comment) return .none;

    if (ctx.in_string) {
        if (ch == '{' and ctx.string_allows_brace_pair) {
            if (col > 0 and before[col - 1] == '{' and next_byte == '}') return .none;
            return .{ .pair = '}' };
        }
        if (ch == '(' and lang == .shell and ctx.string_quote == '"' and col > 0 and before[col - 1] == '$') {
            return .{ .pair = ')' };
        }
        return .none;
    }

    if (is_quote) {
        // Markdown code fence ``` guard
        if (ch == '`' and col >= 2 and before[col - 1] == '`' and before[col - 2] == '`') {
            return .none;
        }
        // Rust lifetime guard
        if (lang == .rust and ch == '\'' and col > 0 and
            (before[col - 1] == '&' or before[col - 1] == '<'))
        {
            return .none;
        }
        // Word-before-quote guard (e.g. don't, foo"bar), allowing valid string prefixes (f", r', L", etc.)
        if (col > 0 and cursor.isWordByte(before[col - 1])) {
            if ((ch != '"' and ch != '\'') or !isValidStringPrefix(lang, before)) {
                return .none;
            }
        }
    }

    return .{ .pair = close_ch };
}

fn isBracketNextAllowed(next_byte: ?u8) bool {
    const nb = next_byte orelse return true;
    return std.mem.indexOfScalar(u8, " \t\r\n)]},;:>\"'`", nb) != null;
}

fn isQuoteNextAllowed(next_byte: ?u8) bool {
    const nb = next_byte orelse return true;
    return std.mem.indexOfScalar(u8, " \t\r\n)]},;:>", nb) != null;
}

fn isValidStringPrefix(lang: Language, before: []const u8) bool {
    if (before.len == 0) return false;
    var start = before.len;
    while (start > 0 and cursor.isWordByte(before[start - 1])) : (start -= 1) {}
    const word = before[start..];
    return switch (lang) {
        .python => blk: {
            if (word.len == 0 or word.len > 2) break :blk false;
            var low: [2]u8 = undefined;
            for (word, 0..) |c, idx| low[idx] = std.ascii.toLower(c);
            const s = low[0..word.len];
            break :blk std.mem.eql(u8, s, "f") or std.mem.eql(u8, s, "r") or std.mem.eql(u8, s, "b") or
                std.mem.eql(u8, s, "u") or std.mem.eql(u8, s, "fr") or std.mem.eql(u8, s, "rf") or
                std.mem.eql(u8, s, "br") or std.mem.eql(u8, s, "rb");
        },
        .rust => std.mem.eql(u8, word, "r") or std.mem.eql(u8, word, "b") or std.mem.eql(u8, word, "c") or std.mem.eql(u8, word, "br") or std.mem.eql(u8, word, "cr"),
        .c_cpp, .hlsl => std.mem.eql(u8, word, "L") or std.mem.eql(u8, word, "u") or std.mem.eql(u8, word, "U") or std.mem.eql(u8, word, "u8") or std.mem.eql(u8, word, "R"),
        else => false,
    };
}

pub fn isDeletableEmptyPair(table: *const PieceTable, offset: usize) bool {
    if (offset == 0 or offset >= table.totalBytes()) return false;
    const prev = table.byteAt(offset - 1) orelse return false;
    const next = table.byteAt(offset) orelse return false;
    const matched = switch (prev) {
        '(' => next == ')',
        '[' => next == ']',
        '{' => next == '}',
        '"' => next == '"',
        '\'' => next == '\'',
        '`' => next == '`',
        else => false,
    };
    if (!matched) return false;

    // Do not pair-delete an escaped opener like `\"|`
    var bs: usize = 0;
    var p = offset - 1;
    while (p > 0) {
        const b = table.byteAt(p - 1) orelse break;
        if (b != '\\') break;
        bs += 1;
        p -= 1;
    }
    return (bs % 2) == 0;
}

pub fn leadingSpaceBackspaceLen(table: *const PieceTable, offset: usize, tab_size: u8) ?usize {
    const lc = table.offsetToLineCol(offset);
    if (lc.col == 0) return null;
    const lr = table.lineRange(lc.line);
    if (offset <= lr.start or offset > lr.end) return null;
    const col = offset - lr.start;
    if (col > max_scan_line_bytes) return null;

    var i: usize = lr.start;
    while (i < offset) : (i += 1) {
        if (table.byteAt(i) != ' ') return null;
    }
    const ts: usize = @max(tab_size, 1);
    const snap = ((col - 1) % ts) + 1;
    return if (snap > 1) snap else null;
}

test "auto_edit lexical context, closing skips, string interpolation braces, and guards" {
    const gpa = std.testing.allocator;

    {
        const ctx_code = scanContextBefore(.python, .normal, "print(");
        try std.testing.expect(!ctx_code.in_string and !ctx_code.in_comment);

        const ctx_comment = scanContextBefore(.zig, .normal, "const x = 1; // (");
        try std.testing.expect(ctx_comment.in_comment);

        const ctx_str = scanContextBefore(.python, .normal, "s = \"hello ");
        try std.testing.expect(ctx_str.in_string and ctx_str.string_quote == '"');

        const ctx_f_expr = scanContextBefore(.python, .normal, "s = f\"hello {user.");
        try std.testing.expect(!ctx_f_expr.in_string);

        const ctx_ts_expr = scanContextBefore(.ts_js, .normal, "const s = `hi ${foo(");
        try std.testing.expect(!ctx_ts_expr.in_string);
    }

    {
        var t_py = try PieceTable.initFromBytes(gpa, "s = f\nf\"\"\ndon");
        defer t_py.deinit(gpa);
        try std.testing.expectEqual(AutoCloseAction{ .pair = '"' }, classifyAutoClose(&t_py, .python, .normal, 5, '"'));
        try std.testing.expectEqual(AutoCloseAction{ .triple_quote = '"' }, classifyAutoClose(&t_py, .python, .normal, 9, '"'));
        try std.testing.expectEqual(AutoCloseAction.none, classifyAutoClose(&t_py, .python, .normal, t_py.totalBytes(), '\''));

        var t_rs = try PieceTable.initFromBytes(gpa, "fn f(x: &");
        defer t_rs.deinit(gpa);
        try std.testing.expectEqual(AutoCloseAction.none, classifyAutoClose(&t_rs, .rust, .normal, t_rs.totalBytes(), '\''));
    }

    {
        var t = try PieceTable.initFromBytes(gpa, "foo(\"bar\")");
        defer t.deinit(gpa);
        try std.testing.expect(shouldSkipClosing(&t, .ts_js, .normal, 8, '"'));
        try std.testing.expect(!shouldSkipClosing(&t, .ts_js, .normal, 4, '"'));
        try std.testing.expect(shouldSkipClosing(&t, .ts_js, .normal, 9, ')'));

        var t_unbal = try PieceTable.initFromBytes(gpa, "foo((x)");
        defer t_unbal.deinit(gpa);
        try std.testing.expect(!shouldSkipClosing(&t_unbal, .ts_js, .normal, 6, ')'));
    }
}

test "auto_edit smart newline and electric outdent plans" {
    const gpa = std.testing.allocator;

    {
        var t = try PieceTable.initFromBytes(gpa, "fn foo() void {\r\n  if (ok) {}\r\n}");
        defer t.deinit(gpa);
        const caret = std.mem.indexOf(u8, t.original, "{}").? + 1;
        const plan = computeNewlinePlan(&t, .zig, .normal, caret, caret, 2, true);
        try std.testing.expectEqualStrings("\r\n    \r\n  ", plan.text());
        try std.testing.expectEqual(@as(usize, 6), plan.caret_rel);
    }

    {
        var t = try PieceTable.initFromBytes(gpa, "def f():\n    return x");
        defer t.deinit(gpa);
        const colon_end = std.mem.indexOf(u8, t.original, ":").? + 1;
        const p1 = computeNewlinePlan(&t, .python, .normal, colon_end, colon_end, 4, true);
        try std.testing.expectEqualStrings("\n    ", p1.text());

        const p2 = computeNewlinePlan(&t, .python, .normal, t.totalBytes(), t.totalBytes(), 4, true);
        try std.testing.expectEqualStrings("\n", p2.text());
    }

    {
        var t = try PieceTable.initFromBytes(gpa, "fn f() {\n    ");
        defer t.deinit(gpa);
        const plan = computeElectricOutdent(&t, .zig, .normal, t.totalBytes(), '}', 4).?;
        try std.testing.expectEqual(@as(usize, 9), plan.edit_start);
        try std.testing.expectEqual(@as(usize, 13), plan.edit_end);
        try std.testing.expectEqualStrings("}", plan.text());
    }
}
