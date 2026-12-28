const std = @import("std");
const syntax = @import("../syntax.zig");
const keywords = @import("keywords.zig");
const strings = @import("strings.zig");
const format_spec = @import("format_spec.zig");

const Language = syntax.Language;
const Token = syntax.Token;
const TokenKind = syntax.TokenKind;
const LexState = syntax.LexState;
const SvelteStop = syntax.SvelteStop;
const emitToken = syntax.emitToken;

fn matchesRawCloseTag(line: []const u8, pos: usize, tag: []const u8) bool {
    if (pos + tag.len > line.len) return false;
    if (!std.ascii.startsWithIgnoreCase(line[pos..], tag)) return false;
    const next = pos + tag.len;
    return next == line.len or line[next] == '>' or std.ascii.isWhitespace(line[next]);
}

pub fn tokenize(
    gpa: std.mem.Allocator,
    lang: Language,
    line: []const u8,
    start_state: LexState,
    base_offset: usize,
    out_tokens: ?*std.ArrayList(Token),
    depth: u8,
    stop: ?*SvelteStop,
) error{OutOfMemory}!LexState {
    if (line.len == 0) return start_state;

    if (lang == .plain) {
        try emitToken(gpa, out_tokens, base_offset, line.len, .plain);
        return .normal;
    }
    if (lang == .markdown) {
        return tokenizeMarkdown(gpa, line, start_state, base_offset, out_tokens);
    }

    if (out_tokens == null and stop == null and depth == 0) {
        if (lang == .ts_js or lang == .c_cpp or lang == .hlsl or lang == .jsonc or lang == .go or lang == .java or lang == .rust or lang == .python) {
            return advanceStateFast(lang, line, start_state);
        }
    }

    var state = start_state;
    var i: usize = 0;
    var ts_expr_depth: u8 = switch (start_state) {
        .ts_template_expr_1 => 1,
        .ts_template_expr_2 => 2,
        else => 0,
    };

    if (state == .block_comment) {
        if (findBlockCommentEnd(lang, line, 0)) |end_pos| {
            try emitToken(gpa, out_tokens, base_offset, end_pos, .comment);
            i = end_pos;
            state = .normal;
        } else {
            try emitToken(gpa, out_tokens, base_offset, line.len, .comment);
            return .block_comment;
        }
    } else if (state == .multiline_string) {
        if (lang == .java) {
            const res = try strings.scanStringContent(gpa, .java, line, 0, .{ .quote = '"', .triple = true }, base_offset, out_tokens, depth);
            if (!res.closed) return .multiline_string;
            i = res.next_i;
            state = .normal;
        } else if (lang == .lua and std.mem.indexOfPos(u8, line, 0, "]]") != null) {
            const end_pos = std.mem.indexOfPos(u8, line, 0, "]]").? + 2;
            try emitToken(gpa, out_tokens, base_offset, end_pos, .string);
            i = end_pos;
            state = .normal;
        } else {
            try emitToken(gpa, out_tokens, base_offset, line.len, .string);
            return .multiline_string;
        }
    } else if (state == .ts_template) {
        const res = try strings.scanTsTemplate(gpa, line, 0, base_offset, out_tokens, depth, false);
        if (res.end_state != .normal) return res.end_state;
        i = res.next_i;
        state = .normal;
    } else if (state == .go_raw_string) {
        const res = try strings.scanStringContent(gpa, .go, line, 0, .{ .quote = '`', .raw = true, .multiline = true }, base_offset, out_tokens, depth);
        if (!res.closed) return .go_raw_string;
        i = res.next_i;
        state = .normal;
    } else if (strings.isPyTripleState(state)) {
        const cfg = strings.pyStateConfig(state);
        const res = try strings.scanStringContent(gpa, .python, line, 0, cfg, base_offset, out_tokens, depth);
        if (!res.closed) return state;
        i = res.next_i;
        state = .normal;
    } else if (state == .rust_raw_0 or state == .rust_raw_1) {
        const hashes: usize = if (state == .rust_raw_1) 1 else 0;
        const res = try strings.scanRustRawString(gpa, line, 0, hashes, base_offset, out_tokens, depth, false);
        if (!res.closed) return state;
        i = res.next_i;
        state = .normal;
    }

    while (i < line.len) {
        const ch = line[i];

        if (ch == ' ' or ch == '\t') {
            const s = i;
            while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
            try emitToken(gpa, out_tokens, base_offset + s, i - s, .plain);
            continue;
        }

        // Track brace depth when continuing a multi-line JS/TS `${ ... }` interpolation.
        if (ts_expr_depth > 0 and (ch == '{' or ch == '}')) {
            if (ch == '{') {
                if (ts_expr_depth < 255) ts_expr_depth += 1;
                try emitToken(gpa, out_tokens, base_offset + i, 1, .punctuation);
                i += 1;
                continue;
            } else {
                ts_expr_depth -= 1;
                if (ts_expr_depth == 0) {
                    try emitToken(gpa, out_tokens, base_offset + i, 1, .operator);
                    i += 1;
                    const res = try strings.scanTsTemplate(gpa, line, i, base_offset, out_tokens, depth, false);
                    if (res.end_state != .normal) return res.end_state;
                    i = res.next_i;
                    continue;
                }
                try emitToken(gpa, out_tokens, base_offset + i, 1, .punctuation);
                i += 1;
                continue;
            }
        }

        if (stop) |st| {
            if (st.braces != 0) {
                if (ch == '{') st.braces +|= 1;
                if (ch == '}') {
                    st.braces -= 1;
                    if (st.braces == 0) {
                        st.end = i;
                        st.matched = true;
                        return .normal;
                    }
                }
            } else if (ts_expr_depth == 0) {
                if (st.close_tag) |tag| {
                    if (ch == '<' and matchesRawCloseTag(line, i, tag)) {
                        st.end = i;
                        st.matched = true;
                        return .normal;
                    }
                }
            }
        }

        // Line comments
        if (lang.hasSlashLineComment() and ch == '/' and i + 1 < line.len and line[i + 1] == '/') {
            try emitToken(gpa, out_tokens, base_offset + i, line.len - i, .comment);
            i = line.len;
            break;
        }
        if ((lang == .python or lang == .shell) and ch == '#') {
            try emitToken(gpa, out_tokens, base_offset + i, line.len - i, .comment);
            i = line.len;
            break;
        }
        if (lang == .lua and ch == '-' and i + 1 < line.len and line[i + 1] == '-') {
            if (i + 3 < line.len and line[i + 2] == '[' and line[i + 3] == '[') {
                if (findBlockCommentEnd(lang, line, i + 4)) |end_pos| {
                    try emitToken(gpa, out_tokens, base_offset + i, end_pos - i, .comment);
                    i = end_pos;
                    continue;
                } else {
                    try emitToken(gpa, out_tokens, base_offset + i, line.len - i, .comment);
                    return .block_comment;
                }
            }
            try emitToken(gpa, out_tokens, base_offset + i, line.len - i, .comment);
            i = line.len;
            break;
        }
        if (lang == .lua and ch == '[' and i + 1 < line.len and line[i + 1] == '[') {
            if (std.mem.indexOfPos(u8, line, i + 2, "]]")) |pos| {
                const end_pos = pos + 2;
                try emitToken(gpa, out_tokens, base_offset + i, end_pos - i, .string);
                i = end_pos;
                continue;
            } else {
                try emitToken(gpa, out_tokens, base_offset + i, line.len - i, .string);
                return .multiline_string;
            }
        }
        if (lang == .zig and ch == '\\' and i + 1 < line.len and line[i + 1] == '\\') {
            try emitToken(gpa, out_tokens, base_offset + i, 2, .string);
            const res = try strings.scanStringContent(gpa, .zig, line, i + 2, .{ .quote = 0, .raw = true, .multiline_line_only = true }, base_offset, out_tokens, depth);
            i = res.next_i;
            break;
        }

        // Block comments
        if (lang.hasSlashBlockComment() and ch == '/' and i + 1 < line.len and line[i + 1] == '*') {
            if (findBlockCommentEnd(lang, line, i + 2)) |end_pos| {
                try emitToken(gpa, out_tokens, base_offset + i, end_pos - i, .comment);
                i = end_pos;
                continue;
            } else {
                try emitToken(gpa, out_tokens, base_offset + i, line.len - i, .comment);
                return .block_comment;
            }
        }
        if (lang == .html_css and ch == '<' and i + 3 < line.len and std.mem.eql(u8, line[i .. i + 4], "<!--")) {
            if (findBlockCommentEnd(lang, line, i + 4)) |end_pos| {
                try emitToken(gpa, out_tokens, base_offset + i, end_pos - i, .comment);
                i = end_pos;
                continue;
            } else {
                try emitToken(gpa, out_tokens, base_offset + i, line.len - i, .comment);
                return .block_comment;
            }
        }

        // Prefixed strings (Python, Rust, C/C++/C#/HLSL)
        if (lang == .python) {
            if (strings.matchPyStringPrefix(line, i)) |pfx| {
                try emitToken(gpa, out_tokens, base_offset + i, pfx.len, .keyword);
                const q_pos = i + pfx.len;
                const quote = line[q_pos];
                const is_triple = q_pos + 2 < line.len and line[q_pos + 1] == quote and line[q_pos + 2] == quote;
                const cfg = strings.StringCfg{
                    .quote = quote,
                    .triple = is_triple,
                    .raw = pfx.is_raw,
                    .interpolated = pfx.is_f,
                    .multiline = is_triple,
                };
                const open_len: usize = if (is_triple) 3 else 1;
                try emitToken(gpa, out_tokens, base_offset + q_pos, open_len, .string);
                const res = try strings.scanStringContent(gpa, .python, line, q_pos + open_len, cfg, base_offset, out_tokens, depth);
                if (!res.closed and is_triple) {
                    return strings.pyTripleStateFor(quote, pfx.is_f, pfx.is_raw);
                }
                i = res.next_i;
                continue;
            }
        } else if (lang == .rust) {
            if (strings.matchRustStringPrefix(line, i)) |rp| {
                if (rp.prefix_len > 0) {
                    try emitToken(gpa, out_tokens, base_offset + i, rp.prefix_len, .keyword);
                }
                const q_start = i + rp.prefix_len;
                if (rp.is_raw) {
                    const res = try strings.scanRustRawString(gpa, line, q_start, rp.hashes, base_offset, out_tokens, depth, true);
                    if (!res.closed) {
                        return if (rp.hashes == 1) .rust_raw_1 else .rust_raw_0;
                    }
                    i = res.next_i;
                    continue;
                } else {
                    try emitToken(gpa, out_tokens, base_offset + q_start, 1, .string);
                    const res = try strings.scanStringContent(gpa, .rust, line, q_start + 1, .{ .quote = '"' }, base_offset, out_tokens, depth);
                    i = res.next_i;
                    continue;
                }
            }
        } else if (lang == .c_cpp or lang == .hlsl) {
            if (strings.matchCppCSharpStringPrefix(line, i)) |cp| {
                try emitToken(gpa, out_tokens, base_offset + i, cp.prefix_len, .keyword);
                const q_pos = i + cp.prefix_len;
                const quote = line[q_pos];
                try emitToken(gpa, out_tokens, base_offset + q_pos, 1, .string);
                const res = try strings.scanStringContent(gpa, lang, line, q_pos + 1, .{
                    .quote = quote,
                    .raw = cp.is_raw,
                    .interpolated = cp.is_interp,
                }, base_offset, out_tokens, depth);
                i = res.next_i;
                continue;
            }
        }

        // Preprocessor / attributes
        if ((lang == .c_cpp or lang == .hlsl) and ch == '#') {
            const s = i;
            i += 1;
            while (i < line.len and keywords.isIdentChar(line[i])) : (i += 1) {}
            try emitToken(gpa, out_tokens, base_offset + s, i - s, .preprocessor);
            continue;
        }
        if ((lang == .zig or lang == .python or lang == .ts_js or lang == .java) and ch == '@') {
            const s = i;
            i += 1;
            while (i < line.len and keywords.isIdentChar(line[i])) : (i += 1) {}
            try emitToken(gpa, out_tokens, base_offset + s, i - s, .attribute);
            continue;
        }

        // Shell variable expansion outside strings (`$VAR`, `${VAR}`, `$(cmd)`, `$env:VAR`)
        if (lang == .shell and ch == '$') {
            const consumed = try format_spec.scanShellDollar(gpa, line, i, base_offset, out_tokens, depth, false);
            if (consumed > 0) {
                i += consumed;
                continue;
            }
        }

        // Python triple-quoted strings and Java text blocks (unprefixed)
        if ((lang == .python or lang == .java) and i + 2 < line.len and
            (std.mem.eql(u8, line[i .. i + 3], "\"\"\"") or
                (lang == .python and std.mem.eql(u8, line[i .. i + 3], "'''"))))
        {
            const quote = line[i];
            try emitToken(gpa, out_tokens, base_offset + i, 3, .string);
            const res = try strings.scanStringContent(gpa, lang, line, i + 3, .{
                .quote = quote,
                .triple = true,
                .multiline = true,
            }, base_offset, out_tokens, depth);
            if (!res.closed) {
                return if (lang == .java) .multiline_string else strings.pyTripleStateFor(quote, false, false);
            }
            i = res.next_i;
            continue;
        }

        // TS/JS template literals
        if (lang == .ts_js and ch == '`') {
            const res = try strings.scanTsTemplate(gpa, line, i, base_offset, out_tokens, depth, true);
            if (res.end_state != .normal) return res.end_state;
            i = res.next_i;
            continue;
        }

        // Go raw strings
        if (lang == .go and ch == '`') {
            try emitToken(gpa, out_tokens, base_offset + i, 1, .string);
            const res = try strings.scanStringContent(gpa, .go, line, i + 1, .{
                .quote = '`',
                .raw = true,
                .multiline = true,
            }, base_offset, out_tokens, depth);
            if (!res.closed) return .go_raw_string;
            i = res.next_i;
            continue;
        }

        // Single-line strings & char literals
        if (ch == '"' or ch == '\'') {
            try emitToken(gpa, out_tokens, base_offset + i, 1, .string);
            const is_raw = (lang == .shell and ch == '\'');
            const res = try strings.scanStringContent(gpa, lang, line, i + 1, .{
                .quote = ch,
                .raw = is_raw,
            }, base_offset, out_tokens, depth);
            i = res.next_i;
            continue;
        }

        // Numbers
        if (std.ascii.isDigit(ch) or (ch == '.' and i + 1 < line.len and std.ascii.isDigit(line[i + 1]))) {
            const s = i;
            i += 1;
            while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '_' or line[i] == '.')) : (i += 1) {}
            try emitToken(gpa, out_tokens, base_offset + s, i - s, .number);
            continue;
        }

        // Identifiers / Keywords / Types / Functions
        if (keywords.isIdentStart(ch)) {
            const s = i;
            i += 1;
            while (i < line.len and keywords.isIdentChar(line[i])) : (i += 1) {}
            const kind = if (out_tokens != null) keywords.classifyWord(lang, line[s..i], line[i..]) else .plain;
            try emitToken(gpa, out_tokens, base_offset + s, i - s, kind);
            continue;
        }

        // Non-ASCII UTF-8 codepoints (keep multi-byte UTF-8 intact)
        if (ch >= 0x80) {
            const seq_len = keywords.utf8SeqLen(line, i);
            try emitToken(gpa, out_tokens, base_offset + i, seq_len, .plain);
            i += seq_len;
            continue;
        }

        // Operators vs punctuation
        const kind: TokenKind = switch (ch) {
            '(', ')', '{', '}', '[', ']', ',', ';', ':' => .punctuation,
            else => .operator,
        };
        try emitToken(gpa, out_tokens, base_offset + i, 1, kind);
        i += 1;
    }

    if (ts_expr_depth == 1) return .ts_template_expr_1;
    if (ts_expr_depth >= 2) return .ts_template_expr_2;
    return .normal;
}

fn tokenizeMarkdown(
    gpa: std.mem.Allocator,
    line: []const u8,
    start_state: LexState,
    base_offset: usize,
    out_tokens: ?*std.ArrayList(Token),
) !LexState {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (std.mem.startsWith(u8, trimmed, "```")) {
        try emitToken(gpa, out_tokens, base_offset, line.len, .attribute);
        return if (start_state == .multiline_string) .normal else .multiline_string;
    }
    if (start_state == .multiline_string) {
        try emitToken(gpa, out_tokens, base_offset, line.len, .string);
        return .multiline_string;
    }
    if (trimmed.len > 0 and trimmed[0] == '#') {
        try emitToken(gpa, out_tokens, base_offset, line.len, .keyword);
        return .normal;
    }
    if (trimmed.len > 0 and (trimmed[0] == '>' or std.mem.startsWith(u8, trimmed, "- ") or std.mem.startsWith(u8, trimmed, "* "))) {
        try emitToken(gpa, out_tokens, base_offset, line.len, .function);
        return .normal;
    }
    try emitToken(gpa, out_tokens, base_offset, line.len, .plain);
    return .normal;
}

fn findBlockCommentEnd(lang: Language, line: []const u8, from: usize) ?usize {
    if (lang == .lua) {
        if (std.mem.indexOfPos(u8, line, from, "]]")) |pos| return pos + 2;
        return null;
    }
    if (lang == .html_css) {
        if (std.mem.indexOfPos(u8, line, from, "-->")) |pos| return pos + 3;
        if (std.mem.indexOfPos(u8, line, from, "*/")) |pos| return pos + 2;
        return null;
    }
    if (std.mem.indexOfPos(u8, line, from, "*/")) |pos| return pos + 2;
    return null;
}

/// Fast state-only scanner for off-screen lines. Skips straight across identifiers,
/// whitespace, numbers, and operators to comment/string delimiters.
fn advanceStateFast(lang: Language, line: []const u8, start_state: LexState) LexState {
    // State-only scanning never allocates; use an empty fixed buffer to enforce that invariant.
    var no_alloc = std.heap.FixedBufferAllocator.init(&.{});
    const gpa = no_alloc.allocator();
    var state = start_state;
    var i: usize = 0;
    var ts_expr_depth: u8 = switch (start_state) {
        .ts_template_expr_1 => 1,
        .ts_template_expr_2 => 2,
        else => 0,
    };

    if (state == .block_comment) {
        i = findBlockCommentEnd(lang, line, 0) orelse return .block_comment;
        state = .normal;
    } else if (state == .multiline_string) {
        if (lang == .java) {
            const res = strings.scanStringContent(gpa, .java, line, 0, .{ .quote = '"', .triple = true }, 0, null, 0) catch unreachable;
            if (!res.closed) return .multiline_string;
            i = res.next_i;
            state = .normal;
        } else {
            return .multiline_string;
        }
    } else if (state == .ts_template) {
        const res = strings.scanTsTemplate(gpa, line, 0, 0, null, 0, false) catch unreachable;
        if (res.end_state != .normal) return res.end_state;
        i = res.next_i;
        state = .normal;
    } else if (state == .go_raw_string) {
        const close = std.mem.indexOfScalar(u8, line, '`') orelse return .go_raw_string;
        i = close + 1;
        state = .normal;
    } else if (strings.isPyTripleState(state)) {
        const cfg = strings.pyStateConfig(state);
        const res = strings.scanStringContent(gpa, .python, line, 0, cfg, 0, null, 0) catch unreachable;
        if (!res.closed) return state;
        i = res.next_i;
        state = .normal;
    } else if (state == .rust_raw_0 or state == .rust_raw_1) {
        const hashes: usize = if (state == .rust_raw_1) 1 else 0;
        const res = strings.scanRustRawString(gpa, line, 0, hashes, 0, null, 0, false) catch unreachable;
        if (!res.closed) return state;
        i = res.next_i;
        state = .normal;
    }

    const specials: []const u8 = switch (lang) {
        .ts_js, .go => "/\"'`",
        .python => "#\"'",
        .c_cpp, .hlsl, .jsonc, .java, .rust => "/\"'",
        else => unreachable,
    };

    while (i < line.len) {
        const hit = if (ts_expr_depth > 0)
            std.mem.indexOfAnyPos(u8, line, i, "/\"'`{}")
        else
            std.mem.indexOfAnyPos(u8, line, i, specials);
        const pos = hit orelse break;
        const ch = line[pos];

        if (ts_expr_depth > 0 and (ch == '{' or ch == '}')) {
            if (ch == '{') {
                if (ts_expr_depth < 255) ts_expr_depth += 1;
                i = pos + 1;
                continue;
            }
            ts_expr_depth -= 1;
            if (ts_expr_depth == 0) {
                const res = strings.scanTsTemplate(gpa, line, pos + 1, 0, null, 0, false) catch unreachable;
                if (res.end_state != .normal) return res.end_state;
                i = res.next_i;
                continue;
            }
            i = pos + 1;
            continue;
        }

        if (ch == '#' and lang == .python) break;

        if (ch == '/') {
            if (pos + 1 < line.len) {
                const next = line[pos + 1];
                if (next == '/' and lang.hasSlashLineComment()) break;
                if (next == '*' and lang.hasSlashBlockComment()) {
                    i = findBlockCommentEnd(lang, line, pos + 2) orelse return .block_comment;
                    continue;
                }
            }
            i = pos + 1;
            continue;
        }

        if (ch == '`') {
            if (lang == .ts_js) {
                const res = strings.scanTsTemplate(gpa, line, pos, 0, null, 0, true) catch unreachable;
                if (res.end_state != .normal) return res.end_state;
                i = res.next_i;
                continue;
            }
            // Go raw string.
            const close = std.mem.indexOfScalarPos(u8, line, pos + 1, '`') orelse return .go_raw_string;
            i = close + 1;
            continue;
        }

        // Single or double quote.
        if (lang == .python) {
            // Check optional string prefix immediately preceding the quote (`f`, `r`, `fr`, `rf`, `br`, `rb`, `b`, `u`).
            var is_f = false;
            var is_raw = false;
            if (pos > 0) {
                const p1 = std.ascii.toLower(line[pos - 1]);
                if (pos >= 2) {
                    const p2 = std.ascii.toLower(line[pos - 2]);
                    const valid2 = (p2 == 'f' and p1 == 'r') or (p2 == 'r' and p1 == 'f') or (p2 == 'b' and p1 == 'r') or (p2 == 'r' and p1 == 'b');
                    if (valid2 and (pos == 2 or !keywords.isIdentChar(line[pos - 3]))) {
                        is_f = (p2 == 'f' or p1 == 'f');
                        is_raw = (p2 == 'r' or p1 == 'r');
                    } else if ((p1 == 'f' or p1 == 'r' or p1 == 'b' or p1 == 'u') and !keywords.isIdentChar(line[pos - 2])) {
                        is_f = (p1 == 'f');
                        is_raw = (p1 == 'r');
                    }
                } else if (p1 == 'f' or p1 == 'r' or p1 == 'b' or p1 == 'u') {
                    is_f = (p1 == 'f');
                    is_raw = (p1 == 'r');
                }
            }
            const is_triple = pos + 2 < line.len and line[pos + 1] == ch and line[pos + 2] == ch;
            const cfg = strings.StringCfg{
                .quote = ch,
                .triple = is_triple,
                .raw = is_raw,
                .interpolated = is_f,
                .multiline = is_triple,
            };
            const open_len: usize = if (is_triple) 3 else 1;
            const res = strings.scanStringContent(gpa, .python, line, pos + open_len, cfg, 0, null, 0) catch unreachable;
            if (!res.closed and is_triple) return strings.pyTripleStateFor(ch, is_f, is_raw);
            i = res.next_i;
            continue;
        }

        if (lang == .rust and ch == '"') {
            var hashes: usize = 0;
            var p = pos;
            while (p > 0 and line[p - 1] == '#') : (p -= 1) hashes += 1;
            if (p > 0 and line[p - 1] == 'r') {
                const start_ok = p == 1 or !keywords.isIdentChar(line[p - 2]) or (p >= 2 and (line[p - 2] == 'b' or line[p - 2] == 'c') and (p == 2 or !keywords.isIdentChar(line[p - 3])));
                if (start_ok) {
                    const res = strings.scanRustRawString(gpa, line, p, hashes, 0, null, 0, true) catch unreachable;
                    if (!res.closed) return if (hashes == 1) .rust_raw_1 else .rust_raw_0;
                    i = res.next_i;
                    continue;
                }
            }
        }

        if (lang == .java and ch == '"' and pos + 2 < line.len and line[pos + 1] == '"' and line[pos + 2] == '"') {
            const res = strings.scanStringContent(gpa, .java, line, pos + 3, .{ .quote = '"', .triple = true, .multiline = true }, 0, null, 0) catch unreachable;
            if (!res.closed) return .multiline_string;
            i = res.next_i;
            continue;
        }

        if ((lang == .c_cpp or lang == .hlsl) and ch == '"') {
            var is_raw = false;
            var is_interp = false;
            if (pos > 0) {
                const p1 = line[pos - 1];
                if (pos >= 2 and ((line[pos - 2] == '$' and p1 == '@') or (line[pos - 2] == '@' and p1 == '$'))) {
                    is_raw = true;
                    is_interp = true;
                } else if (p1 == '@' or (p1 == 'R' and (pos == 1 or !keywords.isIdentChar(line[pos - 2])))) {
                    is_raw = true;
                } else if (p1 == '$') {
                    is_interp = true;
                }
            }
            const res = strings.scanStringContent(gpa, lang, line, pos + 1, .{ .quote = '"', .raw = is_raw, .interpolated = is_interp }, 0, null, 0) catch unreachable;
            i = res.next_i;
            continue;
        }

        // Standard single-line string/char literal with backslash escapes.
        var j = pos + 1;
        while (j < line.len) {
            const s = line[j];
            if (s == '\\') {
                j += if (j + 1 < line.len) 2 else 1;
                continue;
            }
            if (s == ch) {
                j += 1;
                break;
            }
            j += 1;
        }
        i = j;
    }

    if (ts_expr_depth == 1) return .ts_template_expr_1;
    if (ts_expr_depth >= 2) return .ts_template_expr_2;
    return .normal;
}
