const std = @import("std");
const platform = @import("../../windows/platform.zig");
const file_tree = @import("../../workspace/file_tree.zig");
const app_mod = @import("../state.zig");
const lifecycle_workspace = @import("../lifecycle/workspace.zig");
const ui_commands = @import("commands.zig");
const ui_layout = @import("layout.zig");
const ui_dialogs = @import("dialogs.zig");

const App = app_mod.App;
const SidebarInlineKind = app_mod.SidebarInlineKind;

pub fn setSidebarTarget(app: *App, path: []const u8, is_dir: bool) void {
    app.sidebar_target_path.clearRetainingCapacity();
    app.sidebar_target_path.appendSlice(app.gpa, path) catch {};
    app.sidebar_target_is_dir = is_dir;
}

pub fn findNodeByPath(app: *const App, path: []const u8) ?usize {
    for (app.tree.nodes.items, 0..) |n, idx| {
        if (std.ascii.eqlIgnoreCase(n.full_path, path)) return idx;
    }
    return null;
}

fn relativeToRoot(root: []const u8, path: []const u8) ?[]const u8 {
    var trimmed = root;
    while (trimmed.len > 0 and (trimmed[trimmed.len - 1] == '\\' or trimmed[trimmed.len - 1] == '/')) {
        trimmed = trimmed[0 .. trimmed.len - 1];
    }
    if (trimmed.len == 0 or path.len <= trimmed.len + 1) return null;
    if (!std.ascii.eqlIgnoreCase(path[0..trimmed.len], trimmed)) return null;
    if (path[trimmed.len] != '\\' and path[trimmed.len] != '/') return null;
    return path[trimmed.len + 1 ..];
}

pub fn beginSidebarInlineNew(app: *App, kind: SidebarInlineKind, target: file_tree.CreateTarget) void {
    if (app.tree.root_path == null) {
        if (kind == .new_file) _ = lifecycle_workspace.newScratchDoc(app) catch {} else ui_commands.executeCommand(app, .open_folder);
        return;
    }
    if (!app.settings.show_sidebar) ui_layout.startSidebarToggle(app, true);

    if (target == .root) {
        app.selected_sidebar_node = null;
    }
    const parent_node = app.tree.resolveParentDir(target);
    if (parent_node) |pid| {
        app.tree.expandAncestors(app.gpa, pid) catch {};
    }

    const depth: u16 = if (parent_node) |pid| app.tree.nodes.items[pid].depth + 1 else 0;
    const insert_vis = app.tree.inlineInsertVisibleIndex(parent_node, kind == .new_folder);

    app.sidebar_inline_kind = kind;
    app.sidebar_inline_parent_node = parent_node;
    app.sidebar_inline_target_node = null;
    app.sidebar_inline_depth = depth;
    app.sidebar_inline_insert_vis_idx = insert_vis;
    app.sidebar_inline_buf.clearRetainingCapacity();
    app.sidebar_inline_cursor = 0;
    app.sidebar_inline_anchor = 0;
    app.sidebar_focused = true;
    ensureSidebarVisRowVisible(app, insert_vis);
    ui_layout.resetCursorBlink(app);
    platform.c.sweep_window_invalidate();
}

pub fn beginSidebarInlineRename(app: *App, node_idx: usize) void {
    if (node_idx >= app.tree.nodes.items.len) return;
    if (!app.settings.show_sidebar) ui_layout.startSidebarToggle(app, true);

    const node = app.tree.nodes.items[node_idx];
    app.sidebar_inline_kind = .rename;
    app.sidebar_inline_parent_node = node.parent;
    app.sidebar_inline_target_node = node_idx;
    app.sidebar_inline_depth = node.depth;
    app.sidebar_inline_buf.clearRetainingCapacity();
    app.sidebar_inline_buf.appendSlice(app.gpa, node.name) catch return;

    // Pre-select the filename stem while keeping extension after caret.
    var end_sel = node.name.len;
    if (!node.is_dir) {
        if (std.mem.lastIndexOfScalar(u8, node.name, '.')) |dot| {
            if (dot > 0) end_sel = dot;
        }
    }
    app.sidebar_inline_anchor = 0;
    app.sidebar_inline_cursor = end_sel;
    app.sidebar_focused = true;

    for (app.tree.visible_indices.items, 0..) |nidx, vi| {
        if (nidx == node_idx) {
            ensureSidebarVisRowVisible(app, vi);
            break;
        }
    }
    ui_layout.resetCursorBlink(app);
    platform.c.sweep_window_invalidate();
}

pub fn ensureSidebarVisRowVisible(app: *App, vis_idx: usize) void {
    const view_h = ui_layout.sidebarScrollMetrics(app, 0).viewport_len;
    const row_top = @as(f32, @floatFromInt(vis_idx)) * 24.0;
    var v = app.target_sidebar_scroll;
    if (row_top < v) {
        v = row_top;
    } else if (row_top + 24.0 > v + view_h) {
        v = row_top + 24.0 - view_h;
    }
    ui_layout.setScrollForTarget(app, .sidebar_v, v, .absolute);
}

pub fn cancelSidebarInline(app: *App) void {
    app.sidebar_inline_kind = .none;
    app.sidebar_inline_parent_node = null;
    app.sidebar_inline_target_node = null;
    platform.c.sweep_window_invalidate();
}

pub fn renamePath(app: *App, old_path: []const u8, raw_name: []const u8, is_dir: bool, select_node: bool) void {
    const new_name = std.mem.trim(u8, raw_name, " \t\r\n");
    if (new_name.len == 0 or old_path.len == 0 or std.mem.eql(u8, new_name, app_mod.baseName(old_path))) return;
    if (!file_tree.isSafeRelativeName(new_name, false)) {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Invalid Name", "Name cannot contain path separators or traversal segments.");
        return;
    }

    const parent = std.fs.path.dirname(old_path) orelse "";
    const new_path = (if (parent.len > 0)
        std.fs.path.join(app.gpa, &.{ parent, new_name })
    else
        app.gpa.dupe(u8, new_name)) catch return;
    defer app.gpa.free(new_path);

    if (!platform.c.sweep_rename_path(old_path.ptr, old_path.len, new_path.ptr, new_path.len)) {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Rename Failed", new_name);
        return;
    }

    for (app.docs.items) |d| {
        if (d.path) |dp| {
            if (std.ascii.eqlIgnoreCase(dp, old_path)) {
                lifecycle_workspace.setDocumentPath(app, d, new_path) catch {};
            } else if (is_dir and dp.len > old_path.len and (dp[old_path.len] == '\\' or dp[old_path.len] == '/') and std.ascii.eqlIgnoreCase(dp[0..old_path.len], old_path)) {
                if (std.fmt.allocPrint(app.gpa, "{s}{s}", .{ new_path, dp[old_path.len..] })) |updated| {
                    defer app.gpa.free(updated);
                    lifecycle_workspace.setDocumentPath(app, d, updated) catch {};
                } else |_| {}
            }
        }
    }
    ui_layout.updateWindowTitle(app);
    lifecycle_workspace.refreshFileTree(app, null) catch {};
    if (select_node) app.selected_sidebar_node = findNodeByPath(app, new_path);
    ui_layout.showToast(app, platform.c.SWEEP_NOTICE_SUCCESS, "Renamed", app_mod.baseName(new_path));
}

pub fn commitSidebarInline(app: *App) void {
    const kind = app.sidebar_inline_kind;
    if (kind == .none) return;
    const raw_text = std.mem.trim(u8, app.sidebar_inline_buf.items, " \t\r\n");
    const target_node_opt = app.sidebar_inline_target_node;
    const parent_node_opt = app.sidebar_inline_parent_node;
    app.sidebar_inline_kind = .none;

    if (raw_text.len == 0) {
        platform.c.sweep_window_invalidate();
        return;
    }

    if (kind == .rename) {
        if (target_node_opt) |tidx| {
            if (tidx < app.tree.nodes.items.len) {
                const node = app.tree.nodes.items[tidx];
                renamePath(app, node.full_path, raw_text, node.is_dir, true);
            }
        }
        platform.c.sweep_window_invalidate();
        return;
    }

    if (!file_tree.isSafeRelativeName(raw_text, true)) {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Invalid Path", "Path must stay inside the workspace.");
        platform.c.sweep_window_invalidate();
        return;
    }

    const base_dir = if (parent_node_opt) |pid| blk: {
        if (pid < app.tree.nodes.items.len) break :blk app.tree.nodes.items[pid].full_path;
        break :blk app.tree.root_path orelse return;
    } else app.tree.root_path orelse return;

    const full_path = std.fs.path.join(app.gpa, &.{ base_dir, raw_text }) catch return;
    defer app.gpa.free(full_path);

    if (kind == .new_file) {
        if (std.fs.path.dirname(full_path)) |pdir| {
            _ = platform.c.sweep_create_dir(pdir.ptr, pdir.len);
        }
        platform.writeFile(full_path, "") catch |err| {
            ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Create Failed", @errorName(err));
            return;
        };
        var expand_rel: ?[]const u8 = null;
        if (app.tree.root_path) |root| {
            if (relativeToRoot(root, full_path)) |rel| {
                expand_rel = std.fs.path.dirname(rel);
            }
        }
        lifecycle_workspace.refreshFileTree(app, expand_rel) catch {};
        app.selected_sidebar_node = findNodeByPath(app, full_path);
        lifecycle_workspace.openFile(app, full_path) catch {};
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_SUCCESS, "Created File", app_mod.baseName(full_path));
    } else if (kind == .new_folder) {
        if (platform.c.sweep_create_dir(full_path.ptr, full_path.len)) {
            const expand_rel: ?[]const u8 = if (app.tree.root_path) |root| relativeToRoot(root, full_path) else null;
            lifecycle_workspace.refreshFileTree(app, expand_rel) catch {};
            app.selected_sidebar_node = findNodeByPath(app, full_path);
            ui_layout.showToast(app, platform.c.SWEEP_NOTICE_SUCCESS, "Created Folder", app_mod.baseName(full_path));
        } else {
            ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Create Folder Failed", raw_text);
        }
    }
    platform.c.sweep_window_invalidate();
}

fn inlineDeleteSelection(app: *App) void {
    const s = @min(app.sidebar_inline_anchor, app.sidebar_inline_cursor);
    const e = @max(app.sidebar_inline_anchor, app.sidebar_inline_cursor);
    if (e > s and e <= app.sidebar_inline_buf.items.len) {
        const tail = app.sidebar_inline_buf.items[e..];
        std.mem.copyForwards(u8, app.sidebar_inline_buf.items[s..], tail);
        app.sidebar_inline_buf.items.len -= (e - s);
        app.sidebar_inline_cursor = s;
        app.sidebar_inline_anchor = s;
    }
}

pub fn inlineInsertText(app: *App, text: []const u8) void {
    // Strip newlines from pasted or typed filenames
    for (text) |ch| {
        if (ch == '\r' or ch == '\n') continue;
        inlineDeleteSelection(app);
        const c = std.math.clamp(app.sidebar_inline_cursor, 0, app.sidebar_inline_buf.items.len);
        app.sidebar_inline_buf.insert(app.gpa, c, ch) catch return;
        app.sidebar_inline_cursor = c + 1;
        app.sidebar_inline_anchor = app.sidebar_inline_cursor;
    }
    ui_layout.resetCursorBlink(app);
    platform.c.sweep_window_invalidate();
}

pub fn handleSidebarInlineKey(app: *App, vk: u32, ctrl: bool, shift: bool, alt: bool) bool {
    if (app.sidebar_inline_kind == .none) return false;
    if (alt) return true;

    const len = app.sidebar_inline_buf.items.len;
    app.sidebar_inline_cursor = @min(app.sidebar_inline_cursor, len);
    app.sidebar_inline_anchor = @min(app.sidebar_inline_anchor, len);

    if (ctrl) {
        switch (vk) {
            'A' => {
                app.sidebar_inline_anchor = 0;
                app.sidebar_inline_cursor = len;
            },
            'C' => {
                const s = @min(app.sidebar_inline_anchor, app.sidebar_inline_cursor);
                const e = @max(app.sidebar_inline_anchor, app.sidebar_inline_cursor);
                if (e > s) platform.writeClipboard(app.sidebar_inline_buf.items[s..e]);
            },
            'X' => {
                const s = @min(app.sidebar_inline_anchor, app.sidebar_inline_cursor);
                const e = @max(app.sidebar_inline_anchor, app.sidebar_inline_cursor);
                if (e > s) {
                    platform.writeClipboard(app.sidebar_inline_buf.items[s..e]);
                    inlineDeleteSelection(app);
                }
            },
            'V' => {
                platform.c.sweep_window_paste_clipboard();
            },
            0x08 => { // Ctrl+Backspace
                if (app.sidebar_inline_anchor != app.sidebar_inline_cursor) {
                    inlineDeleteSelection(app);
                } else if (app.sidebar_inline_cursor > 0) {
                    var pos = app.sidebar_inline_cursor;
                    while (pos > 0 and app.sidebar_inline_buf.items[pos - 1] == ' ') pos -= 1;
                    while (pos > 0 and app.sidebar_inline_buf.items[pos - 1] != ' ' and app.sidebar_inline_buf.items[pos - 1] != '.' and app.sidebar_inline_buf.items[pos - 1] != '/' and app.sidebar_inline_buf.items[pos - 1] != '\\') pos -= 1;
                    if (pos == app.sidebar_inline_cursor and pos > 0) pos -= 1;
                    app.sidebar_inline_anchor = pos;
                    inlineDeleteSelection(app);
                }
            },
            0x25 => { // Ctrl+Left
                var pos = app.sidebar_inline_cursor;
                while (pos > 0 and app.sidebar_inline_buf.items[pos - 1] == ' ') pos -= 1;
                while (pos > 0 and app.sidebar_inline_buf.items[pos - 1] != '.' and app.sidebar_inline_buf.items[pos - 1] != '/' and app.sidebar_inline_buf.items[pos - 1] != '\\') pos -= 1;
                app.sidebar_inline_cursor = pos;
                if (!shift) app.sidebar_inline_anchor = pos;
            },
            0x27 => { // Ctrl+Right
                var pos = app.sidebar_inline_cursor;
                while (pos < len and (app.sidebar_inline_buf.items[pos] == '.' or app.sidebar_inline_buf.items[pos] == '/' or app.sidebar_inline_buf.items[pos] == '\\')) pos += 1;
                while (pos < len and app.sidebar_inline_buf.items[pos] != '.' and app.sidebar_inline_buf.items[pos] != '/' and app.sidebar_inline_buf.items[pos] != '\\') pos += 1;
                app.sidebar_inline_cursor = pos;
                if (!shift) app.sidebar_inline_anchor = pos;
            },
            else => return false,
        }
        ui_layout.resetCursorBlink(app);
        platform.c.sweep_window_invalidate();
        return true;
    }

    switch (vk) {
        0x0D => commitSidebarInline(app),
        0x1B => cancelSidebarInline(app),
        0x08 => {
            if (app.sidebar_inline_anchor != app.sidebar_inline_cursor) {
                inlineDeleteSelection(app);
            } else if (app.sidebar_inline_cursor > 0) {
                var prev = app.sidebar_inline_cursor - 1;
                while (prev > 0 and (app.sidebar_inline_buf.items[prev] & 0xC0) == 0x80) prev -= 1;
                app.sidebar_inline_anchor = prev;
                inlineDeleteSelection(app);
            }
        },
        0x2E => {
            if (app.sidebar_inline_anchor != app.sidebar_inline_cursor) {
                inlineDeleteSelection(app);
            } else if (app.sidebar_inline_cursor < len) {
                var next = app.sidebar_inline_cursor + 1;
                while (next < len and (app.sidebar_inline_buf.items[next] & 0xC0) == 0x80) next += 1;
                app.sidebar_inline_anchor = next;
                inlineDeleteSelection(app);
            }
        },
        0x25 => { // Left
            if (!shift and app.sidebar_inline_anchor != app.sidebar_inline_cursor) {
                const s = @min(app.sidebar_inline_anchor, app.sidebar_inline_cursor);
                app.sidebar_inline_cursor = s;
                app.sidebar_inline_anchor = s;
            } else if (app.sidebar_inline_cursor > 0) {
                var prev = app.sidebar_inline_cursor - 1;
                while (prev > 0 and (app.sidebar_inline_buf.items[prev] & 0xC0) == 0x80) prev -= 1;
                app.sidebar_inline_cursor = prev;
                if (!shift) app.sidebar_inline_anchor = prev;
            }
        },
        0x27 => { // Right
            if (!shift and app.sidebar_inline_anchor != app.sidebar_inline_cursor) {
                const e = @max(app.sidebar_inline_anchor, app.sidebar_inline_cursor);
                app.sidebar_inline_cursor = e;
                app.sidebar_inline_anchor = e;
            } else if (app.sidebar_inline_cursor < len) {
                var next = app.sidebar_inline_cursor + 1;
                while (next < len and (app.sidebar_inline_buf.items[next] & 0xC0) == 0x80) next += 1;
                app.sidebar_inline_cursor = next;
                if (!shift) app.sidebar_inline_anchor = next;
            }
        },
        0x24 => { // Home
            app.sidebar_inline_cursor = 0;
            if (!shift) app.sidebar_inline_anchor = 0;
        },
        0x23 => { // End
            app.sidebar_inline_cursor = len;
            if (!shift) app.sidebar_inline_anchor = len;
        },
        else => return false,
    }
    ui_layout.resetCursorBlink(app);
    platform.c.sweep_window_invalidate();
    return true;
}

pub fn beginSidebarNewFile(app: *App, target: file_tree.CreateTarget) void {
    beginSidebarInlineNew(app, .new_file, target);
}

pub fn beginSidebarNewFolder(app: *App, target: file_tree.CreateTarget) void {
    beginSidebarInlineNew(app, .new_folder, target);
}

pub fn beginSidebarRename(app: *App, path: []const u8, is_dir: bool) void {
    if (findNodeByPath(app, path)) |nidx| {
        beginSidebarInlineRename(app, nidx);
        return;
    }
    setSidebarTarget(app, path, is_dir);
    ui_dialogs.openQuickInput(app, .sidebar_rename, "Rename", "Enter new name", app_mod.baseName(path));
}

pub fn beginSidebarDelete(app: *App, path: []const u8, is_dir: bool) void {
    setSidebarTarget(app, path, is_dir);
    app.sidebar_focused = true;
    var msg_buf: [512]u8 = undefined;
    const name = app_mod.baseName(path);
    const title = if (is_dir) "Delete Folder" else "Delete File";
    const desc = std.fmt.bufPrint(&msg_buf, "Move '{s}' to the Recycle Bin?", .{name}) catch "Move item to Recycle Bin?";
    ui_dialogs.openDialog(app, .sidebar_confirm_delete, ui_dialogs.request(
        app,
        platform.c.SWEEP_DIALOG_CONFIRM_DELETE,
        title,
        desc,
    ));
}

pub fn clearDeletedPaths(app: *App) void {
    for (app.deleted_paths.items) |p| app.gpa.free(p);
    app.deleted_paths.clearRetainingCapacity();
}

pub fn recordDeletedPath(app: *App, path: []const u8) void {
    if (path.len == 0) return;
    if (app.deleted_paths.items.len >= 64) {
        app.gpa.free(app.deleted_paths.orderedRemove(0));
    }
    const copy = app.gpa.dupe(u8, path) catch return;
    app.deleted_paths.append(app.gpa, copy) catch {
        app.gpa.free(copy);
    };
}

pub fn undoDelete(app: *App) void {
    const path = app.deleted_paths.pop() orelse return;
    defer app.gpa.free(path);
    const name = app_mod.baseName(path);

    if (platform.c.sweep_path_exists(path.ptr, path.len)) {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_WARNING, "Cannot Restore", "A file or folder already exists at that path.");
        platform.c.sweep_window_invalidate();
        return;
    }

    if (platform.c.sweep_restore_deleted_path(path.ptr, path.len)) {
        var expand_rel: ?[]const u8 = null;
        if (app.tree.root_path) |root| {
            if (relativeToRoot(root, path)) |rel| {
                expand_rel = std.fs.path.dirname(rel);
            }
        }
        lifecycle_workspace.refreshFileTree(app, expand_rel) catch {};
        app.selected_sidebar_node = findNodeByPath(app, path);
        if (app.selected_sidebar_node) |nidx| {
            for (app.tree.visible_indices.items, 0..) |vid, vi| {
                if (vid == nidx) {
                    ensureSidebarVisRowVisible(app, vi);
                    break;
                }
            }
        }
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_SUCCESS, "Restored", name);
    } else {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Restore Failed", name);
    }
    platform.c.sweep_window_invalidate();
}

pub fn collapseAllFolders(app: *App) void {
    for (app.tree.nodes.items) |*n| {
        if (n.is_dir) n.expanded = false;
    }
    app.tree.rebuildVisible(app.gpa) catch {};
    app.sidebar_scroll = 0;
    app.target_sidebar_scroll = 0;
    platform.c.sweep_window_invalidate();
}

pub const SelectedTarget = struct { path: []const u8, is_dir: bool };

pub fn currentSelectedOrActiveTarget(app: *const App) ?SelectedTarget {
    if (app.sidebar_focused) {
        if (app.selected_sidebar_node) |idx| {
            if (idx < app.tree.nodes.items.len) {
                const n = app.tree.nodes.items[idx];
                return .{ .path = n.full_path, .is_dir = n.is_dir };
            }
        }
    }
    if (app.activeEditorDoc()) |d| {
        if (d.path) |p| return .{ .path = p, .is_dir = false };
    }
    if (app.selected_sidebar_node) |idx| {
        if (idx < app.tree.nodes.items.len) {
            const n = app.tree.nodes.items[idx];
            return .{ .path = n.full_path, .is_dir = n.is_dir };
        }
    }
    return null;
}
