const std = @import("std");
const platform = @import("../../windows/platform.zig");
const file_tree = @import("../../workspace/file_tree.zig");
const pane_tree = @import("../../workspace/pane_tree.zig");
const shell_profiles = @import("../../terminal/shell_profile.zig");
const custom_shell = @import("../../terminal/custom_shell.zig");
const context_menu_mod = @import("../context_menu.zig");
const app_mod = @import("../state.zig");
const lifecycle_startup = @import("../lifecycle/startup.zig");
const lifecycle_terminal = @import("../lifecycle/terminal.zig");
const lifecycle_workspace = @import("../lifecycle/workspace.zig");
const ui_commands = @import("commands.zig");
const ui_dialogs = @import("dialogs.zig");
const ui_layout = @import("layout.zig");
const ui_lsp = @import("lsp_bridge.zig");
const ui_sidebar = @import("sidebar.zig");
const input_pointer = @import("../input/pointer.zig");

const App = app_mod.App;
const TerminalButton = app_mod.TerminalButton;

pub fn openMenu(app: *App, x: f32, y: f32, items: []const context_menu_mod.Item) void {
    input_pointer.clearPointerPress(app);
    const m = app.settings.metrics();
    app.context_menu.open(x, y, app.client_w, app.client_h, m.titlebar_height, items);
}

pub fn openSidebarContextMenu(app: *App, x: f32, y: f32, target_node: ?usize) void {
    app.context_menu.target_node_idx = target_node;
    app.context_menu.target_doc_id = null;
    const has_target = target_node != null;
    const multi = app.sidebar_selection.count() > 1 and
        (if (target_node) |idx| app.sidebar_selection.contains(idx) else false);

    var items: [8]context_menu_mod.Item = undefined;
    var n: usize = 0;
    if (multi) {
        items[n] = .{ .action = .sb_delete, .label = "Delete Selected", .shortcut = "Del", .icon = .trash };
        n += 1;
        items[n] = .{ .action = .sb_copy_path, .label = "Copy Paths", .icon = .copy, .separator_before = true };
        n += 1;
        items[n] = .{ .action = .sb_collapse_all, .label = "Collapse All Folders", .icon = .collapse, .separator_before = true };
        n += 1;
        openMenu(app, x, y, items[0..n]);
        return;
    }
    items[n] = .{ .action = .sb_new_file, .label = "New File...", .icon = .plus };
    n += 1;
    items[n] = .{ .action = .sb_new_folder, .label = "New Folder...", .icon = .folder };
    n += 1;
    if (has_target) {
        items[n] = .{ .action = .sb_rename, .label = "Rename...", .shortcut = "F2", .icon = .rename, .separator_before = true };
        n += 1;
        items[n] = .{ .action = .sb_delete, .label = "Delete", .shortcut = "Del", .icon = .trash };
        n += 1;
        items[n] = .{ .action = .sb_copy_path, .label = "Copy Path", .icon = .copy, .separator_before = true };
        n += 1;
    }
    items[n] = .{ .action = .sb_reveal, .label = "Reveal in File Explorer", .icon = .reveal, .separator_before = !has_target };
    n += 1;
    items[n] = .{ .action = .sb_collapse_all, .label = "Collapse All Folders", .icon = .collapse };
    n += 1;
    if (!has_target) {
        items[n] = .{ .action = .sb_close_folder, .label = "Close Folder", .icon = .close, .separator_before = true };
        n += 1;
    }
    openMenu(app, x, y, items[0..n]);
}

pub fn openEditorContextMenu(app: *App, x: f32, y: f32) void {
    app.context_menu.target_doc_id = null;
    app.context_menu.target_node_idx = null;
    const items = [_]context_menu_mod.Item{
        .{ .action = .ed_goto_definition, .label = "Go to Definition", .shortcut = "F12", .icon = .definition },
        .{ .action = .ed_cut, .label = "Cut", .shortcut = "Ctrl+X", .icon = .cut, .separator_before = true },
        .{ .action = .ed_copy, .label = "Copy", .shortcut = "Ctrl+C", .icon = .copy },
        .{ .action = .ed_paste, .label = "Paste", .shortcut = "Ctrl+V", .icon = .paste },
        .{ .action = .ed_select_all, .label = "Select All", .shortcut = "Ctrl+A", .icon = .select_all, .separator_before = true },
        .{ .action = .ed_toggle_comment, .label = "Toggle Line Comment", .shortcut = "Ctrl+/", .icon = .comment },
        .{ .action = .ed_find, .label = "Find", .shortcut = "Ctrl+F", .icon = .search, .separator_before = true },
        .{ .action = .ed_split_right, .label = "Split Editor Right", .shortcut = "Ctrl+\\", .icon = .split_h, .separator_before = true },
        .{ .action = .ed_split_down, .label = "Split Editor Down", .icon = .split_v },
        .{ .action = .ed_command_palette, .label = "Command Palette", .shortcut = "Ctrl+Shift+P", .icon = .command, .separator_before = true },
    };
    openMenu(app, x, y, &items);
}

pub fn openTerminalContextMenu(app: *App, x: f32, y: f32) void {
    app.context_menu.target_doc_id = null;
    app.context_menu.target_node_idx = null;
    const has_sel = if (lifecycle_terminal.focusedTerminal(app)) |t| t.hasSelection() else false;
    const items = [_]context_menu_mod.Item{
        .{ .action = .term_copy, .label = "Copy", .shortcut = "Ctrl+Shift+C", .icon = .copy, .enabled = has_sel },
        .{ .action = .term_paste, .label = "Paste", .shortcut = "Ctrl+Shift+V", .icon = .paste },
        .{ .action = .term_select_all, .label = "Select All", .shortcut = "Ctrl+Shift+A", .icon = .select_all, .separator_before = true },
        .{ .action = .term_clear, .label = "Clear Terminal", .icon = .collapse },
        .{ .action = .term_restart, .label = "Restart Terminal", .icon = .terminal, .separator_before = true },
        .{ .action = .term_split, .label = "New Terminal Split", .shortcut = "Ctrl+Shift+`", .icon = .terminal },
        .{ .action = .term_profiles, .label = "New Terminal with Profile...", .icon = .terminal },
        .{ .action = .term_hide, .label = "Hide Terminal", .shortcut = "Ctrl+`", .icon = .close, .separator_before = true },
        .{ .action = .term_kill, .label = "Kill Terminal Session", .shortcut = "Ctrl+Shift+Q", .icon = .trash },
    };
    openMenu(app, x, y, &items);
}

fn terminalMenuAnchor(app: *const App) struct { x: f32, y: f32 } {
    if (app.panes.focusedLeaf()) |leaf| {
        if (leaf.kind == .terminal) {
            if (TerminalButton.profiles.bounds(leaf.bounds)) |button| {
                return .{ .x = button.x, .y = button.y + button.height + 4.0 };
            }
        }
        return .{ .x = leaf.bounds.x + 8, .y = leaf.bounds.y + app_mod.terminal_pad_y };
    }
    return .{ .x = 8, .y = app.settings.metrics().titlebar_height + 4 };
}

pub fn openShellMenu(app: *App, choose_default: bool) void {
    const catalog = lifecycle_terminal.shellCatalog(app).*;
    const selected = if (!choose_default)
        lifecycle_terminal.defaultShell(app)
    else if (lifecycle_terminal.shellEnabled(app, catalog.preferred))
        catalog.preferred
    else
        shell_profiles.Profile{ .builtin = .auto };
    var items: [shell_profiles.builtins.len + custom_shell.max_count]context_menu_mod.Item = undefined;
    comptime std.debug.assert(items.len <= context_menu_mod.max_items);
    var n: usize = 0;
    for (shell_profiles.builtins) |builtin| {
        if (builtin == .auto) {
            if (!choose_default) continue;
        } else if (!catalog.has(builtin)) continue;
        const profile: shell_profiles.Profile = .{ .builtin = builtin };
        if (!lifecycle_terminal.shellEnabled(app, profile)) continue;
        items[n] = shellMenuItem(profile, choose_default, selected);
        n += 1;
    }
    const builtin_count = n;
    for (lifecycle_terminal.customProfiles(app)) |custom_profile| {
        const profile: shell_profiles.Profile = .{ .custom = custom_profile };
        if (!lifecycle_terminal.shellEnabled(app, profile)) continue;
        items[n] = shellMenuItem(profile, choose_default, selected);
        items[n].separator_before = n == builtin_count and n > 0;
        n += 1;
    }
    if (!choose_default) {
        items[n] = .{
            .action = .term_choose_default,
            .label = "Select Default Profile...",
            .separator_before = n > 0,
        };
        n += 1;
    }
    app.context_menu.target_node_idx = null;
    app.context_menu.target_doc_id = null;
    const anchor = terminalMenuAnchor(app);
    openMenu(app, anchor.x, anchor.y, items[0..n]);
}

fn shellMenuItem(profile: shell_profiles.Profile, choose_default: bool, selected: ?shell_profiles.Profile) context_menu_mod.Item {
    return .{
        .action = if (choose_default) .{ .term_set_default = profile } else .{ .term_open_profile = profile },
        .label = profile.label(),
        .shortcut = if (std.meta.eql(selected, @as(?shell_profiles.Profile, profile))) "Default" else "",
        .icon = .terminal,
    };
}

pub fn openTabContextMenu(app: *App, x: f32, y: f32, doc_id: u32) void {
    const doc = app.findDoc(doc_id) orelse return;
    app.context_menu.target_doc_id = doc_id;
    app.context_menu.target_node_idx = null;
    const has_path = doc.path != null;
    const items = [_]context_menu_mod.Item{
        .{ .action = .tab_close, .label = "Close", .shortcut = "Ctrl+W", .icon = .close },
        .{ .action = .tab_close_others, .label = "Close Others", .icon = .close },
        .{ .action = .tab_close_right, .label = "Close to the Right", .icon = .close },
        .{ .action = .tab_split_right, .label = "Split Right", .icon = .split_h, .separator_before = true },
        .{ .action = .tab_split_down, .label = "Split Down", .icon = .split_v },
        .{ .action = .tab_copy_path, .label = "Copy Path", .icon = .copy, .separator_before = true, .enabled = has_path },
        .{ .action = .tab_reveal, .label = "Reveal in File Explorer", .icon = .reveal, .enabled = has_path },
    };
    openMenu(app, x, y, &items);
}

pub fn executeContextMenuAction(app: *App, action: context_menu_mod.Action) void {
    const node = app.context_menu.target_node_idx;
    const entry = if (node) |idx| app.tree.nodes.items[idx] else null;
    const tab_doc = app.context_menu.target_doc_id;
    const doc = if (tab_doc) |id| app.findDoc(id) else null;
    const path = if (entry) |e| e.full_path else if (doc) |d| d.path else null;
    const create_target: file_tree.CreateTarget = if (node) |idx| .{ .node = idx } else .root;
    const multi = app.sidebar_selection.count() > 1 and
        (if (node) |idx| app.sidebar_selection.contains(idx) else false);
    switch (action) {
        .sb_new_file => ui_sidebar.beginSidebarNewFile(app, create_target),
        .sb_new_folder => ui_sidebar.beginSidebarNewFolder(app, create_target),
        .sb_rename => {
            if (node) |idx| ui_sidebar.beginSidebarInlineRename(app, idx);
        },
        .sb_delete => {
            if (multi) {
                ui_sidebar.beginSidebarDeleteSelection(app);
            } else if (entry) |e| {
                ui_sidebar.beginSidebarDelete(app, e.full_path, e.is_dir);
            }
        },
        .sb_copy_path, .tab_copy_path => {
            if (action == .sb_copy_path and multi) {
                ui_sidebar.copySelectedPaths(app);
            } else if (path) |p| {
                platform.writeClipboard(p);
                ui_layout.showToast(app, platform.c.SWEEP_NOTICE_INFO, "Copied Path", app_mod.baseName(p));
            }
        },
        .sb_reveal, .tab_reveal => {
            const reveal = path orelse app.tree.root_path orelse return;
            _ = platform.c.sweep_reveal_in_explorer(reveal.ptr, reveal.len);
        },
        .sb_collapse_all => ui_sidebar.collapseAllFolders(app),
        .sb_close_folder => lifecycle_workspace.closeFolder(app),
        .ed_cut => if (app.activeEditorDoc()) |d| @import("../input/keyboard.zig").cutSelectionToClipboard(app, d, platform.tickMs()),
        .ed_copy => if (app.activeEditorDoc()) |d| @import("../input/keyboard.zig").copySelectionToClipboard(app, d),
        .ed_paste, .term_paste => platform.c.sweep_window_paste_clipboard(),
        .ed_select_all => {
            if (app.activeEditorDoc()) |d| d.cursors.selectAll(app.gpa, &d.table) catch {};
        },
        .ed_goto_definition => ui_commands.executeCommand(app, .goto_definition),
        .ed_toggle_comment => ui_commands.executeCommand(app, .toggle_line_comment),
        .ed_find => ui_commands.executeCommand(app, .find),
        .ed_split_right => ui_commands.executeCommand(app, .split_editor_right),
        .ed_split_down => ui_commands.executeCommand(app, .split_editor_down),
        .ed_command_palette => ui_dialogs.openCommandPalette(app),
        .tab_close => {
            if (tab_doc) |id| lifecycle_workspace.closeDocById(app, id, false) catch {};
        },
        .tab_close_others => {
            if (tab_doc) |id| lifecycle_workspace.closeDocsMatching(app, id, .others);
        },
        .tab_close_right => {
            if (tab_doc) |id| lifecycle_workspace.closeDocsMatching(app, id, .right);
        },
        .tab_split_right, .tab_split_down => {
            if (tab_doc) |id| {
                if (!lifecycle_startup.ensureDocLoaded(app, app.findDoc(id) orelse return)) return;
                const axis: pane_tree.SplitAxis = if (action == .tab_split_right) .horizontal else .vertical;
                _ = app.panes.splitPane(app.gpa, app.panes.focused_pane_id, axis, 0.5, .editor, id, null) catch {};
                lifecycle_startup.scheduleSession(app);
                ui_layout.layoutWorkspace(app);
            }
        },
        .term_copy => _ = lifecycle_terminal.copyFocusedTerminalSelection(app),
        .term_select_all => lifecycle_terminal.selectAllFocusedTerminal(app),
        .term_clear => lifecycle_terminal.clearFocusedTerminal(app),
        .term_restart => if (app.panes.focusedLeaf()) |leaf| {
            if (leaf.kind == .terminal) lifecycle_terminal.restartTerminalPane(app, leaf.id);
        },
        .term_split => lifecycle_terminal.openNewTerminalSplit(app, null),
        .term_profiles => openShellMenu(app, false),
        .term_choose_default => openShellMenu(app, true),
        .term_open_profile => |profile| lifecycle_terminal.openNewTerminalSplit(app, profile),
        .term_set_default => |profile| {
            if (!lifecycle_terminal.shellCatalog(app).setDefault(profile)) {
                ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Could not save the default shell", profile.label());
            }
        },
        .term_hide => if (app.panes.focusedLeaf()) |leaf| {
            if (leaf.kind == .terminal) lifecycle_terminal.hideTerminalPane(app, leaf.id);
        },
        .term_kill => lifecycle_terminal.killFocusedTerminal(app),
    }
    platform.c.sweep_window_invalidate();
}
