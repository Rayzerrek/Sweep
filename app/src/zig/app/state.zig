const std = @import("std");
const platform = @import("../windows/platform.zig");
const doc_mod = @import("../editor/document.zig");
const syntax = @import("../editor/syntax.zig");
const settings_mod = @import("../workspace/settings.zig");
const file_tree = @import("../workspace/file_tree.zig");
const pane_tree = @import("../workspace/pane_tree.zig");
const ghostty_api = @import("../terminal/ghostty_api.zig");
const term_sess = @import("../terminal/terminal_session.zig");
const web_link = @import("../terminal/web_link.zig");
const shell_profiles = @import("../terminal/shell_profile.zig");
const custom_shell = @import("../terminal/custom_shell.zig");
const shell_settings = @import("shell_settings.zig");
const scrollbar_mod = @import("scrollbar.zig");
const tab_bar_mod = @import("tab_bar.zig");
const context_menu_mod = @import("context_menu.zig");
const motion = @import("motion.zig");
const lsp_mod = @import("lsp.zig");
const css_frameworks_mod = @import("css_frameworks.zig");
const intellisense_ui = @import("intellisense_ui.zig");
const file_index = @import("file_index.zig");
const format_save = @import("format_save.zig");
const workspace_trust = @import("workspace_trust.zig");

pub const Document = doc_mod.Document;
pub const Settings = settings_mod.Settings;
pub const FileTree = file_tree.FileTree;
pub const PaneTree = pane_tree.PaneTree;
pub const PaneSlot = pane_tree.PaneSlot;
pub const Rect = pane_tree.Rect;
pub const TerminalSession = term_sess.TerminalSession;

pub const ColumnSelection = struct {
    anchor_line: usize,
    anchor_col: usize,
    line: usize,
    col: usize,
};

pub const TerminalButton = enum {
    profiles,
    kill,
    close,

    pub fn pillBounds(pane: Rect) ?Rect {
        if (pane.width < 90 or pane.height < 34) return null;
        return .{
            .x = pane.x + pane.width - 66.0 - 12.0,
            .y = pane.y + 6.0,
            .width = 66.0,
            .height = 22.0,
        };
    }

    pub fn bounds(self: TerminalButton, pane: Rect) ?Rect {
        const pill = pillBounds(pane) orelse return null;
        const idx: f32 = switch (self) {
            .profiles => 0.0,
            .kill => 1.0,
            .close => 2.0,
        };
        return .{
            .x = pill.x + 3.0 + idx * 20.0,
            .y = pill.y + 2.0,
            .width = 20.0,
            .height = 18.0,
        };
    }

    pub fn tooltip(self: TerminalButton) struct { label: []const u8, shortcut: []const u8 } {
        return switch (self) {
            .profiles => .{ .label = "Terminal Profiles...", .shortcut = "" },
            .kill => .{ .label = "Kill Terminal Session", .shortcut = "Ctrl+Shift+Q" },
            .close => .{ .label = "Hide Terminal", .shortcut = "Ctrl+`" },
        };
    }
};

pub const TerminalButtonHit = struct { pane_id: u32, button: TerminalButton };
pub const TerminalLinkHit = struct {
    pane_id: u32,
    terminal_id: u32,
    viewport_revision: u64,
    link: term_sess.Link,
};
pub const terminal_header_h: f32 = 0;
pub const terminal_pad_x: f32 = 8;
pub const terminal_pad_y: f32 = 6;

pub const SidebarInlineKind = enum {
    none,
    new_file,
    new_folder,
    rename,
};

pub const SidebarActionKind = enum {
    open_folder,
    header_new_file,
    header_new_folder,
    header_refresh,
    header_close_folder,
    row_delete,
    row_rename,
    row_new_file,
};

pub const sidebar_header_actions = [_]SidebarActionKind{ .header_new_file, .header_new_folder, .header_refresh, .header_close_folder };

pub const SidebarActionHit = struct {
    kind: SidebarActionKind,
    node_idx: ?usize = null,
};

pub const CloseMode = enum { others, right };

pub const DeleteTarget = struct {
    path: []u8,
    is_dir: bool,
};

pub const DeletedBatch = struct {
    paths: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *DeletedBatch, gpa: std.mem.Allocator) void {
        for (self.paths.items) |p| gpa.free(p);
        self.paths.deinit(gpa);
    }
};

pub const CompletionWake = struct {
    doc_id: u32,
    revision: u64,
    head: usize,
    deadline: i64,
    trigger: ?u8,
    request_lsp: bool,
};

pub const CompletionPopup = intellisense_ui.CompletionPopup;

pub const ActiveDialog = enum {
    none,
    command_palette,
    quick_open,
    project_search,
    goto_line,
    find_replace,
    settings,
    confirm_close,
    workspace_trust,
    sidebar_rename,
    sidebar_confirm_delete,
};

pub const App = struct {
    gpa: std.mem.Allocator,
    docs: std.ArrayList(*Document),
    terminals: std.ArrayList(*TerminalSession),
    panes: PaneTree,
    tree: FileTree,
    settings: Settings,
    system_is_dark: bool = true,
    ghostty: ?ghostty_api.Api,
    ghostty_attempted: bool = false,
    shell_catalog: ?shell_profiles.Catalog = null,
    custom_shells: custom_shell.List = .{},
    ui_shells: shell_settings.Store = .{},
    shell_profiles_loaded: bool = false,
    visible_shells: [custom_shell.max_count]*const custom_shell.Profile = undefined,
    visible_shells_len: usize = 0,
    shell_profiles_omitted: bool = false,
    terminal_hover: ?TerminalButtonHit = null,
    terminal_press: ?TerminalButtonHit = null,
    terminal_hovered_pane: ?u32 = null,
    terminal_link_hover: ?TerminalLinkHit = null,
    terminal_link_press: ?TerminalLinkHit = null,
    terminal_link_uri: [web_link.max_bytes]u8 = undefined,
    selecting_terminal_pane: ?u32 = null,
    terminal_drag_x: f32 = 0,
    terminal_drag_y: f32 = 0,
    terminal_drag_alt: bool = false,
    terminal_autoscroll_last_ms: i64 = 0,
    terminal_mouse_captured_pane: ?u32 = null,
    terminal_mouse_button: u32 = 0,

    client_w: f32 = 1280,
    client_h: f32 = 800,
    dpi: f32 = 96,
    ed_cell_w: f32 = 8,
    ed_cell_h: f32 = 19,
    term_cell_w: f32 = 8,
    term_cell_h: f32 = 18,

    next_doc_id: u32 = 1,
    next_term_id: u32 = 1,
    next_pty_token: u32 = 1,

    sidebar_scroll: f32 = 0,
    target_sidebar_scroll: f32 = 0,
    hovered_sidebar_row: ?usize = null,
    sidebar_selection: file_tree.Selection = .{},
    sidebar_focused: bool = false,
    hovered_sidebar_action: ?SidebarActionKind = null,
    pressed_sidebar_btn: ?SidebarActionHit = null,
    middle_pressed_tab_doc: ?u32 = null,

    sidebar_anim_width: f32 = 0,
    sidebar_spring: motion.Spring1D = .{},
    sidebar_anim_active: bool = false,

    sidebar_hover_alpha: f32 = 0,
    last_toggled_dir_idx: ?usize = null,
    dir_expand_start_ms: f64 = 0,
    last_tick_ms_f: f64 = 0,
    pane_focus_last_id: u32 = 0,
    pane_focus_t: f32 = 1.0,

    dragging_divider_id: ?u32 = null,
    dragging_sidebar_edge: bool = false,
    selecting_editor: bool = false,
    pending_close_doc_id: ?u32 = null,
    pending_quit_after_close: bool = false,
    quit_discarded: std.ArrayList(u32) = .empty,
    save_jobs: ?*format_save.Job = null,
    restore_session: bool = true,
    session_lock: ?*anyopaque = null,
    session_restore_failed: bool = false,
    session_conflict: bool = false,
    session_layout_restored: bool = false,
    session_editor_focus: ?u32 = null,
    session_write_warned: bool = false,
    session_deadline: ?i64 = null,
    session_max_deadline: i64 = 0,
    obsolete_recovery: std.ArrayList(Document.RecoveryKey) = .empty,
    startup_thread: ?std.Thread = null,
    file_reload: @import("lifecycle/reload.zig").State = .{},
    workspace_index: ?*file_index.ScanJob = null,
    workspace_index_initial: bool = false,
    workspace_index_manual: bool = false,
    workspace_index_pending: enum { none, automatic, manual } = .none,
    workspace_index_deferred: bool = false,
    workspace_watch_initial_skip: bool = false,
    quick_open_query: std.ArrayList(u8) = .empty,
    project_search: @import("ui/project_search.zig").State = .{},
    startup_failed: bool = false,
    recovery_prune_pending: bool = true,
    startup_open_error: ?[]const u8 = null,
    initial_layout_pending: bool = true,
    config_failed: bool = false,

    cursor_visible: bool = true,
    editor_chord_deadline: ?i64 = null,
    column_selection: ?ColumnSelection = null,
    active_dialog: ActiveDialog = .none,

    scrollbars: scrollbar_mod.ScrollbarManager = .{},
    tab_bar: tab_bar_mod.TabBarState = .{},
    context_menu: context_menu_mod.ContextMenu = .{},
    lsp: lsp_mod.Manager = .{},
    css_frameworks: css_frameworks_mod.Cache = .{},
    navigation_history: @import("navigation_history.zig").History = .{},
    trust: workspace_trust.Store = .{},
    trust_prompt_pending: bool = false,
    completion_wake: ?CompletionWake = null,
    lsp_warm_deadline: ?i64 = null,
    doc_sync_deadline: ?i64 = null,
    doc_sync_doc_id: ?u32 = null,
    hover_dwell_deadline: ?i64 = null,
    hover_dwell_offset: ?usize = null,
    hover_dwell_doc_id: ?u32 = null,
    hover_active_offset: ?usize = null,
    hover_bounds: ?Rect = null,
    lsp_wake_deadline: i64 = 0,
    lsp_enabled: bool = true,
    lsp_focused_doc: ?u32 = null,
    lsp_warm_pending: bool = false,
    completion_popup: ?CompletionPopup = null,
    completion_first: usize = 0,
    completion_hover: ?usize = null,
    completion_pressed: ?usize = null,
    completion_opened_ms: f64 = 0,
    completion_was_open: bool = false,
    tab_size_overridden: bool = false,
    /// Mode Alt+Z restores after turning wrapping off, like VS Code's toggle.
    word_wrap_on_mode: settings_mod.WordWrap = .on,

    // Scratch buffers reused across frames (zero per-frame heap churn for normal lines).
    line_buf: std.ArrayList(u8) = .empty,
    tab_expand_buf: std.ArrayList(u8) = .empty,
    tokens_buf: std.ArrayList(syntax.Token) = .empty,
    render_leaves: std.ArrayList(*PaneSlot) = .empty,
    dialog_items: std.ArrayList(platform.DialogItem) = .empty,
    search_query: std.ArrayList(u8) = .empty,
    replace_query: std.ArrayList(u8) = .empty,
    sidebar_target_path: std.ArrayList(u8) = .empty,
    sidebar_target_is_dir: bool = false,
    sidebar_delete_targets: std.ArrayList(DeleteTarget) = .empty,
    deleted_batches: std.ArrayList(DeletedBatch) = .empty,

    sidebar_inline_kind: SidebarInlineKind = .none,
    sidebar_inline_parent_node: ?usize = null,
    sidebar_inline_target_node: ?usize = null,
    sidebar_inline_depth: u16 = 0,
    sidebar_inline_insert_vis_idx: usize = 0,
    sidebar_inline_buf: std.ArrayList(u8) = .empty,
    sidebar_inline_cursor: usize = 0,
    sidebar_inline_anchor: usize = 0,

    pub fn findDoc(self: *const App, doc_id: u32) ?*Document {
        for (self.docs.items) |d| {
            if (d.id == doc_id) return d;
        }
        return null;
    }

    pub fn findDocByPath(self: *const App, path: []const u8) ?*Document {
        var case_alias = false;
        for (self.docs.items) |doc| {
            const opened = doc.path orelse continue;
            if (std.mem.eql(u8, opened, path)) return doc;
            if (std.ascii.eqlIgnoreCase(opened, path)) case_alias = true;
        }
        if (!case_alias) return null;

        // Case folding only finds candidates. A case-sensitive directory can contain both spellings.
        var target: workspace_trust.PathBuffer = undefined;
        var target_len: usize = 0;
        if (platform.c.sweep_final_path(path.ptr, path.len, false, &target, target.len, &target_len) != 1) return null;
        var candidate: workspace_trust.PathBuffer = undefined;
        for (self.docs.items) |doc| {
            const opened = doc.path orelse continue;
            if (!std.ascii.eqlIgnoreCase(opened, path)) continue;
            var candidate_len: usize = 0;
            if (platform.c.sweep_final_path(opened.ptr, opened.len, false, &candidate, candidate.len, &candidate_len) != 1) continue;
            if (std.mem.eql(u8, target[0..target_len], candidate[0..candidate_len])) return doc;
        }
        return null;
    }

    pub fn findTerminal(self: *const App, term_id: u32) ?*TerminalSession {
        for (self.terminals.items) |t| {
            if (t.id == term_id) return t;
        }
        return null;
    }

    pub fn activeEditorDoc(self: *const App) ?*Document {
        if (self.panes.focusedLeaf()) |leaf| {
            if (leaf.kind == .editor) {
                if (leaf.active_doc_id) |id| {
                    if (self.findDoc(id)) |d| {
                        if (d.deferred_view == null) return d;
                    }
                }
            }
        }
        for (self.docs.items) |doc| {
            if (doc.deferred_view == null) return doc;
        }
        return null;
    }
};

pub fn baseName(path: []const u8) []const u8 {
    var i = path.len;
    while (i > 0) : (i -= 1) {
        if (path[i - 1] == '/' or path[i - 1] == '\\') return path[i..];
    }
    return path;
}

pub fn digitCount(n_in: usize) usize {
    var n = n_in;
    var count: usize = 1;
    while (n >= 10) : (n /= 10) count += 1;
    return count;
}
