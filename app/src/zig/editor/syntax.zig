const std = @import("std");
const code = @import("syntax/code.zig");
const svelte = @import("syntax/svelte.zig");

const ext_map = std.StaticStringMap(Language).initComptime(.{
    .{ "zig", .zig },
    .{ "zon", .zig },
    .{ "c", .c_cpp },
    .{ "h", .c_cpp },
    .{ "cpp", .c_cpp },
    .{ "hpp", .c_cpp },
    .{ "cc", .c_cpp },
    .{ "cxx", .c_cpp },
    .{ "hh", .c_cpp },
    .{ "cs", .c_cpp },
    .{ "ipp", .c_cpp },
    .{ "ixx", .c_cpp },
    .{ "cppm", .c_cpp },
    .{ "inl", .c_cpp },
    .{ "rs", .rust },
    .{ "go", .go },
    .{ "ts", .ts_js },
    .{ "tsx", .ts_js },
    .{ "mts", .ts_js },
    .{ "cts", .ts_js },
    .{ "js", .ts_js },
    .{ "jsx", .ts_js },
    .{ "mjs", .ts_js },
    .{ "cjs", .ts_js },
    .{ "py", .python },
    .{ "pyw", .python },
    .{ "pyi", .python },
    .{ "java", .java },
    .{ "kt", .java },
    .{ "kts", .java },
    .{ "lua", .lua },
    .{ "jsonc", .jsonc },
    .{ "json", .json },
    .{ "toml", .json },
    .{ "svelte", .svelte },
    .{ "html", .html_css },
    .{ "htm", .html_css },
    .{ "css", .html_css },
    .{ "scss", .html_css },
    .{ "less", .html_css },
    .{ "xml", .html_css },
    .{ "svg", .html_css },
    .{ "md", .markdown },
    .{ "markdown", .markdown },
    .{ "sh", .shell },
    .{ "bash", .shell },
    .{ "zsh", .shell },
    .{ "ps1", .shell },
    .{ "psm1", .shell },
    .{ "bat", .shell },
    .{ "cmd", .shell },
    .{ "nu", .shell },
    .{ "hlsl", .hlsl },
    .{ "fx", .hlsl },
});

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

    pub fn lineCommentPrefix(self: Language) ?[]const u8 {
        return switch (self) {
            .zig, .c_cpp, .rust, .go, .ts_js, .java, .hlsl, .jsonc => "//",
            .python, .shell => "#",
            .lua => "--",
            .plain, .json, .html_css, .svelte, .markdown => null,
        };
    }

    pub fn hasSlashLineComment(self: Language) bool {
        return switch (self) {
            .zig, .c_cpp, .rust, .go, .ts_js, .java, .hlsl, .json, .jsonc => true,
            else => false,
        };
    }

    pub fn hasSlashBlockComment(self: Language) bool {
        return switch (self) {
            .c_cpp, .rust, .go, .ts_js, .java, .hlsl, .html_css, .jsonc => true,
            else => false,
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
        const base = std.fs.path.basenameWindows(path);
        if (std.ascii.eqlIgnoreCase(base, "Dockerfile") or std.ascii.eqlIgnoreCase(base, "Makefile")) return .shell;
        const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return .plain;
        const ext = base[dot + 1 ..];
        if (ext.len == 0 or ext.len > 16) return .plain;
        var lower: [16]u8 = undefined;
        for (ext, 0..) |c, idx| lower[idx] = std.ascii.toLower(c);
        return ext_map.get(lower[0..ext.len]) orelse .plain;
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

pub const SvelteStop = struct {
    braces: u6 = 0,
    close_tag: ?[]const u8 = null,
    end: usize,
    matched: bool = false,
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

pub fn emitToken(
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

pub fn tokenizeInternal(
    gpa: std.mem.Allocator,
    lang: Language,
    line: []const u8,
    start_state: LexState,
    base_offset: usize,
    out_tokens: ?*std.ArrayList(Token),
    depth: u8,
) error{OutOfMemory}!LexState {
    if (lang == .svelte) return svelte.tokenize(gpa, line, start_state, base_offset, out_tokens);
    return code.tokenize(gpa, lang, line, start_state, base_offset, out_tokens, depth, null);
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
    try std.testing.expectEqual(TokenKind.keyword, tokens.items[0].kind);
    try std.testing.expectEqual(TokenKind.keyword, tokens.items[2].kind);
    try std.testing.expectEqual(TokenKind.function, tokens.items[4].kind);
    try std.testing.expectEqual(TokenKind.comment, tokens.items[tokens.items.len - 1].kind);

    const s2 = try tokenizeLine(gpa, .c_cpp, "int x = /* start", .normal, &tokens);
    try std.testing.expectEqual(LexState.block_comment, s2);
    const s3 = try tokenizeLine(gpa, .c_cpp, "still comment */ return 0;", s2, &tokens);
    try std.testing.expectEqual(LexState.normal, s3);
    try std.testing.expectEqual(TokenKind.comment, tokens.items[0].kind);
    try std.testing.expectEqual(TokenKind.keyword, tokens.items[2].kind);
}

test "string formatting and interpolation highlighting across languages" {
    const gpa = std.testing.allocator;
    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(gpa);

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

    {
        const l1 = "const t = `Hello ${user.name} ${format({";
        const s1 = try tokenizeLine(gpa, .ts_js, l1, .normal, &tokens);
        try expectTokenPartition(l1, tokens.items);
        try std.testing.expectEqual(LexState.ts_template_expr_2, s1);
        try std.testing.expectEqual(@as(?TokenKind, .plain), findTokenForSubstring(l1, tokens.items, "user"));
        try std.testing.expectEqual(@as(?TokenKind, .function), findTokenForSubstring(l1, tokens.items, "format"));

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

    {
        const line = "echo \"$HOME ${USER:-guest} $(whoami)\" '$HOME'";
        _ = try tokenizeLine(gpa, .shell, line, .normal, &tokens);
        try expectTokenPartition(line, tokens.items);
        try std.testing.expectEqual(@as(?TokenKind, .plain), findTokenForSubstring(line, tokens.items, "HOME"));
        try std.testing.expectEqual(@as(?TokenKind, .plain), findTokenForSubstring(line, tokens.items, "USER"));
        try std.testing.expectEqual(@as(?TokenKind, .plain), findTokenForSubstring(line, tokens.items, "whoami"));
        try std.testing.expectEqual(@as(?TokenKind, .string), findTokenForSubstring(line, tokens.items, "'$HOME'"));
    }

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
        try std.testing.expectEqual(@as(?TokenKind, .attribute), blk: {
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

        const utf8_line = "const zażółć = `gęślą ${jaźń} łąkę`;";
        _ = try tokenizeLine(gpa, .ts_js, utf8_line, .normal, &tokens);
        try expectTokenPartition(utf8_line, tokens.items);
        try std.testing.expectEqual(@as(?TokenKind, .plain), findTokenForSubstring(utf8_line, tokens.items, "jaźń"));
    }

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

test "Svelte ignores closing script/style tags inside embedded strings and comments" {
    const gpa = std.testing.allocator;
    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(gpa);

    var state = advanceLineState(.svelte, "<script>", .normal);
    const l1 = "const a = \"</script>\"; // </script>";
    state = try tokenizeLine(gpa, .svelte, l1, state, &tokens);
    try expectTokenPartition(l1, tokens.items);
    try std.testing.expectEqual(@as(?TokenKind, .keyword), findTokenForSubstring(l1, tokens.items, "const"));
    try std.testing.expectEqual(@as(?TokenKind, .string), findTokenForSubstring(l1, tokens.items, "\"</script>\""));
    try std.testing.expectEqual(@as(?TokenKind, .comment), findTokenForSubstring(l1, tokens.items, "// </script>"));

    // Still in script mode on the next line until a real closing tag outside strings/comments.
    const l2 = "const b = 1; /* </script> */ </script><div>";
    state = try tokenizeLine(gpa, .svelte, l2, state, &tokens);
    try expectTokenPartition(l2, tokens.items);
    try std.testing.expectEqual(@as(?TokenKind, .keyword), findTokenForSubstring(l2, tokens.items, "const"));
    try std.testing.expectEqual(@as(?TokenKind, .comment), findTokenForSubstring(l2, tokens.items, "/* </script> */"));
    try std.testing.expectEqual(@as(?TokenKind, .keyword), findTokenForSubstring(l2, tokens.items, "div"));
    try std.testing.expectEqual(LexState.normal, state);

    state = advanceLineState(.svelte, "<style>", .normal);
    const s1 = "/* </style> */ .a { content: \"</style>\"; } </style><p>";
    state = try tokenizeLine(gpa, .svelte, s1, state, &tokens);
    try expectTokenPartition(s1, tokens.items);
    try std.testing.expectEqual(@as(?TokenKind, .comment), findTokenForSubstring(s1, tokens.items, "/* </style> */"));
    try std.testing.expectEqual(@as(?TokenKind, .string), findTokenForSubstring(s1, tokens.items, "\"</style>\""));
    try std.testing.expectEqual(@as(?TokenKind, .keyword), findTokenForSubstring(s1, tokens.items, "p"));
    try std.testing.expectEqual(LexState.normal, state);
}

test "advanceLineState matches tokenizeLine across languages and multiline constructs" {
    const gpa = std.testing.allocator;
    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(gpa);

    const Case = struct { lang: Language, lines: []const []const u8 };
    const cases = [_]Case{
        .{ .lang = .ts_js, .lines = &.{
            "const a = 1; // /* not block",
            "/* block start",
            "still block */ const t = `hello ${foo({",
            "  x: \"}\" + 1 // keep template expr depth",
            "})} done`;",
            "const s = \"escaped \\\" quote\"; /* open",
            "closed */",
        } },
        .{ .lang = .python, .lines = &.{
            "x = fr\"\"\"hello {name}",
            "world {age:02d}\"\"\" # comment \"\"\"",
            "y = \"\"\"unclosed",
            "\"\"\" + 'ok'",
            "z = bar\"not_raw\\\"\"",
        } },
        .{ .lang = .rust, .lines = &.{
            "let s = r#\"hello \"world\"",
            "still raw\"#; /* block",
            "end */ let b = r\"plain raw\";",
            "let c = \"escaped \\\" quote\";",
        } },
        .{ .lang = .go, .lines = &.{
            "s := `raw line 1",
            "raw line 2` + \"str\" /* open",
            "close */ // end",
        } },
        .{ .lang = .java, .lines = &.{
            "String s = \"\"\"line 1",
            "line 2\"\"\"; /* block",
            "end */",
        } },
        .{ .lang = .c_cpp, .lines = &.{
            "const char* s = \"hi \\\" // /*\";",
            "const char* m = FOO_BAR\"hello \\\" /* not block\";",
            "/* start",
            "end */ auto t = $\"val={x}\";",
        } },
        .{ .lang = .jsonc, .lines = &.{
            "{ /* doc",
            "continued */ \"key\": \"/* not comment */\" }",
        } },
    };

    for (cases) |case| {
        var tok_state: LexState = .normal;
        var fast_state: LexState = .normal;
        for (case.lines) |line| {
            const expected = try tokenizeLine(gpa, case.lang, line, tok_state, &tokens);
            const got = advanceLineState(case.lang, line, fast_state);
            try std.testing.expectEqual(expected, got);
            tok_state = expected;
            fast_state = got;
        }
    }
}
