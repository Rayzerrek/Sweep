const std = @import("std");
const syntax = @import("../syntax.zig");
const Language = syntax.Language;
const TokenKind = syntax.TokenKind;

/// Lookup map using `std.StaticStringMap(void)` for O(1) length-indexed keyword matching.
fn wordSet(comptime words: []const []const u8) std.StaticStringMap(void) {
    comptime var kvs: [words.len]struct { []const u8 } = undefined;
    inline for (words, 0..) |w, i| {
        kvs[i] = .{w};
    }
    return std.StaticStringMap(void).initComptime(kvs);
}

const constants = wordSet(&.{
    "true", "false", "null", "undefined", "nil", "None", "True", "False", "self", "this", "Self",
});

pub const svelte_directives = wordSet(&.{
    "#if",     "#each",   "#await", "#key", "#snippet", ":else", ":then",  ":catch",
    "/if",     "/each",   "/await", "/key", "/snippet", "@html", "@debug", "@const",
    "@render", "@attach",
});

const zig_types = wordSet(&.{
    "u8",       "u16",  "u32",      "u64",       "u128",         "usize",
    "i8",       "i16",  "i32",      "i64",       "i128",         "isize",
    "f16",      "f32",  "f64",      "f128",      "bool",         "void",
    "noreturn", "type", "anyerror", "anyopaque", "comptime_int", "comptime_float",
});

const c_cpp_types = wordSet(&.{
    "void",    "bool",     "char",    "short",   "int",      "long",     "float",    "double",
    "signed",  "unsigned", "size_t",  "uint8_t", "uint16_t", "uint32_t", "uint64_t", "int8_t",
    "int16_t", "int32_t",  "int64_t", "auto",    "wchar_t",  "HRESULT",  "HWND",
});

const rust_types = wordSet(&.{
    "u8",  "u16", "u32",  "u64", "usize",  "i8",  "i16",    "i32",    "i64", "isize",
    "f32", "f64", "bool", "str", "String", "Vec", "Option", "Result",
});

const go_types = wordSet(&.{
    "bool", "string",  "int",     "int8",   "int16",  "int32",   "int64",
    "uint", "uint8",   "uint16",  "uint32", "uint64", "uintptr", "byte",
    "rune", "float32", "float64", "error",  "any",
});

const ts_js_types = wordSet(&.{
    "string", "number", "boolean", "void", "any", "never", "unknown", "object",
});

const python_types = wordSet(&.{
    "int", "float", "str", "bool", "list", "dict", "set", "tuple", "bytes",
});

const java_types = wordSet(&.{
    "boolean", "byte", "char", "double", "float", "int", "long", "short", "void",
});

const hlsl_types = wordSet(&.{
    "float", "float2", "float3", "float4", "uint", "int", "bool", "Texture2D", "SamplerState",
});

const zig_keywords = wordSet(&.{
    "const",  "var",   "fn",          "pub",      "return",      "if",       "else",      "while",  "for",
    "switch", "break", "continue",    "struct",   "enum",        "union",    "error",     "try",    "catch",
    "orelse", "defer", "errdefer",    "comptime", "inline",      "extern",   "export",    "packed", "usingnamespace",
    "and",    "or",    "unreachable", "test",     "threadlocal", "volatile", "allowzero", "align",  "anytype",
});

const c_cpp_keywords = wordSet(&.{
    "const",    "constexpr", "consteval", "static",   "inline",  "extern",   "virtual",
    "override", "final",     "struct",    "class",    "enum",    "union",    "namespace",
    "using",    "typedef",   "template",  "typename", "public",  "private",  "protected",
    "if",       "else",      "switch",    "case",     "default", "for",      "while",
    "do",       "break",     "continue",  "return",   "goto",    "sizeof",   "alignof",
    "decltype", "noexcept",  "nullptr",   "new",      "delete",  "operator", "friend",
    "explicit",
});

const rust_keywords = wordSet(&.{
    "fn",    "let",   "mut",      "const",  "static", "pub",   "struct", "enum",  "impl",
    "trait", "type",  "where",    "if",     "else",   "match", "for",    "in",    "while",
    "loop",  "break", "continue", "return", "use",    "mod",   "crate",  "super", "async",
    "await", "move",  "unsafe",   "ref",    "as",     "dyn",
});

const go_keywords = wordSet(&.{
    "package", "import", "func",     "var",    "const",  "type",  "struct",  "interface",
    "map",     "chan",   "if",       "else",   "switch", "case",  "default", "for",
    "range",   "break",  "continue", "return", "go",     "defer", "select",
});

const ts_js_keywords = wordSet(&.{
    "const",     "let",     "var",    "function",   "return",   "if",     "else",    "switch",
    "case",      "default", "for",    "of",         "in",       "while",  "do",      "break",
    "continue",  "import",  "export", "from",       "as",       "class",  "extends", "implements",
    "interface", "type",    "enum",   "async",      "await",    "try",    "catch",   "finally",
    "throw",     "new",     "typeof", "instanceof", "readonly", "public", "private",
});

const python_keywords = wordSet(&.{
    "def",     "class",    "return",   "if",     "elif",  "else",  "for",  "in",  "while",
    "break",   "continue", "pass",     "import", "from",  "as",    "with", "try", "except",
    "finally", "raise",    "yield",    "lambda", "async", "await", "and",  "or",  "not",
    "is",      "global",   "nonlocal", "assert", "del",
});

const java_keywords = wordSet(&.{
    "abstract",     "assert", "break",      "case",      "catch",  "class",   "continue", "default",
    "do",           "else",   "enum",       "extends",   "final",  "finally", "for",      "if",
    "implements",   "import", "instanceof", "interface", "native", "new",     "package",  "private",
    "protected",    "public", "record",     "return",    "sealed", "static",  "super",    "switch",
    "synchronized", "throw",  "throws",     "transient", "try",    "var",     "volatile", "while",
});

const lua_keywords = wordSet(&.{
    "local", "function", "then",  "elseif", "else",   "if",    "end",
    "for",   "in",       "while", "do",     "repeat", "until", "return",
    "break", "and",      "or",    "not",    "goto",
});

const shell_keywords = wordSet(&.{
    "if",    "then", "else", "elif",     "fi",     "for",   "in",     "do",    "done",
    "while", "case", "esac", "function", "return", "local", "export", "param",
});

const hlsl_keywords = wordSet(&.{
    "cbuffer", "struct", "return", "if", "else", "for", "while", "register", "nointerpolation",
});

pub fn isIdentStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_';
}

pub fn isIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

pub fn utf8SeqLen(line: []const u8, i: usize) usize {
    if (i >= line.len) return 0;
    const b = line[i];
    if (b < 0x80) return 1;
    const sl = std.unicode.utf8ByteSequenceLength(b) catch return 1;
    return if (i + sl <= line.len) sl else 1;
}

pub fn classifyWord(lang: Language, word: []const u8, rest: []const u8) TokenKind {
    if (constants.has(word)) return .constant;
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

fn isBuiltinType(lang: Language, word: []const u8) bool {
    return switch (lang) {
        .zig => zig_types.has(word),
        .c_cpp => c_cpp_types.has(word),
        .rust => rust_types.has(word),
        .go => go_types.has(word),
        .ts_js => ts_js_types.has(word),
        .python => python_types.has(word),
        .java => java_types.has(word),
        .hlsl => hlsl_types.has(word),
        else => false,
    };
}

fn isKeyword(lang: Language, word: []const u8) bool {
    return switch (lang) {
        .zig => zig_keywords.has(word),
        .c_cpp => c_cpp_keywords.has(word),
        .rust => rust_keywords.has(word),
        .go => go_keywords.has(word),
        .ts_js => ts_js_keywords.has(word),
        .python => python_keywords.has(word),
        .java => java_keywords.has(word),
        .lua => lua_keywords.has(word),
        .shell => shell_keywords.has(word),
        .hlsl => hlsl_keywords.has(word),
        else => false,
    };
}
