const std = @import("std");
const cursor = @import("../cursor.zig");
const syntax = @import("../syntax.zig");

const Language = syntax.Language;
const LexState = syntax.LexState;

pub const LineContext = struct {
    in_comment: bool = false,
    in_string: bool = false,
    string_quote: u8 = 0,
    is_triple_quote: bool = false,
    is_raw_string: bool = false,
    string_allows_brace_pair: bool = false,
    escaped: bool = false,
};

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

        // Backslash escape in normal code (e.g. shell)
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
    var p = quote_pos;
    while (p > 0 and (before[p - 1] == ' ' or before[p - 1] == '\t')) : (p -= 1) {}
    if (p > 0 and (before[p - 1] == '&' or before[p - 1] == '<' or before[p - 1] == ',' or before[p - 1] == '+')) {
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

pub fn isEscapedBackwards(s: []const u8, idx: usize) bool {
    var bs: usize = 0;
    var p = idx;
    while (p > 0 and s[p - 1] == '\\') {
        bs += 1;
        p -= 1;
    }
    return (bs % 2) == 1;
}

pub fn hasSlashLineComment(lang: Language) bool {
    return switch (lang) {
        .zig, .c_cpp, .rust, .go, .ts_js, .java, .hlsl, .json, .jsonc => true,
        else => false,
    };
}

pub fn hasSlashBlockComment(lang: Language) bool {
    return switch (lang) {
        .c_cpp, .rust, .go, .ts_js, .java, .hlsl, .html_css => true,
        else => false,
    };
}
