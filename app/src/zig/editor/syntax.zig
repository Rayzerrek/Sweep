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
    json,
    html_css,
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
            .json => "JSON",
            .html_css => "HTML / CSS",
            .markdown => "Markdown",
            .shell => "Shell",
            .hlsl => "HLSL",
        };
    }

    pub fn lineCommentPrefix(self: Language) ?[]const u8 {
        return switch (self) {
            .zig, .c_cpp, .rust, .go, .ts_js, .java, .hlsl => "//",
            .python, .shell => "#",
            .plain, .json, .html_css, .markdown => null,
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
            eqlIgnoreCase(ext, "hh")) return .c_cpp;
        if (eqlIgnoreCase(ext, "rs")) return .rust;
        if (eqlIgnoreCase(ext, "go")) return .go;
        if (eqlIgnoreCase(ext, "ts") or eqlIgnoreCase(ext, "tsx") or
            eqlIgnoreCase(ext, "mts") or eqlIgnoreCase(ext, "cts") or
            eqlIgnoreCase(ext, "js") or eqlIgnoreCase(ext, "jsx") or
            eqlIgnoreCase(ext, "mjs") or eqlIgnoreCase(ext, "cjs")) return .ts_js;
        if (eqlIgnoreCase(ext, "py") or eqlIgnoreCase(ext, "pyw") or eqlIgnoreCase(ext, "pyi")) return .python;
        if (eqlIgnoreCase(ext, "java")) return .java;
        if (eqlIgnoreCase(ext, "json") or eqlIgnoreCase(ext, "jsonc") or eqlIgnoreCase(ext, "toml")) return .json;
        if (eqlIgnoreCase(ext, "html") or eqlIgnoreCase(ext, "htm") or
            eqlIgnoreCase(ext, "css") or eqlIgnoreCase(ext, "scss") or
            eqlIgnoreCase(ext, "xml") or eqlIgnoreCase(ext, "svg")) return .html_css;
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

pub const LexState = enum(u8) {
    normal = 0,
    block_comment = 1,
    multiline_string = 2,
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
            self.dirty_from = line;
        }
    }

    pub fn reset(self: *SyntaxCache) void {
        self.states.clearRetainingCapacity();
        self.dirty_from = 0;
    }

    pub fn ensureLineCount(self: *SyntaxCache, gpa: std.mem.Allocator, count: usize) !void {
        if (self.states.items.len < count) {
            const old = self.states.items.len;
            try self.states.resize(gpa, count);
            for (old..count) |i| self.states.items[i] = .normal;
        } else if (self.states.items.len > count) {
            self.states.items.len = count;
        }
    }

    pub fn stateBeforeLine(self: *const SyntaxCache, line: usize) LexState {
        if (line == 0 or line - 1 >= self.states.items.len) return .normal;
        return self.states.items[line - 1];
    }

    pub fn recordEndState(self: *SyntaxCache, gpa: std.mem.Allocator, line: usize, end_state: LexState) !void {
        if (line >= self.states.items.len) {
            try self.ensureLineCount(gpa, line + 1);
        }
        const prev = self.states.items[line];
        self.states.items[line] = end_state;
        if (self.dirty_from == line) {
            self.dirty_from = line + 1;
        } else if (prev == end_state and self.dirty_from > line) {
            // Convergence reached.
        }
    }
};

pub fn tokenizeLine(
    gpa: std.mem.Allocator,
    lang: Language,
    line: []const u8,
    start_state: LexState,
    out_tokens: *std.ArrayList(Token),
) !LexState {
    out_tokens.clearRetainingCapacity();
    if (line.len == 0) return start_state;

    if (lang == .plain) {
        try out_tokens.append(gpa, .{ .start = 0, .len = @intCast(line.len), .kind = .plain });
        return .normal;
    }
    if (lang == .markdown) {
        return tokenizeMarkdown(gpa, line, start_state, out_tokens);
    }

    var state = start_state;
    var i: usize = 0;

    if (state == .block_comment) {
        if (findBlockCommentEnd(lang, line, 0)) |end_pos| {
            try out_tokens.append(gpa, .{ .start = 0, .len = @intCast(end_pos), .kind = .comment });
            i = end_pos;
            state = .normal;
        } else {
            try out_tokens.append(gpa, .{ .start = 0, .len = @intCast(line.len), .kind = .comment });
            return .block_comment;
        }
    } else if (state == .multiline_string) {
        if (findMultilineStringEnd(lang, line, 0)) |end_pos| {
            try out_tokens.append(gpa, .{ .start = 0, .len = @intCast(end_pos), .kind = .string });
            i = end_pos;
            state = .normal;
        } else {
            try out_tokens.append(gpa, .{ .start = 0, .len = @intCast(line.len), .kind = .string });
            return .multiline_string;
        }
    }

    while (i < line.len) {
        const ch = line[i];

        if (ch == ' ' or ch == '\t') {
            const s = i;
            while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
            try out_tokens.append(gpa, .{ .start = @intCast(s), .len = @intCast(i - s), .kind = .plain });
            continue;
        }

        // Line comments
        if (hasLineCommentSlash(lang) and ch == '/' and i + 1 < line.len and line[i + 1] == '/') {
            try out_tokens.append(gpa, .{ .start = @intCast(i), .len = @intCast(line.len - i), .kind = .comment });
            break;
        }
        if ((lang == .python or lang == .shell) and ch == '#') {
            try out_tokens.append(gpa, .{ .start = @intCast(i), .len = @intCast(line.len - i), .kind = .comment });
            break;
        }
        if (lang == .zig and ch == '\\' and i + 1 < line.len and line[i + 1] == '\\') {
            try out_tokens.append(gpa, .{ .start = @intCast(i), .len = @intCast(line.len - i), .kind = .string });
            break;
        }

        // Block comments
        if (hasBlockCommentSlash(lang) and ch == '/' and i + 1 < line.len and line[i + 1] == '*') {
            if (findBlockCommentEnd(lang, line, i + 2)) |end_pos| {
                try out_tokens.append(gpa, .{ .start = @intCast(i), .len = @intCast(end_pos - i), .kind = .comment });
                i = end_pos;
                continue;
            } else {
                try out_tokens.append(gpa, .{ .start = @intCast(i), .len = @intCast(line.len - i), .kind = .comment });
                return .block_comment;
            }
        }
        if (lang == .html_css and ch == '<' and i + 3 < line.len and std.mem.eql(u8, line[i .. i + 4], "<!--")) {
            if (findBlockCommentEnd(lang, line, i + 4)) |end_pos| {
                try out_tokens.append(gpa, .{ .start = @intCast(i), .len = @intCast(end_pos - i), .kind = .comment });
                i = end_pos;
                continue;
            } else {
                try out_tokens.append(gpa, .{ .start = @intCast(i), .len = @intCast(line.len - i), .kind = .comment });
                return .block_comment;
            }
        }

        // Preprocessor / attributes
        if ((lang == .c_cpp or lang == .hlsl) and ch == '#') {
            const s = i;
            i += 1;
            while (i < line.len and isIdentChar(line[i])) : (i += 1) {}
            try out_tokens.append(gpa, .{ .start = @intCast(s), .len = @intCast(i - s), .kind = .preprocessor });
            continue;
        }
        if ((lang == .zig or lang == .python or lang == .ts_js or lang == .java) and ch == '@') {
            const s = i;
            i += 1;
            while (i < line.len and isIdentChar(line[i])) : (i += 1) {}
            try out_tokens.append(gpa, .{ .start = @intCast(s), .len = @intCast(i - s), .kind = .attribute });
            continue;
        }

        // Python triple-quoted strings and Java text blocks
        if ((lang == .python or lang == .java) and i + 2 < line.len and
            (std.mem.eql(u8, line[i .. i + 3], "\"\"\"") or
                (lang == .python and std.mem.eql(u8, line[i .. i + 3], "'''"))))
        {
            const quote_seq = line[i .. i + 3];
            if (std.mem.indexOfPos(u8, line, i + 3, quote_seq)) |close_pos| {
                const end_pos = close_pos + 3;
                try out_tokens.append(gpa, .{ .start = @intCast(i), .len = @intCast(end_pos - i), .kind = .string });
                i = end_pos;
                continue;
            } else {
                try out_tokens.append(gpa, .{ .start = @intCast(i), .len = @intCast(line.len - i), .kind = .string });
                return .multiline_string;
            }
        }

        // Strings & char literals
        if (ch == '"' or ch == '\'' or (lang == .ts_js and ch == '`')) {
            const quote = ch;
            const s = i;
            i += 1;
            while (i < line.len) {
                if (line[i] == '\\' and i + 1 < line.len) {
                    i += 2;
                    continue;
                }
                if (line[i] == quote) {
                    i += 1;
                    break;
                }
                i += 1;
            }
            if (quote == '`' and (i == line.len and line[i - 1] != '`')) {
                try out_tokens.append(gpa, .{ .start = @intCast(s), .len = @intCast(i - s), .kind = .string });
                return .multiline_string;
            }
            try out_tokens.append(gpa, .{ .start = @intCast(s), .len = @intCast(i - s), .kind = .string });
            continue;
        }

        // Numbers
        if (std.ascii.isDigit(ch) or (ch == '.' and i + 1 < line.len and std.ascii.isDigit(line[i + 1]))) {
            const s = i;
            i += 1;
            while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '_' or line[i] == '.')) : (i += 1) {}
            try out_tokens.append(gpa, .{ .start = @intCast(s), .len = @intCast(i - s), .kind = .number });
            continue;
        }

        // Identifiers / Keywords / Types / Functions
        if (isIdentStart(ch)) {
            const s = i;
            i += 1;
            while (i < line.len and isIdentChar(line[i])) : (i += 1) {}
            const word = line[s..i];
            const kind = classifyWord(lang, word, line[i..]);
            try out_tokens.append(gpa, .{ .start = @intCast(s), .len = @intCast(i - s), .kind = kind });
            continue;
        }

        // Operators vs punctuation
        const kind: TokenKind = switch (ch) {
            '(', ')', '{', '}', '[', ']', ',', ';', ':' => .punctuation,
            else => .operator,
        };
        try out_tokens.append(gpa, .{ .start = @intCast(i), .len = 1, .kind = kind });
        i += 1;
    }

    return .normal;
}

fn tokenizeMarkdown(
    gpa: std.mem.Allocator,
    line: []const u8,
    start_state: LexState,
    out_tokens: *std.ArrayList(Token),
) !LexState {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (std.mem.startsWith(u8, trimmed, "```")) {
        try out_tokens.append(gpa, .{ .start = 0, .len = @intCast(line.len), .kind = .attribute });
        return if (start_state == .multiline_string) .normal else .multiline_string;
    }
    if (start_state == .multiline_string) {
        try out_tokens.append(gpa, .{ .start = 0, .len = @intCast(line.len), .kind = .string });
        return .multiline_string;
    }
    if (trimmed.len > 0 and trimmed[0] == '#') {
        try out_tokens.append(gpa, .{ .start = 0, .len = @intCast(line.len), .kind = .keyword });
        return .normal;
    }
    if (trimmed.len > 0 and (trimmed[0] == '>' or std.mem.startsWith(u8, trimmed, "- ") or std.mem.startsWith(u8, trimmed, "* "))) {
        try out_tokens.append(gpa, .{ .start = 0, .len = @intCast(line.len), .kind = .function });
        return .normal;
    }
    try out_tokens.append(gpa, .{ .start = 0, .len = @intCast(line.len), .kind = .plain });
    return .normal;
}

fn hasLineCommentSlash(lang: Language) bool {
    return switch (lang) {
        .zig, .c_cpp, .rust, .go, .ts_js, .java, .hlsl, .json => true,
        else => false,
    };
}

fn hasBlockCommentSlash(lang: Language) bool {
    return switch (lang) {
        .c_cpp, .rust, .go, .ts_js, .java, .hlsl, .html_css => true,
        else => false,
    };
}

fn findBlockCommentEnd(lang: Language, line: []const u8, from: usize) ?usize {
    if (lang == .html_css) {
        if (std.mem.indexOfPos(u8, line, from, "-->")) |pos| return pos + 3;
        if (std.mem.indexOfPos(u8, line, from, "*/")) |pos| return pos + 2;
        return null;
    }
    if (std.mem.indexOfPos(u8, line, from, "*/")) |pos| return pos + 2;
    return null;
}

fn findMultilineStringEnd(lang: Language, line: []const u8, from: usize) ?usize {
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

test "syntax language detection and tokenization" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(Language.zig, Language.fromPath("src\\main.zig"));
    try std.testing.expectEqual(Language.c_cpp, Language.fromPath("window.cpp"));
    try std.testing.expectEqual(Language.python, Language.fromPath("script.py"));

    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(gpa);

    const s1 = try tokenizeLine(gpa, .zig, "pub fn main() void { // hi", .normal, &tokens);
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
