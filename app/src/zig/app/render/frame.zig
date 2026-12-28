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
const Seam = struct { left: f32, right: f32 };
const TabPaneSeam = struct {
    pane_id: u32,
    flush_left: bool,
    seam: Seam,
    tab_seam: tab_bar_mod.PaneSeam,
};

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
    const tab_pane_seam: ?TabPaneSeam = if (!show_editor_header) blk: {
        const leaf = app.panes.focusedLeaf() orelse break :blk null;
        if (leaf.kind != .editor or leaf.bounds.y > m.titlebar_height + 1.0) break :blk null;
        const s = active_span orelse break :blk null;
        const p = leaf.bounds;
        if (s.left < p.x - 0.5 or s.right > p.x + p.width + 0.5) break :blk null;
        const flush_left = s.left <= p.x + 1.5;
        const has_left_fillet = !flush_left and (s.left - tab_bar_mod.fillet_radius >= p.x - 0.5);
        const has_right_fillet = s.right + tab_bar_mod.fillet_radius <= p.x + p.width + 0.5;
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
        break :blk .{
            .pane_id = leaf.id,
            .flush_left = flush_left,
            .seam = .{
                .left = if (has_left_fillet) s.left - tab_bar_mod.fillet_radius else s.left,
                .right = if (has_right_fillet) s.right + tab_bar_mod.fillet_radius else s.right,
            },
            .tab_seam = .{
                .has_left_fillet = has_left_fillet,
                .has_right_fillet = has_right_fillet,
                .border_col = border_col,
                .border_alpha = border_alpha,
            },
        };
    } else null;

    renderTitlebarBg(app, cp, m, backdrop_mode, if (tab_pane_seam) |s| s.seam else null);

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
        const connected_seam: ?TabPaneSeam = if (tab_pane_seam) |s|
            (if (leaf.id == s.pane_id) s else null)
        else
            null;
        const flush_top_left = if (connected_seam) |s| s.flush_left else false;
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
        if (connected_seam) |cs| {
            drawConnectedPaneBorder(leaf.bounds, pane_rad, cs.flush_left, cs.seam.left, cs.seam.right, cs.tab_seam.border_col, cs.tab_seam.border_alpha);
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
    app.tab_bar.render(app.docs.items, cp, backdrop_mode, window_active, pane_alpha, if (tab_pane_seam) |s| s.tab_seam else null);
    platform.c.sweep_window_set_caption_drag_region(ui_layout.sidebarCaptionDragEndX(app), app.tab_bar.captionStart(), 138.0, m.titlebar_height);

    renderIntelliSenseOverlays(app, focused_vp, cp, sp);

    // Paint tooltips and popup last, above the workspace.
    if (!app.context_menu.is_open and app.active_dialog == .none) {
        app.tooltip.render(app.client_w, app.client_h, m.titlebar_height, cp);
    }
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
