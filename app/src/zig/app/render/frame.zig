const std = @import("std");
const platform = @import("../../windows/platform.zig");
const theme = @import("../../workspace/theme.zig");
const settings_mod = @import("../../workspace/settings.zig");
const pane_tree = @import("../../workspace/pane_tree.zig");
const intellisense_ui = @import("../intellisense_ui.zig");
const app_mod = @import("../state.zig");
const tab_bar_mod = @import("../tab_bar.zig");
const lifecycle_terminal = @import("../lifecycle/terminal.zig");
const ui_layout = @import("../ui/layout.zig");
const ui_lsp = @import("../ui/lsp_bridge.zig");
const render_sidebar = @import("sidebar.zig");
const render_editor = @import("editor.zig");
const render_terminal = @import("terminal.zig");

const App = app_mod.App;
const Rect = pane_tree.Rect;
const SidebarActionKind = app_mod.SidebarActionKind;
const Seam = struct { left: f32, right: f32 };

pub fn paneBgAlpha(cp: theme.ChromePalette, backdrop_mode: u32) u8 {
    return if (backdrop_mode == platform.c.SWEEP_BACKDROP_ACRYLIC)
        (if (cp.is_dark) 216 else 226)
    else
        255;
}

pub fn render(app: *App) void {
    const appearance = ui_layout.currentAppearance(app);
    const cp = ui_layout.currentChromePalette(app);
    const sp = appearance.syntax;
    const m = app.settings.metrics();
    const backdrop_mode = platform.c.sweep_window_backdrop_mode();
    const pane_alpha = paneBgAlpha(cp, backdrop_mode);
    const sb_w = ui_layout.effectiveSidebarWidth(app);

    if (app.panes.focused_pane_id != app.pane_focus_last_id) {
        app.pane_focus_last_id = app.panes.focused_pane_id;
        lifecycle_terminal.syncTerminalFocus(app);
        if (platform.c.sweep_animations_enabled()) {
            app.pane_focus_t = 0.0;
            platform.c.sweep_window_request_animation_frame();
        } else {
            app.pane_focus_t = 1.0;
        }
    }

    const multi = ui_layout.multiplePanesVisible(app);
    const show_editor_header = ui_layout.multipleEditorPanesVisible(app);
    const window_active = platform.c.sweep_window_is_active();

    // Layout tabs before painting panes so the connected pane knows the active tab's seam.
    ui_layout.updateTabLayout(app);
    const active_span = app.tab_bar.activeSpan();
    const connected_pane: ?Rect = if (!show_editor_header) blk: {
        const leaf = app.panes.focusedLeaf() orelse break :blk null;
        if (leaf.kind == .editor and leaf.bounds.y <= m.titlebar_height + 1.0) break :blk leaf.bounds;
        break :blk null;
    } else null;
    const title_seam: ?Seam = if (connected_pane) |p| blk: {
        const s = active_span orelse break :blk null;
        if (s.left < p.x - 0.5 or s.right > p.x + p.width + 0.5) break :blk null;
        const flush_tl = s.left <= p.x + 1.5;
        break :blk .{
            .left = if (flush_tl) p.x else @max(p.x, s.left - tab_bar_mod.fillet_radius),
            .right = @min(p.x + p.width, s.right + tab_bar_mod.fillet_radius),
        };
    } else null;

    renderTitlebarBg(app, cp, m, backdrop_mode, title_seam);

    if (sb_w > 0.5) {
        render_sidebar.render(app, cp, sp);
    }

    app.render_leaves.clearRetainingCapacity();
    app.panes.collectLeaves(app.gpa, &app.render_leaves) catch return;

    var focused_vp: ?Rect = null;
    for (app.render_leaves.items) |leaf| {
        if (app.panes.zoomed_pane_id) |zid| {
            if (leaf.id != zid) continue;
        }
        const focused = leaf.id == app.panes.focused_pane_id;
        const is_connected = if (connected_pane) |p|
            (leaf.kind == .editor and leaf.bounds.x == p.x and leaf.bounds.y == p.y and leaf.bounds.width == p.width and leaf.bounds.height == p.height)
        else
            false;
        const flush_top_left = is_connected and if (active_span) |s|
            (s.left <= leaf.bounds.x + 1.5 and s.right <= leaf.bounds.x + leaf.bounds.width + 0.5)
        else
            false;
        if (focused) ui_lsp.observeLspFocus(app, leaf.active_doc_id, leaf.kind == .editor);
        if (leaf.kind == .editor) {
            if (focused) {
                app.session_editor_focus = leaf.id;
                focused_vp = ui_layout.editorViewportRect(app, leaf);
            }
            render_editor.render(app, leaf, focused, show_editor_header, cp, sp, m, pane_alpha, flush_top_left);
        } else {
            render_terminal.render(app, leaf, focused, cp, m, pane_alpha);
        }
        const pane_rad: f32 = if (m.pane_gap > 1) 6 else 0;
        if (multi and !focused and app.settings.inactive_pane_dim) {
            const dim_alpha: u8 = if (cp.is_dark) 44 else 28;
            platform.drawRoundedRect(leaf.bounds.x, leaf.bounds.y, leaf.bounds.width, leaf.bounds.height, pane_rad, 0, cp.pane_bg, dim_alpha);
        }
        const active_border = focused and !app.sidebar_focused;
        if (is_connected and title_seam != null) {
            const seam = title_seam.?;
            const border_col: u32 = if (backdrop_mode == platform.c.SWEEP_BACKDROP_ACRYLIC)
                (if (cp.is_dark) 0xFFFFFF else 0x000000)
            else
                cp.border;
            const border_alpha: u8 = if (backdrop_mode == platform.c.SWEEP_BACKDROP_ACRYLIC)
                (if (window_active) (if (cp.is_dark) 36 else 28) else 18)
            else if (window_active)
                115
            else
                75;
            drawConnectedPaneBorder(leaf.bounds, pane_rad, flush_top_left, seam.left, seam.right, border_col, border_alpha);
        } else if (backdrop_mode == platform.c.SWEEP_BACKDROP_ACRYLIC) {
            const border_col: u32 = if (cp.is_dark) 0xFFFFFF else 0x000000;
            const border_alpha: u8 = if (active_border)
                (if (cp.is_dark) 46 else 36)
            else
                (if (cp.is_dark) 26 else 20);
            platform.drawRoundedRect(leaf.bounds.x + 0.5, leaf.bounds.y + 0.5, leaf.bounds.width - 1, leaf.bounds.height - 1, pane_rad, 1.0, border_col, border_alpha);
        } else {
            const border_alpha: u8 = if (multi and active_border)
                @intFromFloat(@round(75.0 + 85.0 * app.pane_focus_t))
            else
                75;
            platform.drawRoundedRect(leaf.bounds.x + 0.5, leaf.bounds.y + 0.5, leaf.bounds.width - 1, leaf.bounds.height - 1, pane_rad, 1.0, cp.border, border_alpha);
        }
    }

    // Draw the tab bar after panes so its concave fillets meet the gapped top border tangentially.
    app.tab_bar.render(app.docs.items, cp, backdrop_mode, window_active, pane_alpha, connected_pane);
    platform.c.sweep_window_set_caption_drag_region(ui_layout.sidebarCaptionDragEndX(app), app.tab_bar.captionStart(), 138.0, m.titlebar_height);

    renderIntelliSenseOverlays(app, focused_vp, cp, sp);

    // Paint tooltips and popup last, above the workspace.
    renderPointerTooltip(app, cp);
    app.context_menu.render(cp, platform.timeMs(), platform.c.sweep_animations_enabled());
}

fn drawConnectedPaneBorder(b: Rect, pane_rad: f32, flush_top_left: bool, seam_left: f32, seam_right: f32, col: u32, alpha: u8) void {
    const top_h = @max(pane_rad, 1.0);
    // Body border below the top seam, aligned to the 0.5px pixel centerline.
    platform.pushClip(b.x, b.y + top_h, b.width, @max(b.height - top_h, 0));
    platform.drawRoundedRect(b.x + 0.5, b.y + 0.5, b.width - 1, b.height - 1, pane_rad, 1.0, col, alpha);
    platform.popClip();

    if (flush_top_left) {
        // Run the left edge straight up into the first tab's left border.
        platform.drawLine(b.x + 0.5, b.y, b.x + 0.5, b.y + top_h, 1.0, false, col, alpha);
    } else if (seam_left > b.x + 0.5) {
        platform.pushClip(b.x, b.y, seam_left - b.x, top_h);
        platform.drawRoundedRect(b.x + 0.5, b.y + 0.5, b.width - 1, b.height - 1, pane_rad, 1.0, col, alpha);
        platform.popClip();
    }

    if (seam_right < b.x + b.width - 0.5) {
        platform.pushClip(seam_right, b.y, b.x + b.width - seam_right, top_h);
        platform.drawRoundedRect(b.x + 0.5, b.y + 0.5, b.width - 1, b.height - 1, pane_rad, 1.0, col, alpha);
        platform.popClip();
    }
}

fn renderTitlebarBg(app: *const App, cp: theme.ChromePalette, m: settings_mod.UiMetrics, backdrop_mode: u32, seam: ?Seam) void {
    // Keep Acrylic titlebar untinted so the active tab and pane share the exact same backdrop color.
    if (backdrop_mode == platform.c.SWEEP_BACKDROP_OFF) {
        platform.drawRect(0, 0, app.client_w, m.titlebar_height, cp.titlebar_bg, 255);
        if (seam) |s| {
            if (s.left > 0) platform.drawLine(0, m.titlebar_height - 0.5, s.left, m.titlebar_height - 0.5, 1.0, false, cp.border, 130);
            if (s.right < app.client_w) platform.drawLine(s.right, m.titlebar_height - 0.5, app.client_w, m.titlebar_height - 0.5, 1.0, false, cp.border, 130);
        } else {
            platform.drawLine(0, m.titlebar_height - 0.5, app.client_w, m.titlebar_height - 0.5, 1.0, false, cp.border, 130);
        }
    }
}

fn renderIntelliSenseOverlays(
    app: *App,
    focused_vp: ?Rect,
    cp: theme.ChromePalette,
    sp: theme.SyntaxPalette,
) void {
    app.completion_popup = null;
    const cdoc = ui_lsp.completionEditor(app) orelse {
        app.completion_was_open = false;
        app.hover_bounds = null;
        return;
    };
    const vp = focused_vp orelse return;
    const view = ui_layout.editorView(app, cdoc, vp);
    app.completion_popup = intellisense_ui.layoutCompletion(
        &app.lsp,
        cdoc,
        view,
        &app.completion_first,
        &app.line_buf,
        app.gpa,
    );
    if (app.completion_popup) |popup| {
        if (!app.completion_was_open) {
            app.completion_was_open = true;
            app.completion_opened_ms = platform.timeMs();
            if (platform.c.sweep_animations_enabled()) platform.c.sweep_window_request_animation_frame();
        }
        intellisense_ui.drawCompletion(
            &app.lsp,
            cdoc,
            popup,
            app.completion_hover,
            app.completion_pressed,
            app.completion_opened_ms,
            cp,
            sp,
        );
    } else {
        app.completion_was_open = false;
    }

    if (app.lsp.signatureFor(cdoc)) |sh| {
        intellisense_ui.drawSignatureHelp(
            sh,
            cdoc,
            view,
            app.completion_popup,
            &app.line_buf,
            app.gpa,
            cp,
        );
    }

    app.hover_bounds = null;
    if (app.completion_popup == null and !app.context_menu.is_open) {
        const hv_opt = app.lsp.hoverFor(cdoc);
        const diags = app.lsp.diagnosticsFor(cdoc);
        if (hv_opt != null or app.hover_active_offset != null) {
            app.hover_bounds = intellisense_ui.drawHoverPopover(
                hv_opt,
                diags,
                app.hover_active_offset,
                view,
                &app.line_buf,
                app.gpa,
                cp,
            );
        }
    }
}

fn renderPointerTooltip(app: *const App, cp: theme.ChromePalette) void {
    if (app.context_menu.is_open or app.active_dialog != .none) return;
    if (app.terminal_link_hover) |hit| {
        const term = app.findTerminal(hit.terminal_id) orelse return;
        if (app.terminal_link_press != null or hit.viewport_revision != term.viewport_revision) return;
        if (app.panes.zoomed_pane_id) |zoomed| {
            if (zoomed != hit.pane_id) return;
        }
        const pane = app.panes.findLeaf(hit.pane_id) orelse return;
        const col = hit.link.cells.start % term.snapshot_cols;
        const row = hit.link.cells.start / term.snapshot_cols;
        drawPointerTooltip(app, .{
            .x = pane.bounds.x + app_mod.terminal_pad_x + @as(f32, @floatFromInt(col)) * app.term_cell_w,
            .y = pane.bounds.y + app_mod.terminal_pad_y + @as(f32, @floatFromInt(row)) * app.term_cell_h,
            .width = app.term_cell_w,
            .height = app.term_cell_h,
        }, app.terminal_link_uri[0..hit.link.uri_len], "", cp, 520);
    } else if (app.terminal_hover) |hit| {
        if (app.terminal_press != null) return;
        const pane = app.panes.findLeaf(hit.pane_id) orelse return;
        if (pane.kind != .terminal) return;
        const btn = hit.button.bounds(pane.bounds) orelse return;
        const info = hit.button.tooltip();
        drawPointerTooltip(app, btn, info.label, info.shortcut, cp, 520);
    } else if (app.hovered_sidebar_action) |kind| {
        if (app.pressed_sidebar_btn != null) return;
        const label = switch (kind) {
            .header_refresh => "Refresh File Tree",
            .header_close_folder => "Close Folder",
            else => return,
        };
        const sidebar = ui_layout.sidebarRect(app);
        const i = std.mem.indexOfScalar(SidebarActionKind, &app_mod.sidebar_header_actions, kind).?;
        const act_y = sidebar.y + (app.settings.metrics().titlebar_height - 20.0) * 0.5;
        drawPointerTooltip(app, .{ .x = render_sidebar.headerActionX(sidebar.width, @intCast(i)), .y = act_y, .width = 20, .height = 20 }, label, "", cp, 520);
    } else if (app.tab_bar.hovered == .new_tab and app.tab_bar.pressed == .none) {
        drawPointerTooltip(app, .{ .x = app.tab_bar.newTabX(), .y = app.tab_bar.height * 0.5 - 13, .width = 28, .height = 26 }, "New Tab", "Ctrl+N", cp, 520);
    } else if (platform.c.sweep_window_is_active()) {
        if (app.tab_bar.pathTooltip(app.docs.items)) |tip| {
            drawPointerTooltip(app, .{ .x = tip.x, .y = 0, .width = app.tab_bar.width, .height = app.tab_bar.height }, tip.path, "", cp, app.client_w);
        }
    }
}

fn drawPointerTooltip(app: *const App, btn: Rect, label: []const u8, shortcut: []const u8, cp: theme.ChromePalette, width_limit: f32) void {
    const sc_w: f32 = if (shortcut.len > 0) platform.measureTextUi(shortcut, 4) + 10.0 else 0.0;
    const gap: f32 = if (sc_w > 0) 8.0 else 0.0;
    const max_label_w = @max(0, @min(width_limit, app.client_w - 24 - sc_w - gap));
    const label_w = @min(max_label_w, platform.measureTextUi(label, 4));
    const w = label_w + gap + sc_w + 16.0;
    const h: f32 = 24.0;
    const m = app.settings.metrics();
    const x = std.math.clamp(btn.x + btn.width * 0.5 - w * 0.5, 4.0, @max(4.0, app.client_w - w - 4.0));
    const above_y = btn.y - h - 5.0;
    const y = if (above_y >= m.titlebar_height + 2.0) above_y else btn.y + btn.height + 5.0;

    const bg = theme.mix(cp.pane_bg, cp.text_primary, 0.05);
    const border = theme.mix(bg, cp.text_primary, 0.18);
    platform.drawRoundedRect(x - 2.0, y - 1.0, w + 4.0, h + 4.0, 7.0, 0, 0x000000, 38);
    platform.drawRoundedRect(x, y, w, h, 5.0, 0, bg, 255);
    platform.drawRoundedRect(x + 0.5, y + 0.5, w - 1.0, h - 1.0, 4.5, 1.0, border, 255);

    platform.drawTextUi(x + 8.0, y + 4.0, label_w + 2.0, 16.0, label, 4, cp.text_primary, 245);
    if (sc_w > 0) {
        const sx = x + 8.0 + label_w + gap;
        platform.drawRoundedRect(sx, y + 4.0, sc_w, 16.0, 3.5, 0, theme.mix(bg, cp.text_primary, 0.10), 255);
        platform.drawTextUi(sx + 5.0, y + 4.0, sc_w - 8.0, 16.0, shortcut, 4, cp.text_muted, 240);
    }
}
