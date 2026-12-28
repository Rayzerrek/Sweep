const std = @import("std");

pub const CommandId = enum(u32) {
    new_file = 1,
    open_file = 2,
    open_folder = 3,
    save_file = 4,
    save_file_as = 5,
    close_tab = 6,
    quick_open = 7,
    goto_line = 8,
    find = 9,
    find_replace = 10,
    toggle_sidebar = 11,
    toggle_terminal = 12,
    split_editor_right = 13,
    split_editor_down = 14,
    split_terminal = 15,
    toggle_zoom_pane = 16,
    open_settings = 18,
    open_config = 19,
    toggle_line_numbers = 22,
    toggle_cursor_blink = 23,
    select_next_occurrence = 25,
    toggle_line_comment = 26,
    move_line_up = 27,
    move_line_down = 28,
    duplicate_line = 29,
    delete_line = 30,
    undo = 31,
    redo = 32,
    zoom_in = 33,
    zoom_out = 34,
    zoom_reset = 35,
    next_tab = 36,
    prev_tab = 37,
    close_pane = 38,
    new_file_in_workspace = 39,
    new_folder_in_workspace = 40,
    rename_file = 41,
    delete_file = 42,
    reveal_in_explorer = 43,
    collapse_folders = 44,
    trigger_suggest = 45,
    restart_lsp = 46,
    goto_definition = 47,
    trigger_parameter_hints = 48,
    show_hover = 49,
    next_problem = 50,
    prev_problem = 51,
    toggle_line_ending = 52,
    open_terminal_profile = 53,
    select_default_terminal_profile = 54,
    kill_terminal = 55,
    toggle_theme = 56,
    theme_dark = 57,
    theme_light = 58,
    theme_auto = 64,
    focus_next_region = 65,
    toggle_word_wrap = 66,
    copy_line_up = 59,
    format_document = 60,
    trust_workspace = 61,
    revoke_workspace_trust = 62,
    workspace_trust_status = 63,
    navigate_back = 70,
    navigate_forward = 71,
    tool_status = 90,
    find_in_files = 91,
    emmet_expand = 92,
};

pub const CommandDef = struct {
    id: CommandId,
    label: []const u8,
    shortcut: []const u8,
};

pub const catalog = [_]CommandDef{
    .{ .id = .new_file, .label = "File: New File", .shortcut = "Ctrl+N" },
    .{ .id = .open_file, .label = "File: Open File...", .shortcut = "Ctrl+O" },
    .{ .id = .open_folder, .label = "File: Open Folder...", .shortcut = "Ctrl+Shift+O" },
    .{ .id = .save_file, .label = "File: Save", .shortcut = "Ctrl+S" },
    .{ .id = .save_file_as, .label = "File: Save As...", .shortcut = "Ctrl+Shift+S" },
    .{ .id = .close_tab, .label = "File: Close Tab", .shortcut = "Ctrl+W" },
    .{ .id = .quick_open, .label = "Go: Quick Open File...", .shortcut = "Ctrl+P" },
    .{ .id = .goto_line, .label = "Go: Go to Line...", .shortcut = "Ctrl+G" },
    .{ .id = .find, .label = "Search: Find", .shortcut = "Ctrl+F" },
    .{ .id = .find_in_files, .label = "Search: Find in Files...", .shortcut = "Ctrl+Shift+F" },
    .{ .id = .find_replace, .label = "Search: Find and Replace", .shortcut = "Ctrl+H" },
    .{ .id = .toggle_sidebar, .label = "View: Toggle Sidebar", .shortcut = "Ctrl+B" },
    .{ .id = .toggle_terminal, .label = "Terminal: Toggle Integrated Terminal", .shortcut = "Ctrl+`" },
    .{ .id = .split_terminal, .label = "Terminal: New Terminal Split", .shortcut = "Ctrl+Shift+`" },
    .{ .id = .kill_terminal, .label = "Terminal: Kill Terminal Session", .shortcut = "Ctrl+Shift+Q" },
    .{ .id = .open_terminal_profile, .label = "Terminal: New Terminal with Profile...", .shortcut = "" },
    .{ .id = .select_default_terminal_profile, .label = "Terminal: Select Default Profile...", .shortcut = "" },
    .{ .id = .split_editor_right, .label = "View: Split Editor Right", .shortcut = "Ctrl+\\" },
    .{ .id = .split_editor_down, .label = "View: Split Editor Down", .shortcut = "" },
    .{ .id = .toggle_zoom_pane, .label = "View: Toggle Pane Zoom", .shortcut = "Ctrl+Shift+E" },
    .{ .id = .close_pane, .label = "View: Close Active Pane", .shortcut = "" },
    .{ .id = .next_tab, .label = "View: Next Tab", .shortcut = "Ctrl+Tab" },
    .{ .id = .prev_tab, .label = "View: Previous Tab", .shortcut = "Ctrl+Shift+Tab" },
    .{ .id = .open_settings, .label = "Preferences: Settings...", .shortcut = "Ctrl+," },
    .{ .id = .open_config, .label = "Preferences: Open Configuration File (config.lua)", .shortcut = "" },
    .{ .id = .toggle_theme, .label = "Preferences: Toggle Color Theme", .shortcut = "" },
    .{ .id = .theme_auto, .label = "Preferences: Color Theme — System (Auto)", .shortcut = "" },
    .{ .id = .theme_dark, .label = "Preferences: Color Theme — Dark (Sweep Graphite)", .shortcut = "" },
    .{ .id = .theme_light, .label = "Preferences: Color Theme — Light (Sweep Paper)", .shortcut = "" },
    .{ .id = .focus_next_region, .label = "View: Focus Next UI Region", .shortcut = "F6" },
    .{ .id = .toggle_line_numbers, .label = "View: Toggle Line Numbers", .shortcut = "" },
    .{ .id = .toggle_word_wrap, .label = "View: Toggle Word Wrap", .shortcut = "Alt+Z" },
    .{ .id = .toggle_cursor_blink, .label = "View: Toggle Cursor Blink", .shortcut = "" },
    .{ .id = .select_next_occurrence, .label = "Selection: Add Next Occurrence", .shortcut = "Ctrl+D" },
    .{ .id = .toggle_line_comment, .label = "Edit: Toggle Line Comment", .shortcut = "Ctrl+/" },
    .{ .id = .move_line_up, .label = "Edit: Move Line Up", .shortcut = "Alt+Up" },
    .{ .id = .move_line_down, .label = "Edit: Move Line Down", .shortcut = "Alt+Down" },
    .{ .id = .duplicate_line, .label = "Edit: Copy Line Down", .shortcut = "Shift+Alt+Down" },
    .{ .id = .copy_line_up, .label = "Edit: Copy Line Up", .shortcut = "Shift+Alt+Up" },
    .{ .id = .format_document, .label = "Edit: Format Document", .shortcut = "Shift+Alt+F" },
    .{ .id = .delete_line, .label = "Edit: Delete Line", .shortcut = "Ctrl+Shift+K" },
    .{ .id = .undo, .label = "Edit: Undo", .shortcut = "Ctrl+Z" },
    .{ .id = .redo, .label = "Edit: Redo", .shortcut = "Ctrl+Y" },
    .{ .id = .zoom_in, .label = "View: Zoom In", .shortcut = "Ctrl+=" },
    .{ .id = .zoom_out, .label = "View: Zoom Out", .shortcut = "Ctrl+-" },
    .{ .id = .zoom_reset, .label = "View: Reset Font Zoom", .shortcut = "Ctrl+0" },
    .{ .id = .new_file_in_workspace, .label = "File: New File in Workspace...", .shortcut = "" },
    .{ .id = .new_folder_in_workspace, .label = "File: New Folder in Workspace...", .shortcut = "" },
    .{ .id = .rename_file, .label = "File: Rename Selected / Current File...", .shortcut = "F2" },
    .{ .id = .delete_file, .label = "File: Delete Selected / Current File", .shortcut = "" },
    .{ .id = .reveal_in_explorer, .label = "File: Reveal in File Explorer", .shortcut = "" },
    .{ .id = .collapse_folders, .label = "File: Collapse All Folders", .shortcut = "" },
    .{ .id = .trigger_suggest, .label = "LSP: Trigger Suggest", .shortcut = "Ctrl+Space" },
    .{ .id = .trigger_parameter_hints, .label = "LSP: Trigger Parameter Hints", .shortcut = "Ctrl+Shift+Space" },
    .{ .id = .show_hover, .label = "LSP: Show Hover Documentation", .shortcut = "Ctrl+K Ctrl+I" },
    .{ .id = .goto_definition, .label = "LSP: Go to Definition", .shortcut = "F12" },
    .{ .id = .navigate_back, .label = "Go: Navigate Back", .shortcut = "Ctrl+Alt+Left" },
    .{ .id = .navigate_forward, .label = "Go: Navigate Forward", .shortcut = "Ctrl+Alt+Right" },
    .{ .id = .next_problem, .label = "LSP: Next Problem", .shortcut = "F8" },
    .{ .id = .prev_problem, .label = "LSP: Previous Problem", .shortcut = "Shift+F8" },
    .{ .id = .restart_lsp, .label = "LSP: Restart Language Servers", .shortcut = "" },
    .{ .id = .trust_workspace, .label = "Workspace: Trust Folder", .shortcut = "" },
    .{ .id = .revoke_workspace_trust, .label = "Workspace: Revoke Folder Trust", .shortcut = "" },
    .{ .id = .workspace_trust_status, .label = "Workspace: Show Trust Status", .shortcut = "" },
    .{ .id = .tool_status, .label = "Tools: Show Status", .shortcut = "" },
    .{ .id = .toggle_line_ending, .label = "File: Toggle Line Endings (LF / CRLF)", .shortcut = "" },
    .{ .id = .emmet_expand, .label = "Emmet: Expand Abbreviation", .shortcut = "Ctrl+E" },
};

test "project search is discoverable in the command palette" {
    for (catalog) |entry| {
        if (std.mem.eql(u8, entry.shortcut, "Ctrl+Shift+F")) {
            try std.testing.expectEqualStrings("Search: Find in Files...", entry.label);
            return;
        }
    }
    return error.ProjectSearchCommandMissing;
}

test "command catalog has unique ids" {
    for (catalog, 0..) |a, i| {
        for (catalog[i + 1 ..]) |b| {
            try std.testing.expect(a.id != b.id);
        }
    }
}

test "tool status is discoverable in the command palette" {
    for (catalog) |entry| {
        if (std.mem.eql(u8, entry.label, "Tools: Show Status")) return;
    }
    return error.ToolStatusCommandMissing;
}
