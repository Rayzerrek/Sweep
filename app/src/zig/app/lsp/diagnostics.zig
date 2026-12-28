const std = @import("std");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;
const Diagnostic = types.Diagnostic;

pub const DiagCounts = struct {
    errors: u16 = 0,
    warnings: u16 = 0,
};

pub const DiagCategory = enum {
    none,
    unused_import,
    unused_symbol,
    undefined_symbol,
    unreachable_code,
    redeclared,
    duplicate_key,
    const_assign,
    syntax_error,
    css_unknown_property,
};

pub fn normalizeSource(raw: []const u8) []const u8 {
    if (raw.len == 0) return "";
    const Mapping = struct { alias: []const u8, canonical: []const u8 };
    const mappings = [_]Mapping{
        .{ .alias = "oxc", .canonical = "oxlint" },
        .{ .alias = "oxlint", .canonical = "oxlint" },
        .{ .alias = "oxc_language_server", .canonical = "oxlint" },
        .{ .alias = "ts", .canonical = "ts" },
        .{ .alias = "typescript", .canonical = "ts" },
        .{ .alias = "ts-ls", .canonical = "ts" },
        .{ .alias = "tsserver", .canonical = "ts" },
        .{ .alias = "vtsls", .canonical = "ts" },
        .{ .alias = "tsgo", .canonical = "ts" },
        .{ .alias = "tsc", .canonical = "ts" },
        .{ .alias = "eslint", .canonical = "eslint" },
        .{ .alias = "biome", .canonical = "biome" },
        .{ .alias = "ruff", .canonical = "ruff" },
        .{ .alias = "pyright", .canonical = "pyright" },
        .{ .alias = "basedpyright", .canonical = "basedpyright" },
        .{ .alias = "stylelint", .canonical = "stylelint" },
        .{ .alias = "golangci-lint", .canonical = "golangci-lint" },
        .{ .alias = "golangci-lint-langserver", .canonical = "golangci-lint" },
    };
    for (mappings) |m| {
        if (std.ascii.eqlIgnoreCase(raw, m.alias)) return m.canonical;
    }
    return raw;
}

fn containsFold(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    const limit = haystack.len - needle.len;
    while (i <= limit) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn anyFold(text: []const u8, needles: []const []const u8) bool {
    if (text.len == 0) return false;
    for (needles) |needle| {
        if (containsFold(text, needle)) return true;
    }
    return false;
}

pub fn classify(d: Diagnostic) DiagCategory {
    const unused_import_codes = [_][]const u8{ "f401", "reportunusedimport", "6192" };
    const unused_import_msgs = [_][]const u8{ "imported but unused", "unused import" };
    if (anyFold(d.code, &unused_import_codes) or anyFold(d.message, &unused_import_msgs)) {
        return .unused_import;
    }

    const unused_sym_codes = [_][]const u8{
        "no-unused-vars",
        "nounusedvariables",
        "nounusedlocals",
        "nounusedparameters",
        "f841",
        "reportunusedvariable",
        "6133",
        "6196",
        "6198",
    };
    const unused_sym_msgs = [_][]const u8{
        "never read",
        "never used",
        "not accessed",
        "unused variable",
        "unused parameter",
        "assigned to but never used",
    };
    if (anyFold(d.code, &unused_sym_codes) or anyFold(d.message, &unused_sym_msgs)) {
        return .unused_symbol;
    }

    const undef_codes = [_][]const u8{ "no-undef", "f821", "2304" };
    const undef_msgs = [_][]const u8{ "not defined", "cannot find name", "undeclared" };
    if (anyFold(d.code, &undef_codes) or anyFold(d.message, &undef_msgs)) {
        return .undefined_symbol;
    }

    const unreach_codes = [_][]const u8{ "no-unreachable", "7027" };
    const unreach_msgs = [_][]const u8{"unreachable"};
    if (anyFold(d.code, &unreach_codes) or anyFold(d.message, &unreach_msgs)) {
        return .unreachable_code;
    }

    const redecl_codes = [_][]const u8{ "no-redeclare", "2451", "f811" };
    const redecl_msgs = [_][]const u8{ "already defined", "redeclare" };
    if (anyFold(d.code, &redecl_codes) or anyFold(d.message, &redecl_msgs)) {
        return .redeclared;
    }

    const dupe_codes = [_][]const u8{ "no-dupe-keys", "1117", "f601" };
    const dupe_msgs = [_][]const u8{ "duplicate key", "duplicate property" };
    if (anyFold(d.code, &dupe_codes) or anyFold(d.message, &dupe_msgs)) {
        return .duplicate_key;
    }

    const const_codes = [_][]const u8{ "no-const-assign", "2588" };
    const const_msgs = [_][]const u8{ "assign to const", "because it is a constant" };
    if (anyFold(d.code, &const_codes) or anyFold(d.message, &const_msgs)) {
        return .const_assign;
    }

    const css_prop_codes = [_][]const u8{ "property-no-unknown", "unknownproperty" };
    const css_prop_msgs = [_][]const u8{"unknown property"};
    if (anyFold(d.code, &css_prop_codes) or anyFold(d.message, &css_prop_msgs)) {
        return .css_unknown_property;
    }

    const syntax_msgs = [_][]const u8{ "syntax error", "unexpected token" };
    if (anyFold(d.message, &syntax_msgs)) {
        return .syntax_error;
    }

    return .none;
}

fn categoriesMatch(a: DiagCategory, b: DiagCategory) bool {
    if (a == .none or b == .none) return false;
    if (a == b) return true;
    return (a == .unused_import and b == .unused_symbol) or (a == .unused_symbol and b == .unused_import);
}

fn spansOverlap(a: Diagnostic, b: Diagnostic) bool {
    const a_empty = a.start >= a.end;
    const b_empty = b.start >= b.end;
    if (!a_empty and !b_empty) {
        return a.start < b.end and b.start < a.end;
    }
    if (a_empty and b_empty) {
        return (@max(a.start, b.start) - @min(a.start, b.start)) <= 1;
    }
    const point = if (a_empty) a.start else b.start;
    const span = if (a_empty) b else a;
    return point >= span.start and point <= span.end;
}

fn nextNormChar(msg: []const u8, idx: *usize, had_space: *bool) ?u8 {
    while (idx.* < msg.len) {
        const c = msg[idx.*];
        idx.* += 1;
        if (c == '`' or c == '\'' or c == '"') continue;
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            had_space.* = true;
            continue;
        }
        return std.ascii.toLower(c);
    }
    return null;
}

fn messagesEqualNormalized(a: []const u8, b: []const u8) bool {
    const ta = std.mem.trimEnd(u8, a, ". \t\r\n");
    const tb = std.mem.trimEnd(u8, b, ". \t\r\n");
    var ia: usize = 0;
    var ib: usize = 0;
    var sa = false;
    var sb = false;
    while (true) {
        const ca = nextNormChar(ta, &ia, &sa);
        const cb = nextNormChar(tb, &ib, &sb);
        if (ca == null and cb == null) return true;
        if (ca == null or cb == null) return false;
        if (sa != sb and ia > 1 and ib > 1) return false;
        sa = false;
        sb = false;
        if (ca.? != cb.?) return false;
    }
}

fn isStopWord(w: []const u8) bool {
    const stops = [_][]const u8{
        "the",  "and",  "for",  "not",  "are", "but",
        "this", "that", "with", "from", "can", "has",
        "was",  "you",  "use",
    };
    for (stops) |s| {
        if (std.ascii.eqlIgnoreCase(w, s)) return true;
    }
    return false;
}

fn collectWords(msg: []const u8, out: *[24][]const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < msg.len and count < out.len) {
        while (i < msg.len and !(std.ascii.isAlphanumeric(msg[i]) or msg[i] == '_')) : (i += 1) {}
        const start = i;
        while (i < msg.len and (std.ascii.isAlphanumeric(msg[i]) or msg[i] == '_')) : (i += 1) {}
        const word = msg[start..i];
        if (word.len < 3 or isStopWord(word)) continue;
        var seen = false;
        for (out[0..count]) |prev| {
            if (std.ascii.eqlIgnoreCase(prev, word)) {
                seen = true;
                break;
            }
        }
        if (!seen) {
            out[count] = word;
            count += 1;
        }
    }
    return count;
}

fn highWordOverlap(a_msg: []const u8, b_msg: []const u8) bool {
    var wa: [24][]const u8 = undefined;
    var wb: [24][]const u8 = undefined;
    const ca = collectWords(a_msg, &wa);
    const cb = collectWords(b_msg, &wb);
    if (ca < 2 or cb < 2) return false;
    var shared: usize = 0;
    for (wa[0..ca]) |a| {
        for (wb[0..cb]) |b| {
            if (std.ascii.eqlIgnoreCase(a, b)) {
                shared += 1;
                break;
            }
        }
    }
    if (shared < 2) return false;
    const union_count = ca + cb - shared;
    return shared * 5 >= union_count * 3;
}

fn isDuplicateWithCats(
    a: Diagnostic,
    a_cat: *?DiagCategory,
    b: Diagnostic,
    b_cat: *?DiagCategory,
) bool {
    if (a.line != b.line) return false;
    if (!spansOverlap(a, b)) return false;

    const same_src = a.source.len > 0 and b.source.len > 0 and
        std.ascii.eqlIgnoreCase(normalizeSource(a.source), normalizeSource(b.source));
    if (same_src) {
        return messagesEqualNormalized(a.message, b.message);
    }

    if (messagesEqualNormalized(a.message, b.message)) return true;
    const ca = a_cat.* orelse blk: {
        const c = classify(a);
        a_cat.* = c;
        break :blk c;
    };
    const cb = b_cat.* orelse blk: {
        const c = classify(b);
        b_cat.* = c;
        break :blk c;
    };
    if (categoriesMatch(ca, cb)) return true;
    if (a.start == b.start and a.end == b.end and highWordOverlap(a.message, b.message)) return true;
    return false;
}

pub fn isDuplicate(a: Diagnostic, b: Diagnostic) bool {
    var ca: ?DiagCategory = null;
    var cb: ?DiagCategory = null;
    return isDuplicateWithCats(a, &ca, b, &cb);
}

pub fn preferCandidate(candidate: Diagnostic, existing: Diagnostic) bool {
    if (candidate.severity != existing.severity) return candidate.severity < existing.severity;
    if (candidate.from_linter != existing.from_linter) return candidate.from_linter;
    const cand_code = candidate.code.len > 0;
    const ex_code = existing.code.len > 0;
    if (cand_code != ex_code) return cand_code;
    const cand_len = candidate.end -| candidate.start;
    const ex_len = existing.end -| existing.start;
    if ((cand_len > 0) != (ex_len > 0)) return cand_len > 0;
    return cand_len < ex_len;
}

fn finalizeMerged(out: *std.ArrayList(Diagnostic)) DiagCounts {
    const Cmp = struct {
        fn less(_: void, a: Diagnostic, b: Diagnostic) bool {
            if (a.start != b.start) return a.start < b.start;
            if (a.severity != b.severity) return a.severity < b.severity;
            return a.from_linter and !b.from_linter;
        }
    };
    std.mem.sort(Diagnostic, out.items, {}, Cmp.less);

    var counts: DiagCounts = .{};
    for (out.items) |d| {
        if (d.severity == 1) counts.errors +|= 1 else if (d.severity == 2) counts.warnings +|= 1;
    }
    return counts;
}

pub fn mergeDeduplicate(
    gpa: Allocator,
    lists: []const []const Diagnostic,
    out: *std.ArrayList(Diagnostic),
) DiagCounts {
    out.clearRetainingCapacity();

    var non_empty: usize = 0;
    var single_list: []const Diagnostic = &.{};
    for (lists) |list| {
        if (list.len > 0) {
            non_empty += 1;
            single_list = list;
        }
    }
    if (non_empty == 0) return .{};

    const empty_bucket: u16 = std.math.maxInt(u16);
    var head: [256]u16 = @splat(empty_bucket);
    var tail: [256]u16 = @splat(empty_bucket);
    var next: [types.max_diagnostics]u16 = @splat(empty_bucket);

    // Fast path for a single server: skip cross-source classification and word-overlap scans.
    if (non_empty == 1) {
        for (single_list) |d| {
            const bucket: usize = d.line & 255;
            var matched: ?usize = null;
            var cur = head[bucket];
            while (cur != empty_bucket) : (cur = next[cur]) {
                const idx: usize = cur;
                const ex = out.items[idx];
                if (ex.line != d.line) continue;
                if (!spansOverlap(d, ex)) continue;
                if (messagesEqualNormalized(d.message, ex.message)) {
                    matched = idx;
                    break;
                }
            }
            if (matched) |idx| {
                if (preferCandidate(d, out.items[idx])) out.items[idx] = d;
            } else if (out.items.len < types.max_diagnostics) {
                const new_idx: u16 = @intCast(out.items.len);
                out.append(gpa, d) catch break;
                if (head[bucket] == empty_bucket) head[bucket] = new_idx else next[tail[bucket]] = new_idx;
                tail[bucket] = new_idx;
            }
        }
        return finalizeMerged(out);
    }

    var out_cats: [types.max_diagnostics]?DiagCategory = @splat(null);
    for (lists) |list| {
        for (list) |d| {
            const bucket: usize = d.line & 255;
            var d_cat: ?DiagCategory = null;
            var matched: ?usize = null;
            var cur = head[bucket];
            while (cur != empty_bucket) : (cur = next[cur]) {
                const idx: usize = cur;
                const ex = out.items[idx];
                if (ex.line != d.line) continue;
                if (isDuplicateWithCats(d, &d_cat, ex, &out_cats[idx])) {
                    matched = idx;
                    break;
                }
            }
            if (matched) |idx| {
                if (preferCandidate(d, out.items[idx])) {
                    out.items[idx] = d;
                    out_cats[idx] = d_cat;
                }
            } else if (out.items.len < types.max_diagnostics) {
                const new_idx: u16 = @intCast(out.items.len);
                out.append(gpa, d) catch break;
                out_cats[new_idx] = d_cat;
                if (head[bucket] == empty_bucket) head[bucket] = new_idx else next[tail[bucket]] = new_idx;
                tail[bucket] = new_idx;
            }
        }
    }

    return finalizeMerged(out);
}

test "normalizeSource maps known server aliases cleanly" {
    try std.testing.expectEqualStrings("oxlint", normalizeSource("oxc"));
    try std.testing.expectEqualStrings("oxlint", normalizeSource("oxc_language_server"));
    try std.testing.expectEqualStrings("ts", normalizeSource("typescript"));
    try std.testing.expectEqualStrings("ts", normalizeSource("vtsls"));
    try std.testing.expectEqualStrings("golangci-lint", normalizeSource("golangci-lint-langserver"));
    try std.testing.expectEqualStrings("custom-tool", normalizeSource("custom-tool"));
}

test "deduplicates overlapping ts and oxlint unused variable keeping oxlint" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(Diagnostic) = .empty;
    defer out.deinit(gpa);

    const ts_diags = [_]Diagnostic{.{
        .start = 6,
        .end = 11,
        .line = 0,
        .severity = 2,
        .source = "ts",
        .code = "6133",
        .from_linter = false,
        .message = "'unused' is declared but its value is never read.",
    }};
    const ox_diags = [_]Diagnostic{.{
        .start = 6,
        .end = 11,
        .line = 0,
        .severity = 2,
        .source = "oxlint",
        .code = "eslint(no-unused-vars)",
        .from_linter = true,
        .message = "Identifier 'unused' is declared but never used.",
    }};

    const counts = mergeDeduplicate(gpa, &.{ &ts_diags, &ox_diags }, &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings("oxlint", out.items[0].source);
    try std.testing.expectEqual(@as(u16, 0), counts.errors);
    try std.testing.expectEqual(@as(u16, 1), counts.warnings);
}

test "deduplicates pyright and ruff unused import keeping ruff" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(Diagnostic) = .empty;
    defer out.deinit(gpa);

    const py_diags = [_]Diagnostic{.{
        .start = 7,
        .end = 10,
        .line = 0,
        .severity = 2,
        .source = "pyright",
        .code = "reportUnusedImport",
        .from_linter = false,
        .message = "\"os\" is not accessed",
    }};
    const ruff_diags = [_]Diagnostic{.{
        .start = 7,
        .end = 10,
        .line = 0,
        .severity = 2,
        .source = "ruff",
        .code = "F401",
        .from_linter = true,
        .message = "`os` imported but unused",
    }};

    const counts = mergeDeduplicate(gpa, &.{ &py_diags, &ruff_diags }, &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings("ruff", out.items[0].source);
    try std.testing.expectEqual(@as(u16, 1), counts.warnings);
}

test "keeps distinct diagnostics from ts and oxlint on same span and lets error beat warning" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(Diagnostic) = .empty;
    defer out.deinit(gpa);

    const ts_diags = [_]Diagnostic{.{
        .start = 10,
        .end = 15,
        .line = 1,
        .severity = 1,
        .source = "ts",
        .code = "2322",
        .from_linter = false,
        .message = "Type 'string' is not assignable to type 'number'.",
    }};
    const ox_diags = [_]Diagnostic{.{
        .start = 10,
        .end = 15,
        .line = 1,
        .severity = 2,
        .source = "oxlint",
        .code = "eslint(no-magic-numbers)",
        .from_linter = true,
        .message = "No magic number: 42.",
    }};

    const counts = mergeDeduplicate(gpa, &.{ &ts_diags, &ox_diags }, &out);
    try std.testing.expectEqual(@as(usize, 2), out.items.len);
    try std.testing.expectEqual(@as(u16, 1), counts.errors);
    try std.testing.expectEqual(@as(u16, 1), counts.warnings);

    // Higher severity (Error) wins over Warning even when Warning is from linter.
    const ts_err = [_]Diagnostic{.{
        .start = 0,
        .end = 5,
        .line = 0,
        .severity = 1,
        .source = "ts",
        .code = "2304",
        .from_linter = false,
        .message = "Cannot find name 'foo'.",
    }};
    const ox_warn = [_]Diagnostic{.{
        .start = 0,
        .end = 5,
        .line = 0,
        .severity = 2,
        .source = "oxlint",
        .code = "eslint(no-undef)",
        .from_linter = true,
        .message = "'foo' is not defined.",
    }};
    _ = mergeDeduplicate(gpa, &.{ &ox_warn, &ts_err }, &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings("ts", out.items[0].source);
}

test "keeps distinct rules from same source on same span" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(Diagnostic) = .empty;
    defer out.deinit(gpa);

    const ox_diags = [_]Diagnostic{
        .{
            .start = 0,
            .end = 8,
            .line = 0,
            .severity = 2,
            .source = "oxlint",
            .code = "eslint(no-unused-vars)",
            .from_linter = true,
            .message = "Identifier 'x' is declared but never used.",
        },
        .{
            .start = 0,
            .end = 8,
            .line = 0,
            .severity = 2,
            .source = "oxlint",
            .code = "eslint(prefer-const)",
            .from_linter = true,
            .message = "'x' is never reassigned. Use 'const' instead.",
        },
    };
    _ = mergeDeduplicate(gpa, &.{&ox_diags}, &out);
    try std.testing.expectEqual(@as(usize, 2), out.items.len);
}

test "does not conflate read-only property assignment with const assign" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(Diagnostic) = .empty;
    defer out.deinit(gpa);

    const ts_diags = [_]Diagnostic{.{
        .start = 0,
        .end = 10,
        .line = 0,
        .severity = 1,
        .source = "ts",
        .code = "2540",
        .from_linter = false,
        .message = "Cannot assign to 'x' because it is a read-only property.",
    }};
    const ox_diags = [_]Diagnostic{.{
        .start = 0,
        .end = 10,
        .line = 0,
        .severity = 1,
        .source = "oxlint",
        .code = "eslint(no-const-assign)",
        .from_linter = true,
        .message = "Unexpected assignment to constant variable 'x'.",
    }};
    _ = mergeDeduplicate(gpa, &.{ &ts_diags, &ox_diags }, &out);
    try std.testing.expectEqual(@as(usize, 2), out.items.len);
}

test "deduplicates css unknown property between css-ls and stylelint" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(Diagnostic) = .empty;
    defer out.deinit(gpa);

    const css_diags = [_]Diagnostic{.{
        .start = 2,
        .end = 6,
        .line = 1,
        .severity = 2,
        .source = "css-ls",
        .code = "unknownProperties",
        .from_linter = false,
        .message = "Unknown property: 'colr'",
    }};
    const stylelint_diags = [_]Diagnostic{.{
        .start = 2,
        .end = 6,
        .line = 1,
        .severity = 2,
        .source = "stylelint",
        .code = "property-no-unknown",
        .from_linter = true,
        .message = "Unexpected unknown property \"colr\" (property-no-unknown)",
    }};
    _ = mergeDeduplicate(gpa, &.{ &css_diags, &stylelint_diags }, &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings("stylelint", out.items[0].source);
}

test "single-server fast-path deduplicates exact duplicates and keeps distinct diagnostics" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(Diagnostic) = .empty;
    defer out.deinit(gpa);

    const diags = [_]Diagnostic{
        .{
            .start = 0,
            .end = 5,
            .line = 0,
            .severity = 2,
            .source = "oxlint",
            .code = "eslint(no-unused-vars)",
            .from_linter = true,
            .message = "Identifier 'a' is unused.",
        },
        .{
            .start = 0,
            .end = 5,
            .line = 0,
            .severity = 1,
            .source = "oxlint",
            .code = "eslint(no-unused-vars)",
            .from_linter = true,
            .message = "Identifier 'a' is unused",
        },
        .{
            .start = 0,
            .end = 5,
            .line = 0,
            .severity = 2,
            .source = "oxlint",
            .code = "eslint(prefer-const)",
            .from_linter = true,
            .message = "'a' is never reassigned.",
        },
    };
    const counts = mergeDeduplicate(gpa, &.{&diags}, &out);
    try std.testing.expectEqual(@as(usize, 2), out.items.len);
    try std.testing.expectEqual(@as(u16, 1), counts.errors);
    try std.testing.expectEqual(@as(u16, 1), counts.warnings);
}
