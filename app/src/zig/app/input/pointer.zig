const std = @import("std");
const platform = @import("../../windows/platform.zig");
const doc_mod = @import("../../editor/document.zig");
const ghostty_api = @import("../../terminal/ghostty_api.zig");
const pane_tree = @import("../../workspace/pane_tree.zig");
const scrollbar_mod = @import("../scrollbar.zig");
const tab_bar_mod = @import("../tab_bar.zig");
const lsp_mod = @import("../lsp.zig");
const app_mod = @import("../state.zig");
const lifecycle_startup = @import("../lifecycle/startup.zig");
const lifecycle_terminal = @import("../lifecycle/terminal.zig");
const lifecycle_workspace = @import("../lifecycle/workspace.zig");
const ui_commands = @import("../ui/commands.zig");
const ui_layout = @import("../ui/layout.zig");
const ui_lsp = @import("../ui/lsp_bridge.zig");
const ui_menus = @import("../ui/menus.zig");
const ui_sidebar = @import("../ui/sidebar.zig");
const render_sidebar = @import("../render/sidebar.zig");

const App = app_mod.App;
const Document = doc_mod.Document;
const Selection = doc_mod.Selection;
const PaneSlot = pane_tree.PaneSlot;
const SidebarActionKind = app_mod.SidebarActionKind;
const SidebarActionHit = app_mod.SidebarActionHit;
const TerminalButtonHit = app_mod.TerminalButtonHit;
const TerminalLinkHit = app_mod.TerminalLinkHit;

pub fn onScroll(ctx: ?*anyopaque, delta_y: i32, delta_x: i32, x: f32, y: f32, mods: u32) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    ui_layout.dismissTabPath(app);
    ui_layout.dismissPointerTooltip(app);
    if (app.completion_popup) |popup| {
        if (delta_y != 0 and popup.bounds.contains(x, y)) {
            const steps: usize = @max(1, @abs(@divTrunc(delta_y, 120))) * 3;
            const max_first = app.lsp.items.items.len -| popup.count;
            app.completion_first = if (delta_y < 0) @min(max_first, app.completion_first + steps) else app.completion_first -| steps;
            app.lsp.selected = std.math.clamp(app.lsp.selected, app.completion_first, app.completion_first + popup.count - 1);
            app.completion_hover = null;
            app.completion_pressed = null;
            app.lsp.resolveSelected(app.gpa);
            platform.c.sweep_window_invalidate();
            return;
        }
    }
    ui_lsp.dismissCompletion(app);
    app.context_menu.close();
    const now = platform.tickMs();
    const notches = @as(f32, @floatFromInt(delta_y)) / 120.0;

    if (y >= 0 and y < app.settings.metrics().titlebar_height and x >= ui_layout.effectiveSidebarWidth(app)) {
        const step: isize = if (delta_y != 0)
            (if (delta_y < 0) @as(isize, 1) else -1)
        else if (delta_x != 0)
            (if (delta_x > 0) @as(isize, 1) else -1)
        else
            0;
        ui_layout.updateTabLayout(app);
        if (step != 0 and app.tab_bar.scrollBy(step)) {
            platform.c.sweep_window_invalidate();
        }
        return;
    }

    if (app.settings.show_sidebar and ui_layout.sidebarRect(app).contains(x, y)) {
        ui_layout.setScrollForTarget(app, .sidebar_v, -notches * 48.0, .wheel);
        app.scrollbars.notifyScroll(now);
        platform.c.sweep_window_request_animation_frame();
        platform.c.sweep_window_invalidate();
        return;
    }

    if (app.panes.hitTestPane(x, y)) |pid| {
        if (app.panes.findLeaf(pid)) |leaf| {
            if (leaf.kind == .terminal) {
                if (leaf.terminal_id) |tid| {
                    if (app.findTerminal(tid)) |term| {
                        const shift = (mods & platform.c.SWEEP_MOD_SHIFT) != 0;
                        if (!term.starting and term.isMouseTracking() and !shift) {
                            if (lifecycle_terminal.terminalCellAt(app, leaf, term, x, y, true)) |pos| {
                                const w: u32 = @intFromFloat(@max(1.0, leaf.bounds.width * (app.dpi / 96.0)));
                                const h: u32 = @intFromFloat(@max(1.0, leaf.bounds.height * (app.dpi / 96.0)));
                                const px: u32 = @intFromFloat(@max(0.0, app_mod.terminal_pad_x * (app.dpi / 96.0)));
                                const py: u32 = @intFromFloat(@max(0.0, app_mod.terminal_pad_y * (app.dpi / 96.0)));
                                if (delta_y != 0) {
                                    const btn: ghostty_api.c.GhosttyMouseButton = if (delta_y > 0) ghostty_api.c.GHOSTTY_MOUSE_BUTTON_FOUR else ghostty_api.c.GHOSTTY_MOUSE_BUTTON_FIVE;
                                    const steps: usize = @intCast(@min(@as(i32, 5), @max(@as(i32, 1), @divTrunc(@as(i32, @intCast(@abs(delta_y))), 120))));
                                    for (0..steps) |_| {
                                        _ = term.sendMouseEvent(ghostty_api.c.GHOSTTY_MOUSE_ACTION_PRESS, btn, mods, false, pos.local_x, pos.local_y, w, h, px, py);
                                    }
                                }
                                if (delta_x != 0) {
                                    const btn: ghostty_api.c.GhosttyMouseButton = if (delta_x > 0) ghostty_api.c.GHOSTTY_MOUSE_BUTTON_SEVEN else ghostty_api.c.GHOSTTY_MOUSE_BUTTON_SIX;
                                    _ = term.sendMouseEvent(ghostty_api.c.GHOSTTY_MOUSE_ACTION_PRESS, btn, mods, false, pos.local_x, pos.local_y, w, h, px, py);
                                }
                            }
                            return;
                        }
                        if (term.isAlternateScreen()) {
                            const rows = term.wheel_rows.consume(delta_y);
                            if (rows != 0) {
                                const seq = if (rows < 0) "\x1b[A" else "\x1b[B";
                                const n: usize = @intCast(@min(@abs(rows), 16));
                                for (0..n) |_| term.sendBytes(seq);
                            }
                            return;
                        }
                        if (term.scrollWheel(delta_y)) {
                            app.scrollbars.notifyScroll(now);
                            platform.c.sweep_window_request_animation_frame();
                            platform.c.sweep_window_invalidate();
                        }
                    }
                }
                return;
            }
            if (ui_layout.docForLeaf(app, leaf) == null) return;
            if (delta_x != 0 or (mods & platform.c.SWEEP_MOD_SHIFT) != 0) {
                const dx = if (delta_x != 0)
                    (@as(f32, @floatFromInt(delta_x)) / 120.0) * app.ed_cell_w * 4.0
                else
                    -notches * app.ed_cell_w * 4.0;
                ui_layout.setScrollForTarget(app, .{ .editor_h = pid }, dx, .wheel);
            } else {
                ui_layout.setScrollForTarget(app, .{ .editor_v = pid }, -notches * app.ed_cell_h * 3.5, .wheel);
            }
            app.scrollbars.notifyScroll(now);
            platform.c.sweep_window_request_animation_frame();
            platform.c.sweep_window_invalidate();
        }
    }
}

fn editorOffsetAt(app: *App, doc: *Document, pane: *const PaneSlot, px: f32, py: f32) usize {
    const view = ui_layout.editorView(app, doc, ui_layout.editorViewportRect(app, pane));
    return view.offsetAt(px, py, app.gpa, &app.line_buf);
}

fn sidebarVisibleRowAt(app: *const App, y: f32) ?usize {
    const m = app.settings.metrics();
    const rel_y = y - m.titlebar_height + app.sidebar_scroll;
    if (rel_y < 0) return null;
    const raw_row: usize = @intFromFloat(@floor(rel_y / 24.0));
    const inserting = (app.sidebar_inline_kind == .new_file or app.sidebar_inline_kind == .new_folder);
    if (inserting) {
        if (raw_row == app.sidebar_inline_insert_vis_idx) return null;
        return if (raw_row > app.sidebar_inline_insert_vis_idx) raw_row - 1 else raw_row;
    }
    return raw_row;
}

fn rowActionAt(x: f32, sb_w: f32, full_w: f32, is_dir: bool) ?SidebarActionKind {
    const slide_x = sb_w - full_w;
    for ([_]SidebarActionKind{ .row_delete, .row_rename, .row_new_file }) |kind| {
        if (kind == .row_new_file and !is_dir) continue;
        const rx = render_sidebar.rowActionX(slide_x, full_w, kind);
        if (x >= rx and x < rx + 18.0) return kind;
    }
    return null;
}

fn hitSidebarAction(app: *const App, x: f32, y: f32) ?SidebarActionHit {
    const m = app.settings.metrics();
    const sb_w = ui_layout.effectiveSidebarWidth(app);
    if (sb_w <= 10.0 or !ui_layout.sidebarRect(app).contains(x, y)) return null;
    if (app.tree.root_path == null) {
        const btn_y = (m.titlebar_height - 28.0) * 0.5;
        const full_w = @max(app.settings.sidebar_width, 140.0);
        const slide_x = sb_w - full_w;
        if (y >= btn_y and y <= btn_y + 28.0 and x >= slide_x + 14.0 and x <= slide_x + full_w - 14.0) {
            return .{ .kind = .open_folder };
        }
        return null;
    }
    if (y < m.titlebar_height) {
        const act_y = (m.titlebar_height - 20.0) * 0.5;
        if (y < act_y or y >= act_y + 20.0) return null;
        for (app_mod.sidebar_header_actions, 0..) |kind, i| {
            const hx = ui_layout.sidebarHeaderActionX(sb_w, @intCast(i));
            if (x >= hx and x < hx + 20.0) return .{ .kind = kind };
        }
        return null;
    }
    const vis_i = sidebarVisibleRowAt(app, y) orelse return null;
    if (vis_i >= app.tree.visible_indices.items.len) return null;
    const node_idx = app.tree.visible_indices.items[vis_i];
    const node = app.tree.nodes.items[node_idx];
    const allow_row_actions = (app.hovered_sidebar_row == vis_i) or
        (if (app.pressed_sidebar_btn) |p| p.node_idx == node_idx else false);
    if (!allow_row_actions) return null;
    const full_w = @max(app.settings.sidebar_width, 140.0);
    const kind = rowActionAt(x, sb_w, full_w, node.is_dir) orelse return null;
    return .{ .kind = kind, .node_idx = node_idx };
}

fn finishSidebarClick(app: *App, x: f32, y: f32) void {
    const pressed = app.pressed_sidebar_btn orelse return;
    const over = hitSidebarAction(app, x, y);
    clearPointerPress(app);
    const hit = over orelse return;
    if (!std.meta.eql(hit, pressed)) return;
    switch (hit.kind) {
        .open_folder => ui_commands.executeCommand(app, .open_folder),
        .header_new_file => ui_sidebar.beginSidebarNewFile(app, ui_sidebar.sidebarCreateTarget(app)),
        .header_new_folder => ui_sidebar.beginSidebarNewFolder(app, ui_sidebar.sidebarCreateTarget(app)),
        .header_refresh => lifecycle_workspace.requestWorkspaceRefresh(app, true),
        .header_close_folder => lifecycle_workspace.closeFolder(app),
        .row_delete => if (hit.node_idx) |idx| {
            if (idx < app.tree.nodes.items.len) {
                if (app.sidebar_selection.count() > 1 and app.sidebar_selection.contains(idx)) {
                    ui_sidebar.beginSidebarDeleteSelection(app);
                } else {
                    const node = app.tree.nodes.items[idx];
                    ui_sidebar.beginSidebarDelete(app, node.full_path, node.is_dir);
                }
            }
        },
        .row_rename => if (hit.node_idx) |idx| {
            if (idx < app.tree.nodes.items.len) {
                ui_sidebar.setSingleSidebarSelection(app, idx);
                ui_sidebar.beginSidebarInlineRename(app, idx);
            }
        },
        .row_new_file => if (hit.node_idx) |idx| {
            if (idx < app.tree.nodes.items.len and app.tree.nodes.items[idx].is_dir) {
                ui_sidebar.beginSidebarNewFile(app, .{ .node = idx });
            }
        },
    }
}

fn finishMiddleTabClick(app: *App, x: f32, y: f32) void {
    const close_id = app.middle_pressed_tab_doc orelse return;
    app.middle_pressed_tab_doc = null;
    const m = app.settings.metrics();
    if (y >= m.titlebar_height) return;
    ui_layout.updateTabLayout(app);
    switch (app.tab_bar.hitTest(x, y)) {
        .tab, .close => |idx| {
            if (idx < app.docs.items.len) {
                const id = app.docs.items[idx].id;
                if (id == close_id) lifecycle_workspace.closeDocById(app, id, false) catch {};
            }
        },
        else => {},
    }
}

pub fn clearPointerPress(app: *App) void {
    if (app.dragging_divider_id != null or app.dragging_sidebar_edge) {
        app.dragging_divider_id = null;
        app.dragging_sidebar_edge = false;
        ui_layout.resizeTerminalPanes(app);
    }
    app.selecting_editor = false;
    app.selecting_terminal_pane = null;
    app.terminal_mouse_captured_pane = null;
    app.pressed_sidebar_btn = null;
    app.middle_pressed_tab_doc = null;
    app.terminal_link_press = null;
    if (app.terminal_press != null) {
        app.terminal_press = null;
        platform.c.sweep_window_invalidate();
    }
    if (app.scrollbars.dragging != .none) {
        app.scrollbars.dragging = .none;
        platform.c.sweep_window_request_animation_frame();
        platform.c.sweep_window_invalidate();
    }
    if (app.tab_bar.clearPress()) {
        platform.c.sweep_window_invalidate();
    }
}

pub fn onCancelInput(ctx: ?*anyopaque) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    defer lifecycle_workspace.resumeWorkspaceIndex(app);
    app.editor_chord_deadline = null;
    app.column_selection = null;
    ui_lsp.dismissCompletion(app);
    clearPointerPress(app);
    app.context_menu.close();
    lifecycle_terminal.setTerminalHover(app, null);
    lifecycle_terminal.setTerminalPaneHover(app, null);
    lifecycle_terminal.clearTerminalLinkHover(app);
    ui_layout.dismissTabPath(app);
    ui_layout.dismissPointerTooltip(app);
    if (app.tab_bar.setHover(.none)) platform.c.sweep_window_invalidate();
}

pub fn openFocusedContextMenu(app: *App) void {
    const m = app.settings.metrics();
    if (app.sidebar_focused and app.tree.root_path != null) {
        const anchor = m.titlebar_height;
        if (app.sidebar_selection.primary) |idx| {
            if (idx < app.tree.nodes.items.len) {
                const row = std.mem.indexOfScalar(usize, app.tree.visible_indices.items, idx);
                const y = if (row) |i| anchor + @as(f32, @floatFromInt(i + 1)) * 24 - app.sidebar_scroll else anchor;
                ui_menus.openSidebarContextMenu(app, 20, std.math.clamp(y, anchor, @max(anchor, app.client_h - 8)), idx);
                return;
            }
        }
        ui_menus.openSidebarContextMenu(app, 20, anchor, null);
        return;
    }
    const leaf = app.panes.focusedLeaf() orelse return;
    if (leaf.kind == .terminal) {
        ui_menus.openTerminalContextMenu(app, leaf.bounds.x + app_mod.terminal_pad_x, leaf.bounds.y + app_mod.terminal_pad_y);
        return;
    }
    const doc = ui_layout.docForLeaf(app, leaf) orelse return;
    const vp = ui_layout.editorViewportRect(app, leaf);
    const view = ui_layout.editorView(app, doc, vp);
    const point = view.pointAt(doc.cursors.primarySelection().head, app.gpa, &app.line_buf);
    ui_menus.openEditorContextMenu(
        app,
        std.math.clamp(point.x, view.code_x, @max(view.code_x, vp.x + vp.width - 8)),
        std.math.clamp(point.y + view.cell_h, vp.y + 4, @max(vp.y + 4, vp.y + vp.height - 8)),
    );
}

fn finishTitlebarClick(app: *App, x: f32, y: f32) void {
    const pressed = app.tab_bar.pressed;
    if (pressed == .none) return;
    ui_layout.updateTabLayout(app);
    const over = app.tab_bar.hitTest(x, y);
    const close_id = app.tab_bar.pressed_doc;
    clearPointerPress(app);
    if (!std.meta.eql(over, pressed)) return;
    switch (over) {
        .close => |idx| {
            if (idx < app.docs.items.len) {
                const id = app.docs.items[idx].id;
                if (close_id == id) lifecycle_workspace.closeDocById(app, id, false) catch {};
            }
        },
        .new_tab => ui_commands.executeCommand(app, .new_file),
        else => {},
    }
}

fn openPointerContextMenu(app: *App, x: f32, y: f32) void {
    const m = app.settings.metrics();
    if (y < m.titlebar_height and x >= ui_layout.effectiveSidebarWidth(app)) {
        ui_sidebar.cancelSidebarInline(app);
        ui_layout.updateTabLayout(app);
        switch (app.tab_bar.hitTest(x, y)) {
            .tab, .close => |idx| {
                if (idx < app.docs.items.len) ui_menus.openTabContextMenu(app, x, y, app.docs.items[idx].id);
            },
            else => {},
        }
        return;
    }
    if (ui_layout.effectiveSidebarWidth(app) > 10 and ui_layout.sidebarRect(app).contains(x, y) and app.tree.root_path != null) {
        const vis_row_opt = if (y >= m.titlebar_height) sidebarVisibleRowAt(app, y) else null;
        ui_sidebar.cancelSidebarInline(app);
        if (vis_row_opt) |row| {
            if (row < app.tree.visible_indices.items.len) {
                const node_idx = app.tree.visible_indices.items[row];
                app.sidebar_focused = true;
                if (!app.sidebar_selection.contains(node_idx)) {
                    ui_sidebar.setSingleSidebarSelection(app, node_idx);
                }
                platform.c.sweep_window_invalidate();
                ui_menus.openSidebarContextMenu(app, x, y, node_idx);
                return;
            }
        }
        ui_menus.openSidebarContextMenu(app, x, y, null);
        return;
    }
    ui_sidebar.cancelSidebarInline(app);
    const id = app.panes.hitTestPane(x, y) orelse return;
    const leaf = app.panes.findLeaf(id) orelse return;
    app.sidebar_focused = false;
    app.panes.focused_pane_id = id;
    if (leaf.kind == .terminal) {
        ui_menus.openTerminalContextMenu(app, x, y);
    } else if (ui_layout.docForLeaf(app, leaf)) |doc| {
        if (ui_layout.editorViewportRect(app, leaf).contains(x, y)) {
            const offset = editorOffsetAt(app, doc, leaf, x, y);
            for (doc.cursors.items.items) |selection| {
                if (offset >= selection.start() and offset < selection.end()) break;
            } else {
                doc.cursors.setSingle(app.gpa, Selection.caret(offset)) catch {};
                ui_layout.resetCursorBlink(app);
            }
        }
        ui_layout.updateWindowTitle(app);
        ui_menus.openEditorContextMenu(app, x, y);
    }
}

fn handleCompletionMouseButton(app: *App, down: bool, x: f32, y: f32) bool {
    if (!down and app.completion_pressed != null) {
        const pressed = app.completion_pressed.?;
        app.completion_pressed = null;
        if (app.completion_popup) |popup| {
            if (popup.rowAt(x, y)) |row| {
                if (popup.first + row == pressed) {
                    if (ui_lsp.completionEditor(app)) |doc| {
                        app.lsp.selected = pressed;
                        ui_lsp.acceptCompletion(app, doc);
                    }
                }
            }
        }
        platform.c.sweep_window_invalidate();
        return true;
    }
    if (down) {
        if (app.completion_popup) |popup| {
            if (popup.bounds.contains(x, y)) {
                if (popup.rowAt(x, y)) |row| {
                    const idx = popup.first + row;
                    app.completion_pressed = idx;
                    if (app.lsp.selected != idx) {
                        app.lsp.selected = idx;
                        app.lsp.resolveSelected(app.gpa);
                    }
                } else {
                    app.completion_pressed = null;
                }
                platform.c.sweep_window_invalidate();
                return true;
            }
            if (popup.containsAny(x, y)) return true;
        }
    }
    return false;
}

fn terminalMouseButton(btn: u32) ghostty_api.c.GhosttyMouseButton {
    return switch (btn) {
        0 => ghostty_api.c.GHOSTTY_MOUSE_BUTTON_LEFT,
        1 => ghostty_api.c.GHOSTTY_MOUSE_BUTTON_RIGHT,
        2 => ghostty_api.c.GHOSTTY_MOUSE_BUTTON_MIDDLE,
        else => ghostty_api.c.GHOSTTY_MOUSE_BUTTON_UNKNOWN,
    };
}

fn forwardTerminalMouseButton(app: *App, leaf: *const PaneSlot, btn: u32, action: ghostty_api.c.GhosttyMouseAction, x: f32, y: f32, mods: u32) bool {
    if (leaf.kind != .terminal) return false;
    const term = app.findTerminal(leaf.terminal_id orelse return false) orelse return false;
    if (term.starting or !term.isMouseTracking()) return false;
    const pos = lifecycle_terminal.terminalCellAt(app, leaf, term, x, y, true) orelse return false;
    const w: u32 = @intFromFloat(@max(1.0, leaf.bounds.width * (app.dpi / 96.0)));
    const h: u32 = @intFromFloat(@max(1.0, leaf.bounds.height * (app.dpi / 96.0)));
    const px: u32 = @intFromFloat(@max(0.0, app_mod.terminal_pad_x * (app.dpi / 96.0)));
    const py: u32 = @intFromFloat(@max(0.0, app_mod.terminal_pad_y * (app.dpi / 96.0)));
    return term.sendMouseEvent(action, terminalMouseButton(btn), mods, action == ghostty_api.c.GHOSTTY_MOUSE_ACTION_PRESS, pos.local_x, pos.local_y, w, h, px, py);
}

fn handleLeftRelease(app: *App, x: f32, y: f32, mods: u32) void {
    if (app.terminal_mouse_captured_pane) |pid| {
        if (app.panes.findLeaf(pid)) |leaf| {
            _ = forwardTerminalMouseButton(app, leaf, app.terminal_mouse_button, ghostty_api.c.GHOSTTY_MOUSE_ACTION_RELEASE, x, y, mods);
        }
        clearPointerPress(app);
        return;
    }
    if (app.selecting_terminal_pane) |pid| {
        var did_drag = false;
        if (app.panes.findLeaf(pid)) |leaf| {
            if (leaf.kind == .terminal) {
                if (app.findTerminal(leaf.terminal_id orelse 0)) |term| {
                    const cell_opt = lifecycle_terminal.terminalCellAt(app, leaf, term, x, y, false);
                    did_drag = term.endSelectionGesture(
                        if (cell_opt) |c| c.col else null,
                        if (cell_opt) |c| c.row else null,
                    );
                }
            }
        }
        const pressed_link = app.terminal_link_press;
        clearPointerPress(app);
        if (!did_drag) {
            if (pressed_link) |pressed| {
                const pane = if (app.panes.hitTestPane(x, y)) |id| app.panes.findLeaf(id) else null;
                const over = lifecycle_terminal.updateTerminalLinkHover(app, pane, x, y);
                if (std.meta.eql(over, @as(?TerminalLinkHit, pressed))) {
                    if (!platform.c.sweep_open_web_url(&app.terminal_link_uri, pressed.link.uri_len)) {
                        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Could not open link", "Check your default browser.");
                    }
                }
            }
        }
        platform.c.sweep_window_invalidate();
        return;
    }
    if (app.terminal_link_press) |pressed| {
        clearPointerPress(app);
        const pane = if (app.panes.hitTestPane(x, y)) |id| app.panes.findLeaf(id) else null;
        const over = lifecycle_terminal.updateTerminalLinkHover(app, pane, x, y);
        if (std.meta.eql(over, @as(?TerminalLinkHit, pressed))) {
            if (!platform.c.sweep_open_web_url(&app.terminal_link_uri, pressed.link.uri_len)) {
                ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Could not open link", "Check your default browser.");
            }
        }
        platform.c.sweep_window_invalidate();
        return;
    }
    if (app.terminal_press) |pressed| {
        clearPointerPress(app);
        if (std.meta.eql(lifecycle_terminal.hitTerminalButton(app, x, y), @as(?TerminalButtonHit, pressed))) {
            switch (pressed.button) {
                .profiles => {
                    app.panes.focused_pane_id = pressed.pane_id;
                    ui_menus.openShellMenu(app, false);
                },
                .kill => {
                    lifecycle_terminal.setTerminalHover(app, null);
                    lifecycle_terminal.killTerminalPane(app, pressed.pane_id);
                },
                .close => {
                    lifecycle_terminal.setTerminalHover(app, null);
                    lifecycle_terminal.hideTerminalPane(app, pressed.pane_id);
                },
            }
        }
        return;
    }
    finishTitlebarClick(app, x, y);
    finishSidebarClick(app, x, y);
    clearPointerPress(app);
}

fn isInsideActiveSidebarInline(app: *const App, x: f32, y: f32) bool {
    const m = app.settings.metrics();
    if (!ui_layout.sidebarRect(app).contains(x, y) or y < m.titlebar_height) return false;
    const rel_y = y - m.titlebar_height + app.sidebar_scroll;
    if (rel_y < 0) return false;
    const vis_row: usize = @intFromFloat(@floor(rel_y / 24.0));
    if (app.sidebar_inline_kind == .rename) {
        if (app.sidebar_inline_target_node) |tn| {
            return vis_row < app.tree.visible_indices.items.len and app.tree.visible_indices.items[vis_row] == tn;
        }
        return false;
    }
    return vis_row == app.sidebar_inline_insert_vis_idx;
}

fn seedSidebarSelectionFromActive(app: *App) void {
    if (app.sidebar_focused) return;
    if (ui_sidebar.activeSidebarNode(app)) |active| {
        if (active < app.tree.nodes.items.len and app.tree.isNodeVisible(app.tree.nodes.items[active])) {
            app.sidebar_selection.setSingle(app.gpa, active) catch {};
            return;
        }
    }
    app.sidebar_selection.clear();
}

fn handleSidebarMouseDown(app: *App, clicks: u32, x: f32, y: f32, mods: u32) void {
    if (hitSidebarAction(app, x, y)) |hit| {
        app.pressed_sidebar_btn = hit;
        platform.c.sweep_window_invalidate();
        return;
    }
    if (app.tree.root_path == null) return;

    const ctrl = (mods & platform.c.SWEEP_MOD_CTRL) != 0;
    const shift = (mods & platform.c.SWEEP_MOD_SHIFT) != 0;

    const vis_i = sidebarVisibleRowAt(app, y) orelse {
        app.sidebar_focused = true;
        if (!ctrl and !shift) app.sidebar_selection.clear();
        platform.c.sweep_window_invalidate();
        return;
    };
    if (vis_i >= app.tree.visible_indices.items.len) {
        app.sidebar_focused = true;
        if (!ctrl and !shift) app.sidebar_selection.clear();
        platform.c.sweep_window_invalidate();
        return;
    }
    const node_idx = app.tree.visible_indices.items[vis_i];
    const node = app.tree.nodes.items[node_idx];
    if (shift) {
        seedSidebarSelectionFromActive(app);
        app.sidebar_focused = true;
        app.sidebar_selection.selectRange(app.gpa, &app.tree, node_idx, ctrl) catch {};
        platform.c.sweep_window_invalidate();
        return;
    }
    if (ctrl) {
        seedSidebarSelectionFromActive(app);
        app.sidebar_focused = true;
        app.sidebar_selection.toggle(app.gpa, node_idx) catch {};
        platform.c.sweep_window_invalidate();
        return;
    }
    app.sidebar_focused = true;
    app.sidebar_selection.setSingle(app.gpa, node_idx) catch {};
    if (node.is_dir) {
        app.last_toggled_dir_idx = node_idx;
        app.dir_expand_start_ms = platform.timeMs();
        app.tree.toggleDir(app.gpa, node_idx) catch {};
        app.sidebar_selection.pruneHidden(app.gpa, &app.tree) catch {};
        if (platform.c.sweep_animations_enabled()) {
            platform.c.sweep_window_request_animation_frame();
        }
        platform.c.sweep_window_invalidate();
    } else {
        lifecycle_workspace.openFile(app, node.full_path) catch {};
        if (clicks < 2) {
            app.sidebar_focused = true;
            lifecycle_terminal.syncTerminalFocus(app);
            platform.c.sweep_window_invalidate();
        }
    }
}

fn handleEditorMouseDown(app: *App, leaf: *const PaneSlot, clicks: u32, x: f32, y: f32, mods: u32) void {
    const doc = ui_layout.docForLeaf(app, leaf) orelse return;
    const off = editorOffsetAt(app, doc, leaf, x, y);
    ui_layout.rememberCursor(app, doc);
    if (clicks >= 3) {
        const line_idx = doc.table.offsetToLineCol(off).line;
        doc.cursors.selectLineAt(app.gpa, &doc.table, line_idx) catch {};
    } else if (clicks == 2) {
        doc.cursors.selectWordAt(app.gpa, &doc.table, off) catch {};
    } else if ((mods & platform.c.SWEEP_MOD_ALT) != 0) {
        doc.cursors.addCursor(app.gpa, Selection.caret(off)) catch {};
    } else if ((mods & platform.c.SWEEP_MOD_CTRL) != 0 and (mods & platform.c.SWEEP_MOD_SHIFT) == 0) {
        doc.cursors.setSingle(app.gpa, Selection.caret(off)) catch {};
        if (app.lsp_enabled and lsp_mod.supports(doc.path orelse "")) {
            app.lsp.requestDefinition(app.gpa, doc, app.tree.root_path, off, true);
        }
    } else if ((mods & platform.c.SWEEP_MOD_SHIFT) != 0) {
        const anchor = doc.cursors.primarySelection().anchor;
        doc.cursors.setSingle(app.gpa, .{ .anchor = anchor, .head = off }) catch {};
    } else {
        doc.cursors.setSingle(app.gpa, Selection.caret(off)) catch {};
        app.selecting_editor = true;
    }
    ui_layout.resetCursorBlink(app);
}

pub fn onMouseButton(ctx: ?*anyopaque, btn: u32, down: bool, clicks: u32, x: f32, y: f32, mods: u32) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    defer lifecycle_workspace.resumeWorkspaceIndex(app);
    if (down) {
        ui_layout.dismissTabPath(app);
        ui_layout.dismissPointerTooltip(app);
    }
    if (btn == 0 and handleCompletionMouseButton(app, down, x, y)) return;
    if (down) {
        ui_lsp.dismissCompletion(app);
        ui_lsp.clearHover(app);
    }
    const m = app.settings.metrics();

    const shift_mod = (mods & platform.c.SWEEP_MOD_SHIFT) != 0;
    if (btn == 1) {
        if (down) {
            if (!shift_mod) {
                if (app.panes.hitTestPane(x, y)) |pid| {
                    if (app.panes.findLeaf(pid)) |leaf| {
                        if (leaf.kind == .terminal and lifecycle_terminal.terminalButtonAt(leaf, x, y) == null) {
                            app.sidebar_focused = false;
                            app.panes.focused_pane_id = pid;
                            lifecycle_terminal.syncTerminalFocus(app);
                            if (forwardTerminalMouseButton(app, leaf, 1, ghostty_api.c.GHOSTTY_MOUSE_ACTION_PRESS, x, y, mods)) {
                                app.terminal_mouse_captured_pane = pid;
                                app.terminal_mouse_button = 1;
                                platform.c.sweep_window_invalidate();
                                return;
                            }
                        }
                    }
                }
            }
        } else {
            if (app.terminal_mouse_captured_pane) |pid| {
                if (app.terminal_mouse_button == 1) {
                    if (app.panes.findLeaf(pid)) |leaf| {
                        _ = forwardTerminalMouseButton(app, leaf, 1, ghostty_api.c.GHOSTTY_MOUSE_ACTION_RELEASE, x, y, mods);
                    }
                    app.terminal_mouse_captured_pane = null;
                    return;
                }
            }
            if (!app.context_menu.contains(x, y)) {
                app.context_menu.close();
                openPointerContextMenu(app, x, y);
            }
        }
        return;
    }
    if (app.context_menu.is_open) {
        if (down) {
            if (app.context_menu.contains(x, y)) {
                app.context_menu.handleMouseDown(btn, x, y);
            } else {
                app.context_menu.close();
            }
        } else if (app.context_menu.handleMouseUp(btn, x, y)) |act| {
            ui_menus.executeContextMenuAction(app, act);
        }
        return;
    }
    if (!down) {
        if (btn == 0) {
            handleLeftRelease(app, x, y, mods);
        } else if (btn == 2) {
            if (app.terminal_mouse_captured_pane) |pid| {
                if (app.terminal_mouse_button == 2) {
                    if (app.panes.findLeaf(pid)) |leaf| {
                        _ = forwardTerminalMouseButton(app, leaf, 2, ghostty_api.c.GHOSTTY_MOUSE_ACTION_RELEASE, x, y, mods);
                    }
                    app.terminal_mouse_captured_pane = null;
                    return;
                }
            }
            finishMiddleTabClick(app, x, y);
        }
        return;
    }

    // Middle-click tab closes on release, or pastes/forwards in terminal panes
    if (btn == 2) {
        if (y < m.titlebar_height) {
            ui_sidebar.cancelSidebarInline(app);
            ui_layout.updateTabLayout(app);
            switch (app.tab_bar.hitTest(x, y)) {
                .tab, .close => |idx| {
                    app.middle_pressed_tab_doc = if (idx < app.docs.items.len) app.docs.items[idx].id else null;
                },
                else => app.middle_pressed_tab_doc = null,
            }
            return;
        }
        if (app.panes.hitTestPane(x, y)) |pid| {
            if (app.panes.findLeaf(pid)) |leaf| {
                if (leaf.kind == .terminal) {
                    app.sidebar_focused = false;
                    app.panes.focused_pane_id = pid;
                    lifecycle_terminal.syncTerminalFocus(app);
                    if (!shift_mod and forwardTerminalMouseButton(app, leaf, 2, ghostty_api.c.GHOSTTY_MOUSE_ACTION_PRESS, x, y, mods)) {
                        app.terminal_mouse_captured_pane = pid;
                        app.terminal_mouse_button = 2;
                    } else {
                        platform.c.sweep_window_paste_clipboard();
                    }
                    platform.c.sweep_window_invalidate();
                }
            }
        }
        return;
    }
    if (btn != 0) return;

    if (app.sidebar_inline_kind != .none) {
        if (ui_layout.scrollbarHitAt(app, x, y)) |sb| {
            if (sb.target == .sidebar_v) {
                ui_layout.beginScrollbarInteraction(app, sb);
                return;
            }
        }
        if (isInsideActiveSidebarInline(app, x, y)) return;
        const inserting = app.sidebar_inline_kind != .rename;
        ui_sidebar.cancelSidebarInline(app);
        // The inserted row changes hit-testing when it disappears.
        if (inserting and y >= m.titlebar_height and ui_layout.sidebarRect(app).contains(x, y)) return;
    }

    const sb_w = ui_layout.effectiveSidebarWidth(app);
    const on_sidebar_edge = app.settings.show_sidebar and sb_w > 10.0 and @abs(x - sb_w) <= 4.0;
    const in_sidebar = sb_w > 10.0 and ui_layout.sidebarRect(app).contains(x, y);

    // Titlebar hits
    if (y < m.titlebar_height and !on_sidebar_edge and !in_sidebar) {
        app.sidebar_focused = false;
        ui_layout.updateTabLayout(app);
        const hit = app.tab_bar.hitTest(x, y);
        switch (hit) {
            .tab => |idx| {
                if (idx < app.docs.items.len) {
                    app.tab_bar.beginDrag(app.docs.items[idx].id, idx, x);
                    ui_layout.selectTab(app, idx);
                }
            },
            .close => |idx| {
                if (idx < app.docs.items.len) {
                    app.tab_bar.pressed = hit;
                    app.tab_bar.pressed_doc = app.docs.items[idx].id;
                    _ = app.tab_bar.setHover(hit);
                    platform.c.sweep_window_invalidate();
                }
            },
            .new_tab => {
                app.tab_bar.pressed = .new_tab;
                app.tab_bar.pressed_doc = null;
                _ = app.tab_bar.setHover(.new_tab);
                platform.c.sweep_window_invalidate();
            },
            .none => {},
        }
        return;
    }

    // Scrollbar thumb / track hit-testing (before sidebar rows or editor selection),
    // after terminal floating action pill so pill buttons always win.
    if (lifecycle_terminal.hitTerminalButton(app, x, y)) |hit| {
        app.sidebar_focused = false;
        lifecycle_terminal.syncTerminalFocus(app);
        app.terminal_press = hit;
        app.terminal_hover = hit;
        platform.c.sweep_window_invalidate();
        return;
    }
    if (ui_layout.scrollbarHitAt(app, x, y)) |sb| {
        ui_layout.beginScrollbarInteraction(app, sb);
        return;
    }

    // Sidebar edge drag & sidebar clicks
    if (on_sidebar_edge) {
        app.dragging_sidebar_edge = true;
        return;
    }
    if (in_sidebar) {
        handleSidebarMouseDown(app, clicks, x, y, mods);
        return;
    }

    app.sidebar_focused = false;
    lifecycle_terminal.syncTerminalFocus(app);
    app.editor_chord_deadline = null;
    app.column_selection = null;

    if (app.panes.hitTestDivider(x, y, 4.0)) |bid| {
        app.dragging_divider_id = bid;
        return;
    }

    if (app.panes.hitTestPane(x, y)) |pid| {
        app.panes.focused_pane_id = pid;
        lifecycle_terminal.syncTerminalFocus(app);
        lifecycle_startup.scheduleSession(app);
        const leaf = app.panes.findLeaf(pid) orelse return;
        if (leaf.kind == .terminal) {
            if (leaf.terminal_id) |tid| {
                if (app.findTerminal(tid)) |term| {
                    if (!term.starting) {
                        if (!shift_mod and term.isMouseTracking()) {
                            if (forwardTerminalMouseButton(app, leaf, 0, ghostty_api.c.GHOSTTY_MOUSE_ACTION_PRESS, x, y, mods)) {
                                app.terminal_mouse_captured_pane = pid;
                                app.terminal_mouse_button = 0;
                            }
                        } else {
                            if (clicks == 1) {
                                app.terminal_link_press = lifecycle_terminal.updateTerminalLinkHover(app, leaf, x, y);
                            } else {
                                app.terminal_link_press = null;
                            }
                            if (lifecycle_terminal.terminalCellAt(app, leaf, term, x, y, true)) |pos| {
                                const time_ns: u64 = @intFromFloat(@max(0.0, platform.timeMs() * 1_000_000.0));
                                term.beginSelectionGesture(pos.col, pos.row, pos.local_x, pos.local_y, time_ns, shift_mod);
                                app.selecting_terminal_pane = pid;
                                app.terminal_drag_x = x;
                                app.terminal_drag_y = y;
                                app.terminal_drag_alt = (mods & platform.c.SWEEP_MOD_ALT) != 0;
                            }
                        }
                    }
                }
            }
        } else if (leaf.kind == .editor) {
            handleEditorMouseDown(app, leaf, clicks, x, y, mods);
        }
        platform.c.sweep_window_invalidate();
    }
}

fn handleActiveDrag(app: *App, x: f32, y: f32, mods: u32) ?u32 {
    if (app.scrollbars.dragging != .none) {
        if (ui_layout.scrollInfoFor(app, app.scrollbars.dragging)) |info| {
            const pos = if (info.o == .vertical) y else x;
            const val = scrollbar_mod.pointerToScroll(info.m, info.o, pos, app.scrollbars.drag_grab_offset);
            ui_layout.setScrollForTarget(app, app.scrollbars.dragging, val, .absolute);
            app.scrollbars.notifyScroll(platform.tickMs());
            platform.c.sweep_window_invalidate();
        }
        return platform.c.SWEEP_CURSOR_ARROW;
    }
    if (app.tab_bar.drag_id != null) {
        ui_layout.updateTabLayout(app);
        if (app.tab_bar.dragMove(app.docs.items, x, platform.c.sweep_animations_enabled())) {
            lifecycle_startup.scheduleSession(app);
            platform.c.sweep_window_invalidate();
        }
        return platform.c.SWEEP_CURSOR_ARROW;
    }
    if (app.dragging_sidebar_edge) {
        app.settings.sidebar_width = std.math.clamp(x, 140.0, 480.0);
        app.sidebar_anim_width = app.settings.sidebar_width;
        app.sidebar_anim_active = false;
        ui_layout.layoutWorkspaceImpl(app, false);
        platform.c.sweep_window_invalidate();
        return platform.c.SWEEP_CURSOR_SIZE_WE;
    }
    if (app.dragging_divider_id) |bid| {
        if (app.panes.dragDivider(bid, x, y, app.settings.metrics().pane_gap)) |axis| {
            lifecycle_startup.scheduleSession(app);
            ui_layout.layoutWorkspaceImpl(app, false);
            platform.c.sweep_window_invalidate();
            return if (axis == .horizontal) platform.c.SWEEP_CURSOR_SIZE_WE else platform.c.SWEEP_CURSOR_SIZE_NS;
        }
    }
    if (app.terminal_mouse_captured_pane) |pid| {
        if (app.panes.findLeaf(pid)) |leaf| {
            if (leaf.kind == .terminal) {
                if (app.findTerminal(leaf.terminal_id orelse 0)) |term| {
                    if (lifecycle_terminal.terminalCellAt(app, leaf, term, x, y, true)) |pos| {
                        const w: u32 = @intFromFloat(@max(1.0, leaf.bounds.width * (app.dpi / 96.0)));
                        const h: u32 = @intFromFloat(@max(1.0, leaf.bounds.height * (app.dpi / 96.0)));
                        const px: u32 = @intFromFloat(@max(0.0, app_mod.terminal_pad_x * (app.dpi / 96.0)));
                        const py: u32 = @intFromFloat(@max(0.0, app_mod.terminal_pad_y * (app.dpi / 96.0)));
                        _ = term.sendMouseEvent(ghostty_api.c.GHOSTTY_MOUSE_ACTION_MOTION, terminalMouseButton(app.terminal_mouse_button), mods, true, pos.local_x, pos.local_y, w, h, px, py);
                    }
                }
            }
        }
        return platform.c.SWEEP_CURSOR_ARROW;
    }
    if (app.selecting_terminal_pane) |pid| {
        if (app.panes.findLeaf(pid)) |leaf| {
            if (leaf.kind == .terminal) {
                if (app.findTerminal(leaf.terminal_id orelse 0)) |term| {
                    app.terminal_drag_x = x;
                    app.terminal_drag_y = y;
                    app.terminal_drag_alt = (mods & platform.c.SWEEP_MOD_ALT) != 0;
                    if (lifecycle_terminal.terminalCellAt(app, leaf, term, x, y, true)) |pos| {
                        const screen_h: u32 = @intFromFloat(@max(1.0, leaf.bounds.height * (app.dpi / 96.0)));
                        const pad_left: u32 = @intFromFloat(@max(0.0, app_mod.terminal_pad_x * (app.dpi / 96.0)));
                        term.dragSelectionGesture(pos.col, pos.row, pos.local_x, pos.local_y, app.terminal_drag_alt, screen_h, pad_left);
                        if (term.autoscrollDirection() != ghostty_api.c.GHOSTTY_SELECTION_GESTURE_AUTOSCROLL_NONE) {
                            platform.c.sweep_window_request_animation_frame();
                        }
                        platform.c.sweep_window_invalidate();
                    }
                }
            }
        }
        return platform.c.SWEEP_CURSOR_IBEAM;
    }
    if (app.selecting_editor) {
        if (app.panes.focusedLeaf()) |leaf| {
            if (leaf.kind == .editor) {
                const doc = ui_layout.docForLeaf(app, leaf) orelse return platform.c.SWEEP_CURSOR_IBEAM;
                const off = editorOffsetAt(app, doc, leaf, x, y);
                const anchor = doc.cursors.primarySelection().anchor;
                doc.cursors.setSingle(app.gpa, .{ .anchor = anchor, .head = off }) catch {};
                platform.c.sweep_window_invalidate();
            }
        }
        return platform.c.SWEEP_CURSOR_IBEAM;
    }
    return null;
}

fn updateChromeHover(app: *App, x: f32, y: f32, sb_w: f32) scrollbar_mod.Target {
    const m = app.settings.metrics();
    var tab_hit: tab_bar_mod.Hit = .none;
    if (y >= 0 and y < m.titlebar_height) {
        ui_layout.updateTabLayout(app);
        tab_hit = app.tab_bar.hitTest(x, y);
    }

    var new_sb_row: ?usize = null;
    var new_sb_action: ?SidebarActionKind = null;
    if (sb_w > 10.0 and ui_layout.sidebarRect(app).contains(x, y)) {
        if (app.tree.root_path == null or y < m.titlebar_height) {
            if (hitSidebarAction(app, x, y)) |hit| new_sb_action = hit.kind;
        } else if (sidebarVisibleRowAt(app, y)) |vis_i| {
            if (vis_i < app.tree.visible_indices.items.len) {
                new_sb_row = vis_i;
                const node = app.tree.nodes.items[app.tree.visible_indices.items[vis_i]];
                new_sb_action = rowActionAt(x, sb_w, @max(app.settings.sidebar_width, 140.0), node.is_dir);
            }
        }
    }

    var hover_dirty = false;
    if (app.tab_bar.setHover(tab_hit)) hover_dirty = true;
    if (app.tab_bar.updatePathHover(app.docs.items, tab_hit, platform.tickMs())) {
        ui_lsp.rescheduleLspWake(app);
        if (app.tab_bar.path_visible != null) {
            if (!platform.c.sweep_animations_enabled()) _ = app.tab_bar.tickPath(0, false);
            platform.c.sweep_window_request_animation_frame();
            hover_dirty = true;
        }
    }
    const sb_target = if (ui_layout.scrollbarHitAt(app, x, y)) |sb| sb.target else scrollbar_mod.Target.none;
    if (app.scrollbars.setHovered(sb_target, platform.tickMs())) {
        hover_dirty = true;
        platform.c.sweep_window_request_animation_frame();
    }
    if (new_sb_row != app.hovered_sidebar_row) {
        app.hovered_sidebar_row = new_sb_row;
        app.sidebar_hover_alpha = if (new_sb_row != null and platform.c.sweep_animations_enabled()) 0.25 else if (new_sb_row != null) 1.0 else 0.0;
        if (new_sb_row != null and platform.c.sweep_animations_enabled()) {
            platform.c.sweep_window_request_animation_frame();
        }
        hover_dirty = true;
    }
    if (new_sb_action != app.hovered_sidebar_action) {
        app.hovered_sidebar_action = new_sb_action;
        hover_dirty = true;
    }
    if (hover_dirty) platform.c.sweep_window_invalidate();
    return sb_target;
}

fn updateEditorHover(app: *App, leaf: *const PaneSlot, x: f32, y: f32, mods: u32) u32 {
    if (app.lsp_enabled and app.completion_popup == null and (app.active_dialog == .none or app.active_dialog == .find_replace) and !app.selecting_editor) {
        if (app.hover_bounds) |hb| {
            if (hb.contains(x, y)) return platform.c.SWEEP_CURSOR_ARROW;
        }
        if (ui_layout.docForLeaf(app, leaf)) |doc| {
            const off = editorOffsetAt(app, doc, leaf, x, y);
            if ((mods & platform.c.SWEEP_MOD_CTRL) != 0) {
                return platform.c.SWEEP_CURSOR_HAND;
            }
            if (app.hover_dwell_doc_id != doc.id or app.hover_dwell_offset != off) {
                const keep_existing = if (app.lsp.hoverFor(doc)) |hi|
                    (off >= hi.range.start and off <= hi.range.end)
                else
                    false;
                if (!keep_existing and app.hover_active_offset != off) {
                    ui_lsp.clearHover(app);
                    app.hover_dwell_doc_id = doc.id;
                    app.hover_dwell_offset = off;
                    const dwell_ms: i64 = if (app.lsp.hasDiagnosticAt(doc, off)) 90 else 380;
                    app.hover_dwell_deadline = platform.tickMs() + dwell_ms;
                    ui_lsp.rescheduleLspWake(app);
                }
            }
        }
    }
    return platform.c.SWEEP_CURSOR_IBEAM;
}

pub fn onMouseMove(ctx: ?*anyopaque, x: f32, y: f32, mods: u32) callconv(.c) u32 {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (app.completion_popup) |popup| {
        const hover = if (popup.rowAt(x, y)) |row| popup.first + row else null;
        if (app.completion_hover != hover) {
            app.completion_hover = hover;
            platform.c.sweep_window_invalidate();
        }
        if (popup.containsAny(x, y)) {
            lifecycle_terminal.clearTerminalLinkHover(app);
            ui_layout.dismissPointerTooltip(app);
            return platform.c.SWEEP_CURSOR_ARROW;
        }
    }
    if (app.context_menu.handleMouseMove(x, y)) {
        lifecycle_terminal.setTerminalHover(app, null);
        lifecycle_terminal.setTerminalPaneHover(app, null);
        lifecycle_terminal.clearTerminalLinkHover(app);
        ui_layout.dismissPointerTooltip(app);
        return platform.c.SWEEP_CURSOR_ARROW;
    }
    if (handleActiveDrag(app, x, y, mods)) |cursor| {
        ui_layout.dismissPointerTooltip(app);
        return cursor;
    }

    const sb_w = ui_layout.effectiveSidebarWidth(app);
    const sb_target = updateChromeHover(app, x, y, sb_w);

    const pane = if (app.panes.hitTestPane(x, y)) |id| app.panes.findLeaf(id) else null;
    lifecycle_terminal.setTerminalPaneHover(app, if (pane) |leaf| (if (leaf.kind == .terminal) leaf.id else null) else null);
    const in_term_pill = if (pane) |leaf| (leaf.kind == .terminal and if (app_mod.TerminalButton.pillBounds(leaf.bounds)) |p| p.contains(x, y) else false) else false;
    const terminal_hit = if (pane) |leaf| lifecycle_terminal.terminalButtonAt(leaf, x, y) else null;
    lifecycle_terminal.setTerminalHover(app, terminal_hit);
    const over_link = lifecycle_terminal.updateTerminalLinkHover(app, if (!in_term_pill and app.terminal_press == null) pane else null, x, y);
    ui_layout.syncPointerTooltip(app);
    if (in_term_pill or terminal_hit != null or app.terminal_press != null) return platform.c.SWEEP_CURSOR_ARROW;

    if (sb_target != .none) return platform.c.SWEEP_CURSOR_ARROW;

    if (app.settings.show_sidebar and sb_w > 10.0 and @abs(x - sb_w) <= 4.0) {
        return platform.c.SWEEP_CURSOR_SIZE_WE;
    }
    if (app.panes.hitTestDivider(x, y, 4.0)) |bid| {
        if (app.panes.findBranch(bid)) |branch| {
            return if (branch.kind.branch.axis == .horizontal) platform.c.SWEEP_CURSOR_SIZE_WE else platform.c.SWEEP_CURSOR_SIZE_NS;
        }
    }
    if (over_link != null) return platform.c.SWEEP_CURSOR_HAND;

    if (pane) |leaf| {
        if (leaf.kind == .terminal) {
            if (leaf.terminal_id) |tid| {
                if (app.findTerminal(tid)) |term| {
                    if (!term.starting and term.isMouseTracking() and (mods & platform.c.SWEEP_MOD_SHIFT) == 0) {
                        if (lifecycle_terminal.terminalCellAt(app, leaf, term, x, y, true)) |pos| {
                            const w: u32 = @intFromFloat(@max(1.0, leaf.bounds.width * (app.dpi / 96.0)));
                            const h: u32 = @intFromFloat(@max(1.0, leaf.bounds.height * (app.dpi / 96.0)));
                            const px: u32 = @intFromFloat(@max(0.0, app_mod.terminal_pad_x * (app.dpi / 96.0)));
                            const py: u32 = @intFromFloat(@max(0.0, app_mod.terminal_pad_y * (app.dpi / 96.0)));
                            _ = term.sendMouseEvent(ghostty_api.c.GHOSTTY_MOUSE_ACTION_MOTION, null, mods, false, pos.local_x, pos.local_y, w, h, px, py);
                        }
                        return platform.c.SWEEP_CURSOR_ARROW;
                    }
                }
            }
            return platform.c.SWEEP_CURSOR_IBEAM;
        }
        if (leaf.kind == .editor and y >= leaf.bounds.y + ui_layout.editorHeaderHeight(app)) {
            return updateEditorHover(app, leaf, x, y, mods);
        }
    }
    if (app.hover_dwell_deadline != null or app.hover_active_offset != null or app.lsp.hover_info != null) {
        ui_lsp.clearHover(app);
        platform.c.sweep_window_invalidate();
    }
    return platform.c.SWEEP_CURSOR_ARROW;
}

pub fn onDropFile(ctx: ?*anyopaque, path_utf8: [*c]const u8, len: usize) callconv(.c) void {
    onCancelInput(ctx);
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (path_utf8 == null or len == 0) return;
    const p = path_utf8[0..len];
    if (platform.c.sweep_path_is_dir(p.ptr, p.len)) {
        lifecycle_workspace.openFolder(app, p, .explicit) catch {};
    } else {
        lifecycle_workspace.openFile(app, p) catch {};
    }
}
