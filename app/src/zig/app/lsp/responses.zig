const std = @import("std");
const editor = @import("../../editor/document.zig");
const snippet = @import("../snippet.zig");
const types = @import("types.zig");
const uri_mod = @import("uri.zig");
const json_rpc = @import("json_rpc.zig");
const completion = @import("completion.zig");
const diagnostics_mod = @import("diagnostics.zig");

const Document = editor.Document;
const Allocator = std.mem.Allocator;
const Edit = types.Edit;
const Item = types.Item;
const Diagnostic = types.Diagnostic;
const ParamSpan = types.ParamSpan;
const SignatureItem = types.SignatureItem;
const SignatureHelp = types.SignatureHelp;
const HoverInfo = types.HoverInfo;
const ByteRange = types.ByteRange;
const PositionCache = uri_mod.PositionCache;
const Json = json_rpc.Json;
const Ranked = completion.Ranked;

fn parseDiagCode(tmp: Allocator, raw_opt: ?[]const u8) []const u8 {
    const raw = raw_opt orelse return "";
    if (raw.len == 0) return "";
    if (raw[0] == '"') {
        const s = json_rpc.jsonString(tmp, raw, 96) orelse return "";
        return completion.cleanDetail(s);
    }
    if (json_rpc.jsonUInt(raw) != null and raw.len <= 96) return raw;
    return "";
}

pub fn parseDiagnostics(
    gpa: Allocator,
    tmp: Allocator,
    target_list: *std.ArrayList(Diagnostic),
    target_arena: *?std.heap.ArenaAllocator,
    doc: *const Document,
    diags_raw: []const u8,
    fallback_source: []const u8,
    from_linter: bool,
) void {
    if (target_arena.*) |*a| a.deinit();
    target_arena.* = .init(gpa);
    target_list.clearRetainingCapacity();

    const arena = target_arena.*.?.allocator();
    var json = Json.init(tmp, diags_raw);
    json.bind();
    defer json.scanner.deinit();
    if (!(json.take(.array_begin) catch return)) return;

    var positions: PositionCache = .{ .table = &doc.table };
    var count: usize = 0;
    while (count < types.max_diagnostics) : (count += 1) {
        if (json.take(.array_end) catch true) break;
        const raw = json.value(true) catch break;
        if (raw.len == 0 or raw[0] != '{') continue;
        const df = json_rpc.objectFields(tmp, raw, struct {
            range: ?[]const u8 = null,
            severity: ?[]const u8 = null,
            code: ?[]const u8 = null,
            source: ?[]const u8 = null,
            message: ?[]const u8 = null,
        }) catch continue;
        const range_wire = json_rpc.parseRange(tmp, df.range orelse continue) catch continue orelse continue;
        const br = positions.range(range_wire) orelse continue;
        const msg_raw = json_rpc.optionalString(tmp, df.message, 512) orelse continue;
        const msg_clean = completion.cleanDetail(msg_raw);
        if (msg_clean.len == 0) continue;
        const src_raw = json_rpc.optionalString(tmp, df.source, 64) orelse "";
        const src_clean = completion.cleanDetail(src_raw);
        const src_effective = diagnostics_mod.normalizeSource(if (src_clean.len > 0) src_clean else fallback_source);
        const code_clean = parseDiagCode(tmp, df.code);
        const sev: u8 = @intCast(std.math.clamp(json_rpc.optionalUInt(df.severity) orelse 1, 1, 4));
        const owned_msg = arena.dupe(u8, msg_clean) catch break;
        const owned_src = if (src_effective.len > 0) (arena.dupe(u8, src_effective) catch break) else "";
        const owned_code = if (code_clean.len > 0) (arena.dupe(u8, code_clean) catch break) else "";
        target_list.append(gpa, .{
            .start = br.start,
            .end = br.end,
            .line = @intCast(range_wire.start.line),
            .severity = sev,
            .source = owned_src,
            .code = owned_code,
            .from_linter = from_linter,
            .message = owned_msg,
        }) catch break;
    }
    const Cmp = struct {
        fn less(_: void, a: Diagnostic, b: Diagnostic) bool {
            if (a.start != b.start) return a.start < b.start;
            return a.severity < b.severity;
        }
    };
    std.mem.sort(Diagnostic, target_list.items, {}, Cmp.less);
}

pub fn applyResolvedItem(
    tmp: Allocator,
    owned: Allocator,
    item: *Item,
    doc: *const Document,
    allow_extra_edits: bool,
    result: []const u8,
) bool {
    if (result.len == 0 or result[0] != '{') return false;
    const fields = json_rpc.objectFields(tmp, result, struct {
        detail: ?[]const u8 = null,
        documentation: ?[]const u8 = null,
        additionalTextEdits: ?[]const u8 = null,
    }) catch return false;

    var changed = false;
    if (json_rpc.optionalString(tmp, fields.detail, 160)) |d| {
        const clean = completion.cleanDetail(d);
        if (clean.len > 0 and !std.mem.eql(u8, clean, item.label) and !(item.kind == 14 and std.mem.eql(u8, clean, "keyword"))) {
            if (!std.mem.eql(u8, clean, item.detail)) {
                if (owned.dupe(u8, clean)) |dup| {
                    item.detail = dup;
                    changed = true;
                } else |_| {}
            }
        }
    }
    if (fields.documentation) |doc_raw| {
        if (completion.extractDocString(tmp, doc_raw)) |doc_text| {
            const cleaned = snippet.cleanMarkdown(owned, doc_text, 1024) catch "";
            if (cleaned.len > 0 and !std.mem.eql(u8, cleaned, item.documentation)) {
                item.documentation = cleaned;
                changed = true;
            }
        }
    }
    if (fields.additionalTextEdits) |extra| {
        if (item.edits.len == 1 and allow_extra_edits) {
            var edit_set: completion.EditSet = .{ .len = 1, .primary = 0 };
            edit_set.edits[0] = item.edits[0];
            var positions: PositionCache = .{ .table = &doc.table };
            if (completion.addEdits(tmp, &positions, extra, &edit_set) catch false) {
                if (edit_set.len > 1) {
                    if (owned.dupe(Edit, edit_set.edits[0..edit_set.len])) |new_edits| {
                        var ok = true;
                        for (new_edits, 0..) |*ed, ei| {
                            if (ei == edit_set.primary) continue;
                            ed.text = owned.dupe(u8, ed.text) catch {
                                ok = false;
                                break;
                            };
                        }
                        if (ok) {
                            item.edits = new_edits;
                            item.primary = edit_set.primary;
                            changed = true;
                        }
                    } else |_| {}
                }
            }
        }
    }
    item.resolved = true;
    return changed;
}

pub fn parseSignatureHelp(
    gpa: Allocator,
    tmp: Allocator,
    result: []const u8,
    storage: *?std.heap.ArenaAllocator,
) ?SignatureHelp {
    if (result.len == 0 or result[0] != '{') return null;
    const fields = json_rpc.objectFields(tmp, result, struct {
        signatures: ?[]const u8 = null,
        activeSignature: ?[]const u8 = null,
        activeParameter: ?[]const u8 = null,
    }) catch return null;
    const sigs_raw = fields.signatures orelse return null;
    var json = Json.init(tmp, sigs_raw);
    json.bind();
    defer json.scanner.deinit();
    if (!(json.take(.array_begin) catch return null)) return null;

    var arena = std.heap.ArenaAllocator.init(gpa);
    const owned = arena.allocator();

    var sigs: std.ArrayList(SignatureItem) = .empty;
    while (sigs.items.len < 12) {
        if (json.take(.array_end) catch true) break;
        const raw = json.value(true) catch break;
        if (raw.len == 0 or raw[0] != '{') continue;
        const sf = json_rpc.objectFields(tmp, raw, struct {
            label: ?[]const u8 = null,
            documentation: ?[]const u8 = null,
            parameters: ?[]const u8 = null,
            activeParameter: ?[]const u8 = null,
        }) catch continue;
        const label_raw = json_rpc.optionalString(tmp, sf.label, 512) orelse continue;
        const label = completion.cleanDetail(label_raw);
        if (label.len == 0) continue;
        const owned_label = owned.dupe(u8, label) catch continue;
        var doc_str: []const u8 = "";
        if (sf.documentation) |dr| {
            if (completion.extractDocString(tmp, dr)) |dt| {
                doc_str = snippet.cleanMarkdown(owned, dt, 384) catch "";
            }
        }
        var params_list: std.ArrayList(ParamSpan) = .empty;
        if (sf.parameters) |pr| {
            completion.parseSigParams(tmp, owned, owned_label, pr, &params_list) catch {};
        }
        const item_active_p: ?u32 = if (json_rpc.optionalUInt(sf.activeParameter)) |ap| @intCast(ap) else null;
        sigs.append(owned, .{
            .label = owned_label,
            .documentation = doc_str,
            .params = params_list.items,
            .active_param = item_active_p,
        }) catch break;
    }
    if (sigs.items.len == 0) {
        arena.deinit();
        return null;
    }
    const active_sig = @min(json_rpc.optionalUInt(fields.activeSignature) orelse 0, sigs.items.len - 1);
    const top_param = json_rpc.optionalUInt(fields.activeParameter);
    const active_param: usize = sigs.items[active_sig].active_param orelse (top_param orelse 0);
    storage.* = arena;
    return .{
        .signatures = sigs.items,
        .active_signature = active_sig,
        .active_parameter = active_param,
    };
}

pub fn parseHover(
    gpa: Allocator,
    tmp: Allocator,
    result: []const u8,
    doc: *const Document,
    offset: usize,
    storage: *?std.heap.ArenaAllocator,
) ?HoverInfo {
    if (result.len == 0 or result[0] != '{') return null;
    const fields = json_rpc.objectFields(tmp, result, struct {
        contents: ?[]const u8 = null,
        range: ?[]const u8 = null,
    }) catch return null;
    const contents = fields.contents orelse return null;
    const raw_text = completion.extractHoverContents(tmp, contents) orelse return null;
    if (raw_text.len == 0) return null;

    var arena = std.heap.ArenaAllocator.init(gpa);
    const owned = arena.allocator();
    const cleaned = snippet.cleanMarkdown(owned, raw_text, 2048) catch {
        arena.deinit();
        return null;
    };
    if (cleaned.len == 0) {
        arena.deinit();
        return null;
    }
    var br: ?ByteRange = null;
    if (fields.range) |rw| {
        if (json_rpc.parseRange(tmp, rw) catch null) |r| {
            br = uri_mod.rangeToByteRange(&doc.table, r);
        }
    }
    if (br == null) {
        const lc = doc.table.offsetToLineCol(offset);
        const line_r = doc.table.lineRange(lc.line);
        br = completion.fallbackRange(&doc.table, line_r.start, line_r.end, offset);
    }
    storage.* = arena;
    return .{ .text = cleaned, .range = br.?, .offset = offset };
}

pub fn populateCompletions(
    gpa: Allocator,
    tmp: Allocator,
    result: []const u8,
    doc: *const Document,
    caret: usize,
    items: *std.ArrayList(Item),
    storage: *?std.heap.ArenaAllocator,
    is_incomplete: *bool,
) !bool {
    var parsed: Ranked = .{};
    var incomplete = false;
    try completion.bestCompletions(tmp, result, &doc.table, caret, &parsed, &incomplete);
    if (parsed.len == 0) return false;
    const previous_len = items.items.len;
    const available = @min(parsed.len, types.max_items - previous_len);
    if (available == 0) return false;
    try items.ensureUnusedCapacity(gpa, available);
    if (storage.* == null) storage.* = .init(gpa);
    errdefer items.shrinkRetainingCapacity(previous_len);
    const owned = storage.*.?.allocator();
    var text_bytes: usize = 0;
    for (parsed.order[0..available]) |slot| {
        const candidate = &parsed.items[slot];
        const documentation = if (completion.extractDocString(tmp, candidate.raw_documentation)) |doc_text|
            snippet.cleanMarkdown(tmp, doc_text, 1024) catch ""
        else
            "";
        var needed = candidate.label.len + candidate.label_detail.len + candidate.detail.len + documentation.len + candidate.filter_text.len;
        for (candidate.edit_set.edits[0..candidate.edit_set.len]) |edit| needed += edit.text.len;
        if (needed > types.max_retained_text - text_bytes) continue;
        const edits = try owned.dupe(Edit, candidate.edit_set.edits[0..candidate.edit_set.len]);
        for (edits) |*edit| edit.text = try owned.dupe(u8, edit.text);
        const raw_copy = if (candidate.raw_item.len > 0 and candidate.raw_item.len <= 8192 and text_bytes + needed + candidate.raw_item.len <= types.max_retained_text)
            try owned.dupe(u8, candidate.raw_item)
        else
            "";
        items.appendAssumeCapacity(.{
            .kind = candidate.kind,
            .insert_format = candidate.insert_format,
            .deprecated = candidate.deprecated,
            .resolved = documentation.len != 0,
            .label = try owned.dupe(u8, candidate.label),
            .label_detail = if (candidate.label_detail.len != 0) try owned.dupe(u8, candidate.label_detail) else "",
            .detail = if (candidate.detail.len != 0) try owned.dupe(u8, candidate.detail) else "",
            .documentation = if (documentation.len != 0) try owned.dupe(u8, documentation) else "",
            .filter_text = if (candidate.filter_text.len != 0) try owned.dupe(u8, candidate.filter_text) else "",
            .raw_item = raw_copy,
            .edits = edits,
            .primary = candidate.edit_set.primary,
        });
        text_bytes += needed + raw_copy.len;
    }
    is_incomplete.* = incomplete;
    return items.items.len > previous_len;
}

pub fn retargetCompletions(doc: *const Document, prev_caret: usize, caret: usize, items: *std.ArrayList(Item)) bool {
    if (caret > 0 and caret >= prev_caret) {
        if (doc.table.byteAt(caret - 1)) |b| {
            if (!types.wordByte(b)) return false;
        }
    }
    const caret_line = doc.table.offsetToLineCol(caret).line;
    const line = doc.table.lineRange(caret_line);
    const delta: isize = @as(isize, @intCast(caret)) - @as(isize, @intCast(prev_caret));
    var kept: usize = 0;
    var scores: [types.max_items]struct { tier: u8, score: i32 } = undefined;
    var prefix_buf: [types.max_prefix]u8 = undefined;
    const prefix_start = @max(line.start, caret -| types.max_prefix);
    const prefix_len = doc.table.copyRange(prefix_start, caret, &prefix_buf);
    for (items.items) |item| {
        if (item.primary >= item.edits.len) continue;
        var mutable_item = item;
        const pe = &mutable_item.edits[mutable_item.primary];
        if (pe.start < prefix_start or pe.start > caret) continue;
        const match_target = if (item.filter_text.len > 0) item.filter_text else item.label;
        var tier: u8 = 0;
        var score: i32 = 0;
        if (!completion.rankFilter(prefix_buf[0..prefix_len], match_target, caret - pe.start, &tier, &score)) continue;
        scores[kept] = .{ .tier = tier, .score = score };
        const suffix = pe.end -| prev_caret;
        pe.end = @min(caret + suffix, line.end);
        for (mutable_item.edits, 0..) |*ed, ei| {
            if (ei == mutable_item.primary) continue;
            if (ed.start >= prev_caret) {
                const ns = @as(isize, @intCast(ed.start)) + delta;
                const ne = @as(isize, @intCast(ed.end)) + delta;
                if (ns >= 0 and ne >= ns) {
                    ed.start = @intCast(ns);
                    ed.end = @intCast(ne);
                }
            }
        }
        items.items[kept] = mutable_item;
        kept += 1;
    }
    items.items.len = kept;
    if (kept == 0) return false;
    // Stable insertion sort on at most 64 surviving items.
    for (1..kept) |i| {
        const cur_item = items.items[i];
        const cur_sc = scores[i];
        var j = i;
        while (j > 0) {
            const prev_sc = scores[j - 1];
            const better = (cur_sc.tier < prev_sc.tier) or
                (cur_sc.tier == prev_sc.tier and cur_sc.score > prev_sc.score);
            if (!better) break;
            items.items[j] = items.items[j - 1];
            scores[j] = scores[j - 1];
            j -= 1;
        }
        items.items[j] = cur_item;
        scores[j] = cur_sc;
    }
    return true;
}
