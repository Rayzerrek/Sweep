const std = @import("std");
const platform = @import("../../windows/platform.zig");
const syntax = @import("../../editor/syntax.zig");
const visual_col = @import("../../editor/visual_col.zig");
const theme = @import("../../workspace/theme.zig");
const settings_mod = @import("../../workspace/settings.zig");
const pane_tree = @import("../../workspace/pane_tree.zig");
const scrollbar_mod = @import("../scrollbar.zig");
const intellisense_ui = @import("../intellisense_ui.zig");
const app_mod = @import("../state.zig");
const ui_layout = @import("../ui/layout.zig");

const App = app_mod.App;
const PaneSlot = pane_tree.PaneSlot;

pub fn render(
    app: *App,
    pane: *const PaneSlot,
    focused: bool,
    show_header: bool,
    cp: theme.ChromePalette,
    sp: theme.SyntaxPalette,
    m: settings_mod.UiMetrics,
) void {
    const b = pane.bounds;
    const pane_rad: f32 = if (m.pane_gap > 1) 6 else 0;
    platform.drawRoundedRect(b.x, b.y, b.width, b.height, pane_rad, 0, cp.pane_bg, 255);

    const doc = (if (pane.active_doc_id) |id| app.findDoc(id) else null) orelse app.activeEditorDoc() orelse return;
    const header_h: f32 = if (show_header) m.pane_header_height else 0;
    if (show_header) {
        if (pane_rad > 0) {
            platform.pushClip(b.x, b.y, b.width, header_h);
            platform.drawRoundedRect(b.x, b.y, b.width, header_h + pane_rad, pane_rad, 0, cp.pane_header_bg, 255);
            platform.popClip();
        } else {
            platform.drawRect(b.x, b.y, b.width, header_h, cp.pane_header_bg, 255);
        }
        platform.drawTextUi(b.x + 12, b.y + (header_h - 17) * 0.5, b.width - 40, 18, doc.display_name, if (focused) 1 else 0, if (focused) cp.text_primary else cp.text_muted, 240);
        platform.drawLine(b.x, b.y + header_h - 0.5, b.x + b.width, b.y + header_h - 0.5, 1.0, false, cp.border, 120);
    }

    const content_y = b.y + header_h;
    const content_h = @max(b.height - header_h, 0);
    if (content_h <= 2) return;

    platform.pushClip(b.x, content_y, b.width, content_h);
    defer platform.popClip();

    const total_lines = doc.table.lineCount();
    const gutter_w = ui_layout.gutterWidth(app, doc);
    const code_x = b.x + gutter_w + m.code_padding_left;

    const first_vis_line: usize = @intFromFloat(@max(0.0, @floor(doc.scroll_y / app.ed_cell_h)));
    const vis_rows: usize = @intFromFloat(@ceil(content_h / app.ed_cell_h) + 2);
    const last_vis_line = @min(total_lines, first_vis_line + vis_rows);

    const prim_lc = doc.table.offsetToLineCol(doc.cursors.primarySelection().head);

    const highlight = app.settings.syntax_highlighting and doc.language != .plain and !doc.usesLargeFileMode();
    const tracks_state = highlight and doc.language.tracksLineState();
    if (tracks_state) doc.ensureSyntaxStateBefore(app.gpa, first_vis_line) catch {};

    var num_buf: [16]u8 = undefined;
    var max_vis_cols: usize = 0;
    const diags = app.lsp.diagnosticsFor(doc);
    const search_matches = doc.search.matches.items;

    for (first_vis_line..last_vis_line) |line_idx| {
        const ly = content_y + 4.0 + @as(f32, @floatFromInt(line_idx)) * app.ed_cell_h - doc.scroll_y;
        const range = doc.table.lineRange(line_idx);
        const line_len = range.end - range.start;
        const draw_end = range.start + @min(line_len, 4096);
        // Read at most one extra byte to see if the display limit splits a UTF-8 sequence.
        const read_end = draw_end + @intFromBool(draw_end < range.end);
        const bytes = doc.table.contiguousSlice(range.start, read_end) orelse blk: {
            app.line_buf.resize(app.gpa, read_end - range.start) catch continue;
            _ = doc.table.copyRange(range.start, read_end, app.line_buf.items);
            break :blk app.line_buf.items;
        };
        var draw_len = draw_end - range.start;
        if (read_end != draw_end) {
            while (draw_len > 0 and bytes[draw_len] & 0xC0 == 0x80) draw_len -= 1;
        }
        const line_slice = bytes[0..draw_len];

        if (app.settings.highlight_active_line and line_idx == prim_lc.line) {
            platform.drawRect(b.x, ly, b.width, app.ed_cell_h, sp.active_line_bg, 255);
        }

        if (app.settings.show_line_numbers) {
            const num_str = std.fmt.bufPrint(&num_buf, "{d}", .{line_idx + 1}) catch "";
            const num_x = b.x + gutter_w - m.gutter_padding * 0.5 - @as(f32, @floatFromInt(num_str.len)) * app.ed_cell_w;
            const num_col = if (line_idx == prim_lc.line) sp.gutter_active_fg else sp.gutter_fg;
            platform.drawTextCode(num_x, ly, gutter_w, app.ed_cell_h, num_str, 0, num_col, 255, false);
        }

        // Seek per visible row so a clipped line with many matches cannot stall paint.
        const first_match = doc.search.firstMatchEndingAfter(range.start);
        for (search_matches[first_match..], first_match..) |m_range, m_idx| {
            if (m_range.start >= range.start + line_slice.len) break;
            const hs_b = @min(@max(m_range.start, range.start) - range.start, line_slice.len);
            const he_b = @min(@min(m_range.end, range.end) - range.start, line_slice.len);
            const hs = visual_col.visualColAtByte(line_slice, hs_b, doc.tab_size);
            const he = visual_col.visualColAtByte(line_slice, he_b, doc.tab_size);
            if (he > hs) {
                const hx = code_x + @as(f32, @floatFromInt(hs)) * app.ed_cell_w - doc.scroll_x;
                const hw = @as(f32, @floatFromInt(he - hs)) * app.ed_cell_w;
                const is_cur = doc.search.active_match == m_idx;
                platform.drawRoundedRect(hx, ly, hw, app.ed_cell_h, 3, 0, if (is_cur) sp.search_active_bg else sp.search_match_bg, 230);
            }
        }

        for (doc.cursors.items.items) |sel| {
            if (sel.isEmpty()) continue;
            const s = sel.start();
            const e = sel.end();
            if (e <= range.start or s > range.end_with_eol) continue;
            const b_s = if (s <= range.start) 0 else @min(s - range.start, line_slice.len);
            const b_e = if (e >= range.end) line_slice.len else @min(e - range.start, line_slice.len);
            const vis_s = visual_col.visualColAtByte(line_slice, b_s, doc.tab_size);
            const vis_e = visual_col.visualColAtByte(line_slice, b_e, doc.tab_size) + @intFromBool(e > range.end);
            if (vis_e > vis_s) {
                const sx = code_x + @as(f32, @floatFromInt(vis_s)) * app.ed_cell_w - doc.scroll_x;
                const sw = @as(f32, @floatFromInt(vis_e - vis_s)) * app.ed_cell_w;
                platform.drawRect(sx, ly, sw, app.ed_cell_h, sp.selection_bg, 255);
            }
        }

        intellisense_ui.drawLineDiagnostics(
            diags,
            range.start,
            range.end,
            line_slice,
            doc.tab_size,
            b.x,
            code_x,
            doc.scroll_x,
            ly,
            app.ed_cell_w,
            app.ed_cell_h,
            b.x + b.width,
            cp,
        );

        if (line_slice.len != 0 or (tracks_state and doc.syntax_cache.dirty_from == line_idx)) {
            const plain_run = [1]syntax.Token{.{ .start = 0, .len = @intCast(line_slice.len), .kind = .plain }};
            var runs: []const syntax.Token = &plain_run;
            if (highlight and (!tracks_state or doc.syntax_cache.dirty_from >= line_idx)) {
                const st_before = if (tracks_state) doc.syntax_cache.stateBeforeLine(line_idx) else .normal;
                if (syntax.tokenizeLine(app.gpa, doc.language, line_slice, st_before, &app.tokens_buf)) |st_after| {
                    runs = app.tokens_buf.items;
                    if (tracks_state and doc.syntax_cache.dirty_from == line_idx and draw_len == line_len) {
                        doc.syntax_cache.recordEndState(app.gpa, line_idx, st_after) catch {};
                    }
                } else |_| {}
                // A clipped or failed token pass cannot establish the next line's state.
                if (tracks_state and doc.syntax_cache.dirty_from == line_idx) {
                    doc.ensureSyntaxStateBefore(app.gpa, line_idx + 1) catch {};
                }
            }

            var col_cursor: usize = 0;
            for (runs) |tok| {
                const tok_slice = line_slice[tok.start .. tok.start + tok.len];
                const tok_vis_w = visual_col.visualSpanWidth(tok_slice, col_cursor, doc.tab_size);
                const tx = code_x + @as(f32, @floatFromInt(col_cursor)) * app.ed_cell_w - doc.scroll_x;
                const tw = @as(f32, @floatFromInt(tok_vis_w)) * app.ed_cell_w + 8.0;
                if (tx + tw >= code_x and tx < b.x + b.width) {
                    var has_ink = false;
                    for (tok_slice) |ch| {
                        if (ch != ' ' and ch != '\t') {
                            has_ink = true;
                            break;
                        }
                    }
                    if (has_ink) {
                        const draw_slice = visual_col.expandTabs(app.gpa, tok_slice, col_cursor, doc.tab_size, &app.tab_expand_buf) catch tok_slice;
                        const t_col = sp.colorForToken(tok.kind);
                        platform.drawTextCode(tx, ly, tw, app.ed_cell_h, draw_slice, 0, t_col, 255, false);
                    }
                }
                col_cursor += tok_vis_w;
            }
            max_vis_cols = @max(max_vis_cols, col_cursor);
        }

        // Draw carets from the same visible line data as the text, with no input lag.
        if (focused and app.cursor_visible) {
            for (doc.cursors.items.items) |sel| {
                if (sel.head >= range.start and (sel.head <= range.end or sel.head < range.end_with_eol)) {
                    const col_bytes = @min(sel.head - range.start, line_slice.len);
                    const visual_c = visual_col.visualColAtByte(line_slice, col_bytes, doc.tab_size);
                    const cx = code_x + @as(f32, @floatFromInt(visual_c)) * app.ed_cell_w - doc.scroll_x;
                    platform.drawRoundedRect(cx, ly + 1, 2.0, app.ed_cell_h - 2, 1.0, 0, sp.cursor, 255);
                }
            }
        }
    }

    const vis_w = @as(f32, @floatFromInt(max_vis_cols)) * app.ed_cell_w;
    if (first_vis_line == 0 and last_vis_line == total_lines) {
        doc.max_line_w = vis_w;
    } else if (vis_w > doc.max_line_w) {
        doc.max_line_w = vis_w;
    }

    const v_t = scrollbar_mod.Target{ .editor_v = pane.id };
    const h_t = scrollbar_mod.Target{ .editor_h = pane.id };
    const v_hover = app.scrollbars.hoverFor(v_t);
    const h_hover = app.scrollbars.hoverFor(h_t);
    const vm = ui_layout.editorVMetrics(app, pane, doc, v_hover);
    const hm = ui_layout.editorHMetrics(app, pane, doc, h_hover);
    scrollbar_mod.render(vm, .vertical, cp, v_hover, app.scrollbars.isDragging(v_t), app.scrollbars.activity_t);
    scrollbar_mod.render(hm, .horizontal, cp, h_hover, app.scrollbars.isDragging(h_t), app.scrollbars.activity_t);
}
