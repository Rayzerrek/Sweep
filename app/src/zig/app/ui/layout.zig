const std = @import("std");
const platform = @import("../../windows/platform.zig");
const doc_mod = @import("../../editor/document.zig");
const wrap = @import("../../editor/wrap.zig");
const editor_view = @import("../editor_view.zig");
const theme = @import("../../workspace/theme.zig");
const pane_tree = @import("../../workspace/pane_tree.zig");
const term_sess = @import("../../terminal/terminal_session.zig");
const scrollbar_mod = @import("../scrollbar.zig");
const tooltip_mod = @import("../tooltip.zig");
const motion = @import("../motion.zig");
const app_mod = @import("../state.zig");
const lifecycle_startup = @import("../lifecycle/startup.zig");
const lifecycle_workspace = @import("../lifecycle/workspace.zig");
const ui_lsp = @import("lsp_bridge.zig");
const render_sidebar = @import("../render/sidebar.zig");

const App = app_mod.App;
const Document = doc_mod.Document;
const PaneSlot = pane_tree.PaneSlot;
const Rect = pane_tree.Rect;

pub const ScrollInfo = struct {
    m: scrollbar_mod.Metrics,
    o: scrollbar_mod.Orientation,
};

pub const ScrollMode = enum { absolute, page, wheel, hold };

pub const ScrollbarHit = struct {
    target: scrollbar_mod.Target,
    info: ScrollInfo,
    hit: scrollbar_mod.HitResult,
};

pub fn onSystemThemeChanged(ctx: ?*anyopaque) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    const prev_dark = app.system_is_dark;
    refreshSystemAppearance(app);
    if (app.system_is_dark != prev_dark and app.settings.theme == .auto) {
        syncPlatformThemeAndMetrics(app);
        platform.c.sweep_window_invalidate();
    }
}

pub fn refreshSystemAppearance(app: *App) void {
    app.system_is_dark = platform.c.sweep_system_uses_dark_theme();
}

pub fn currentAppearance(app: *const App) *const theme.Appearance {
    return app.settings.theme.appearanceFor(app.system_is_dark);
}

pub fn currentChromePalette(app: *const App) theme.ChromePalette {
    return currentAppearance(app).chrome;
}

pub fn currentChromeStruct(app: *const App) platform.ChromePalette {
    const cp = currentChromePalette(app);
    return .{
        .window_bg = cp.window_bg,
        .titlebar_bg = cp.titlebar_bg,
        .sidebar_bg = cp.sidebar_bg,
        .border = cp.border,
        .pane_bg = cp.pane_bg,
        .pane_header_bg = cp.pane_header_bg,
        .active_tab_bg = cp.active_tab_bg,
        .active_tab_border = cp.active_tab_border,
        .inactive_tab_hover_bg = cp.inactive_tab_hover_bg,
        .text_primary = cp.text_primary,
        .text_muted = cp.text_muted,
        .accent = cp.accent,
        .is_dark = cp.is_dark,
    };
}

pub fn saveThemeChoice(app: *App, choice: theme.Choice) void {
    app.settings.theme = choice;
    if (!platform.c.sweep_set_theme_preference(@backingInt(choice))) {
        showToast(app, platform.c.SWEEP_NOTICE_WARNING, "Theme preference not saved", "The theme may revert when Sweep restarts.");
    }
}

pub fn setTheme(app: *App, choice: theme.Choice) void {
    if (choice == .auto) refreshSystemAppearance(app);
    saveThemeChoice(app, choice);
    syncPlatformThemeAndMetrics(app);
    platform.c.sweep_window_invalidate();
}

pub fn syncPlatformThemeAndMetrics(app: *const App) void {
    const t = currentAppearance(app).terminal;
    const chrome = currentChromeStruct(app);
    platform.c.sweep_window_set_chrome_palette(chrome);
    if (app.active_dialog != .none) {
        platform.c.sweep_dialog_set_palette(chrome);
    }
    const sb_w = effectiveSidebarWidth(app);
    const drag_start = if (app.tab_bar.width > 0) app.tab_bar.captionStart() else sb_w + 180.0;
    platform.c.sweep_window_set_caption_drag_region(sidebarCaptionDragEndX(app), drag_start, 138.0, app.settings.metrics().titlebar_height);
    for (app.terminals.items) |term| {
        term.applyTheme(t);
    }
}

pub fn applyFontSettings(app: *App) void {
    const fam = app.settings.fontFamilySlice();
    var ew: f32 = app.ed_cell_w;
    var eh: f32 = app.ed_cell_h;
    var tw: f32 = app.term_cell_w;
    var th: f32 = app.term_cell_h;
    platform.c.sweep_window_set_fonts(
        fam.ptr,
        fam.len,
        @floatFromInt(app.settings.editor_font_size),
        @floatFromInt(app.settings.terminal_font_size),
        &ew,
        &eh,
        &tw,
        &th,
    );
    app.ed_cell_w = ew;
    app.ed_cell_h = eh;
    app.term_cell_w = tw;
    app.term_cell_h = th;
    for (app.docs.items) |d| d.max_line_w = 0;
    layoutWorkspace(app);
    platform.c.sweep_window_invalidate();
}

pub fn effectiveSidebarWidth(app: *const App) f32 {
    if (app.sidebar_anim_active) return app.sidebar_anim_width;
    return if (app.settings.show_sidebar) app.settings.sidebar_width else 0.0;
}

pub fn startSidebarToggle(app: *App, show: bool) void {
    app.settings.show_sidebar = show;
    if (!show) {
        @import("sidebar.zig").cancelSidebarInline(app);
        app.sidebar_focused = false;
    }
    const target: f32 = if (show) app.settings.sidebar_width else 0.0;
    const cur = effectiveSidebarWidth(app);
    if (platform.c.sweep_animations_enabled() and !std.math.approxEqAbs(f32, cur, target, 0.5)) {
        if (!app.sidebar_anim_active) app.sidebar_spring.snap(cur);
        app.sidebar_anim_width = app.sidebar_spring.pos;
        app.sidebar_anim_active = true;
        platform.c.sweep_window_request_animation_frame();
    } else {
        app.sidebar_spring.snap(target);
        app.sidebar_anim_width = target;
        app.sidebar_anim_active = false;
    }
    layoutWorkspaceImpl(app, !app.sidebar_anim_active);
}

pub fn workspaceRect(app: *const App) Rect {
    const m = app.settings.metrics();
    const sb_w = effectiveSidebarWidth(app);
    const x = sb_w + m.workspace_padding;
    const y = m.titlebar_height;
    const w = @max(app.client_w - sb_w - m.workspace_padding * 2.0, 40.0);
    const h = @max(app.client_h - m.titlebar_height - m.workspace_padding, 40.0);
    return .{ .x = x, .y = y, .width = w, .height = h };
}

pub fn sidebarHeaderActionX(width: f32, action: u8) f32 {
    return width - 96.0 + 22.0 * @as(f32, @floatFromInt(action));
}

pub fn sidebarCaptionDragEndX(app: *const App) f32 {
    const sb_w = effectiveSidebarWidth(app);
    if (sb_w <= 10.0 or app.tree.root_path == null) return 0.0;
    return @max(0.0, sidebarHeaderActionX(sb_w, 0) - 4.0);
}

pub fn sidebarRect(app: *const App) Rect {
    return .{
        .x = 0,
        .y = 0,
        .width = effectiveSidebarWidth(app),
        .height = @max(app.client_h, 0),
    };
}

pub fn gutterWidth(app: *const App, doc: *const Document) f32 {
    if (!app.settings.show_line_numbers) return 0.0;
    const m = app.settings.metrics();
    const digits: f32 = @floatFromInt(app_mod.digitCount(doc.table.lineCount()));
    return @max(36.0, digits * app.ed_cell_w + m.gutter_padding * 1.5);
}

pub fn docForLeaf(app: *const App, leaf: *const PaneSlot) ?*Document {
    return (if (leaf.active_doc_id) |id| app.findDoc(id) else null) orelse app.activeEditorDoc();
}

pub fn editorViewportRect(app: *const App, pane: *const PaneSlot) Rect {
    const header_h = editorHeaderHeight(app);
    return .{
        .x = pane.bounds.x,
        .y = pane.bounds.y + header_h,
        .width = pane.bounds.width,
        .height = @max(pane.bounds.height - header_h, 0),
    };
}

/// Wrap changes move row boundaries, so columns remembered for Up/Down no longer apply.
pub fn forgetPreferredColumns(app: *App) void {
    for (app.docs.items) |d| {
        for (d.cursors.items.items) |*sel| sel.preferred_col = null;
    }
}

fn wrapColumns(app: *const App, doc: *const Document, viewport_w: f32) ?u16 {
    if (!app.settings.word_wrap or app.ed_cell_w <= 0 or !wrap.supports(&doc.table)) return null;
    const available = viewport_w - gutterWidth(app, doc) - app.settings.metrics().code_padding_left - 16;
    const fit: u16 = @intFromFloat(std.math.clamp(@floor(available / app.ed_cell_w), 3, 4096));
    // Fit within the moving pane without spending a cold reflow on every frame.
    return if (app.sidebar_anim_active and fit > 8) fit - fit % 8 else fit;
}

/// Horizontal content extent. Wrapped rows can still overflow the pane when
/// `wordWrapColumn` wraps at a print width wider than the viewport.
fn editorHContentLen(app: *const App, doc: *const Document, rows: wrap.View, viewport_w: f32) f32 {
    const m = app.settings.metrics();
    // Same right margin wrapColumns reserves, so viewport-width wrapping never overflows.
    if (rows.wrapColumns()) |cols| return gutterWidth(app, doc) + m.code_padding_left + @as(f32, @floatFromInt(cols)) * app.ed_cell_w + 16.0;
    if (doc.max_line_w <= 0.0) return viewport_w;
    return gutterWidth(app, doc) + m.code_padding_left + doc.max_line_w + 24.0;
}

fn maxScrollX(app: *const App, doc: *const Document, rows: wrap.View, viewport_w: f32) f32 {
    return @max(editorHContentLen(app, doc, rows, viewport_w) - viewport_w, 0.0);
}

const ScrollAnchor = struct {
    offset: usize,
    remainder: f32,

    fn at(rows: wrap.View, y_in: f32, cell_h: f32) ScrollAnchor {
        const y = @max(0.0, y_in);
        const index: usize = @intFromFloat(@floor(y / cell_h));
        return .{ .offset = rows.rowAt(index).start, .remainder = y - @as(f32, @floatFromInt(index)) * cell_h };
    }

    fn resolve(self: ScrollAnchor, rows: wrap.View, cell_h: f32) f32 {
        return @max(0.0, @as(f32, @floatFromInt(rows.rowForOffset(self.offset).index)) * cell_h + self.remainder);
    }
};

pub fn editorView(app: *const App, doc: *Document, viewport: Rect) editor_view.EditorView {
    const cols = wrapColumns(app, doc, viewport.width);
    // Split panes displaying the same document can have different wrap widths.
    const anchor = if (cols != doc.wrap_scroll_columns and doc.scroll_y > 0 and wrap.supports(&doc.table)) blk: {
        const old = wrap.CacheSet.prepare(&doc.table, app.gpa, doc.wrap_scroll_columns, doc.tab_size);
        break :blk ScrollAnchor.at(old, doc.scroll_y, app.ed_cell_h);
    } else null;
    const rows = wrap.CacheSet.prepare(&doc.table, app.gpa, cols, doc.tab_size);
    const y = if (anchor) |a| a.resolve(rows, app.ed_cell_h) else doc.scroll_y;
    return .{
        .rows = rows,
        .viewport = viewport,
        .code_x = viewport.x + gutterWidth(app, doc) + app.settings.metrics().code_padding_left,
        .cell_w = app.ed_cell_w,
        .cell_h = app.ed_cell_h,
        .scroll_x = if (rows.cache != null) std.math.clamp(doc.scroll_x, 0.0, maxScrollX(app, doc, rows, viewport.width)) else doc.scroll_x,
        .scroll_y = std.math.clamp(y, 0.0, maxScrollY(app, rows.count(), viewport.height)),
        .tab_size = doc.tab_size,
    };
}

pub fn syncEditorScroll(app: *const App, doc: *Document, viewport: Rect) void {
    const cols = wrapColumns(app, doc, viewport.width);
    if (cols == doc.wrap_scroll_columns) return;
    const old_cols = if (wrap.supports(&doc.table)) doc.wrap_scroll_columns else null;
    const old = wrap.CacheSet.prepare(&doc.table, app.gpa, old_cols, doc.tab_size);
    const current = ScrollAnchor.at(old, doc.scroll_y, app.ed_cell_h);
    const target = ScrollAnchor.at(old, doc.target_scroll_y, app.ed_cell_h);
    const rows = wrap.CacheSet.prepare(&doc.table, app.gpa, cols, doc.tab_size);
    if (cols != null and rows.cache == null) return;
    const max_y = maxScrollY(app, rows.count(), viewport.height);
    doc.scroll_y = @min(current.resolve(rows, app.ed_cell_h), max_y);
    doc.target_scroll_y = @min(target.resolve(rows, app.ed_cell_h), max_y);
    doc.wrap_scroll_columns = cols;
    if (rows.cache != null) {
        // A narrower wrap column can leave a stale sideways offset from unwrapped mode.
        const max_x = maxScrollX(app, doc, rows, viewport.width);
        doc.scroll_x = @min(doc.scroll_x, max_x);
        doc.target_scroll_x = @min(doc.target_scroll_x, max_x);
    }
}

pub fn maxScrollY(app: *const App, row_count: usize, viewport_h: f32) f32 {
    const content = @as(f32, @floatFromInt(row_count)) * app.ed_cell_h;
    if (content <= @max(0, viewport_h - 8)) return 0.0;
    return @max(content - app.ed_cell_h * 2.0, content - @max(0, viewport_h - 8), 0.0);
}

pub fn editorVMetricsForView(app: *const App, doc: *const Document, view: editor_view.EditorView, hover_t: f32) scrollbar_mod.Metrics {
    const has_h = editorHContentLen(app, doc, view.rows, view.viewport.width) > view.viewport.width + 1.0;
    return scrollbar_mod.computeVertical(view.viewport, maxScrollY(app, view.rows.count(), view.viewport.height) + view.viewport.height, view.scroll_y, hover_t, has_h);
}

pub fn editorVMetrics(app: *const App, leaf: *const PaneSlot, doc: *Document, hover_t: f32) scrollbar_mod.Metrics {
    const vp = editorViewportRect(app, leaf);
    return editorVMetricsForView(app, doc, editorView(app, doc, vp), hover_t);
}

pub fn editorHMetricsForView(app: *const App, doc: *const Document, view: editor_view.EditorView, hover_t: f32) scrollbar_mod.Metrics {
    const has_v = maxScrollY(app, view.rows.count(), view.viewport.height) > 1.0;
    const content = editorHContentLen(app, doc, view.rows, view.viewport.width);
    return scrollbar_mod.computeHorizontal(view.viewport, content, view.scroll_x, hover_t, has_v);
}

pub fn editorHMetrics(app: *const App, leaf: *const PaneSlot, doc: *Document, hover_t: f32) scrollbar_mod.Metrics {
    const vp = editorViewportRect(app, leaf);
    return editorHMetricsForView(app, doc, editorView(app, doc, vp), hover_t);
}

pub fn sidebarScrollMetrics(app: *const App, hover_t: f32) scrollbar_mod.Metrics {
    const sr = sidebarRect(app);
    const header_h = app.settings.metrics().titlebar_height;
    const extra: usize = if (app.sidebar_inline_kind == .new_file or app.sidebar_inline_kind == .new_folder) 1 else 0;
    const rows: f32 = @floatFromInt(app.tree.visible_indices.items.len + extra);
    const vp = Rect{ .x = sr.x, .y = sr.y + header_h, .width = @max(sr.width - 4.0, 0.0), .height = @max(sr.height - header_h, 0.0) };
    return scrollbar_mod.computeVertical(vp, rows * 24.0 + 8.0, app.sidebar_scroll, hover_t, false);
}

pub fn terminalViewportRect(pane: *const PaneSlot) Rect {
    return pane.bounds;
}

pub fn terminalVMetrics(app: *const App, leaf: *const PaneSlot, term: *const term_sess.TerminalSession, hover_t: f32) scrollbar_mod.Metrics {
    const vp = terminalViewportRect(leaf);
    const sb = term.scrollbar;
    const content_len = @as(f32, @floatFromInt(sb.total)) * app.term_cell_h;
    const scroll = @as(f32, @floatFromInt(sb.offset)) * app.term_cell_h;
    return scrollbar_mod.computeVertical(vp, content_len, scroll, hover_t, false);
}

pub fn scrollInfoFor(app: *const App, t: scrollbar_mod.Target) ?ScrollInfo {
    switch (t) {
        .none => return null,
        .sidebar_v => return .{ .m = sidebarScrollMetrics(app, 0), .o = .vertical },
        .editor_v => |pid| {
            const leaf = app.panes.findLeaf(pid) orelse return null;
            const doc = docForLeaf(app, leaf) orelse return null;
            return .{ .m = editorVMetrics(app, leaf, doc, 0), .o = .vertical };
        },
        .editor_h => |pid| {
            const leaf = app.panes.findLeaf(pid) orelse return null;
            const doc = docForLeaf(app, leaf) orelse return null;
            return .{ .m = editorHMetrics(app, leaf, doc, 0), .o = .horizontal };
        },
        .terminal_v => |pid| {
            const leaf = app.panes.findLeaf(pid) orelse return null;
            const term = app.findTerminal(leaf.terminal_id orelse return null) orelse return null;
            return .{ .m = terminalVMetrics(app, leaf, term, 0), .o = .vertical };
        },
    }
}

pub fn setScrollForTarget(app: *App, t: scrollbar_mod.Target, value: f32, mode: ScrollMode) void {
    switch (t) {
        .editor_v, .editor_h => |pid| if (app.panes.findLeaf(pid)) |leaf| {
            if (docForLeaf(app, leaf)) |doc| syncEditorScroll(app, doc, editorViewportRect(app, leaf));
        },
        else => {},
    }
    const info = scrollInfoFor(app, t) orelse return;
    if (t == .terminal_v) {
        const pid = t.terminal_v;
        const leaf = app.panes.findLeaf(pid) orelse return;
        const term = app.findTerminal(leaf.terminal_id orelse return) orelse return;
        const current_scroll = @as(f32, @floatFromInt(term.scrollbar.offset)) * app.term_cell_h;
        const pos = switch (mode) {
            .absolute => value,
            .page, .wheel => current_scroll + value,
            .hold => current_scroll,
        };
        const v = std.math.clamp(pos, 0, info.m.max_scroll);
        const row: usize = @intFromFloat(@round(v / @max(app.term_cell_h, 1.0)));
        term.scrollToRow(row);
        return;
    }
    const offsets: struct { current: *f32, target: *f32 } = switch (t) {
        .none, .terminal_v => return,
        .sidebar_v => .{ .current = &app.sidebar_scroll, .target = &app.target_sidebar_scroll },
        .editor_v, .editor_h => |pid| blk: {
            const leaf = app.panes.findLeaf(pid) orelse return;
            const doc = docForLeaf(app, leaf) orelse return;
            break :blk if (t == .editor_v)
                .{ .current = &doc.scroll_y, .target = &doc.target_scroll_y }
            else
                .{ .current = &doc.scroll_x, .target = &doc.target_scroll_x };
        },
    };
    const pos = switch (mode) {
        .absolute => value,
        .page => offsets.current.* + value,
        .wheel => motion.wheelTarget(offsets.current.*, offsets.target.*, value),
        .hold => offsets.current.*,
    };
    const v = std.math.clamp(pos, 0, info.m.max_scroll);
    if (offsets.target.* != v) {
        offsets.target.* = v;
        if (t != .sidebar_v) lifecycle_startup.scheduleSession(app);
    }
    if (mode == .absolute or mode == .hold or !platform.c.sweep_animations_enabled()) {
        offsets.current.* = v;
    }
}

pub fn scrollbarHitAt(app: *const App, x: f32, y: f32) ?ScrollbarHit {
    if (effectiveSidebarWidth(app) > 10.0 and app.tree.root_path != null and sidebarRect(app).contains(x, y)) {
        const sm = sidebarScrollMetrics(app, 0);
        const hit = scrollbar_mod.hitTest(sm, .vertical, x, y);
        if (hit.part != .none) return .{ .target = .sidebar_v, .info = .{ .m = sm, .o = .vertical }, .hit = hit };
    }
    if (app.panes.hitTestPane(x, y)) |pid| {
        const leaf = app.panes.findLeaf(pid) orelse return null;
        if (leaf.kind == .terminal) {
            const term = app.findTerminal(leaf.terminal_id orelse return null) orelse return null;
            const tm = terminalVMetrics(app, leaf, term, 0);
            const th = scrollbar_mod.hitTest(tm, .vertical, x, y);
            if (th.part != .none) return .{ .target = .{ .terminal_v = pid }, .info = .{ .m = tm, .o = .vertical }, .hit = th };
            return null;
        }
        if (leaf.kind != .editor) return null;
        const doc = docForLeaf(app, leaf) orelse return null;
        const vm = editorVMetrics(app, leaf, doc, 0);
        const vh = scrollbar_mod.hitTest(vm, .vertical, x, y);
        if (vh.part != .none) return .{ .target = .{ .editor_v = pid }, .info = .{ .m = vm, .o = .vertical }, .hit = vh };
        const hm = editorHMetrics(app, leaf, doc, 0);
        const hh = scrollbar_mod.hitTest(hm, .horizontal, x, y);
        if (hh.part != .none) return .{ .target = .{ .editor_h = pid }, .info = .{ .m = hm, .o = .horizontal }, .hit = hh };
    }
    return null;
}

pub fn beginScrollbarInteraction(app: *App, sb: ScrollbarHit) void {
    const now = platform.tickMs();
    switch (sb.hit.part) {
        .thumb => {
            // Stop any wheel animation before capturing a moving thumb.
            setScrollForTarget(app, sb.target, 0, .hold);
            app.scrollbars.dragging = sb.target;
            app.scrollbars.drag_grab_offset = sb.hit.grab_offset;
            app.scrollbars.notifyScroll(now);
        },
        .track_before, .track_after => {
            const dir: f32 = if (sb.hit.part == .track_before) -1.0 else 1.0;
            const page = sb.info.m.viewport_len * 0.85;
            setScrollForTarget(app, sb.target, dir * page, .page);
            app.scrollbars.notifyScroll(now);
        },
        .none => {},
    }
    platform.c.sweep_window_request_animation_frame();
    platform.c.sweep_window_invalidate();
}

pub fn updateTabLayout(app: *App) void {
    const m = app.settings.metrics();
    const pane = app.panes.focusedLeaf();
    const active_id = if (pane) |leaf| leaf.active_doc_id else null;
    const left_x = effectiveSidebarWidth(app) + m.workspace_padding;
    app.tab_bar.layout(app.docs.items, active_id, left_x, app.client_w, m.titlebar_height, 138.0);
}

pub fn selectTab(app: *App, idx: usize) void {
    app.sidebar_focused = false;
    lifecycle_workspace.assignDocToFocusedEditorPane(app, app.docs.items[idx].id);
    updateWindowTitle(app);
    platform.c.sweep_window_invalidate();
}

pub fn layoutWorkspace(app: *App) void {
    layoutWorkspaceImpl(app, true);
}

pub fn layoutWorkspaceImpl(app: *App, resize_pty: bool) void {
    const m = app.settings.metrics();
    app.panes.layout(workspaceRect(app), m.pane_gap);
    if (resize_pty) resizeTerminalPanes(app);
}

pub fn terminalGrid(app: *const App, bounds: Rect) term_sess.Grid {
    const usable_w = bounds.width - app_mod.terminal_pad_x * 2;
    const usable_h = bounds.height - app_mod.terminal_pad_y * 2;
    const scale = app.dpi / 96.0;
    return .{
        .cols = @intFromFloat(std.math.clamp(@floor(usable_w / app.term_cell_w), 2, 32767)),
        .rows = @intFromFloat(std.math.clamp(@floor(usable_h / app.term_cell_h), 1, 32767)),
        .cell_w_px = @intFromFloat(@max(1, @round(app.term_cell_w * scale))),
        .cell_h_px = @intFromFloat(@max(1, @round(app.term_cell_h * scale))),
    };
}

pub fn resizeTerminalPanes(app: *App) void {
    for (app.terminals.items) |term| {
        const pid = term.pane_id orelse continue;
        if (app.panes.zoomed_pane_id) |zoomed| {
            if (zoomed != pid) continue;
        }
        if (app.panes.findLeaf(pid)) |pane| term.resize(terminalGrid(app, pane.bounds));
    }
}

pub fn updateWindowTitle(app: *const App) void {
    var buf: [512]u8 = undefined;
    if (app.activeEditorDoc()) |doc| {
        const dirty_mark = if (doc.isDirty()) " \u{25CF}" else "";
        const title = std.fmt.bufPrint(&buf, "{s}{s} - Sweep", .{ doc.display_name, dirty_mark }) catch "Sweep";
        platform.c.sweep_window_set_title(title.ptr, title.len);
    } else {
        const title = "Sweep";
        platform.c.sweep_window_set_title(title.ptr, title.len);
    }
}

pub fn showToast(_: *const App, kind: u32, title: []const u8, msg: []const u8) void {
    platform.c.sweep_window_toast(kind, title.ptr, title.len, msg.ptr, msg.len);
}

pub fn resetCursorBlink(app: *App) void {
    lifecycle_startup.scheduleSession(app);
    app.cursor_visible = true;
    if (app.settings.cursor_blink) {
        platform.c.sweep_window_schedule_cursor_wake(530);
    } else {
        platform.c.sweep_window_schedule_cursor_wake(0);
    }
}

pub fn ensureCaretVisible(app: *App, doc: *Document, pane: *const PaneSlot) void {
    const m = app.settings.metrics();
    const vp = editorViewportRect(app, pane);
    const viewport_h = @max(vp.height - 8.0, app.ed_cell_h);
    syncEditorScroll(app, doc, vp);
    const view = editorView(app, doc, vp);
    const max_y = maxScrollY(app, view.rows.count(), vp.height);
    doc.scroll_y = @min(doc.scroll_y, max_y);
    doc.target_scroll_y = @min(doc.target_scroll_y, max_y);
    const head = doc.cursors.primarySelection().head;
    const row = view.rows.rowForOffset(head);
    const caret_y = @as(f32, @floatFromInt(row.index)) * app.ed_cell_h;
    if (caret_y < doc.target_scroll_y) {
        doc.target_scroll_y = caret_y;
        doc.scroll_y = caret_y;
    } else if (caret_y + app.ed_cell_h > doc.target_scroll_y + viewport_h) {
        doc.target_scroll_y = caret_y + app.ed_cell_h - viewport_h;
        doc.scroll_y = doc.target_scroll_y;
    }

    const view_w = @max(vp.width - gutterWidth(app, doc) - m.code_padding_left - 16.0, app.ed_cell_w * 4.0);
    const vis_col = row.indent() + view.columnAt(row, head, app.gpa, &app.line_buf);
    const caret_x = @as(f32, @floatFromInt(vis_col)) * app.ed_cell_w;
    // Wrapped rows only scroll sideways when the wrap column is wider than the pane.
    const max_x = if (view.rows.cache != null) maxScrollX(app, doc, view.rows, vp.width) else std.math.inf(f32);
    if (caret_x < doc.scroll_x) {
        doc.scroll_x = caret_x;
        doc.target_scroll_x = caret_x;
    } else if (caret_x + app.ed_cell_w * 2.0 > doc.scroll_x + view_w) {
        doc.scroll_x = @min(caret_x + app.ed_cell_w * 2.0 - view_w, max_x);
        doc.target_scroll_x = doc.scroll_x;
    }
    if (doc.target_scroll_x > max_x) {
        doc.scroll_x = max_x;
        doc.target_scroll_x = max_x;
    }
}

pub fn multiplePanesVisible(app: *const App) bool {
    if (app.panes.zoomed_pane_id != null) return false;
    if (app.panes.root) |r| return r.kind == .branch;
    return false;
}

pub fn multipleEditorPanesVisible(app: *const App) bool {
    if (app.panes.zoomed_pane_id != null) return false;
    return app.panes.countKind(.editor) > 1;
}

pub fn editorHeaderHeight(app: *const App) f32 {
    return if (multipleEditorPanesVisible(app)) app.settings.metrics().pane_header_height else 0;
}

pub fn dismissTabPath(app: *App) void {
    if (app.tab_bar.dismissPath()) platform.c.sweep_window_invalidate();
}

pub fn dismissPointerTooltip(app: *App) void {
    if (app.tooltip.dismiss()) platform.c.sweep_window_invalidate();
}

fn resolvePointerTooltip(app: *const App) ?tooltip_mod.Spec {
    if (app.context_menu.is_open or app.active_dialog != .none or !platform.c.sweep_window_is_active()) return null;
    const m = app.settings.metrics();

    if (app.terminal_link_hover) |hit| {
        const term = app.findTerminal(hit.terminal_id) orelse return null;
        if (app.terminal_link_press != null or hit.viewport_revision != term.viewport_revision or term.snapshot_cols == 0) return null;
        if (app.panes.zoomed_pane_id) |zoomed| {
            if (zoomed != hit.pane_id) return null;
        }
        const pane = app.panes.findLeaf(hit.pane_id) orelse return null;
        const col = hit.link.cells.start % term.snapshot_cols;
        const row = hit.link.cells.start / term.snapshot_cols;
        const uri = app.terminal_link_uri[0..hit.link.uri_len];
        const key_hash = std.hash.Wyhash.hash(0, uri);
        return .{
            .key = (@as(u64, 1) << 40) | (key_hash & 0xFFFF_FFFF),
            .anchor = .{
                .x = pane.bounds.x + app_mod.terminal_pad_x + @as(f32, @floatFromInt(col)) * app.term_cell_w,
                .y = pane.bounds.y + app_mod.terminal_pad_y + @as(f32, @floatFromInt(row)) * app.term_cell_h,
                .width = app.term_cell_w,
                .height = app.term_cell_h,
            },
            .label = uri,
            .shortcut = "Click to open",
            .dwell_ms = tooltip_mod.link_dwell_ms,
            .prefer_above = true,
        };
    }

    if (app.terminal_hover) |hit| {
        if (app.terminal_press != null) return null;
        const pane = app.panes.findLeaf(hit.pane_id) orelse return null;
        if (pane.kind != .terminal) return null;
        const btn = hit.button.bounds(pane.bounds) orelse return null;
        const info = hit.button.tooltip();
        return .{
            .key = (@as(u64, 2) << 40) | (@as(u64, hit.pane_id) << 8) | @as(u64, @backingInt(hit.button)),
            .anchor = btn,
            .label = info.label,
            .shortcut = info.shortcut,
            .prefer_above = true,
        };
    }

    if (app.hovered_sidebar_action) |kind| {
        if (app.pressed_sidebar_btn != null) return null;
        const sidebar = sidebarRect(app);
        switch (kind) {
            .header_new_file, .header_new_folder, .header_refresh, .header_close_folder => {
                const label = switch (kind) {
                    .header_new_file => "New File",
                    .header_new_folder => "New Folder",
                    .header_refresh => "Refresh File Tree",
                    .header_close_folder => "Close Folder",
                    else => unreachable,
                };
                const i = std.mem.indexOfScalar(app_mod.SidebarActionKind, &app_mod.sidebar_header_actions, kind) orelse return null;
                const act_y = sidebar.y + (m.titlebar_height - 20.0) * 0.5;
                return .{
                    .key = (@as(u64, 3) << 40) | @as(u64, @backingInt(kind)),
                    .anchor = .{ .x = render_sidebar.headerActionX(sidebar.width, @intCast(i)), .y = act_y, .width = 20, .height = 20 },
                    .label = label,
                    .prefer_above = false,
                };
            },
            .row_new_file, .row_rename, .row_delete => {
                const vis_i = app.hovered_sidebar_row orelse return null;
                const inserting = app.sidebar_inline_kind == .new_file or app.sidebar_inline_kind == .new_folder;
                const shift_row: usize = if (inserting and vis_i >= app.sidebar_inline_insert_vis_idx) vis_i + 1 else vis_i;
                const full_w = @max(app.settings.sidebar_width, 140.0);
                const slide_x = sidebar.width - full_w;
                const ry = sidebar.y + m.titlebar_height + @as(f32, @floatFromInt(shift_row)) * 24.0 - app.sidebar_scroll;
                const label: []const u8 = switch (kind) {
                    .row_new_file => "New File",
                    .row_rename => "Rename",
                    .row_delete => "Delete",
                    else => unreachable,
                };
                const shortcut: []const u8 = switch (kind) {
                    .row_rename => "F2",
                    .row_delete => "Del",
                    else => "",
                };
                return .{
                    .key = (@as(u64, 4) << 40) | (@as(u64, vis_i) << 8) | @as(u64, @backingInt(kind)),
                    .anchor = .{ .x = render_sidebar.rowActionX(slide_x, full_w, kind), .y = ry + 3.0, .width = 18, .height = 18 },
                    .label = label,
                    .shortcut = shortcut,
                    .prefer_above = true,
                };
            },
            else => {},
        }
    }

    if (app.tab_bar.hovered == .new_tab and app.tab_bar.pressed == .none and app.tab_bar.drag_x == null) {
        return .{
            .key = @as(u64, 5) << 40,
            .anchor = .{ .x = app.tab_bar.newTabX(), .y = app.tab_bar.height * 0.5 - 13.0, .width = 28.0, .height = 26.0 },
            .label = "New Tab",
            .shortcut = "Ctrl+N",
            .prefer_above = false,
        };
    }

    if (app.tab_bar.hovered == .close and app.tab_bar.pressed == .none and app.tab_bar.drag_x == null) {
        const idx = app.tab_bar.hovered.close;
        if (app.tab_bar.closeButtonRect(idx)) |rect| {
            return .{
                .key = (@as(u64, 6) << 40) | @as(u64, idx),
                .anchor = rect,
                .label = "Close Tab",
                .shortcut = "Ctrl+W",
                .prefer_above = false,
            };
        }
    }

    if (app.tab_bar.pathTooltip(app.docs.items)) |tip| {
        const doc_id: u64 = if (app.tab_bar.path_visible) |pv| pv.doc_id else 0;
        return .{
            .key = (@as(u64, 7) << 40) | doc_id,
            .anchor = .{ .x = tip.x, .y = 0, .width = app.tab_bar.width, .height = app.tab_bar.height },
            .label = tip.path,
            .width_limit = app.client_w,
            .dwell_ms = 0,
            .prefer_above = false,
        };
    }

    return null;
}

pub fn syncPointerTooltip(app: *App) void {
    const spec = resolvePointerTooltip(app);
    const anim_on = platform.c.sweep_animations_enabled();
    if (app.tooltip.setTarget(spec, platform.tickMs(), anim_on)) {
        if (anim_on) platform.c.sweep_window_request_animation_frame();
        platform.c.sweep_window_invalidate();
    }
    if (app.tooltip.nextWakeMs() != null) {
        ui_lsp.rescheduleLspWake(app);
    }
}

pub fn rememberCursor(app: *App, doc: *Document) void {
    doc.cursor_undo.remember(app.gpa, doc.table.revision, &doc.cursors) catch {};
}

pub fn revealEditorSelection(app: *App, doc: *Document) void {
    if (app.panes.focusedLeaf()) |leaf| ensureCaretVisible(app, doc, leaf);
    resetCursorBlink(app);
    platform.c.sweep_window_invalidate();
}

pub fn selectFindMatches(app: *App, doc: *Document) void {
    if (doc.search.query.items.len == 0) return;
    const cursors = &doc.cursors;
    const head = cursors.primarySelection().head;
    doc.search.findAll(app.gpa, &doc.table, head) catch return;
    const matches = doc.search.matches.items;
    if (matches.len == 0) return;
    rememberCursor(app, doc);
    cursors.items.ensureTotalCapacity(app.gpa, matches.len) catch return;
    cursors.items.clearRetainingCapacity();
    for (matches) |m| cursors.items.appendAssumeCapacity(.{ .anchor = m.start, .head = m.end });
    cursors.primary = doc.search.active_match orelse 0;
    revealEditorSelection(app, doc);
}
