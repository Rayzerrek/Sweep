const std = @import("std");
const pt = @import("../piece_table.zig");
const syntax = @import("../syntax.zig");
const visual_col = @import("../visual_col.zig");
const context = @import("context.zig");

const PieceTable = pt.PieceTable;
const Language = syntax.Language;
const LexState = syntax.LexState;

pub const max_scan_line_bytes = 2048;

pub const NewlinePlan = struct {
    edit_start: usize,
    edit_end: usize,
    buf: [512]u8 = undefined,
    len: usize = 0,
    caret_rel: usize = 0,

    pub fn text(self: *const NewlinePlan) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const ElectricOutdentPlan = struct {
    edit_start: usize,
    edit_end: usize,
    buf: [256]u8 = undefined,
    len: usize = 0,

    pub fn text(self: *const ElectricOutdentPlan) []const u8 {
        return self.buf[0..self.len];
    }
};

const html_void_tags = std.StaticStringMap(void).initComptime(.{
    .{"area"},  .{"base"}, .{"br"},   .{"col"},   .{"embed"},  .{"hr"},    .{"img"},
    .{"input"}, .{"link"}, .{"meta"}, .{"param"}, .{"source"}, .{"track"}, .{"wbr"},
});

pub fn computeNewlinePlan(
    table: *const PieceTable,
    lang: Language,
    start_state: LexState,
    sel_start: usize,
    sel_end: usize,
    tab_size: u8,
    insert_spaces: bool,
) NewlinePlan {
    const eol = table.line_ending.bytes();
    const lc = table.offsetToLineCol(sel_start);
    const lr = table.lineRange(lc.line);
    const line_len = lr.end - lr.start;
    const safe_len = @min(line_len, max_scan_line_bytes);

    var line_buf: [max_scan_line_bytes]u8 = undefined;
    if (safe_len > 0) {
        _ = table.copyRange(lr.start, lr.start + safe_len, line_buf[0..safe_len]);
    }
    const line = line_buf[0..safe_len];

    const col_start = @min(sel_start -| lr.start, line.len);
    const col_end = @min(sel_end -| lr.start, line.len);

    var base_indent_len: usize = 0;
    while (base_indent_len < col_start and (line[base_indent_len] == ' ' or line[base_indent_len] == '\t')) : (base_indent_len += 1) {}
    const base_indent = line[0..base_indent_len];

    var unit_buf: [16]u8 = undefined;
    const unit_len: usize = if (insert_spaces) @min(@max(@as(usize, tab_size), 1), unit_buf.len) else 1;
    if (insert_spaces) {
        @memset(unit_buf[0..unit_len], ' ');
    } else {
        unit_buf[0] = '\t';
    }
    const unit = unit_buf[0..unit_len];

    const before = line[0..col_start];
    const after = if (sel_end <= lr.end and col_end <= line.len) line[col_end..] else "";

    const ctx = context.scanContextBefore(lang, start_state, before);
    const before_trimmed = std.mem.trimEnd(u8, before, " \t");
    const after_trimmed = std.mem.trimStart(u8, after, " \t");

    // 1. Split between matching bracket pair or HTML open/close tag
    const can_split_pair = (!ctx.in_comment and (!ctx.in_string or ctx.string_allows_brace_pair));
    if (can_split_pair and before_trimmed.len > 0 and after_trimmed.len > 0) {
        const last_b = before_trimmed[before_trimmed.len - 1];
        const first_a = after_trimmed[0];
        const is_bracket_pair = (last_b == '{' and first_a == '}') or
            (last_b == '(' and first_a == ')') or
            (last_b == '[' and first_a == ']');
        const is_html_pair = (lang == .html_css and endsWithOpeningHtmlTag(before_trimmed) and std.mem.startsWith(u8, after_trimmed, "</"));

        if (is_bracket_pair or is_html_pair) {
            const edit_s = lr.start + before_trimmed.len;
            const edit_e = lr.start + line.len - after_trimmed.len;
            return buildSplitNewlinePlan(edit_s, edit_e, eol, base_indent, unit);
        }
    }

    // Consume horizontal whitespace immediately following the selection/caret
    var after_ws_len: usize = 0;
    while (after_ws_len < after.len and (after[after_ws_len] == ' ' or after[after_ws_len] == '\t')) : (after_ws_len += 1) {}
    const edit_end = sel_end + after_ws_len;

    // 2. Increase indent (+1 unit) or Python dedent (-1 unit)
    if (!ctx.in_string and !ctx.in_comment) {
        const code_before = stripTrailingCommentAndWs(lang, before);
        if (shouldIncreaseIndent(lang, code_before)) {
            return buildSimpleNewlinePlan(sel_start, edit_end, eol, base_indent, unit);
        }
        if (lang == .python and sel_start == sel_end and after_trimmed.len == 0 and isPythonDedentStatement(code_before)) {
            const dedented = trimOneIndentUnit(base_indent, unit_len);
            return buildSimpleNewlinePlan(sel_start, edit_end, eol, dedented, "");
        }
    }

    // 3. Default: preserve base indent
    return buildSimpleNewlinePlan(sel_start, edit_end, eol, base_indent, "");
}

fn buildSimpleNewlinePlan(edit_s: usize, edit_e: usize, eol: []const u8, indent: []const u8, extra: []const u8) NewlinePlan {
    var plan = NewlinePlan{ .edit_start = edit_s, .edit_end = edit_e };
    const max_indent = @min(indent.len, plan.buf.len -| (eol.len + extra.len));
    var pos: usize = 0;
    @memcpy(plan.buf[pos .. pos + eol.len], eol);
    pos += eol.len;
    @memcpy(plan.buf[pos .. pos + max_indent], indent[0..max_indent]);
    pos += max_indent;
    const max_extra = @min(extra.len, plan.buf.len - pos);
    @memcpy(plan.buf[pos .. pos + max_extra], extra[0..max_extra]);
    pos += max_extra;
    plan.len = pos;
    plan.caret_rel = pos;
    return plan;
}

fn buildSplitNewlinePlan(edit_s: usize, edit_e: usize, eol: []const u8, indent: []const u8, unit: []const u8) NewlinePlan {
    var plan = NewlinePlan{ .edit_start = edit_s, .edit_end = edit_e };
    const fixed_overhead = eol.len * 2 + unit.len;
    const max_indent = @min(indent.len, (plan.buf.len -| fixed_overhead) / 2);
    var pos: usize = 0;
    @memcpy(plan.buf[pos .. pos + eol.len], eol);
    pos += eol.len;
    @memcpy(plan.buf[pos .. pos + max_indent], indent[0..max_indent]);
    pos += max_indent;
    @memcpy(plan.buf[pos .. pos + unit.len], unit);
    pos += unit.len;
    plan.caret_rel = pos;
    @memcpy(plan.buf[pos .. pos + eol.len], eol);
    pos += eol.len;
    @memcpy(plan.buf[pos .. pos + max_indent], indent[0..max_indent]);
    pos += max_indent;
    plan.len = pos;
    return plan;
}

fn trimOneIndentUnit(indent: []const u8, unit_len: usize) []const u8 {
    if (indent.len == 0) return indent;
    if (indent[indent.len - 1] == '\t') return indent[0 .. indent.len - 1];
    var spaces: usize = 0;
    while (spaces < unit_len and spaces < indent.len and indent[indent.len - 1 - spaces] == ' ') : (spaces += 1) {}
    return indent[0 .. indent.len - spaces];
}

fn stripTrailingCommentAndWs(lang: Language, before: []const u8) []const u8 {
    var end = before.len;
    var in_str: u8 = 0;
    var i: usize = 0;
    var last_block_start: ?usize = null;
    while (i < before.len) {
        const c = before[i];
        if (in_str != 0) {
            if (c == '\\' and i + 1 < before.len) {
                i += 2;
                continue;
            }
            if (c == in_str) in_str = 0;
            i += 1;
            continue;
        }
        if (c == '"' or c == '\'' or ((lang == .ts_js or lang == .go) and c == '`')) {
            in_str = c;
            i += 1;
            continue;
        }
        if (context.hasSlashLineComment(lang) and c == '/' and i + 1 < before.len and before[i + 1] == '/') {
            end = i;
            break;
        }
        if ((lang == .python or lang == .shell) and c == '#') {
            end = i;
            break;
        }
        if (lang == .lua and c == '-' and i + 1 < before.len and before[i + 1] == '-') {
            end = i;
            break;
        }
        if (context.hasSlashBlockComment(lang) and c == '/' and i + 1 < before.len and before[i + 1] == '*') {
            last_block_start = i;
            if (std.mem.indexOfPos(u8, before, i + 2, "*/")) |close| {
                i = close + 2;
                continue;
            } else {
                end = i;
                break;
            }
        }
        i += 1;
    }
    var trimmed = std.mem.trimEnd(u8, before[0..end], " \t");
    if (last_block_start != null and std.mem.endsWith(u8, trimmed, "*/")) {
        if (std.mem.lastIndexOf(u8, trimmed, "/*")) |open_c| {
            trimmed = std.mem.trimEnd(u8, trimmed[0..open_c], " \t");
        }
    }
    return trimmed;
}

fn shouldIncreaseIndent(lang: Language, code_before: []const u8) bool {
    if (code_before.len == 0) return false;
    const last = code_before[code_before.len - 1];
    if (last == '{' or last == '(' or last == '[') return true;

    if (lang == .python and last == ':') return true;

    if (last == ':' and (lang == .c_cpp or lang == .ts_js or lang == .java or lang == .go or lang == .hlsl)) {
        const trimmed = std.mem.trimStart(u8, code_before, " \t");
        if (startsWithKeyword(trimmed, "case") or
            startsWithKeyword(trimmed, "default") or
            startsWithKeyword(trimmed, "public") or
            startsWithKeyword(trimmed, "private") or
            startsWithKeyword(trimmed, "protected"))
        {
            return true;
        }
    }

    if (lang == .lua) {
        if (endsWithKeyword(code_before, "then") or
            endsWithKeyword(code_before, "do") or
            endsWithKeyword(code_before, "else") or
            endsWithKeyword(code_before, "repeat"))
        {
            return true;
        }
        if (last == ')' and containsKeyword(code_before, "function")) return true;
    }

    if (lang == .shell) {
        if (endsWithKeyword(code_before, "then") or
            endsWithKeyword(code_before, "do") or
            endsWithKeyword(code_before, "else"))
        {
            return true;
        }
    }

    if (lang == .html_css and endsWithOpeningHtmlTag(code_before)) return true;

    return false;
}

fn isPythonDedentStatement(code_before: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, code_before, " \t");
    return startsWithKeyword(trimmed, "return") or
        startsWithKeyword(trimmed, "pass") or
        startsWithKeyword(trimmed, "break") or
        startsWithKeyword(trimmed, "continue") or
        startsWithKeyword(trimmed, "raise");
}

fn startsWithKeyword(s: []const u8, kw: []const u8) bool {
    if (!std.mem.startsWith(u8, s, kw)) return false;
    return s.len == kw.len or !isIdentByte(s[kw.len]);
}

fn endsWithKeyword(s: []const u8, kw: []const u8) bool {
    if (!std.mem.endsWith(u8, s, kw)) return false;
    if (s.len == kw.len) return true;
    return !isIdentByte(s[s.len - kw.len - 1]);
}

fn containsKeyword(s: []const u8, kw: []const u8) bool {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, s, pos, kw)) |idx| {
        const left_ok = idx == 0 or !isIdentByte(s[idx - 1]);
        const right_ok = idx + kw.len == s.len or !isIdentByte(s[idx + kw.len]);
        if (left_ok and right_ok) return true;
        pos = idx + kw.len;
    }
    return false;
}

fn isIdentByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn endsWithOpeningHtmlTag(s: []const u8) bool {
    if (s.len < 3 or s[s.len - 1] != '>') return false;
    if (s[s.len - 2] == '/') return false; // self-closing <tag />
    const lt = std.mem.lastIndexOfScalar(u8, s, '<') orelse return false;
    if (lt + 1 >= s.len) return false;
    const after_lt = s[lt + 1];
    if (after_lt == '/' or after_lt == '!' or after_lt == '?') return false;
    var name_end = lt + 1;
    while (name_end < s.len - 1 and (std.ascii.isAlphanumeric(s[name_end]) or s[name_end] == '-' or s[name_end] == '_')) : (name_end += 1) {}
    const tag = s[lt + 1 .. name_end];
    if (tag.len == 0) return false;
    if (tag.len > 8) return true;
    var lower: [8]u8 = undefined;
    for (tag, 0..) |c, idx| lower[idx] = std.ascii.toLower(c);
    return !html_void_tags.has(lower[0..tag.len]);
}

pub fn computeElectricOutdent(
    table: *const PieceTable,
    lang: Language,
    start_state: LexState,
    offset: usize,
    ch: u8,
    tab_size: u8,
) ?ElectricOutdentPlan {
    if (ch != '}' and ch != ']' and ch != ')') return null;
    if (start_state != .normal) return null;

    const lc = table.offsetToLineCol(offset);
    if (lc.line == 0) return null;
    const lr = table.lineRange(lc.line);
    if (offset <= lr.start or offset > lr.end) return null;
    const col = offset - lr.start;
    if (col > 240) return null;

    var cur_indent: [240]u8 = undefined;
    _ = table.copyRange(lr.start, offset, cur_indent[0..col]);
    for (cur_indent[0..col]) |b| {
        if (b != ' ' and b != '\t') return null;
    }

    const open_ch: u8 = switch (ch) {
        '}' => '{',
        ']' => '[',
        ')' => '(',
        else => unreachable,
    };

    // Scan backwards up to 256 lines to locate the matching opening bracket's line.
    var depth: usize = 1;
    var scan_line = lc.line;
    const min_line = lc.line -| 256;
    var line_buf: [max_scan_line_bytes]u8 = undefined;

    while (scan_line > min_line) {
        scan_line -= 1;
        const sr = table.lineRange(scan_line);
        const slen = @min(sr.end - sr.start, line_buf.len);
        if (slen == 0) continue;
        _ = table.copyRange(sr.start, sr.start + slen, line_buf[0..slen]);
        const s_slice = line_buf[0..slen];

        var in_str: u8 = 0;
        const effective = stripTrailingCommentAndWs(lang, s_slice);
        var k: usize = effective.len;
        while (k > 0) {
            k -= 1;
            const b = effective[k];
            if (in_str != 0) {
                if (b == in_str and !context.isEscapedBackwards(effective, k)) {
                    in_str = 0;
                }
                continue;
            }
            if (b == '"' or b == '\'' or ((lang == .ts_js or lang == .go) and b == '`')) {
                in_str = b;
                continue;
            }
            if (b == ch) {
                depth += 1;
            } else if (b == open_ch) {
                depth -= 1;
                if (depth == 0) {
                    var target_len: usize = 0;
                    while (target_len < slen and (s_slice[target_len] == ' ' or s_slice[target_len] == '\t')) : (target_len += 1) {}
                    const cur_vis = visual_col.visualColAtByte(cur_indent[0..col], col, tab_size);
                    const tgt_vis = visual_col.visualColAtByte(s_slice[0..target_len], target_len, tab_size);
                    if (tgt_vis >= cur_vis) return null;

                    var plan = ElectricOutdentPlan{
                        .edit_start = lr.start,
                        .edit_end = offset,
                    };
                    const copy_len = @min(target_len, plan.buf.len - 1);
                    if (copy_len > 0) @memcpy(plan.buf[0..copy_len], s_slice[0..copy_len]);
                    plan.buf[copy_len] = ch;
                    plan.len = copy_len + 1;
                    return plan;
                }
            }
        }
    }
    return null;
}
