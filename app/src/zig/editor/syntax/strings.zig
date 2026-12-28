const std = @import("std");
const syntax = @import("../syntax.zig");
const keywords = @import("keywords.zig");
const format_spec = @import("format_spec.zig");

const Language = syntax.Language;
const Token = syntax.Token;
const LexState = syntax.LexState;
const emitToken = syntax.emitToken;
const tokenizeInternal = syntax.tokenizeInternal;

pub const StringCfg = struct {
    quote: u8,
    triple: bool = false,
    raw: bool = false,
    interpolated: bool = false,
    multiline: bool = false,
    multiline_line_only: bool = false,
};

pub const StringScanResult = struct {
    next_i: usize,
    closed: bool,
};

pub const TsTemplateResult = struct {
    next_i: usize,
    end_state: LexState,
};

pub fn isPyTripleState(s: LexState) bool {
    return switch (s) {
        .py_triple_double,
        .py_triple_single,
        .py_f_triple_double,
        .py_f_triple_single,
        .py_raw_triple_double,
        .py_raw_triple_single,
        .py_f_raw_triple_double,
        .py_f_raw_triple_single,
        => true,
        else => false,
    };
}

pub fn pyTripleStateFor(quote: u8, is_f: bool, is_raw: bool) LexState {
    if (quote == '"') {
        if (is_f and is_raw) return .py_f_raw_triple_double;
        if (is_f) return .py_f_triple_double;
        if (is_raw) return .py_raw_triple_double;
        return .py_triple_double;
    } else {
        if (is_f and is_raw) return .py_f_raw_triple_single;
        if (is_f) return .py_f_triple_single;
        if (is_raw) return .py_raw_triple_single;
        return .py_triple_single;
    }
}

pub fn pyStateConfig(s: LexState) StringCfg {
    return switch (s) {
        .py_triple_double => .{ .quote = '"', .triple = true, .multiline = true },
        .py_triple_single => .{ .quote = '\'', .triple = true, .multiline = true },
        .py_f_triple_double => .{ .quote = '"', .triple = true, .interpolated = true, .multiline = true },
        .py_f_triple_single => .{ .quote = '\'', .triple = true, .interpolated = true, .multiline = true },
        .py_raw_triple_double => .{ .quote = '"', .triple = true, .raw = true, .multiline = true },
        .py_raw_triple_single => .{ .quote = '\'', .triple = true, .raw = true, .multiline = true },
        .py_f_raw_triple_double => .{ .quote = '"', .triple = true, .raw = true, .interpolated = true, .multiline = true },
        .py_f_raw_triple_single => .{ .quote = '\'', .triple = true, .raw = true, .interpolated = true, .multiline = true },
        else => .{ .quote = '"' },
    };
}

pub const PyPrefix = struct {
    len: usize,
    is_f: bool,
    is_raw: bool,
};

pub fn matchPyStringPrefix(line: []const u8, i: usize) ?PyPrefix {
    if (i + 2 < line.len and (line[i + 2] == '"' or line[i + 2] == '\'')) {
        const a = std.ascii.toLower(line[i]);
        const b = std.ascii.toLower(line[i + 1]);
        const valid = (a == 'f' and b == 'r') or (a == 'r' and b == 'f') or (a == 'b' and b == 'r') or (a == 'r' and b == 'b');
        if (valid) {
            return .{ .len = 2, .is_f = (a == 'f' or b == 'f'), .is_raw = (a == 'r' or b == 'r') };
        }
    }
    if (i + 1 < line.len and (line[i + 1] == '"' or line[i + 1] == '\'')) {
        const a = std.ascii.toLower(line[i]);
        if (a == 'f' or a == 'r' or a == 'b' or a == 'u') {
            return .{ .len = 1, .is_f = (a == 'f'), .is_raw = (a == 'r') };
        }
    }
    return null;
}

pub const RustPrefix = struct {
    prefix_len: usize,
    is_raw: bool,
    hashes: usize,
};

pub fn matchRustStringPrefix(line: []const u8, i: usize) ?RustPrefix {
    if (i >= line.len) return null;
    const c0 = line[i];
    if ((c0 == 'b' or c0 == 'c') and i + 1 < line.len) {
        if (line[i + 1] == '"') {
            return .{ .prefix_len = 1, .is_raw = false, .hashes = 0 };
        }
        if (line[i + 1] == 'r') {
            var j = i + 2;
            while (j < line.len and line[j] == '#') : (j += 1) {}
            if (j < line.len and line[j] == '"') {
                return .{ .prefix_len = 2, .is_raw = true, .hashes = j - (i + 2) };
            }
        }
    }
    if (c0 == 'r') {
        var j = i + 1;
        while (j < line.len and line[j] == '#') : (j += 1) {}
        if (j < line.len and line[j] == '"') {
            return .{ .prefix_len = 1, .is_raw = true, .hashes = j - (i + 1) };
        }
    }
    return null;
}

pub const CppPrefix = struct {
    prefix_len: usize,
    is_raw: bool,
    is_interp: bool,
};

pub fn matchCppCSharpStringPrefix(line: []const u8, i: usize) ?CppPrefix {
    if (i + 2 < line.len and line[i + 2] == '"') {
        if (line[i] == 'u' and line[i + 1] == '8') return .{ .prefix_len = 2, .is_raw = false, .is_interp = false };
        if (line[i] == '$' and line[i + 1] == '@') return .{ .prefix_len = 2, .is_raw = true, .is_interp = true };
        if (line[i] == '@' and line[i + 1] == '$') return .{ .prefix_len = 2, .is_raw = true, .is_interp = true };
    }
    if (i + 1 < line.len and (line[i + 1] == '"' or (line[i + 1] == '\'' and (line[i] == 'L' or line[i] == 'u' or line[i] == 'U')))) {
        const c = line[i];
        if (c == 'L' or c == 'u' or c == 'U') return .{ .prefix_len = 1, .is_raw = false, .is_interp = false };
        if (c == 'R' and line[i + 1] == '"') return .{ .prefix_len = 1, .is_raw = true, .is_interp = false };
        if (c == '$' and line[i + 1] == '"') return .{ .prefix_len = 1, .is_raw = false, .is_interp = true };
        if (c == '@' and line[i + 1] == '"') return .{ .prefix_len = 1, .is_raw = true, .is_interp = false };
    }
    return null;
}

fn emitLitAndSpan(
    gpa: std.mem.Allocator,
    out_tokens: ?*std.ArrayList(Token),
    base_offset: usize,
    lit_start: *usize,
    i: *usize,
    span_len: usize,
    kind: syntax.TokenKind,
) error{OutOfMemory}!void {
    try emitToken(gpa, out_tokens, base_offset + lit_start.*, i.* - lit_start.*, .string);
    try emitToken(gpa, out_tokens, base_offset + i.*, span_len, kind);
    i.* += span_len;
    lit_start.* = i.*;
}

/// Lazy upper bound for `}` inside a string literal so unmatched `{` scans stay linear.
const CloseBraceHint = struct {
    checked: bool = false,
    last: ?usize = null,

    fn mayClose(self: *CloseBraceHint, line: []const u8, open_idx: usize, search_end: ?usize) bool {
        if (!self.checked) {
            self.checked = true;
            const hay = if (search_end) |end| line[0..@min(end, line.len)] else line;
            self.last = std.mem.lastIndexOfScalar(u8, hay, '}');
        }
        return self.last != null and self.last.? > open_idx;
    }
};

fn findPlainStringEnd(line: []const u8, start_pos: usize, quote: u8, raw: bool) usize {
    var j = start_pos;
    while (j < line.len) {
        const ch = line[j];
        if (!raw and ch == '\\') {
            j += if (j + 1 < line.len) 2 else 1;
            continue;
        }
        if (ch == quote) return j;
        j += 1;
    }
    return line.len;
}

pub fn scanRustRawString(
    gpa: std.mem.Allocator,
    line: []const u8,
    start_pos: usize,
    hashes: usize,
    base_offset: usize,
    out_tokens: ?*std.ArrayList(Token),
    depth: u8,
    emit_open: bool,
) error{OutOfMemory}!StringScanResult {
    _ = depth;
    var i = start_pos;
    if (emit_open) {
        const open_len = @min(hashes + 1, line.len - i);
        try emitToken(gpa, out_tokens, base_offset + i, open_len, .string);
        i += open_len;
    }
    var lit_start = i;
    var brace_hint: CloseBraceHint = .{};
    const rust_end = if (out_tokens != null) blk: {
        var j = i;
        while (j < line.len) : (j += 1) {
            if (line[j] == '"') {
                var k: usize = 0;
                while (k < hashes and j + 1 + k < line.len and line[j + 1 + k] == '#') : (k += 1) {}
                if (k == hashes) break :blk j;
            }
        }
        break :blk line.len;
    } else null;
    while (i < line.len) {
        if (line[i] == '"') {
            var k: usize = 0;
            while (k < hashes and i + 1 + k < line.len and line[i + 1 + k] == '#') : (k += 1) {}
            if (k == hashes) {
                try emitToken(gpa, out_tokens, base_offset + lit_start, i + 1 + hashes - lit_start, .string);
                return .{ .next_i = i + 1 + hashes, .closed = true };
            }
        }
        // Placeholders cannot affect multi-line closing delimiters, so skip them in state-only mode.
        if (out_tokens != null) {
            if ((line[i] == '{' or line[i] == '}') and i + 1 < line.len and line[i + 1] == line[i]) {
                try emitLitAndSpan(gpa, out_tokens, base_offset, &lit_start, &i, 2, .constant);
                continue;
            }
            if (line[i] == '{' and brace_hint.mayClose(line, i, rust_end)) {
                if (try format_spec.checkAndEmitBracePlaceholder(gpa, .rust, line, i, lit_start, base_offset, out_tokens)) |next_i| {
                    i = next_i;
                    lit_start = i;
                    continue;
                }
            }
        }
        i += keywords.utf8SeqLen(line, i);
    }
    try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
    return .{ .next_i = i, .closed = false };
}

pub fn scanTsTemplate(
    gpa: std.mem.Allocator,
    line: []const u8,
    start_pos: usize,
    base_offset: usize,
    out_tokens: ?*std.ArrayList(Token),
    depth: u8,
    emit_open: bool,
) error{OutOfMemory}!TsTemplateResult {
    var i = start_pos;
    if (emit_open and i < line.len and line[i] == '`') {
        try emitToken(gpa, out_tokens, base_offset + i, 1, .string);
        i += 1;
    }
    var lit_start = i;
    while (i < line.len) {
        const c = line[i];
        if (c == '\\') {
            try emitLitAndSpan(gpa, out_tokens, base_offset, &lit_start, &i, escapeSeqLen(line, i, .ts_js), .constant);
            continue;
        }
        if (c == '`') {
            try emitToken(gpa, out_tokens, base_offset + lit_start, i + 1 - lit_start, .string);
            return .{ .next_i = i + 1, .end_state = .normal };
        }
        if (c == '$' and i + 1 < line.len and line[i + 1] == '{') {
            try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
            try emitToken(gpa, out_tokens, base_offset + i, 2, .operator);
            const expr_start = i + 2;
            const scan = format_spec.findBalancedBraceExpr(line, expr_start, .ts_js);
            const expr_slice = line[expr_start..scan.expr_end];
            if (expr_slice.len > 0 and depth < 4) {
                _ = try tokenizeInternal(gpa, .ts_js, expr_slice, .normal, base_offset + expr_start, out_tokens, depth + 1);
            } else {
                try emitToken(gpa, out_tokens, base_offset + expr_start, expr_slice.len, .plain);
            }
            if (scan.closed) {
                try emitToken(gpa, out_tokens, base_offset + scan.expr_end, 1, .operator);
                i = scan.expr_end + 1;
                lit_start = i;
                continue;
            }
            const st: LexState = if (scan.open_depth >= 2) .ts_template_expr_2 else .ts_template_expr_1;
            return .{ .next_i = line.len, .end_state = st };
        }
        i += keywords.utf8SeqLen(line, i);
    }
    try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
    return .{ .next_i = i, .end_state = .ts_template };
}

pub fn scanStringContent(
    gpa: std.mem.Allocator,
    lang: Language,
    line: []const u8,
    start_pos: usize,
    cfg: StringCfg,
    base_offset: usize,
    out_tokens: ?*std.ArrayList(Token),
    depth: u8,
) error{OutOfMemory}!StringScanResult {
    var i = start_pos;
    var lit_start = i;
    var brace_hint: CloseBraceHint = .{};
    var plain_end: ?usize = null;

    while (i < line.len) {
        const c = line[i];

        // Closing delimiter check
        if (!cfg.multiline_line_only) {
            if (cfg.triple) {
                if (i + 2 < line.len and line[i] == cfg.quote and line[i + 1] == cfg.quote and line[i + 2] == cfg.quote) {
                    try emitToken(gpa, out_tokens, base_offset + lit_start, i + 3 - lit_start, .string);
                    return .{ .next_i = i + 3, .closed = true };
                }
            } else if (c == cfg.quote) {
                if (cfg.raw and lang == .c_cpp and i + 1 < line.len and line[i + 1] == '"') {
                    // C# verbatim "" escape
                    try emitLitAndSpan(gpa, out_tokens, base_offset, &lit_start, &i, 2, .constant);
                    continue;
                }
                try emitToken(gpa, out_tokens, base_offset + lit_start, i + 1 - lit_start, .string);
                return .{ .next_i = i + 1, .closed = true };
            }
        }

        // Backslash escapes (unless raw string)
        if (!cfg.raw and c == '\\') {
            if (lang == .java and i + 1 < line.len and line[i + 1] == '{') {
                if (brace_hint.mayClose(line, i + 1, null)) {
                    const scan = format_spec.findBalancedBraceExpr(line, i + 2, .java);
                    if (scan.closed) {
                        try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
                        try emitToken(gpa, out_tokens, base_offset + i, 2, .operator);
                        const expr_slice = line[i + 2 .. scan.expr_end];
                        if (expr_slice.len > 0 and depth < 4) {
                            _ = try tokenizeInternal(gpa, .java, expr_slice, .normal, base_offset + i + 2, out_tokens, depth + 1);
                        }
                        try emitToken(gpa, out_tokens, base_offset + scan.expr_end, 1, .operator);
                        i = scan.expr_end + 1;
                        lit_start = i;
                        continue;
                    }
                }
            }
            try emitLitAndSpan(gpa, out_tokens, base_offset, &lit_start, &i, escapeSeqLen(line, i, lang), .constant);
            continue;
        }

        // Shell double-quoted interpolation
        if (lang == .shell and !cfg.raw and c == '$') {
            try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
            const consumed = try format_spec.scanShellDollar(gpa, line, i, base_offset, out_tokens, depth, true);
            if (consumed > 0) {
                i += consumed;
                lit_start = i;
                continue;
            }
        }

        // Python f-string & C# $"..." brace interpolation (must still run in state-only mode because inner quotes exist)
        if (cfg.interpolated and (c == '{' or c == '}')) {
            if (i + 1 < line.len and line[i + 1] == c) {
                try emitLitAndSpan(gpa, out_tokens, base_offset, &lit_start, &i, 2, .constant);
                continue;
            }
            if (c == '{' and brace_hint.mayClose(line, i, null)) {
                if (format_spec.findInterpolatedCloseBrace(lang, line, i + 1, cfg.quote, cfg.triple)) |close_idx| {
                    try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
                    try format_spec.emitInterpolatedBraceField(gpa, lang, line, i, close_idx, base_offset, out_tokens, depth);
                    i = close_idx + 1;
                    lit_start = i;
                    continue;
                }
            }
        }

        // Format placeholders and printf specifiers cannot change string closing delimiters, so skip in state-only mode.
        if (out_tokens != null) {
            // Non-interpolated brace placeholders (Python .format(), Rust, Zig, C++, Java)
            if (!cfg.interpolated and (lang == .python or lang == .rust or lang == .zig or lang == .c_cpp or lang == .java)) {
                if ((c == '{' or c == '}') and i + 1 < line.len and line[i + 1] == c and lang != .java) {
                    try emitLitAndSpan(gpa, out_tokens, base_offset, &lit_start, &i, 2, .constant);
                    continue;
                }
                if (c == '{') {
                    if (!cfg.triple and !cfg.multiline_line_only and plain_end == null) {
                        plain_end = findPlainStringEnd(line, start_pos, cfg.quote, cfg.raw);
                    }
                    if (brace_hint.mayClose(line, i, plain_end)) {
                        if (try format_spec.checkAndEmitBracePlaceholder(gpa, lang, line, i, lit_start, base_offset, out_tokens)) |next_i| {
                            i = next_i;
                            lit_start = i;
                            continue;
                        }
                    }
                }
            }

            // Printf-style `%` specifiers
            if (c == '%' and format_spec.supportsPrintf(lang)) {
                if (i + 1 < line.len and line[i + 1] == '%') {
                    try emitLitAndSpan(gpa, out_tokens, base_offset, &lit_start, &i, 2, .constant);
                    continue;
                }
                if (format_spec.matchPrintfSpecifier(lang, line, i)) |pf| {
                    if (pf.key_len > 0) {
                        try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
                        try emitToken(gpa, out_tokens, base_offset + i, 2, .operator);
                        try emitToken(gpa, out_tokens, base_offset + i + 2, pf.key_len, .plain);
                        try emitToken(gpa, out_tokens, base_offset + i + 2 + pf.key_len, 1, .operator);
                        const rest_start = i + 3 + pf.key_len;
                        try emitToken(gpa, out_tokens, base_offset + rest_start, i + pf.total_len - rest_start, .attribute);
                        i += pf.total_len;
                        lit_start = i;
                    } else {
                        try emitLitAndSpan(gpa, out_tokens, base_offset, &lit_start, &i, pf.total_len, .attribute);
                    }
                    continue;
                }
            }
        }

        i += keywords.utf8SeqLen(line, i);
    }

    try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
    return .{ .next_i = i, .closed = !cfg.multiline };
}

fn escapeSeqLen(line: []const u8, i: usize, lang: Language) usize {
    if (i + 1 >= line.len) return 1;
    const n = line[i + 1];
    if (n == 'x' and i + 3 < line.len and std.ascii.isHex(line[i + 2]) and std.ascii.isHex(line[i + 3])) {
        return 4;
    }
    if (n == 'u') {
        if (i + 2 < line.len and line[i + 2] == '{' and (lang == .rust or lang == .ts_js or lang == .zig)) {
            if (std.mem.indexOfScalarPos(u8, line, i + 3, '}')) |close| {
                if (close > i + 3 and close - (i + 3) <= 8) return close + 1 - i;
            }
        }
        if (i + 5 < line.len and
            std.ascii.isHex(line[i + 2]) and std.ascii.isHex(line[i + 3]) and
            std.ascii.isHex(line[i + 4]) and std.ascii.isHex(line[i + 5]))
        {
            return 6;
        }
    }
    if (n == 'U' and i + 9 < line.len and (lang == .python or lang == .c_cpp)) {
        var ok = true;
        for (line[i + 2 .. i + 10]) |h| {
            if (!std.ascii.isHex(h)) {
                ok = false;
                break;
            }
        }
        if (ok) return 10;
    }
    if (n >= '0' and n <= '7' and (lang == .c_cpp or lang == .python or lang == .shell or lang == .go or lang == .java)) {
        var k: usize = i + 2;
        while (k < line.len and k < i + 4 and line[k] >= '0' and line[k] <= '7') : (k += 1) {}
        return k - i;
    }
    return keywords.utf8SeqLen(line, i + 1) + 1;
}
