const std = @import("std");
const platform = @import("../../windows/platform.zig");
const theme = @import("../../workspace/theme.zig");
const motion = @import("../motion.zig");
const scrollbar_mod = @import("../scrollbar.zig");
const app_mod = @import("../state.zig");
const ui_layout = @import("../ui/layout.zig");

const App = app_mod.App;
const FileIcon = @import("../../workspace/file_tree.zig").FileIcon;

fn drawFileIcon(x: f32, y: f32, icon: FileIcon, cp: theme.ChromePalette, sp: theme.SyntaxPalette) void {
    // Devicon 2.18.0, subset embedded as a private DirectWrite font.
    const glyph: []const u8 = switch (icon) {
        .zig => "\u{ecc3}",
        .c => "\u{ee07}",
        .cpp => "\u{e99a}",
        .csharp => "\u{e9a0}",
        .rust => "\u{ebe6}",
        .go => "\u{ea3c}",
        .js => "\u{ea81}",
        .ts => "\u{ec63}",
        .python => "\u{eb9c}",
        .java => "\u{ea7f}",
        .kotlin => "\u{eab5}",
        .lua => "\u{ead3}",
        .json => "\u{ea94}",
        .toml => "\u{e9dc}",
        .markup => "\u{ea67}",
        .css => "\u{e9a1}",
        .svelte => "\u{ec30}",
        .markdown => "\u{eadb}",
        .shell => "\u{ed55}",
        .plain, .hlsl => "",
    };
    const color = switch (icon) {
        .zig, .rust, .js, .java, .svelte, .toml, .json => sp.number,
        .go, .ts, .css, .lua, .cpp, .markdown => sp.function,
        .python, .markup, .shell => sp.string,
        else => sp.keyword,
    };
    if (glyph.len != 0 and platform.c.sweep_draw_file_icon(x - 9, y - 10, glyph.ptr, glyph.len, color)) return;
    platform.drawRoundedRect(x - 4, y - 5, 8, 10, 1.5, 1, cp.text_muted, 175);
    platform.drawLine(x - 2, y - 1, x + 2, y - 1, 1, true, cp.text_muted, 175);
}

pub fn headerActionX(width: f32, action: u8) f32 {
    return ui_layout.sidebarHeaderActionX(width, action);
}

pub fn rowActionX(slide_x: f32, full_w: f32, kind: app_mod.SidebarActionKind) f32 {
    const right = slide_x + full_w - 26.0;
    return switch (kind) {
        .row_delete => right,
        .row_rename => right - 20.0,
        .row_new_file => right - 40.0,
        else => right,
    };
}

/// Content fades out before the panel finishes closing and fades in once there is room
/// to read it, so the clipped edge never shows half-cut labels at full strength.
pub fn contentOpacity(open_t: f32) f32 {
    return motion.easeOut((std.math.clamp(open_t, 0.0, 1.0) - 0.12) / 0.88);
}

pub fn render(app: *App, cp: theme.ChromePalette, sp: theme.SyntaxPalette) void {
    const sr = ui_layout.sidebarRect(app);
    if (sr.width <= 0.5) return;
    // The configured width, not metrics(): metrics() is already 0 while the close animation runs.
    const full_w = @max(app.settings.sidebar_width, 140.0);
    const slide_x = sr.width - full_w;

    const backdrop = platform.c.sweep_window_backdrop_mode();
    const has_backdrop = backdrop != platform.c.SWEEP_BACKDROP_OFF;
    const is_acrylic = backdrop == platform.c.SWEEP_BACKDROP_ACRYLIC;
    const full_h = sr.y + sr.height;
    if (is_acrylic) {
        // Continuous sidebar surface from top of window keeps titlebar and tree unified.
        const tint_a: u8 = if (cp.is_dark) 96 else 112;
        platform.drawRect(sr.x, 0, sr.width, full_h, cp.sidebar_bg, tint_a);
        const sep_col: u32 = if (cp.is_dark) 0xFFFFFF else 0x000000;
        platform.drawLine(sr.x + sr.width - 0.5, 0, sr.x + sr.width - 0.5, full_h, 1.0, false, sep_col, if (cp.is_dark) 26 else 20);
    } else if (has_backdrop) {
        const tint_a: u8 = if (cp.is_dark) 48 else 60;
        platform.drawRect(sr.x, 0, sr.width, full_h, cp.sidebar_bg, tint_a);
        const sep_col: u32 = if (cp.is_dark) 0xFFFFFF else 0x000000;
        platform.drawLine(sr.x + sr.width - 0.5, 0, sr.x + sr.width - 0.5, full_h, 1.0, false, sep_col, if (cp.is_dark) 20 else 16);
    } else {
        platform.drawRect(sr.x, 0, sr.width, full_h, cp.sidebar_bg, 255);
        platform.drawLine(sr.x + sr.width - 0.5, 0, sr.x + sr.width - 0.5, full_h, 1.0, false, cp.border, 150);
    }

    platform.pushClip(sr.x, sr.y, sr.width - 1, sr.height);
    defer platform.popClip();
    platform.c.sweep_set_draw_opacity(contentOpacity(sr.width / full_w));
    defer platform.c.sweep_set_draw_opacity(1.0);

    const header_h = app.settings.metrics().titlebar_height;

    if (app.tree.root_path == null) {
        const btn_x = slide_x + 14.0;
        const btn_y = sr.y + (header_h - 28.0) * 0.5;
        const btn_w = full_w - 28.0;
        const bg = if (app.hovered_sidebar_action == .open_folder) cp.active_tab_bg else cp.inactive_tab_hover_bg;
        platform.drawRoundedRect(btn_x, btn_y, btn_w, 28, 6, 0, bg, 220);
        platform.drawRoundedRect(btn_x, btn_y, btn_w, 28, 6, 1.0, cp.border, 160);
        platform.drawTextUi(btn_x + 12, btn_y + 5, btn_w - 24, 18, "Open Folder...", 1, cp.text_primary, 240);
        return;
    }

    const root_label = app_mod.baseName(app.tree.root_path.?);
    platform.drawTextUi(slide_x + 12, sr.y + (header_h - 18.0) * 0.5, full_w - 110, 18, root_label, 1, cp.text_muted, 235);

    const act_y = sr.y + (header_h - 20.0) * 0.5;
    for (app_mod.sidebar_header_actions, 0..) |kind, i| {
        const x = headerActionX(sr.width, @intCast(i));
        if (app.hovered_sidebar_action == kind) {
            const pressed = if (app.pressed_sidebar_btn) |hit| hit.kind == kind else false;
            platform.drawRoundedRect(x, act_y, 20, 20, 4, 0, cp.inactive_tab_hover_bg, if (pressed) 255 else 235);
        }
        const ic = if (app.hovered_sidebar_action == kind) cp.text_primary else cp.text_muted;
        const cx = x + 10.0;
        const cy = act_y + 10.0;
        if (kind == .header_new_file) {
            platform.drawLine(cx - 4, cy, cx + 4, cy, 1.2, true, ic, 230);
            platform.drawLine(cx, cy - 4, cx, cy + 4, 1.2, true, ic, 230);
        } else if (kind == .header_new_folder) {
            platform.drawRoundedRect(cx - 5.5, cy - 3.5, 11, 8, 1.5, 1.1, ic, 225);
            platform.drawLine(cx - 5.0, cy - 5.0, cx - 1.0, cy - 5.0, 1.2, true, ic, 225);
        } else if (kind == .header_refresh) {
            const points = [_][2]f32{ .{ 4.5, 0.5 }, .{ 3.2, 3.6 }, .{ 0, 4.8 }, .{ -3.4, 3.4 }, .{ -4.8, 0 }, .{ -3.4, -3.4 }, .{ 0, -4.8 }, .{ 3.4, -3.4 }, .{ 4.5, -1.7 } };
            for (points[0 .. points.len - 1], points[1..]) |a, b| {
                platform.drawLine(cx + a[0], cy + a[1], cx + b[0], cy + b[1], 1.2, true, ic, 230);
            }
            platform.drawLine(cx + 4.5, cy - 1.7, cx + 4.5, cy - 5.2, 1.2, true, ic, 230);
            platform.drawLine(cx + 4.5, cy - 1.7, cx + 1.0, cy - 1.7, 1.2, true, ic, 230);
        } else {
            platform.drawLine(cx - 3, cy - 3, cx + 3, cy + 3, 1.2, true, ic, 230);
            platform.drawLine(cx - 3, cy + 3, cx + 3, cy - 3, 1.2, true, ic, 230);
        }
    }

    if (app.workspace_index_initial and app.sidebar_inline_kind == .none) {
        platform.drawTextUi(slide_x + 12, sr.y + header_h + 5.0, full_w - 24, 18, "Indexing files…", 0, cp.text_muted, 235);
        return;
    }

    const show_tree_selection = app.sidebar_focused and app.sidebar_inline_kind == .none;
    const active_doc = if (show_tree_selection) null else app.activeEditorDoc();
    const active_path = if (active_doc) |d| d.path else null;

    const row_h: f32 = 24;
    const top_y = sr.y + header_h;
    const now_ms = platform.timeMs();
    const inserting = (app.sidebar_inline_kind == .new_file or app.sidebar_inline_kind == .new_folder);

    platform.pushClip(sr.x, top_y, @max(sr.width - 1.0, 0.0), @max(sr.height - header_h, 0.0));
    defer platform.popClip();

    if (inserting) {
        const ins_ry = top_y + @as(f32, @floatFromInt(app.sidebar_inline_insert_vis_idx)) * row_h - app.sidebar_scroll;
        if (ins_ry + row_h >= top_y and ins_ry <= sr.y + sr.height) {
            renderInlineBox(app, slide_x, full_w, ins_ry, app.sidebar_inline_depth, app.sidebar_inline_kind == .new_folder, cp, sp);
        }
    }

    const first_row: usize = @intFromFloat(@max(0, @floor(app.sidebar_scroll / row_h) - 1));
    const first_vis = @min(app.tree.visible_indices.items.len, if (inserting and first_row > app.sidebar_inline_insert_vis_idx) first_row - 1 else first_row);
    const scale = app.dpi / 96.0;
    for (app.tree.visible_indices.items[first_vis..], first_vis..) |node_idx, vis_i| {
        const shift_row: usize = if (inserting and vis_i >= app.sidebar_inline_insert_vis_idx) vis_i + 1 else vis_i;
        const ry = top_y + @as(f32, @floatFromInt(shift_row)) * row_h - app.sidebar_scroll;
        if (ry + row_h < top_y) continue;
        if (ry > sr.y + sr.height) break;

        const node = app.tree.nodes.items[node_idx];
        if (app.sidebar_inline_kind == .rename and app.sidebar_inline_target_node == node_idx) {
            renderInlineBox(app, slide_x, full_w, ry, node.depth, node.is_dir, cp, sp);
            continue;
        }

        const is_selected = if (show_tree_selection)
            app.sidebar_selection.contains(node_idx)
        else if (active_path) |path|
            std.ascii.eqlIgnoreCase(path, node.full_path)
        else
            false;
        const is_row_hover = app.hovered_sidebar_row == vis_i;

        if (is_selected) {
            if (has_backdrop) {
                const sel_veil: u32 = if (cp.is_dark) 0xFFFFFF else 0x000000;
                const sel_a: u8 = if (is_acrylic) (if (cp.is_dark) 28 else 20) else (if (cp.is_dark) 22 else 16);
                platform.drawRoundedRect(slide_x + 6, ry + 1, full_w - 12, row_h - 2, 5, 0, sel_veil, sel_a);
            } else {
                platform.drawRoundedRect(slide_x + 6, ry + 1, full_w - 12, row_h - 2, 5, 0, cp.active_tab_bg, 255);
            }
        } else if (is_row_hover) {
            const max_ha: f32 = if (is_acrylic)
                (if (cp.is_dark) 18.0 else 13.0)
            else if (has_backdrop)
                (if (cp.is_dark) 16.0 else 11.0)
            else
                205.0;
            const ha: u8 = @intFromFloat(@round(max_ha * app.sidebar_hover_alpha));
            if (ha > 2) {
                const hover_col = if (has_backdrop) (if (cp.is_dark) @as(u32, 0xFFFFFF) else 0x000000) else cp.inactive_tab_hover_bg;
                platform.drawRoundedRect(slide_x + 6, ry + 1, full_w - 12, row_h - 2, 5, 0, hover_col, ha);
            }
        }

        const indent = 12.0 + @as(f32, @floatFromInt(node.depth)) * 14.0;
        if (node.is_dir) {
            const cx = slide_x + indent + 4;
            const cy = ry + row_h * 0.5;
            var open_t: f32 = if (node.expanded) 1.0 else 0.0;
            if (app.last_toggled_dir_idx == node_idx and platform.c.sweep_animations_enabled()) {
                const el: f32 = @floatCast(@max(0.0, (now_ms - app.dir_expand_start_ms) / 140.0));
                if (el < 1.0) {
                    const e = motion.easeOut(el);
                    open_t = if (node.expanded) e else (1.0 - e);
                }
            }
            const ax = cx - 1.5 - 1.5 * open_t;
            const ay = cy - 3.0 + 1.5 * open_t;
            const bx = cx + 2.0 - 2.0 * open_t;
            const by = cy + 2.0 * open_t;
            const ccx = cx - 1.5 + 4.5 * open_t;
            const ccy = cy + 3.0 - 4.5 * open_t;
            platform.drawLine(ax, ay, bx, by, 1.2, true, cp.text_muted, 220);
            platform.drawLine(bx, by, ccx, ccy, 1.2, true, cp.text_muted, 220);
        } else {
            const icon_x = @round((slide_x + indent - 4) * scale) / scale + 9;
            drawFileIcon(icon_x, ry + row_h * 0.5, node.icon, cp, sp);
        }

        const label_x = slide_x + indent + 18;
        const label_right = if (is_row_hover) rowActionX(slide_x, full_w, if (node.is_dir) .row_new_file else .row_rename) - 4 else slide_x + full_w - 8;
        const label_col = if (is_selected) cp.text_primary else if (node.is_dir) cp.text_primary else cp.text_muted;
        if (label_right > label_x) platform.drawTextUi(label_x, ry + 3, label_right - label_x, row_h - 4, node.name, if (node.is_dir) 1 else 0, label_col, 255);

        if (is_row_hover) {
            const rx_del = rowActionX(slide_x, full_w, .row_delete);
            const rx_ren = rowActionX(slide_x, full_w, .row_rename);
            const rx_new = rowActionX(slide_x, full_w, .row_new_file);
            const ay = ry + 3.0;

            if (node.is_dir) {
                if (app.hovered_sidebar_action == .row_new_file) {
                    platform.drawRoundedRect(rx_new, ay, 18, 18, 4, 0, cp.active_tab_bg, 235);
                }
                const ic3 = if (app.hovered_sidebar_action == .row_new_file) cp.text_primary else cp.text_muted;
                platform.drawLine(rx_new + 5, ay + 9, rx_new + 13, ay + 9, 1.1, true, ic3, 225);
                platform.drawLine(rx_new + 9, ay + 5, rx_new + 9, ay + 13, 1.1, true, ic3, 225);
            }

            if (app.hovered_sidebar_action == .row_rename) {
                platform.drawRoundedRect(rx_ren, ay, 18, 18, 4, 0, cp.active_tab_bg, 235);
            }
            const ic4 = if (app.hovered_sidebar_action == .row_rename) cp.text_primary else cp.text_muted;
            platform.drawLine(rx_ren + 5, ay + 13, rx_ren + 12.5, ay + 5.5, 1.2, true, ic4, 225);
            platform.drawLine(rx_ren + 5, ay + 13, rx_ren + 8, ay + 13, 1.1, true, ic4, 200);

            if (app.hovered_sidebar_action == .row_delete) {
                platform.drawRoundedRect(rx_del, ay, 18, 18, 4, 0, cp.active_tab_bg, 235);
            }
            const ic5 = if (app.hovered_sidebar_action == .row_delete) cp.text_primary else cp.text_muted;
            platform.drawLine(rx_del + 5.5, ay + 5.5, rx_del + 12.5, ay + 12.5, 1.1, true, ic5, 225);
            platform.drawLine(rx_del + 12.5, ay + 5.5, rx_del + 5.5, ay + 12.5, 1.1, true, ic5, 225);
        }
    }

    const sb_hover = app.scrollbars.hoverFor(.sidebar_v);
    const sb_m = ui_layout.sidebarScrollMetrics(app, sb_hover);
    scrollbar_mod.render(sb_m, .vertical, cp, sb_hover, app.scrollbars.isDragging(.sidebar_v), app.scrollbars.activity_t);
}

fn renderInlineBox(
    app: *const App,
    slide_x: f32,
    full_w: f32,
    ry: f32,
    depth: u16,
    is_dir: bool,
    cp: theme.ChromePalette,
    sp: theme.SyntaxPalette,
) void {
    const row_h: f32 = 24;
    const indent = 12.0 + @as(f32, @floatFromInt(depth)) * 14.0;
    if (is_dir) {
        const cx = slide_x + indent + 4;
        const cy = ry + row_h * 0.5;
        platform.drawLine(cx - 1.5, cy - 3, cx + 2, cy, 1.2, true, cp.text_muted, 220);
        platform.drawLine(cx + 2, cy, cx - 1.5, cy + 3, 1.2, true, cp.text_muted, 220);
    }

    const box_x = slide_x + indent + 15.0;
    const box_y = ry + 1.0;
    const box_w = @max(full_w - indent - 22.0, 48.0);
    const box_h: f32 = 22.0;

    platform.drawRoundedRect(box_x, box_y, box_w, box_h, 4, 0, cp.pane_bg, 255);
    platform.drawRoundedRect(box_x, box_y, box_w, box_h, 4, 1.0, cp.text_muted, 195);

    platform.pushClip(box_x + 3.0, box_y + 1.0, @max(box_w - 6.0, 10.0), box_h - 2.0);
    defer platform.popClip();

    const txt = app.sidebar_inline_buf.items;
    const inner_x = box_x + 5.0;
    const inner_w = @max(box_w - 10.0, 8.0);
    const text_y = box_y + 2.5;

    const c_idx = @min(app.sidebar_inline_cursor, txt.len);
    const a_idx = @min(app.sidebar_inline_anchor, txt.len);
    const caret_w = if (c_idx > 0) platform.c.sweep_measure_text_ui(txt.ptr, c_idx, 0) else 0.0;
    const scroll_x: f32 = if (caret_w > inner_w - 3.0) caret_w - (inner_w - 3.0) else 0.0;

    if (txt.len > 0) {
        if (a_idx != c_idx) {
            const s_idx = @min(a_idx, c_idx);
            const e_idx = @max(a_idx, c_idx);
            const sx = if (s_idx > 0) platform.c.sweep_measure_text_ui(txt.ptr, s_idx, 0) else 0.0;
            const ex = if (e_idx > 0) platform.c.sweep_measure_text_ui(txt.ptr, e_idx, 0) else 0.0;
            if (ex > sx) {
                platform.drawRoundedRect(inner_x + sx - scroll_x, box_y + 3.0, ex - sx, box_h - 6.0, 2.5, 0, sp.selection_bg, 255);
            }
        }
        platform.drawTextUi(inner_x - scroll_x, text_y, @max(inner_w + scroll_x + 32.0, 200.0), box_h - 4.0, txt, 0, cp.text_primary, 255);
    } else {
        const ph = if (app.sidebar_inline_kind == .new_folder) "folder name" else "file.ext";
        platform.drawTextUi(inner_x, text_y, inner_w, box_h - 4.0, ph, 0, cp.text_muted, 150);
    }

    if (app.cursor_visible) {
        const cx = std.math.clamp(inner_x + caret_w - scroll_x, inner_x, box_x + box_w - 4.0);
        platform.drawRect(cx, box_y + 4.0, 1.5, box_h - 8.0, cp.text_primary, 240);
    }
}
