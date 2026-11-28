const std = @import("std");
const syntax = @import("../syntax.zig");
const keywords = @import("keywords.zig");

const Language = syntax.Language;
const Token = syntax.Token;
const emitToken = syntax.emitToken;
const tokenizeInternal = syntax.tokenizeInternal;

pub fn supportsPrintf(lang: Language) bool {
    return switch (lang) {
        .python, .c_cpp, .hlsl, .go, .java, .lua, .ts_js => true,
        else => false,
    };
}

pub const PrintfMatch = struct {
    total_len: usize,
    key_len: usize,
};

pub fn matchPrintfSpecifier(lang: Language, line: []const u8, start: usize) ?PrintfMatch {
    if (start + 1 >= line.len or line[start] != '%') return null;
    var i = start + 1;
    var key_len: usize = 0;

    // Python %(name)s
    if (lang == .python and line[i] == '(') {
        var k = i + 1;
        while (k < line.len and line[k] != ')' and line[k] != '\n' and line[k] != '"' and line[k] != '\'') : (k += 1) {}
        if (k >= line.len or line[k] != ')' or k == i + 1) return null;
        key_len = k - (i + 1);
        i = k + 1;
    } else if (lang == .java or lang == .c_cpp or lang == .go) {
        // Positional arg: 1$ (Java/C) or [1] (Go)
        if (lang == .go and i < line.len and line[i] == '[') {
            var k = i + 1;
            while (k < line.len and std.ascii.isDigit(line[k])) : (k += 1) {}
            if (k < line.len and line[k] == ']' and k > i + 1) {
                i = k + 1;
            }
        } else if (i < line.len and std.ascii.isDigit(line[i])) {
            var k = i;
            while (k < line.len and std.ascii.isDigit(line[k])) : (k += 1) {}
            if (k < line.len and line[k] == '$') i = k + 1;
        }
    }

    // Flags (space flag only valid if followed by more specifier chars, never end-of-string)
    while (i < line.len) : (i += 1) {
        switch (line[i]) {
            '-', '+', '#', '0' => {},
            ' ' => {
                if (i == start + 1) return null; // avoid "% word" false positives
            },
            else => break,
        }
    }

    // Width
    if (i < line.len and line[i] == '*') {
        i += 1;
    } else {
        while (i < line.len and std.ascii.isDigit(line[i])) : (i += 1) {}
    }

    // Precision
    if (i < line.len and line[i] == '.') {
        i += 1;
        if (i < line.len and line[i] == '*') {
            i += 1;
        } else {
            while (i < line.len and std.ascii.isDigit(line[i])) : (i += 1) {}
        }
    }

    // Optional Go indexed arg after precision or flags
    if (lang == .go and i < line.len and line[i] == '[') {
        var k = i + 1;
        while (k < line.len and std.ascii.isDigit(line[k])) : (k += 1) {}
        if (k < line.len and line[k] == ']' and k > i + 1) i = k + 1;
    }

    // Length modifiers (C/C++/Python)
    if (lang == .c_cpp or lang == .hlsl or lang == .python) {
        if (i + 1 < line.len and ((line[i] == 'h' and line[i + 1] == 'h') or (line[i] == 'l' and line[i + 1] == 'l'))) {
            i += 2;
        } else if (i < line.len and (line[i] == 'h' or line[i] == 'l' or line[i] == 'j' or line[i] == 'z' or line[i] == 't' or line[i] == 'L')) {
            i += 1;
        }
    }

    if (i >= line.len) return null;
    const conv = line[i];
    const valid_conv = switch (lang) {
        .go => std.mem.indexOfScalar(u8, "vTtbcdoqxXUbeEfFgGspw", conv) != null,
        .ts_js => std.mem.indexOfScalar(u8, "sdifoOcj", conv) != null,
        .lua => std.mem.indexOfScalar(u8, "cdEefgGiouXxqsaA", conv) != null,
        .java => std.mem.indexOfScalar(u8, "bBhHsScCdoxXeEfgGaAtTn", conv) != null,
        .python => std.mem.indexOfScalar(u8, "diouxXeEfFgGcrsab", conv) != null,
        else => std.mem.indexOfScalar(u8, "diuoxXfFeEgGaAcspn", conv) != null,
    };
    if (!valid_conv) return null;
    return .{ .total_len = i + 1 - start, .key_len = key_len };
}

pub fn scanShellDollar(
    gpa: std.mem.Allocator,
    line: []const u8,
    start: usize,
    base_offset: usize,
    out_tokens: ?*std.ArrayList(Token),
    depth: u8,
    in_string: bool,
) error{OutOfMemory}!usize {
    if (start + 1 >= line.len or line[start] != '$') return 0;
    const nxt = line[start + 1];

    // ${...}
    if (nxt == '{') {
        const scan = findBalancedBraceExpr(line, start + 2, .shell);
        if (scan.closed) {
            try emitToken(gpa, out_tokens, base_offset + start, 2, .operator);
            const inner = line[start + 2 .. scan.expr_end];
            if (inner.len > 0) {
                var v_end: usize = 0;
                if (keywords.isIdentStart(inner[0])) {
                    while (v_end < inner.len and keywords.isIdentChar(inner[v_end])) : (v_end += 1) {}
                    try emitToken(gpa, out_tokens, base_offset + start + 2, v_end, .plain);
                }
                if (v_end < inner.len) {
                    if (depth < 4) {
                        _ = try tokenizeInternal(gpa, .shell, inner[v_end..], .normal, base_offset + start + 2 + v_end, out_tokens, depth + 1);
                    } else {
                        try emitToken(gpa, out_tokens, base_offset + start + 2 + v_end, inner.len - v_end, .operator);
                    }
                }
            }
            try emitToken(gpa, out_tokens, base_offset + scan.expr_end, 1, .operator);
            return scan.expr_end + 1 - start;
        }
        return 0;
    }

    // $(...)
    if (nxt == '(') {
        const paren_end = findMatchingParen(line, start + 2);
        if (paren_end) |close_idx| {
            try emitToken(gpa, out_tokens, base_offset + start, 2, .operator);
            const inner = line[start + 2 .. close_idx];
            if (inner.len > 0 and depth < 4) {
                _ = try tokenizeInternal(gpa, .shell, inner, .normal, base_offset + start + 2, out_tokens, depth + 1);
            } else {
                try emitToken(gpa, out_tokens, base_offset + start + 2, inner.len, .plain);
            }
            try emitToken(gpa, out_tokens, base_offset + close_idx, 1, .operator);
            return close_idx + 1 - start;
        }
        return 0;
    }

    // PowerShell $env:VAR / $script:VAR
    if (keywords.isIdentStart(nxt)) {
        var j = start + 1;
        while (j < line.len and keywords.isIdentChar(line[j])) : (j += 1) {}
        if (j < line.len and line[j] == ':' and j + 1 < line.len and keywords.isIdentStart(line[j + 1])) {
            var k = j + 1;
            while (k < line.len and keywords.isIdentChar(line[k])) : (k += 1) {}
            try emitToken(gpa, out_tokens, base_offset + start, 1, .operator);
            try emitToken(gpa, out_tokens, base_offset + start + 1, j + 1 - (start + 1), .attribute);
            try emitToken(gpa, out_tokens, base_offset + j + 1, k - (j + 1), .plain);
            return k - start;
        }
        try emitToken(gpa, out_tokens, base_offset + start, 1, .operator);
        try emitToken(gpa, out_tokens, base_offset + start + 1, j - (start + 1), .plain);
        return j - start;
    }

    // Special shell params: $0..$9, $?, $@, $*, $#, $$
    if (std.ascii.isDigit(nxt) or std.mem.indexOfScalar(u8, "?@*#$!", nxt) != null) {
        try emitToken(gpa, out_tokens, base_offset + start, 1, .operator);
        try emitToken(gpa, out_tokens, base_offset + start + 1, 1, .constant);
        return 2;
    }

    if (!in_string) {
        try emitToken(gpa, out_tokens, base_offset + start, 1, .operator);
        return 1;
    }
    return 0;
}

fn findMatchingParen(line: []const u8, start: usize) ?usize {
    var i = start;
    var pdepth: usize = 1;
    var quote: u8 = 0;
    while (i < line.len) {
        const c = line[i];
        if (quote != 0) {
            if (quote != '\'' and c == '\\' and i + 1 < line.len) {
                i += 2;
                continue;
            }
            if (c == quote) quote = 0;
            i += 1;
            continue;
        }
        if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '(') {
            pdepth += 1;
        } else if (c == ')') {
            pdepth -= 1;
            if (pdepth == 0) return i;
        }
        i += 1;
    }
    return null;
}

pub const BraceExprScan = struct {
    closed: bool,
    expr_end: usize,
    open_depth: usize,
};

pub fn findBalancedBraceExpr(line: []const u8, start: usize, lang: Language) BraceExprScan {
    var i = start;
    var bdepth: usize = 1;
    var quote: u8 = 0;
    while (i < line.len) {
        const c = line[i];
        if (quote != 0) {
            if (quote != '\'' and c == '\\' and i + 1 < line.len) {
                i += 2;
                continue;
            }
            if (c == quote) quote = 0;
            i += 1;
            continue;
        }
        if (lang != .shell and c == '/' and i + 1 < line.len and line[i + 1] == '/') {
            break;
        }
        if (c == '"' or c == '\'' or (lang == .ts_js and c == '`')) {
            quote = c;
            i += 1;
            continue;
        }
        if (c == '{') {
            bdepth += 1;
        } else if (c == '}') {
            bdepth -= 1;
            if (bdepth == 0) return .{ .closed = true, .expr_end = i, .open_depth = 0 };
        }
        i += 1;
    }
    return .{ .closed = false, .expr_end = line.len, .open_depth = bdepth };
}

pub fn findInterpolatedCloseBrace(lang: Language, line: []const u8, start: usize, outer_quote: u8, outer_triple: bool) ?usize {
    var i = start;
    var brace_d: usize = 1;
    var paren_d: usize = 0;
    var brack_d: usize = 0;
    var inner_quote: u8 = 0;
    while (i < line.len) {
        const c = line[i];
        if (inner_quote != 0) {
            if (c == '\\' and i + 1 < line.len) {
                i += 2;
                continue;
            }
            if (c == inner_quote) inner_quote = 0;
            i += 1;
            continue;
        }
        if (lang == .c_cpp and c == outer_quote) return null;
        if (!outer_triple and lang == .python and c == outer_quote and paren_d == 0 and brack_d == 0 and brace_d == 1) {
            // Python 3.12 allows inner quotes matching the outer quote; assume inner only if a closing quote follows.
            if (std.mem.indexOfScalarPos(u8, line, i + 1, c) != null) {
                inner_quote = c;
                i += 1;
                continue;
            }
            return null;
        }
        if (c == '"' or c == '\'') {
            inner_quote = c;
            i += 1;
            continue;
        }
        switch (c) {
            '(' => paren_d += 1,
            ')' => paren_d -|= 1,
            '[' => brack_d += 1,
            ']' => brack_d -|= 1,
            '{' => brace_d += 1,
            '}' => {
                brace_d -= 1;
                if (brace_d == 0) return i;
            },
            else => {},
        }
        i += 1;
    }
    return null;
}

pub fn emitInterpolatedBraceField(
    gpa: std.mem.Allocator,
    lang: Language,
    line: []const u8,
    open_idx: usize,
    close_idx: usize,
    base_offset: usize,
    out_tokens: ?*std.ArrayList(Token),
    depth: u8,
) error{OutOfMemory}!void {
    try emitToken(gpa, out_tokens, base_offset + open_idx, 1, .operator);
    const body = line[open_idx + 1 .. close_idx];
    if (body.len == 0) {
        try emitToken(gpa, out_tokens, base_offset + close_idx, 1, .operator);
        return;
    }

    var eq_pos: ?usize = null;
    var conv_pos: ?usize = null;
    var spec_pos: ?usize = null;

    var i: usize = 0;
    var pd: usize = 0;
    var bd: usize = 0;
    var cd: usize = 0;
    var q: u8 = 0;
    while (i < body.len) {
        const c = body[i];
        if (q != 0) {
            if (c == '\\' and i + 1 < body.len) {
                i += 2;
                continue;
            }
            if (c == q) q = 0;
            i += 1;
            continue;
        }
        if (c == '"' or c == '\'') {
            q = c;
            i += 1;
            continue;
        }
        switch (c) {
            '(' => pd += 1,
            ')' => pd -|= 1,
            '[' => bd += 1,
            ']' => bd -|= 1,
            '{' => cd += 1,
            '}' => cd -|= 1,
            else => if (pd == 0 and bd == 0 and cd == 0) {
                if (c == ':' and (i + 1 >= body.len or body[i + 1] != '=')) {
                    spec_pos = i;
                    break;
                }
                if (lang == .python and c == '!' and i + 1 < body.len and
                    (body[i + 1] == 'r' or body[i + 1] == 's' or body[i + 1] == 'a') and
                    (i + 2 == body.len or body[i + 2] == ':'))
                {
                    conv_pos = i;
                    if (i + 2 < body.len and body[i + 2] == ':') spec_pos = i + 2;
                    break;
                }
                if (lang == .python and c == '=' and i > 0 and
                    body[i - 1] != '!' and body[i - 1] != '<' and body[i - 1] != '>' and body[i - 1] != '=' and body[i - 1] != ':' and
                    (i + 1 == body.len or (body[i + 1] != '=' and isTrailingDebugTail(body[i + 1 ..]))))
                {
                    eq_pos = i;
                }
            },
        }
        i += 1;
    }

    const expr_end = eq_pos orelse conv_pos orelse spec_pos orelse body.len;
    const expr_slice = body[0..expr_end];
    if (expr_slice.len > 0) {
        if (depth < 4) {
            _ = try tokenizeInternal(gpa, lang, expr_slice, .normal, base_offset + open_idx + 1, out_tokens, depth + 1);
        } else {
            try emitToken(gpa, out_tokens, base_offset + open_idx + 1, expr_slice.len, .plain);
        }
    }

    var cursor_pos = expr_end;
    if (eq_pos) |ep| {
        const tail_end = conv_pos orelse spec_pos orelse body.len;
        try emitToken(gpa, out_tokens, base_offset + open_idx + 1 + ep, 1, .operator);
        if (tail_end > ep + 1) {
            try emitToken(gpa, out_tokens, base_offset + open_idx + 1 + ep + 1, tail_end - (ep + 1), .plain);
        }
        cursor_pos = tail_end;
    }
    if (conv_pos) |cp| {
        const conv_end = spec_pos orelse body.len;
        if (conv_end > cp) {
            try emitToken(gpa, out_tokens, base_offset + open_idx + 1 + cp, conv_end - cp, .attribute);
        }
        cursor_pos = conv_end;
    }
    if (spec_pos) |sp| {
        const spec_slice = body[sp..];
        try emitFormatSpecWithNestedBraces(gpa, lang, spec_slice, base_offset + open_idx + 1 + sp, out_tokens, depth);
        cursor_pos = body.len;
    }
    if (cursor_pos < body.len) {
        try emitToken(gpa, out_tokens, base_offset + open_idx + 1 + cursor_pos, body.len - cursor_pos, .attribute);
    }
    try emitToken(gpa, out_tokens, base_offset + close_idx, 1, .operator);
}

fn isTrailingDebugTail(tail: []const u8) bool {
    for (tail) |c| {
        if (c == ':' or c == '!') return true;
        if (c != ' ' and c != '\t') return false;
    }
    return true;
}

fn emitFormatSpecWithNestedBraces(
    gpa: std.mem.Allocator,
    lang: Language,
    spec: []const u8,
    base: usize,
    out_tokens: ?*std.ArrayList(Token),
    depth: u8,
) error{OutOfMemory}!void {
    var i: usize = 0;
    var attr_start: usize = 0;
    while (i < spec.len) {
        if (spec[i] == '{') {
            if (std.mem.indexOfScalarPos(u8, spec, i + 1, '}')) |close_rel| {
                try emitToken(gpa, out_tokens, base + attr_start, i - attr_start, .attribute);
                try emitToken(gpa, out_tokens, base + i, 1, .operator);
                const inner = spec[i + 1 .. close_rel];
                if (inner.len > 0 and depth < 4) {
                    _ = try tokenizeInternal(gpa, lang, inner, .normal, base + i + 1, out_tokens, depth + 1);
                } else {
                    try emitToken(gpa, out_tokens, base + i + 1, inner.len, .plain);
                }
                try emitToken(gpa, out_tokens, base + close_rel, 1, .operator);
                i = close_rel + 1;
                attr_start = i;
                continue;
            }
        }
        i += 1;
    }
    try emitToken(gpa, out_tokens, base + attr_start, spec.len - attr_start, .attribute);
}

pub fn checkAndEmitBracePlaceholder(
    gpa: std.mem.Allocator,
    lang: Language,
    line: []const u8,
    open_idx: usize,
    lit_start: usize,
    base_offset: usize,
    out_tokens: ?*std.ArrayList(Token),
    depth: u8,
) error{OutOfMemory}!?usize {
    const close_idx = std.mem.indexOfScalarPos(u8, line, open_idx + 1, '}') orelse return null;
    const body = line[open_idx + 1 .. close_idx];

    switch (lang) {
        .zig => {
            if (!isValidZigFormatBody(body)) return null;
            try emitToken(gpa, out_tokens, base_offset + lit_start, open_idx - lit_start, .string);
            try emitToken(gpa, out_tokens, base_offset + open_idx, 1, .operator);
            var p: usize = 0;
            if (body.len >= 3 and body[0] == '[') {
                if (std.mem.indexOfScalarPos(u8, body, 1, ']')) |rbr| {
                    try emitToken(gpa, out_tokens, base_offset + open_idx + 1, 1, .punctuation);
                    try emitToken(gpa, out_tokens, base_offset + open_idx + 2, rbr - 1, .plain);
                    try emitToken(gpa, out_tokens, base_offset + open_idx + 1 + rbr, 1, .punctuation);
                    p = rbr + 1;
                }
            } else if (body.len > 0 and std.ascii.isDigit(body[0])) {
                var d: usize = 0;
                while (d < body.len and std.ascii.isDigit(body[d])) : (d += 1) {}
                try emitToken(gpa, out_tokens, base_offset + open_idx + 1, d, .number);
                p = d;
            }
            if (p < body.len) {
                try emitToken(gpa, out_tokens, base_offset + open_idx + 1 + p, body.len - p, .attribute);
            }
            try emitToken(gpa, out_tokens, base_offset + close_idx, 1, .operator);
            return close_idx + 1;
        },
        .rust => {
            if (!matchRustPlaceholderBody(body)) return null;
            try emitToken(gpa, out_tokens, base_offset + lit_start, open_idx - lit_start, .string);
            try emitRustPlaceholder(gpa, line, open_idx, close_idx + 1, base_offset, out_tokens, depth);
            return close_idx + 1;
        },
        .python => {
            if (!isValidPyFormatBody(body)) return null;
            try emitToken(gpa, out_tokens, base_offset + lit_start, open_idx - lit_start, .string);
            try emitToken(gpa, out_tokens, base_offset + open_idx, 1, .operator);
            const split = findFormatSplit(body);
            if (split.arg_end > 0) {
                try emitPyFormatArg(gpa, body[0..split.arg_end], base_offset + open_idx + 1, out_tokens);
            }
            if (split.arg_end < body.len) {
                try emitToken(gpa, out_tokens, base_offset + open_idx + 1 + split.arg_end, body.len - split.arg_end, .attribute);
            }
            try emitToken(gpa, out_tokens, base_offset + close_idx, 1, .operator);
            return close_idx + 1;
        },
        .c_cpp => {
            if (!isValidCppFormatBody(body)) return null;
            try emitToken(gpa, out_tokens, base_offset + lit_start, open_idx - lit_start, .string);
            try emitToken(gpa, out_tokens, base_offset + open_idx, 1, .operator);
            const colon = std.mem.indexOfScalar(u8, body, ':') orelse body.len;
            if (colon > 0) {
                try emitToken(gpa, out_tokens, base_offset + open_idx + 1, colon, .number);
            }
            if (colon < body.len) {
                try emitToken(gpa, out_tokens, base_offset + open_idx + 1 + colon, body.len - colon, .attribute);
            }
            try emitToken(gpa, out_tokens, base_offset + close_idx, 1, .operator);
            return close_idx + 1;
        },
        .java => {
            if (!isValidJavaMessageFormatBody(body)) return null;
            try emitToken(gpa, out_tokens, base_offset + lit_start, open_idx - lit_start, .string);
            try emitToken(gpa, out_tokens, base_offset + open_idx, 1, .operator);
            const comma = std.mem.indexOfScalar(u8, body, ',') orelse body.len;
            try emitToken(gpa, out_tokens, base_offset + open_idx + 1, comma, .number);
            if (comma < body.len) {
                try emitToken(gpa, out_tokens, base_offset + open_idx + 1 + comma, body.len - comma, .attribute);
            }
            try emitToken(gpa, out_tokens, base_offset + close_idx, 1, .operator);
            return close_idx + 1;
        },
        else => return null,
    }
}

fn isValidZigFormatBody(body: []const u8) bool {
    if (body.len == 0) return true;
    var p: usize = 0;
    if (body[0] == '[') {
        const rbr = std.mem.indexOfScalarPos(u8, body, 1, ']') orelse return false;
        if (rbr <= 1) return false;
        for (body[1..rbr]) |c| {
            if (!keywords.isIdentChar(c)) return false;
        }
        p = rbr + 1;
    } else if (std.ascii.isDigit(body[0])) {
        while (p < body.len and std.ascii.isDigit(body[p])) : (p += 1) {}
    }
    if (p == body.len) return true;
    const spec = body[p..];
    var si: usize = 0;
    while (si < spec.len and spec[si] != ':') : (si += 1) {
        const c = spec[si];
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '*' and c != '?' and c != '!') return false;
    }
    if (si < spec.len and spec[si] == ':') {
        for (spec[si + 1 ..]) |c| {
            if (c == '"' or c == '\'' or c == '{' or c == '}' or c == '\n' or c == '\r') return false;
        }
    }
    return true;
}

pub fn matchRustPlaceholder(line: []const u8, open_idx: usize) ?usize {
    const close_idx = std.mem.indexOfScalarPos(u8, line, open_idx + 1, '}') orelse return null;
    if (!matchRustPlaceholderBody(line[open_idx + 1 .. close_idx])) return null;
    return close_idx + 1;
}

fn matchRustPlaceholderBody(body: []const u8) bool {
    if (body.len == 0) return true;
    const colon = std.mem.indexOfScalar(u8, body, ':') orelse body.len;
    const arg = body[0..colon];
    if (arg.len > 0) {
        if (std.ascii.isDigit(arg[0])) {
            for (arg) |c| {
                if (!std.ascii.isDigit(c)) return false;
            }
        } else if (keywords.isIdentStart(arg[0])) {
            for (arg) |c| {
                if (!keywords.isIdentChar(c)) return false;
            }
        } else {
            return false;
        }
    }
    if (colon < body.len) {
        for (body[colon + 1 ..]) |c| {
            if (c == '"' or c == '\'' or c == '{' or c == '}' or c == '\n' or c == '\r') return false;
        }
    }
    return true;
}

pub fn emitRustPlaceholder(
    gpa: std.mem.Allocator,
    line: []const u8,
    open_idx: usize,
    end_pos: usize,
    base_offset: usize,
    out_tokens: ?*std.ArrayList(Token),
    depth: u8,
) error{OutOfMemory}!void {
    _ = depth;
    const close_idx = end_pos - 1;
    const body = line[open_idx + 1 .. close_idx];
    try emitToken(gpa, out_tokens, base_offset + open_idx, 1, .operator);
    const colon = std.mem.indexOfScalar(u8, body, ':') orelse body.len;
    const arg = body[0..colon];
    if (arg.len > 0) {
        if (std.ascii.isDigit(arg[0])) {
            try emitToken(gpa, out_tokens, base_offset + open_idx + 1, arg.len, .number);
        } else {
            const k = keywords.classifyWord(.rust, arg, "");
            try emitToken(gpa, out_tokens, base_offset + open_idx + 1, arg.len, k);
        }
    }
    if (colon < body.len) {
        try emitToken(gpa, out_tokens, base_offset + open_idx + 1 + colon, body.len - colon, .attribute);
    }
    try emitToken(gpa, out_tokens, base_offset + close_idx, 1, .operator);
}

fn findFormatSplit(body: []const u8) struct { arg_end: usize } {
    var i: usize = 0;
    var in_brack = false;
    while (i < body.len) : (i += 1) {
        if (body[i] == '[') {
            in_brack = true;
        } else if (body[i] == ']') {
            in_brack = false;
        } else if (!in_brack and (body[i] == '!' or body[i] == ':')) {
            return .{ .arg_end = i };
        }
    }
    return .{ .arg_end = body.len };
}

fn isValidPyFormatBody(body: []const u8) bool {
    if (body.len == 0) return true;
    const split = findFormatSplit(body);
    const arg = body[0..split.arg_end];
    if (arg.len > 0) {
        var i: usize = 0;
        if (std.ascii.isDigit(arg[0])) {
            while (i < arg.len and std.ascii.isDigit(arg[i])) : (i += 1) {}
        } else if (keywords.isIdentStart(arg[0])) {
            while (i < arg.len and keywords.isIdentChar(arg[i])) : (i += 1) {}
        } else {
            return false;
        }
        while (i < arg.len) {
            if (arg[i] == '.') {
                i += 1;
                if (i >= arg.len or !keywords.isIdentStart(arg[i])) return false;
                while (i < arg.len and keywords.isIdentChar(arg[i])) : (i += 1) {}
            } else if (arg[i] == '[') {
                const rb = std.mem.indexOfScalarPos(u8, arg, i + 1, ']') orelse return false;
                if (rb == i + 1) return false;
                for (arg[i + 1 .. rb]) |c| {
                    if (c == '"' or c == '\'' or c == '{' or c == '}') return false;
                }
                i = rb + 1;
            } else {
                return false;
            }
        }
    }
    if (split.arg_end < body.len) {
        const tail = body[split.arg_end..];
        if (tail[0] == '!') {
            if (tail.len < 2 or (tail[1] != 'r' and tail[1] != 's' and tail[1] != 'a')) return false;
            if (tail.len > 2 and tail[2] != ':') return false;
        }
        for (tail) |c| {
            if (c == '"' or c == '\'' or c == '\n' or c == '\r' or c == '{' or c == '}') return false;
        }
    }
    return true;
}

fn emitPyFormatArg(
    gpa: std.mem.Allocator,
    arg: []const u8,
    base: usize,
    out_tokens: ?*std.ArrayList(Token),
) error{OutOfMemory}!void {
    var i: usize = 0;
    while (i < arg.len) {
        if (arg[i] == '.' or arg[i] == '[' or arg[i] == ']') {
            try emitToken(gpa, out_tokens, base + i, 1, .punctuation);
            i += 1;
        } else if (std.ascii.isDigit(arg[i])) {
            const s = i;
            while (i < arg.len and std.ascii.isDigit(arg[i])) : (i += 1) {}
            try emitToken(gpa, out_tokens, base + s, i - s, .number);
        } else if (keywords.isIdentStart(arg[i])) {
            const s = i;
            while (i < arg.len and keywords.isIdentChar(arg[i])) : (i += 1) {}
            try emitToken(gpa, out_tokens, base + s, i - s, .plain);
        } else {
            try emitToken(gpa, out_tokens, base + i, 1, .plain);
            i += 1;
        }
    }
}

fn isValidCppFormatBody(body: []const u8) bool {
    if (body.len == 0) return true;
    const colon = std.mem.indexOfScalar(u8, body, ':') orelse body.len;
    for (body[0..colon]) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    if (colon < body.len) {
        for (body[colon + 1 ..]) |c| {
            if (c == '"' or c == '\'' or c == '{' or c == '}' or c == '\n' or c == '\r') return false;
        }
    }
    return true;
}

fn isValidJavaMessageFormatBody(body: []const u8) bool {
    if (body.len == 0) return false;
    const comma = std.mem.indexOfScalar(u8, body, ',') orelse body.len;
    if (comma == 0) return false;
    for (body[0..comma]) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    if (comma < body.len) {
        for (body[comma + 1 ..]) |c| {
            if (c == '"' or c == '{' or c == '}' or c == '\n' or c == '\r') return false;
        }
    }
    return true;
}
