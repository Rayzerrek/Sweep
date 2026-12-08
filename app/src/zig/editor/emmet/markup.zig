const std = @import("std");
const context = @import("context.zig");

pub const Syntax = context.Syntax;

pub const max_ast_nodes: usize = 512;
pub const max_expanded_nodes: usize = 1000;
pub const max_output_bytes: usize = 64 * 1024;

pub const FormatOptions = struct {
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

const html_svg_tags = std.StaticStringMap(void).initComptime(.{
    // HTML5 elements
    .{ "a", {} },              .{ "abbr", {} },     .{ "address", {} },    .{ "area", {} },
    .{ "article", {} },        .{ "aside", {} },    .{ "audio", {} },      .{ "b", {} },
    .{ "base", {} },           .{ "bdi", {} },      .{ "bdo", {} },        .{ "blockquote", {} },
    .{ "body", {} },           .{ "br", {} },       .{ "button", {} },     .{ "canvas", {} },
    .{ "caption", {} },        .{ "cite", {} },     .{ "code", {} },       .{ "col", {} },
    .{ "colgroup", {} },       .{ "data", {} },     .{ "datalist", {} },   .{ "dd", {} },
    .{ "del", {} },            .{ "details", {} },  .{ "dfn", {} },        .{ "dialog", {} },
    .{ "div", {} },            .{ "dl", {} },       .{ "dt", {} },         .{ "em", {} },
    .{ "embed", {} },          .{ "fieldset", {} }, .{ "figcaption", {} }, .{ "figure", {} },
    .{ "footer", {} },         .{ "form", {} },     .{ "h1", {} },         .{ "h2", {} },
    .{ "h3", {} },             .{ "h4", {} },       .{ "h5", {} },         .{ "h6", {} },
    .{ "head", {} },           .{ "header", {} },   .{ "hgroup", {} },     .{ "hr", {} },
    .{ "html", {} },           .{ "i", {} },        .{ "iframe", {} },     .{ "img", {} },
    .{ "input", {} },          .{ "ins", {} },      .{ "kbd", {} },        .{ "label", {} },
    .{ "legend", {} },         .{ "li", {} },       .{ "link", {} },       .{ "main", {} },
    .{ "map", {} },            .{ "mark", {} },     .{ "menu", {} },       .{ "meta", {} },
    .{ "meter", {} },          .{ "nav", {} },      .{ "noscript", {} },   .{ "object", {} },
    .{ "ol", {} },             .{ "optgroup", {} }, .{ "option", {} },     .{ "output", {} },
    .{ "p", {} },              .{ "param", {} },    .{ "picture", {} },    .{ "pre", {} },
    .{ "progress", {} },       .{ "q", {} },        .{ "rp", {} },         .{ "rt", {} },
    .{ "ruby", {} },           .{ "s", {} },        .{ "samp", {} },       .{ "script", {} },
    .{ "search", {} },         .{ "section", {} },  .{ "select", {} },     .{ "slot", {} },
    .{ "small", {} },          .{ "source", {} },   .{ "span", {} },       .{ "strong", {} },
    .{ "style", {} },          .{ "sub", {} },      .{ "summary", {} },    .{ "sup", {} },
    .{ "table", {} },          .{ "tbody", {} },    .{ "td", {} },         .{ "template", {} },
    .{ "textarea", {} },       .{ "tfoot", {} },    .{ "th", {} },         .{ "thead", {} },
    .{ "time", {} },           .{ "title", {} },    .{ "tr", {} },         .{ "track", {} },
    .{ "u", {} },              .{ "ul", {} },       .{ "var", {} },        .{ "video", {} },
    .{ "wbr", {} },
    // Common SVG elements
               .{ "svg", {} },      .{ "g", {} },          .{ "path", {} },
    .{ "circle", {} },         .{ "rect", {} },     .{ "line", {} },       .{ "polyline", {} },
    .{ "polygon", {} },        .{ "ellipse", {} },  .{ "defs", {} },       .{ "use", {} },
    .{ "symbol", {} },         .{ "clipPath", {} }, .{ "mask", {} },       .{ "linearGradient", {} },
    .{ "radialGradient", {} }, .{ "stop", {} },     .{ "tspan", {} },      .{ "foreignObject", {} },
});

const void_tags = std.StaticStringMap(void).initComptime(.{
    .{ "area", {} },
    .{ "base", {} },
    .{ "br", {} },
    .{ "col", {} },
    .{ "embed", {} },
    .{ "hr", {} },
    .{ "img", {} },
    .{ "input", {} },
    .{ "link", {} },
    .{ "meta", {} },
    .{ "param", {} },
    .{ "source", {} },
    .{ "track", {} },
    .{ "wbr", {} },
});

const inline_tags = std.StaticStringMap(void).initComptime(.{
    .{ "a", {} },     .{ "abbr", {} },  .{ "b", {} },      .{ "bdi", {} },
    .{ "bdo", {} },   .{ "br", {} },    .{ "cite", {} },   .{ "code", {} },
    .{ "data", {} },  .{ "dfn", {} },   .{ "em", {} },     .{ "i", {} },
    .{ "img", {} },   .{ "input", {} }, .{ "kbd", {} },    .{ "label", {} },
    .{ "mark", {} },  .{ "q", {} },     .{ "s", {} },      .{ "samp", {} },
    .{ "small", {} }, .{ "span", {} },  .{ "strong", {} }, .{ "sub", {} },
    .{ "sup", {} },   .{ "time", {} },  .{ "u", {} },      .{ "var", {} },
    .{ "wbr", {} },
});

const implicit_child_tags = std.StaticStringMap([]const u8).initComptime(.{
    .{ "ul", "li" },
    .{ "ol", "li" },
    .{ "menu", "li" },
    .{ "table", "tr" },
    .{ "thead", "tr" },
    .{ "tbody", "tr" },
    .{ "tfoot", "tr" },
    .{ "tr", "td" },
    .{ "select", "option" },
    .{ "optgroup", "option" },
    .{ "datalist", "option" },
    .{ "colgroup", "col" },
    .{ "dl", "dt" },
    .{ "p", "span" },
    .{ "span", "span" },
    .{ "a", "span" },
    .{ "button", "span" },
    .{ "label", "span" },
    .{ "em", "span" },
    .{ "strong", "span" },
    .{ "h1", "span" },
    .{ "h2", "span" },
    .{ "h3", "span" },
    .{ "h4", "span" },
    .{ "h5", "span" },
    .{ "h6", "span" },
});

const SnippetAttr = struct {
    name: []const u8,
    value: []const u8,
};

const SnippetDef = struct {
    tag: []const u8,
    attrs: []const SnippetAttr = &.{},
    child_tag: ?[]const u8 = null,
    second_child_tag: ?[]const u8 = null,
};

const snippets = std.StaticStringMap(SnippetDef).initComptime(.{
    .{ "a", SnippetDef{ .tag = "a", .attrs = &.{.{ .name = "href", .value = "" }} } },
    .{ "a:link", SnippetDef{ .tag = "a", .attrs = &.{.{ .name = "href", .value = "http://" }} } },
    .{ "a:mail", SnippetDef{ .tag = "a", .attrs = &.{.{ .name = "href", .value = "mailto:" }} } },
    .{ "a:tel", SnippetDef{ .tag = "a", .attrs = &.{.{ .name = "href", .value = "tel:+" }} } },
    .{ "a:blank", SnippetDef{ .tag = "a", .attrs = &.{ .{ .name = "href", .value = "http://" }, .{ .name = "target", .value = "_blank" }, .{ .name = "rel", .value = "noopener noreferrer" } } } },
    .{ "img", SnippetDef{ .tag = "img", .attrs = &.{ .{ .name = "src", .value = "" }, .{ .name = "alt", .value = "" } } } },
    .{ "link", SnippetDef{ .tag = "link", .attrs = &.{ .{ .name = "rel", .value = "stylesheet" }, .{ .name = "href", .value = "" } } } },
    .{ "link:css", SnippetDef{ .tag = "link", .attrs = &.{ .{ .name = "rel", .value = "stylesheet" }, .{ .name = "href", .value = "style.css" } } } },
    .{ "link:favicon", SnippetDef{ .tag = "link", .attrs = &.{ .{ .name = "rel", .value = "shortcut icon" }, .{ .name = "type", .value = "image/x-icon" }, .{ .name = "href", .value = "favicon.ico" } } } },
    .{ "script:src", SnippetDef{ .tag = "script", .attrs = &.{.{ .name = "src", .value = "" }} } },
    .{ "meta:vp", SnippetDef{ .tag = "meta", .attrs = &.{ .{ .name = "name", .value = "viewport" }, .{ .name = "content", .value = "width=device-width, initial-scale=1.0" } } } },
    .{ "meta:utf", SnippetDef{ .tag = "meta", .attrs = &.{.{ .name = "charset", .value = "UTF-8" }} } },
    .{ "input", SnippetDef{ .tag = "input", .attrs = &.{.{ .name = "type", .value = "text" }} } },
    .{ "inp", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "text" }, .{ .name = "name", .value = "" }, .{ .name = "id", .value = "" } } } },
    .{ "input:text", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "text" }, .{ .name = "name", .value = "" }, .{ .name = "id", .value = "" } } } },
    .{ "input:hidden", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "hidden" }, .{ .name = "name", .value = "" } } } },
    .{ "input:password", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "password" }, .{ .name = "name", .value = "" }, .{ .name = "id", .value = "" } } } },
    .{ "input:p", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "password" }, .{ .name = "name", .value = "" }, .{ .name = "id", .value = "" } } } },
    .{ "input:checkbox", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "checkbox" }, .{ .name = "name", .value = "" }, .{ .name = "id", .value = "" } } } },
    .{ "input:c", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "checkbox" }, .{ .name = "name", .value = "" }, .{ .name = "id", .value = "" } } } },
    .{ "input:radio", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "radio" }, .{ .name = "name", .value = "" }, .{ .name = "id", .value = "" } } } },
    .{ "input:r", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "radio" }, .{ .name = "name", .value = "" }, .{ .name = "id", .value = "" } } } },
    .{ "input:submit", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "submit" }, .{ .name = "value", .value = "" } } } },
    .{ "input:s", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "submit" }, .{ .name = "value", .value = "" } } } },
    .{ "input:button", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "button" }, .{ .name = "value", .value = "" } } } },
    .{ "input:b", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "button" }, .{ .name = "value", .value = "" } } } },
    .{ "input:email", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "email" }, .{ .name = "name", .value = "" }, .{ .name = "id", .value = "" } } } },
    .{ "input:number", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "number" }, .{ .name = "name", .value = "" }, .{ .name = "id", .value = "" } } } },
    .{ "input:range", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "range" }, .{ .name = "name", .value = "" }, .{ .name = "id", .value = "" } } } },
    .{ "input:date", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "date" }, .{ .name = "name", .value = "" }, .{ .name = "id", .value = "" } } } },
    .{ "input:file", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "file" }, .{ .name = "name", .value = "" }, .{ .name = "id", .value = "" } } } },
    .{ "input:search", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "search" }, .{ .name = "name", .value = "" }, .{ .name = "id", .value = "" } } } },
    .{ "input:tel", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "tel" }, .{ .name = "name", .value = "" }, .{ .name = "id", .value = "" } } } },
    .{ "input:url", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "url" }, .{ .name = "name", .value = "" }, .{ .name = "id", .value = "" } } } },
    .{ "input:color", SnippetDef{ .tag = "input", .attrs = &.{ .{ .name = "type", .value = "color" }, .{ .name = "name", .value = "" }, .{ .name = "id", .value = "" } } } },
    .{ "btn", SnippetDef{ .tag = "button" } },
    .{ "button:submit", SnippetDef{ .tag = "button", .attrs = &.{.{ .name = "type", .value = "submit" }} } },
    .{ "btn:s", SnippetDef{ .tag = "button", .attrs = &.{.{ .name = "type", .value = "submit" }} } },
    .{ "button:reset", SnippetDef{ .tag = "button", .attrs = &.{.{ .name = "type", .value = "reset" }} } },
    .{ "btn:r", SnippetDef{ .tag = "button", .attrs = &.{.{ .name = "type", .value = "reset" }} } },
    .{ "button:button", SnippetDef{ .tag = "button", .attrs = &.{.{ .name = "type", .value = "button" }} } },
    .{ "btn:b", SnippetDef{ .tag = "button", .attrs = &.{.{ .name = "type", .value = "button" }} } },
    .{ "form", SnippetDef{ .tag = "form", .attrs = &.{.{ .name = "action", .value = "" }} } },
    .{ "form:get", SnippetDef{ .tag = "form", .attrs = &.{ .{ .name = "action", .value = "" }, .{ .name = "method", .value = "get" } } } },
    .{ "form:post", SnippetDef{ .tag = "form", .attrs = &.{ .{ .name = "action", .value = "" }, .{ .name = "method", .value = "post" } } } },
    .{ "label", SnippetDef{ .tag = "label", .attrs = &.{.{ .name = "for", .value = "" }} } },
    .{ "select", SnippetDef{ .tag = "select", .attrs = &.{ .{ .name = "name", .value = "" }, .{ .name = "id", .value = "" } } } },
    .{ "opt", SnippetDef{ .tag = "option", .attrs = &.{.{ .name = "value", .value = "" }} } },
    .{ "option", SnippetDef{ .tag = "option", .attrs = &.{.{ .name = "value", .value = "" }} } },
    .{ "textarea", SnippetDef{ .tag = "textarea", .attrs = &.{ .{ .name = "name", .value = "" }, .{ .name = "id", .value = "" }, .{ .name = "cols", .value = "30" }, .{ .name = "rows", .value = "10" } } } },
    .{ "iframe", SnippetDef{ .tag = "iframe", .attrs = &.{ .{ .name = "src", .value = "" }, .{ .name = "frameborder", .value = "0" } } } },
    .{ "video", SnippetDef{ .tag = "video", .attrs = &.{.{ .name = "src", .value = "" }} } },
    .{ "audio", SnippetDef{ .tag = "audio", .attrs = &.{.{ .name = "src", .value = "" }} } },
    .{ "source", SnippetDef{ .tag = "source", .attrs = &.{ .{ .name = "src", .value = "" }, .{ .name = "type", .value = "" } } } },
    .{ "canvas", SnippetDef{ .tag = "canvas" } },
    .{ "bq", SnippetDef{ .tag = "blockquote" } },
    .{ "hdr", SnippetDef{ .tag = "header" } },
    .{ "ftr", SnippetDef{ .tag = "footer" } },
    .{ "mn", SnippetDef{ .tag = "main" } },
    .{ "sect", SnippetDef{ .tag = "section" } },
    .{ "art", SnippetDef{ .tag = "article" } },
    .{ "fig", SnippetDef{ .tag = "figure" } },
    .{ "figc", SnippetDef{ .tag = "figcaption" } },
    .{ "pic", SnippetDef{ .tag = "picture" } },
    .{ "str", SnippetDef{ .tag = "strong" } },
    .{ "ul+", SnippetDef{ .tag = "ul", .child_tag = "li" } },
    .{ "ol+", SnippetDef{ .tag = "ol", .child_tag = "li" } },
    .{ "dl+", SnippetDef{ .tag = "dl", .child_tag = "dt", .second_child_tag = "dd" } },
    .{ "table+", SnippetDef{ .tag = "table", .child_tag = "tr" } },
    .{ "select+", SnippetDef{ .tag = "select", .child_tag = "option" } },
    .{ "tr+", SnippetDef{ .tag = "tr", .child_tag = "td" } },
    .{ "colgroup+", SnippetDef{ .tag = "colgroup", .child_tag = "col" } },
});

const lorem_words = [_][]const u8{
    "Lorem",      "ipsum",     "dolor",        "sit",       "amet,",     "consectetur",
    "adipiscing", "elit.",     "Sed",          "do",        "eiusmod",   "tempor",
    "incididunt", "ut",        "labore",       "et",        "dolore",    "magna",
    "aliqua.",    "Ut",        "enim",         "ad",        "minim",     "veniam,",
    "quis",       "nostrud",   "exercitation", "ullamco",   "laboris",   "nisi",
    "ut",         "aliquip",   "ex",           "ea",        "commodo",   "consequat.",
    "Duis",       "aute",      "irure",        "dolor",     "in",        "reprehenderit",
    "in",         "voluptate", "velit",        "esse",      "cillum",    "dolore",
    "eu",         "fugiat",    "nulla",        "pariatur.", "Excepteur", "sint",
    "occaecat",   "cupidatat", "non",          "proident,", "sunt",      "in",
    "culpa",      "qui",       "officia",      "deserunt",  "mollit",    "anim",
    "id",         "est",       "laborum.",
};

pub fn isHtmlOrSvgTag(name: []const u8) bool {
    return html_svg_tags.has(name);
}

pub fn hasSnippet(name: []const u8) bool {
    return std.mem.eql(u8, name, "!") or std.mem.eql(u8, name, "html:5") or snippets.has(name);
}

fn Pool(comptime T: type, comptime stack_cap: usize, comptime hard_cap: usize) type {
    return struct {
        stack: [stack_cap]T = undefined,
        heap: ?[]T = null,
        len: usize = 0,

        fn deinit(self: *@This(), gpa: std.mem.Allocator) void {
            if (self.heap) |h| gpa.free(h);
            self.* = undefined;
        }

        fn slice(self: *const @This()) []const T {
            return if (self.heap) |h| h[0..self.len] else self.stack[0..self.len];
        }

        fn ptrAt(self: *@This(), idx: usize) *T {
            return if (self.heap) |h| &h[idx] else &self.stack[idx];
        }

        fn get(self: *const @This(), idx: usize) T {
            return if (self.heap) |h| h[idx] else self.stack[idx];
        }

        fn append(self: *@This(), gpa: std.mem.Allocator, val: T) error{ OutOfMemory, TooLarge }!usize {
            if (self.len >= hard_cap) return error.TooLarge;
            if (self.heap == null) {
                if (self.len < stack_cap) {
                    const idx = self.len;
                    self.stack[idx] = val;
                    self.len += 1;
                    return idx;
                }
                const new_cap = @min(hard_cap, stack_cap * 4);
                const buf = try gpa.alloc(T, new_cap);
                @memcpy(buf[0..self.len], self.stack[0..self.len]);
                self.heap = buf;
            } else if (self.len >= self.heap.?.len) {
                const old = self.heap.?;
                const new_cap = @min(hard_cap, old.len * 2);
                const buf = try gpa.realloc(old, new_cap);
                self.heap = buf;
            }
            const idx = self.len;
            self.heap.?[idx] = val;
            self.len += 1;
            return idx;
        }
    };
}

const NodeKind = enum { element, group, text };

const Attr = struct {
    name: []const u8,
    value: []const u8,
    is_expr: bool = false,
    is_bool: bool = false,
};

const Node = struct {
    kind: NodeKind,
    tag: []const u8 = "",
    id: []const u8 = "",
    classes_start: u16 = 0,
    classes_len: u16 = 0,
    attrs_start: u16 = 0,
    attrs_len: u16 = 0,
    text: []const u8 = "",
    lorem_count: u16 = 0,
    repeat: u16 = 1,
    has_implicit_tag: bool = false,
    first_child: i32 = -1,
    last_child: i32 = -1,
    next_sibling: i32 = -1,
    parent: i32 = -1,
};

const Tree = struct {
    gpa: std.mem.Allocator,
    src: []const u8,
    nodes: Pool(Node, 64, max_ast_nodes) = .{},
    classes: Pool([]const u8, 64, max_ast_nodes * 2) = .{},
    attrs: Pool(Attr, 64, max_ast_nodes * 2) = .{},
    root_first: i32 = -1,
    root_last: i32 = -1,

    fn deinit(self: *Tree) void {
        self.nodes.deinit(self.gpa);
        self.classes.deinit(self.gpa);
        self.attrs.deinit(self.gpa);
    }

    fn appendChild(self: *Tree, parent_idx: i32, child_idx: usize) void {
        const ci: i32 = @intCast(child_idx);
        self.nodes.ptrAt(child_idx).parent = parent_idx;
        if (parent_idx < 0) {
            if (self.root_first < 0) {
                self.root_first = ci;
            } else {
                self.nodes.ptrAt(@intCast(self.root_last)).next_sibling = ci;
            }
            self.root_last = ci;
            return;
        }
        const par = self.nodes.ptrAt(@intCast(parent_idx));
        if (par.first_child < 0) {
            par.first_child = ci;
        } else {
            self.nodes.ptrAt(@intCast(par.last_child)).next_sibling = ci;
        }
        par.last_child = ci;
    }
};

const ParseError = error{ OutOfMemory, TooLarge, InvalidAbbrev };

const Parser = struct {
    tree: *Tree,
    pos: usize = 0,

    fn peek(self: *const Parser) ?u8 {
        if (self.pos >= self.tree.src.len) return null;
        return self.tree.src[self.pos];
    }

    fn parseList(self: *Parser, parent_idx: i32, stop_at_rparen: bool, depth: u8) ParseError!void {
        if (depth > 32) return error.InvalidAbbrev;
        var active_parent = parent_idx;
        var last_node: i32 = -1;

        const first_idx = try self.parseTerm(depth);
        self.tree.appendChild(active_parent, first_idx);
        last_node = @intCast(first_idx);

        while (self.pos < self.tree.src.len) {
            const ch = self.tree.src[self.pos];
            if (stop_at_rparen and ch == ')') break;

            if (ch == '>') {
                self.pos += 1;
                active_parent = last_node;
                const next_idx = try self.parseTerm(depth);
                self.tree.appendChild(active_parent, next_idx);
                last_node = @intCast(next_idx);
            } else if (ch == '+') {
                self.pos += 1;
                active_parent = self.tree.nodes.get(@intCast(last_node)).parent;
                const next_idx = try self.parseTerm(depth);
                self.tree.appendChild(active_parent, next_idx);
                last_node = @intCast(next_idx);
            } else if (ch == '^') {
                var levels: usize = 0;
                while (self.pos < self.tree.src.len and self.tree.src[self.pos] == '^') {
                    self.pos += 1;
                    levels += 1;
                }
                var target = self.tree.nodes.get(@intCast(last_node)).parent;
                var k: usize = 0;
                while (k < levels and target != parent_idx and target >= 0) : (k += 1) {
                    target = self.tree.nodes.get(@intCast(target)).parent;
                }
                active_parent = target;
                const next_idx = try self.parseTerm(depth);
                self.tree.appendChild(active_parent, next_idx);
                last_node = @intCast(next_idx);
            } else {
                return error.InvalidAbbrev;
            }
        }
    }

    fn parseTerm(self: *Parser, depth: u8) ParseError!usize {
        if (self.pos >= self.tree.src.len) return error.InvalidAbbrev;
        if (self.tree.src[self.pos] == '(') {
            self.pos += 1;
            const grp_idx = try self.tree.nodes.append(self.tree.gpa, .{ .kind = .group });
            try self.parseList(@intCast(grp_idx), true, depth + 1);
            if (self.pos >= self.tree.src.len or self.tree.src[self.pos] != ')') {
                return error.InvalidAbbrev;
            }
            self.pos += 1;
            if (self.pos < self.tree.src.len and self.tree.src[self.pos] == '*') {
                self.tree.nodes.ptrAt(grp_idx).repeat = try self.parseMultiplier();
            }
            return grp_idx;
        }
        if (self.tree.src[self.pos] == '{') {
            const text_val = try self.parseBraceText();
            var repeat: u16 = 1;
            if (self.pos < self.tree.src.len and self.tree.src[self.pos] == '*') {
                repeat = try self.parseMultiplier();
            }
            return try self.tree.nodes.append(self.tree.gpa, .{
                .kind = .text,
                .text = text_val,
                .repeat = repeat,
            });
        }
        return try self.parseElement();
    }

    fn parseElement(self: *Parser) ParseError!usize {
        var node = Node{ .kind = .element };

        // 1. Optional tag name (may include `:variant` snippet key and `$` numbering).
        const tag_start = self.pos;
        if (self.pos < self.tree.src.len and isTagStart(self.tree.src[self.pos])) {
            self.pos += 1;
            while (self.pos < self.tree.src.len and isTagChar(self.tree.src[self.pos])) : (self.pos += 1) {}
            node.tag = self.tree.src[tag_start..self.pos];
        }

        const classes_start: u16 = @intCast(self.tree.classes.len);
        const attrs_start: u16 = @intCast(self.tree.attrs.len);
        var has_modifier = false;
        var has_multiplier = false;

        // 2. Modifiers: #id, .class, [attrs], {text}, and *N (allowed before or after {text})
        while (self.pos < self.tree.src.len) {
            const ch = self.tree.src[self.pos];
            if (ch == '#') {
                has_modifier = true;
                self.pos += 1;
                const s = self.pos;
                while (self.pos < self.tree.src.len and isClassOrIdChar(self.tree.src[self.pos])) : (self.pos += 1) {}
                if (self.pos == s) return error.InvalidAbbrev;
                node.id = self.tree.src[s..self.pos];
            } else if (ch == '.') {
                has_modifier = true;
                self.pos += 1;
                const s = self.pos;
                while (self.pos < self.tree.src.len and isClassOrIdChar(self.tree.src[self.pos])) : (self.pos += 1) {}
                if (self.pos == s) return error.InvalidAbbrev;
                _ = try self.tree.classes.append(self.tree.gpa, self.tree.src[s..self.pos]);
                node.classes_len += 1;
            } else if (ch == '[') {
                has_modifier = true;
                try self.parseAttrList(&node.attrs_len);
            } else if (ch == '{') {
                has_modifier = true;
                node.text = try self.parseBraceText();
            } else if (ch == '*' and !has_multiplier) {
                has_multiplier = true;
                node.repeat = try self.parseMultiplier();
            } else {
                break;
            }
        }
        node.classes_start = classes_start;
        node.attrs_start = attrs_start;

        if (node.tag.len == 0 and !has_modifier) return error.InvalidAbbrev;
        if (node.tag.len == 0) node.has_implicit_tag = true;

        // Check `lorem` / `loremN` pseudo-tag (only when no explicit modifiers conflict).
        if (parseLoremCount(node.tag)) |lcount| {
            if (!has_modifier) {
                node.lorem_count = lcount;
            }
        }

        return try self.tree.nodes.append(self.tree.gpa, node);
    }

    fn parseAttrList(self: *Parser, attrs_len: *u16) ParseError!void {
        self.pos += 1; // skip '['
        const src = self.tree.src;
        while (self.pos < src.len) {
            while (self.pos < src.len and (src[self.pos] == ' ' or src[self.pos] == '\t')) : (self.pos += 1) {}
            if (self.pos >= src.len) return error.InvalidAbbrev;
            if (src[self.pos] == ']') {
                self.pos += 1;
                return;
            }
            const name_start = self.pos;
            while (self.pos < src.len and src[self.pos] != '=' and src[self.pos] != ']' and
                src[self.pos] != ' ' and src[self.pos] != '\t') : (self.pos += 1)
            {}
            if (self.pos == name_start) return error.InvalidAbbrev;
            const attr_name = src[name_start..self.pos];

            if (self.pos < src.len and src[self.pos] == '=') {
                self.pos += 1;
                if (self.pos >= src.len) return error.InvalidAbbrev;
                const val_ch = src[self.pos];
                if (val_ch == '"' or val_ch == '\'') {
                    const quote = val_ch;
                    self.pos += 1;
                    const vs = self.pos;
                    while (self.pos < src.len and src[self.pos] != quote) : (self.pos += 1) {}
                    if (self.pos >= src.len) return error.InvalidAbbrev;
                    const attr_val = src[vs..self.pos];
                    self.pos += 1;
                    _ = try self.tree.attrs.append(self.tree.gpa, .{ .name = attr_name, .value = attr_val });
                    attrs_len.* += 1;
                } else if (val_ch == '{') {
                    const vs = self.pos;
                    var bdepth: usize = 1;
                    self.pos += 1;
                    while (self.pos < src.len and bdepth > 0) : (self.pos += 1) {
                        if (src[self.pos] == '{') bdepth += 1 else if (src[self.pos] == '}') bdepth -= 1;
                    }
                    if (bdepth != 0) return error.InvalidAbbrev;
                    _ = try self.tree.attrs.append(self.tree.gpa, .{
                        .name = attr_name,
                        .value = src[vs..self.pos],
                        .is_expr = true,
                    });
                    attrs_len.* += 1;
                } else {
                    const vs = self.pos;
                    while (self.pos < src.len and src[self.pos] != ']' and
                        src[self.pos] != ' ' and src[self.pos] != '\t') : (self.pos += 1)
                    {}
                    _ = try self.tree.attrs.append(self.tree.gpa, .{
                        .name = attr_name,
                        .value = src[vs..self.pos],
                    });
                    attrs_len.* += 1;
                }
            } else {
                _ = try self.tree.attrs.append(self.tree.gpa, .{
                    .name = attr_name,
                    .value = "",
                    .is_bool = true,
                });
                attrs_len.* += 1;
            }
        }
        return error.InvalidAbbrev;
    }

    fn parseBraceText(self: *Parser) ParseError![]const u8 {
        self.pos += 1; // skip '{'
        const src = self.tree.src;
        const start = self.pos;
        var depth: usize = 1;
        while (self.pos < src.len and depth > 0) : (self.pos += 1) {
            if (src[self.pos] == '{') depth += 1 else if (src[self.pos] == '}') {
                depth -= 1;
                if (depth == 0) {
                    const slice = src[start..self.pos];
                    self.pos += 1;
                    return slice;
                }
            }
        }
        return error.InvalidAbbrev;
    }

    fn parseMultiplier(self: *Parser) ParseError!u16 {
        self.pos += 1; // skip '*'
        const src = self.tree.src;
        const s = self.pos;
        while (self.pos < src.len and std.ascii.isDigit(src[self.pos])) : (self.pos += 1) {}
        if (self.pos == s) return error.InvalidAbbrev;
        const parsed = std.fmt.parseInt(usize, src[s..self.pos], 10) catch return @intCast(max_expanded_nodes);
        if (parsed == 0) return error.InvalidAbbrev;
        return @intCast(@min(parsed, max_expanded_nodes));
    }
};

fn isTagStart(c: u8) bool {
    return std.ascii.isAlphabetic(c);
}

fn isTagChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == ':' or c == '$';
}

fn isClassOrIdChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '$' or c == '@' or c == ':';
}

fn parseLoremCount(tag: []const u8) ?u16 {
    if (!std.mem.startsWith(u8, tag, "lorem")) return null;
    const rest = tag["lorem".len..];
    if (rest.len == 0) return 30;
    const n = std.fmt.parseInt(u16, rest, 10) catch return null;
    if (n == 0) return null;
    return @min(n, 500);
}

const NumberCtx = struct {
    idx: usize = 0,
    total: usize = 1,
};

const EmitError = error{ OutOfMemory, TooLarge };

const Emitter = struct {
    gpa: std.mem.Allocator,
    tree: *const Tree,
    opts: FormatOptions,
    out: std.ArrayList(u8) = .empty,
    emitted_nodes: usize = 0,
    caret_anchor: ?usize = null,
    caret_head: ?usize = null,
    indent_buf: [16]u8 = undefined,
    indent_len: u8 = 2,

    fn init(gpa: std.mem.Allocator, tree: *const Tree, opts: FormatOptions) Emitter {
        var e = Emitter{
            .gpa = gpa,
            .tree = tree,
            .opts = opts,
        };
        if (opts.insert_spaces) {
            const count = std.math.clamp(opts.tab_size, 1, 16);
            @memset(e.indent_buf[0..count], ' ');
            e.indent_len = count;
        } else {
            e.indent_buf[0] = '\t';
            e.indent_len = 1;
        }
        return e;
    }

    fn indentUnit(self: *const Emitter) []const u8 {
        return self.indent_buf[0..self.indent_len];
    }

    fn deinit(self: *Emitter) void {
        self.out.deinit(self.gpa);
    }

    fn appendSlice(self: *Emitter, s: []const u8) !void {
        if (self.out.items.len + s.len > max_output_bytes) return error.TooLarge;
        try self.out.appendSlice(self.gpa, s);
    }

    fn appendByte(self: *Emitter, b: u8) !void {
        if (self.out.items.len + 1 > max_output_bytes) return error.TooLarge;
        try self.out.append(self.gpa, b);
    }

    fn appendIndent(self: *Emitter, depth: usize) !void {
        try self.appendSlice(self.opts.base_indent);
        const unit = self.indentUnit();
        var d: usize = 0;
        while (d < depth) : (d += 1) {
            try self.appendSlice(unit);
        }
    }

    fn recordEmptyCaret(self: *Emitter, pos: usize) void {
        if (self.caret_anchor == null) {
            self.caret_anchor = pos;
            self.caret_head = pos;
        }
    }

    fn emitRoot(self: *Emitter) !void {
        var count: usize = 0;
        var cur = self.tree.root_first;
        while (cur >= 0) {
            const n = self.tree.nodes.get(@intCast(cur));
            count += n.repeat;
            cur = n.next_sibling;
        }
        const multiline = count > 1;
        cur = self.tree.root_first;
        var first = true;
        while (cur >= 0) {
            const n = self.tree.nodes.get(@intCast(cur));
            var r: usize = 0;
            while (r < n.repeat) : (r += 1) {
                if (!first and multiline) {
                    try self.appendSlice(self.opts.line_ending);
                    try self.appendIndent(0);
                }
                first = false;
                try self.emitNode(
                    n,
                    0,
                    .{ .idx = r, .total = n.repeat },
                    "",
                );
            }
            cur = n.next_sibling;
        }
    }

    fn emitNode(
        self: *Emitter,
        node: Node,
        depth: usize,
        num_ctx: NumberCtx,
        parent_tag: []const u8,
    ) EmitError!void {
        if (self.emitted_nodes >= max_expanded_nodes) return error.TooLarge;
        self.emitted_nodes += 1;

        switch (node.kind) {
            .text => {
                try self.appendNumbered(node.text, num_ctx);
                return;
            },
            .group => {
                var child = node.first_child;
                var count: usize = 0;
                while (child >= 0) {
                    const cn = self.tree.nodes.get(@intCast(child));
                    count += cn.repeat;
                    child = cn.next_sibling;
                }
                const multiline = count > 1;
                child = node.first_child;
                var first = true;
                while (child >= 0) {
                    const cn = self.tree.nodes.get(@intCast(child));
                    var r: usize = 0;
                    while (r < cn.repeat) : (r += 1) {
                        if (!first and multiline) {
                            try self.appendSlice(self.opts.line_ending);
                            try self.appendIndent(depth);
                        }
                        first = false;
                        const child_num: NumberCtx = if (cn.repeat > 1)
                            .{ .idx = r, .total = cn.repeat }
                        else
                            num_ctx;
                        try self.emitNode(cn, depth, child_num, parent_tag);
                    }
                    child = cn.next_sibling;
                }
                return;
            },
            .element => {},
        }

        if (node.lorem_count > 0) {
            try self.emitLorem(node.lorem_count, num_ctx.idx);
            return;
        }

        // Resolve tag & optional snippet definition.
        const raw_tag = if (node.has_implicit_tag)
            implicit_child_tags.get(parent_tag) orelse "div"
        else
            node.tag;

        const snip = snippets.get(raw_tag);
        const resolved_raw_tag = if (snip) |s| s.tag else raw_tag;

        // Materialize tag name (handling `$` in e.g. `h$*3`) into stack buffer.
        var tag_buf: [128]u8 = undefined;
        const tag_name = try formatNumberedSlice(resolved_raw_tag, num_ctx, &tag_buf);

        const is_void = self.opts.syntax != .xml and void_tags.has(tag_name);
        const has_explicit_children = node.first_child >= 0;
        const has_snippet_children = snip != null and snip.?.child_tag != null;
        const has_children = has_explicit_children or has_snippet_children;
        const is_self_closing_xml = self.opts.syntax == .xml and !has_children and node.text.len == 0;

        try self.appendByte('<');
        try self.appendSlice(tag_name);

        // Emit ID attribute if present.
        if (node.id.len > 0) {
            try self.appendSlice(" id=\"");
            try self.appendNumbered(node.id, num_ctx);
            try self.appendByte('"');
        }

        // Emit class / className attribute if present.
        if (node.classes_len > 0) {
            const class_attr = if (self.opts.syntax == .jsx) " className=\"" else " class=\"";
            try self.appendSlice(class_attr);
            const cls_slice = self.tree.classes.slice()[node.classes_start .. node.classes_start + node.classes_len];
            for (cls_slice, 0..) |cls, ci| {
                if (ci > 0) try self.appendByte(' ');
                try self.appendNumbered(cls, num_ctx);
            }
            try self.appendByte('"');
        }

        // Emit snippet default attributes unless overridden by explicit user attributes.
        const user_attrs = self.tree.attrs.slice()[node.attrs_start .. node.attrs_start + node.attrs_len];
        if (snip) |s| {
            for (s.attrs) |sa| {
                if (hasUserAttr(user_attrs, sa.name)) continue;
                try self.emitAttr(sa.name, sa.value, false, false, num_ctx);
            }
        }

        // Emit user attributes.
        for (user_attrs) |ua| {
            try self.emitAttr(ua.name, ua.value, ua.is_expr, ua.is_bool, num_ctx);
        }

        if (is_void) {
            if (self.opts.syntax == .jsx) {
                try self.appendSlice(" />");
            } else {
                try self.appendByte('>');
            }
            return;
        }
        if (is_self_closing_xml) {
            try self.appendSlice(" />");
            return;
        }

        try self.appendByte('>');

        if (node.text.len > 0) {
            try self.appendNumbered(node.text, num_ctx);
        }

        if (has_explicit_children) {
            const multiline = self.shouldFormatMultiline(node, tag_name);
            var child = node.first_child;
            var first = true;
            while (child >= 0) {
                const cn = self.tree.nodes.get(@intCast(child));
                var r: usize = 0;
                while (r < cn.repeat) : (r += 1) {
                    if (multiline) {
                        try self.appendSlice(self.opts.line_ending);
                        try self.appendIndent(depth + 1);
                    } else if (!first and cn.kind == .element) {
                        // Keep adjacent inline elements tight without extra whitespace.
                    }
                    first = false;
                    const child_num: NumberCtx = if (cn.repeat > 1)
                        .{ .idx = r, .total = cn.repeat }
                    else
                        num_ctx;
                    try self.emitNode(cn, depth + 1, child_num, tag_name);
                }
                child = cn.next_sibling;
            }
            if (multiline) {
                try self.appendSlice(self.opts.line_ending);
                try self.appendIndent(depth);
            }
        } else if (snip) |s| {
            if (s.child_tag) |ct| {
                try self.appendSlice(self.opts.line_ending);
                try self.appendIndent(depth + 1);
                try self.emitEmptyElement(ct);
                if (s.second_child_tag) |ct2| {
                    try self.appendSlice(self.opts.line_ending);
                    try self.appendIndent(depth + 1);
                    try self.emitEmptyElement(ct2);
                }
                try self.appendSlice(self.opts.line_ending);
                try self.appendIndent(depth);
            } else if (node.text.len == 0) {
                self.recordEmptyCaret(self.out.items.len);
            }
        } else if (node.text.len == 0) {
            self.recordEmptyCaret(self.out.items.len);
        }

        try self.appendSlice("</");
        try self.appendSlice(tag_name);
        try self.appendByte('>');
    }

    fn emitEmptyElement(self: *Emitter, tag: []const u8) !void {
        const is_void = self.opts.syntax != .xml and void_tags.has(tag);
        try self.appendByte('<');
        try self.appendSlice(tag);
        if (is_void) {
            if (self.opts.syntax == .jsx) {
                try self.appendSlice(" />");
            } else {
                try self.appendByte('>');
            }
            return;
        }
        try self.appendByte('>');
        self.recordEmptyCaret(self.out.items.len);
        try self.appendSlice("</");
        try self.appendSlice(tag);
        try self.appendByte('>');
    }

    fn emitAttr(
        self: *Emitter,
        raw_name: []const u8,
        raw_val: []const u8,
        is_expr: bool,
        is_bool: bool,
        num_ctx: NumberCtx,
    ) !void {
        const mapped_name = if (self.opts.syntax == .jsx) blk: {
            if (std.mem.eql(u8, raw_name, "class")) break :blk "className";
            if (std.mem.eql(u8, raw_name, "for")) break :blk "htmlFor";
            break :blk raw_name;
        } else raw_name;

        try self.appendByte(' ');
        try self.appendSlice(mapped_name);
        if (is_bool) return;
        try self.appendByte('=');
        if (is_expr) {
            try self.appendNumbered(raw_val, num_ctx);
            return;
        }
        try self.appendByte('"');
        if (raw_val.len == 0) {
            self.recordEmptyCaret(self.out.items.len);
        } else {
            try self.appendNumbered(raw_val, num_ctx);
        }
        try self.appendByte('"');
    }

    fn emitLorem(self: *Emitter, count: u16, repeat_idx: usize) !void {
        const offset = (repeat_idx * 7) % lorem_words.len;
        var w: usize = 0;
        while (w < count) : (w += 1) {
            if (w > 0) try self.appendByte(' ');
            const word = lorem_words[(offset + w) % lorem_words.len];
            try self.appendSlice(word);
        }
    }

    fn shouldFormatMultiline(self: *const Emitter, parent: Node, parent_tag: []const u8) bool {
        _ = parent_tag;
        var total_children: usize = 0;
        var child = parent.first_child;
        while (child >= 0) {
            const cn = self.tree.nodes.get(@intCast(child));
            total_children += cn.repeat;
            if (total_children > 1) return true;
            if (cn.kind == .group or cn.first_child >= 0) return true;
            if (cn.kind == .element and cn.lorem_count == 0) {
                const ctag = if (cn.has_implicit_tag) "div" else if (snippets.get(cn.tag)) |s| s.tag else cn.tag;
                if (!inline_tags.has(ctag)) return true;
            }
            child = cn.next_sibling;
        }
        return false;
    }

    fn appendNumbered(self: *Emitter, raw: []const u8, ctx: NumberCtx) !void {
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] == '$') {
                const consumed = try self.emitNumberToken(raw[i..], ctx);
                i += consumed;
            } else {
                try self.appendByte(raw[i]);
                i += 1;
            }
        }
    }

    fn emitNumberToken(self: *Emitter, slice: []const u8, ctx: NumberCtx) !usize {
        var pad: usize = 0;
        while (pad < slice.len and slice[pad] == '$') : (pad += 1) {}
        var pos = pad;
        var descending = false;
        var start_num: usize = 1;
        if (pos < slice.len and slice[pos] == '@') {
            pos += 1;
            if (pos < slice.len and slice[pos] == '-') {
                descending = true;
                pos += 1;
            }
            const d_start = pos;
            while (pos < slice.len and std.ascii.isDigit(slice[pos])) : (pos += 1) {}
            if (pos > d_start) {
                start_num = std.fmt.parseInt(usize, slice[d_start..pos], 10) catch 1;
            }
        }
        const value = if (descending)
            start_num + ctx.total - 1 - @min(ctx.idx, ctx.total - 1)
        else
            start_num + ctx.idx;

        var buf: [32]u8 = undefined;
        const digits = std.fmt.bufPrint(&buf, "{d}", .{value}) catch unreachable;
        if (digits.len < pad) {
            var z: usize = 0;
            while (z < pad - digits.len) : (z += 1) {
                try self.appendByte('0');
            }
        }
        try self.appendSlice(digits);
        return pos;
    }
};

fn formatNumberedSlice(raw: []const u8, ctx: NumberCtx, buf: *[128]u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '$') == null) return raw;
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '$') {
            var pad: usize = 0;
            while (i + pad < raw.len and raw[i + pad] == '$') : (pad += 1) {}
            var pos = i + pad;
            var descending = false;
            var start_num: usize = 1;
            if (pos < raw.len and raw[pos] == '@') {
                pos += 1;
                if (pos < raw.len and raw[pos] == '-') {
                    descending = true;
                    pos += 1;
                }
                const ds = pos;
                while (pos < raw.len and std.ascii.isDigit(raw[pos])) : (pos += 1) {}
                if (pos > ds) start_num = std.fmt.parseInt(usize, raw[ds..pos], 10) catch 1;
            }
            const val = if (descending)
                start_num + ctx.total - 1 - @min(ctx.idx, ctx.total - 1)
            else
                start_num + ctx.idx;
            var d_buf: [32]u8 = undefined;
            const digits = std.fmt.bufPrint(&d_buf, "{d}", .{val}) catch unreachable;
            if (digits.len < pad) {
                var z: usize = 0;
                while (z < pad - digits.len) : (z += 1) {
                    if (out_len >= buf.len) return error.TooLarge;
                    buf[out_len] = '0';
                    out_len += 1;
                }
            }
            if (out_len + digits.len > buf.len) return error.TooLarge;
            @memcpy(buf[out_len..][0..digits.len], digits);
            out_len += digits.len;
            i = pos;
        } else {
            if (out_len >= buf.len) return error.TooLarge;
            buf[out_len] = raw[i];
            out_len += 1;
            i += 1;
        }
    }
    return buf[0..out_len];
}

fn hasUserAttr(user_attrs: []const Attr, name: []const u8) bool {
    for (user_attrs) |ua| {
        if (std.mem.eql(u8, ua.name, name)) return true;
    }
    return false;
}

fn expandHtml5Boilerplate(gpa: std.mem.Allocator, opts: FormatOptions) error{OutOfMemory}!ExpandResult {
    var indent_buf: [16]u8 = undefined;
    const indent_unit: []const u8 = if (opts.insert_spaces) blk: {
        const count = std.math.clamp(opts.tab_size, 1, 16);
        @memset(indent_buf[0..count], ' ');
        break :blk indent_buf[0..count];
    } else "\t";

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    const eol = opts.line_ending;
    const base = opts.base_indent;

    try out.appendSlice(gpa, "<!DOCTYPE html>");
    try out.appendSlice(gpa, eol);
    try out.appendSlice(gpa, base);
    try out.appendSlice(gpa, "<html lang=\"en\">");
    try out.appendSlice(gpa, eol);
    try out.appendSlice(gpa, base);
    try out.appendSlice(gpa, "<head>");
    try out.appendSlice(gpa, eol);
    try out.appendSlice(gpa, base);
    try out.appendSlice(gpa, indent_unit);
    try out.appendSlice(gpa, "<meta charset=\"UTF-8\">");
    try out.appendSlice(gpa, eol);
    try out.appendSlice(gpa, base);
    try out.appendSlice(gpa, indent_unit);
    try out.appendSlice(gpa, "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1.0\">");
    try out.appendSlice(gpa, eol);
    try out.appendSlice(gpa, base);
    try out.appendSlice(gpa, indent_unit);
    try out.appendSlice(gpa, "<title>");
    const title_anchor = out.items.len;
    try out.appendSlice(gpa, "Document");
    const title_head = out.items.len;
    try out.appendSlice(gpa, "</title>");
    try out.appendSlice(gpa, eol);
    try out.appendSlice(gpa, base);
    try out.appendSlice(gpa, "</head>");
    try out.appendSlice(gpa, eol);
    try out.appendSlice(gpa, base);
    try out.appendSlice(gpa, "<body>");
    try out.appendSlice(gpa, eol);
    try out.appendSlice(gpa, base);
    try out.appendSlice(gpa, indent_unit);
    try out.appendSlice(gpa, eol);
    try out.appendSlice(gpa, base);
    try out.appendSlice(gpa, "</body>");
    try out.appendSlice(gpa, eol);
    try out.appendSlice(gpa, base);
    try out.appendSlice(gpa, "</html>");

    return .{
        .text = try out.toOwnedSlice(gpa),
        .anchor = title_anchor,
        .head = title_head,
    };
}

pub fn expand(gpa: std.mem.Allocator, abbrev: []const u8, opts: FormatOptions) error{OutOfMemory}!?ExpandResult {
    if (abbrev.len == 0 or opts.syntax == .none or opts.syntax == .css) return null;

    if (opts.syntax != .xml and (std.mem.eql(u8, abbrev, "!") or std.mem.eql(u8, abbrev, "html:5"))) {
        return try expandHtml5Boilerplate(gpa, opts);
    }

    var tree = Tree{ .gpa = gpa, .src = abbrev };
    defer tree.deinit();

    var parser = Parser{ .tree = &tree };
    parser.parseList(-1, false, 0) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge, error.InvalidAbbrev => return null,
    };
    if (parser.pos != abbrev.len) return null;

    var emitter = Emitter.init(gpa, &tree, opts);
    errdefer emitter.deinit();
    emitter.emitRoot() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge => {
            emitter.deinit();
            return null;
        },
    };

    const owned = try emitter.out.toOwnedSlice(gpa);
    const anchor = emitter.caret_anchor orelse owned.len;
    const head = emitter.caret_head orelse owned.len;
    return .{
        .text = owned,
        .anchor = anchor,
        .head = head,
    };
}
