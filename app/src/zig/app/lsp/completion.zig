const std = @import("std");
const editor = @import("../../editor/document.zig");
const fuzzy = @import("../../workspace/fuzzy.zig");
const types = @import("types.zig");
const uri_mod = @import("uri.zig");
const json_rpc = @import("json_rpc.zig");

const Allocator = std.mem.Allocator;
const PieceTable = editor.PieceTable;
const Edit = types.Edit;
const ByteRange = types.ByteRange;
const ParamSpan = types.ParamSpan;
const DefinitionTarget = types.DefinitionTarget;
const PositionCache = uri_mod.PositionCache;
const Json = json_rpc.Json;

pub const WireEdit = struct {
    range: ?[]const u8 = null,
    insert: ?[]const u8 = null,
    replace: ?[]const u8 = null,
    newText: ?[]const u8 = null,
};

pub const EditSet = struct {
    len: usize = 0,
    primary: usize = 0,
    edits: [types.max_extra_edits + 1]Edit = undefined,
};

pub const Candidate = struct {
    kind: u8,
    insert_format: u8,
    deprecated: bool,
    tier: u8,
    preselect: bool,
    score: i32,
    label: []const u8,
    label_detail: []const u8,
    detail: []const u8,
    raw_documentation: []const u8,
    filter_text: []const u8,
    sort_text: []const u8,
    raw_item: []const u8,
    edit_set: EditSet = .{},
};

pub const Ranked = struct {
    // Move only byte-sized indices when inserting into the sorted result.
    items: [types.max_items]Candidate = undefined,
    order: [types.max_items]u8 = undefined,
    len: usize = 0,

    fn lessThan(a: *const Candidate, b: *const Candidate) bool {
        if (a.tier != b.tier) return a.tier < b.tier;
        if (a.preselect != b.preselect) return a.preselect;
        if (a.tier <= 1) {
            const ord = std.mem.order(u8, a.sort_text, b.sort_text);
            if (ord != .eq) return ord == .lt;
            if (a.score != b.score) return a.score > b.score;
            return a.label.len < b.label.len;
        }
        if (a.score != b.score) return a.score > b.score;
        return std.mem.order(u8, a.sort_text, b.sort_text) == .lt;
    }

    pub fn insertion(self: *const Ranked, cand: *const Candidate) usize {
        var low: usize = 0;
        var high: usize = self.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (lessThan(cand, &self.items[self.order[mid]])) {
                high = mid;
            } else {
                low = mid + 1;
            }
        }
        return low;
    }

    pub fn put(self: *Ranked, at: usize, candidate: *const Candidate) void {
        const slot = if (self.len < types.max_items) blk: {
            defer self.len += 1;
            break :blk @as(u8, @intCast(self.len));
        } else self.order[types.max_items - 1];
        @memmove(self.order[at + 1 .. self.len], self.order[at .. self.len - 1]);
        self.order[at] = slot;
        const entry = &self.items[slot];
        entry.* = candidate.*;
    }
};

pub fn cleanLabel(raw: []const u8) []const u8 {
    var s = raw;
    if (std.mem.startsWith(u8, s, "\xe2\x80\xa2")) s = s[3..];
    return std.mem.trimStart(u8, s, " ");
}

pub fn cleanDetail(raw: []const u8) []const u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.indexOfAny(u8, s, "\r\n")) |nl| s = s[0..nl];
    return s;
}

fn extractMarkupText(tmp: Allocator, raw: []const u8, max_len: usize) ?[]const u8 {
    if (raw.len == 0) return null;
    if (raw[0] == '"') return json_rpc.jsonString(tmp, raw, max_len);
    if (raw[0] == '{') {
        const fields = json_rpc.objectFields(tmp, raw, struct { value: ?[]const u8 = null }) catch return null;
        return json_rpc.optionalString(tmp, fields.value, max_len);
    }
    return null;
}

pub fn extractDocString(tmp: Allocator, raw: []const u8) ?[]const u8 {
    return extractMarkupText(tmp, raw, 4096);
}

pub fn extractHoverContents(tmp: Allocator, raw: []const u8) ?[]const u8 {
    if (extractMarkupText(tmp, raw, 8192)) |text| return text;
    if (raw.len > 0 and raw[0] == '[') {
        var json = Json.init(tmp, raw);
        json.bind();
        defer json.scanner.deinit();
        if (!(json.take(.array_begin) catch return null)) return null;
        var combined: std.ArrayList(u8) = .empty;
        while (!(json.take(.array_end) catch true)) {
            const elem = json.value(true) catch break;
            const part = extractHoverContents(tmp, elem) orelse continue;
            if (part.len == 0) continue;
            if (combined.items.len > 0) combined.appendSlice(tmp, "\n\n") catch break;
            combined.appendSlice(tmp, part) catch break;
            if (combined.items.len >= 4096) break;
        }
        return if (combined.items.len > 0) combined.items else null;
    }
    return null;
}

pub fn parseSigParams(
    tmp: Allocator,
    owned: Allocator,
    sig_label: []const u8,
    raw: []const u8,
    out: *std.ArrayList(ParamSpan),
) !void {
    var json = Json.init(tmp, raw);
    json.bind();
    defer json.scanner.deinit();
    if (!try json.take(.array_begin)) return;
    while (!try json.take(.array_end)) {
        if (out.items.len >= 24) break;
        const p_raw = try json.value(true);
        if (p_raw.len == 0 or p_raw[0] != '{') continue;
        const pf = json_rpc.objectFields(tmp, p_raw, struct { label: ?[]const u8 = null }) catch continue;
        const lbl = pf.label orelse continue;
        if (lbl.len > 0 and lbl[0] == '[') {
            var arr = Json.init(tmp, lbl);
            arr.bind();
            defer arr.scanner.deinit();
            if (!(arr.take(.array_begin) catch continue)) continue;
            const p0 = json_rpc.optionalUInt(arr.value(true) catch null) orelse continue;
            const p1 = json_rpc.optionalUInt(arr.value(true) catch null) orelse continue;
            const b0 = uri_mod.utf16UnitToByte(sig_label, p0);
            const b1 = uri_mod.utf16UnitToByte(sig_label, p1);
            if (b1 > b0) try out.append(owned, .{ .start = @intCast(b0), .end = @intCast(b1) });
        } else if (lbl.len > 0 and lbl[0] == '"') {
            const sub = json_rpc.jsonString(tmp, lbl, 256) orelse continue;
            if (sub.len == 0) continue;
            if (std.mem.indexOf(u8, sig_label, sub)) |idx| {
                try out.append(owned, .{ .start = @intCast(idx), .end = @intCast(idx + sub.len) });
            }
        }
    }
}

pub fn parseDefinition(gpa: Allocator, tmp: Allocator, raw: []const u8) !?DefinitionTarget {
    if (raw.len == 0 or raw[0] == 'n') return null;
    const WirePos = struct { line: usize, character: usize };
    const WireRange = struct { start: WirePos, end: WirePos };
    const WireLoc = struct {
        uri: ?[]const u8 = null,
        range: ?WireRange = null,
        targetUri: ?[]const u8 = null,
        targetSelectionRange: ?WireRange = null,
        targetRange: ?WireRange = null,
    };
    const loc: WireLoc = if (raw[0] == '[') blk: {
        const list = std.json.parseFromSliceLeaky([]const WireLoc, tmp, raw, .{ .ignore_unknown_fields = true }) catch return null;
        if (list.len == 0) return null;
        break :blk list[0];
    } else std.json.parseFromSliceLeaky(WireLoc, tmp, raw, .{ .ignore_unknown_fields = true }) catch return null;
    const uri = loc.targetUri orelse loc.uri orelse return null;
    if (uri.len > 4096) return null;
    const range = loc.targetSelectionRange orelse loc.targetRange orelse loc.range orelse return null;
    const path = try uri_mod.uriToWindowsPath(gpa, uri);
    return .{
        .path = path,
        .line = range.start.line,
        .character = range.start.character,
        .empty_explicit = false,
    };
}

const DefaultEdit = struct {
    range: ?ByteRange = null,
    format: usize = 1,
};

pub fn bestCompletions(
    tmp: Allocator,
    response: []const u8,
    table: *const PieceTable,
    caret: usize,
    ranked: *Ranked,
    out_incomplete: *bool,
) !void {
    out_incomplete.* = false;
    if (response.len == 0) return error.InvalidCompletion;
    var positions: PositionCache = .{ .table = table };
    const caret_position = uri_mod.positionAt(table, caret) orelse return error.InvalidPosition;
    const line = table.lineRange(caret_position.line);
    var defaults: DefaultEdit = .{};
    const array = switch (response[0]) {
        'n' => return,
        '[' => response,
        '{' => blk: {
            const list = try json_rpc.objectFields(tmp, response, struct {
                isIncomplete: ?[]const u8 = null,
                items: ?[]const u8 = null,
                itemDefaults: ?[]const u8 = null,
            });
            out_incomplete.* = json_rpc.isTrue(list.isIncomplete);
            if (list.itemDefaults) |raw| {
                const fields = try json_rpc.objectFields(tmp, raw, struct { editRange: ?[]const u8 = null, insertTextFormat: ?[]const u8 = null });
                defaults.format = json_rpc.optionalUInt(fields.insertTextFormat) orelse 1;
                if (fields.editRange) |range| {
                    const shape = try json_rpc.objectFields(tmp, range, struct { start: ?[]const u8 = null, insert: ?[]const u8 = null, replace: ?[]const u8 = null });
                    const edit: WireEdit = if (shape.start != null)
                        .{ .range = range }
                    else
                        .{ .insert = shape.insert, .replace = shape.replace };
                    defaults.range = try primaryRange(tmp, &positions, edit, caret_position.line, caret) orelse return error.InvalidCompletion;
                }
            }
            break :blk list.items orelse return error.InvalidCompletion;
        },
        else => return error.InvalidCompletion,
    };
    const fallback = fallbackRange(table, line.start, line.end, caret);
    const prefix_start = caret -| @as(usize, types.max_prefix);
    var prefix_buf: [types.max_prefix]u8 = undefined;
    const prefix_size = table.copyRange(@max(prefix_start, line.start), caret, &prefix_buf);
    const prefix = prefix_buf[0..prefix_size];
    var json = Json.init(tmp, array);
    json.bind();
    defer json.scanner.deinit();
    if (!try json.take(.array_begin)) return error.InvalidCompletion;
    var examined: usize = 0;
    while (examined < types.max_examined_items and !try json.take(.array_end)) : (examined += 1) {
        const raw = try json.value(true);
        if (raw[0] != '{') continue;
        const fields = try json_rpc.objectFields(tmp, raw, struct {
            label: ?[]const u8 = null,
            labelDetails: ?[]const u8 = null,
            kind: ?[]const u8 = null,
            detail: ?[]const u8 = null,
            documentation: ?[]const u8 = null,
            deprecated: ?[]const u8 = null,
            tags: ?[]const u8 = null,
            preselect: ?[]const u8 = null,
            sortText: ?[]const u8 = null,
            filterText: ?[]const u8 = null,
            insertText: ?[]const u8 = null,
            insertTextFormat: ?[]const u8 = null,
            textEdit: ?[]const u8 = null,
            textEditText: ?[]const u8 = null,
            additionalTextEdits: ?[]const u8 = null,
        });
        const raw_label = json_rpc.optionalString(tmp, fields.label, 512) orelse continue;
        var label = cleanLabel(raw_label);
        if (label.len == 0 or std.mem.indexOfAny(u8, label, "\x00\r\n") != null) continue;
        const format = json_rpc.optionalUInt(fields.insertTextFormat) orelse defaults.format;
        if (format != 1 and format != 2) continue;
        const kind: u8 = @intCast(@min(json_rpc.optionalUInt(fields.kind) orelse 0, 255));
        const sort_text = json_rpc.optionalString(tmp, fields.sortText, 512) orelse label;
        const is_preselect = json_rpc.isTrue(fields.preselect);
        var range = defaults.range orelse fallback;
        const filter = cleanLabel(json_rpc.optionalString(tmp, fields.filterText, 512) orelse label);
        var raw_text: ?[]const u8 = null;
        var tier: u8 = 0;
        var score: i32 = 0;
        if (fields.textEdit) |wire| {
            if (wire[0] != '{') continue;
            const edit = try json_rpc.objectFields(tmp, wire, WireEdit);
            range = try primaryRange(tmp, &positions, edit, caret_position.line, caret) orelse continue;
            if (!rankFilter(prefix, filter, caret - range.start, &tier, &score)) continue;
            raw_text = edit.newText orelse continue;
        } else {
            if (!rankFilter(prefix, filter, caret - range.start, &tier, &score)) continue;
            raw_text = if (defaults.range != null) fields.textEditText orelse fields.insertText else fields.insertText;
        }

        const fallback_text = label;
        // Smart clangd signature split when label is "func(args)" and filter is "func" without labelDetails.
        var clangd_split = false;
        if (fields.labelDetails == null and filter.len > 0 and filter.len < label.len and label[filter.len] == '(' and
            std.mem.startsWith(u8, label, filter))
        {
            clangd_split = true;
        }
        const split_label = if (clangd_split) label[0..filter.len] else label;
        const split_label_detail = if (clangd_split) label[filter.len..] else "";

        var candidate: Candidate = .{
            .kind = kind,
            .insert_format = @intCast(format),
            .deprecated = false,
            .tier = tier,
            .preselect = is_preselect,
            .score = score,
            .label = split_label,
            .label_detail = split_label_detail,
            .detail = "",
            .raw_documentation = fields.documentation orelse "",
            .filter_text = filter,
            .sort_text = sort_text,
            .raw_item = raw,
            .edit_set = .{ .len = 1, .primary = 0 },
        };
        var rank = ranked.insertion(&candidate);
        if (rank == types.max_items) continue;

        var label_detail = split_label_detail;
        var detail: []const u8 = "";
        if (fields.labelDetails) |ld| {
            if (ld.len != 0 and ld[0] == '{') {
                const LabelDetails = struct { detail: ?[]const u8 = null, description: ?[]const u8 = null };
                const ld_fields = json_rpc.objectFields(tmp, ld, LabelDetails) catch LabelDetails{};
                if (json_rpc.optionalString(tmp, ld_fields.detail, 96)) |d| {
                    label_detail = cleanDetail(d);
                }
                if (json_rpc.optionalString(tmp, ld_fields.description, 120)) |d| {
                    detail = cleanDetail(d);
                }
                if (label_detail.len == 0 and filter.len > 0 and filter.len < candidate.label.len and candidate.label[filter.len] == '(' and
                    std.mem.startsWith(u8, candidate.label, filter))
                {
                    label_detail = candidate.label[filter.len..];
                    candidate.label = candidate.label[0..filter.len];
                    rank = ranked.insertion(&candidate);
                    if (rank == types.max_items) continue;
                }
            }
        }
        if (json_rpc.optionalString(tmp, fields.detail, 160)) |d| {
            const cleaned = cleanDetail(d);
            if (cleaned.len != 0) detail = cleaned;
        }
        if (std.mem.eql(u8, detail, candidate.label) or (kind == 14 and std.mem.eql(u8, detail, "keyword"))) {
            detail = "";
        }
        candidate.label_detail = label_detail;
        candidate.detail = detail;
        candidate.edit_set.edits[0] = .{
            .start = range.start,
            .end = range.end,
            .text = if (raw_text) |value| json_rpc.jsonString(tmp, value, types.max_edit_text) orelse continue else fallback_text,
        };
        if (fields.additionalTextEdits) |extra| {
            if (!try addEdits(tmp, &positions, extra, &candidate.edit_set)) continue;
        }
        candidate.deprecated = json_rpc.isTrue(fields.deprecated) or hasDeprecatedTag(tmp, fields.tags);
        ranked.put(rank, &candidate);
    }
}

fn hasDeprecatedTag(tmp: Allocator, raw_opt: ?[]const u8) bool {
    const raw = raw_opt orelse return false;
    if (raw.len == 0 or raw[0] != '[') return false;
    var json = Json.init(tmp, raw);
    json.bind();
    defer json.scanner.deinit();
    if (!(json.take(.array_begin) catch return false)) return false;
    while (!(json.take(.array_end) catch true)) {
        const val = json.value(true) catch break;
        if (json_rpc.optionalUInt(val) == 1) return true;
    }
    return false;
}

pub fn rankFilter(before_caret: []const u8, filter: []const u8, units: usize, out_tier: *u8, out_score: *i32) bool {
    if (units == 0 or units > before_caret.len) {
        out_tier.* = 0;
        out_score.* = 0;
        return true;
    }
    const typed = before_caret[before_caret.len - units ..];
    const score = fuzzy.matchScore(typed, filter) orelse return false;
    if (typed.len >= 2 and score < 0) return false;
    out_tier.* = if (std.mem.startsWith(u8, filter, typed))
        0
    else if (filter.len >= typed.len and std.ascii.eqlIgnoreCase(filter[0..typed.len], typed))
        1
    else
        2;
    out_score.* = score;
    return true;
}

fn primaryRange(tmp: Allocator, positions: *PositionCache, edit: WireEdit, caret_line: usize, caret: usize) !?ByteRange {
    const raw = edit.range orelse edit.replace orelse return null;
    const replace = try json_rpc.parseRange(tmp, raw) orelse return null;
    if (replace.start.line != caret_line or replace.end.line != caret_line) return null;
    const range = positions.range(replace) orelse return null;
    if (range.start > caret or range.end < caret) return null;
    if (edit.range == null) {
        const insert = try json_rpc.parseRange(tmp, edit.insert orelse return null) orelse return null;
        if (insert.start.line != caret_line or insert.end.line != caret_line or
            insert.start.character != replace.start.character or insert.end.character > replace.end.character) return null;
        const insertion = positions.range(insert) orelse return null;
        if (insertion.end < caret) return null;
    }
    return range;
}

pub fn addEdits(tmp: Allocator, positions: *PositionCache, bytes: []const u8, edit_set: *EditSet) !bool {
    var json = Json.init(tmp, bytes);
    json.bind();
    defer json.scanner.deinit();
    if (!try json.take(.array_begin)) return false;
    var text_bytes = edit_set.edits[0].text.len;
    while (!try json.take(.array_end)) {
        if (edit_set.len == edit_set.edits.len) return false;
        const raw = try json.value(true);
        if (raw[0] != '{') return false;
        const fields = try json_rpc.objectFields(tmp, raw, WireEdit);
        const range = try json_rpc.parseRange(tmp, fields.range orelse return false) orelse return false;
        const normalized = positions.range(range) orelse return false;
        const text = json_rpc.optionalString(tmp, fields.newText, types.max_edit_text) orelse return false;
        if (text.len > types.max_retained_text - text_bytes) return false;
        text_bytes += text.len;
        const edit = Edit{ .start = normalized.start, .end = normalized.end, .text = text };
        var i = edit_set.len;
        while (i > 0 and edit_set.edits[i - 1].start > edit.start) : (i -= 1) {
            edit_set.edits[i] = edit_set.edits[i - 1];
        }
        if (i == 0 or i <= edit_set.primary) edit_set.primary += 1;
        edit_set.edits[i] = edit;
        edit_set.len += 1;
    }
    const edits = edit_set.edits[0..edit_set.len];
    for (edits[1..], edits[0 .. edits.len - 1]) |current, previous| {
        if (previous.end > current.start or previous.start == current.start) return false;
    }
    return true;
}

pub fn fallbackRange(table: *const PieceTable, line_start: usize, line_end: usize, caret: usize) ByteRange {
    var buf: [2 * types.max_prefix]u8 = undefined;
    const start = @max(line_start, caret -| @as(usize, types.max_prefix));
    const end = @min(line_end, caret +| types.max_prefix);
    const len = table.copyRange(start, end, &buf);
    var first = caret - start;
    var last = first;
    while (first > 0 and types.wordByte(buf[first - 1])) first -= 1;
    while (last < len and types.wordByte(buf[last])) last += 1;
    if ((first == 0 and start != line_start and types.wordByte(table.byteAt(start - 1).?)) or
        (last == len and end != line_end and types.wordByte(table.byteAt(end).?)))
        return .{ .start = caret, .end = caret };
    return .{ .start = start + first, .end = start + last };
}
