const std = @import("std");
const syntax = @import("../syntax.zig");
const keywords = @import("keywords.zig");
const code = @import("code.zig");

const Token = syntax.Token;
const LexState = syntax.LexState;
const SvelteStop = syntax.SvelteStop;
const emitToken = syntax.emitToken;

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

pub fn tokenize(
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
            var stop = SvelteStop{ .braces = state.braces, .end = line.len - i };
            const end_state = try code.tokenize(gpa, .ts_js, line[i..], @fromBackingInt(@intCast(state.embedded)), base + i, out, 0, &stop);
            state.embedded = @intCast(@backingInt(end_state));
            state.braces = stop.braces;
            i += stop.end;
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
            var stop = SvelteStop{
                .close_tag = if (script) "</script" else "</style",
                .end = line.len - i,
            };
            const end_state = try code.tokenize(gpa, if (script) .ts_js else .html_css, line[i..], @fromBackingInt(@intCast(state.embedded)), base + i, out, 0, &stop);
            i += stop.end;
            if (stop.matched) {
                state = .{};
            } else {
                state.embedded = @intCast(@backingInt(end_state));
            }
            continue;
        }
        if (ch == '{') {
            i += 1;
            try emitToken(gpa, out, base + start, 1, .operator);
            if (state.mode == .markup and i < line.len and std.mem.indexOfScalar(u8, "#:/@", line[i]) != null) {
                var end = i + 1;
                while (end < line.len and keywords.isIdentChar(line[end])) : (end += 1) {}
                if (keywords.svelte_directives.has(line[i..end])) {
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
            if (ch == '<' and name_start < line.len and keywords.isIdentStart(line[name_start])) {
                try emitToken(gpa, out, base + i, name_start - i, .punctuation);
                i = name_start + 1;
                while (i < line.len and isNameChar(line[i])) : (i += 1) {}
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
        while (i < line.len and isNameChar(line[i])) : (i += 1) {}
        try emitToken(gpa, out, base + start, i - start, .attribute);
    }
    if (state.quote == .unquoted and state.braces == 0) state.quote = .none;
    return state.encode();
}

pub const Region = enum { markup, tag, script, style, comment, expression };

pub fn regionFromState(state: LexState) Region {
    const s = SvelteState.decode(state);
    if (s.braces != 0) return .expression;
    return switch (s.mode) {
        .markup => .markup,
        .tag, .script_tag, .style_tag => .tag,
        .script => .script,
        .style => .style,
        .comment => .comment,
    };
}

fn isNameChar(ch: u8) bool {
    return keywords.isIdentChar(ch) or ch == '-' or ch == ':' or ch == '.' or ch == '$';
}
