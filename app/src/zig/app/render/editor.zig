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
const editor_view = @import("../editor_view.zig");
const Document = @import("../../editor/document.zig").Document;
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

    const doc = ui_layout.docForLeaf(app, pane) orelse return;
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

    const vp: pane_tree.Rect = .{ .x = b.x, .y = b.y + header_h, .width = b.width, .height = @max(b.height - header_h, 0) };
    if (vp.height <= 2) return;
    platform.pushClip(vp.x, vp.y, vp.width, vp.height);
    defer platform.popClip();

    if (focused and !app.sidebar_anim_active and !app.dragging_sidebar_edge and app.dragging_divider_id == null) {
        ui_layout.syncEditorScroll(app, doc, vp);
    }
    const view = ui_layout.editorView(app, doc, vp);
    const gutter_w = ui_layout.gutterWidth(app, doc);
    const total_rows = view.rows.count();
    const first_row = @min(total_rows - 1, @as(usize, @intFromFloat(@max(0.0, @floor(view.scroll_y / view.cell_h)))));
    const visible: usize = @intFromFloat(@ceil(vp.height / view.cell_h) + 2);
    const last_row = @min(total_rows, first_row + visible);
    const active_line = doc.table.offsetToLineCol(doc.cursors.primarySelection().head).line;
    const highlight = app.settings.syntax_highlighting and doc.language != .plain and !doc.usesLargeFileMode();
    const tracks_state = highlight and doc.language.tracksLineState();
    if (tracks_state) doc.ensureSyntaxStateBefore(app.gpa, view.rows.rowAt(first_row).line) catch {};

    const guide = printGuide(app, doc, view, vp);
    if (guide) |g| drawPrintGuide(g, vp.y, vp.height, sp);

    var num_buf: [16]u8 = undefined;
    var max_vis_cols: usize = 0;
    var diags = app.lsp.diagnosticsFor(doc);
    const search_matches = doc.search.matches.items;
    var token_line: ?usize = null;
    var line_tokens: ?TokenSpan = null;

    for (first_row..last_row) |row_idx| {
        const row = view.rows.rowAt(row_idx);
        const ly = view.rowY(row_idx);
        const code_x = view.rowX(row);
        const draw_end = editor_view.boundedEnd(&doc.table, row.start, row.end, editor_view.max_row_bytes);
        if (highlight and token_line != row.line) {
            token_line = row.line;
            line_tokens = tokenize(app, doc, row.line, tracks_state, view.rows.cache != null);
        }
        const bytes = if (line_tokens != null and line_tokens.?.start == row.start and line_tokens.?.end == draw_end)
            line_tokens.?.bytes
        else
            editor_view.readSpan(&doc.table, row.start, draw_end, app.gpa, &app.line_buf) catch continue;
        const active = row.line == active_line;
        const gutter_color = if (active) sp.gutter_active_fg else sp.gutter_fg;
        if (app.settings.highlight_active_line and active) {
            platform.drawRect(b.x, ly, b.width, view.cell_h, sp.active_line_bg, 255);
            // The opaque active-line fill hides the guide drawn under the whole viewport.
            if (guide) |g| drawPrintGuide(g, ly, view.cell_h, sp);
        }
        if (row.continuation) {
            // Deliberately leave the line-number column empty on continuation rows.
            const x = view.code_x + 1;
            const y = ly + view.cell_h * 0.52;
            platform.drawLine(x, y - 3, x, y + 2, 1, false, gutter_color, 145);
            platform.drawLine(x, y + 2, x + 5, y + 2, 1, false, gutter_color, 145);
        } else if (app.settings.show_line_numbers) {
            const number = std.fmt.bufPrint(&num_buf, "{d}", .{row.line + 1}) catch "";
            const x = b.x + gutter_w - m.gutter_padding * 0.5 - @as(f32, @floatFromInt(number.len)) * view.cell_w;
            platform.drawTextCode(x, ly, gutter_w, view.cell_h, number, 0, gutter_color, 255, false);
        }

        // Seek per visible row so one heavily matched logical line cannot stall paint.
        const first_match = doc.search.firstMatchEndingAfter(row.start);
        for (search_matches[first_match..], first_match..) |match, i| {
            if (match.start >= draw_end) break;
            const from = @max(match.start, row.start) - row.start;
            const to = @min(match.end, draw_end) - row.start;
            const from_col = visual_col.visualColAtByte(bytes, from, doc.tab_size);
            const to_col = visual_col.visualColAtByte(bytes, to, doc.tab_size);
            if (to_col <= from_col) continue;
            const x = code_x + @as(f32, @floatFromInt(from_col)) * view.cell_w - view.scroll_x;
            const w = @as(f32, @floatFromInt(to_col - from_col)) * view.cell_w;
            const color = if (doc.search.active_match == i) sp.search_active_bg else sp.search_match_bg;
            platform.drawRoundedRect(x, ly, w, view.cell_h, 3, 0, color, 230);
        }

        for (doc.cursors.items.items) |sel| {
            if (sel.isEmpty() or sel.end() <= row.start or sel.start() > row.end) continue;
            const from = @min(@max(sel.start(), row.start), draw_end) - row.start;
            const to = @min(sel.end(), draw_end) - row.start;
            const from_col = visual_col.visualColAtByte(bytes, from, doc.tab_size);
            const to_col = visual_col.visualColAtByte(bytes, to, doc.tab_size) + @intFromBool(row.last and sel.end() > row.end);
            if (to_col <= from_col) continue;
            const x = code_x + @as(f32, @floatFromInt(from_col)) * view.cell_w - view.scroll_x;
            const w = @as(f32, @floatFromInt(to_col - from_col)) * view.cell_w;
            platform.drawRect(x, ly, w, view.cell_h, sp.selection_bg, 255);
        }

        // Rows advance monotonically. Keep overlapping multiline spans and point markers.
        while (diags.len != 0 and diags[0].end < row.start) diags = diags[1..];
        intellisense_ui.drawLineDiagnostics(diags, row.start, row.end, row.last, bytes, doc.tab_size, b.x, code_x, view.scroll_x, ly, view.cell_w, view.cell_h, b.x + b.width, cp);

        if (bytes.len != 0) {
            const span = if (line_tokens) |tokens| if (draw_end <= tokens.end) tokens else null else null;
            const start = if (span) |tokens| row.start - tokens.start else 0;
            const end = start + bytes.len;
            const plain = [1]syntax.Token{.{ .start = 0, .len = @intCast(bytes.len), .kind = .plain }};
            const runs: []const syntax.Token = if (span != null) app.tokens_buf.items else &plain;
            var col: usize = 0;
            for (runs[firstToken(runs, start)..]) |tok| {
                if (tok.start >= end) break;
                const slice = bytes[@max(tok.start, start) - start .. @min(tok.start + tok.len, end) - start];
                const cols = visual_col.visualSpanWidth(slice, col, doc.tab_size);
                const x = code_x + @as(f32, @floatFromInt(col)) * view.cell_w - view.scroll_x;
                const w = @as(f32, @floatFromInt(cols)) * view.cell_w + 8;
                if (x + w >= code_x and x < b.x + b.width and std.mem.trim(u8, slice, " \t").len != 0) {
                    const expanded = visual_col.expandTabs(app.gpa, slice, col, doc.tab_size, &app.tab_expand_buf) catch slice;
                    platform.drawTextCode(x, ly, w, view.cell_h, expanded, 0, sp.colorForToken(tok.kind), 255, false);
                }
                col += cols;
            }
            max_vis_cols = @max(max_vis_cols, col);
        }

        if (focused and app.cursor_visible) {
            for (doc.cursors.items.items) |sel| {
                if (!row.containsCaret(sel.head)) continue;
                const col = visual_col.visualColAtByte(bytes, sel.head - row.start, doc.tab_size);
                const x = code_x + @as(f32, @floatFromInt(col)) * view.cell_w - view.scroll_x;
                platform.drawRoundedRect(x, ly + 1, 2, view.cell_h - 2, 1, 0, sp.cursor, 255);
            }
        }
    }

    if (view.rows.cache == null) {
        const vis_w = @as(f32, @floatFromInt(max_vis_cols)) * view.cell_w;
        doc.max_line_w = if (first_row == 0 and last_row == total_rows) vis_w else @max(doc.max_line_w, vis_w);
    }
    const v_t = scrollbar_mod.Target{ .editor_v = pane.id };
    const h_t = scrollbar_mod.Target{ .editor_h = pane.id };
    const v_hover = app.scrollbars.hoverFor(v_t);
    const h_hover = app.scrollbars.hoverFor(h_t);
    const vm = ui_layout.editorVMetricsForView(app, doc, view, v_hover);
    scrollbar_mod.render(vm, .vertical, cp, v_hover, app.scrollbars.isDragging(v_t), app.scrollbars.activity_t);
    // Wrapped text can still be wider than the pane when wrapping at the print width.
    const hm = ui_layout.editorHMetricsForView(app, doc, view, h_hover);
    scrollbar_mod.render(hm, .horizontal, cp, h_hover, app.scrollbars.isDragging(h_t), app.scrollbars.activity_t);
}

const TokenSpan = struct { start: usize, end: usize, bytes: []const u8 };

const PrintGuide = struct { x: f32, right: f32 };

fn printGuide(app: *const App, doc: *const Document, view: editor_view.EditorView, vp: pane_tree.Rect) ?PrintGuide {
    if (!app.settings.show_print_width_guide) return null;
    const width = doc.print_width orelse return null;
    const x = @round(view.code_x + @as(f32, @floatFromInt(width)) * view.cell_w - view.scroll_x);
    const right = vp.x + vp.width;
    if (x < view.code_x or x >= right) return null;
    return .{ .x = x, .right = right };
}

// Alpha blending keeps the guide readable over both the pane and active-line fills.
fn drawPrintGuide(g: PrintGuide, y: f32, h: f32, sp: theme.SyntaxPalette) void {
    platform.drawRect(g.x, y, g.right - g.x, h, sp.plain, 6);
    platform.drawRect(g.x, y, 1, h, sp.gutter_fg, 110);
}

fn tokenize(app: *App, doc: *Document, line: usize, tracks_state: bool, wrapped: bool) ?TokenSpan {
    if (tracks_state and doc.syntax_cache.dirty_from < line) return null;
    const range = doc.table.lineRange(line);
    const limit: usize = if (wrapped) 64 * 1024 else editor_view.max_row_bytes;
    const end = editor_view.boundedEnd(&doc.table, range.start, range.end, limit);
    defer if (tracks_state and doc.syntax_cache.dirty_from == line) doc.ensureSyntaxStateBefore(app.gpa, line + 1) catch {};
    const bytes = editor_view.readSpan(&doc.table, range.start, end, app.gpa, &app.line_buf) catch return null;
    const before = if (tracks_state) doc.syntax_cache.stateBeforeLine(line) else .normal;
    const after = syntax.tokenizeLine(app.gpa, doc.language, bytes, before, &app.tokens_buf) catch return null;
    if (tracks_state and doc.syntax_cache.dirty_from == line and end == range.end) {
        doc.syntax_cache.recordEndState(app.gpa, line, after) catch {};
    }
    return .{ .start = range.start, .end = end, .bytes = bytes };
}

fn firstToken(tokens: []const syntax.Token, start: usize) usize {
    var lo: usize = 0;
    var hi = tokens.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const token = tokens[mid];
        if (token.start + token.len <= start) lo = mid + 1 else hi = mid;
    }
    return lo;
}
