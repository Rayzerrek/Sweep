const std = @import("std");
const platform = @import("../../windows/platform.zig");
const doc_mod = @import("../../editor/document.zig");
const visual_col = @import("../../editor/visual_col.zig");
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
    if (app.completion_popup) |popup| {
        if (delta_y != 0 and popup.bounds.contains(x, y)) {
            const steps: usize = @max(1, @abs(@divTrunc(delta_y, 120))) * 3;
            const max_first = app.lsp.items.items.len - popup.count;
            app.completion_first = if (delta_y < 0) @min(max_first, app.completion_first + steps) else app.completion_first -| steps;
            app.lsp.selected = std.math.clamp(app.lsp.selected, app.completion_first, app.completion_first + popup.count - 1);
            app.completion_hover = null;
            app.completion_pressed = null;
            platform.c.sweep_window_invalidate();
            return;
        }
    }
    ui_lsp.dismissCompletion(app);
    app.context_menu.close();
    const now = platform.tickMs();
    const notches = @as(f32, @floatFromInt(delta_y)) / 120.0;

    if (y >= 0 and y < app.settings.metrics().titlebar_height) {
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
                        if (term.scrollWheel(delta_y)) platform.c.sweep_window_invalidate();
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

fn editorOffsetAt(app: *const App, doc: *const Document, pane: *const PaneSlot, px: f32, py: f32) usize {
    const m = app.settings.metrics();
    const header_h: f32 = if (ui_layout.multiplePanesVisible(app)) m.pane_header_height else 0;
    const total_lines = doc.table.lineCount();
    const digits: f32 = @floatFromInt(app_mod.digitCount(total_lines));
    const gutter_w: f32 = if (app.settings.show_line_numbers)
        @max(36.0, digits * app.ed_cell_w + m.gutter_padding * 1.5)
    else
        0.0;
    const code_x = pane.bounds.x + gutter_w + m.code_padding_left;
    const rel_y = @max(0.0, py - (pane.bounds.y + header_h + 4.0) + doc.scroll_y);
    const line_idx = @min(@as(usize, @intFromFloat(@floor(rel_y / app.ed_cell_h))), total_lines - 1);
    const rel_x = @max(0.0, px - code_x + doc.scroll_x);
    const vis_col: usize = @intFromFloat(@round(rel_x / app.ed_cell_w));
    const lr = doc.table.lineRange(line_idx);
    const line_len = lr.end - lr.start;
    if (line_len == 0) return lr.start;
    var stack_buf: [4096]u8 = undefined;
    const copy_len = @min(line_len, stack_buf.len);
    _ = doc.table.copyRange(lr.start, lr.start + copy_len, stack_buf[0..copy_len]);
    return lr.start + visual_col.byteOffsetAtVisualCol(stack_buf[0..copy_len], vis_col, doc.tab_size);
}

fn sidebarVisibleRowAt(app: *const App, y: f32) ?usize {
    const m = app.settings.metrics();
    const rel_y = y - (m.titlebar_height + 34.0) + app.sidebar_scroll;
    if (rel_y < 0) return null;
    const raw_row: usize = @intFromFloat(@floor(rel_y / 24.0));
    const inserting = (app.sidebar_inline_kind == .new_file or app.sidebar_inline_kind == .new_folder);
    if (inserting) {
        if (raw_row == app.sidebar_inline_insert_vis_idx) return null;
        return if (raw_row > app.sidebar_inline_insert_vis_idx) raw_row - 1 else raw_row;
    }
    return raw_row;
}

fn hitSidebarAction(app: *const App, x: f32, y: f32) ?SidebarActionHit {
    const m = app.settings.metrics();
    const sb_w = ui_layout.effectiveSidebarWidth(app);
    if (sb_w <= 10.0 or !ui_layout.sidebarRect(app).contains(x, y)) return null;
    if (app.tree.root_path == null) {
        if (y >= m.titlebar_height + 16.0 and y <= m.titlebar_height + 44.0) {
            return .{ .kind = .open_folder };
        }
        return null;
    }
    if (y < m.titlebar_height + 32.0) {
        if (y < m.titlebar_height + 6.0 or y >= m.titlebar_height + 26.0) return null;
        for (app_mod.sidebar_header_actions, 0..) |kind, i| {
            const hx = render_sidebar.headerActionX(sb_w, @intCast(i));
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
    const full_w = @max(m.sidebar_width, 140.0);
    const slide_x = sb_w - full_w;
    const rx_del = slide_x + full_w - 26.0;
    const rx_ren = rx_del - 20.0;
    const rx_new = rx_ren - 20.0;
    if (x >= rx_del and x < rx_del + 18.0) return .{ .kind = .row_delete, .node_idx = node_idx };
    if (x >= rx_ren and x < rx_ren + 18.0) return .{ .kind = .row_rename, .node_idx = node_idx };
    if (node.is_dir and x >= rx_new and x < rx_new + 18.0) return .{ .kind = .row_new_file, .node_idx = node_idx };
    return null;
}

fn finishSidebarClick(app: *App, x: f32, y: f32) void {
    const pressed = app.pressed_sidebar_btn orelse return;
    const over = hitSidebarAction(app, x, y);
    clearPointerPress(app);
    const hit = over orelse return;
    if (!std.meta.eql(hit, pressed)) return;
    switch (hit.kind) {
        .open_folder => ui_commands.executeCommand(app, .open_folder),
        .header_new_file => ui_sidebar.beginSidebarNewFile(app, .{ .selection = app.selected_sidebar_node }),
        .header_new_folder => ui_sidebar.beginSidebarNewFolder(app, .{ .selection = app.selected_sidebar_node }),
        .header_refresh => lifecycle_workspace.requestWorkspaceRefresh(app, true),
        .header_close_folder => lifecycle_workspace.closeFolder(app),
        .row_delete => if (hit.node_idx) |idx| {
            if (idx < app.tree.nodes.items.len) {
                const node = app.tree.nodes.items[idx];
                ui_sidebar.beginSidebarDelete(app, node.full_path, node.is_dir);
            }
        },
        .row_rename => if (hit.node_idx) |idx| {
            if (idx < app.tree.nodes.items.len) {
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
            const id = app.docs.items[idx].id;
            if (id == close_id) lifecycle_workspace.closeDocById(app, id, false) catch {};
        },
        else => {},
    }
}

pub fn clearPointerPress(app: *App) void {
    app.dragging_divider_id = null;
    app.dragging_sidebar_edge = false;
    app.selecting_editor = false;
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
    lifecycle_terminal.clearTerminalLinkHover(app);
    ui_layout.dismissTabPath(app);
    if (app.tab_bar.setHover(.none)) platform.c.sweep_window_invalidate();
}

pub fn openFocusedContextMenu(app: *App) void {
    const m = app.settings.metrics();
    if (app.sidebar_focused and app.tree.root_path != null) {
        const node = app.selected_sidebar_node;
        const anchor = m.titlebar_height + 34;
        if (node) |idx| {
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
        ui_menus.openTerminalContextMenu(app, leaf.bounds.x + app_mod.terminal_pad_x, leaf.bounds.y + app_mod.terminal_header_h);
        return;
    }
    const doc = ui_layout.docForLeaf(app, leaf) orelse return;
    const vp = ui_layout.editorViewportRect(app, leaf);
    const lc = doc.table.offsetToLineCol(doc.cursors.primarySelection().head);
    const lr = doc.table.lineRange(lc.line);
    const plen = @min(doc.cursors.primarySelection().head - lr.start, 4096);
    var vis_c: usize = plen;
    if (plen > 0) {
        app.line_buf.resize(app.gpa, plen) catch {};
        if (app.line_buf.items.len >= plen) {
            _ = doc.table.copyRange(lr.start, lr.start + plen, app.line_buf.items[0..plen]);
            vis_c = visual_col.visualColAtByte(app.line_buf.items[0..plen], plen, doc.tab_size);
        }
    }
    const code_x = vp.x + ui_layout.gutterWidth(app, doc) + m.code_padding_left;
    const x = code_x + @as(f32, @floatFromInt(vis_c)) * app.ed_cell_w - doc.scroll_x;
    const y = vp.y + 4 + @as(f32, @floatFromInt(lc.line + 1)) * app.ed_cell_h - doc.scroll_y;
    ui_menus.openEditorContextMenu(
        app,
        std.math.clamp(x, code_x, @max(code_x, vp.x + vp.width - 8)),
        std.math.clamp(y, vp.y + 4, @max(vp.y + 4, vp.y + vp.height - 8)),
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
            const id = app.docs.items[idx].id;
            if (close_id == id) lifecycle_workspace.closeDocById(app, id, false) catch {};
        },
        else => {},
    }
}

fn openPointerContextMenu(app: *App, x: f32, y: f32) void {
    const m = app.settings.metrics();
    if (y < m.titlebar_height) {
        ui_layout.updateTabLayout(app);
        switch (app.tab_bar.hitTest(x, y)) {
            .tab, .close => |idx| ui_menus.openTabContextMenu(app, x, y, app.docs.items[idx].id),
            else => {},
        }
        return;
    }
    if (ui_layout.effectiveSidebarWidth(app) > 10 and ui_layout.sidebarRect(app).contains(x, y) and app.tree.root_path != null) {
        const was_inserting = (app.sidebar_inline_kind == .new_file or app.sidebar_inline_kind == .new_folder);
        const ins_vis = app.sidebar_inline_insert_vis_idx;
        if (app.sidebar_inline_kind != .none) ui_sidebar.cancelSidebarInline(app);
        app.sidebar_focused = true;
        const row_y = y - (m.titlebar_height + 34) + app.sidebar_scroll;
        if (y >= m.titlebar_height + 34 and row_y >= 0) {
            const raw_row: usize = @intFromFloat(@floor(row_y / 24));
            const vis_row_opt: ?usize = if (was_inserting) blk: {
                if (raw_row == ins_vis) break :blk null;
                break :blk if (raw_row > ins_vis) raw_row - 1 else raw_row;
            } else raw_row;
            if (vis_row_opt) |row| {
                if (row < app.tree.visible_indices.items.len) {
                    const idx = app.tree.visible_indices.items[row];
                    app.selected_sidebar_node = idx;
                    ui_menus.openSidebarContextMenu(app, x, y, idx);
                    return;
                }
            }
        }
        app.selected_sidebar_node = null;
        ui_menus.openSidebarContextMenu(app, x, y, null);
        return;
    }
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

pub fn onMouseButton(ctx: ?*anyopaque, btn: u32, down: bool, clicks: u32, x: f32, y: f32, mods: u32) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    defer lifecycle_workspace.resumeWorkspaceIndex(app);
    if (down) ui_layout.dismissTabPath(app);
    if (btn == 0) {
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
            return;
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
                    return;
                }
                if (popup.containsAny(x, y)) return;
            }
        }
    }
    if (down) {
        ui_lsp.dismissCompletion(app);
        ui_lsp.clearHover(app);
    }
    const m = app.settings.metrics();

    if (btn == 1) {
        if (!down and !app.context_menu.contains(x, y)) {
            app.context_menu.close();
            openPointerContextMenu(app, x, y);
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
        } else if (btn == 2) {
            finishMiddleTabClick(app, x, y);
        }
        return;
    }

    // Middle-click tab closes on release
    if (btn == 2 and y < m.titlebar_height) {
        ui_layout.updateTabLayout(app);
        switch (app.tab_bar.hitTest(x, y)) {
            .tab, .close => |idx| app.middle_pressed_tab_doc = app.docs.items[idx].id,
            else => app.middle_pressed_tab_doc = null,
        }
        return;
    }

    if (btn != 0) return;

    // Clicking outside an active inline input box commits non-empty input or cancels empty input
    if (app.sidebar_inline_kind != .none) {
        var keep_inline = false;
        if (ui_layout.sidebarRect(app).contains(x, y) and y >= m.titlebar_height + 34.0) {
            const rel_y_check = y - (m.titlebar_height + 34.0) + app.sidebar_scroll;
            if (rel_y_check >= 0) {
                const vis_row: usize = @intFromFloat(@floor(rel_y_check / 24.0));
                if (app.sidebar_inline_kind == .rename) {
                    if (app.sidebar_inline_target_node) |tn| {
                        if (vis_row < app.tree.visible_indices.items.len and app.tree.visible_indices.items[vis_row] == tn) {
                            keep_inline = true;
                        }
                    }
                } else if (vis_row == app.sidebar_inline_insert_vis_idx) {
                    keep_inline = true;
                }
            }
        }
        if (keep_inline) return;
        ui_sidebar.commitSidebarInline(app);
    }

    // Titlebar hits
    if (y < m.titlebar_height) {
        app.sidebar_focused = false;
        ui_layout.updateTabLayout(app);
        const hit = app.tab_bar.hitTest(x, y);
        switch (hit) {
            .tab => |idx| {
                app.tab_bar.beginDrag(app.docs.items[idx].id, idx, x);
                ui_layout.selectTab(app, idx);
            },
            .close => |idx| {
                app.tab_bar.pressed = hit;
                app.tab_bar.pressed_doc = app.docs.items[idx].id;
                _ = app.tab_bar.setHover(hit);
                platform.c.sweep_window_invalidate();
            },
            .none => {},
        }
        return;
    }

    // Scrollbar thumb / track hit-testing (before sidebar rows or editor selection)
    if (ui_layout.scrollbarHitAt(app, x, y)) |sb| {
        ui_layout.beginScrollbarInteraction(app, sb);
        return;
    }

    // Sidebar edge drag
    const sb_w = ui_layout.effectiveSidebarWidth(app);
    if (app.settings.show_sidebar and sb_w > 10.0 and @abs(x - sb_w) <= 4.0) {
        app.dragging_sidebar_edge = true;
        return;
    }

    // Sidebar clicks (header actions, Open Folder CTA, inline row actions, tree selection)
    if (sb_w > 10.0 and ui_layout.sidebarRect(app).contains(x, y)) {
        app.sidebar_focused = true;
        if (hitSidebarAction(app, x, y)) |hit| {
            app.pressed_sidebar_btn = hit;
            if (hit.node_idx) |idx| app.selected_sidebar_node = idx;
            platform.c.sweep_window_invalidate();
            return;
        }
        if (app.tree.root_path == null) return;

        if (sidebarVisibleRowAt(app, y)) |vis_i| {
            if (vis_i < app.tree.visible_indices.items.len) {
                const node_idx = app.tree.visible_indices.items[vis_i];
                const node = app.tree.nodes.items[node_idx];
                app.selected_sidebar_node = node_idx;

                if (node.is_dir) {
                    app.last_toggled_dir_idx = node_idx;
                    app.dir_expand_start_ms = platform.timeMs();
                    app.tree.toggleDir(app.gpa, node_idx) catch {};
                    if (platform.c.sweep_animations_enabled()) {
                        platform.c.sweep_window_request_animation_frame();
                    }
                    platform.c.sweep_window_invalidate();
                } else {
                    lifecycle_workspace.openFile(app, node.full_path) catch {};
                }
            } else {
                app.selected_sidebar_node = null;
                platform.c.sweep_window_invalidate();
            }
        } else {
            app.selected_sidebar_node = null;
            platform.c.sweep_window_invalidate();
        }
        return;
    }

    app.sidebar_focused = false;
    app.editor_chord_deadline = null;
    app.column_selection = null;
    if (lifecycle_terminal.hitTerminalButton(app, x, y)) |hit| {
        app.terminal_press = hit;
        app.terminal_hover = hit;
        platform.c.sweep_window_invalidate();
        return;
    }

    // Divider drag
    if (app.panes.hitTestDivider(x, y, 4.0)) |bid| {
        app.dragging_divider_id = bid;
        return;
    }

    // Pane click
    if (app.panes.hitTestPane(x, y)) |pid| {
        app.panes.focused_pane_id = pid;
        lifecycle_startup.scheduleSession(app);
        const leaf = app.panes.findLeaf(pid) orelse return;
        if (leaf.kind == .terminal and clicks == 1) {
            app.terminal_link_press = lifecycle_terminal.updateTerminalLinkHover(app, leaf, x, y);
        }
        if (leaf.kind == .editor) {
            const doc = (if (leaf.active_doc_id) |id| app.findDoc(id) else null) orelse app.activeEditorDoc() orelse return;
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
        platform.c.sweep_window_invalidate();
    }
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
            return platform.c.SWEEP_CURSOR_ARROW;
        }
    }
    const m = app.settings.metrics();

    if (app.context_menu.handleMouseMove(x, y)) {
        lifecycle_terminal.setTerminalHover(app, null);
        lifecycle_terminal.clearTerminalLinkHover(app);
        return platform.c.SWEEP_CURSOR_ARROW;
    }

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
        ui_layout.syncPlatformThemeAndMetrics(app);
        ui_layout.layoutWorkspace(app);
        platform.c.sweep_window_invalidate();
        return platform.c.SWEEP_CURSOR_SIZE_WE;
    }

    if (app.dragging_divider_id) |bid| {
        if (app.panes.findBranch(bid)) |branch| {
            const wr = ui_layout.workspaceRect(app);
            switch (branch.kind.branch.axis) {
                .horizontal => branch.kind.branch.ratio = std.math.clamp((x - wr.x) / @max(wr.width, 1.0), 0.15, 0.85),
                .vertical => branch.kind.branch.ratio = std.math.clamp((y - wr.y) / @max(wr.height, 1.0), 0.15, 0.85),
            }
            lifecycle_startup.scheduleSession(app);
            ui_layout.layoutWorkspace(app);
            platform.c.sweep_window_invalidate();
            return if (branch.kind.branch.axis == .horizontal) platform.c.SWEEP_CURSOR_SIZE_WE else platform.c.SWEEP_CURSOR_SIZE_NS;
        }
    }

    if (app.selecting_editor) {
        if (app.panes.focusedLeaf()) |leaf| {
            if (leaf.kind == .editor) {
                const doc = (if (leaf.active_doc_id) |id| app.findDoc(id) else null) orelse app.activeEditorDoc() orelse return platform.c.SWEEP_CURSOR_IBEAM;
                const off = editorOffsetAt(app, doc, leaf, x, y);
                const anchor = doc.cursors.primarySelection().anchor;
                doc.cursors.setSingle(app.gpa, .{ .anchor = anchor, .head = off }) catch {};
                platform.c.sweep_window_invalidate();
            }
        }
        return platform.c.SWEEP_CURSOR_IBEAM;
    }

    // Hover updates (tabs, scrollbars, sidebar header/rows & inline row actions)
    var tab_hit: tab_bar_mod.Hit = .none;
    if (y >= 0 and y < m.titlebar_height) {
        ui_layout.updateTabLayout(app);
        tab_hit = app.tab_bar.hitTest(x, y);
    }

    var new_sb_row: ?usize = null;
    var new_sb_action: ?SidebarActionKind = null;
    const sb_w = ui_layout.effectiveSidebarWidth(app);
    if (sb_w > 10.0 and ui_layout.sidebarRect(app).contains(x, y)) {
        const full_w = @max(m.sidebar_width, 140.0);
        const slide_x = sb_w - full_w;
        if (app.tree.root_path == null) {
            if (y >= m.titlebar_height + 16.0 and y <= m.titlebar_height + 44.0) {
                new_sb_action = .open_folder;
            }
        } else if (y < m.titlebar_height + 32.0) {
            if (hitSidebarAction(app, x, y)) |hit| new_sb_action = hit.kind;
        } else {
            const rel_y = y - (m.titlebar_height + 34.0) + app.sidebar_scroll;
            if (rel_y >= 0) {
                const raw_row: usize = @intFromFloat(@floor(rel_y / 24.0));
                const inserting = (app.sidebar_inline_kind == .new_file or app.sidebar_inline_kind == .new_folder);
                const vis_i_opt: ?usize = if (inserting) blk: {
                    if (raw_row == app.sidebar_inline_insert_vis_idx) break :blk null;
                    break :blk if (raw_row > app.sidebar_inline_insert_vis_idx) raw_row - 1 else raw_row;
                } else raw_row;
                if (vis_i_opt) |vis_i| {
                    if (vis_i < app.tree.visible_indices.items.len) {
                        new_sb_row = vis_i;
                        const node = app.tree.nodes.items[app.tree.visible_indices.items[vis_i]];
                        const rx_del = slide_x + full_w - 26.0;
                        const rx_ren = rx_del - 20.0;
                        const rx_new = rx_ren - 20.0;
                        if (x >= rx_del and x < rx_del + 18.0) new_sb_action = .row_delete else if (x >= rx_ren and x < rx_ren + 18.0) new_sb_action = .row_rename else if (node.is_dir and x >= rx_new and x < rx_new + 18.0) new_sb_action = .row_new_file;
                    }
                }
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

    const pane = if (app.panes.hitTestPane(x, y)) |id| app.panes.findLeaf(id) else null;
    const terminal_hit = if (pane) |leaf| lifecycle_terminal.terminalButtonAt(leaf, x, y) else null;
    lifecycle_terminal.setTerminalHover(app, terminal_hit);
    const over_link = lifecycle_terminal.updateTerminalLinkHover(app, if (terminal_hit == null and app.terminal_press == null) pane else null, x, y);
    if (terminal_hit != null or app.terminal_press != null) return platform.c.SWEEP_CURSOR_ARROW;

    if (sb_target != .none) return platform.c.SWEEP_CURSOR_ARROW;

    if (app.settings.show_sidebar and sb_w > 10.0 and @abs(x - sb_w) <= 4.0 and y >= m.titlebar_height) {
        return platform.c.SWEEP_CURSOR_SIZE_WE;
    }

    if (app.panes.hitTestDivider(x, y, 4.0)) |bid| {
        if (app.panes.findBranch(bid)) |branch| {
            return if (branch.kind.branch.axis == .horizontal) platform.c.SWEEP_CURSOR_SIZE_WE else platform.c.SWEEP_CURSOR_SIZE_NS;
        }
    }

    if (over_link != null) return platform.c.SWEEP_CURSOR_HAND;

    if (pane) |leaf| {
        if (leaf.kind == .editor and y >= leaf.bounds.y + (if (ui_layout.multiplePanesVisible(app)) m.pane_header_height else 0)) {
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
                            app.hover_dwell_deadline = platform.tickMs() + 380;
                            ui_lsp.rescheduleLspWake(app);
                        }
                    }
                }
            }
            return platform.c.SWEEP_CURSOR_IBEAM;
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
