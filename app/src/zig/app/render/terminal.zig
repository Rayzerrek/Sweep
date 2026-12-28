const std = @import("std");
const platform = @import("../../windows/platform.zig");
const theme = @import("../../workspace/theme.zig");
const settings_mod = @import("../../workspace/settings.zig");
const pane_tree = @import("../../workspace/pane_tree.zig");
const scrollbar_mod = @import("../scrollbar.zig");
const ui_layout = @import("../ui/layout.zig");
const app_mod = @import("../state.zig");

const App = app_mod.App;
const PaneSlot = pane_tree.PaneSlot;
const Rect = pane_tree.Rect;
const TerminalButton = app_mod.TerminalButton;
const TerminalButtonHit = app_mod.TerminalButtonHit;

pub fn render(
    app: *App,
    pane: *const PaneSlot,
    focused: bool,
    cp: theme.ChromePalette,
    m: settings_mod.UiMetrics,
    pane_alpha: u8,
) void {
    const tid = pane.terminal_id orelse return;
    const term = app.findTerminal(tid) orelse return;
    const b = pane.bounds;
    const pane_rad: f32 = if (m.pane_gap > 1) 6 else 0;
    platform.drawRoundedRect(b.x, b.y, b.width, b.height, pane_rad, 0, cp.pane_bg, pane_alpha);

    platform.pushClip(b.x, b.y, b.width, b.height);
    defer platform.popClip();

    if (term.starting) {
        const width = b.width - app_mod.terminal_pad_x * 2;
        if (width > 0 and b.height >= 24) {
            platform.drawTextUi(b.x + app_mod.terminal_pad_x, b.y + app_mod.terminal_pad_y, width, 16, "Starting shell...", 4, cp.text_muted, 255);
        }
        renderFloatingPill(app, pane, focused, cp);
        return;
    }

    term.updateSnapshot(app.gpa) catch {
        renderFloatingPill(app, pane, focused, cp);
        return;
    };

    const appearance = ui_layout.currentAppearance(app);
    const sel_bg = appearance.terminal.selection_background;
    const gx = b.x + app_mod.terminal_pad_x;
    const gy = b.y + app_mod.terminal_pad_y;

    const cols: usize = term.grid.cols;
    if (cols > 0 and term.cells.items.len >= cols * term.grid.rows) {
        // Pre-reserve once per paint so ASCII run batching never checks capacity per cell.
        app.line_buf.ensureTotalCapacity(app.gpa, cols) catch return;
        for (0..term.grid.rows) |r| {
            const ry = gy + @as(f32, @floatFromInt(r)) * app.term_cell_h;
            const row_cells = term.cells.items[r * cols .. (r + 1) * cols];

            // Merge contiguous non-default cell backgrounds on each row.
            var bg_c: usize = 0;
            while (bg_c < row_cells.len) {
                const bg_col = row_cells[bg_c].bg;
                if (bg_col == term.default_bg) {
                    bg_c += 1;
                    continue;
                }
                var bg_end = bg_c + 1;
                while (bg_end < row_cells.len and row_cells[bg_end].bg == bg_col) : (bg_end += 1) {}
                const bx = gx + @as(f32, @floatFromInt(bg_c)) * app.term_cell_w;
                const bw = @as(f32, @floatFromInt(bg_end - bg_c)) * app.term_cell_w;
                platform.drawRect(bx, ry, bw, app.term_cell_h, bg_col, 255);
                bg_c = bg_end;
            }

            // Draw merged per-row selection highlight before text.
            if (r < term.row_selections.items.len) {
                const rsel = term.row_selections.items[r];
                if (rsel.active and rsel.start_x < cols) {
                    const sx: usize = rsel.start_x;
                    const ex: usize = @min(@as(usize, rsel.end_x), cols - 1);
                    if (ex >= sx) {
                        const sel_x = gx + @as(f32, @floatFromInt(sx)) * app.term_cell_w;
                        const sel_w = @as(f32, @floatFromInt(ex - sx + 1)) * app.term_cell_w;
                        platform.drawRect(sel_x, ry, sel_w, app.term_cell_h, sel_bg, 185);
                    }
                }
            }

            // Batch contiguous same-style ASCII runs while preserving exact grid placement for wide/Unicode cells.
            var c_idx: usize = 0;
            while (c_idx < row_cells.len) {
                const cell = &row_cells[c_idx];
                if (cell.wide == 2 or cell.text_len == 0) {
                    c_idx += 1;
                    continue;
                }
                const cx = gx + @as(f32, @floatFromInt(c_idx)) * app.term_cell_w;
                const style_flags: u32 = (@as(u32, @intFromBool(cell.bold))) | (@as(u32, @intFromBool(cell.italic)) << 1);
                const cell_txt = term.cellText(cell);
                if (cell.wide == 1 or cell_txt.len != 1 or cell_txt[0] >= 0x80) {
                    const w_cells: f32 = if (cell.wide == 1) 2.0 else 1.0;
                    platform.drawTextCode(cx, ry, app.term_cell_w * w_cells + 4.0, app.term_cell_h, cell_txt, style_flags, cell.fg, 255, true);
                    if (cell.underline or cell.hyperlink) {
                        platform.drawLine(cx, ry + app.term_cell_h - 2, cx + app.term_cell_w * w_cells, ry + app.term_cell_h - 2, 1.0, false, cell.fg, 220);
                    }
                    c_idx += 1;
                    continue;
                }

                app.line_buf.clearRetainingCapacity();
                var run_end = c_idx;
                while (run_end < row_cells.len) {
                    const rc = &row_cells[run_end];
                    if (rc.wide != 0 or !sameRunStyle(rc, cell)) break;
                    if (rc.text_len == 0) {
                        if (run_end + 1 < row_cells.len) {
                            const nxt = &row_cells[run_end + 1];
                            const nxt_txt = if (nxt.text_len > 0) term.cellText(nxt) else "";
                            if (nxt.wide == 0 and nxt_txt.len == 1 and nxt_txt[0] < 0x80 and sameRunStyle(nxt, cell)) {
                                app.line_buf.appendAssumeCapacity(' ');
                                run_end += 1;
                                continue;
                            }
                        }
                        break;
                    }
                    const rt = term.cellText(rc);
                    if (rt.len != 1 or rt[0] >= 0x80) break;
                    app.line_buf.appendAssumeCapacity(rt[0]);
                    run_end += 1;
                }
                const run_cols = run_end - c_idx;
                if (app.line_buf.items.len > 0) {
                    const run_w = app.term_cell_w * @as(f32, @floatFromInt(run_cols));
                    platform.drawTextCode(cx, ry, run_w + 6.0, app.term_cell_h, app.line_buf.items, style_flags, cell.fg, 255, true);
                    if (cell.underline or cell.hyperlink) {
                        platform.drawLine(cx, ry + app.term_cell_h - 2, cx + run_w, ry + app.term_cell_h - 2, 1.0, false, cell.fg, 220);
                    }
                }
                c_idx = @max(run_end, c_idx + 1);
            }
        }
    }

    if (app.terminal_link_hover) |hit| {
        if (hit.pane_id == pane.id and hit.terminal_id == tid and hit.viewport_revision == term.viewport_revision and cols > 0) {
            const range = hit.link.cells;
            for (range.start / cols..(range.end - 1) / cols + 1) |row| {
                const first = range.start -| (row * cols);
                const last = @min(cols, range.end - row * cols);
                const y = gy + @as(f32, @floatFromInt(row + 1)) * app.term_cell_h - 2;
                platform.drawLine(gx + @as(f32, @floatFromInt(first)) * app.term_cell_w, y, gx + @as(f32, @floatFromInt(last)) * app.term_cell_w, y, 1, false, cp.accent, 255);
            }
        }
    }

    if (!term.exited and term.cursor.visible and cols > 0 and term.cursor.row < term.grid.rows and term.cursor.col < cols) {
        const cx = gx + @as(f32, @floatFromInt(term.cursor.col)) * app.term_cell_w;
        const cy = gy + @as(f32, @floatFromInt(term.cursor.row)) * app.term_cell_h;
        const idx = @as(usize, term.cursor.row) * cols + term.cursor.col;
        const is_wide = idx < term.cells.items.len and term.cells.items[idx].wide == 1;
        const cw = app.term_cell_w * (if (is_wide) @as(f32, 2.0) else 1.0);
        const cur_col = appearance.terminal.cursor;
        const pane_active = focused and !app.sidebar_focused;
        if (pane_active) {
            const blink_ok = !app.settings.cursor_blink or !term.cursor.blinking or app.cursor_visible;
            if (blink_ok) {
                switch (term.cursor.style) {
                    1 => platform.drawRect(cx, cy, cw, app.term_cell_h, cur_col, 145),
                    2 => platform.drawRect(cx, cy + app.term_cell_h - 2.0, cw, 2.0, cur_col, 255),
                    3 => platform.drawRoundedRect(cx + 0.5, cy + 0.5, cw - 1.0, app.term_cell_h - 1.0, 1.0, 1.0, cur_col, 210),
                    else => platform.drawRect(cx, cy + 1.0, 2.0, app.term_cell_h - 2.0, cur_col, 255),
                }
            }
        } else {
            platform.drawRoundedRect(cx + 0.5, cy + 0.5, cw - 1.0, app.term_cell_h - 1.0, 1.0, 1.0, cur_col, 110);
        }
    }

    if (term.scrollbar.total > term.scrollbar.len) {
        const target = scrollbar_mod.Target{ .terminal_v = pane.id };
        const hover_t = app.scrollbars.hoverFor(target);
        const sb_metrics = ui_layout.terminalVMetrics(app, pane, term, hover_t);
        scrollbar_mod.render(sb_metrics, .vertical, cp, hover_t, app.scrollbars.isDragging(target), app.scrollbars.activity_t);
    }

    if (term.exited) {
        renderExitedPill(b, term.exit_code, cp);
    }
    renderFloatingPill(app, pane, focused, cp);
}

fn renderFloatingPill(app: *const App, pane: *const PaneSlot, focused: bool, cp: theme.ChromePalette) void {
    const pill = TerminalButton.pillBounds(pane.bounds) orelse return;
    const pane_hovered = app.terminal_hovered_pane == pane.id;
    const btn_hovered = if (app.terminal_hover) |h| h.pane_id == pane.id else false;
    const btn_pressed = if (app.terminal_press) |p| p.pane_id == pane.id else false;
    const elevated = pane_hovered or btn_hovered or btn_pressed or (focused and !app.sidebar_focused);

    const bg = theme.mix(cp.pane_bg, cp.text_primary, if (elevated) 0.075 else 0.04);
    const bg_alpha: u8 = if (pane_hovered or btn_hovered or btn_pressed) 242 else if (elevated) 205 else 145;
    const border_alpha: u8 = if (pane_hovered or btn_hovered or btn_pressed) 155 else if (elevated) 105 else 55;
    platform.drawRoundedRect(pill.x, pill.y, pill.width, pill.height, 6.0, 0, bg, bg_alpha);
    platform.drawRoundedRect(pill.x + 0.5, pill.y + 0.5, pill.width - 1.0, pill.height - 1.0, 5.5, 1.0, cp.border, border_alpha);

    inline for (.{ TerminalButton.profiles, TerminalButton.kill, TerminalButton.close }) |button| {
        if (button.bounds(pane.bounds)) |r| drawTerminalButton(app, pane.id, button, r, cp, elevated);
    }
}

fn renderExitedPill(bounds: Rect, exit_code: u32, cp: theme.ChromePalette) void {
    if (bounds.width < 180 or bounds.height < 64) return;
    var msg_buf: [64]u8 = undefined;
    const msg = if (exit_code == 0)
        "Exited \u{00B7} Enter to restart"
    else
        std.fmt.bufPrint(&msg_buf, "Exited ({d}) \u{00B7} Enter to restart", .{exit_code}) catch "Exited \u{00B7} Enter to restart";
    const text_w = platform.measureTextUi(msg, 4);
    const w = @min(bounds.width - 16.0, text_w + 18.0);
    const h: f32 = 22.0;
    const x = bounds.x + bounds.width - w - 8.0;
    const y = bounds.y + bounds.height - h - 8.0;
    const bg = theme.mix(cp.pane_bg, cp.text_primary, 0.07);
    platform.drawRoundedRect(x, y, w, h, 5.0, 0, bg, 235);
    platform.drawRoundedRect(x + 0.5, y + 0.5, w - 1.0, h - 1.0, 4.5, 1.0, cp.border, 150);
    platform.drawTextUi(x + 9.0, y + 3.0, w - 18.0, 16.0, msg, 4, cp.text_muted, 245);
}

inline fn sameRunStyle(a: anytype, b: anytype) bool {
    return a.fg == b.fg and a.bold == b.bold and a.italic == b.italic and
        a.underline == b.underline and a.hyperlink == b.hyperlink;
}

fn drawTerminalButton(app: *const App, pane_id: u32, button: TerminalButton, r: Rect, cp: theme.ChromePalette, elevated: bool) void {
    const hit = TerminalButtonHit{ .pane_id = pane_id, .button = button };
    const hovered = std.meta.eql(app.terminal_hover, @as(?TerminalButtonHit, hit));
    const pressed = std.meta.eql(app.terminal_press, @as(?TerminalButtonHit, hit));
    if (hovered) {
        platform.drawRoundedRect(r.x, r.y, r.width, r.height, 4.0, 0, cp.text_primary, if (pressed) 46 else 26);
    }
    const cx = r.x + r.width * 0.5;
    const cy = r.y + r.height * 0.5;
    const color = if (hovered) cp.text_primary else cp.text_muted;
    const alpha: u8 = if (hovered or pressed) 255 else if (elevated) 220 else 160;
    switch (button) {
        .profiles => {
            platform.drawLine(cx - 3, cy - 1.5, cx, cy + 1.5, 1.2, true, color, alpha);
            platform.drawLine(cx, cy + 1.5, cx + 3, cy - 1.5, 1.2, true, color, alpha);
        },
        .kill => {
            platform.drawLine(cx - 4.0, cy - 2.5, cx + 4.0, cy - 2.5, 1.1, true, color, alpha);
            platform.drawRoundedRect(cx - 3.0, cy - 1.5, 6.0, 6.0, 1.2, 1.1, color, alpha);
            platform.drawLine(cx - 1.2, cy - 4.0, cx + 1.2, cy - 4.0, 1.1, true, color, alpha);
        },
        .close => {
            platform.drawLine(cx - 3, cy - 3, cx + 3, cy + 3, 1.2, true, color, alpha);
            platform.drawLine(cx - 3, cy + 3, cx + 3, cy - 3, 1.2, true, color, alpha);
        },
    }
}
