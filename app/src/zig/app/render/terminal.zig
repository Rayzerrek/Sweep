const std = @import("std");
const platform = @import("../../windows/platform.zig");
const theme = @import("../../workspace/theme.zig");
const settings_mod = @import("../../workspace/settings.zig");
const pane_tree = @import("../../workspace/pane_tree.zig");
const app_mod = @import("../application.zig");

const App = app_mod.App;
const PaneSlot = pane_tree.PaneSlot;
const Rect = pane_tree.Rect;
const TerminalButton = app_mod.TerminalButton;
const TerminalButtonHit = app_mod.TerminalButtonHit;

pub fn render(
    app: *App,
    pane: *const PaneSlot,
    focused: bool,
    _: bool,
    cp: theme.ChromePalette,
    m: settings_mod.UiMetrics,
) void {
    const tid = pane.terminal_id orelse return;
    const term = app.findTerminal(tid) orelse return;
    const b = pane.bounds;
    const pane_rad: f32 = if (m.pane_gap > 1) 6 else 0;
    platform.drawRoundedRect(b.x, b.y, b.width, b.height, pane_rad, 0, cp.pane_bg, 255);

    const header_h = @min(app_mod.terminal_header_h, b.height);
    platform.pushClip(b.x, b.y, b.width, header_h);
    platform.drawRoundedRect(b.x, b.y, b.width, header_h + pane_rad, pane_rad, 0, cp.pane_header_bg, 255);
    const label_w = b.width - 74;
    if (label_w > 0) {
        platform.drawTextUi(b.x + app_mod.terminal_pad_x, b.y + (header_h - 18) * 0.5, label_w, 18, term.profile.label(), 4, if (focused) cp.text_primary else cp.text_muted, 255);
    }
    inline for (.{ TerminalButton.profiles, TerminalButton.kill, TerminalButton.close }) |button| {
        if (button.bounds(b)) |r| drawTerminalButton(app, pane.id, button, r, cp);
    }
    platform.popClip();
    platform.drawLine(b.x, b.y + header_h - 0.5, b.x + b.width, b.y + header_h - 0.5, 1.0, false, cp.border, 120);

    if (term.starting) {
        const width = b.width - app_mod.terminal_pad_x * 2;
        if (width > 0 and b.height >= header_h + 18) {
            platform.drawTextUi(b.x + app_mod.terminal_pad_x, b.y + header_h + app_mod.terminal_pad_y, width, 16, "Starting shell...", 4, cp.text_muted, 255);
        }
        return;
    }

    term.updateSnapshot(app.gpa) catch return;

    const gx = b.x + app_mod.terminal_pad_x;
    const gy = b.y + header_h + app_mod.terminal_pad_y;
    platform.pushClip(b.x, b.y + header_h, b.width, @max(b.height - header_h, 0));
    defer platform.popClip();

    const cols: usize = term.grid.cols;
    if (term.cells.items.len >= cols * term.grid.rows) {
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
                    if (rc.wide != 0 or rc.fg != cell.fg or rc.bold != cell.bold or rc.italic != cell.italic or
                        rc.underline != cell.underline or rc.hyperlink != cell.hyperlink) break;
                    if (rc.text_len == 0) {
                        if (run_end + 1 < row_cells.len) {
                            const nxt = &row_cells[run_end + 1];
                            const nxt_txt = if (nxt.text_len > 0) term.cellText(nxt) else "";
                            if (nxt.wide == 0 and nxt_txt.len == 1 and nxt_txt[0] < 0x80 and
                                nxt.hyperlink == cell.hyperlink and
                                nxt.fg == cell.fg and nxt.bold == cell.bold and nxt.italic == cell.italic and nxt.underline == cell.underline)
                            {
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
        if (hit.pane_id == pane.id and hit.terminal_id == tid and hit.viewport_revision == term.viewport_revision) {
            const range = hit.link.cells;
            for (range.start / cols..(range.end - 1) / cols + 1) |row| {
                const first = range.start -| (row * cols);
                const last = @min(cols, range.end - row * cols);
                const y = gy + @as(f32, @floatFromInt(row + 1)) * app.term_cell_h - 2;
                platform.drawLine(gx + @as(f32, @floatFromInt(first)) * app.term_cell_w, y, gx + @as(f32, @floatFromInt(last)) * app.term_cell_w, y, 1, false, cp.accent, 255);
            }
        }
    }

    if (focused and term.cursor.visible and app.cursor_visible) {
        const cx = gx + @as(f32, @floatFromInt(term.cursor.col)) * app.term_cell_w;
        const cy = gy + @as(f32, @floatFromInt(term.cursor.row)) * app.term_cell_h;
        if (term.cursor.style == 1) {
            platform.drawRect(cx, cy, app.term_cell_w, app.term_cell_h, cp.accent, 140);
        } else {
            platform.drawRect(cx, cy + 1, 2.0, app.term_cell_h - 2, cp.accent, 255);
        }
    }
}

fn drawTerminalButton(app: *const App, pane_id: u32, button: TerminalButton, r: Rect, cp: theme.ChromePalette) void {
    const hit = TerminalButtonHit{ .pane_id = pane_id, .button = button };
    const hovered = std.meta.eql(app.terminal_hover, @as(?TerminalButtonHit, hit));
    const pressed = std.meta.eql(app.terminal_press, @as(?TerminalButtonHit, hit));
    if (hovered) {
        platform.drawRoundedRect(r.x, r.y, r.width, r.height, 3, 0, cp.text_primary, if (pressed) 43 else 24);
    }
    const cx = r.x + r.width * 0.5;
    const cy = r.y + r.height * 0.5;
    const color = if (hovered) cp.text_primary else cp.text_muted;
    switch (button) {
        .profiles => {
            platform.drawLine(cx - 3, cy - 1.5, cx, cy + 1.5, 1.2, true, color, 255);
            platform.drawLine(cx, cy + 1.5, cx + 3, cy - 1.5, 1.2, true, color, 255);
        },
        .kill => {
            platform.drawLine(cx - 4.0, cy - 2.5, cx + 4.0, cy - 2.5, 1.1, true, color, 255);
            platform.drawRoundedRect(cx - 3.0, cy - 1.5, 6.0, 6.0, 1.2, 1.1, color, 255);
            platform.drawLine(cx - 1.2, cy - 4.0, cx + 1.2, cy - 4.0, 1.1, true, color, 255);
        },
        .close => {
            platform.drawLine(cx - 3, cy - 3, cx + 3, cy + 3, 1.2, true, color, 255);
            platform.drawLine(cx - 3, cy + 3, cx + 3, cy - 3, 1.2, true, color, 255);
        },
    }
}
