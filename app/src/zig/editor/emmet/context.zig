const std = @import("std");
const pt = @import("../piece_table.zig");
const syntax = @import("../syntax.zig");
const svelte = @import("../syntax/svelte.zig");
const auto_edit = @import("../auto_edit.zig");
const markup = @import("markup.zig");

const PieceTable = pt.PieceTable;
const Language = syntax.Language;
const LexState = syntax.LexState;

pub const max_abbrev_bytes: usize = 512;

pub const FileFormat = enum {
    none,
    html,
    jsx,
    svelte,
    xml,
    css,
};

pub const Syntax = enum {
    none,
    html,
    jsx,
    svelte,
    xml,
    css,
};

pub const AbbreviationSpan = struct {
    start: usize,
    end: usize,
};

const ext_map = std.StaticStringMap(FileFormat).initComptime(.{
    .{ "html", .html },
    .{ "htm", .html },
    .{ "vue", .html },
    .{ "astro", .html },
    .{ "ejs", .html },
    .{ "hbs", .html },
    .{ "handlebars", .html },
    .{ "njk", .html },
    .{ "twig", .html },
    .{ "php", .html },
    .{ "erb", .html },
    .{ "razor", .html },
    .{ "cshtml", .html },
    .{ "blade", .html },
    .{ "jsx", .jsx },
    .{ "tsx", .jsx },
    .{ "svelte", .svelte },
    .{ "xml", .xml },
    .{ "svg", .xml },
    .{ "xhtml", .xml },
    .{ "xsl", .xml },
    .{ "xslt", .xml },
    .{ "plist", .xml },
    .{ "xaml", .xml },
    .{ "css", .css },
    .{ "scss", .css },
    .{ "sass", .css },
    .{ "less", .css },
    .{ "styl", .css },
    .{ "pcss", .css },
});

const js_keywords = std.StaticStringMap(void).initComptime(.{
    .{ "abstract", {} },
    .{ "any", {} },
    .{ "as", {} },
    .{ "async", {} },
    .{ "await", {} },
    .{ "bigint", {} },
    .{ "boolean", {} },
    .{ "break", {} },
    .{ "case", {} },
    .{ "catch", {} },
    .{ "class", {} },
    .{ "const", {} },
    .{ "continue", {} },
    .{ "debugger", {} },
    .{ "declare", {} },
    .{ "default", {} },
    .{ "delete", {} },
    .{ "do", {} },
    .{ "else", {} },
    .{ "enum", {} },
    .{ "export", {} },
    .{ "extends", {} },
    .{ "false", {} },
    .{ "finally", {} },
    .{ "for", {} },
    .{ "from", {} },
    .{ "function", {} },
    .{ "if", {} },
    .{ "implements", {} },
    .{ "import", {} },
    .{ "in", {} },
    .{ "infer", {} },
    .{ "instanceof", {} },
    .{ "interface", {} },
    .{ "is", {} },
    .{ "keyof", {} },
    .{ "let", {} },
    .{ "module", {} },
    .{ "namespace", {} },
    .{ "never", {} },
    .{ "new", {} },
    .{ "null", {} },
    .{ "number", {} },
    .{ "object", {} },
    .{ "of", {} },
    .{ "package", {} },
    .{ "private", {} },
    .{ "protected", {} },
    .{ "public", {} },
    .{ "readonly", {} },
    .{ "return", {} },
    .{ "static", {} },
    .{ "string", {} },
    .{ "super", {} },
    .{ "switch", {} },
    .{ "symbol", {} },
    .{ "this", {} },
    .{ "throw", {} },
    .{ "true", {} },
    .{ "try", {} },
    .{ "type", {} },
    .{ "typeof", {} },
    .{ "undefined", {} },
    .{ "unknown", {} },
    .{ "var", {} },
    .{ "void", {} },
    .{ "while", {} },
    .{ "with", {} },
    .{ "yield", {} },
});

pub fn formatFromPath(path: ?[]const u8) FileFormat {
    const p = path orelse return .none;
    const base = std.fs.path.basenameWindows(p);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return .none;
    const ext = base[dot + 1 ..];
    if (ext.len == 0 or ext.len > 16) return .none;
    var lower: [16]u8 = undefined;
    for (ext, 0..) |c, idx| lower[idx] = std.ascii.toLower(c);
    return ext_map.get(lower[0..ext.len]) orelse .none;
}

pub fn resolveSyntax(
    table: *const PieceTable,
    path: ?[]const u8,
    start_state: LexState,
    line_idx: usize,
    line_prefix: []const u8,
) Syntax {
    const fmt = formatFromPath(path);
    return switch (fmt) {
        .none => .none,
        .svelte => resolveSvelteSyntax(start_state, line_prefix),
        .css => resolveCssSyntax(start_state, line_prefix),
        .jsx => resolveJsxSyntax(table, start_state, line_idx, line_prefix),
        .html => resolveHtmlSyntax(table, start_state, line_idx, line_prefix, true),
        .xml => resolveHtmlSyntax(table, start_state, line_idx, line_prefix, false),
    };
}

fn resolveSvelteSyntax(start_state: LexState, line_prefix: []const u8) Syntax {
    const end_state = syntax.advanceLineState(.svelte, line_prefix, start_state);
    return switch (svelte.regionFromState(end_state)) {
        .markup => .svelte,
        .style => .css,
        else => .none,
    };
}

fn resolveCssSyntax(start_state: LexState, line_prefix: []const u8) Syntax {
    const ctx = auto_edit.scanContextBefore(.html_css, start_state, line_prefix);
    if (ctx.in_comment or ctx.in_string) return .none;
    return .css;
}

fn resolveJsxSyntax(
    table: *const PieceTable,
    start_state: LexState,
    line_idx: usize,
    line_prefix: []const u8,
) Syntax {
    const ctx = auto_edit.scanContextBefore(.ts_js, start_state, line_prefix);
    if (ctx.in_comment or ctx.in_string) return .none;
    if (isInsideOpenTag(table, line_idx, line_prefix, true)) return .none;
    return .jsx;
}

fn resolveHtmlSyntax(
    table: *const PieceTable,
    start_state: LexState,
    line_idx: usize,
    line_prefix: []const u8,
    check_embedded: bool,
) Syntax {
    if (isInsideHtmlComment(start_state, line_prefix)) return .none;
    if (check_embedded) {
        switch (findEmbeddedHtmlRegion(table, line_idx, line_prefix)) {
            .script => return .none,
            .style => {
                // Inside <style> block: reuse CSS comment/string awareness.
                const css_ctx = auto_edit.scanContextBefore(.html_css, start_state, line_prefix);
                if (css_ctx.in_comment or css_ctx.in_string) return .none;
                return .css;
            },
            .markup => {},
        }
    }
    if (isInsideOpenTag(table, line_idx, line_prefix, false)) return .none;
    return if (check_embedded) .html else .xml;
}

fn isInsideHtmlComment(start_state: LexState, line_prefix: []const u8) bool {
    var in_comment = (start_state == .block_comment);
    var i: usize = 0;
    while (i < line_prefix.len) {
        if (in_comment) {
            if (i + 2 < line_prefix.len and line_prefix[i] == '-' and line_prefix[i + 1] == '-' and line_prefix[i + 2] == '>') {
                in_comment = false;
                i += 3;
                continue;
            }
            i += 1;
        } else {
            if (i + 3 < line_prefix.len and std.mem.eql(u8, line_prefix[i .. i + 4], "<!--")) {
                in_comment = true;
                i += 4;
                continue;
            }
            i += 1;
        }
    }
    return in_comment;
}

const EmbeddedRegion = enum { markup, script, style };

/// Bounded backward scan so HTML/Vue/Astro files detect `<style>` and `<script>`
/// without scanning whole large documents.
fn findEmbeddedHtmlRegion(table: *const PieceTable, line_idx: usize, line_prefix: []const u8) EmbeddedRegion {
    if (scanSliceForEmbeddedTag(line_prefix)) |region| return region;

    const max_lines: usize = 128;
    const max_bytes: usize = 4096;
    var scanned_bytes: usize = 0;
    var cur_line = line_idx;
    var steps: usize = 0;
    var buf: [512]u8 = undefined;

    while (cur_line > 0 and steps < max_lines and scanned_bytes < max_bytes) {
        cur_line -= 1;
        steps += 1;
        const lr = table.lineRange(cur_line);
        const len = lr.end - lr.start;
        if (len == 0) continue;
        const take = @min(len, buf.len);
        _ = table.copyRange(lr.end - take, lr.end, buf[0..take]);
        scanned_bytes += take;
        if (scanSliceForEmbeddedTag(buf[0..take])) |region| return region;
    }
    return .markup;
}

fn scanSliceForEmbeddedTag(slice: []const u8) ?EmbeddedRegion {
    // Scan from the end so the innermost/latest tag wins on the line.
    var i = slice.len;
    while (i > 0) {
        i -= 1;
        if (slice[i] != '<') continue;
        if (matchesRawTag(slice[i..], "</script") or matchesRawTag(slice[i..], "</style")) {
            return .markup;
        }
        if (matchesRawTag(slice[i..], "<script")) {
            if (!isSelfClosingOrUnclosedTag(slice[i..])) return .script;
        }
        if (matchesRawTag(slice[i..], "<style")) {
            if (!isSelfClosingOrUnclosedTag(slice[i..])) return .style;
        }
    }
    return null;
}

fn matchesRawTag(slice: []const u8, tag: []const u8) bool {
    if (slice.len < tag.len) return false;
    if (!std.ascii.startsWithIgnoreCase(slice, tag)) return false;
    if (slice.len == tag.len) return true;
    const nxt = slice[tag.len];
    return nxt == '>' or nxt == '/' or std.ascii.isWhitespace(nxt);
}

fn isSelfClosingOrUnclosedTag(tag_slice: []const u8) bool {
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < tag_slice.len) : (i += 1) {
        const ch = tag_slice[i];
        if (quote != 0) {
            if (ch == '\\' and i + 1 < tag_slice.len) {
                i += 1;
                continue;
            }
            if (ch == quote) quote = 0;
            continue;
        }
        if (ch == '"' or ch == '\'') {
            quote = ch;
            continue;
        }
        if (ch == '>') {
            return i > 0 and tag_slice[i - 1] == '/';
        }
    }
    return true;
}

/// Checks whether the caret sits inside `<tag ...|` (attribute list) rather than
/// markup text. Scans a small bounded window backward from the caret.
fn isInsideOpenTag(table: *const PieceTable, line_idx: usize, line_prefix: []const u8, is_jsx: bool) bool {
    if (scanOpenTagInSlice(line_prefix, is_jsx, null)) |inside| return inside;

    const max_lines: usize = 16;
    const max_bytes: usize = 1024;
    var buf: [1024]u8 = undefined;
    // Assemble up to 1024 trailing bytes ending with `line_prefix`.
    if (line_prefix.len >= buf.len) {
        return scanOpenTagInSlice(line_prefix[line_prefix.len - buf.len ..], is_jsx, null) orelse false;
    }

    var write_pos = buf.len - line_prefix.len;
    @memcpy(buf[write_pos..], line_prefix);
    var cur_line = line_idx;
    var steps: usize = 0;
    while (cur_line > 0 and steps < max_lines and write_pos > 1) {
        cur_line -= 1;
        steps += 1;
        write_pos -= 1;
        buf[write_pos] = '\n';
        const lr = table.lineRange(cur_line);
        const len = lr.end - lr.start;
        if (len == 0) continue;
        const take = @min(len, write_pos);
        write_pos -= take;
        _ = table.copyRange(lr.end - take, lr.end, buf[write_pos..][0..take]);
        if (buf.len - write_pos >= max_bytes) break;
    }
    return scanOpenTagInSlice(buf[write_pos..], is_jsx, null) orelse false;
}

fn scanOpenTagInSlice(slice: []const u8, is_jsx: bool, last_tag_end: ?*usize) ?bool {
    var quote: u8 = 0;
    var brace_depth: usize = 0;
    var last_open_lt: ?usize = null;
    var i: usize = 0;
    while (i < slice.len) : (i += 1) {
        const ch = slice[i];
        if (quote != 0) {
            if (ch == '\\' and i + 1 < slice.len) {
                i += 1;
                continue;
            }
            if (ch == quote) quote = 0;
            continue;
        }
        if (is_jsx and last_open_lt != null and brace_depth > 0) {
            if (ch == '"' or ch == '\'' or ch == '`') {
                quote = ch;
                continue;
            }
            if (ch == '{') {
                brace_depth += 1;
                continue;
            }
            if (ch == '}') {
                brace_depth -= 1;
                continue;
            }
            continue;
        }
        if (ch == '"' or ch == '\'') {
            if (last_open_lt != null) quote = ch;
            continue;
        }
        if (is_jsx and last_open_lt != null and ch == '{') {
            brace_depth = 1;
            continue;
        }
        if (ch == '<') {
            // Ignore `<` followed by whitespace or `=` (comparison operator in JSX).
            if (i + 1 < slice.len) {
                const nxt = slice[i + 1];
                if (std.ascii.isAlphabetic(nxt) or nxt == '/' or nxt == '_' or nxt == '$') {
                    last_open_lt = i;
                }
            }
            continue;
        }
        if (ch == '>' and last_open_lt != null) {
            // Ignore `=>` arrow functions in JSX.
            if (is_jsx and i > 0 and slice[i - 1] == '=') continue;
            last_open_lt = null;
            brace_depth = 0;
            if (last_tag_end) |end| end.* = i + 1;
        }
    }
    if (last_open_lt != null) {
        // Inside `{ ... }` of a JSX attribute, JSX children/expressions are allowed.
        if (is_jsx and brace_depth > 0) return false;
        return true;
    }
    return null;
}

pub fn extractAbbreviation(line_prefix: []const u8, syn: Syntax) ?AbbreviationSpan {
    return switch (syn) {
        .none => null,
        .css => extractCssAbbreviation(line_prefix),
        .html, .jsx, .svelte, .xml => extractMarkupAbbreviation(line_prefix, syn),
    };
}

fn extractCssAbbreviation(line_prefix: []const u8) ?AbbreviationSpan {
    if (line_prefix.len == 0) return null;
    var i = line_prefix.len;
    while (i > 0) {
        const ch = line_prefix[i - 1];
        if (!isCssAbbrevChar(ch)) break;
        i -= 1;
    }
    if (i == line_prefix.len) return null;
    const abbrev = line_prefix[i..];
    if (abbrev.len > max_abbrev_bytes) return null;

    // Boundary check: CSS abbreviations must start after whitespace, `{`, `;`, or line start.
    // This avoids expanding class/id/at-rule selectors like `.mt10` or `@media`.
    if (i > 0) {
        const prev = line_prefix[i - 1];
        if (!std.ascii.isWhitespace(prev) and prev != '{' and prev != ';') return null;
    }
    if (!std.ascii.isAlphabetic(abbrev[0])) return null;
    return .{ .start = i, .end = line_prefix.len };
}

fn isCssAbbrevChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or
        ch == '-' or ch == '_' or ch == '.' or ch == '#' or
        ch == '+' or ch == '!' or ch == '%' or ch == ':' or ch == '@';
}

fn extractMarkupAbbreviation(line_prefix: []const u8, syn: Syntax) ?AbbreviationSpan {
    if (line_prefix.len == 0) return null;

    // `!` is the HTML5 boilerplate shorthand when standing alone after whitespace or `>`.
    if (line_prefix[line_prefix.len - 1] == '!') {
        const start = line_prefix.len - 1;
        if (start == 0 or std.ascii.isWhitespace(line_prefix[start - 1]) or line_prefix[start - 1] == '>') {
            if (syn == .html) return .{ .start = start, .end = line_prefix.len };
        }
        return null;
    }

    var paren_depth: usize = 0;
    var bracket_depth: usize = 0;
    var brace_depth: usize = 0;
    var quote: u8 = 0;

    var tag_end: usize = 0;
    if (std.mem.indexOfScalar(u8, line_prefix, '<') != null) {
        _ = scanOpenTagInSlice(line_prefix, syn == .jsx, &tag_end);
    }
    var i = line_prefix.len;
    while (i > tag_end) {
        const ch = line_prefix[i - 1];

        if (quote != 0) {
            if (ch == quote and (i < 2 or line_prefix[i - 2] != '\\')) {
                quote = 0;
            }
            i -= 1;
            continue;
        }

        if (bracket_depth > 0 or brace_depth > 0) {
            if (ch == '"' or ch == '\'') {
                quote = ch;
                i -= 1;
                continue;
            }
            if (ch == ']') bracket_depth += 1 else if (ch == '[' and bracket_depth > 0) bracket_depth -= 1 else if (ch == '}') brace_depth += 1 else if (ch == '{' and brace_depth > 0) brace_depth -= 1 else if (ch == '[' or ch == '{') return null;
            i -= 1;
            continue;
        }

        switch (ch) {
            ')' => {
                if (paren_depth == 0 and !isEmmetGroupParen(line_prefix, i - 1)) break;
                paren_depth += 1;
            },
            '(' => {
                if (paren_depth == 0) break;
                paren_depth -= 1;
            },
            ']' => bracket_depth += 1,
            '}' => brace_depth += 1,
            '[', '{' => break,
            ' ', '\t', '\r', '\n' => break,
            '<', ';', ',', '=', '?', '`', '"', '\'' => break,
            else => {
                if (!isMarkupAbbrevChar(ch)) break;
            },
        }
        i -= 1;
    }

    if (quote != 0 or paren_depth != 0 or bracket_depth != 0 or brace_depth != 0) return null;
    if (i == line_prefix.len) return null;
    const abbrev = line_prefix[i..];
    if (abbrev.len > max_abbrev_bytes) return null;

    // Must start with tag letter, `.`, `#`, `(`, or `$`? (Emmet starts with tag, `.`, `#`, `(`)
    const first = abbrev[0];
    if (!std.ascii.isAlphabetic(first) and first != '.' and first != '#' and first != '(') return null;
    // Reject trailing binary operators (`div>`, `div+`, `div^`, `div*`, `div.`, `div#`),
    // while allowing `+` snippets like `ul+`, `ol+`, `dl+`, `table+`.
    const last = abbrev[abbrev.len - 1];
    if (last == '>' or last == '^' or last == '*' or last == '.' or last == '#' or last == '(') return null;
    if (last == '+' and !isTrailingPlusSnippet(abbrev)) return null;

    // Never expand immediately after `<` or `</` (user is typing a literal tag).
    if (i > 0 and line_prefix[i - 1] == '<') return null;
    if (i > 1 and line_prefix[i - 2] == '<' and line_prefix[i - 1] == '/') return null;

    // Guard `.card` preceded by `)`, `]`, `}`, quotes, or word chars (e.g. `getUser().name`).
    if (first == '.' and i > 0) {
        const prev = line_prefix[i - 1];
        if (prev == ')' or prev == ']' or prev == '}' or prev == '"' or prev == '\'' or prev == '`' or
            std.ascii.isAlphanumeric(prev) or prev == '_' or prev == '$')
        {
            return null;
        }
    }

    if (syn == .jsx and !isSafeJsxAbbreviation(line_prefix, i, abbrev)) return null;
    return .{ .start = i, .end = line_prefix.len };
}

fn isTrailingPlusSnippet(abbrev: []const u8) bool {
    if (abbrev.len < 2 or abbrev[abbrev.len - 1] != '+') return false;
    var s = abbrev.len - 1;
    while (s > 0 and (std.ascii.isAlphanumeric(abbrev[s - 1]) or abbrev[s - 1] == '-' or abbrev[s - 1] == '_')) : (s -= 1) {}
    return markup.hasSnippet(abbrev[s..]);
}

fn isEmmetGroupParen(line_prefix: []const u8, close_idx: usize) bool {
    var depth: usize = 1;
    var j = close_idx;
    var quote: u8 = 0;
    while (j > 0) {
        j -= 1;
        const c = line_prefix[j];
        if (quote != 0) {
            if (c == quote and (j == 0 or line_prefix[j - 1] != '\\')) quote = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            quote = c;
            continue;
        }
        if (c == ')') {
            depth += 1;
        } else if (c == '(') {
            depth -= 1;
            if (depth == 0) {
                if (j == 0) return true;
                const before = line_prefix[j - 1];
                return std.ascii.isWhitespace(before) or before == '>' or before == '+' or before == '^' or before == '(';
            }
        }
    }
    return false;
}

fn isMarkupAbbrevChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or
        ch == '-' or ch == '_' or ch == ':' or ch == '.' or ch == '#' or
        ch == '>' or ch == '+' or ch == '^' or ch == '*' or ch == '$' or
        ch == '@' or ch == '(' or ch == ')';
}

/// Prevents common JS/TS expressions (`console.log`, `props.title`, `const`, `return`)
/// from accidentally expanding when pressing Tab in `.jsx` / `.tsx`.
fn isSafeJsxAbbreviation(line_prefix: []const u8, start: usize, abbrev: []const u8) bool {
    if (start > 0) {
        const prev = line_prefix[start - 1];
        if (prev == '.' or prev == ':') return false;
    }

    var has_struct_op = false;
    var dot_count: usize = 0;
    var first_dot: usize = abbrev.len;
    for (abbrev, 0..) |ch, idx| {
        switch (ch) {
            '>', '+', '^', '*', '#', '[', '{', '(', '!' => has_struct_op = true,
            '.' => {
                if (dot_count == 0) first_dot = idx;
                dot_count += 1;
            },
            else => {},
        }
    }

    if (has_struct_op) return true;

    if (dot_count > 0) {
        // `foo.bar` with no structural operators: allow `.card` or `htmlTag.card`,
        // reject `console.log`, `props.name`, `Math.max`, `React.useState`.
        const tag = abbrev[0..first_dot];
        if (tag.len == 0) return true;
        return markup.isHtmlOrSvgTag(tag);
    }

    // Bare identifier in JSX: reject JS/TS keywords, require known HTML/SVG tag or snippet alias,
    // and skip declarations like `const div` or `import a`.
    if (js_keywords.has(abbrev)) return false;
    if (!markup.isHtmlOrSvgTag(abbrev) and !markup.hasSnippet(abbrev)) return false;
    if (precededByJsDeclarationKeyword(line_prefix[0..start])) return false;
    return true;
}

fn precededByJsDeclarationKeyword(before: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, before, " \t");
    if (trimmed.len == 0) return false;
    var j = trimmed.len;
    while (j > 0 and (std.ascii.isAlphanumeric(trimmed[j - 1]) or trimmed[j - 1] == '_' or trimmed[j - 1] == '$')) : (j -= 1) {}
    const prev_word = trimmed[j..];
    if (prev_word.len == 0) return false;
    return std.mem.eql(u8, prev_word, "const") or
        std.mem.eql(u8, prev_word, "let") or
        std.mem.eql(u8, prev_word, "var") or
        std.mem.eql(u8, prev_word, "function") or
        std.mem.eql(u8, prev_word, "class") or
        std.mem.eql(u8, prev_word, "interface") or
        std.mem.eql(u8, prev_word, "type") or
        std.mem.eql(u8, prev_word, "enum") or
        std.mem.eql(u8, prev_word, "import");
}

test "Emmet rejects unmatched delimiters inside an attribute" {
    try std.testing.expect(extractAbbreviation("div[{]", .html) == null);
    try std.testing.expect(extractAbbreviation("div[title={value}]", .html) != null);
}
