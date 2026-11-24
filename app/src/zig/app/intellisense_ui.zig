const std = @import("std");
const platform = @import("../windows/platform.zig");
const theme = @import("../workspace/theme.zig");
const pane_tree = @import("../workspace/pane_tree.zig");
const doc_mod = @import("../editor/document.zig");
const visual_col = @import("../editor/visual_col.zig");
const motion = @import("motion.zig");
const lsp_mod = @import("lsp.zig");

const Rect = pane_tree.Rect;
const Document = doc_mod.Document;

pub const completion_row_height: f32 = 26.0;
pub const completion_inset: f32 = 4.0;
pub const completion_max_rows: usize = 9;

pub const CompletionPopup = struct {
    bounds: Rect,
    doc_bounds: ?Rect,
    anchor_x: f32,
    anchor_y: f32,
    first: usize,
    count: usize,
    open_above: bool,

    pub fn rowAt(self: CompletionPopup, x: f32, y: f32) ?usize {
        if (!self.bounds.contains(x, y)) return null;
        const local = y - self.bounds.y - completion_inset;
        if (local < 0 or local >= @as(f32, @floatFromInt(self.count)) * completion_row_height) return null;
        return @as(usize, @intFromFloat(local / completion_row_height));
    }

    pub fn containsAny(self: CompletionPopup, x: f32, y: f32) bool {
        if (self.bounds.contains(x, y)) return true;
        if (self.doc_bounds) |db| return db.contains(x, y);
        return false;
    }
};

fn kindColor(kind: u8, sp: theme.SyntaxPalette, cp: theme.ChromePalette) u32 {
    return switch (kind) {
        2, 3, 4 => sp.function,
        5, 10 => sp.attribute,
        6 => sp.operator,
        7, 8, 22, 25 => sp.type_name,
        9 => sp.preprocessor,
        11, 12, 13, 20, 21 => sp.constant,
        14 => sp.keyword,
        15 => sp.string,
        24 => sp.operator,
        else => cp.text_muted,
    };
}

fn drawKindIcon(kind: u8, tile_x: f32, tile_y: f32, scale: f32, bg: u32, sp: theme.SyntaxPalette, cp: theme.ChromePalette, alpha: u8) void {
    const col = kindColor(kind, sp, cp);
    const tile_s = 16.0 * scale;
    const tile_bg = theme.mix(bg, col, 0.14);
    platform.drawRoundedRect(tile_x, tile_y, tile_s, tile_s, 4.0 * scale, 0, tile_bg, alpha);
    const cx = tile_x + tile_s * 0.5;
    const cy = tile_y + tile_s * 0.5;
    const st = 1.2 * scale;
    switch (kind) {
        2, 3 => {
            // Method / Function: rounded cube/frame + inner chevron
            platform.drawRoundedRect(cx - 4.5 * scale, cy - 4.5 * scale, 9.0 * scale, 9.0 * scale, 2.0 * scale, st, col, alpha);
            platform.drawLine(cx - 1.5 * scale, cy - 2.0 * scale, cx + 1.5 * scale, cy, st, true, col, alpha);
            platform.drawLine(cx + 1.5 * scale, cy, cx - 1.5 * scale, cy + 2.0 * scale, st, true, col, alpha);
        },
        4 => {
            // Constructor: rounded box + center dot
            platform.drawRoundedRect(cx - 4.5 * scale, cy - 4.5 * scale, 9.0 * scale, 9.0 * scale, 2.2 * scale, st, col, alpha);
            platform.drawEllipse(cx, cy, 1.8 * scale, 1.8 * scale, 0, col, alpha);
        },
        5, 10 => {
            // Field / Property: horizontal pill-slot + left dot
            platform.drawRoundedRect(cx - 5.0 * scale, cy - 3.0 * scale, 10.0 * scale, 6.0 * scale, 3.0 * scale, st, col, alpha);
            platform.drawEllipse(cx - 2.2 * scale, cy, 1.3 * scale, 1.3 * scale, 0, col, alpha);
        },
        6 => {
            // Variable: circle ring + center dot
            platform.drawEllipse(cx, cy, 4.2 * scale, 4.2 * scale, st, col, alpha);
            platform.drawEllipse(cx, cy, 1.3 * scale, 1.3 * scale, 0, col, alpha);
        },
        7, 22 => {
            // Class / Struct: structured card with header divider
            platform.drawRoundedRect(cx - 4.8 * scale, cy - 4.2 * scale, 9.6 * scale, 8.4 * scale, 1.8 * scale, st, col, alpha);
            platform.drawLine(cx - 4.2 * scale, cy - 1.2 * scale, cx + 4.2 * scale, cy - 1.2 * scale, 1.0 * scale, false, col, alpha);
        },
        8 => {
            // Interface: two linked nodes
            platform.drawEllipse(cx - 3.2 * scale, cy, 2.0 * scale, 2.0 * scale, st, col, alpha);
            platform.drawEllipse(cx + 3.2 * scale, cy, 2.0 * scale, 2.0 * scale, st, col, alpha);
            platform.drawLine(cx - 1.2 * scale, cy, cx + 1.2 * scale, cy, st, false, col, alpha);
        },
        9 => {
            // Module / Namespace: 2x2 grid
            platform.drawRoundedRect(cx - 4.5 * scale, cy - 4.5 * scale, 3.8 * scale, 3.8 * scale, 1.0 * scale, 0, col, alpha);
            platform.drawRoundedRect(cx + 0.7 * scale, cy - 4.5 * scale, 3.8 * scale, 3.8 * scale, 1.0 * scale, 0, col, alpha);
            platform.drawRoundedRect(cx - 4.5 * scale, cy + 0.7 * scale, 3.8 * scale, 3.8 * scale, 1.0 * scale, 0, col, alpha);
            platform.drawRoundedRect(cx + 0.7 * scale, cy + 0.7 * scale, 3.8 * scale, 3.8 * scale, 1.0 * scale, st, col, alpha);
        },
        11, 12, 21 => {
            // Constant / Value: double equals bar inside subtle frame
            platform.drawRoundedRect(cx - 4.5 * scale, cy - 4.0 * scale, 9.0 * scale, 8.0 * scale, 2.0 * scale, st, col, alpha);
            platform.drawLine(cx - 2.3 * scale, cy - 1.2 * scale, cx + 2.3 * scale, cy - 1.2 * scale, st, true, col, alpha);
            platform.drawLine(cx - 2.3 * scale, cy + 1.2 * scale, cx + 2.3 * scale, cy + 1.2 * scale, st, true, col, alpha);
        },
        13, 20 => {
            // Enum / EnumMember: staggered list bars
            platform.drawRoundedRect(cx - 4.5 * scale, cy - 4.2 * scale, 9.0 * scale, 8.4 * scale, 1.8 * scale, st, col, alpha);
            platform.drawLine(cx - 2.2 * scale, cy - 1.5 * scale, cx + 2.4 * scale, cy - 1.5 * scale, st, true, col, alpha);
            platform.drawLine(cx - 2.2 * scale, cy + 1.5 * scale, cx + 1.5 * scale, cy + 1.5 * scale, st, true, col, alpha);
        },
        14 => {
            // Keyword: vertical bar + two lines
            platform.drawLine(cx - 4.0 * scale, cy - 3.8 * scale, cx - 4.0 * scale, cy + 3.8 * scale, 1.6 * scale, true, col, alpha);
            platform.drawLine(cx - 1.2 * scale, cy - 1.8 * scale, cx + 4.0 * scale, cy - 1.8 * scale, st, true, col, alpha);
            platform.drawLine(cx - 1.2 * scale, cy + 1.8 * scale, cx + 2.6 * scale, cy + 1.8 * scale, st, true, col, alpha);
        },
        15 => {
            // Snippet: bracketed template card [ ]
            platform.drawLine(cx - 4.2 * scale, cy - 4.0 * scale, cx - 4.2 * scale, cy + 4.0 * scale, st, true, col, alpha);
            platform.drawLine(cx - 4.2 * scale, cy - 4.0 * scale, cx - 2.2 * scale, cy - 4.0 * scale, st, true, col, alpha);
            platform.drawLine(cx - 4.2 * scale, cy + 4.0 * scale, cx - 2.2 * scale, cy + 4.0 * scale, st, true, col, alpha);
            platform.drawLine(cx + 4.2 * scale, cy - 4.0 * scale, cx + 4.2 * scale, cy + 4.0 * scale, st, true, col, alpha);
            platform.drawLine(cx + 2.2 * scale, cy - 4.0 * scale, cx + 4.2 * scale, cy - 4.0 * scale, st, true, col, alpha);
            platform.drawLine(cx + 2.2 * scale, cy + 4.0 * scale, cx + 4.2 * scale, cy + 4.0 * scale, st, true, col, alpha);
            platform.drawLine(cx - 1.8 * scale, cy, cx + 1.8 * scale, cy, st, true, col, alpha);
        },
        17, 18 => {
            // File / Reference: page outline
            platform.drawRoundedRect(cx - 4.0 * scale, cy - 4.8 * scale, 8.0 * scale, 9.6 * scale, 1.4 * scale, st, col, alpha);
            platform.drawLine(cx - 1.8 * scale, cy - 0.5 * scale, cx + 1.8 * scale, cy - 0.5 * scale, 1.0 * scale, true, col, alpha);
            platform.drawLine(cx - 1.8 * scale, cy + 2.0 * scale, cx + 1.8 * scale, cy + 2.0 * scale, 1.0 * scale, true, col, alpha);
        },
        19 => {
            // Folder
            platform.drawRoundedRect(cx - 4.8 * scale, cy - 2.8 * scale, 9.6 * scale, 6.8 * scale, 1.4 * scale, st, col, alpha);
            platform.drawLine(cx - 4.2 * scale, cy - 4.2 * scale, cx - 0.8 * scale, cy - 4.2 * scale, st, true, col, alpha);
        },
        24 => {
            // Operator: +
            platform.drawLine(cx - 3.8 * scale, cy, cx + 3.8 * scale, cy, st, true, col, alpha);
            platform.drawLine(cx, cy - 3.8 * scale, cx, cy + 3.8 * scale, st, true, col, alpha);
        },
        25 => {
            // TypeParameter: < >
            platform.drawLine(cx - 1.4 * scale, cy - 2.8 * scale, cx - 4.2 * scale, cy, st, true, col, alpha);
            platform.drawLine(cx - 4.2 * scale, cy, cx - 1.4 * scale, cy + 2.8 * scale, st, true, col, alpha);
            platform.drawLine(cx + 1.4 * scale, cy - 2.8 * scale, cx + 4.2 * scale, cy, st, true, col, alpha);
            platform.drawLine(cx + 4.2 * scale, cy, cx + 1.4 * scale, cy + 2.8 * scale, st, true, col, alpha);
        },
        else => {
            // Text / Fallback: two clean text lines
            platform.drawLine(cx - 4.0 * scale, cy - 1.8 * scale, cx + 4.0 * scale, cy - 1.8 * scale, st, true, col, alpha);
            platform.drawLine(cx - 4.0 * scale, cy + 1.8 * scale, cx + 2.0 * scale, cy + 1.8 * scale, st, true, col, alpha);
        },
    }
}

pub fn layoutCompletion(
    lsp: *const lsp_mod.Manager,
    doc: *const Document,
    vp: Rect,
    code_x: f32,
    ed_cell_w: f32,
    ed_cell_h: f32,
    first_in: *usize,
    line_buf: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
) ?CompletionPopup {
    if (lsp.items.items.len == 0 or !lsp.visible(doc)) return null;
    const caret = doc.cursors.primarySelection().head;
    const lc = doc.table.offsetToLineCol(caret);
    const caret_top = vp.y + 4.0 + @as(f32, @floatFromInt(lc.line)) * ed_cell_h - doc.scroll_y;
    const caret_bottom = caret_top + ed_cell_h;
    const bottom = vp.y + vp.height;
    if (caret_bottom <= vp.y or caret_top >= bottom) return null;

    const wanted = @min(completion_max_rows, lsp.items.items.len);
    const below = @max(0, bottom - caret_bottom);
    const above = @max(0, caret_top - vp.y);
    const insets = completion_inset * 2.0;
    const open_above = below < @as(f32, @floatFromInt(wanted)) * completion_row_height + insets and above > below;
    const rows: usize = @intFromFloat(@floor(@max(0, (if (open_above) above else below) - insets) / completion_row_height));
    const count = @min(rows, wanted);
    if (count == 0 or vp.x + vp.width - code_x < 140) return null;

    first_in.* = @min(first_in.*, lsp.items.items.len - count);

    var max_row_w: f32 = 240.0;
    const scan_end = @min(lsp.items.items.len, first_in.* + @max(count, 9));
    for (lsp.items.items[first_in.*..scan_end]) |item| {
        const lw = platform.measureTextUi(item.label, 2);
        const ldw = if (item.label_detail.len > 0) platform.measureTextUi(item.label_detail, 2) + 4.0 else 0.0;
        const dw = if (item.detail.len > 0) @min(platform.measureTextUi(item.detail, 2), 180.0) + 18.0 else 14.0;
        max_row_w = @max(max_row_w, 38.0 + lw + ldw + dw + 10.0);
    }
    const width = @min(@min(max_row_w, 500.0), vp.x + vp.width - code_x);
    if (width < 140) return null;

    const range = doc.table.lineRange(lc.line);
    const prefix_len = @min(caret - range.start, 4096);
    line_buf.resize(gpa, prefix_len) catch return null;
    _ = doc.table.copyRange(range.start, range.start + prefix_len, line_buf.items);
    const col = visual_col.visualColAtByte(line_buf.items, prefix_len, doc.tab_size);
    const caret_x = code_x + @as(f32, @floatFromInt(col)) * ed_cell_w - doc.scroll_x;
    const height = @as(f32, @floatFromInt(count)) * completion_row_height + insets;
    const popup_x = std.math.clamp(caret_x - 32.0, code_x, vp.x + vp.width - width);
    const popup_y = if (open_above) caret_top - height - 2.0 else caret_bottom + 2.0;

    var doc_bounds: ?Rect = null;
    if (lsp.selected < lsp.items.items.len) {
        const sel_item = lsp.items.items[lsp.selected];
        const show_doc = sel_item.documentation.len > 0 or sel_item.detail.len > 28;
        if (show_doc) {
            const doc_h = estimateDocCardHeight(sel_item);
            const right_space = (vp.x + vp.width) - (popup_x + width + 6.0);
            const left_space = (popup_x - 6.0) - vp.x;
            if (right_space >= 210.0) {
                const dw = @min(310.0, right_space);
                const dy = std.math.clamp(popup_y, vp.y + 4.0, @max(vp.y + 4.0, bottom - doc_h - 4.0));
                doc_bounds = .{ .x = popup_x + width + 6.0, .y = dy, .width = dw, .height = doc_h };
            } else if (left_space >= 210.0) {
                const dw = @min(310.0, left_space);
                const dy = std.math.clamp(popup_y, vp.y + 4.0, @max(vp.y + 4.0, bottom - doc_h - 4.0));
                doc_bounds = .{ .x = popup_x - dw - 6.0, .y = dy, .width = dw, .height = doc_h };
            }
        }
    }

    return .{
        .bounds = .{ .x = popup_x, .y = popup_y, .width = width, .height = height },
        .doc_bounds = doc_bounds,
        .anchor_x = std.math.clamp(caret_x, popup_x, popup_x + width),
        .anchor_y = if (open_above) popup_y + height else popup_y,
        .first = first_in.*,
        .count = count,
        .open_above = open_above,
    };
}

fn estimateDocCardHeight(item: lsp_mod.Item) f32 {
    var h: f32 = 16.0;
    if (item.detail.len > 0) h += 24.0;
    if (item.documentation.len > 0) {
        var lines: usize = 1;
        for (item.documentation) |c| {
            if (c == '\n') lines += 1;
        }
        const wrapped_extra = item.documentation.len / 44;
        const est_lines = @min(lines + wrapped_extra, 9);
        h += @as(f32, @floatFromInt(est_lines)) * 16.0 + 4.0;
    }
    return std.math.clamp(h, 40.0, 196.0);
}

pub fn drawCompletion(
    lsp: *const lsp_mod.Manager,
    doc: *const Document,
    popup: CompletionPopup,
    hover_idx: ?usize,
    pressed_idx: ?usize,
    opened_ms: f64,
    sel_y_state: *f32,
    sel_init: *bool,
    cp: theme.ChromePalette,
    sp: theme.SyntaxPalette,
) void {
    const anim_on = platform.c.sweep_animations_enabled();
    const raw_t: f32 = if (!anim_on) 1.0 else std.math.clamp(@as(f32, @floatCast((platform.timeMs() - opened_ms) / 130.0)), 0.0, 1.0);
    const e = motion.easeOut(raw_t);
    const scale = 0.96 + 0.04 * e;
    const b = motion.originScaleRect(popup.bounds, popup.anchor_x, popup.anchor_y, scale);
    const bg = theme.mix(cp.pane_bg, cp.text_primary, 0.045);
    const border = theme.mix(bg, cp.text_primary, 0.17);
    const panel_a: u8 = @intFromFloat(@round(255.0 * e));

    platform.drawRoundedRect(b.x - 3, b.y - 1.5, b.width + 6, b.height + 5.5, 9, 0, 0x000000, @intFromFloat(@round(34.0 * e)));
    platform.drawRoundedRect(b.x - 1, b.y - 0.5, b.width + 2, b.height + 2.5, 7, 0, 0x000000, @intFromFloat(@round(54.0 * e)));
    platform.drawRoundedRect(b.x, b.y, b.width, b.height, 6, 0, border, panel_a);
    platform.drawRoundedRect(b.x + 1, b.y + 1, b.width - 2, b.height - 2, 5, 0, bg, panel_a);

    if (lsp.selected >= popup.first and lsp.selected < popup.first + popup.count) {
        const target_rel_y = @as(f32, @floatFromInt(lsp.selected - popup.first)) * completion_row_height;
        if (!anim_on or !sel_init.*) {
            sel_y_state.* = target_rel_y;
            sel_init.* = true;
        }
        const sel_y = b.y + (completion_inset + sel_y_state.*) * scale;
        const row_h = completion_row_height * scale;
        platform.drawRoundedRect(b.x + 4, sel_y, b.width - 8, row_h, 4.0, 0, theme.mix(bg, cp.text_primary, 0.135), panel_a);
    }

    var prefix_buf: [512]u8 = undefined;
    const typed_prefix = lsp.currentPrefix(doc, &prefix_buf);

    for (lsp.items.items[popup.first..][0..popup.count], popup.first..) |item, index| {
        const row_h = completion_row_height * scale;
        const y = b.y + (completion_inset + @as(f32, @floatFromInt(index - popup.first)) * completion_row_height) * scale;
        if (index == hover_idx or index == pressed_idx) {
            if (index != lsp.selected or index == pressed_idx) {
                const amount: f32 = if (index == pressed_idx) 0.20 else 0.08;
                platform.drawRoundedRect(b.x + 4, y, b.width - 8, row_h, 4.0, 0, theme.mix(bg, cp.text_primary, amount), panel_a);
            }
        }

        const tile_x = b.x + 10.0 * scale;
        const tile_y = y + (row_h - 16.0 * scale) * 0.5;
        drawKindIcon(item.kind, tile_x, tile_y, scale, bg, sp, cp, panel_a);

        const label_x = tile_x + 22.0 * scale;
        const detail_w: f32 = if (item.detail.len == 0) 0 else @min(platform.measureTextUi(item.detail, 2) + 4.0, popup.bounds.width * 0.36);
        const trailing: f32 = if (detail_w == 0) 12.0 else detail_w + 18.0;
        const steady_avail_w = @max(popup.bounds.width - 32.0 - trailing, 24.0);
        const steady_row_text_h = completion_row_height - 6.0;

        const label_ink = if (item.deprecated) cp.text_muted else cp.text_primary;
        const drawn_label_w = drawHighlightedCodeLabel(label_x, y + 4.0 * scale, steady_avail_w, steady_row_text_h, item.label, typed_prefix, label_ink, cp.text_muted, panel_a);
        if (item.deprecated and drawn_label_w > 2.0) {
            platform.drawLine(label_x, y + row_h * 0.5, label_x + @min(drawn_label_w, steady_avail_w), y + row_h * 0.5, 1.0, false, cp.text_muted, panel_a);
        }

        if (item.label_detail.len > 0 and drawn_label_w + 10.0 < steady_avail_w) {
            const ld_x = label_x + drawn_label_w;
            const ld_w = steady_avail_w - drawn_label_w;
            platform.drawTextUi(ld_x, y + 4.0 * scale, ld_w, steady_row_text_h, item.label_detail, 2, cp.text_muted, @intFromFloat(@round(205.0 * e)));
        }

        if (detail_w > 0) {
            platform.drawTextUi(b.x + b.width - detail_w - 10.0, y + 4.0 * scale, detail_w, steady_row_text_h, item.detail, 2, cp.text_muted, @intFromFloat(@round(195.0 * e)));
        }
    }

    const len = lsp.items.items.len;
    if (len > popup.count) {
        const track = (b.height - completion_inset * 2 * scale);
        const tscale = track / @as(f32, @floatFromInt(len));
        const size = @max(8, @as(f32, @floatFromInt(popup.count)) * tscale);
        const progress = @as(f32, @floatFromInt(popup.first)) / @as(f32, @floatFromInt(len - popup.count));
        platform.drawRoundedRect(b.x + b.width - 4.5, b.y + completion_inset * scale + progress * (track - size), 2, size, 1, 0, border, panel_a);
    }

    if (popup.doc_bounds) |raw_db| {
        if (lsp.selected < lsp.items.items.len) {
            const db = motion.originScaleRect(raw_db, raw_db.x, popup.anchor_y, scale);
            drawDocCard(db, lsp.items.items[lsp.selected], bg, border, cp, panel_a);
        }
    }
}

fn drawHighlightedCodeLabel(
    x: f32,
    y: f32,
    max_w: f32,
    h: f32,
    label: []const u8,
    prefix: []const u8,
    primary_rgb: u32,
    muted_rgb: u32,
    alpha: u8,
) f32 {
    if (label.len == 0) return 0;
    const is_ascii = blk: {
        for (label) |c| {
            if (c >= 0x80) break :blk false;
        }
        break :blk true;
    };
    const cell_w = platform.uiCodeCellWidth();
    if (!is_ascii or prefix.len == 0 or cell_w <= 0.1 or label.len > 64) {
        platform.drawTextUi(x, y, max_w, h, label, 2, primary_rgb, alpha);
        return @min(platform.measureTextUi(label, 2), max_w);
    }

    var match_mask: [64]bool = @splat(false);
    var pi: usize = 0;
    for (label, 0..) |ch, li| {
        if (pi < prefix.len and std.ascii.toLower(ch) == std.ascii.toLower(prefix[pi])) {
            match_mask[li] = true;
            pi += 1;
        }
    }
    if (pi != prefix.len) {
        platform.drawTextUi(x, y, max_w, h, label, 2, primary_rgb, alpha);
        return @min(platform.measureTextUi(label, 2), max_w);
    }

    const dim_rgb = theme.mix(primary_rgb, muted_rgb, 0.25);
    var cur_x = x;
    var i: usize = 0;
    while (i < label.len) {
        const matched = match_mask[i];
        var j = i + 1;
        while (j < label.len and match_mask[j] == matched) : (j += 1) {}
        const seg = label[i..j];
        const seg_w = @as(f32, @floatFromInt(seg.len)) * cell_w;
        const avail = max_w - (cur_x - x);
        if (avail <= 2.0) break;
        platform.drawTextUi(cur_x, y, @min(seg_w + 4.0, avail), h, seg, if (matched) 3 else 2, if (matched) primary_rgb else dim_rgb, alpha);
        cur_x += seg_w;
        i = j;
    }
    return @min(@as(f32, @floatFromInt(label.len)) * cell_w, max_w);
}

fn drawDocCard(db: Rect, item: lsp_mod.Item, bg: u32, border: u32, cp: theme.ChromePalette, alpha: u8) void {
    platform.drawRoundedRect(db.x - 2, db.y - 1, db.width + 4, db.height + 4, 8, 0, 0x000000, alpha / 6);
    platform.drawRoundedRect(db.x, db.y, db.width, db.height, 6, 0, border, alpha);
    platform.drawRoundedRect(db.x + 1, db.y + 1, db.width - 2, db.height - 2, 5, 0, bg, alpha);

    platform.pushClip(db.x + 10, db.y + 6, @max(db.width - 20, 10), @max(db.height - 12, 10));
    defer platform.popClip();

    var cy = db.y + 8.0;
    const inner_w = @max(db.width - 20.0, 20.0);
    if (item.detail.len > 0) {
        platform.drawTextUi(db.x + 10.0, cy, inner_w, 18.0, item.detail, 2, cp.text_primary, alpha);
        cy += 20.0;
        if (item.documentation.len > 0) {
            platform.drawLine(db.x + 10.0, cy, db.x + db.width - 10.0, cy, 1.0, false, cp.border, alpha / 2);
            cy += 5.0;
        }
    }
    if (item.documentation.len > 0) {
        _ = drawWrappedSmallLines(db.x + 10.0, cy, inner_w, db.y + db.height - 8.0, item.documentation, cp.text_muted, alpha);
    }
}

fn countWrappedSmallLines(text: []const u8, max_w: f32) usize {
    const approx_chars: usize = @max(@as(usize, @intFromFloat(@floor(max_w / 6.3))), 16);
    var count: usize = 0;
    var lines_it = std.mem.splitScalar(u8, text, '\n');
    while (lines_it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, " \t\r");
        if (line.len == 0) {
            count += 1;
            continue;
        }
        var off: usize = 0;
        while (off < line.len) {
            var end = @min(off + approx_chars, line.len);
            if (end < line.len) {
                while (end > off and (line[end] & 0xC0) == 0x80) end -= 1;
                if (std.mem.lastIndexOfScalar(u8, line[off..end], ' ')) |sp_idx| {
                    if (sp_idx > approx_chars / 3) end = off + sp_idx;
                }
                if (end == off) end = @min(off + approx_chars, line.len);
            }
            const part = std.mem.trimStart(u8, line[off..end], " ");
            if (part.len > 0) count += 1;
            off = end;
            while (off < line.len and line[off] == ' ') off += 1;
        }
    }
    return @max(count, 1);
}

fn drawWrappedSmallLines(x: f32, start_y: f32, max_w: f32, max_y: f32, text: []const u8, rgb: u32, alpha: u8) f32 {
    var y = start_y;
    const approx_chars: usize = @max(@as(usize, @intFromFloat(@floor(max_w / 6.3))), 16);
    var lines_it = std.mem.splitScalar(u8, text, '\n');
    while (lines_it.next()) |raw_line| {
        if (y + 14.0 > max_y) break;
        const line = std.mem.trimEnd(u8, raw_line, " \t\r");
        if (line.len == 0) {
            y += 7.0;
            continue;
        }
        var off: usize = 0;
        while (off < line.len) {
            if (y + 14.0 > max_y) return y;
            var end = @min(off + approx_chars, line.len);
            if (end < line.len) {
                while (end > off and (line[end] & 0xC0) == 0x80) end -= 1;
                if (std.mem.lastIndexOfScalar(u8, line[off..end], ' ')) |sp_idx| {
                    if (sp_idx > approx_chars / 3) end = off + sp_idx;
                }
                if (end == off) end = @min(off + approx_chars, line.len);
            }
            const part = std.mem.trimStart(u8, line[off..end], " ");
            if (part.len > 0) {
                platform.drawTextUi(x, y, max_w, 16.0, part, 4, rgb, alpha);
                y += 15.5;
            }
            off = end;
            while (off < line.len and line[off] == ' ') off += 1;
        }
    }
    return y;
}

pub fn drawSignatureHelp(
    sh: lsp_mod.SignatureHelp,
    doc: *const Document,
    vp: Rect,
    code_x: f32,
    ed_cell_w: f32,
    ed_cell_h: f32,
    completion_popup: ?CompletionPopup,
    line_buf: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    cp: theme.ChromePalette,
) void {
    if (sh.signatures.len == 0) return;
    const sig_idx = @min(sh.active_signature, sh.signatures.len - 1);
    const sig = sh.signatures[sig_idx];

    const caret = doc.cursors.primarySelection().head;
    const lc = doc.table.offsetToLineCol(caret);
    const caret_top = vp.y + 4.0 + @as(f32, @floatFromInt(lc.line)) * ed_cell_h - doc.scroll_y;
    const caret_bottom = caret_top + ed_cell_h;
    if (caret_bottom <= vp.y or caret_top >= vp.y + vp.height) return;

    const range = doc.table.lineRange(lc.line);
    const prefix_len = @min(caret - range.start, 4096);
    line_buf.resize(gpa, prefix_len) catch return;
    _ = doc.table.copyRange(range.start, range.start + prefix_len, line_buf.items);
    const col = visual_col.visualColAtByte(line_buf.items, prefix_len, doc.tab_size);
    const caret_x = code_x + @as(f32, @floatFromInt(col)) * ed_cell_w - doc.scroll_x;

    var count_buf: [24]u8 = undefined;
    const counter_text = if (sh.signatures.len > 1)
        std.fmt.bufPrint(&count_buf, "{d}/{d}", .{ sig_idx + 1, sh.signatures.len }) catch ""
    else
        "";
    const counter_w: f32 = if (counter_text.len > 0) platform.measureTextUi(counter_text, 4) + 14.0 else 0.0;
    const sig_w = platform.measureTextUi(sig.label, 3);
    const w = std.math.clamp(counter_w + sig_w + 22.0, 180.0, @min(520.0, vp.width - 16.0));
    const has_doc = sig.documentation.len > 0;
    const h: f32 = if (has_doc) 52.0 else 28.0;

    const x = std.math.clamp(caret_x - 16.0, code_x, @max(code_x, vp.x + vp.width - w - 6.0));
    var place_below = false;
    if (completion_popup) |cp_pop| {
        if (cp_pop.open_above) place_below = true;
    } else if (caret_top - vp.y < h + 6.0) {
        place_below = true;
    }
    const y = if (place_below)
        @min(caret_bottom + 4.0, vp.y + vp.height - h - 4.0)
    else
        @max(vp.y + 4.0, caret_top - h - 4.0);

    const bg = theme.mix(cp.pane_bg, cp.text_primary, 0.05);
    const border = theme.mix(bg, cp.text_primary, 0.18);
    platform.drawRoundedRect(x - 2, y - 1, w + 4, h + 4, 8, 0, 0x000000, 44);
    platform.drawRoundedRect(x, y, w, h, 6, 0, border, 255);
    platform.drawRoundedRect(x + 1, y + 1, w - 2, h - 2, 5, 0, bg, 255);

    var tx = x + 10.0;
    if (counter_text.len > 0) {
        platform.drawRoundedRect(tx, y + 6.0, counter_w - 6.0, 16.0, 4.0, 0, theme.mix(bg, cp.text_primary, 0.10), 255);
        platform.drawTextUi(tx + 4.0, y + 6.5, counter_w - 10.0, 16.0, counter_text, 4, cp.text_muted, 240);
        tx += counter_w;
    }

    const max_sig_w = @max(x + w - 10.0 - tx, 20.0);
    const param_opt: ?lsp_mod.ParamSpan = if (sh.active_parameter < sig.params.len) sig.params[sh.active_parameter] else null;
    if (param_opt) |p| {
        const ps = @min(p.start, sig.label.len);
        const pe = @min(p.end, sig.label.len);
        const before = sig.label[0..ps];
        const active = sig.label[ps..pe];
        const after = sig.label[pe..];
        const cell_w = platform.uiCodeCellWidth();
        const is_ascii = isAsciiSlice(sig.label);
        if (is_ascii and cell_w > 0.1 and ps < pe) {
            const bw = @as(f32, @floatFromInt(before.len)) * cell_w;
            const aw = @as(f32, @floatFromInt(active.len)) * cell_w;
            if (before.len > 0) platform.drawTextUi(tx, y + 6.0, @min(bw + 4.0, max_sig_w), 18.0, before, 2, cp.text_muted, 240);
            if (bw < max_sig_w) {
                const ax = tx + bw;
                const draw_aw = @min(aw, max_sig_w - bw);
                platform.drawRoundedRect(ax - 1.5, y + 5.0, draw_aw + 3.0, 17.0, 3.0, 0, theme.mix(bg, cp.text_primary, 0.11), 255);
                platform.drawTextUi(ax, y + 6.0, @min(aw + 4.0, max_sig_w - bw), 18.0, active, 3, cp.text_primary, 255);
            }
            if (after.len > 0 and bw + aw < max_sig_w) {
                platform.drawTextUi(tx + bw + aw, y + 6.0, max_sig_w - bw - aw, 18.0, after, 2, cp.text_muted, 240);
            }
        } else {
            platform.drawTextUi(tx, y + 6.0, max_sig_w, 18.0, sig.label, 2, cp.text_primary, 255);
        }
    } else {
        platform.drawTextUi(tx, y + 6.0, max_sig_w, 18.0, sig.label, 2, cp.text_primary, 255);
    }

    if (has_doc) {
        platform.drawTextUi(x + 10.0, y + 28.0, w - 20.0, 16.0, sig.documentation, 4, cp.text_muted, 230);
    }
}

fn isAsciiSlice(s: []const u8) bool {
    for (s) |c| {
        if (c >= 0x80) return false;
    }
    return true;
}

pub fn drawLineDiagnostics(
    diags: []const lsp_mod.Diagnostic,
    line_start: usize,
    line_end: usize,
    line_bytes: []const u8,
    tab_size: u8,
    gutter_x: f32,
    code_x: f32,
    scroll_x: f32,
    ly: f32,
    ed_cell_w: f32,
    ed_cell_h: f32,
    pane_right: f32,
    cp: theme.ChromePalette,
) void {
    if (diags.len == 0) return;
    // Find first diagnostic whose end > line_start, or start >= line_start.
    var lo: usize = 0;
    var hi: usize = diags.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (diags[mid].end < line_start) lo = mid + 1 else hi = mid;
    }
    // Also back up slightly in case an earlier multiline diagnostic spans into this line.
    while (lo > 0 and diags[lo - 1].end >= line_start) lo -= 1;

    var worst_sev: u8 = 255;
    var idx = lo;
    while (idx < diags.len) : (idx += 1) {
        const d = diags[idx];
        if (d.start > line_end) break;
        if (d.end < line_start) continue;
        worst_sev = @min(worst_sev, d.severity);
        const rel_s = @min(if (d.start <= line_start) 0 else d.start - line_start, line_bytes.len);
        const rel_e = @min(if (d.end >= line_end) line_bytes.len else d.end - line_start, line_bytes.len);
        const vs = visual_col.visualColAtByte(line_bytes, rel_s, tab_size);
        var ve = visual_col.visualColAtByte(line_bytes, rel_e, tab_size);
        if (ve <= vs) ve = vs + 1;
        const sx = code_x + @as(f32, @floatFromInt(vs)) * ed_cell_w - scroll_x;
        const sw = @max(@as(f32, @floatFromInt(ve - vs)) * ed_cell_w, ed_cell_w * 0.8);
        if (sx + sw < code_x or sx > pane_right) continue;
        const col = diagColor(d.severity, cp);
        drawSquiggle(sx, ly + ed_cell_h - 2.0, sw, col);
    }

    if (worst_sev <= 2) {
        platform.drawEllipse(gutter_x + 5.0, ly + ed_cell_h * 0.5, 2.2, 2.2, 0, diagColor(worst_sev, cp), 220);
    }
}

fn diagColor(severity: u8, cp: theme.ChromePalette) u32 {
    return switch (severity) {
        1 => 0xE06C75,
        2 => 0xDDB15B,
        else => cp.text_muted,
    };
}

fn drawSquiggle(x: f32, y: f32, width: f32, col: u32) void {
    const step: f32 = 4.0;
    var cx = x;
    const end_x = x + width;
    if (width <= step * 1.5) {
        platform.drawLine(x, y, end_x, y, 1.3, true, col, 235);
        return;
    }
    var up = true;
    while (cx < end_x) {
        const nx = @min(cx + step, end_x);
        const y0 = if (up) y else y - 1.5;
        const y1 = if (up) y - 1.5 else y;
        platform.drawLine(cx, y0, nx, y1, 1.15, true, col, 235);
        cx = nx;
        up = !up;
    }
}

fn diagSeverityLabel(severity: u8) []const u8 {
    return switch (severity) {
        1 => "Error",
        2 => "Warning",
        3 => "Info",
        else => "Hint",
    };
}

pub fn drawHoverPopover(
    hover_opt: ?lsp_mod.HoverInfo,
    diags: []const lsp_mod.Diagnostic,
    hover_offset: ?usize,
    doc: *const Document,
    vp: Rect,
    code_x: f32,
    ed_cell_w: f32,
    ed_cell_h: f32,
    line_buf: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    cp: theme.ChromePalette,
) ?Rect {
    const off = hover_offset orelse (if (hover_opt) |hi| hi.offset else return null);
    var matching_diags: [3]lsp_mod.Diagnostic = undefined;
    var matching_count: usize = 0;
    for (diags) |d| {
        if (off >= d.start and off <= @max(d.end, d.start + 1)) {
            matching_diags[matching_count] = d;
            matching_count += 1;
            if (matching_count == matching_diags.len) break;
        }
    }
    if (matching_count == 0 and hover_opt == null) return null;

    const lc = doc.table.offsetToLineCol(off);
    const line_r = doc.table.lineRange(lc.line);
    const prefix_len = @min(off - line_r.start, 4096);
    line_buf.resize(gpa, prefix_len) catch return null;
    _ = doc.table.copyRange(line_r.start, line_r.start + prefix_len, line_buf.items);
    const col = visual_col.visualColAtByte(line_buf.items, prefix_len, doc.tab_size);

    const anchor_x = code_x + @as(f32, @floatFromInt(col)) * ed_cell_w - doc.scroll_x;
    const line_top = vp.y + 4.0 + @as(f32, @floatFromInt(lc.line)) * ed_cell_h - doc.scroll_y;
    const line_bottom = line_top + ed_cell_h;
    if (line_bottom <= vp.y or line_top >= vp.y + vp.height) return null;

    var w: f32 = 240.0;
    for (matching_diags[0..matching_count]) |d| {
        const sev_w = platform.measureTextUi(diagSeverityLabel(d.severity), 5);
        const src_w: f32 = if (d.source.len > 0) platform.measureTextUi(d.source, 4) + 18.0 else 0.0;
        w = @max(w, 34.0 + sev_w + src_w);
        w = @max(w, @min(platform.measureTextUi(d.message, 4) + 28.0, 460.0));
    }
    if (hover_opt) |hv| {
        var max_line_len: usize = 0;
        var it = std.mem.splitScalar(u8, hv.text, '\n');
        while (it.next()) |ln| {
            max_line_len = @max(max_line_len, ln.len);
        }
        w = @max(w, @min(@as(f32, @floatFromInt(@min(max_line_len, 60))) * 7.2 + 24.0, 460.0));
    }
    w = @min(w, @max(vp.width - 16.0, 140.0));

    const inner_w = @max(w - 20.0, 20.0);
    var h: f32 = 14.0;
    for (matching_diags[0..matching_count], 0..) |d, idx| {
        if (idx > 0) h += 6.0;
        const msg_lines = @min(countWrappedSmallLines(d.message, inner_w), 5);
        h += 18.0 + @as(f32, @floatFromInt(msg_lines)) * 15.5;
    }
    if (hover_opt) |hv| {
        if (matching_count > 0) h += 6.0;
        const hv_lines = @min(countWrappedSmallLines(hv.text, inner_w), 10);
        h += @as(f32, @floatFromInt(hv_lines)) * 15.5;
    }
    h = std.math.clamp(h, 36.0, @min(260.0, @max(vp.height - 16.0, 40.0)));

    const open_below = (line_top - vp.y) < h + 8.0;
    const x = std.math.clamp(anchor_x - 16.0, code_x, @max(code_x, vp.x + vp.width - w - 8.0));
    const y = if (open_below)
        @min(line_bottom + 4.0, vp.y + vp.height - h - 4.0)
    else
        @max(vp.y + 4.0, line_top - h - 4.0);

    const bg = theme.mix(cp.pane_bg, cp.text_primary, 0.05);
    const border = theme.mix(bg, cp.text_primary, 0.18);
    platform.drawRoundedRect(x - 2, y - 1, w + 4, h + 4, 8, 0, 0x000000, 44);
    platform.drawRoundedRect(x, y, w, h, 6, 0, border, 255);
    platform.drawRoundedRect(x + 1, y + 1, w - 2, h - 2, 5, 0, bg, 255);

    platform.pushClip(x + 10.0, y + 6.0, @max(w - 20.0, 10.0), @max(h - 12.0, 10.0));
    defer platform.popClip();

    var cy = y + 8.0;
    const max_y = y + h - 6.0;
    for (matching_diags[0..matching_count], 0..) |d, idx| {
        if (cy + 16.0 > max_y) break;
        if (idx > 0) {
            platform.drawLine(x + 10.0, cy, x + w - 10.0, cy, 1.0, false, cp.border, 110);
            cy += 5.0;
        }
        const sev_label = diagSeverityLabel(d.severity);
        const sev_w = platform.measureTextUi(sev_label, 5);
        platform.drawEllipse(x + 14.0, cy + 7.5, 3.0, 3.0, 0, diagColor(d.severity, cp), 255);
        platform.drawTextUi(x + 22.0, cy, @min(sev_w + 4.0, inner_w - 12.0), 16.0, sev_label, 5, cp.text_muted, 240);
        if (d.source.len > 0) {
            const pill_x = x + 22.0 + sev_w + 8.0;
            const avail_pill = x + w - 10.0 - pill_x;
            if (avail_pill > 20.0) {
                const pill_w = @min(platform.measureTextUi(d.source, 4) + 10.0, avail_pill);
                platform.drawRoundedRect(pill_x, cy, pill_w, 15.0, 3.5, 0, theme.mix(bg, cp.text_primary, 0.10), 255);
                platform.drawTextUi(pill_x + 5.0, cy - 0.5, @max(pill_w - 10.0, 4.0), 16.0, d.source, 4, cp.text_muted, 235);
            }
        }
        cy += 18.0;
        cy = drawWrappedSmallLines(x + 10.0, cy, inner_w, max_y, d.message, cp.text_primary, 255);
    }
    if (hover_opt) |hv| {
        if (matching_count > 0 and cy + 18.0 <= max_y) {
            cy += 2.0;
            platform.drawLine(x + 10.0, cy, x + w - 10.0, cy, 1.0, false, cp.border, 140);
            cy += 5.0;
        }
        _ = drawWrappedSmallLines(x + 10.0, cy, inner_w, max_y, hv.text, cp.text_muted, 245);
    }
    return .{ .x = x, .y = y, .width = w, .height = h };
}
