const std = @import("std");

pub const Options = struct {
    is_snippet: bool,
    line_ending: []const u8 = "\n",
    base_indent: []const u8 = "",
    tab_size: u8 = 4,
    insert_spaces: bool = true,
    followed_by_open_paren: bool = false,
    is_callable: bool = false,
};

pub const Expanded = struct {
    text: []u8,
    anchor: usize,
    head: usize,
    inside_call_parens: bool,
};

const Tabstop = struct {
    index: u32,
    start: usize,
    end: usize,
};

const Parser = struct {
    gpa: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    has_zero: bool = false,
    zero_start: usize = 0,
    zero_end: usize = 0,
    best_tabstop: ?Tabstop = null,

    fn deinit(self: *Parser) void {
        self.out.deinit(self.gpa);
    }

    fn recordTabstop(self: *Parser, index: u32, start: usize, end: usize) void {
        if (index == 0) {
            if (!self.has_zero) {
                self.has_zero = true;
                self.zero_start = start;
                self.zero_end = end;
            }
            return;
        }
        if (self.best_tabstop == null or index < self.best_tabstop.?.index) {
            self.best_tabstop = .{ .index = index, .start = start, .end = end };
        }
    }

    fn parseSegment(self: *Parser, src: []const u8, stop_at_brace: bool, depth: u8) !usize {
        var i: usize = 0;
        while (i < src.len) {
            const c = src[i];
            if (stop_at_brace and c == '}') return i;
            if (c == '\\' and i + 1 < src.len) {
                const nxt = src[i + 1];
                if (nxt == '$' or nxt == '}' or nxt == '\\') {
                    try self.out.append(self.gpa, nxt);
                    i += 2;
                    continue;
                }
            }
            if (c == '$') {
                if (i + 1 < src.len and src[i + 1] == '{') {
                    if (depth < 8) {
                        if (try self.tryBraceExpr(src[i + 2 ..], depth + 1)) |consumed| {
                            i += 2 + consumed;
                            continue;
                        }
                    }
                } else if (i + 1 < src.len and std.ascii.isDigit(src[i + 1])) {
                    var j = i + 1;
                    while (j < src.len and std.ascii.isDigit(src[j])) : (j += 1) {}
                    if (std.fmt.parseInt(u32, src[i + 1 .. j], 10)) |num| {
                        self.recordTabstop(num, self.out.items.len, self.out.items.len);
                        i = j;
                        continue;
                    } else |_| {}
                } else if (i + 1 < src.len and isVarStart(src[i + 1])) {
                    var j = i + 1;
                    while (j < src.len and isVarChar(src[j])) : (j += 1) {}
                    i = j;
                    continue;
                }
            }
            try self.out.append(self.gpa, c);
            i += 1;
        }
        return i;
    }

    fn tryBraceExpr(self: *Parser, rest: []const u8, depth: u8) error{OutOfMemory}!?usize {
        if (rest.len == 0) return null;
        if (std.ascii.isDigit(rest[0])) {
            var j: usize = 0;
            while (j < rest.len and std.ascii.isDigit(rest[j])) : (j += 1) {}
            const num = std.fmt.parseInt(u32, rest[0..j], 10) catch return null;
            if (j < rest.len and rest[j] == '}') {
                const pos = self.out.items.len;
                self.recordTabstop(num, pos, pos);
                return j + 1;
            }
            if (j < rest.len and rest[j] == ':') {
                const saved_len = self.out.items.len;
                const saved_best = self.best_tabstop;
                const saved_has_zero = self.has_zero;
                const saved_zs = self.zero_start;
                const saved_ze = self.zero_end;
                const body_consumed = try self.parseSegment(rest[j + 1 ..], true, depth);
                const end_idx = j + 1 + body_consumed;
                if (end_idx >= rest.len or rest[end_idx] != '}') {
                    self.out.items.len = saved_len;
                    self.best_tabstop = saved_best;
                    self.has_zero = saved_has_zero;
                    self.zero_start = saved_zs;
                    self.zero_end = saved_ze;
                    return null;
                }
                self.recordTabstop(num, saved_len, self.out.items.len);
                return end_idx + 1;
            }
            if (j < rest.len and rest[j] == '|') {
                if (findClosingChoice(rest[j + 1 ..])) |end_rel| {
                    const start = self.out.items.len;
                    try self.appendFirstChoice(rest[j + 1 ..][0..end_rel]);
                    self.recordTabstop(num, start, self.out.items.len);
                    return j + 1 + end_rel + 2; // "|}"
                }
                return null;
            }
            return null;
        }
        if (isVarStart(rest[0])) {
            var j: usize = 0;
            while (j < rest.len and isVarChar(rest[j])) : (j += 1) {}
            if (j < rest.len and rest[j] == '}') return j + 1;
            if (j < rest.len and rest[j] == ':') {
                const saved_len = self.out.items.len;
                const saved_best = self.best_tabstop;
                const saved_has_zero = self.has_zero;
                const saved_zs = self.zero_start;
                const saved_ze = self.zero_end;
                const body_consumed = try self.parseSegment(rest[j + 1 ..], true, depth);
                const end_idx = j + 1 + body_consumed;
                if (end_idx >= rest.len or rest[end_idx] != '}') {
                    self.out.items.len = saved_len;
                    self.best_tabstop = saved_best;
                    self.has_zero = saved_has_zero;
                    self.zero_start = saved_zs;
                    self.zero_end = saved_ze;
                    return null;
                }
                return end_idx + 1;
            }
        }
        return null;
    }

    fn appendFirstChoice(self: *Parser, body: []const u8) !void {
        var i: usize = 0;
        while (i < body.len) {
            if (body[i] == '\\' and i + 1 < body.len) {
                const nxt = body[i + 1];
                if (nxt == '|' or nxt == ',' or nxt == '\\' or nxt == '$') {
                    try self.out.append(self.gpa, nxt);
                    i += 2;
                    continue;
                }
            }
            if (body[i] == ',') break;
            try self.out.append(self.gpa, body[i]);
            i += 1;
        }
    }
};

fn findClosingChoice(body: []const u8) ?usize {
    var i: usize = 0;
    while (i < body.len) {
        if (body[i] == '\\' and i + 1 < body.len) {
            i += 2;
            continue;
        }
        if (body[i] == '|' and i + 1 < body.len and body[i + 1] == '}') return i;
        i += 1;
    }
    return null;
}

fn isVarStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isVarChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn remapOffset(raw_offset: usize, raw_pos: usize, out_pos: usize, tracked: usize, mapped: *usize, done: *bool) void {
    if (!done.* and tracked <= raw_pos) {
        mapped.* = out_pos - (raw_pos - tracked);
        done.* = true;
    }
    _ = raw_offset;
}

pub fn expand(gpa: std.mem.Allocator, raw: []const u8, opts: Options) !Expanded {
    var parser = Parser{ .gpa = gpa };
    errdefer parser.deinit();

    var anchor: usize = 0;
    var head: usize = 0;
    if (opts.is_snippet) {
        _ = try parser.parseSegment(raw, false, 0);
        if (parser.best_tabstop) |ts| {
            anchor = ts.start;
            head = ts.end;
        } else if (parser.has_zero) {
            anchor = parser.zero_start;
            head = parser.zero_end;
        } else {
            anchor = parser.out.items.len;
            head = parser.out.items.len;
        }
    } else {
        try parser.out.appendSlice(gpa, raw);
        anchor = parser.out.items.len;
        head = parser.out.items.len;
    }

    if (opts.followed_by_open_paren and (opts.is_callable or opts.is_snippet)) {
        if (std.mem.indexOfScalar(u8, parser.out.items, '(')) |paren_idx| {
            if (paren_idx > 0 and isIdentPrefix(parser.out.items[0..paren_idx])) {
                parser.out.items.len = paren_idx;
                anchor = paren_idx;
                head = paren_idx;
            }
        }
    }

    // Normalize EOL and indent subsequent lines when multiline.
    const raw_text = parser.out.items;
    if (std.mem.indexOfAny(u8, raw_text, "\r\n") != null) {
        var norm: std.ArrayList(u8) = .empty;
        errdefer norm.deinit(gpa);
        var mapped_anchor: usize = anchor;
        var mapped_head: usize = head;
        var anchor_done = false;
        var head_done = false;
        var i: usize = 0;
        var at_line_start = false;
        while (i < raw_text.len) {
            if (!anchor_done and i == anchor) {
                mapped_anchor = norm.items.len;
                anchor_done = true;
            }
            if (!head_done and i == head) {
                mapped_head = norm.items.len;
                head_done = true;
            }
            const c = raw_text[i];
            if (c == '\r' or c == '\n') {
                const step: usize = if (c == '\r' and i + 1 < raw_text.len and raw_text[i + 1] == '\n') 2 else 1;
                if (!anchor_done and anchor > i and anchor < i + step) {
                    mapped_anchor = norm.items.len;
                    anchor_done = true;
                }
                if (!head_done and head > i and head < i + step) {
                    mapped_head = norm.items.len;
                    head_done = true;
                }
                try norm.appendSlice(gpa, opts.line_ending);
                if (i + step < raw_text.len) {
                    try norm.appendSlice(gpa, opts.base_indent);
                }
                at_line_start = true;
                i += step;
                continue;
            }
            if (at_line_start and c == '\t' and opts.insert_spaces) {
                try norm.appendNTimes(gpa, ' ', @max(opts.tab_size, 1));
                i += 1;
                continue;
            }
            if (c != ' ' and c != '\t') at_line_start = false;
            try norm.append(gpa, c);
            i += 1;
        }
        if (!anchor_done) mapped_anchor = norm.items.len;
        if (!head_done) mapped_head = norm.items.len;
        parser.deinit();
        const owned = try norm.toOwnedSlice(gpa);
        const inside_parens = hasEnclosingCallParens(owned, mapped_anchor, mapped_head);
        return .{
            .text = owned,
            .anchor = mapped_anchor,
            .head = mapped_head,
            .inside_call_parens = inside_parens,
        };
    }

    const owned = try parser.out.toOwnedSlice(gpa);
    const inside_parens = hasEnclosingCallParens(owned, anchor, head);
    return .{
        .text = owned,
        .anchor = anchor,
        .head = head,
        .inside_call_parens = inside_parens,
    };
}

fn isIdentPrefix(s: []const u8) bool {
    for (s) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '$' and c < 0x80) return false;
    }
    return true;
}

fn hasEnclosingCallParens(text: []const u8, anchor: usize, head: usize) bool {
    const s = @min(anchor, head);
    const e = @max(anchor, head);
    if (s == 0 or e > text.len) return false;
    var depth: usize = 0;
    var found_open = false;
    for (text[0..s]) |c| {
        if (c == '(') {
            depth += 1;
            found_open = true;
        } else if (c == ')' and depth > 0) {
            depth -= 1;
        }
    }
    if (!found_open or depth == 0) return false;
    for (text[e..]) |c| {
        if (c == ')') return true;
    }
    return false;
}

pub fn cleanMarkdown(gpa: std.mem.Allocator, raw: []const u8, max_len: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var it = std.mem.splitScalar(u8, raw, '\n');
    var consecutive_blanks: usize = 0;
    var wrote_any = false;
    while (it.next()) |raw_line| {
        const line_no_cr = std.mem.trimEnd(u8, raw_line, "\r");
        const trimmed = std.mem.trim(u8, line_no_cr, " \t");
        if (std.mem.startsWith(u8, trimmed, "```")) continue;
        if (trimmed.len == 0) {
            if (!wrote_any or consecutive_blanks >= 1) continue;
            consecutive_blanks += 1;
            try out.append(gpa, '\n');
            continue;
        }
        consecutive_blanks = 0;
        wrote_any = true;
        const clean_end = std.mem.trimEnd(u8, line_no_cr, " \t");
        try appendCleanedInline(gpa, &out, clean_end);
        try out.append(gpa, '\n');
        if (out.items.len >= max_len) break;
    }

    while (out.items.len > 0 and out.items[out.items.len - 1] == '\n') {
        out.items.len -= 1;
    }
    if (out.items.len > max_len) {
        var cut = max_len;
        while (cut > 0 and (out.items[cut] & 0xC0) == 0x80) cut -= 1;
        out.items.len = cut;
    }
    return out.toOwnedSlice(gpa);
}

fn appendCleanedInline(gpa: std.mem.Allocator, out: *std.ArrayList(u8), line: []const u8) !void {
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == '[' and i + 1 < line.len) {
            if (std.mem.indexOfPos(u8, line, i + 1, "](")) |mid| {
                if (std.mem.indexOfScalarPos(u8, line, mid + 2, ')')) |close| {
                    try out.appendSlice(gpa, line[i + 1 .. mid]);
                    i = close + 1;
                    continue;
                }
            }
        }
        if (line[i] == '&') {
            const entities = [_]struct { seq: []const u8, ch: u8 }{
                .{ .seq = "&nbsp;", .ch = ' ' },
                .{ .seq = "&lt;", .ch = '<' },
                .{ .seq = "&gt;", .ch = '>' },
                .{ .seq = "&amp;", .ch = '&' },
                .{ .seq = "&quot;", .ch = '"' },
                .{ .seq = "&#39;", .ch = '\'' },
            };
            var matched = false;
            for (entities) |ent| {
                if (std.mem.startsWith(u8, line[i..], ent.seq)) {
                    try out.append(gpa, ent.ch);
                    i += ent.seq.len;
                    matched = true;
                    break;
                }
            }
            if (matched) continue;
        }
        try out.append(gpa, line[i]);
        i += 1;
    }
}

test "snippet expansion handles tabstops, choices, nesting, paren dedup, and indent" {
    const gpa = std.testing.allocator;

    const s1 = try expand(gpa, "foo(${1:bar}, ${2:baz})$0", .{ .is_snippet = true });
    defer gpa.free(s1.text);
    try std.testing.expectEqualStrings("foo(bar, baz)", s1.text);
    try std.testing.expectEqual(@as(usize, 4), s1.anchor);
    try std.testing.expectEqual(@as(usize, 7), s1.head);
    try std.testing.expect(s1.inside_call_parens);

    const s2 = try expand(gpa, "print($1)$0", .{ .is_snippet = true });
    defer gpa.free(s2.text);
    try std.testing.expectEqualStrings("print()", s2.text);
    try std.testing.expectEqual(@as(usize, 6), s2.anchor);
    try std.testing.expectEqual(@as(usize, 6), s2.head);
    try std.testing.expect(s2.inside_call_parens);

    const s3 = try expand(gpa, "${1|alpha,beta|} + \\$x", .{ .is_snippet = true });
    defer gpa.free(s3.text);
    try std.testing.expectEqualStrings("alpha + $x", s3.text);
    try std.testing.expectEqual(@as(usize, 0), s3.anchor);
    try std.testing.expectEqual(@as(usize, 5), s3.head);

    const s4 = try expand(gpa, "fn(${1:a})", .{
        .is_snippet = true,
        .followed_by_open_paren = true,
        .is_callable = true,
    });
    defer gpa.free(s4.text);
    try std.testing.expectEqualStrings("fn", s4.text);
    try std.testing.expect(!s4.inside_call_parens);

    const s5 = try expand(gpa, "if cond {\n\t${1:body}\n}", .{
        .is_snippet = true,
        .line_ending = "\r\n",
        .base_indent = "    ",
        .tab_size = 2,
        .insert_spaces = true,
    });
    defer gpa.free(s5.text);
    try std.testing.expectEqualStrings("if cond {\r\n      body\r\n    }", s5.text);
    try std.testing.expectEqualStrings("body", s5.text[s5.anchor..s5.head]);

    const md = try cleanMarkdown(gpa, "```zig\nfn foo() void\n```\n\n\nSee [docs](https://example.com) &amp; `&lt;T&gt;`", 256);
    defer gpa.free(md);
    try std.testing.expectEqualStrings("fn foo() void\n\nSee docs & `<T>`", md);
}
