const std = @import("std");
const pt = @import("piece_table.zig");
const cursor = @import("cursor.zig");
const syntax = @import("syntax.zig");
const doc_mod = @import("document.zig");
const text_edit = @import("document/text_edit.zig");

pub const context = @import("emmet/context.zig");
pub const markup = @import("emmet/markup.zig");
pub const css = @import("emmet/css.zig");

pub const FileFormat = context.FileFormat;
pub const Syntax = context.Syntax;
pub const AbbreviationSpan = context.AbbreviationSpan;

const Document = doc_mod.Document;
const Selection = cursor.Selection;
const CursorSet = cursor.CursorSet;
const TextEdit = text_edit.TextEdit;

const inline_cursor_cap = 8;
const max_scan_line_len = 16 * 1024;

pub const ExpandOptions = struct {
    syntax: Syntax,
    line_ending: []const u8 = "\n",
    base_indent: []const u8 = "",
    tab_size: u8 = 2,
    insert_spaces: bool = true,
};

pub const ExpandResult = struct {
    text: []u8,
    anchor: usize,
    head: usize,
};

pub const Extracted = struct {
    syntax: Syntax,
    start: usize,
    end: usize,
};

pub fn formatFromPath(path: ?[]const u8) FileFormat {
    return context.formatFromPath(path);
}

pub fn expand(gpa: std.mem.Allocator, abbrev: []const u8, opts: ExpandOptions) error{OutOfMemory}!?ExpandResult {
    return switch (opts.syntax) {
        .none => null,
        .css => if (try css.expand(gpa, abbrev, .{
            .line_ending = opts.line_ending,
            .base_indent = opts.base_indent,
        })) |res| .{
            .text = res.text,
            .anchor = res.anchor,
            .head = res.head,
        } else null,
        .html, .jsx, .svelte, .xml => {
            const mode: markup.Mode = switch (opts.syntax) {
                .html => .html,
                .jsx => .jsx,
                .svelte => .svelte,
                .xml => .xml,
                .none, .css => unreachable,
            };
            return if (try markup.expand(gpa, abbrev, .{
                .mode = mode,
                .line_ending = opts.line_ending,
                .base_indent = opts.base_indent,
                .tab_size = opts.tab_size,
                .insert_spaces = opts.insert_spaces,
            })) |res| .{
                .text = res.text,
                .anchor = res.anchor,
                .head = res.head,
            } else null;
        },
    };
}

fn leadingIndent(line: []const u8) []const u8 {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    return line[0..i];
}

pub const Suggestion = struct {
    label: []const u8,
    start: usize,
    end: usize,
    expansion: ExpandResult,
};

pub fn suggest(doc: *Document, gpa: std.mem.Allocator, arena: std.mem.Allocator) !?Suggestion {
    if (formatFromPath(doc.path) == .none or doc.usesLargeFileMode() or doc.cursors.items.items.len != 1) return null;
    const sel = doc.cursors.primarySelection();
    if (!sel.isEmpty() or sel.head == 0) return null;
    const prev = doc.table.byteAt(sel.head - 1) orelse return null;
    if (std.ascii.isWhitespace(prev)) return null;
    if (doc.table.byteAt(sel.head)) |next| {
        if (std.ascii.isAlphanumeric(next) or std.mem.indexOfScalar(u8, "_-.$#*+^%:@", next) != null or next >= 0x80) return null;
    }

    var buf: [2048]u8 = undefined;
    const line = doc.table.offsetToLineCol(sel.head).line;
    const lr = doc.table.lineRange(line);
    if (sel.head <= lr.start or sel.head > lr.end or sel.head - lr.start > buf.len) return null;
    const prefix = buf[0..doc.table.copyRange(lr.start, sel.head, &buf)];
    try doc.ensureSyntaxStateBefore(gpa, line);
    const syn = context.resolveSyntax(&doc.table, doc.path, doc.syntax_cache.stateBeforeLine(line), line, prefix);
    const span = context.extractAbbreviation(prefix, syn) orelse return null;
    const abbreviation = prefix[span.start..span.end];
    const before = std.mem.trimEnd(u8, prefix[0..span.start], " \t");
    if (syn == .css) {
        if (before.len > 0 and before[before.len - 1] != '{' and before[before.len - 1] != ';') return null;
        if (doc.table.byteAt(sel.head) == '{') return null;
    } else {
        // Keep ordinary markup text and inline JavaScript from capturing Enter.
        if (before.len > 0 and (before[before.len - 1] != '>' or std.mem.indexOfScalar(u8, before, '<') == null)) return null;
        if (std.mem.indexOfAny(u8, abbreviation, ".#>+^*[]{}:()!") == null and
            !markup.isHtmlOrSvgTag(abbreviation) and !markup.hasSnippet(abbreviation) and
            std.mem.indexOfScalar(u8, abbreviation, '-') == null) return null;
    }
    var expanded = try expand(arena, abbreviation, .{
        .syntax = syn,
        .line_ending = doc.lineEnding().bytes(),
        .base_indent = leadingIndent(prefix[0..span.start]),
        .tab_size = doc.tab_size,
        .insert_spaces = doc.insert_spaces,
    }) orelse return null;
    if (syn == .css and doc.table.byteAt(sel.head) == ';' and std.mem.endsWith(u8, expanded.text, ";")) {
        expanded.text = expanded.text[0 .. expanded.text.len - 1];
        expanded.anchor = @min(expanded.anchor, expanded.text.len);
        expanded.head = @min(expanded.head, expanded.text.len);
    }
    return .{
        .label = try arena.dupe(u8, abbreviation),
        .start = lr.start + span.start,
        .end = lr.start + span.end,
        .expansion = expanded,
    };
}

pub fn expandInDocument(doc: *Document, gpa: std.mem.Allocator, timestamp_ms: i64) !bool {
    if (doc.usesLargeFileMode()) return false;
    if (formatFromPath(doc.path) == .none) return false;

    const cursors = doc.cursors.items.items;
    if (cursors.len == 0) return false;
    for (cursors) |sel| {
        if (!sel.isEmpty() or sel.head == 0) return false;
        const prev = doc.table.byteAt(sel.head - 1) orelse return false;
        if (std.ascii.isWhitespace(prev)) return false;
    }

    var max_line: usize = 0;
    for (cursors) |sel| {
        max_line = @max(max_line, doc.table.offsetToLineCol(sel.head).line);
    }
    try doc.ensureSyntaxStateBefore(gpa, max_line);

    var local_edits: [inline_cursor_cap]TextEdit = undefined;
    const edits = if (cursors.len <= local_edits.len) local_edits[0..cursors.len] else try gpa.alloc(TextEdit, cursors.len);
    defer if (cursors.len > local_edits.len) gpa.free(edits);

    var local_texts: [inline_cursor_cap][]u8 = undefined;
    const owned_texts = if (cursors.len <= local_texts.len) local_texts[0..cursors.len] else try gpa.alloc([]u8, cursors.len);
    defer {
        for (owned_texts) |t| if (t.len > 0) gpa.free(t);
        if (cursors.len > local_texts.len) gpa.free(owned_texts);
    }
    @memset(owned_texts, &.{});

    var local_rel: [inline_cursor_cap]Selection = undefined;
    const rel_sels = if (cursors.len <= local_rel.len) local_rel[0..cursors.len] else try gpa.alloc(Selection, cursors.len);
    defer if (cursors.len > local_rel.len) gpa.free(rel_sels);

    var line_stack: [2048]u8 = undefined;
    var line_heap: ?[]u8 = null;
    defer if (line_heap) |h| gpa.free(h);

    const eol = doc.lineEnding().bytes();
    var prev_end: usize = 0;
    var inserted_bytes: usize = 0;

    for (cursors, 0..) |sel, idx| {
        const lc = doc.table.offsetToLineCol(sel.head);
        const lr = doc.table.lineRange(lc.line);
        if (sel.head < lr.start or sel.head > lr.end) return false;
        const prefix_len = sel.head - lr.start;
        if (prefix_len == 0 or prefix_len > max_scan_line_len) return false;

        const line_prefix: []const u8 = if (prefix_len <= line_stack.len) blk: {
            _ = doc.table.copyRange(lr.start, sel.head, line_stack[0..prefix_len]);
            break :blk line_stack[0..prefix_len];
        } else blk: {
            if (line_heap == null or line_heap.?.len < prefix_len) {
                if (line_heap) |h| gpa.free(h);
                line_heap = null;
                line_heap = try gpa.alloc(u8, prefix_len);
            }
            _ = doc.table.copyRange(lr.start, sel.head, line_heap.?[0..prefix_len]);
            break :blk line_heap.?[0..prefix_len];
        };

        const start_state = doc.syntax_cache.stateBeforeLine(lc.line);
        const syn = context.resolveSyntax(&doc.table, doc.path, start_state, lc.line, line_prefix);
        const span = context.extractAbbreviation(line_prefix, syn) orelse return false;

        const edit_start = lr.start + span.start;
        const edit_end = lr.start + span.end;
        if (edit_start < prev_end) return false;
        prev_end = edit_end;

        const abbrev = line_prefix[span.start..span.end];
        const base_indent = leadingIndent(line_prefix[0..span.start]);
        const res = try expand(gpa, abbrev, .{
            .syntax = syn,
            .line_ending = eol,
            .base_indent = base_indent,
            .tab_size = doc.tab_size,
            .insert_spaces = doc.insert_spaces,
        }) orelse return false;

        owned_texts[idx] = res.text;
        edits[idx] = .{ .start = edit_start, .end = edit_end, .text = res.text };
        rel_sels[idx] = .{ .anchor = res.anchor, .head = res.head };
        inserted_bytes += res.text.len;
    }

    var local_after: [inline_cursor_cap]Selection = undefined;
    const after_buf = if (cursors.len <= local_after.len) local_after[0..cursors.len] else try gpa.alloc(Selection, cursors.len);
    defer if (cursors.len > local_after.len) gpa.free(after_buf);

    var delta: isize = 0;
    for (edits, rel_sels, after_buf) |ed, rel, *out_sel| {
        const base = @as(usize, @intCast(@as(isize, @intCast(ed.start)) + delta));
        out_sel.* = .{ .anchor = base + rel.anchor, .head = base + rel.head };
        delta += @as(isize, @intCast(ed.text.len)) - @as(isize, @intCast(ed.end - ed.start));
    }

    var mapped: CursorSet = .{ .items = .fromOwnedSlice(after_buf), .primary = doc.cursors.primary };
    mapped.normalize();
    try text_edit.commitTextEdits(doc, gpa, edits, inserted_bytes, mapped.items.items, mapped.primary, .other, timestamp_ms);
    return true;
}

// ---- Unit Tests ----

fn expectExpand(gpa: std.mem.Allocator, abbrev: []const u8, opts: ExpandOptions, expected: []const u8, expected_caret: ?usize) !void {
    const res = (try expand(gpa, abbrev, opts)) orelse return error.TestUnexpectedResult;
    defer gpa.free(res.text);
    try std.testing.expectEqualStrings(expected, res.text);
    if (expected_caret) |c| {
        try std.testing.expectEqual(c, res.anchor);
        try std.testing.expectEqual(c, res.head);
    }
}

test "Emmet file format mapping covers web, template, JSX, Svelte, XML, and CSS formats" {
    try std.testing.expectEqual(FileFormat.html, formatFromPath("index.html"));
    try std.testing.expectEqual(FileFormat.html, formatFromPath("App.VUE"));
    try std.testing.expectEqual(FileFormat.html, formatFromPath("Layout.astro"));
    try std.testing.expectEqual(FileFormat.html, formatFromPath("view.blade.php"));
    try std.testing.expectEqual(FileFormat.html, formatFromPath("partial.ejs"));
    try std.testing.expectEqual(FileFormat.html, formatFromPath("card.hbs"));
    try std.testing.expectEqual(FileFormat.jsx, formatFromPath("Button.jsx"));
    try std.testing.expectEqual(FileFormat.jsx, formatFromPath("Modal.tsx"));
    try std.testing.expectEqual(FileFormat.svelte, formatFromPath("+page.svelte"));
    try std.testing.expectEqual(FileFormat.xml, formatFromPath("icon.svg"));
    try std.testing.expectEqual(FileFormat.xml, formatFromPath("config.xml"));
    try std.testing.expectEqual(FileFormat.css, formatFromPath("styles.css"));
    try std.testing.expectEqual(FileFormat.css, formatFromPath("theme.scss"));
    try std.testing.expectEqual(FileFormat.css, formatFromPath("vars.less"));
    try std.testing.expectEqual(FileFormat.none, formatFromPath("main.zig"));
    try std.testing.expectEqual(FileFormat.none, formatFromPath(null));
}

test "Emmet HTML expansion handles nesting, siblings, climb-up, grouping, numbering, attrs, and implicit tags" {
    const gpa = std.testing.allocator;

    try expectExpand(gpa, "div#app.container.fluid", .{ .syntax = .html }, "<div id=\"app\" class=\"container fluid\"></div>", 38);

    try expectExpand(gpa, "ul>li.item$*3", .{ .syntax = .html }, "<ul>\n  <li class=\"item1\"></li>\n  <li class=\"item2\"></li>\n  <li class=\"item3\"></li>\n</ul>", 25);

    try expectExpand(gpa, "li.n$$@3*2", .{ .syntax = .html }, "<li class=\"n03\"></li>\n<li class=\"n04\"></li>", null);
    try expectExpand(gpa, "li.n$@-*3", .{ .syntax = .html }, "<li class=\"n3\"></li>\n<li class=\"n2\"></li>\n<li class=\"n1\"></li>", null);
    try expectExpand(gpa, "h$*3{Title $}", .{ .syntax = .html }, "<h1>Title 1</h1>\n<h2>Title 2</h2>\n<h3>Title 3</h3>", null);

    try expectExpand(gpa, "div>ul>li^p", .{ .syntax = .html }, "<div>\n  <ul>\n    <li></li>\n  </ul>\n  <p></p>\n</div>", null);
    try expectExpand(gpa, "div>ul>li^^p", .{ .syntax = .html }, "<div>\n  <ul>\n    <li></li>\n  </ul>\n</div>\n<p></p>", null);

    try expectExpand(gpa, "div>(header>h1)+(main>p)*2+footer", .{ .syntax = .html }, "<div>\n  <header>\n    <h1></h1>\n  </header>\n  <main>\n    <p></p>\n  </main>\n  <main>\n    <p></p>\n  </main>\n  <footer></footer>\n</div>", null);

    try expectExpand(gpa, "ul>.row*2", .{ .syntax = .html }, "<ul>\n  <li class=\"row\"></li>\n  <li class=\"row\"></li>\n</ul>", null);
    try expectExpand(gpa, "table>.r>.c", .{ .syntax = .html }, "<table>\n  <tr class=\"r\">\n    <td class=\"c\"></td>\n  </tr>\n</table>", null);

    try expectExpand(gpa, "a[href=\"/home\" data-nav disabled]{Home}", .{ .syntax = .html }, "<a href=\"/home\" data-nav disabled>Home</a>", null);
    try expectExpand(gpa, "a[title=\"say \\\"hi\\\"\"]", .{ .syntax = .html }, "<a href=\"\" title=\"say \\\"hi\\\"\"></a>", 9);
    try expectExpand(gpa, "ul+", .{ .syntax = .html }, "<ul>\n  <li></li>\n</ul>", 11);
    try expectExpand(gpa, "dl+", .{ .syntax = .html }, "<dl>\n  <dt></dt>\n  <dd></dd>\n</dl>", 11);
    try expectExpand(gpa, "div>ul+", .{ .syntax = .html }, "<div>\n  <ul>\n    <li></li>\n  </ul>\n</div>", 21);
    try expectExpand(gpa, "a.btn", .{ .syntax = .html }, "<a class=\"btn\" href=\"\"></a>", 21);
    try expectExpand(gpa, "img", .{ .syntax = .html }, "<img src=\"\" alt=\"\">", 10);

    const html5 = (try expand(gpa, "!", .{ .syntax = .html, .line_ending = "\r\n", .insert_spaces = false })).?;
    defer gpa.free(html5.text);
    try std.testing.expect(std.mem.startsWith(u8, html5.text, "<!DOCTYPE html>\r\n<html lang=\"en\">\r\n"));
    try std.testing.expectEqualStrings("Document", html5.text[html5.anchor..html5.head]);

    const lorem = (try expand(gpa, "p>lorem4", .{ .syntax = .html })).?;
    defer gpa.free(lorem.text);
    try std.testing.expectEqualStrings("<p>Lorem ipsum dolor sit</p>", lorem.text);
}

test "Emmet JSX, Svelte, and XML syntax adaptations" {
    const gpa = std.testing.allocator;

    // JSX: className, htmlFor, self-closing void elements, {expr} attributes
    try expectExpand(gpa, ".card>img+label[for=email]+button[onClick={submit}]{Send}", .{ .syntax = .jsx }, "<div className=\"card\">\n  <img src=\"\" alt=\"\" />\n  <label htmlFor=\"email\"></label>\n  <button onClick={submit}>Send</button>\n</div>", null);

    // Svelte: class, for, {expr} attributes, HTML void tags
    try expectExpand(gpa, "button.btn[on:click={handleClick} disabled]{Save}+input:email", .{ .syntax = .svelte }, "<button class=\"btn\" on:click={handleClick} disabled>Save</button>\n<input type=\"email\" name=\"\" id=\"\">", null);

    // XML: self-closing empty tags, preserves casing
    try expectExpand(gpa, "svg[viewBox=\"0 0 24 24\"]>path[d=\"M0 0\"]+circle", .{ .syntax = .xml }, "<svg viewBox=\"0 0 24 24\">\n  <path d=\"M0 0\" />\n  <circle />\n</svg>", null);
}

test "Emmet CSS expansion handles shorthands, units, multi-values, negatives, colors, borders, and compounds" {
    const gpa = std.testing.allocator;

    try expectExpand(gpa, "df", .{ .syntax = .css }, "display: flex;", 14);
    try expectExpand(gpa, "df+aic+jcsb", .{ .syntax = .css, .base_indent = "  " }, "display: flex;\n  align-items: center;\n  justify-content: space-between;", null);
    try expectExpand(gpa, "m10-20", .{ .syntax = .css }, "margin: 10px 20px;", null);
    try expectExpand(gpa, "m-10--5", .{ .syntax = .css }, "margin: -10px -5px;", null);
    try expectExpand(gpa, "m0-a", .{ .syntax = .css }, "margin: 0 auto;", null);
    try expectExpand(gpa, "w100p", .{ .syntax = .css }, "width: 100%;", null);
    try expectExpand(gpa, "h50vh", .{ .syntax = .css }, "height: 50vh;", null);
    try expectExpand(gpa, "fz1.25r", .{ .syntax = .css }, "font-size: 1.25rem;", null);
    try expectExpand(gpa, "z10+op.5+fw700+lh1.5", .{ .syntax = .css }, "z-index: 10;\nopacity: 0.5;\nfont-weight: 700;\nline-height: 1.5;", null);
    try expectExpand(gpa, "c#3", .{ .syntax = .css }, "color: #333;", null);
    try expectExpand(gpa, "c#f0", .{ .syntax = .css }, "color: #f0f0f0;", null);
    try expectExpand(gpa, "bgc#000.5", .{ .syntax = .css }, "background-color: rgba(0, 0, 0, 0.5);", null);
    try expectExpand(gpa, "bd1-s-#ccc", .{ .syntax = .css }, "border: 1px solid #ccc;", null);
    try expectExpand(gpa, "m0!", .{ .syntax = .css }, "margin: 0 !important;", null);
    try expectExpand(gpa, "bg", .{ .syntax = .css }, "background: ;", 12);
    try std.testing.expectEqual(@as(?ExpandResult, null), try expand(gpa, "margin", .{ .syntax = .css }));
}

test "Emmet safety caps prevent pathological multipliers from OOM" {
    const gpa = std.testing.allocator;
    const huge = try expand(gpa, "div*999999", .{ .syntax = .html });
    if (huge) |res| {
        defer gpa.free(res.text);
        try std.testing.expect(res.text.len <= markup.max_output_bytes);
    }
}

test "Emmet context detection isolates Svelte regions, HTML embedded tags, and JSX false positives" {
    const gpa = std.testing.allocator;

    // Svelte: script -> none, markup -> svelte, style -> css, expression/tag -> none
    var svelte_doc = try Document.initFromFileBytes(gpa, 1, "App.svelte", "<script>\n  const a = 1;\n</script>\ndiv.card\n<div class=\"\">\n{#if ok}span{/if}\n<style>\n  .x { df }\n</style>");
    defer svelte_doc.deinit(gpa);
    try svelte_doc.ensureSyntaxStateBefore(gpa, 8);

    const checkSvelte = struct {
        fn at(d: *const Document, line: usize, col: usize) Syntax {
            const lr = d.table.lineRange(line);
            var buf: [256]u8 = undefined;
            _ = d.table.copyRange(lr.start, lr.start + col, buf[0..col]);
            return context.resolveSyntax(&d.table, d.path, d.syntax_cache.stateBeforeLine(line), line, buf[0..col]);
        }
    }.at;

    try std.testing.expectEqual(Syntax.none, checkSvelte(&svelte_doc, 1, 10)); // inside <script>
    try std.testing.expectEqual(Syntax.svelte, checkSvelte(&svelte_doc, 3, 8)); // markup
    try std.testing.expectEqual(Syntax.none, checkSvelte(&svelte_doc, 4, 12)); // inside tag attr
    try std.testing.expectEqual(Syntax.css, checkSvelte(&svelte_doc, 7, 9)); // inside <style>

    // `!` boilerplate is HTML-only (not JSX or Svelte)
    try std.testing.expect(context.extractAbbreviation("!", .jsx) == null);
    try std.testing.expect(context.extractAbbreviation("!", .svelte) == null);
    try std.testing.expect(context.extractAbbreviation("ul+", .html) != null);
    try std.testing.expect(context.extractAbbreviation("div>ul+", .html) != null);

    // JSX false-positive guards
    try std.testing.expect(context.extractAbbreviation("  console.log", .jsx) == null);
    try std.testing.expect(context.extractAbbreviation("  props.title", .jsx) == null);
    try std.testing.expect(context.extractAbbreviation("  Math.floor", .jsx) == null);
    try std.testing.expect(context.extractAbbreviation("  getUser().name", .jsx) == null);
    try std.testing.expect(context.extractAbbreviation("  return", .jsx) == null);
    try std.testing.expect(context.extractAbbreviation("  const div", .jsx) == null);
    try std.testing.expect(context.extractAbbreviation("  div.card", .jsx) != null);
    try std.testing.expect(context.extractAbbreviation("  .card", .jsx) != null);
    try std.testing.expect(context.extractAbbreviation("  ul>li*3", .jsx) != null);
}

test "Emmet Document integration supports undo/redo, multi-cursor, CRLF, and transparent fallthrough" {
    const gpa = std.testing.allocator;

    // 1. HTML multi-cursor + single undo step + CRLF
    var doc = try Document.initFromFileBytes(gpa, 1, "index.html", "  li.a\r\n  li.b");
    defer doc.deinit(gpa);
    doc.cursors.items.clearRetainingCapacity();
    try doc.cursors.items.append(gpa, Selection.caret(6));
    try doc.cursors.items.append(gpa, Selection.caret(14));
    doc.cursors.normalize();

    try std.testing.expect(try expandInDocument(&doc, gpa, 100));
    const expanded = try doc.exportBytes(gpa);
    defer gpa.free(expanded);
    try std.testing.expectEqualStrings("  <li class=\"a\"></li>\r\n  <li class=\"b\"></li>", expanded);

    try std.testing.expect(try doc.undo(gpa));
    const undone = try doc.exportBytes(gpa);
    defer gpa.free(undone);
    try std.testing.expectEqualStrings("  li.a\r\n  li.b", undone);

    try expectExpand(gpa, "p>.badge", .{ .syntax = .html }, "<p><span class=\"badge\"></span></p>", 23);

    // Extreme numbering / padding must never integer-overflow or panic
    const extreme = (try expand(gpa, "div.n$$$$$$$$$$$$$$$$$$$$$@18446744073709551615*2", .{ .syntax = .html })).?;
    defer gpa.free(extreme.text);
    try std.testing.expect(extreme.text.len > 0);

    // 2. Non-web file returns false without mutating buffer
    var zig_doc = try Document.initFromFileBytes(gpa, 2, "main.zig", "div");
    defer zig_doc.deinit(gpa);
    zig_doc.cursors.items.items[0] = Selection.caret(3);
    try std.testing.expect(!try expandInDocument(&zig_doc, gpa, 100));

    // 3. Whitespace before caret short-circuits without lexing/mutating
    var ws_doc = try Document.initFromFileBytes(gpa, 3, "index.html", "div ");
    defer ws_doc.deinit(gpa);
    ws_doc.cursors.items.items[0] = Selection.caret(4);
    try std.testing.expect(!try expandInDocument(&ws_doc, gpa, 100));
}

test "Emmet suggestions keep the full abbreviation and preserve editor formatting" {
    const gpa = std.testing.allocator;
    var doc = try Document.initFromFileBytes(gpa, 1, "index.html", "<main>\r\n\tul>li.item*2\r\n</main>");
    defer doc.deinit(gpa);
    doc.tab_size = 4;
    doc.insert_spaces = false;
    const line = doc.table.lineRange(1);
    try doc.cursors.setSingle(gpa, Selection.caret(line.end));
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const result = (try suggest(&doc, gpa, arena.allocator())).?;
    try std.testing.expectEqualStrings("ul>li.item*2", result.label);
    try std.testing.expectEqual(line.start + 1, result.start);
    try std.testing.expectEqualStrings("<ul>\r\n\t\t<li class=\"item\"></li>\r\n\t\t<li class=\"item\"></li>\r\n\t</ul>", result.expansion.text);
    try doc.cursors.setSingle(gpa, Selection.caret(line.end - 1));
    try std.testing.expect(try suggest(&doc, gpa, arena.allocator()) == null);
}

test "Emmet suggestions preserve CSS semicolons and skip inline values" {
    const gpa = std.testing.allocator;
    var doc = try Document.initFromFileBytes(gpa, 1, "style.css", ".x { df; color: red }");
    defer doc.deinit(gpa);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try doc.cursors.setSingle(gpa, Selection.caret(7));
    const result = (try suggest(&doc, gpa, arena.allocator())).?;
    try std.testing.expectEqualStrings("display: flex", result.expansion.text);
    try doc.cursors.setSingle(gpa, Selection.caret(18));
    try std.testing.expect(try suggest(&doc, gpa, arena.allocator()) == null);
}

test "Emmet suggestions skip ordinary markup text and inline JSX expressions" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "index.html", "Welcome" },
        .{ "index.html", "<p>Use a" },
        .{ "page.tsx", "if (a>b)" },
    }) |input| {
        var doc = try Document.initFromFileBytes(gpa, 1, input[0], input[1]);
        defer doc.deinit(gpa);
        try doc.cursors.setSingle(gpa, Selection.caret(input[1].len));
        try std.testing.expect(try suggest(&doc, gpa, arena.allocator()) == null);
    }
}
