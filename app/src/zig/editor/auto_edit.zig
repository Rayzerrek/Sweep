const std = @import("std");
const pt = @import("piece_table.zig");
const cursor = @import("cursor.zig");
const syntax = @import("syntax.zig");
const visual_col = @import("visual_col.zig");

const PieceTable = pt.PieceTable;
const Language = syntax.Language;
const LexState = syntax.LexState;

pub const max_scan_line_bytes = 2048;

pub const LineContext = struct {
    in_comment: bool = false,
    in_string: bool = false,
    string_quote: u8 = 0,
    is_triple_quote: bool = false,
    is_raw_string: bool = false,
    string_allows_brace_pair: bool = false,
    escaped: bool = false,
};

pub const AutoCloseAction = union(enum) {
    none,
    pair: u8,
    triple_quote: u8,
};

pub const NewlinePlan = struct {
    edit_start: usize,
    edit_end: usize,
    buf: [512]u8 = undefined,
    len: usize = 0,
    caret_rel: usize = 0,

    pub fn text(self: *const NewlinePlan) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const ElectricOutdentPlan = struct {
    edit_start: usize,
    edit_end: usize,
    buf: [256]u8 = undefined,
    len: usize = 0,

    pub fn text(self: *const ElectricOutdentPlan) []const u8 {
        return self.buf[0..self.len];
    }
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

pub fn scanContextBefore(lang: Language, start_state: LexState, before: []const u8) LineContext {
    var ctx = LineContext{};
    if (lang == .plain) return ctx;

    var i: usize = 0;
    var in_block_comment = (start_state == .block_comment);
    var in_multiline_str = (start_state == .multiline_string);
    var str_quote: u8 = 0;
    var str_triple = false;
    var str_raw = false;
    var str_interp = false;
    var ts_expr_depth: u8 = 0;
    var py_f_brace_depth: u8 = 0;
    var rust_hashes: usize = 0;

    switch (start_state) {
        .ts_template => {
            str_quote = '`';
            str_interp = true;
        },
        .ts_template_expr_1 => {
            str_quote = '`';
            str_interp = true;
            ts_expr_depth = 1;
        },
        .ts_template_expr_2 => {
            str_quote = '`';
            str_interp = true;
            ts_expr_depth = 2;
        },
        .go_raw_string => {
            str_quote = '`';
            str_raw = true;
        },
        .py_triple_double => {
            str_quote = '"';
            str_triple = true;
        },
        .py_triple_single => {
            str_quote = '\'';
            str_triple = true;
        },
        .py_f_triple_double => {
            str_quote = '"';
            str_triple = true;
            str_interp = true;
        },
        .py_f_triple_single => {
            str_quote = '\'';
            str_triple = true;
            str_interp = true;
        },
        .py_raw_triple_double => {
            str_quote = '"';
            str_triple = true;
            str_raw = true;
        },
        .py_raw_triple_single => {
            str_quote = '\'';
            str_triple = true;
            str_raw = true;
        },
        .py_f_raw_triple_double => {
            str_quote = '"';
            str_triple = true;
            str_raw = true;
            str_interp = true;
        },
        .py_f_raw_triple_single => {
            str_quote = '\'';
            str_triple = true;
            str_raw = true;
            str_interp = true;
        },
        .rust_raw_0 => {
            str_quote = '"';
            str_raw = true;
            rust_hashes = 0;
        },
        .rust_raw_1 => {
            str_quote = '"';
            str_raw = true;
            rust_hashes = 1;
        },
        else => {},
    }

    while (i < before.len) {
        const ch = before[i];

        if (in_block_comment) {
            if (lang == .lua and ch == ']' and i + 1 < before.len and before[i + 1] == ']') {
                in_block_comment = false;
                i += 2;
                continue;
            }
            if (lang == .html_css and ch == '-' and i + 2 < before.len and before[i + 1] == '-' and before[i + 2] == '>') {
                in_block_comment = false;
                i += 3;
                continue;
            }
            if (ch == '*' and i + 1 < before.len and before[i + 1] == '/') {
                in_block_comment = false;
                i += 2;
                continue;
            }
            i += 1;
            continue;
        }

        if (in_multiline_str) {
            if (lang == .lua and ch == ']' and i + 1 < before.len and before[i + 1] == ']') {
                in_multiline_str = false;
                i += 2;
                continue;
            }
            if (lang == .java and ch == '"' and i + 2 < before.len and before[i + 1] == '"' and before[i + 2] == '"') {
                in_multiline_str = false;
                i += 3;
                continue;
            }
            i += 1;
            continue;
        }

        // Inside an active string (and NOT inside an interpolation expression)
        if (str_quote != 0 and ts_expr_depth == 0 and py_f_brace_depth == 0) {
            if (!str_raw and ch == '\\') {
                if (i + 1 < before.len) {
                    i += 2;
                    continue;
                }
                // Trailing backslash right before caret
                ctx.in_string = true;
                ctx.string_quote = str_quote;
                ctx.is_triple_quote = str_triple;
                ctx.is_raw_string = str_raw;
                ctx.escaped = true;
                ctx.string_allows_brace_pair = allowsStringBracePair(lang, str_quote, before);
                return ctx;
            }
            if (lang == .rust and str_raw and ch == '"') {
                var k: usize = 0;
                while (k < rust_hashes and i + 1 + k < before.len and before[i + 1 + k] == '#') : (k += 1) {}
                if (k == rust_hashes) {
                    str_quote = 0;
                    str_raw = false;
                    rust_hashes = 0;
                    i += 1 + k;
                    continue;
                }
            }
            if (str_triple) {
                if (ch == str_quote and i + 2 < before.len and before[i + 1] == str_quote and before[i + 2] == str_quote) {
                    str_quote = 0;
                    str_triple = false;
                    str_raw = false;
                    str_interp = false;
                    i += 3;
                    continue;
                }
            } else if (ch == str_quote and !(lang == .rust and str_raw)) {
                if (lang == .c_cpp and str_raw and i + 1 < before.len and before[i + 1] == '"') {
                    i += 2;
                    continue;
                }
                str_quote = 0;
                str_raw = false;
                str_interp = false;
                i += 1;
                continue;
            }

            if (lang == .ts_js and str_quote == '`' and ch == '$' and i + 1 < before.len and before[i + 1] == '{') {
                ts_expr_depth = 1;
                i += 2;
                continue;
            }
            if (str_interp and (lang == .python or lang == .c_cpp) and ch == '{') {
                if (i + 1 < before.len and before[i + 1] == '{') {
                    i += 2;
                    continue;
                }
                py_f_brace_depth = 1;
                i += 1;
                continue;
            }
            i += 1;
            continue;
        }

        // Normal code (or inside an interpolation expression)
        if (ts_expr_depth > 0) {
            if (ch == '{') {
                ts_expr_depth += 1;
                i += 1;
                continue;
            } else if (ch == '}') {
                ts_expr_depth -= 1;
                i += 1;
                continue;
            }
        }
        if (py_f_brace_depth > 0) {
            if (ch == '{') {
                py_f_brace_depth += 1;
                i += 1;
                continue;
            } else if (ch == '}') {
                py_f_brace_depth -= 1;
                i += 1;
                continue;
            }
        }

        // Line comments
        if (hasSlashLineComment(lang) and ch == '/' and i + 1 < before.len and before[i + 1] == '/') {
            return .{ .in_comment = true };
        }
        if ((lang == .python or lang == .shell) and ch == '#') {
            return .{ .in_comment = true };
        }
        if (lang == .lua and ch == '-' and i + 1 < before.len and before[i + 1] == '-') {
            if (i + 3 < before.len and before[i + 2] == '[' and before[i + 3] == '[') {
                in_block_comment = true;
                i += 4;
                continue;
            }
            return .{ .in_comment = true };
        }
        if (lang == .zig and ch == '\\' and i + 1 < before.len and before[i + 1] == '\\') {
            return .{ .in_string = true, .is_raw_string = true, .string_allows_brace_pair = true };
        }

        // Block comments
        if (hasSlashBlockComment(lang) and ch == '/' and i + 1 < before.len and before[i + 1] == '*') {
            in_block_comment = true;
            i += 2;
            continue;
        }
        if (lang == .html_css and ch == '<' and i + 3 < before.len and std.mem.eql(u8, before[i .. i + 4], "<!--")) {
            in_block_comment = true;
            i += 4;
            continue;
        }
        if (lang == .lua and ch == '[' and i + 1 < before.len and before[i + 1] == '[') {
            in_multiline_str = true;
            i += 2;
            continue;
        }

        // Backslash escape in normal code (rare, e.g. shell)
        if (ch == '\\' and i + 1 == before.len and lang == .shell) {
            return .{ .escaped = true };
        }

        // Python string prefixes
        if (lang == .python) {
            if (matchPyPrefixAt(before, i)) |pfx| {
                const q = before[i + pfx.len];
                if (i + pfx.len + 2 < before.len and before[i + pfx.len + 1] == q and before[i + pfx.len + 2] == q) {
                    str_quote = q;
                    str_triple = true;
                    str_raw = pfx.raw;
                    str_interp = pfx.f;
                    i += pfx.len + 3;
                    continue;
                }
                str_quote = q;
                str_triple = false;
                str_raw = pfx.raw;
                str_interp = pfx.f;
                i += pfx.len + 1;
                continue;
            }
        }

        // Rust raw string prefix r"..." or r#"..."#
        if (lang == .rust and (ch == 'r' or ch == 'b' or ch == 'c')) {
            const r_off: usize = if ((ch == 'b' or ch == 'c') and i + 1 < before.len and before[i + 1] == 'r') i + 1 else if (ch == 'r') i else before.len;
            if (r_off < before.len) {
                var k = r_off + 1;
                while (k < before.len and before[k] == '#') : (k += 1) {}
                if (k < before.len and before[k] == '"') {
                    str_quote = '"';
                    str_raw = true;
                    rust_hashes = k - (r_off + 1);
                    i = k + 1;
                    continue;
                }
            }
        }

        // C# $"..." / @"..." / $@"..."
        if ((lang == .c_cpp or lang == .hlsl) and (ch == '$' or ch == '@')) {
            if (i + 2 < before.len and before[i + 2] == '"' and ((ch == '$' and before[i + 1] == '@') or (ch == '@' and before[i + 1] == '$'))) {
                str_quote = '"';
                str_raw = true;
                str_interp = true;
                i += 3;
                continue;
            }
            if (i + 1 < before.len and before[i + 1] == '"') {
                str_quote = '"';
                str_raw = (ch == '@');
                str_interp = (ch == '$');
                i += 2;
                continue;
            }
        }

        // Python / Java triple quotes
        if ((lang == .python or lang == .java) and i + 2 < before.len and
            (std.mem.eql(u8, before[i .. i + 3], "\"\"\"") or
                (lang == .python and std.mem.eql(u8, before[i .. i + 3], "'''"))))
        {
            if (lang == .java) {
                in_multiline_str = true;
            } else {
                str_quote = ch;
                str_triple = true;
            }
            i += 3;
            continue;
        }

        // Rust lifetime guard: `'a` without closing `'` is not a char string
        if (lang == .rust and ch == '\'' and isRustLifetimeStart(before, i)) {
            i += 1;
            continue;
        }

        if (ch == '"' or ch == '\'' or ((lang == .ts_js or lang == .go) and ch == '`')) {
            str_quote = ch;
            str_triple = false;
            str_raw = (lang == .shell and ch == '\'') or (lang == .go and ch == '`');
            str_interp = (lang == .ts_js and ch == '`');
            i += 1;
            continue;
        }

        i += 1;
    }

    if (in_block_comment) return .{ .in_comment = true };
    if (in_multiline_str) return .{ .in_string = true, .is_triple_quote = true, .string_allows_brace_pair = (lang == .java) };
    if (str_quote != 0 and ts_expr_depth == 0 and py_f_brace_depth == 0) {
        return .{
            .in_string = true,
            .string_quote = str_quote,
            .is_triple_quote = str_triple,
            .is_raw_string = str_raw,
            .string_allows_brace_pair = allowsStringBracePair(lang, str_quote, before),
        };
    }
    return .{};
}

fn allowsStringBracePair(lang: Language, quote: u8, before: []const u8) bool {
    return switch (lang) {
        .python, .rust, .zig, .c_cpp, .java => true,
        .ts_js => quote == '`' and before.len > 0 and before[before.len - 1] == '$',
        .shell => quote == '"' and before.len > 0 and before[before.len - 1] == '$',
        else => false,
    };
}

fn isRustLifetimeStart(before: []const u8, quote_pos: usize) bool {
    // Check if preceded by '&' or '<' or ',' (after whitespace), or followed by ident without closing quote.
    var p = quote_pos;
    while (p > 0 and (before[p - 1] == ' ' or before[p - 1] == '\t')) : (p -= 1) {}
    if (p > 0 and (before[p - 1] == '&' or before[p - 1] == '<' or before[p - 1] == ',' or before[p - 1] == '+')) {
        // Only if no closing quote exists later on this slice
        if (quote_pos + 1 < before.len and std.mem.indexOfScalarPos(u8, before, quote_pos + 1, '\'') == null) {
            return true;
        }
    }
    if (quote_pos + 1 < before.len and (std.ascii.isAlphabetic(before[quote_pos + 1]) or before[quote_pos + 1] == '_')) {
        if (std.mem.indexOfScalarPos(u8, before, quote_pos + 1, '\'') == null) {
            return true;
        }
    }
    return false;
}

fn matchPyPrefixAt(line: []const u8, i: usize) ?struct { len: usize, f: bool, raw: bool } {
    if (i > 0 and cursor.isWordByte(line[i - 1])) return null;
    if (i + 2 < line.len and (line[i + 2] == '"' or line[i + 2] == '\'')) {
        const a = std.ascii.toLower(line[i]);
        const b = std.ascii.toLower(line[i + 1]);
        if ((a == 'f' and b == 'r') or (a == 'r' and b == 'f') or (a == 'b' and b == 'r') or (a == 'r' and b == 'b')) {
            return .{ .len = 2, .f = (a == 'f' or b == 'f'), .raw = (a == 'r' or b == 'r') };
        }
    }
    if (i + 1 < line.len and (line[i + 1] == '"' or line[i + 1] == '\'')) {
        const a = std.ascii.toLower(line[i]);
        if (a == 'f' or a == 'r' or a == 'b' or a == 'u') {
            return .{ .len = 1, .f = (a == 'f'), .raw = (a == 'r') };
        }
    }
    return null;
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
        .ts_template => '`',
        .go_raw_string => '`',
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
        if (hasSlashLineComment(lang) and c == '/' and i + 1 < line.len and line[i + 1] == '/') break;
        if ((lang == .python or lang == .shell) and c == '#') break;
        if (hasSlashBlockComment(lang) and c == '/' and i + 1 < line.len and line[i + 1] == '*') {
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
        .python => eqlAnyIgnoreCase(word, &.{ "f", "r", "b", "u", "fr", "rf", "br", "rb" }),
        .rust => std.mem.eql(u8, word, "r") or std.mem.eql(u8, word, "b") or std.mem.eql(u8, word, "c") or std.mem.eql(u8, word, "br") or std.mem.eql(u8, word, "cr"),
        .c_cpp, .hlsl => std.mem.eql(u8, word, "L") or std.mem.eql(u8, word, "u") or std.mem.eql(u8, word, "U") or std.mem.eql(u8, word, "u8") or std.mem.eql(u8, word, "R"),
        else => false,
    };
}

fn eqlAnyIgnoreCase(word: []const u8, comptime list: []const []const u8) bool {
    inline for (list) |item| {
        if (std.ascii.eqlIgnoreCase(word, item)) return true;
    }
    return false;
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

pub fn computeNewlinePlan(
    table: *const PieceTable,
    lang: Language,
    start_state: LexState,
    sel_start: usize,
    sel_end: usize,
    tab_size: u8,
    insert_spaces: bool,
) NewlinePlan {
    const eol = table.line_ending.bytes();
    const lc = table.offsetToLineCol(sel_start);
    const lr = table.lineRange(lc.line);
    const line_len = lr.end - lr.start;
    const safe_len = @min(line_len, max_scan_line_bytes);

    var line_buf: [max_scan_line_bytes]u8 = undefined;
    if (safe_len > 0) {
        _ = table.copyRange(lr.start, lr.start + safe_len, line_buf[0..safe_len]);
    }
    const line = line_buf[0..safe_len];

    const col_start = @min(sel_start -| lr.start, line.len);
    const col_end = @min(sel_end -| lr.start, line.len);

    // Base leading indentation up to caret
    var base_indent_len: usize = 0;
    while (base_indent_len < col_start and (line[base_indent_len] == ' ' or line[base_indent_len] == '\t')) : (base_indent_len += 1) {}
    const base_indent = line[0..base_indent_len];

    var unit_buf: [16]u8 = undefined;
    const unit_len: usize = if (insert_spaces) @min(@max(@as(usize, tab_size), 1), unit_buf.len) else 1;
    if (insert_spaces) {
        @memset(unit_buf[0..unit_len], ' ');
    } else {
        unit_buf[0] = '\t';
    }
    const unit = unit_buf[0..unit_len];

    const before = line[0..col_start];
    const after = if (sel_end <= lr.end and col_end <= line.len) line[col_end..] else "";

    const ctx = scanContextBefore(lang, start_state, before);
    const before_trimmed = std.mem.trimEnd(u8, before, " \t");
    const after_trimmed = std.mem.trimStart(u8, after, " \t");

    // 1. Split between matching bracket pair or HTML open/close tag
    const can_split_pair = (!ctx.in_comment and (!ctx.in_string or ctx.string_allows_brace_pair));
    if (can_split_pair and before_trimmed.len > 0 and after_trimmed.len > 0) {
        const last_b = before_trimmed[before_trimmed.len - 1];
        const first_a = after_trimmed[0];
        const is_bracket_pair = (last_b == '{' and first_a == '}') or
            (last_b == '(' and first_a == ')') or
            (last_b == '[' and first_a == ']');
        const is_html_pair = (lang == .html_css and endsWithOpeningHtmlTag(before_trimmed) and std.mem.startsWith(u8, after_trimmed, "</"));

        if (is_bracket_pair or is_html_pair) {
            const edit_s = lr.start + before_trimmed.len;
            const edit_e = lr.start + line.len - after_trimmed.len;
            return buildSplitNewlinePlan(edit_s, edit_e, eol, base_indent, unit);
        }
    }

    // Consume horizontal whitespace immediately following the selection/caret
    var after_ws_len: usize = 0;
    while (after_ws_len < after.len and (after[after_ws_len] == ' ' or after[after_ws_len] == '\t')) : (after_ws_len += 1) {}
    const edit_end = sel_end + after_ws_len;

    // 2. Increase indent (+1 unit) or Python dedent (-1 unit)
    if (!ctx.in_string and !ctx.in_comment) {
        const code_before = stripTrailingCommentAndWs(lang, before);
        if (shouldIncreaseIndent(lang, code_before)) {
            return buildSimpleNewlinePlan(sel_start, edit_end, eol, base_indent, unit);
        }
        if (lang == .python and sel_start == sel_end and after_trimmed.len == 0 and isPythonDedentStatement(code_before)) {
            const dedented = trimOneIndentUnit(base_indent, unit_len);
            return buildSimpleNewlinePlan(sel_start, edit_end, eol, dedented, "");
        }
    }

    // 3. Default: preserve base indent
    return buildSimpleNewlinePlan(sel_start, edit_end, eol, base_indent, "");
}

fn buildSimpleNewlinePlan(edit_s: usize, edit_e: usize, eol: []const u8, indent: []const u8, extra: []const u8) NewlinePlan {
    var plan = NewlinePlan{ .edit_start = edit_s, .edit_end = edit_e };
    const max_indent = @min(indent.len, plan.buf.len -| (eol.len + extra.len));
    var pos: usize = 0;
    @memcpy(plan.buf[pos .. pos + eol.len], eol);
    pos += eol.len;
    @memcpy(plan.buf[pos .. pos + max_indent], indent[0..max_indent]);
    pos += max_indent;
    const max_extra = @min(extra.len, plan.buf.len - pos);
    @memcpy(plan.buf[pos .. pos + max_extra], extra[0..max_extra]);
    pos += max_extra;
    plan.len = pos;
    plan.caret_rel = pos;
    return plan;
}

fn buildSplitNewlinePlan(edit_s: usize, edit_e: usize, eol: []const u8, indent: []const u8, unit: []const u8) NewlinePlan {
    var plan = NewlinePlan{ .edit_start = edit_s, .edit_end = edit_e };
    const fixed_overhead = eol.len * 2 + unit.len;
    const max_indent = @min(indent.len, (plan.buf.len -| fixed_overhead) / 2);
    var pos: usize = 0;
    @memcpy(plan.buf[pos .. pos + eol.len], eol);
    pos += eol.len;
    @memcpy(plan.buf[pos .. pos + max_indent], indent[0..max_indent]);
    pos += max_indent;
    @memcpy(plan.buf[pos .. pos + unit.len], unit);
    pos += unit.len;
    plan.caret_rel = pos;
    @memcpy(plan.buf[pos .. pos + eol.len], eol);
    pos += eol.len;
    @memcpy(plan.buf[pos .. pos + max_indent], indent[0..max_indent]);
    pos += max_indent;
    plan.len = pos;
    return plan;
}

fn trimOneIndentUnit(indent: []const u8, unit_len: usize) []const u8 {
    if (indent.len == 0) return indent;
    if (indent[indent.len - 1] == '\t') return indent[0 .. indent.len - 1];
    var spaces: usize = 0;
    while (spaces < unit_len and spaces < indent.len and indent[indent.len - 1 - spaces] == ' ') : (spaces += 1) {}
    return indent[0 .. indent.len - spaces];
}

fn stripTrailingCommentAndWs(lang: Language, before: []const u8) []const u8 {
    var end = before.len;
    var in_str: u8 = 0;
    var i: usize = 0;
    var last_block_start: ?usize = null;
    while (i < before.len) {
        const c = before[i];
        if (in_str != 0) {
            if (c == '\\' and i + 1 < before.len) {
                i += 2;
                continue;
            }
            if (c == in_str) in_str = 0;
            i += 1;
            continue;
        }
        if (c == '"' or c == '\'' or ((lang == .ts_js or lang == .go) and c == '`')) {
            in_str = c;
            i += 1;
            continue;
        }
        if (hasSlashLineComment(lang) and c == '/' and i + 1 < before.len and before[i + 1] == '/') {
            end = i;
            break;
        }
        if ((lang == .python or lang == .shell) and c == '#') {
            end = i;
            break;
        }
        if (lang == .lua and c == '-' and i + 1 < before.len and before[i + 1] == '-') {
            end = i;
            break;
        }
        if (hasSlashBlockComment(lang) and c == '/' and i + 1 < before.len and before[i + 1] == '*') {
            last_block_start = i;
            if (std.mem.indexOfPos(u8, before, i + 2, "*/")) |close| {
                i = close + 2;
                continue;
            } else {
                end = i;
                break;
            }
        }
        i += 1;
    }
    var trimmed = std.mem.trimEnd(u8, before[0..end], " \t");
    if (last_block_start != null and std.mem.endsWith(u8, trimmed, "*/")) {
        if (std.mem.lastIndexOf(u8, trimmed, "/*")) |open_c| {
            trimmed = std.mem.trimEnd(u8, trimmed[0..open_c], " \t");
        }
    }
    return trimmed;
}

fn shouldIncreaseIndent(lang: Language, code_before: []const u8) bool {
    if (code_before.len == 0) return false;
    const last = code_before[code_before.len - 1];
    if (last == '{' or last == '(' or last == '[') return true;

    if (lang == .python and last == ':') return true;

    if (last == ':' and (lang == .c_cpp or lang == .ts_js or lang == .java or lang == .go or lang == .hlsl)) {
        const trimmed = std.mem.trimStart(u8, code_before, " \t");
        if (startsWithKeyword(trimmed, "case") or
            startsWithKeyword(trimmed, "default") or
            startsWithKeyword(trimmed, "public") or
            startsWithKeyword(trimmed, "private") or
            startsWithKeyword(trimmed, "protected"))
        {
            return true;
        }
    }

    if (lang == .lua) {
        if (endsWithKeyword(code_before, "then") or
            endsWithKeyword(code_before, "do") or
            endsWithKeyword(code_before, "else") or
            endsWithKeyword(code_before, "repeat"))
        {
            return true;
        }
        if (last == ')' and containsKeyword(code_before, "function")) return true;
    }

    if (lang == .shell) {
        if (endsWithKeyword(code_before, "then") or
            endsWithKeyword(code_before, "do") or
            endsWithKeyword(code_before, "else"))
        {
            return true;
        }
    }

    if (lang == .html_css and endsWithOpeningHtmlTag(code_before)) return true;

    return false;
}

fn isPythonDedentStatement(code_before: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, code_before, " \t");
    return startsWithKeyword(trimmed, "return") or
        startsWithKeyword(trimmed, "pass") or
        startsWithKeyword(trimmed, "break") or
        startsWithKeyword(trimmed, "continue") or
        startsWithKeyword(trimmed, "raise");
}

fn startsWithKeyword(s: []const u8, kw: []const u8) bool {
    if (!std.mem.startsWith(u8, s, kw)) return false;
    return s.len == kw.len or !isIdentByte(s[kw.len]);
}

fn endsWithKeyword(s: []const u8, kw: []const u8) bool {
    if (!std.mem.endsWith(u8, s, kw)) return false;
    if (s.len == kw.len) return true;
    return !isIdentByte(s[s.len - kw.len - 1]);
}

fn containsKeyword(s: []const u8, kw: []const u8) bool {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, s, pos, kw)) |idx| {
        const left_ok = idx == 0 or !isIdentByte(s[idx - 1]);
        const right_ok = idx + kw.len == s.len or !isIdentByte(s[idx + kw.len]);
        if (left_ok and right_ok) return true;
        pos = idx + kw.len;
    }
    return false;
}

fn isIdentByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn endsWithOpeningHtmlTag(s: []const u8) bool {
    if (s.len < 3 or s[s.len - 1] != '>') return false;
    if (s[s.len - 2] == '/') return false; // self-closing <tag />
    const lt = std.mem.lastIndexOfScalar(u8, s, '<') orelse return false;
    if (lt + 1 >= s.len) return false;
    const after_lt = s[lt + 1];
    if (after_lt == '/' or after_lt == '!' or after_lt == '?') return false;
    var name_end = lt + 1;
    while (name_end < s.len - 1 and (std.ascii.isAlphanumeric(s[name_end]) or s[name_end] == '-' or s[name_end] == '_')) : (name_end += 1) {}
    const tag = s[lt + 1 .. name_end];
    if (tag.len == 0) return false;
    return !eqlAnyIgnoreCase(tag, &.{
        "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr",
    });
}

pub fn computeElectricOutdent(
    table: *const PieceTable,
    lang: Language,
    start_state: LexState,
    offset: usize,
    ch: u8,
    tab_size: u8,
) ?ElectricOutdentPlan {
    if (ch != '}' and ch != ']' and ch != ')') return null;
    if (start_state != .normal) return null;

    const lc = table.offsetToLineCol(offset);
    if (lc.line == 0) return null;
    const lr = table.lineRange(lc.line);
    if (offset <= lr.start or offset > lr.end) return null;
    const col = offset - lr.start;
    if (col > 240) return null;

    var cur_indent: [240]u8 = undefined;
    _ = table.copyRange(lr.start, offset, cur_indent[0..col]);
    for (cur_indent[0..col]) |b| {
        if (b != ' ' and b != '\t') return null;
    }

    const open_ch: u8 = switch (ch) {
        '}' => '{',
        ']' => '[',
        ')' => '(',
        else => unreachable,
    };

    // Scan backwards up to 256 lines to locate the matching opening bracket's line.
    var depth: usize = 1;
    var scan_line = lc.line;
    const min_line = lc.line -| 256;
    var line_buf: [max_scan_line_bytes]u8 = undefined;

    while (scan_line > min_line) {
        scan_line -= 1;
        const sr = table.lineRange(scan_line);
        const slen = @min(sr.end - sr.start, line_buf.len);
        if (slen == 0) continue;
        _ = table.copyRange(sr.start, sr.start + slen, line_buf[0..slen]);
        const s_slice = line_buf[0..slen];

        var in_str: u8 = 0;
        // Strip trailing line comment for backwards scan
        const effective = stripTrailingCommentAndWs(lang, s_slice);
        var k: usize = effective.len;
        while (k > 0) {
            k -= 1;
            const b = effective[k];
            if (in_str != 0) {
                if (b == in_str and !isEscapedBackwards(effective, k)) {
                    in_str = 0;
                }
                continue;
            }
            if (b == '"' or b == '\'' or ((lang == .ts_js or lang == .go) and b == '`')) {
                in_str = b;
                continue;
            }
            if (b == ch) {
                depth += 1;
            } else if (b == open_ch) {
                depth -= 1;
                if (depth == 0) {
                    var target_len: usize = 0;
                    while (target_len < slen and (s_slice[target_len] == ' ' or s_slice[target_len] == '\t')) : (target_len += 1) {}
                    const cur_vis = visual_col.visualColAtByte(cur_indent[0..col], col, tab_size);
                    const tgt_vis = visual_col.visualColAtByte(s_slice[0..target_len], target_len, tab_size);
                    if (tgt_vis >= cur_vis) return null;

                    var plan = ElectricOutdentPlan{
                        .edit_start = lr.start,
                        .edit_end = offset,
                    };
                    const copy_len = @min(target_len, plan.buf.len - 1);
                    if (copy_len > 0) @memcpy(plan.buf[0..copy_len], s_slice[0..copy_len]);
                    plan.buf[copy_len] = ch;
                    plan.len = copy_len + 1;
                    return plan;
                }
            }
        }
    }
    return null;
}

fn isEscapedBackwards(s: []const u8, idx: usize) bool {
    var bs: usize = 0;
    var p = idx;
    while (p > 0 and s[p - 1] == '\\') {
        bs += 1;
        p -= 1;
    }
    return (bs % 2) == 1;
}

fn hasSlashLineComment(lang: Language) bool {
    return switch (lang) {
        .zig, .c_cpp, .rust, .go, .ts_js, .java, .hlsl, .json, .jsonc => true,
        else => false,
    };
}

fn hasSlashBlockComment(lang: Language) bool {
    return switch (lang) {
        .c_cpp, .rust, .go, .ts_js, .java, .hlsl, .html_css => true,
        else => false,
    };
}

test "auto_edit lexical context, closing skips, string interpolation braces, and guards" {
    const gpa = std.testing.allocator;

    // 1. Inside code vs comment vs string vs f-string/template interpolation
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

    // 2. Triple quotes, prefix quotes, don't guard, Rust lifetime guard
    {
        var t_py = try PieceTable.initFromBytes(gpa, "s = f\nf\"\"\ndon");
        defer t_py.deinit(gpa);
        // `f"` -> pair `"`
        try std.testing.expectEqual(AutoCloseAction{ .pair = '"' }, classifyAutoClose(&t_py, .python, .normal, 5, '"'));
        // `f""` + `"` -> triple_quote `"`
        try std.testing.expectEqual(AutoCloseAction{ .triple_quote = '"' }, classifyAutoClose(&t_py, .python, .normal, 9, '"'));
        // `don` + `'` -> .none
        try std.testing.expectEqual(AutoCloseAction.none, classifyAutoClose(&t_py, .python, .normal, t_py.totalBytes(), '\''));

        var t_rs = try PieceTable.initFromBytes(gpa, "fn f(x: &");
        defer t_rs.deinit(gpa);
        try std.testing.expectEqual(AutoCloseAction.none, classifyAutoClose(&t_rs, .rust, .normal, t_rs.totalBytes(), '\''));
    }

    // 3. shouldSkipClosing only skips balanced closer or inside active quote string
    {
        var t = try PieceTable.initFromBytes(gpa, "foo(\"bar\")");
        defer t.deinit(gpa);
        // At closing `"` (index 8) -> inside string `"bar|` -> skip
        try std.testing.expect(shouldSkipClosing(&t, .ts_js, .normal, 8, '"'));
        // At opening `"` (index 4) -> NOT inside string -> do not skip!
        try std.testing.expect(!shouldSkipClosing(&t, .ts_js, .normal, 4, '"'));
        // At closing `)` (index 9) -> balanced `(...)` -> skip
        try std.testing.expect(shouldSkipClosing(&t, .ts_js, .normal, 9, ')'));

        var t_unbal = try PieceTable.initFromBytes(gpa, "foo((x)");
        defer t_unbal.deinit(gpa);
        // At index 6 `(x|)` -> 2 opens, 1 close -> insert `)`, do NOT skip
        try std.testing.expect(!shouldSkipClosing(&t_unbal, .ts_js, .normal, 6, ')'));
    }
}

test "auto_edit smart newline and electric outdent plans" {
    const gpa = std.testing.allocator;

    // Split `{|}` in Zig with CRLF
    {
        var t = try PieceTable.initFromBytes(gpa, "fn foo() void {\r\n  if (ok) {}\r\n}");
        defer t.deinit(gpa);
        const caret = std.mem.indexOf(u8, t.original, "{}").? + 1;
        const plan = computeNewlinePlan(&t, .zig, .normal, caret, caret, 2, true);
        try std.testing.expectEqualStrings("\r\n    \r\n  ", plan.text());
        try std.testing.expectEqual(@as(usize, 6), plan.caret_rel);
    }

    // Python `:` increase indent & `return` dedent
    {
        var t = try PieceTable.initFromBytes(gpa, "def f():\n    return x");
        defer t.deinit(gpa);
        const colon_end = std.mem.indexOf(u8, t.original, ":").? + 1;
        const p1 = computeNewlinePlan(&t, .python, .normal, colon_end, colon_end, 4, true);
        try std.testing.expectEqualStrings("\n    ", p1.text());

        const p2 = computeNewlinePlan(&t, .python, .normal, t.totalBytes(), t.totalBytes(), 4, true);
        try std.testing.expectEqualStrings("\n", p2.text());
    }

    // Electric outdent on `}`
    {
        var t = try PieceTable.initFromBytes(gpa, "fn f() {\n    ");
        defer t.deinit(gpa);
        const plan = computeElectricOutdent(&t, .zig, .normal, t.totalBytes(), '}', 4).?;
        try std.testing.expectEqual(@as(usize, 9), plan.edit_start);
        try std.testing.expectEqual(@as(usize, 13), plan.edit_end);
        try std.testing.expectEqualStrings("}", plan.text());
    }
}
