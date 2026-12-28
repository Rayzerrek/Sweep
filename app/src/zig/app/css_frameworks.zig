const std = @import("std");
const fuzzy = @import("../workspace/fuzzy.zig");
const lsp_types = @import("lsp/types.zig");
const emmet_ctx = @import("../editor/emmet/context.zig");
const tailwind = @import("css_frameworks/tailwind.zig");
const bootstrap = @import("css_frameworks/bootstrap.zig");
const extra = @import("css_frameworks/extra.zig");

pub const max_results: usize = 32;
const max_package_json_bytes: usize = 64 * 1024;

pub const Detected = packed struct(u8) {
    tailwind: bool = false,
    bootstrap: bool = false,
    bulma: bool = false,
    daisyui: bool = false,
    _pad: u4 = 0,

    pub fn any(self: Detected) bool {
        return self.tailwind or self.bootstrap or self.bulma or self.daisyui;
    }

    pub fn merge(self: Detected, other: Detected) Detected {
        return .{
            .tailwind = self.tailwind or other.tailwind,
            .bootstrap = self.bootstrap or other.bootstrap,
            .bulma = self.bulma or other.bulma,
            .daisyui = self.daisyui or other.daisyui,
        };
    }
};

pub const ClassContext = struct {
    replace_start: usize,
    replace_end: usize,
    token: []const u8,
};

pub const Cache = struct {
    cached_root: ?[]u8 = null,
    detected: Detected = .{},
    valid: bool = false,

    pub fn invalidate(self: *Cache) void {
        self.valid = false;
    }

    pub fn deinit(self: *Cache, gpa: std.mem.Allocator) void {
        if (self.cached_root) |r| gpa.free(r);
        self.* = .{};
    }

    pub fn resolveWorkspace(
        self: *Cache,
        gpa: std.mem.Allocator,
        workspace_root: ?[]const u8,
    ) Detected {
        const root = workspace_root orelse return .{};
        const root_matches = if (self.cached_root) |cr| std.mem.eql(u8, cr, root) else false;
        if (!self.valid or !root_matches) {
            self.detected = detectWorkspace(gpa, root);
            if (!root_matches) {
                if (self.cached_root) |old| gpa.free(old);
                self.cached_root = gpa.dupe(u8, root) catch null;
            }
            self.valid = self.cached_root != null;
        }
        return self.detected;
    }

    /// Resolves detected CSS frameworks for `workspace_root` (cached in O(1) across
    /// keystrokes) and merges any CDN links found in `doc_head`.
    pub fn resolve(
        self: *Cache,
        gpa: std.mem.Allocator,
        workspace_root: ?[]const u8,
        doc_head: []const u8,
    ) Detected {
        var base = self.resolveWorkspace(gpa, workspace_root);
        if (doc_head.len > 0) {
            base = base.merge(detectFromHtmlHead(doc_head));
        }
        return base;
    }
};

fn detectWorkspace(gpa: std.mem.Allocator, root: []const u8) Detected {
    var io_impl: std.Io.Threaded = .init_single_threaded;
    defer io_impl.deinit();
    const io = io_impl.io();
    const cwd = std.Io.Dir.cwd();

    var out = Detected{};
    var path_buf: [1024]u8 = undefined;

    if (joinWin(&path_buf, root, "package.json")) |pkg_path| {
        if (cwd.readFileAlloc(io, pkg_path, gpa, .limited(max_package_json_bytes))) |bytes| {
            defer gpa.free(bytes);
            out = out.merge(detectFromPackageJson(bytes));
        } else |_| {}
    }

    if (!out.tailwind) {
        for ([_][]const u8{
            "tailwind.config.js",
            "tailwind.config.ts",
            "tailwind.config.mjs",
            "tailwind.config.cjs",
            "node_modules\\tailwindcss\\package.json",
        }) |rel| {
            if (joinWin(&path_buf, root, rel)) |p| {
                if (fileExists(io, cwd, p)) {
                    out.tailwind = true;
                    break;
                }
            }
        }
    }

    if (!out.bootstrap) {
        if (joinWin(&path_buf, root, "node_modules\\bootstrap\\package.json")) |p| {
            if (fileExists(io, cwd, p)) out.bootstrap = true;
        }
    }
    if (!out.bulma) {
        if (joinWin(&path_buf, root, "node_modules\\bulma\\package.json")) |p| {
            if (fileExists(io, cwd, p)) out.bulma = true;
        }
    }
    if (!out.daisyui) {
        if (joinWin(&path_buf, root, "node_modules\\daisyui\\package.json")) |p| {
            if (fileExists(io, cwd, p)) out.daisyui = true;
        }
    }

    return out;
}

fn fileExists(io: std.Io, cwd: std.Io.Dir, path: []const u8) bool {
    const f = cwd.openFile(io, path, .{}) catch return false;
    f.close(io);
    return true;
}

fn joinWin(buf: *[1024]u8, root: []const u8, rel: []const u8) ?[]const u8 {
    if (root.len == 0) return null;
    const need_sep = root[root.len - 1] != '\\' and root[root.len - 1] != '/';
    const total = root.len + @as(usize, @intFromBool(need_sep)) + rel.len;
    if (total > buf.len) return null;
    var p: usize = 0;
    @memcpy(buf[p..][0..root.len], root);
    p += root.len;
    if (need_sep) {
        buf[p] = '\\';
        p += 1;
    }
    @memcpy(buf[p..][0..rel.len], rel);
    p += rel.len;
    return buf[0..p];
}

/// Scans `package.json` bytes for framework package keys (`"pkg": ...`) without
/// allocating a JSON DOM.
pub fn detectFromPackageJson(bytes: []const u8) Detected {
    var d = Detected{};
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        if (bytes[i] != '"') continue;
        const ks = i + 1;
        var ke = ks;
        while (ke < bytes.len and bytes[ke] != '"' and ke - ks <= 48) : (ke += 1) {
            if (bytes[ke] == '\\' and ke + 1 < bytes.len) ke += 1;
        }
        if (ke >= bytes.len or bytes[ke] != '"') continue;
        const key = bytes[ks..ke];
        var j = ke + 1;
        while (j < bytes.len and (bytes[j] == ' ' or bytes[j] == '\t' or bytes[j] == '\r' or bytes[j] == '\n')) : (j += 1) {}
        i = ke;
        if (j >= bytes.len or bytes[j] != ':') continue;

        if (std.mem.eql(u8, key, "tailwindcss") or
            std.mem.startsWith(u8, key, "@tailwindcss/"))
        {
            d.tailwind = true;
        } else if (std.mem.eql(u8, key, "bootstrap") or
            std.mem.eql(u8, key, "react-bootstrap") or
            std.mem.eql(u8, key, "bootstrap-icons"))
        {
            d.bootstrap = true;
        } else if (std.mem.eql(u8, key, "bulma")) {
            d.bulma = true;
        } else if (std.mem.eql(u8, key, "daisyui")) {
            d.daisyui = true;
        }
    }
    return d;
}

/// Detects CDN links or `@import` directives inside the first chunk of a document.
pub fn detectFromHtmlHead(head_bytes: []const u8) Detected {
    return mergeFromHtmlHead(.{}, head_bytes);
}

/// Merges CDN detections from `head_bytes` into `existing`, skipping checks for
/// frameworks already detected in the workspace.
pub fn mergeFromHtmlHead(existing: Detected, head_bytes: []const u8) Detected {
    var d = existing;
    if (!d.tailwind and (containsIgnoreCase(head_bytes, "cdn.tailwindcss.com") or
        containsIgnoreCase(head_bytes, "tailwindcss")))
    {
        d.tailwind = true;
    }
    if (!d.bootstrap and (containsIgnoreCase(head_bytes, "bootstrap.min.css") or
        containsIgnoreCase(head_bytes, "bootstrap.css") or
        containsIgnoreCase(head_bytes, "cdn.jsdelivr.net/npm/bootstrap")))
    {
        d.bootstrap = true;
    }
    if (!d.bulma and (containsIgnoreCase(head_bytes, "bulma.min.css") or
        containsIgnoreCase(head_bytes, "bulma.css") or
        containsIgnoreCase(head_bytes, "npm/bulma")))
    {
        d.bulma = true;
    }
    if (!d.daisyui and containsIgnoreCase(head_bytes, "daisyui")) {
        d.daisyui = true;
    }
    return d;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    const limit = haystack.len - needle.len;
    while (i <= limit) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

/// Extracts the active CSS class token on `line_prefix` when the caret is inside
/// `class="..."`, `className="..."`, `className={cn("...")}`, or CSS `@apply ...`.
pub fn extractClassContext(line_prefix: []const u8, path: ?[]const u8) ?ClassContext {
    const fmt = emmet_ctx.formatFromPath(path);
    if (fmt == .none) return null;

    if (fmt == .css) {
        return extractApplyContext(line_prefix);
    }

    // Also allow `@apply` inside <style> blocks of HTML/Svelte/Vue.
    if (extractApplyContext(line_prefix)) |ctx| return ctx;

    const Frame = struct {
        quote: u8,
        is_class: bool,
        start: usize,
        brace_depth: usize = 0,
    };
    var stack: [8]Frame = undefined;
    var depth: usize = 0;

    var i: usize = 0;
    while (i < line_prefix.len) : (i += 1) {
        const ch = line_prefix[i];
        if (depth > 0) {
            const top = &stack[depth - 1];
            if (top.brace_depth > 0) {
                if (ch == '{') {
                    top.brace_depth += 1;
                    continue;
                }
                if (ch == '}') {
                    top.brace_depth -= 1;
                    if (top.brace_depth == 0) top.start = i + 1;
                    continue;
                }
                if (ch == '"' or ch == '\'' or ch == '`') {
                    if (depth < stack.len) {
                        stack[depth] = .{
                            .quote = ch,
                            .is_class = top.is_class or isClassQuoteStart(line_prefix[0..i], ch),
                            .start = i + 1,
                        };
                        depth += 1;
                    }
                    continue;
                }
                continue;
            }
            if (ch == '\\' and i + 1 < line_prefix.len) {
                i += 1;
                continue;
            }
            if (top.quote == '`' and ch == '$' and i + 1 < line_prefix.len and line_prefix[i + 1] == '{') {
                top.brace_depth = 1;
                i += 1;
                continue;
            }
            if (ch == top.quote) {
                depth -= 1;
            }
            continue;
        }
        if (ch == '"' or ch == '\'' or ch == '`') {
            stack[0] = .{
                .quote = ch,
                .is_class = isClassQuoteStart(line_prefix[0..i], ch),
                .start = i + 1,
            };
            depth = 1;
        }
    }

    if (depth == 0) return null;
    const active = stack[depth - 1];
    if (active.brace_depth > 0 or !active.is_class) return null;

    var tok_start = line_prefix.len;
    while (tok_start > active.start) {
        const prev = line_prefix[tok_start - 1];
        if (std.ascii.isWhitespace(prev) or prev == '{' or prev == '}') break;
        tok_start -= 1;
    }
    return .{
        .replace_start = tok_start,
        .replace_end = line_prefix.len,
        .token = line_prefix[tok_start..],
    };
}

fn extractApplyContext(line_prefix: []const u8) ?ClassContext {
    const trimmed = std.mem.trimStart(u8, line_prefix, " \t");
    if (!std.mem.startsWith(u8, trimmed, "@apply")) return null;
    if (trimmed.len == "@apply".len or !std.ascii.isWhitespace(trimmed["@apply".len])) return null;
    if (std.mem.indexOfAny(u8, trimmed, ";{}") != null) return null;

    var tok_start = line_prefix.len;
    while (tok_start > 0 and !std.ascii.isWhitespace(line_prefix[tok_start - 1])) : (tok_start -= 1) {}
    return .{
        .replace_start = tok_start,
        .replace_end = line_prefix.len,
        .token = line_prefix[tok_start..],
    };
}

fn isClassQuoteStart(before: []const u8, quote: u8) bool {
    const trimmed = std.mem.trimEnd(u8, before, " \t");
    if (trimmed.len == 0) return false;

    // 1. Direct `class="..."`, `className="..."`, `className='...'`, `classList="..."`
    if ((quote == '"' or quote == '\'') and trimmed[trimmed.len - 1] == '=') {
        const attr_part = std.mem.trimEnd(u8, trimmed[0 .. trimmed.len - 1], " \t");
        const ident = trailingIdent(attr_part);
        return std.mem.eql(u8, ident, "class") or
            std.mem.eql(u8, ident, "className") or
            std.mem.eql(u8, ident, "classList");
    }

    // 2. Inside `className={...}` or helper calls `cn(...)`, `clsx(...)`, `classNames(...)`, `twMerge(...)`, `cva(...)`
    var paren_depth: usize = 0;
    var brace_depth: usize = 0;
    var j = trimmed.len;
    var q: u8 = 0;
    while (j > 0) {
        j -= 1;
        const c = trimmed[j];
        if (q != 0) {
            if (c == q and (j == 0 or trimmed[j - 1] != '\\')) q = 0;
            continue;
        }
        if (c == '"' or c == '\'' or c == '`') {
            q = c;
            continue;
        }
        if (c == ')') {
            paren_depth += 1;
        } else if (c == '(') {
            if (paren_depth > 0) {
                paren_depth -= 1;
                continue;
            }
            const fn_name = trailingIdent(std.mem.trimEnd(u8, trimmed[0..j], " \t"));
            if (isClassHelperFn(fn_name)) return true;
            return false;
        } else if (c == '}') {
            brace_depth += 1;
        } else if (c == '{') {
            if (brace_depth > 0) {
                brace_depth -= 1;
                continue;
            }
            const attr_check = std.mem.trimEnd(u8, trimmed[0..j], " \t");
            if (attr_check.len > 0 and attr_check[attr_check.len - 1] == '=') {
                const ident = trailingIdent(std.mem.trimEnd(u8, attr_check[0 .. attr_check.len - 1], " \t"));
                if (std.mem.eql(u8, ident, "className") or std.mem.eql(u8, ident, "class")) return true;
            }
            return false;
        } else if (c == ';') {
            return false;
        }
    }
    return false;
}

fn isClassHelperFn(name: []const u8) bool {
    return std.mem.eql(u8, name, "cn") or
        std.mem.eql(u8, name, "clsx") or
        std.mem.eql(u8, name, "classNames") or
        std.mem.eql(u8, name, "classnames") or
        std.mem.eql(u8, name, "twMerge") or
        std.mem.eql(u8, name, "cva");
}

fn trailingIdent(s: []const u8) []const u8 {
    var k = s.len;
    while (k > 0 and (std.ascii.isAlphanumeric(s[k - 1]) or s[k - 1] == '_' or s[k - 1] == '$')) : (k -= 1) {}
    return s[k..];
}

const RankedItem = struct {
    score: i32,
    seq: u32,
    kind: u8,
    fw: []const u8,
    label_buf: [96]u8 = undefined,
    label_len: u8 = 0,
    detail_buf: [128]u8 = undefined,
    detail_len: u8 = 0,

    fn label(self: *const RankedItem) []const u8 {
        return self.label_buf[0..self.label_len];
    }

    fn detail(self: *const RankedItem) []const u8 {
        return self.detail_buf[0..self.detail_len];
    }
};

const Collector = struct {
    query: []const u8,
    items: [max_results]RankedItem = undefined,
    len: usize = 0,
    seq: u32 = 0,

    pub fn matchesSubseqCI(query: []const u8, candidate: []const u8) bool {
        if (query.len == 0) return true;
        if (query.len > candidate.len) return false;
        var qi: usize = 0;
        for (candidate) |c| {
            if (std.ascii.toLower(c) == std.ascii.toLower(query[qi])) {
                qi += 1;
                if (qi == query.len) return true;
            }
        }
        return false;
    }

    pub fn offer(self: *Collector, fw: []const u8, lbl: []const u8, css: []const u8, kind: u8) void {
        if (lbl.len == 0 or lbl.len > 96) return;
        const score = scoreCandidate(self.query, lbl, self.seq) orelse return;
        self.seq += 1;

        if (self.len == max_results and score <= self.items[self.len - 1].score) return;

        // Avoid duplicate class names across multiple enabled frameworks while keeping sorted order.
        for (self.items[0..self.len]) |*existing| {
            if (std.mem.eql(u8, existing.label(), lbl)) return;
        }

        var insert_at: usize = 0;
        while (insert_at < self.len and self.items[insert_at].score >= score) : (insert_at += 1) {}
        if (insert_at >= max_results) return;

        const new_len = @min(self.len + 1, max_results);
        if (new_len > insert_at + 1) {
            var k = new_len - 1;
            while (k > insert_at) : (k -= 1) {
                self.items[k] = self.items[k - 1];
            }
        }
        self.len = new_len;

        var entry = &self.items[insert_at];
        entry.score = score;
        entry.seq = self.seq;
        entry.kind = kind;
        entry.fw = fw;
        entry.label_len = @intCast(lbl.len);
        @memcpy(entry.label_buf[0..lbl.len], lbl);
        const dlen = @min(css.len, entry.detail_buf.len);
        entry.detail_len = @intCast(dlen);
        @memcpy(entry.detail_buf[0..dlen], css[0..dlen]);
    }
};

fn scoreCandidate(query: []const u8, candidate: []const u8, seq: u32) ?i32 {
    if (query.len == 0) {
        return 10_000 - @as(i32, @intCast(@min(seq, 9_999)));
    }
    if (query.len > candidate.len) return null;
    if (std.mem.eql(u8, query, candidate)) return 100_000;
    if (std.mem.startsWith(u8, candidate, query)) {
        return 50_000 - @as(i32, @intCast(candidate.len));
    }
    if (std.ascii.startsWithIgnoreCase(candidate, query)) {
        return 40_000 - @as(i32, @intCast(candidate.len));
    }
    const fscore = fuzzy.matchScoreWithBasename(query, candidate, 0) orelse return null;
    return fscore;
}

pub fn complete(
    arena: std.mem.Allocator,
    detected: Detected,
    token: []const u8,
    replace_start: usize,
    replace_end: usize,
    out: *std.ArrayList(lsp_types.Item),
) !void {
    out.clearRetainingCapacity();
    if (!detected.any()) return;

    var collector = Collector{ .query = token };
    if (detected.tailwind) tailwind.collect(token, &collector);
    if (detected.bootstrap) bootstrap.collect(token, &collector);
    if (detected.daisyui) extra.collectDaisyUi(&collector);
    if (detected.bulma) extra.collectBulma(&collector);

    if (collector.len == 0) return;

    try out.ensureTotalCapacity(arena, collector.len);
    for (collector.items[0..collector.len]) |*cand| {
        const lbl = try arena.dupe(u8, cand.label());
        const detail = try arena.dupe(u8, cand.detail());
        const label_detail = try std.fmt.allocPrint(arena, " {s}", .{cand.fw});
        const edits = try arena.alloc(lsp_types.Edit, 1);
        edits[0] = .{
            .start = replace_start,
            .end = replace_end,
            .text = lbl,
        };
        out.appendAssumeCapacity(.{
            .kind = cand.kind,
            .insert_format = 1,
            .resolved = true,
            .label = lbl,
            .label_detail = label_detail,
            .detail = detail,
            .filter_text = lbl,
            .edits = edits,
            .primary = 0,
        });
    }
}

// ---- Unit Tests ----

test "CSS framework detection from package.json and HTML head" {
    const pkg =
        \\{
        \\  "name": "bootstrap-demo-app",
        \\  "dependencies": {
        \\    "react": "^19.0.0",
        \\    "bootstrap": "^5.3.3"
        \\  },
        \\  "devDependencies": {
        \\    "tailwindcss": "^4.0.0",
        \\    "daisyui": "^4.12.0"
        \\  }
        \\}
    ;
    const d = detectFromPackageJson(pkg);
    try std.testing.expect(d.tailwind);
    try std.testing.expect(d.bootstrap);
    try std.testing.expect(d.daisyui);
    try std.testing.expect(!d.bulma);

    // Ensure project `"name": "bootstrap-demo-app"` alone does not trigger Bootstrap!
    const false_pkg =
        \\{ "name": "bootstrap", "dependencies": { "vite": "^6.0.0" } }
    ;
    try std.testing.expect(!detectFromPackageJson(false_pkg).any());

    // Ensure trailing backslash in malformed package.json never panics
    try std.testing.expect(!detectFromPackageJson("\"abc\\").any());

    const cdn = "<script src=\"https://cdn.tailwindcss.com\"></script><link href=\"bulma.min.css\">";
    const hd = detectFromHtmlHead(cdn);
    try std.testing.expect(hd.tailwind);
    try std.testing.expect(hd.bulma);
    try std.testing.expect(!hd.bootstrap);

    // Merging HTML CDN detections preserves existing workspace frameworks
    const merged = mergeFromHtmlHead(.{ .tailwind = true }, "<link href=\"bootstrap.min.css\">");
    try std.testing.expect(merged.tailwind);
    try std.testing.expect(merged.bootstrap);
}

test "Class context extraction detects HTML, JSX className, helper calls, and CSS @apply" {
    const c1 = extractClassContext("  <div class=\"flex items-c", "index.html").?;
    try std.testing.expectEqualStrings("items-c", c1.token);

    const c2 = extractClassContext("  <div class=\"", "App.svelte").?;
    try std.testing.expectEqualStrings("", c2.token);

    const c3 = extractClassContext("  <Card className={cn('p-4', ok && 'bg-bl", "Card.tsx").?;
    try std.testing.expectEqualStrings("bg-bl", c3.token);

    const c4 = extractClassContext("  @apply flex j", "styles.css").?;
    try std.testing.expectEqualStrings("j", c4.token);

    // Template literal interpolation edge cases
    try std.testing.expect(extractClassContext("  <div className={`flex ${isAct", "Card.tsx") == null);
    const c5 = extractClassContext("  <div className={`flex ${ok ? 'bg-bl", "Card.tsx").?;
    try std.testing.expectEqualStrings("bg-bl", c5.token);
    const c6 = extractClassContext("  <div className={`flex ${ok} items-c", "Card.tsx").?;
    try std.testing.expectEqualStrings("items-c", c6.token);

    // Non-class attributes must not trigger
    try std.testing.expect(extractClassContext("  <div id=\"flex", "index.html") == null);
    try std.testing.expect(extractClassContext("  const s = \"flex", "Card.tsx") == null);
    try std.testing.expect(extractClassContext("  <div class=\"p-4\" data-x=\"bg", "index.html") == null);
}

test "Tailwind, Bootstrap, Bulma, and DaisyUI completion ranking is bounded and leak-free" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var items: std.ArrayList(lsp_types.Item) = .empty;
    defer items.deinit(arena.allocator());

    // Tailwind prefix + color + variant
    try complete(arena.allocator(), .{ .tailwind = true }, "hover:bg-blue-5", 10, 25, &items);
    try std.testing.expect(items.items.len >= 2 and items.items.len <= max_results);
    try std.testing.expectEqualStrings("hover:bg-blue-50", items.items[0].label);
    try std.testing.expectEqualStrings("hover:bg-blue-500", items.items[1].label);
    try std.testing.expectEqual(@as(usize, 10), items.items[0].edits[0].start);
    try std.testing.expectEqual(@as(usize, 25), items.items[0].edits[0].end);

    // Stacked Tailwind variant prefix completion
    try complete(arena.allocator(), .{ .tailwind = true }, "sm:hov", 0, 6, &items);
    try std.testing.expect(items.items.len > 0);
    try std.testing.expectEqualStrings("sm:hover:", items.items[0].label);

    // Tailwind spacing
    try complete(arena.allocator(), .{ .tailwind = true }, "p-4", 0, 3, &items);
    try std.testing.expectEqualStrings("p-4", items.items[0].label);
    try std.testing.expect(std.mem.indexOf(u8, items.items[0].detail, "padding: 1rem") != null);

    // Bootstrap
    try complete(arena.allocator(), .{ .bootstrap = true }, "btn-pri", 0, 7, &items);
    try std.testing.expectEqualStrings("btn-primary", items.items[0].label);
    try std.testing.expectEqualStrings(" Bootstrap", items.items[0].label_detail);

    // Bulma + DaisyUI
    try complete(arena.allocator(), .{ .bulma = true, .daisyui = true }, "drawer-s", 0, 8, &items);
    try std.testing.expectEqualStrings("drawer-side", items.items[0].label);
    try std.testing.expectEqualStrings(" DaisyUI", items.items[0].label_detail);
}
