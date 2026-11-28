const std = @import("std");

pub const Language = enum {
    plain,
    zig,
    c_cpp,
    rust,
    go,
    ts_js,
    python,
    java,
    lua,
    json,
    jsonc,
    html_css,
    svelte,
    markdown,
    shell,
    hlsl,

    pub fn displayName(self: Language) []const u8 {
        return switch (self) {
            .plain => "Plain Text",
            .zig => "Zig",
            .c_cpp => "C/C++",
            .rust => "Rust",
            .go => "Go",
            .ts_js => "TypeScript / JS",
            .python => "Python",
            .java => "Java",
            .lua => "Lua",
            .json => "JSON",
            .jsonc => "JSON with Comments",
            .html_css => "HTML / CSS",
            .svelte => "Svelte",
            .markdown => "Markdown",
            .shell => "Shell",
            .hlsl => "HLSL",
        };
    }

    pub fn lineCommentPrefix(self: Language) ?[]const u8 {
        return switch (self) {
            .zig, .c_cpp, .rust, .go, .ts_js, .java, .hlsl, .jsonc => "//",
            .python, .shell => "#",
            .lua => "--",
            .plain, .json, .html_css, .svelte, .markdown => null,
        };
    }

    pub fn defaultTabSize(self: Language) u8 {
        return switch (self) {
            .python => 4,
            else => 2,
        };
    }

    pub fn tracksLineState(self: Language) bool {
        return switch (self) {
            .plain, .zig, .json, .shell => false,
            else => true,
        };
    }

    pub fn fromPath(path: []const u8) Language {
        const base = basename(path);
        if (eqlIgnoreCase(base, "Dockerfile") or eqlIgnoreCase(base, "Makefile")) return .shell;
        const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return .plain;
        const ext = base[dot + 1 ..];
        if (eqlIgnoreCase(ext, "zig") or eqlIgnoreCase(ext, "zon")) return .zig;
        if (eqlIgnoreCase(ext, "c") or eqlIgnoreCase(ext, "h") or
            eqlIgnoreCase(ext, "cpp") or eqlIgnoreCase(ext, "hpp") or
            eqlIgnoreCase(ext, "cc") or eqlIgnoreCase(ext, "cxx") or
            eqlIgnoreCase(ext, "hh") or eqlIgnoreCase(ext, "cs") or
            eqlIgnoreCase(ext, "ipp") or eqlIgnoreCase(ext, "ixx") or
            eqlIgnoreCase(ext, "cppm") or eqlIgnoreCase(ext, "inl")) return .c_cpp;
        if (eqlIgnoreCase(ext, "rs")) return .rust;
        if (eqlIgnoreCase(ext, "go")) return .go;
        if (eqlIgnoreCase(ext, "ts") or eqlIgnoreCase(ext, "tsx") or
            eqlIgnoreCase(ext, "mts") or eqlIgnoreCase(ext, "cts") or
            eqlIgnoreCase(ext, "js") or eqlIgnoreCase(ext, "jsx") or
            eqlIgnoreCase(ext, "mjs") or eqlIgnoreCase(ext, "cjs")) return .ts_js;
        if (eqlIgnoreCase(ext, "py") or eqlIgnoreCase(ext, "pyw") or eqlIgnoreCase(ext, "pyi")) return .python;
        if (eqlIgnoreCase(ext, "java") or eqlIgnoreCase(ext, "kt") or eqlIgnoreCase(ext, "kts")) return .java;
        if (eqlIgnoreCase(ext, "lua")) return .lua;
        if (eqlIgnoreCase(ext, "jsonc")) return .jsonc;
        if (eqlIgnoreCase(ext, "json") or eqlIgnoreCase(ext, "toml")) return .json;
        if (eqlIgnoreCase(ext, "svelte")) return .svelte;
        if (eqlIgnoreCase(ext, "html") or eqlIgnoreCase(ext, "htm") or
            eqlIgnoreCase(ext, "css") or eqlIgnoreCase(ext, "scss") or
            eqlIgnoreCase(ext, "less") or eqlIgnoreCase(ext, "xml") or
            eqlIgnoreCase(ext, "svg")) return .html_css;
        if (eqlIgnoreCase(ext, "md") or eqlIgnoreCase(ext, "markdown")) return .markdown;
        if (eqlIgnoreCase(ext, "sh") or eqlIgnoreCase(ext, "bash") or
            eqlIgnoreCase(ext, "zsh") or eqlIgnoreCase(ext, "ps1") or
            eqlIgnoreCase(ext, "psm1") or eqlIgnoreCase(ext, "bat") or
            eqlIgnoreCase(ext, "cmd") or eqlIgnoreCase(ext, "nu")) return .shell;
        if (eqlIgnoreCase(ext, "hlsl") or eqlIgnoreCase(ext, "fx")) return .hlsl;
        return .plain;
    }

    fn basename(path: []const u8) []const u8 {
        var i = path.len;
        while (i > 0) : (i -= 1) {
            if (path[i - 1] == '/' or path[i - 1] == '\\') return path[i..];
        }
        return path;
    }

    fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
        return std.ascii.eqlIgnoreCase(a, b);
    }
};

pub const TokenKind = enum {
    plain,
    keyword,
    type_name,
    string,
    number,
    comment,
    function,
    operator,
    punctuation,
    constant,
    attribute,
    preprocessor,
};

pub const Token = struct {
    start: u32,
    len: u32,
    kind: TokenKind,
};

pub const LexState = enum(u16) {
    normal = 0,
    block_comment = 1,
    multiline_string = 2,
    ts_template = 3,
    ts_template_expr_1 = 4,
    ts_template_expr_2 = 5,
    go_raw_string = 6,
    py_triple_double = 7,
    py_triple_single = 8,
    py_f_triple_double = 9,
    py_f_triple_single = 10,
    py_raw_triple_double = 11,
    py_raw_triple_single = 12,
    py_f_raw_triple_double = 13,
    py_f_raw_triple_single = 14,
    rust_raw_0 = 15,
    rust_raw_1 = 16,
    _,
};

pub const SyntaxCache = struct {
    states: std.ArrayList(LexState),
    dirty_from: usize,

    pub fn init() SyntaxCache {
        return .{
            .states = .empty,
            .dirty_from = 0,
        };
    }

    pub fn deinit(self: *SyntaxCache, gpa: std.mem.Allocator) void {
        self.states.deinit(gpa);
        self.* = undefined;
    }

    pub fn invalidateFrom(self: *SyntaxCache, line: usize) void {
        if (line < self.dirty_from) {
            self.states.shrinkRetainingCapacity(line);
            self.dirty_from = line;
        }
    }

    pub fn reset(self: *SyntaxCache) void {
        self.states.clearRetainingCapacity();
        self.dirty_from = 0;
    }

    pub fn stateBeforeLine(self: *const SyntaxCache, line: usize) LexState {
        if (line == 0 or line - 1 >= self.states.items.len) return .normal;
        return self.states.items[line - 1];
    }

    pub fn recordEndState(self: *SyntaxCache, gpa: std.mem.Allocator, line: usize, end_state: LexState) !void {
        std.debug.assert(self.dirty_from == line);
        try self.states.append(gpa, end_state);
        self.dirty_from += 1;
    }
};

/// Fast, zero-allocation state transition for off-screen lines.
pub fn advanceLineState(lang: Language, line: []const u8, start_state: LexState) LexState {
    return tokenizeInternal(std.heap.page_allocator, lang, line, start_state, 0, null, 0) catch .normal;
}

pub fn tokenizeLine(
    gpa: std.mem.Allocator,
    lang: Language,
    line: []const u8,
    start_state: LexState,
    out_tokens: *std.ArrayList(Token),
) !LexState {
    out_tokens.clearRetainingCapacity();
    return tokenizeInternal(gpa, lang, line, start_state, 0, out_tokens, 0);
}

fn emitToken(
    gpa: std.mem.Allocator,
    out_tokens: ?*std.ArrayList(Token),
    start: usize,
    len: usize,
    kind: TokenKind,
) !void {
    if (len == 0) return;
    const list = out_tokens orelse return;
    const s: u32 = @intCast(start);
    const l: u32 = @intCast(len);
    if (list.items.len > 0) {
        const last = &list.items[list.items.len - 1];
        if (last.kind == kind and last.start + last.len == s) {
            last.len += l;
            return;
        }
    }
    try list.append(gpa, .{ .start = s, .len = l, .kind = kind });
}

fn tokenizeInternal(
    gpa: std.mem.Allocator,
    lang: Language,
    line: []const u8,
    start_state: LexState,
    base_offset: usize,
    out_tokens: ?*std.ArrayList(Token),
    depth: u8,
) error{OutOfMemory}!LexState {
    if (lang == .svelte) return tokenizeSvelte(gpa, line, start_state, base_offset, out_tokens);
    return tokenizeCode(gpa, lang, line, start_state, base_offset, out_tokens, depth, null);
}

const SvelteExpression = struct { braces: u6, end: usize };

fn tokenizeCode(
    gpa: std.mem.Allocator,
    lang: Language,
    line: []const u8,
    start_state: LexState,
    base_offset: usize,
    out_tokens: ?*std.ArrayList(Token),
    depth: u8,
    expression: ?*SvelteExpression,
) error{OutOfMemory}!LexState {
    if (line.len == 0) return start_state;

    if (lang == .plain) {
        try emitToken(gpa, out_tokens, base_offset, line.len, .plain);
        return .normal;
    }
    if (lang == .markdown) {
        return tokenizeMarkdown(gpa, line, start_state, base_offset, out_tokens);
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
            const res = try scanStringContent(gpa, .java, line, 0, .{ .quote = '"', .triple = true }, base_offset, out_tokens, depth);
            if (!res.closed) return .multiline_string;
            i = res.next_i;
            state = .normal;
        } else if (findMultilineStringEnd(lang, line, 0)) |end_pos| {
            try emitToken(gpa, out_tokens, base_offset, end_pos, .string);
            i = end_pos;
            state = .normal;
        } else {
            try emitToken(gpa, out_tokens, base_offset, line.len, .string);
            return .multiline_string;
        }
    } else if (state == .ts_template) {
        const res = try scanTsTemplate(gpa, line, 0, base_offset, out_tokens, depth, false);
        if (res.end_state != .normal) return res.end_state;
        i = res.next_i;
        state = .normal;
    } else if (state == .go_raw_string) {
        const res = try scanStringContent(gpa, .go, line, 0, .{ .quote = '`', .raw = true, .multiline = true }, base_offset, out_tokens, depth);
        if (!res.closed) return .go_raw_string;
        i = res.next_i;
        state = .normal;
    } else if (isPyTripleState(state)) {
        const cfg = pyStateConfig(state);
        const res = try scanStringContent(gpa, .python, line, 0, cfg, base_offset, out_tokens, depth);
        if (!res.closed) return state;
        i = res.next_i;
        state = .normal;
    } else if (state == .rust_raw_0 or state == .rust_raw_1) {
        const hashes: usize = if (state == .rust_raw_1) 1 else 0;
        const res = try scanRustRawString(gpa, line, 0, hashes, base_offset, out_tokens, depth, false);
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
                    const res = try scanTsTemplate(gpa, line, i, base_offset, out_tokens, depth, false);
                    if (res.end_state != .normal) return res.end_state;
                    i = res.next_i;
                    continue;
                }
                try emitToken(gpa, out_tokens, base_offset + i, 1, .punctuation);
                i += 1;
                continue;
            }
        }

        if (expression) |expr| {
            if (ch == '{') expr.braces +|= 1;
            if (ch == '}') {
                expr.braces -= 1;
                if (expr.braces == 0) {
                    expr.end = i;
                    return .normal;
                }
            }
        }

        // Line comments
        if (hasLineCommentSlash(lang) and ch == '/' and i + 1 < line.len and line[i + 1] == '/') {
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
            if (findMultilineStringEnd(lang, line, i + 2)) |end_pos| {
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
            const res = try scanStringContent(gpa, .zig, line, i + 2, .{ .quote = 0, .raw = true, .multiline_line_only = true }, base_offset, out_tokens, depth);
            i = res.next_i;
            break;
        }

        // Block comments
        if (hasBlockCommentSlash(lang) and ch == '/' and i + 1 < line.len and line[i + 1] == '*') {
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
            if (matchPyStringPrefix(line, i)) |pfx| {
                try emitToken(gpa, out_tokens, base_offset + i, pfx.len, .keyword);
                const q_pos = i + pfx.len;
                const quote = line[q_pos];
                const is_triple = q_pos + 2 < line.len and line[q_pos + 1] == quote and line[q_pos + 2] == quote;
                const cfg = StringCfg{
                    .quote = quote,
                    .triple = is_triple,
                    .raw = pfx.is_raw,
                    .interpolated = pfx.is_f,
                    .multiline = is_triple,
                };
                const open_len: usize = if (is_triple) 3 else 1;
                try emitToken(gpa, out_tokens, base_offset + q_pos, open_len, .string);
                const res = try scanStringContent(gpa, .python, line, q_pos + open_len, cfg, base_offset, out_tokens, depth);
                if (!res.closed and is_triple) {
                    return pyTripleStateFor(quote, pfx.is_f, pfx.is_raw);
                }
                i = res.next_i;
                continue;
            }
        } else if (lang == .rust) {
            if (matchRustStringPrefix(line, i)) |rp| {
                if (rp.prefix_len > 0) {
                    try emitToken(gpa, out_tokens, base_offset + i, rp.prefix_len, .keyword);
                }
                const q_start = i + rp.prefix_len;
                if (rp.is_raw) {
                    const res = try scanRustRawString(gpa, line, q_start, rp.hashes, base_offset, out_tokens, depth, true);
                    if (!res.closed) {
                        return if (rp.hashes == 1) .rust_raw_1 else .rust_raw_0;
                    }
                    i = res.next_i;
                    continue;
                } else {
                    try emitToken(gpa, out_tokens, base_offset + q_start, 1, .string);
                    const res = try scanStringContent(gpa, .rust, line, q_start + 1, .{ .quote = '"' }, base_offset, out_tokens, depth);
                    i = res.next_i;
                    continue;
                }
            }
        } else if (lang == .c_cpp or lang == .hlsl) {
            if (matchCppCSharpStringPrefix(line, i)) |cp| {
                try emitToken(gpa, out_tokens, base_offset + i, cp.prefix_len, .keyword);
                const q_pos = i + cp.prefix_len;
                const quote = line[q_pos];
                try emitToken(gpa, out_tokens, base_offset + q_pos, 1, .string);
                const res = try scanStringContent(gpa, lang, line, q_pos + 1, .{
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
            while (i < line.len and isIdentChar(line[i])) : (i += 1) {}
            try emitToken(gpa, out_tokens, base_offset + s, i - s, .preprocessor);
            continue;
        }
        if ((lang == .zig or lang == .python or lang == .ts_js or lang == .java) and ch == '@') {
            const s = i;
            i += 1;
            while (i < line.len and isIdentChar(line[i])) : (i += 1) {}
            try emitToken(gpa, out_tokens, base_offset + s, i - s, .attribute);
            continue;
        }

        // Shell variable expansion outside strings (`$VAR`, `${VAR}`, `$(cmd)`, `$env:VAR`)
        if (lang == .shell and ch == '$') {
            const consumed = try scanShellDollar(gpa, line, i, base_offset, out_tokens, depth, false);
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
            const res = try scanStringContent(gpa, lang, line, i + 3, .{
                .quote = quote,
                .triple = true,
                .multiline = true,
            }, base_offset, out_tokens, depth);
            if (!res.closed) {
                return if (lang == .java) .multiline_string else pyTripleStateFor(quote, false, false);
            }
            i = res.next_i;
            continue;
        }

        // TS/JS template literals
        if (lang == .ts_js and ch == '`') {
            const res = try scanTsTemplate(gpa, line, i, base_offset, out_tokens, depth, true);
            if (res.end_state != .normal) return res.end_state;
            i = res.next_i;
            continue;
        }

        // Go raw strings
        if (lang == .go and ch == '`') {
            try emitToken(gpa, out_tokens, base_offset + i, 1, .string);
            const res = try scanStringContent(gpa, .go, line, i + 1, .{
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
            const res = try scanStringContent(gpa, lang, line, i + 1, .{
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
        if (isIdentStart(ch)) {
            const s = i;
            i += 1;
            while (i < line.len and isIdentChar(line[i])) : (i += 1) {}
            const kind = if (out_tokens != null) classifyWord(lang, line[s..i], line[i..]) else .plain;
            try emitToken(gpa, out_tokens, base_offset + s, i - s, kind);
            continue;
        }

        // Non-ASCII UTF-8 codepoints (keep multi-byte UTF-8 intact)
        if (ch >= 0x80) {
            const seq_len = utf8SeqLen(line, i);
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

const SvelteState = packed struct(u16) {
    mode: enum(u3) { markup, tag, script_tag, style_tag, script, style, comment } = .markup,
    quote: enum(u2) { none, single, double, unquoted } = .none,
    embedded: u3 = 0,
    braces: u6 = 0,
    expect_value: bool = false,
    // Keep packed Svelte states separate from the other languages' enum values.
    svelte: bool = true,

    fn decode(state: LexState) SvelteState {
        return if (state == .normal) .{} else @bitCast(@backingInt(state));
    }

    fn encode(self: SvelteState) LexState {
        const bits: u16 = @bitCast(self);
        return if (bits == 0x8000) .normal else @fromBackingInt(@intCast(bits));
    }
};

fn tokenizeSvelte(
    gpa: std.mem.Allocator,
    line: []const u8,
    start_state: LexState,
    base: usize,
    out: ?*std.ArrayList(Token),
) error{OutOfMemory}!LexState {
    var state = SvelteState.decode(start_state);
    var i: usize = 0;
    while (i < line.len) {
        const start = i;
        const ch = line[i];
        if (state.braces != 0) {
            var expr = SvelteExpression{ .braces = state.braces, .end = line.len - i };
            const end_state = try tokenizeCode(gpa, .ts_js, line[i..], @fromBackingInt(@intCast(state.embedded)), base + i, out, 0, &expr);
            state.embedded = @intCast(@backingInt(end_state));
            state.braces = expr.braces;
            i += expr.end;
            if (state.braces == 0) {
                try emitToken(gpa, out, base + i, 1, .operator);
                i += 1;
            }
            continue;
        }
        if (state.mode == .comment or (state.mode == .markup and std.mem.startsWith(u8, line[i..], "<!--"))) {
            const from = if (state.mode == .comment) i else i + 4;
            const close = std.mem.indexOfPos(u8, line, from, "-->");
            i = if (close) |pos| pos + 3 else line.len;
            try emitToken(gpa, out, base + start, i - start, .comment);
            state.mode = if (close == null) .comment else .markup;
            continue;
        }
        if (state.mode == .script or state.mode == .style) {
            const script = state.mode == .script;
            const close = svelteRawEnd(line, i, if (script) "</script" else "</style");
            const end = close orelse line.len;
            const end_state = try tokenizeCode(gpa, if (script) .ts_js else .html_css, line[i..end], @fromBackingInt(@intCast(state.embedded)), base + i, out, 0, null);
            i = end;
            if (close == null) {
                state.embedded = @intCast(@backingInt(end_state));
            } else {
                state = .{};
            }
            continue;
        }
        if (ch == '{') {
            i += 1;
            try emitToken(gpa, out, base + start, 1, .operator);
            if (state.mode == .markup and i < line.len and std.mem.indexOfScalar(u8, "#:/@", line[i]) != null) {
                var end = i + 1;
                while (end < line.len and isIdentChar(line[end])) : (end += 1) {}
                if (eqlAny(line[i..end], &.{
                    "#if",     "#each",   "#await", "#key", "#snippet", ":else", ":then",  ":catch",
                    "/if",     "/each",   "/await", "/key", "/snippet", "@html", "@debug", "@const",
                    "@render", "@attach",
                })) {
                    try emitToken(gpa, out, base + i, end - i, .keyword);
                    i = end;
                }
            }
            if (state.expect_value) {
                state.expect_value = false;
                state.quote = .unquoted;
            }
            state.braces = 1;
            continue;
        }
        if (state.mode == .markup) {
            const closing = ch == '<' and i + 1 < line.len and line[i + 1] == '/';
            const name_start = i + 1 + @as(usize, @intFromBool(closing));
            if (ch == '<' and name_start < line.len and isIdentStart(line[name_start])) {
                try emitToken(gpa, out, base + i, name_start - i, .punctuation);
                i = name_start + 1;
                while (i < line.len and isSvelteNameChar(line[i])) : (i += 1) {}
                const name = line[name_start..i];
                try emitToken(gpa, out, base + name_start, name.len, if (std.ascii.isUpper(name[0])) .type_name else .keyword);
                state.mode = if (!closing and std.mem.eql(u8, name, "script")) .script_tag else if (!closing and std.mem.eql(u8, name, "style")) .style_tag else .tag;
            } else {
                i += 1;
                while (i < line.len and line[i] != '<' and line[i] != '{') : (i += 1) {}
                try emitToken(gpa, out, base + start, i - start, .plain);
            }
            continue;
        }
        if (state.quote == .single or state.quote == .double) {
            const quote: u8 = if (state.quote == .single) '\'' else '"';
            while (i < line.len and line[i] != '{') {
                const done = line[i] == quote;
                i += 1;
                if (done) {
                    state.quote = .none;
                    break;
                }
            }
            try emitToken(gpa, out, base + start, i - start, .string);
            continue;
        }
        if (std.ascii.isWhitespace(ch)) {
            state.quote = .none;
            i += 1;
            while (i < line.len and std.ascii.isWhitespace(line[i])) : (i += 1) {}
            try emitToken(gpa, out, base + start, i - start, .plain);
            continue;
        }
        const self_close = ch == '/' and i + 1 < line.len and line[i + 1] == '>';
        if (ch == '>' or self_close) {
            const mode = state.mode;
            i += if (self_close) @as(usize, 2) else 1;
            try emitToken(gpa, out, base + start, i - start, .punctuation);
            state = .{};
            if (!self_close) state.mode = switch (mode) {
                .script_tag => .script,
                .style_tag => .style,
                else => .markup,
            };
            continue;
        }
        if (state.expect_value) {
            state.expect_value = false;
            state.quote = switch (ch) {
                '\'' => .single,
                '"' => .double,
                else => .unquoted,
            };
            if (state.quote != .unquoted) {
                try emitToken(gpa, out, base + i, 1, .string);
                i += 1;
                continue;
            }
        }
        if (state.quote == .unquoted) {
            i += 1;
            while (i < line.len and !std.ascii.isWhitespace(line[i]) and line[i] != '{' and line[i] != '>' and
                !(line[i] == '/' and i + 1 < line.len and line[i + 1] == '>')) : (i += 1)
            {}
            try emitToken(gpa, out, base + start, i - start, .string);
            continue;
        }
        if (ch == '=') {
            state.expect_value = true;
            try emitToken(gpa, out, base + i, 1, .operator);
            i += 1;
            continue;
        }
        i += 1;
        while (i < line.len and isSvelteNameChar(line[i])) : (i += 1) {}
        try emitToken(gpa, out, base + start, i - start, .attribute);
    }
    if (state.quote == .unquoted and state.braces == 0) state.quote = .none;
    return state.encode();
}

fn isSvelteNameChar(ch: u8) bool {
    return isIdentChar(ch) or ch == '-' or ch == ':' or ch == '.' or ch == '$';
}

fn svelteRawEnd(line: []const u8, from: usize, prefix: []const u8) ?usize {
    var i = from;
    while (std.mem.indexOfPos(u8, line, i, prefix)) |pos| {
        const next = pos + prefix.len;
        if (next == line.len or line[next] == '>' or std.ascii.isWhitespace(line[next])) return pos;
        i = next;
    }
    return null;
}

const StringCfg = struct {
    quote: u8,
    triple: bool = false,
    raw: bool = false,
    interpolated: bool = false,
    multiline: bool = false,
    multiline_line_only: bool = false,
};

const StringScanResult = struct {
    next_i: usize,
    closed: bool,
};

const TsTemplateResult = struct {
    next_i: usize,
    end_state: LexState,
};

fn isPyTripleState(s: LexState) bool {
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

fn pyTripleStateFor(quote: u8, is_f: bool, is_raw: bool) LexState {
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

fn pyStateConfig(s: LexState) StringCfg {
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

const PyPrefix = struct {
    len: usize,
    is_f: bool,
    is_raw: bool,
};

fn matchPyStringPrefix(line: []const u8, i: usize) ?PyPrefix {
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

const RustPrefix = struct {
    prefix_len: usize,
    is_raw: bool,
    hashes: usize,
};

fn matchRustStringPrefix(line: []const u8, i: usize) ?RustPrefix {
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

const CppPrefix = struct {
    prefix_len: usize,
    is_raw: bool,
    is_interp: bool,
};

fn matchCppCSharpStringPrefix(line: []const u8, i: usize) ?CppPrefix {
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

fn scanRustRawString(
    gpa: std.mem.Allocator,
    line: []const u8,
    start_pos: usize,
    hashes: usize,
    base_offset: usize,
    out_tokens: ?*std.ArrayList(Token),
    depth: u8,
    emit_open: bool,
) error{OutOfMemory}!StringScanResult {
    var i = start_pos;
    if (emit_open) {
        const open_len = @min(hashes + 1, line.len - i);
        try emitToken(gpa, out_tokens, base_offset + i, open_len, .string);
        i += open_len;
    }
    var lit_start = i;
    while (i < line.len) {
        if (line[i] == '"') {
            var k: usize = 0;
            while (k < hashes and i + 1 + k < line.len and line[i + 1 + k] == '#') : (k += 1) {}
            if (k == hashes) {
                try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
                try emitToken(gpa, out_tokens, base_offset + i, 1 + hashes, .string);
                return .{ .next_i = i + 1 + hashes, .closed = true };
            }
        }
        if (line[i] == '{') {
            if (i + 1 < line.len and line[i + 1] == '{') {
                try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
                try emitToken(gpa, out_tokens, base_offset + i, 2, .constant);
                i += 2;
                lit_start = i;
                continue;
            }
            if (matchRustPlaceholder(line, i)) |end_pos| {
                try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
                try emitRustPlaceholder(gpa, line, i, end_pos, base_offset, out_tokens, depth);
                i = end_pos;
                lit_start = i;
                continue;
            }
        }
        if (line[i] == '}' and i + 1 < line.len and line[i + 1] == '}') {
            try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
            try emitToken(gpa, out_tokens, base_offset + i, 2, .constant);
            i += 2;
            lit_start = i;
            continue;
        }
        i += utf8SeqLen(line, i);
    }
    try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
    return .{ .next_i = i, .closed = false };
}

fn scanTsTemplate(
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
            try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
            const esc_len = escapeSeqLen(line, i, .ts_js);
            try emitToken(gpa, out_tokens, base_offset + i, esc_len, .constant);
            i += esc_len;
            lit_start = i;
            continue;
        }
        if (c == '`') {
            try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
            try emitToken(gpa, out_tokens, base_offset + i, 1, .string);
            return .{ .next_i = i + 1, .end_state = .normal };
        }
        if (c == '$' and i + 1 < line.len and line[i + 1] == '{') {
            try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
            try emitToken(gpa, out_tokens, base_offset + i, 2, .operator);
            const expr_start = i + 2;
            const scan = findBalancedBraceExpr(line, expr_start, .ts_js);
            if (scan.closed) {
                const expr_slice = line[expr_start..scan.expr_end];
                if (expr_slice.len > 0 and depth < 4) {
                    _ = try tokenizeInternal(gpa, .ts_js, expr_slice, .normal, base_offset + expr_start, out_tokens, depth + 1);
                } else {
                    try emitToken(gpa, out_tokens, base_offset + expr_start, expr_slice.len, .plain);
                }
                try emitToken(gpa, out_tokens, base_offset + scan.expr_end, 1, .operator);
                i = scan.expr_end + 1;
                lit_start = i;
                continue;
            } else {
                const expr_slice = line[expr_start..line.len];
                if (expr_slice.len > 0 and depth < 4) {
                    _ = try tokenizeInternal(gpa, .ts_js, expr_slice, .normal, base_offset + expr_start, out_tokens, depth + 1);
                } else {
                    try emitToken(gpa, out_tokens, base_offset + expr_start, expr_slice.len, .plain);
                }
                const st: LexState = if (scan.open_depth >= 2) .ts_template_expr_2 else .ts_template_expr_1;
                return .{ .next_i = line.len, .end_state = st };
            }
        }
        i += utf8SeqLen(line, i);
    }
    try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
    return .{ .next_i = i, .end_state = .ts_template };
}

fn scanStringContent(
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

    while (i < line.len) {
        const c = line[i];

        // Closing delimiter check
        if (!cfg.multiline_line_only) {
            if (cfg.triple) {
                if (i + 2 < line.len and line[i] == cfg.quote and line[i + 1] == cfg.quote and line[i + 2] == cfg.quote) {
                    try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
                    try emitToken(gpa, out_tokens, base_offset + i, 3, .string);
                    return .{ .next_i = i + 3, .closed = true };
                }
            } else if (c == cfg.quote) {
                if (cfg.raw and lang == .c_cpp and i + 1 < line.len and line[i + 1] == '"') {
                    // C# verbatim "" escape
                    try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
                    try emitToken(gpa, out_tokens, base_offset + i, 2, .constant);
                    i += 2;
                    lit_start = i;
                    continue;
                }
                try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
                try emitToken(gpa, out_tokens, base_offset + i, 1, .string);
                return .{ .next_i = i + 1, .closed = true };
            }
        }

        // Backslash escapes (unless raw string)
        if (!cfg.raw and c == '\\') {
            if (lang == .java and i + 1 < line.len and line[i + 1] == '{') {
                const scan = findBalancedBraceExpr(line, i + 2, .java);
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
            try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
            const esc_len = escapeSeqLen(line, i, lang);
            try emitToken(gpa, out_tokens, base_offset + i, esc_len, .constant);
            i += esc_len;
            lit_start = i;
            continue;
        }

        // Shell double-quoted interpolation
        if (lang == .shell and !cfg.raw and c == '$') {
            try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
            const consumed = try scanShellDollar(gpa, line, i, base_offset, out_tokens, depth, true);
            if (consumed > 0) {
                i += consumed;
                lit_start = i;
                continue;
            }
        }

        // Python f-string & C# $"..." brace interpolation
        if (cfg.interpolated and (c == '{' or c == '}')) {
            if (i + 1 < line.len and line[i + 1] == c) {
                try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
                try emitToken(gpa, out_tokens, base_offset + i, 2, .constant);
                i += 2;
                lit_start = i;
                continue;
            }
            if (c == '{') {
                const end_brace = findInterpolatedCloseBrace(lang, line, i + 1, cfg.quote, cfg.triple);
                if (end_brace) |close_idx| {
                    try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
                    try emitInterpolatedBraceField(gpa, lang, line, i, close_idx, base_offset, out_tokens, depth);
                    i = close_idx + 1;
                    lit_start = i;
                    continue;
                }
            }
        }

        // Non-interpolated brace placeholders (Python .format(), Rust, Zig, C++, Java)
        if (!cfg.interpolated and (lang == .python or lang == .rust or lang == .zig or lang == .c_cpp or lang == .java)) {
            if ((c == '{' or c == '}') and i + 1 < line.len and line[i + 1] == c and (lang == .python or lang == .rust or lang == .zig or lang == .c_cpp)) {
                try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
                try emitToken(gpa, out_tokens, base_offset + i, 2, .constant);
                i += 2;
                lit_start = i;
                continue;
            }
            if (c == '{') {
                if (try checkAndEmitBracePlaceholder(gpa, lang, line, i, lit_start, base_offset, out_tokens, depth)) |next_i| {
                    i = next_i;
                    lit_start = i;
                    continue;
                }
            }
        }

        // Printf-style `%` specifiers (Python, C/C++/HLSL, Go, Java, Lua, TS/JS)
        if (c == '%' and supportsPrintf(lang)) {
            if (i + 1 < line.len and line[i + 1] == '%') {
                try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
                try emitToken(gpa, out_tokens, base_offset + i, 2, .constant);
                i += 2;
                lit_start = i;
                continue;
            }
            if (matchPrintfSpecifier(lang, line, i)) |pf| {
                try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
                if (pf.key_len > 0) {
                    try emitToken(gpa, out_tokens, base_offset + i, 2, .operator); // "%("
                    try emitToken(gpa, out_tokens, base_offset + i + 2, pf.key_len, .plain);
                    try emitToken(gpa, out_tokens, base_offset + i + 2 + pf.key_len, 1, .operator); // ")"
                    const rest_start = i + 3 + pf.key_len;
                    try emitToken(gpa, out_tokens, base_offset + rest_start, i + pf.total_len - rest_start, .attribute);
                } else {
                    try emitToken(gpa, out_tokens, base_offset + i, pf.total_len, .attribute);
                }
                i += pf.total_len;
                lit_start = i;
                continue;
            }
        }

        i += utf8SeqLen(line, i);
    }

    try emitToken(gpa, out_tokens, base_offset + lit_start, i - lit_start, .string);
    return .{ .next_i = i, .closed = !cfg.multiline };
}

fn supportsPrintf(lang: Language) bool {
    return switch (lang) {
        .python, .c_cpp, .hlsl, .go, .java, .lua, .ts_js => true,
        else => false,
    };
}

const PrintfMatch = struct {
    total_len: usize,
    key_len: usize,
};

fn matchPrintfSpecifier(lang: Language, line: []const u8, start: usize) ?PrintfMatch {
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

    // Flags (note: space flag only valid if followed by more specifier chars, never end-of-string!)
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

fn scanShellDollar(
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
                // Highlight leading variable name cleanly, then any default/modifier ops
                var v_end: usize = 0;
                if (isIdentStart(inner[0])) {
                    while (v_end < inner.len and isIdentChar(inner[v_end])) : (v_end += 1) {}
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
    if (isIdentStart(nxt)) {
        var j = start + 1;
        while (j < line.len and isIdentChar(line[j])) : (j += 1) {}
        if (j < line.len and line[j] == ':' and j + 1 < line.len and isIdentStart(line[j + 1])) {
            var k = j + 1;
            while (k < line.len and isIdentChar(line[k])) : (k += 1) {}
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

const BraceExprScan = struct {
    closed: bool,
    expr_end: usize,
    open_depth: usize,
};

fn findBalancedBraceExpr(line: []const u8, start: usize, lang: Language) BraceExprScan {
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

fn findInterpolatedCloseBrace(lang: Language, line: []const u8, start: usize, outer_quote: u8, outer_triple: bool) ?usize {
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
            // Python 3.12 allows inner quotes matching outer quote, unless unclosed. Try to track inner quote carefully:
            // If there is a matching close quote before end of line, treat as inner quote; otherwise outer string closed.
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

fn emitInterpolatedBraceField(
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

fn checkAndEmitBracePlaceholder(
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
            if (!isIdentChar(c)) return false;
        }
        p = rbr + 1;
    } else if (std.ascii.isDigit(body[0])) {
        while (p < body.len and std.ascii.isDigit(body[p])) : (p += 1) {}
    }
    if (p == body.len) return true;
    const spec = body[p..];
    // Specifier / alignment
    var si: usize = 0;
    while (si < spec.len and spec[si] != ':') : (si += 1) {
        const c = spec[si];
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '*' and c != '?' and c != '!') return false;
    }
    if (si < spec.len and spec[si] == ':') {
        // Alignment / width / precision after ':'
        for (spec[si + 1 ..]) |c| {
            if (c == '"' or c == '\'' or c == '{' or c == '}' or c == '\n' or c == '\r') return false;
        }
    }
    return true;
}

fn matchRustPlaceholder(line: []const u8, open_idx: usize) ?usize {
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
        } else if (isIdentStart(arg[0])) {
            for (arg) |c| {
                if (!isIdentChar(c)) return false;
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

fn emitRustPlaceholder(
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
            const k = classifyWord(.rust, arg, "");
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
        } else if (isIdentStart(arg[0])) {
            while (i < arg.len and isIdentChar(arg[i])) : (i += 1) {}
        } else {
            return false;
        }
        while (i < arg.len) {
            if (arg[i] == '.') {
                i += 1;
                if (i >= arg.len or !isIdentStart(arg[i])) return false;
                while (i < arg.len and isIdentChar(arg[i])) : (i += 1) {}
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
        } else if (isIdentStart(arg[i])) {
            const s = i;
            while (i < arg.len and isIdentChar(arg[i])) : (i += 1) {}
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
    return utf8SeqLen(line, i + 1) + 1;
}

fn utf8SeqLen(line: []const u8, i: usize) usize {
    if (i >= line.len) return 0;
    const b = line[i];
    if (b < 0x80) return 1;
    const sl = std.unicode.utf8ByteSequenceLength(b) catch return 1;
    return if (i + sl <= line.len) sl else 1;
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

fn hasLineCommentSlash(lang: Language) bool {
    return switch (lang) {
        .zig, .c_cpp, .rust, .go, .ts_js, .java, .hlsl, .json, .jsonc => true,
        else => false,
    };
}

fn hasBlockCommentSlash(lang: Language) bool {
    return switch (lang) {
        .c_cpp, .rust, .go, .ts_js, .java, .hlsl, .html_css, .jsonc => true,
        else => false,
    };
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

fn findMultilineStringEnd(lang: Language, line: []const u8, from: usize) ?usize {
    if (lang == .lua) {
        const pos = std.mem.indexOfPos(u8, line, from, "]]") orelse return null;
        return pos + 2;
    }
    if (lang == .java) {
        const pos = std.mem.indexOfPos(u8, line, from, "\"\"\"") orelse return null;
        return pos + 3;
    }
    if (lang == .python) {
        if (std.mem.indexOfPos(u8, line, from, "\"\"\"")) |pos| return pos + 3;
        if (std.mem.indexOfPos(u8, line, from, "'''")) |pos| return pos + 3;
        return null;
    }
    if (lang == .ts_js) {
        var i = from;
        while (i < line.len) {
            if (line[i] == '\\' and i + 1 < line.len) {
                i += 2;
                continue;
            }
            if (line[i] == '`') return i + 1;
            i += 1;
        }
    }
    return null;
}

fn isIdentStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_';
}

fn isIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn classifyWord(lang: Language, word: []const u8, rest: []const u8) TokenKind {
    if (isConstant(word)) return .constant;
    if (isKeyword(lang, word)) return .keyword;
    if (isBuiltinType(lang, word)) return .type_name;

    // Look ahead past whitespace for '(' -> function call/definition.
    var k: usize = 0;
    while (k < rest.len and (rest[k] == ' ' or rest[k] == '\t')) : (k += 1) {}
    if (k < rest.len and rest[k] == '(') return .function;

    if (word.len > 0 and std.ascii.isUpper(word[0]) and !isAllUpper(word)) return .type_name;
    if (isAllUpper(word) and word.len > 1) return .constant;
    return .plain;
}

fn isAllUpper(word: []const u8) bool {
    var has_alpha = false;
    for (word) |c| {
        if (std.ascii.isLower(c)) return false;
        if (std.ascii.isUpper(c)) has_alpha = true;
    }
    return has_alpha;
}

fn isConstant(word: []const u8) bool {
    return eqlAny(word, &.{ "true", "false", "null", "undefined", "nil", "None", "True", "False", "self", "this", "Self" });
}

fn isBuiltinType(lang: Language, word: []const u8) bool {
    return switch (lang) {
        .zig => eqlAny(word, &.{
            "u8",       "u16",  "u32",      "u64",       "u128",         "usize",
            "i8",       "i16",  "i32",      "i64",       "i128",         "isize",
            "f16",      "f32",  "f64",      "f128",      "bool",         "void",
            "noreturn", "type", "anyerror", "anyopaque", "comptime_int", "comptime_float",
        }),
        .c_cpp => eqlAny(word, &.{
            "void",    "bool",     "char",    "short",   "int",      "long",     "float",    "double",
            "signed",  "unsigned", "size_t",  "uint8_t", "uint16_t", "uint32_t", "uint64_t", "int8_t",
            "int16_t", "int32_t",  "int64_t", "auto",    "wchar_t",  "HRESULT",  "HWND",
        }),
        .rust => eqlAny(word, &.{
            "u8",  "u16", "u32",  "u64", "usize",  "i8",  "i16",    "i32",    "i64", "isize",
            "f32", "f64", "bool", "str", "String", "Vec", "Option", "Result",
        }),
        .go => eqlAny(word, &.{
            "bool", "string",  "int",     "int8",   "int16",  "int32",   "int64",
            "uint", "uint8",   "uint16",  "uint32", "uint64", "uintptr", "byte",
            "rune", "float32", "float64", "error",  "any",
        }),
        .ts_js => eqlAny(word, &.{ "string", "number", "boolean", "void", "any", "never", "unknown", "object" }),
        .python => eqlAny(word, &.{ "int", "float", "str", "bool", "list", "dict", "set", "tuple", "bytes" }),
        .java => eqlAny(word, &.{ "boolean", "byte", "char", "double", "float", "int", "long", "short", "void" }),
        .hlsl => eqlAny(word, &.{ "float", "float2", "float3", "float4", "uint", "int", "bool", "Texture2D", "SamplerState" }),
        else => false,
    };
}

fn isKeyword(lang: Language, word: []const u8) bool {
    return switch (lang) {
        .zig => eqlAny(word, &.{
            "const",  "var",   "fn",          "pub",      "return",      "if",       "else",      "while",  "for",
            "switch", "break", "continue",    "struct",   "enum",        "union",    "error",     "try",    "catch",
            "orelse", "defer", "errdefer",    "comptime", "inline",      "extern",   "export",    "packed", "usingnamespace",
            "and",    "or",    "unreachable", "test",     "threadlocal", "volatile", "allowzero", "align",  "anytype",
        }),
        .c_cpp => eqlAny(word, &.{
            "const",    "constexpr", "consteval", "static",   "inline",  "extern",   "virtual",
            "override", "final",     "struct",    "class",    "enum",    "union",    "namespace",
            "using",    "typedef",   "template",  "typename", "public",  "private",  "protected",
            "if",       "else",      "switch",    "case",     "default", "for",      "while",
            "do",       "break",     "continue",  "return",   "goto",    "sizeof",   "alignof",
            "decltype", "noexcept",  "nullptr",   "new",      "delete",  "operator", "friend",
            "explicit",
        }),
        .rust => eqlAny(word, &.{
            "fn",    "let",   "mut",      "const",  "static", "pub",   "struct", "enum",  "impl",
            "trait", "type",  "where",    "if",     "else",   "match", "for",    "in",    "while",
            "loop",  "break", "continue", "return", "use",    "mod",   "crate",  "super", "async",
            "await", "move",  "unsafe",   "ref",    "as",     "dyn",
        }),
        .go => eqlAny(word, &.{
            "package", "import", "func",     "var",    "const",  "type",  "struct",  "interface",
            "map",     "chan",   "if",       "else",   "switch", "case",  "default", "for",
            "range",   "break",  "continue", "return", "go",     "defer", "select",
        }),
        .ts_js => eqlAny(word, &.{
            "const",      "let",       "var",    "function", "return",     "if",       "else",   "switch",
            "case",       "default",   "for",    "of",       "in",         "while",    "do",     "break",
            "continue",   "import",    "export", "from",     "as",         "default",  "class",  "extends",
            "implements", "interface", "type",   "enum",     "async",      "await",    "try",    "catch",
            "finally",    "throw",     "new",    "typeof",   "instanceof", "readonly", "public", "private",
        }),
        .python => eqlAny(word, &.{
            "def",     "class",    "return",   "if",     "elif",  "else",  "for",  "in",  "while",
            "break",   "continue", "pass",     "import", "from",  "as",    "with", "try", "except",
            "finally", "raise",    "yield",    "lambda", "async", "await", "and",  "or",  "not",
            "is",      "global",   "nonlocal", "assert", "del",
        }),
        .java => eqlAny(word, &.{
            "abstract",     "assert", "break",      "case",      "catch",  "class",   "continue", "default",
            "do",           "else",   "enum",       "extends",   "final",  "finally", "for",      "if",
            "implements",   "import", "instanceof", "interface", "native", "new",     "package",  "private",
            "protected",    "public", "record",     "return",    "sealed", "static",  "super",    "switch",
            "synchronized", "throw",  "throws",     "transient", "try",    "var",     "volatile", "while",
        }),
        .lua => eqlAny(word, &.{
            "local", "function", "then",  "elseif", "else",   "if",    "end",
            "for",   "in",       "while", "do",     "repeat", "until", "return",
            "break", "and",      "or",    "not",    "goto",
        }),
        .shell => eqlAny(word, &.{
            "if",    "then", "else", "elif",     "fi",     "for",   "in",     "do",    "done",
            "while", "case", "esac", "function", "return", "local", "export", "param",
        }),
        .hlsl => eqlAny(word, &.{
            "cbuffer", "struct", "return", "if", "else", "for", "while", "register", "nointerpolation",
        }),
        else => false,
    };
}

fn eqlAny(word: []const u8, comptime list: []const []const u8) bool {
    inline for (list) |item| {
        if (std.mem.eql(u8, word, item)) return true;
    }
    return false;
}

fn expectTokenPartition(line: []const u8, tokens: []const Token) !void {
    if (line.len == 0) {
        try std.testing.expectEqual(@as(usize, 0), tokens.len);
        return;
    }
    var pos: usize = 0;
    for (tokens) |tok| {
        try std.testing.expect(tok.len > 0);
        try std.testing.expectEqual(pos, tok.start);
        pos += tok.len;
    }
    try std.testing.expectEqual(line.len, pos);
}

fn findTokenForSubstring(line: []const u8, tokens: []const Token, sub: []const u8) ?TokenKind {
    const idx = std.mem.indexOf(u8, line, sub) orelse return null;
    for (tokens) |tok| {
        if (tok.start <= idx and idx + sub.len <= tok.start + tok.len) {
            return tok.kind;
        }
    }
    return null;
}

test "Svelte highlights markup, directives and embedded code across lines" {
    try std.testing.expectEqual(Language.svelte, Language.fromPath("src/routes/+page.SVELTE"));
    const Case = struct { line: []const u8, needle: []const u8, kind: TokenKind };
    const cases = [_]Case{
        .{ .line = "<script", .needle = "script", .kind = .keyword },
        .{ .line = "  lang=\"ts\">", .needle = "lang", .kind = .attribute },
        .{ .line = "  let count: number = 0;", .needle = "number", .kind = .type_name },
        .{ .line = "</script><!-- comment", .needle = "comment", .kind = .comment },
        .{ .line = "-->{#if count > 0}", .needle = "#if", .kind = .keyword },
        .{ .line = "<Row", .needle = "Row", .kind = .type_name },
        .{ .line = "  description=\"a long {`,", .needle = "a long", .kind = .string },
        .{ .line = "  } still inside the template`}", .needle = "inside", .kind = .string },
        .{ .line = "  description continues\" onclick={() => {", .needle = "onclick", .kind = .attribute },
        .{ .line = "    count += 1; /* } not the close", .needle = "not the close", .kind = .comment },
        .{ .line = "    */ }} />", .needle = "/>", .kind = .punctuation },
        .{ .line = "{:else if false}it’s plain text{/if}", .needle = "it’s plain text", .kind = .plain },
        .{ .line = "<style>.row { opacity: 0.5; }", .needle = "0.5", .kind = .number },
        .{ .line = "</style><p>done</p>", .needle = "done", .kind = .plain },
    };
    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(std.testing.allocator);
    var state: LexState = .normal;
    for (cases) |case| {
        const next = try tokenizeLine(std.testing.allocator, .svelte, case.line, state, &tokens);
        try std.testing.expectEqual(next, advanceLineState(.svelte, case.line, state));
        state = next;
        const begin = std.mem.indexOf(u8, case.line, case.needle).?;
        var covered: usize = 0;
        var checked = false;
        for (tokens.items) |tok| {
            try std.testing.expectEqual(covered, tok.start);
            covered += tok.len;
            if (tok.start <= begin and covered >= begin + case.needle.len) {
                try std.testing.expectEqual(case.kind, tok.kind);
                checked = true;
            }
        }
        try std.testing.expectEqual(case.line.len, covered);
        try std.testing.expect(checked);
    }
    try std.testing.expectEqual(LexState.normal, state);
}

test "syntax language detection and tokenization" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(Language.zig, Language.fromPath("src\\main.zig"));
    try std.testing.expectEqual(Language.c_cpp, Language.fromPath("window.cpp"));
    try std.testing.expectEqual(Language.c_cpp, Language.fromPath("Program.cs"));
    try std.testing.expectEqual(Language.python, Language.fromPath("script.py"));
    try std.testing.expectEqual(Language.java, Language.fromPath("Main.kt"));

    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(gpa);

    const l1 = "pub fn main() void { // hi";
    const s1 = try tokenizeLine(gpa, .zig, l1, .normal, &tokens);
    try expectTokenPartition(l1, tokens.items);
    try std.testing.expectEqual(LexState.normal, s1);
    try std.testing.expectEqual(TokenKind.keyword, tokens.items[0].kind); // pub
    try std.testing.expectEqual(TokenKind.keyword, tokens.items[2].kind); // fn
    try std.testing.expectEqual(TokenKind.function, tokens.items[4].kind); // main
    try std.testing.expectEqual(TokenKind.comment, tokens.items[tokens.items.len - 1].kind);

    // Block comment state propagation across lines in C++
    const s2 = try tokenizeLine(gpa, .c_cpp, "int x = /* start", .normal, &tokens);
    try std.testing.expectEqual(LexState.block_comment, s2);
    const s3 = try tokenizeLine(gpa, .c_cpp, "still comment */ return 0;", s2, &tokens);
    try std.testing.expectEqual(LexState.normal, s3);
    try std.testing.expectEqual(TokenKind.comment, tokens.items[0].kind);
    try std.testing.expectEqual(TokenKind.keyword, tokens.items[2].kind); // return
}

test "string formatting and interpolation highlighting across languages" {
    const gpa = std.testing.allocator;
    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(gpa);

    // Python f-strings: prefix, variable, call, format spec, escapes, debug '='
    {
        const line = "msg = fr\"hi {user.name!r:.2f} {len(items)} {x=} \\n {{ok}}\"";
        const st = try tokenizeLine(gpa, .python, line, .normal, &tokens);
        try std.testing.expectEqual(LexState.normal, st);
        try expectTokenPartition(line, tokens.items);
        try std.testing.expectEqual(@as(?TokenKind, .keyword), findTokenForSubstring(line, tokens.items, "fr"));
        try std.testing.expectEqual(@as(?TokenKind, .plain), findTokenForSubstring(line, tokens.items, "user"));
        try std.testing.expectEqual(@as(?TokenKind, .plain), findTokenForSubstring(line, tokens.items, "name"));
        try std.testing.expectEqual(@as(?TokenKind, .attribute), findTokenForSubstring(line, tokens.items, "!r:.2f"));
        try std.testing.expectEqual(@as(?TokenKind, .function), findTokenForSubstring(line, tokens.items, "len"));
        try std.testing.expectEqual(@as(?TokenKind, .plain), findTokenForSubstring(line, tokens.items, "items"));
        try std.testing.expectEqual(@as(?TokenKind, .constant), findTokenForSubstring(line, tokens.items, "{{"));
    }

    // Python triple-quoted f-string across lines + .format() + %(name)d
    {
        const l1 = "s = f\"\"\"hello {who}";
        const s1 = try tokenizeLine(gpa, .python, l1, .normal, &tokens);
        try expectTokenPartition(l1, tokens.items);
        try std.testing.expectEqual(LexState.py_f_triple_double, s1);
        try std.testing.expectEqual(@as(?TokenKind, .plain), findTokenForSubstring(l1, tokens.items, "who"));

        const l2 = "years={age:02d}\"\"\"";
        const s2 = try tokenizeLine(gpa, .python, l2, s1, &tokens);
        try expectTokenPartition(l2, tokens.items);
        try std.testing.expectEqual(LexState.normal, s2);
        try std.testing.expectEqual(@as(?TokenKind, .plain), findTokenForSubstring(l2, tokens.items, "age"));
        try std.testing.expectEqual(@as(?TokenKind, .attribute), findTokenForSubstring(l2, tokens.items, ":02d"));

        const l3 = "\"{user.id:.1f}\" + \"%(key)s\"";
        _ = try tokenizeLine(gpa, .python, l3, .normal, &tokens);
        try expectTokenPartition(l3, tokens.items);
        try std.testing.expectEqual(@as(?TokenKind, .plain), findTokenForSubstring(l3, tokens.items, "user"));
        try std.testing.expectEqual(@as(?TokenKind, .plain), findTokenForSubstring(l3, tokens.items, "key"));
    }

    // TypeScript/JS template literals (single-line, nested object, and multi-line expr)
    {
        const l1 = "const t = `Hello ${user.name} ${format({";
        const s1 = try tokenizeLine(gpa, .ts_js, l1, .normal, &tokens);
        try expectTokenPartition(l1, tokens.items);
        try std.testing.expectEqual(LexState.ts_template_expr_2, s1);
        try std.testing.expectEqual(@as(?TokenKind, .plain), findTokenForSubstring(l1, tokens.items, "user"));
        try std.testing.expectEqual(@as(?TokenKind, .function), findTokenForSubstring(line_slice: {
            break :line_slice l1;
        }, tokens.items, "format"));

        const l2 = "  count: total + 1";
        const s2 = try tokenizeLine(gpa, .ts_js, l2, s1, &tokens);
        try expectTokenPartition(l2, tokens.items);
        try std.testing.expectEqual(LexState.ts_template_expr_2, s2);
        try std.testing.expectEqual(@as(?TokenKind, .number), findTokenForSubstring(l2, tokens.items, "1"));

        const l3 = "})} done!\\n`;";
        const s3 = try tokenizeLine(gpa, .ts_js, l3, s2, &tokens);
        try expectTokenPartition(l3, tokens.items);
        try std.testing.expectEqual(LexState.normal, s3);
        try std.testing.expectEqual(@as(?TokenKind, .string), findTokenForSubstring(l3, tokens.items, "done!"));
        try std.testing.expectEqual(@as(?TokenKind, .constant), findTokenForSubstring(l3, tokens.items, "\\n"));
    }

    // Shell double vs single quotes
    {
        const line = "echo \"$HOME ${USER:-guest} $(whoami)\" '$HOME'";
        _ = try tokenizeLine(gpa, .shell, line, .normal, &tokens);
        try expectTokenPartition(line, tokens.items);
        try std.testing.expectEqual(@as(?TokenKind, .plain), findTokenForSubstring(line, tokens.items, "HOME"));
        try std.testing.expectEqual(@as(?TokenKind, .plain), findTokenForSubstring(line, tokens.items, "USER"));
        try std.testing.expectEqual(@as(?TokenKind, .plain), findTokenForSubstring(line, tokens.items, "whoami"));
        try std.testing.expectEqual(@as(?TokenKind, .string), findTokenForSubstring(line, tokens.items, "'$HOME'"));
    }

    // Rust, Zig, C++/C#, Go, Java, Lua, JSON
    {
        const rs = "println!(r#\"{name} {:?} {0:.2}\"#);";
        _ = try tokenizeLine(gpa, .rust, rs, .normal, &tokens);
        try expectTokenPartition(rs, tokens.items);
        try std.testing.expectEqual(@as(?TokenKind, .plain), findTokenForSubstring(rs, tokens.items, "name"));
        try std.testing.expectEqual(@as(?TokenKind, .attribute), findTokenForSubstring(rs, tokens.items, ":?"));
        try std.testing.expectEqual(@as(?TokenKind, .number), findTokenForSubstring(rs, tokens.items, "0"));

        const zig = "std.debug.print(\"{s} {[count]d:.2} {{}}\", .{});";
        _ = try tokenizeLine(gpa, .zig, zig, .normal, &tokens);
        try expectTokenPartition(zig, tokens.items);
        const zig_s_idx = std.mem.indexOf(u8, zig, "{s}").? + 1;
        try std.testing.expectEqual(@as(?TokenKind, .attribute), findTokenForSubstring(zig[zig_s_idx..], &.{}, "") orelse blk: {
            for (tokens.items) |tok| {
                if (tok.start <= zig_s_idx and zig_s_idx < tok.start + tok.len) break :blk tok.kind;
            }
            break :blk null;
        });
        try std.testing.expectEqual(@as(?TokenKind, .attribute), findTokenForSubstring(zig, tokens.items, "d:.2"));
        try std.testing.expectEqual(@as(?TokenKind, .plain), findTokenForSubstring(zig, tokens.items, "count"));
        try std.testing.expectEqual(@as(?TokenKind, .constant), findTokenForSubstring(zig, tokens.items, "{{"));

        const cpp = "printf(\"%04d 100% sure\\n\"); auto s = $\"hi {val:x}\";";
        _ = try tokenizeLine(gpa, .c_cpp, cpp, .normal, &tokens);
        try expectTokenPartition(cpp, tokens.items);
        try std.testing.expectEqual(@as(?TokenKind, .attribute), findTokenForSubstring(cpp, tokens.items, "%04d"));
        try std.testing.expectEqual(@as(?TokenKind, .string), findTokenForSubstring(cpp, tokens.items, "100% sure"));
        try std.testing.expectEqual(@as(?TokenKind, .plain), findTokenForSubstring(cpp, tokens.items, "val"));
        try std.testing.expectEqual(@as(?TokenKind, .attribute), findTokenForSubstring(cpp, tokens.items, ":x"));

        const go = "fmt.Sprintf(`%+v %[1]d %%`, x)";
        _ = try tokenizeLine(gpa, .go, go, .normal, &tokens);
        try expectTokenPartition(go, tokens.items);
        try std.testing.expectEqual(@as(?TokenKind, .attribute), findTokenForSubstring(go, tokens.items, "%+v"));
        try std.testing.expectEqual(@as(?TokenKind, .attribute), findTokenForSubstring(go, tokens.items, "%[1]d"));
        try std.testing.expectEqual(@as(?TokenKind, .constant), findTokenForSubstring(go, tokens.items, "%%"));

        const java = "String.format(\"%1$s \\{user} $100\", a);";
        _ = try tokenizeLine(gpa, .java, java, .normal, &tokens);
        try expectTokenPartition(java, tokens.items);
        try std.testing.expectEqual(@as(?TokenKind, .attribute), findTokenForSubstring(java, tokens.items, "%1$s"));
        try std.testing.expectEqual(@as(?TokenKind, .plain), findTokenForSubstring(java, tokens.items, "user"));
        try std.testing.expectEqual(@as(?TokenKind, .string), findTokenForSubstring(java, tokens.items, "$100"));

        const json = "{\"k\": \"100% {raw}\\n\\u0041\"}";
        _ = try tokenizeLine(gpa, .json, json, .normal, &tokens);
        try expectTokenPartition(json, tokens.items);
        try std.testing.expectEqual(@as(?TokenKind, .string), findTokenForSubstring(json, tokens.items, "100% {raw}"));
        try std.testing.expectEqual(@as(?TokenKind, .constant), findTokenForSubstring(json, tokens.items, "\\u0041"));

        // UTF-8 Polish chars in code and template strings never split codepoints
        const utf8_line = "const zażółć = `gęślą ${jaźń} łąkę`;";
        _ = try tokenizeLine(gpa, .ts_js, utf8_line, .normal, &tokens);
        try expectTokenPartition(utf8_line, tokens.items);
        try std.testing.expectEqual(@as(?TokenKind, .plain), findTokenForSubstring(utf8_line, tokens.items, "jaźń"));
    }

    // advanceLineState matches tokenizeLine state transitions with zero heap allocations
    try std.testing.expectEqual(
        LexState.ts_template_expr_1,
        advanceLineState(.ts_js, "const x = `hi ${foo", .normal),
    );
}

test "JSONC colors block comments across lines and resumes highlighting after the closer" {
    const gpa = std.testing.allocator;
    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(gpa);
    const lang = Language.fromPath("settings.JSONC");
    const start = advanceLineState(lang, "{ /* documentation", .normal);
    const line = "continued */ \"enabled\": true";
    const end = try tokenizeLine(gpa, lang, line, start, &tokens);
    try expectTokenPartition(line, tokens.items);
    try std.testing.expectEqual(@as(?TokenKind, .comment), findTokenForSubstring(line, tokens.items, "continued */"));
    try std.testing.expectEqual(@as(?TokenKind, .string), findTokenForSubstring(line, tokens.items, "\"enabled\""));
    try std.testing.expectEqual(LexState.normal, end);
}
