const std = @import("std");
const platform = @import("../windows/platform.zig");
const doc_mod = @import("../editor/document.zig");
const syntax = @import("../editor/syntax.zig");
const theme = @import("../workspace/theme.zig");
const settings_mod = @import("../workspace/settings.zig");
const commands = @import("../workspace/commands.zig");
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
const intellisense_ui = @import("intellisense_ui.zig");
const config_mod = @import("config.zig");
const session_mod = @import("session.zig");
const format_save = @import("format_save.zig");
const formatter = @import("formatter.zig");
const workspace_trust = @import("workspace_trust.zig");
const render_frame = @import("render/frame.zig");
const render_sidebar = @import("render/sidebar.zig");
const input_keyboard = @import("input/keyboard.zig");
const input_pointer = @import("input/pointer.zig");
const ui_layout = @import("ui/layout.zig");
const ui_dialogs = @import("ui/dialogs.zig");
const ui_sidebar = @import("ui/sidebar.zig");
const ui_menus = @import("ui/menus.zig");
const ui_commands = @import("ui/commands.zig");
const ui_lsp = @import("ui/lsp_bridge.zig");

const Document = doc_mod.Document;
const Selection = doc_mod.Selection;
const Settings = settings_mod.Settings;
const CommandId = commands.CommandId;
const FileTree = file_tree.FileTree;
const file_index = @import("file_index.zig");
const PaneTree = pane_tree.PaneTree;
const PaneSlot = pane_tree.PaneSlot;
const Rect = pane_tree.Rect;
const TerminalSession = term_sess.TerminalSession;

pub const TerminalButton = enum {
    profiles,
    kill,
    close,

    pub fn bounds(self: TerminalButton, pane: Rect) ?Rect {
        if (pane.width < 68 or pane.height < terminal_header_h) return null;
        const offset_from_right: f32 = switch (self) {
            .close => 23,
            .kill => 44,
            .profiles => 65,
        };
        return .{
            .x = pane.x + pane.width - offset_from_right,
            .y = pane.y + 2,
            .width = 20,
            .height = terminal_header_h - 4,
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
pub const terminal_header_h: f32 = 22;
pub const terminal_pad_x: f32 = 7;
pub const terminal_pad_y: f32 = 3;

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

pub const CompletionWake = struct {
    doc_id: u32,
    revision: u64,
    head: usize,
    deadline: i64,
    trigger: ?u8,
};

pub const CompletionPopup = intellisense_ui.CompletionPopup;

pub const ActiveDialog = enum {
    none,
    command_palette,
    quick_open,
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
    terminal_link_hover: ?TerminalLinkHit = null,
    terminal_link_press: ?TerminalLinkHit = null,
    terminal_link_uri: [web_link.max_bytes]u8 = undefined,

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
    selected_sidebar_node: ?usize = null,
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
    workspace_index: ?*file_index.ScanJob = null,
    workspace_index_initial: bool = false,
    workspace_index_manual: bool = false,
    workspace_index_pending: enum { none, automatic, manual } = .none,
    workspace_index_deferred: bool = false,
    quick_open_query: std.ArrayList(u8) = .empty,
    startup_failed: bool = false,
    recovery_prune_pending: bool = true,
    startup_open_error: ?[]const u8 = null,
    initial_layout_pending: bool = true,
    config_failed: bool = false,

    cursor_visible: bool = true,
    editor_chord_deadline: ?i64 = null,
    column_selection: ?input_keyboard.ColumnSelection = null,
    active_dialog: ActiveDialog = .none,

    scrollbars: scrollbar_mod.ScrollbarManager = .{},
    tab_bar: tab_bar_mod.TabBarState = .{},
    context_menu: context_menu_mod.ContextMenu = .{},
    lsp: lsp_mod.Manager = .{},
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
    completion_sel_y: f32 = 0,
    completion_sel_init: bool = false,
    tab_size_overridden: bool = false,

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

    sidebar_inline_kind: SidebarInlineKind = .none,
    sidebar_inline_parent_node: ?usize = null,
    sidebar_inline_target_node: ?usize = null,
    sidebar_inline_depth: u16 = 0,
    sidebar_inline_insert_vis_idx: usize = 0,
    sidebar_inline_buf: std.ArrayList(u8) = .empty,
    sidebar_inline_cursor: usize = 0,
    sidebar_inline_anchor: usize = 0,

    pub fn init(gpa: std.mem.Allocator) !*App {
        const self = try gpa.create(App);
        errdefer gpa.destroy(self);

        var panes = try PaneTree.initEditor(gpa, null);
        errdefer panes.deinit(gpa);

        self.* = .{
            .gpa = gpa,
            .docs = .empty,
            .terminals = .empty,
            .panes = panes,
            .tree = FileTree.init(),
            .settings = .{},
            .ghostty = null,
            .ghostty_attempted = false,
        };
        self.sidebar_anim_width = if (self.settings.show_sidebar) self.settings.sidebar_width else 0;
        return self;
    }

    pub fn deinit(self: *App) void {
        if (self.workspace_index) |job| job.cancel();
        self.quick_open_query.deinit(self.gpa);
        while (self.save_jobs) |job| {
            self.save_jobs = job.next;
            job.thread.join();
            job.destroy(self.gpa);
        }
        self.lsp.deinit(self.gpa);
        self.trust.deinit(self.gpa);
        self.quit_discarded.deinit(self.gpa);
        self.obsolete_recovery.deinit(self.gpa);
        if (self.session_lock) |lock| platform.c.sweep_unlock_session(lock);
        self.clearDialogBuffers();
        self.dialog_items.deinit(self.gpa);
        self.line_buf.deinit(self.gpa);
        self.tab_expand_buf.deinit(self.gpa);
        self.tokens_buf.deinit(self.gpa);
        self.render_leaves.deinit(self.gpa);
        self.search_query.deinit(self.gpa);
        self.replace_query.deinit(self.gpa);
        self.sidebar_target_path.deinit(self.gpa);
        self.sidebar_inline_buf.deinit(self.gpa);

        for (self.terminals.items) |t| {
            t.deinit(self.gpa);
            self.gpa.destroy(t);
        }
        self.terminals.deinit(self.gpa);
        self.custom_shells.deinit(self.gpa);
        self.ui_shells.deinit(self.gpa);
        platform.c.sweep_pty_drain_closed();

        for (self.docs.items) |d| {
            d.deinit(self.gpa);
            self.gpa.destroy(d);
        }
        self.docs.deinit(self.gpa);

        self.panes.deinit(self.gpa);
        self.tree.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    fn ensureGhostty(self: *App) ?*const ghostty_api.Api {
        if (!self.ghostty_attempted) {
            self.ghostty_attempted = true;
            self.ghostty = ghostty_api.Api.load() catch null;
        }
        return if (self.ghostty) |*api| api else null;
    }

    fn loadConfig(gpa: std.mem.Allocator) !config_mod.Config {
        var ptr: [*c]u8 = null;
        var len: usize = 0;
        switch (platform.c.sweep_read_config(&ptr, &len)) {
            0 => return .{},
            1 => {},
            else => return error.ConfigReadFailed,
        }
        defer platform.c.sweep_free_buffer(ptr);
        return try config_mod.parseBytes(gpa, ptr[0..len]);
    }

    pub fn run(self: *App, smoke_test: bool) !i32 {
        const cfg = if (smoke_test) config_mod.Config{} else loadConfig(self.gpa) catch blk: {
            self.config_failed = true;
            break :blk config_mod.Config{};
        };
        self.settings = cfg.editor;
        // The last choice made in the app overrides the Lua startup default.
        if (!smoke_test) {
            switch (platform.c.sweep_theme_preference()) {
                0 => self.settings.theme = .dark,
                1 => self.settings.theme = .light,
                2 => self.settings.theme = .auto,
                else => {},
            }
            self.refreshSystemAppearance();
        }
        self.custom_shells = cfg.custom_shells;
        self.tab_size_overridden = !smoke_test and cfg.tab_size_set;
        self.restore_session = !smoke_test and cfg.restore_session;
        self.lsp_enabled = !smoke_test and cfg.lsp_enabled;
        self.lsp.workspace_tools = cfg.workspace_tools;
        self.lsp.setSearchPaths(cfg.lspSearchPaths());
        self.trust.loaded = smoke_test;
        self.lsp.trust = &self.trust;
        const show_sidebar = self.settings.show_sidebar;
        const load_in_background = !smoke_test and (self.restore_session or platform.c.sweep_get_args_count() > 1);
        if (!load_in_background) try self.loadStartupState(show_sidebar, smoke_test);
        if (smoke_test) {
            const api = self.ensureGhostty() orelse return error.TerminalUnavailable;
            try term_sess.smokeTestLinks(self.gpa, api, self.currentAppearance().terminal);
        }

        const callbacks = platform.WindowCallbacks{
            .context = self,
            .resize = onResize,
            .paint = onPaint,
            .key = input_keyboard.onKey,
            .text = input_keyboard.onText,
            .paste = input_keyboard.onPaste,
            .scroll = input_pointer.onScroll,
            .mouse_button = input_pointer.onMouseButton,
            .mouse_move = input_pointer.onMouseMove,
            .cancel_input = input_pointer.onCancelInput,
            .drop_file = input_pointer.onDropFile,
            .pty_output = onPtyOutput,
            .pty_exited = onPtyExited,
            .pty_started = onPtyStarted,
            .lsp_message = ui_lsp.onLspMessage,
            .lsp_wake = ui_lsp.onLspWake,
            .formatter_done = onFormatterDone,
            .tick = onTick,
            .cursor_wake = onCursorWake,
            .session_wake = onSessionWake,
            .close_requested = onCloseRequested,
            .dialog_event = ui_dialogs.onDialogEvent,
            .settings_add_shell = onSettingsAddShell,
            .await_startup_state = if (load_in_background) onAwaitStartupState else null,
            .workspace_index_wake = onWorkspaceIndexWake,
            .workspace_changed = onWorkspaceChanged,
            .workspace_trust_prompt = ui_commands.onWorkspaceTrustPrompt,
            .system_theme_changed = ui_layout.onSystemThemeChanged,
        };

        platform.c.sweep_window_set_transparent_background(self.settings.transparent_background);
        platform.c.sweep_window_set_mouse_hide_while_typing(self.settings.mouse_hide_while_typing);
        self.syncPlatformThemeAndMetrics();
        self.applyFontSettings();
        if (load_in_background) {
            // Only the worker owns the workspace until Win32 finishes setting up
            // the renderer. No App input or paint callbacks run before the join.
            self.startup_thread = std.Thread.spawn(.{}, loadStartupWorker, .{ self, show_sidebar }) catch blk: {
                try self.loadStartupState(show_sidebar, false);
                break :blk null;
            };
        }
        defer self.joinStartup();
        const code = platform.c.sweep_window_run(callbacks, smoke_test);
        return code;
    }

    fn loadStartupState(self: *App, show_sidebar: bool, smoke_test: bool) !void {
        const explicit = if (smoke_test) false else try self.processStartupArgs();
        if (self.restore_session) {
            self.session_lock = platform.c.sweep_lock_session();
            if (self.session_lock != null) self.restoreSession(!explicit) catch {
                self.session_restore_failed = true;
            };
        }
        self.settings.show_sidebar = self.tree.root_path != null and show_sidebar;
        self.sidebar_anim_width = if (self.settings.show_sidebar) self.settings.sidebar_width else 0;
        self.sidebar_spring.snap(self.sidebar_anim_width);
        self.sidebar_anim_active = false;
        if (self.docs.items.len == 0) _ = try self.newScratchDoc();
    }

    fn loadStartupWorker(self: *App, show_sidebar: bool) void {
        self.loadStartupState(show_sidebar, false) catch {
            self.startup_failed = true;
        };
    }

    fn joinStartup(self: *App) void {
        if (self.startup_thread) |thread| {
            thread.join();
            self.startup_thread = null;
        }
    }

    fn onAwaitStartupState(ctx: ?*anyopaque) callconv(.c) bool {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        self.joinStartup();
        return !self.startup_failed;
    }

    fn processStartupArgs(self: *App) !bool {
        const argc = platform.c.sweep_get_args_count();
        var arg_buf: [4096]u8 = undefined;
        var explicit = false;
        var i: usize = 1;
        while (i < argc) : (i += 1) {
            var len: usize = 0;
            if (!platform.c.sweep_get_arg(i, &arg_buf, arg_buf.len, &len)) continue;
            const arg = arg_buf[0..len];
            if (std.mem.eql(u8, arg, "--smoke-test")) continue;
            explicit = true;
            const path = platform.absolutePath(self.gpa, arg) catch continue;
            defer self.gpa.free(path);
            switch (platform.c.sweep_path_kind(path.ptr, path.len)) {
                platform.c.SWEEP_PATH_DIRECTORY => try self.openFolder(path, .explicit),
                platform.c.SWEEP_PATH_FILE => try self.openFile(path),
                else => {},
            }
        }
        return explicit;
    }

    fn restoreSession(self: *App, restore_workspace: bool) !void {
        const saved = (try session_mod.load(self.gpa)) orelse return;
        defer saved.deinit();
        const state = saved.value;
        if (restore_workspace) {
            if (state.folder) |folder| {
                if (platform.c.sweep_path_is_dir(folder.ptr, folder.len)) self.openFolder(folder, .restore) catch {};
            }
        }

        for (state.tabs) |tab| self.next_doc_id = @max(self.next_doc_id, tab.id + 1);
        for (state.tabs) |tab| {
            if (tab.recovery == null and !restore_workspace) continue;
            const id = if (restore_workspace or self.findDoc(tab.id) == null) tab.id else blk: {
                defer self.next_doc_id += 1;
                break :blk self.next_doc_id;
            };
            try self.docs.ensureUnusedCapacity(self.gpa, 1);
            if (try self.restoreTab(tab, id, restore_workspace)) |doc| self.docs.appendAssumeCapacity(doc);
        }
        if (!restore_workspace) {
            if (self.focusedEditorDocument() == null and self.docs.items.len != 0) {
                self.assignDocToFocusedEditorPane(self.docs.items[0].id);
            }
            return;
        }

        var panes = try PaneTree.initEditorLayout(self.gpa, state.layout, state.active orelse if (self.docs.items.len != 0) self.docs.items[0].id else null);
        errdefer panes.deinit(self.gpa);
        var leaves: std.ArrayList(*PaneSlot) = .empty;
        defer leaves.deinit(self.gpa);
        try panes.collectLeaves(self.gpa, &leaves);
        for (leaves.items) |leaf| {
            if (self.findDoc(leaf.active_doc_id orelse continue)) |doc| {
                if (self.ensureDocLoaded(doc)) continue;
            }
            leaf.active_doc_id = null;
        }
        const fallback = panes.focusedLeaf().?.active_doc_id orelse blk: {
            for (leaves.items) |leaf| {
                if (leaf.active_doc_id) |id| break :blk id;
            }
            const doc = self.firstUsableDoc() orelse try self.newScratchDoc();
            break :blk doc.id;
        };
        for (leaves.items) |leaf| {
            if (leaf.active_doc_id == null) leaf.active_doc_id = fallback;
        }
        self.panes.deinit(self.gpa);
        self.panes = panes;
        self.session_layout_restored = true;
    }

    fn restoreTab(self: *App, tab: session_mod.Tab, id: u32, restore_workspace: bool) !?*Document {
        if (tab.recovery) |recovery| {
            const snapshot = session_mod.readRecovery(recovery.key) catch blk: {
                // Do not replace the manifest if a snapshot could not be read.
                self.session_restore_failed = true;
                break :blk null;
            };
            if (snapshot) |buffer| {
                defer buffer.deinit();
                var path = tab.path;
                var baseline = recovery.base;
                var dirty = true;
                var recovered_name: ?[]const u8 = null;
                defer if (recovered_name) |name| self.gpa.free(name);
                if (path) |original| {
                    const disk = platform.readFileAlloc(self.gpa, original, .bytes) catch null;
                    defer if (disk) |bytes| self.gpa.free(bytes);
                    const on_disk = if (disk) |bytes| session_mod.digest(bytes) else null;
                    const disposition = if (disk) |bytes|
                        session_mod.recoveryDisposition(baseline, bytes, on_disk.?, buffer.bytes)
                    else
                        .detached;
                    if (disposition == .already_saved) {
                        // Keep the snapshot on disk until session.json drops its reference.
                        self.obsolete_recovery.append(self.gpa, recovery.key) catch {};
                        if (!restore_workspace) return null;
                        dirty = false;
                        baseline = on_disk;
                    } else if (disposition == .detached or self.findDocByPath(original) != null) {
                        path = null;
                        baseline = null;
                        self.session_conflict = true;
                        recovered_name = try std.fmt.allocPrint(self.gpa, "Recovered - {s}", .{baseName(original)});
                    }
                }
                const doc = try self.gpa.create(Document);
                errdefer self.gpa.destroy(doc);
                doc.* = try Document.initFromFileBytes(self.gpa, id, path, buffer.bytes);
                errdefer doc.deinit(self.gpa);
                if (path == null) try self.restoreUntitledName(doc, recovered_name orelse tab.name);
                doc.disk_digest = baseline;
                if (dirty) {
                    doc.markRecovered();
                    doc.recovery_key = recovery.key;
                    doc.recovery_revision = doc.table.revision;
                }
                self.applyDocSettings(doc);
                self.restoreDocView(doc, tab.view());
                return doc;
            }
            // Missing recovery snapshot: keep the existing manifest intact and warn the user.
            self.session_restore_failed = true;
        }
        if (!restore_workspace) return null;

        if (tab.path) |path| {
            if (self.findDocByPath(path) != null) return null;
        }
        const doc = try self.gpa.create(Document);
        errdefer self.gpa.destroy(doc);
        if (tab.path) |path| {
            doc.* = try Document.initFromFileBytes(self.gpa, id, path, "");
            doc.deferred_view = tab.view();
        } else {
            doc.* = try Document.initEmpty(self.gpa, id, tab.name orelse "untitled");
            self.restoreDocView(doc, tab.view());
        }
        self.applyDocSettings(doc);
        return doc;
    }

    fn restoreUntitledName(self: *App, doc: *Document, name: ?[]const u8) !void {
        const replacement = try self.gpa.dupe(u8, name orelse return);
        self.gpa.free(doc.display_name);
        doc.display_name = replacement;
    }

    fn findDocByPath(self: *const App, path: []const u8) ?*Document {
        for (self.docs.items) |doc| {
            if (std.ascii.eqlIgnoreCase(doc.path orelse continue, path)) return doc;
        }
        return null;
    }

    fn restoreDocView(self: *App, doc: *Document, view: Document.View) void {
        var caret = @min(view.caret, doc.table.totalBytes());
        while (caret != 0) : (caret -= 1) {
            const byte = doc.table.byteAt(caret) orelse break;
            if (byte & 0xc0 != 0x80) break;
        }
        doc.cursors.items.items[0] = Selection.caret(caret);
        if (self.initial_layout_pending) {
            // Defer scroll clamping until DirectWrite font metrics arrive in finishInitialLayout.
            doc.pending_view = view;
            return;
        }
        doc.pending_view = null;
        const caret_y = self.ed_cell_h * @as(f32, @floatFromInt(doc.table.offsetToLineCol(caret).line));
        const max_y = self.ed_cell_h * @as(f32, @floatFromInt(doc.lineCount() - 1));
        const max_x = self.ed_cell_w * @as(f32, @floatFromInt(doc.table.totalBytes())) * @as(f32, @floatFromInt(doc.tab_size));
        doc.scroll_y = @min(view.scroll_y orelse caret_y, max_y);
        doc.target_scroll_y = doc.scroll_y;
        doc.scroll_x = @min(view.scroll_x orelse 0, max_x);
        doc.target_scroll_x = doc.scroll_x;
    }

    pub fn ensureDocLoaded(self: *App, doc: *Document) bool {
        const view = doc.deferred_view orelse return true;
        const loaded = self.readNamedDoc(doc.id, doc.path.?) catch |err| {
            self.reportOpenError(err);
            return false;
        };
        doc.deinit(self.gpa);
        doc.* = loaded;
        self.restoreDocView(doc, view);
        return true;
    }

    fn firstUsableDoc(self: *App) ?*Document {
        for (self.docs.items) |doc| {
            if (doc.deferred_view == null) return doc;
        }
        for (self.docs.items) |doc| {
            if (self.ensureDocLoaded(doc)) return doc;
        }
        return null;
    }

    fn snapshotDocument(self: *App, doc: *const Document) !Document.RecoveryKey {
        if (doc.table.totalBytes() > session_mod.max_recovery_bytes) return error.RecoveryTooLarge;
        if (doc.table.singleSlice()) |bytes| return session_mod.writeRecovery(bytes);
        const bytes = try doc.exportBytes(self.gpa);
        defer self.gpa.free(bytes);
        return session_mod.writeRecovery(bytes);
    }

    fn rememberSession(self: *App) !void {
        const Update = struct { doc: *Document, key: ?Document.RecoveryKey };
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const scratch = arena.allocator();
        const tabs = try scratch.alloc(session_mod.Tab, self.docs.items.len);
        const updates = try scratch.alloc(Update, tabs.len);
        var prune_keys: std.ArrayList(Document.RecoveryKey) = .empty;
        if (self.recovery_prune_pending) try prune_keys.ensureTotalCapacity(scratch, tabs.len);
        var update_count: usize = 0;
        var committed = false;
        defer if (!committed) {
            for (updates[0..update_count]) |update| {
                if (update.key) |key| session_mod.removeRecovery(key);
            }
        };
        var snapshot_error: ?anyerror = null;
        for (self.docs.items, tabs) |doc, *tab| {
            const view: Document.View = doc.deferred_view orelse doc.pending_view orelse .{
                .caret = doc.cursors.primarySelection().head,
                .scroll_x = doc.target_scroll_x,
                .scroll_y = doc.target_scroll_y,
            };
            const dirty = doc.isDirty() and std.mem.indexOfScalar(u32, self.quit_discarded.items, doc.id) == null;
            const key = if (!dirty) null else if (doc.recovery_key != null and doc.recovery_revision == doc.table.revision)
                doc.recovery_key
            else
                self.snapshotDocument(doc) catch |err| blk: {
                    // A large or unwritable buffer must not block other recovery.
                    snapshot_error = err;
                    break :blk doc.recovery_key;
                };
            if (!std.meta.eql(key, doc.recovery_key)) {
                updates[update_count] = .{ .doc = doc, .key = key };
                update_count += 1;
            }
            if (self.recovery_prune_pending) {
                if (key) |snapshot| prune_keys.appendAssumeCapacity(snapshot);
            }
            tab.* = .{
                .id = doc.id,
                .path = doc.path,
                .name = if (doc.path == null) doc.display_name else null,
                .caret = view.caret,
                .scroll_x = view.scroll_x,
                .scroll_y = view.scroll_y,
                .recovery = if (key) |snapshot| .{ .key = snapshot, .base = doc.disk_digest } else null,
            };
        }

        var editor_panes = self.panes;
        if (editor_panes.focusedLeaf()) |leaf| {
            if (leaf.kind == .terminal) {
                if (self.session_editor_focus) |id| {
                    if (editor_panes.findLeaf(id) != null) editor_panes.focused_pane_id = id;
                }
            }
        }
        const layout = try editor_panes.exportEditorLayout(scratch);
        var active: ?u32 = if (layout.focused) |index| layout.nodes[index].editor.tab else null;
        if (active == null) {
            for (layout.nodes) |node| {
                if (node == .editor) {
                    active = node.editor.tab;
                    break;
                }
            }
        }
        if (active == null and tabs.len != 0) active = tabs[0].id;
        try session_mod.save(scratch, .{ .folder = self.tree.root_path, .tabs = tabs, .active = active, .layout = layout });
        committed = true;
        // Old snapshots remain readable until the new manifest is durable.
        for (updates[0..update_count]) |update| {
            self.removeDocRecovery(update.doc);
            update.doc.recovery_key = update.key;
            update.doc.recovery_revision = update.doc.table.revision;
        }
        if (self.session_lock != null and !self.session_restore_failed) {
            for (self.obsolete_recovery.items) |stale| session_mod.removeRecovery(stale);
        }
        self.obsolete_recovery.clearRetainingCapacity();
        // Sweep orphaned files once, after a successful checkpoint rather than before first paint.
        if (self.recovery_prune_pending) {
            session_mod.pruneRecovery(prune_keys.items);
            self.recovery_prune_pending = false;
        }
        if (snapshot_error) |err| return err;
    }

    fn removeDocRecovery(self: *App, doc: *Document) void {
        if (self.session_lock != null and !self.session_restore_failed) {
            if (doc.recovery_key) |key| session_mod.removeRecovery(key);
        }
        doc.recovery_key = null;
    }

    fn flushSession(self: *App) bool {
        if (self.session_lock == null or self.session_restore_failed or self.initial_layout_pending) return false;
        self.session_deadline = null;
        platform.c.sweep_window_schedule_session_wake(0);
        self.rememberSession() catch |err| {
            if (!self.session_write_warned) self.showToast(platform.c.SWEEP_NOTICE_WARNING, "Session recovery not updated", @errorName(err));
            self.session_write_warned = true;
            return false;
        };
        self.session_write_warned = false;
        return true;
    }

    pub fn scheduleSession(self: *App) void {
        if (self.session_lock == null or self.session_restore_failed or self.initial_layout_pending) return;
        const delay = 750;
        const now = platform.tickMs();
        if (self.session_deadline == null) {
            self.session_max_deadline = now + 4000;
            platform.c.sweep_window_schedule_session_wake(delay);
        }
        self.session_deadline = @min(now + delay, self.session_max_deadline);
    }

    fn onSessionWake(ctx: ?*anyopaque) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        const deadline = self.session_deadline orelse return;
        const now = platform.tickMs();
        if (deadline > now) {
            platform.c.sweep_window_schedule_session_wake(@intCast(deadline - now));
            return;
        }
        self.session_deadline = null;
        self.rememberSession() catch |err| {
            if (!self.session_write_warned) self.showToast(platform.c.SWEEP_NOTICE_WARNING, "Session recovery not updated", @errorName(err));
            self.session_write_warned = true;
            return;
        };
        self.session_write_warned = false;
    }

    pub fn effectiveTabSize(self: *const App, lang: syntax.Language) u8 {
        return if (self.tab_size_overridden) self.settings.tab_size else lang.defaultTabSize();
    }

    fn applyDocSettings(self: *const App, doc: *Document) void {
        doc.tab_size = self.effectiveTabSize(doc.language);
        doc.insert_spaces = self.settings.insert_spaces;
        doc.auto_closing_brackets = self.settings.auto_closing_brackets;
        doc.auto_indent = self.settings.auto_indent;
    }

    fn readNamedDoc(self: *const App, id: u32, path: []const u8) !Document {
        const bytes = try platform.readFileAlloc(self.gpa, path, .text);
        errdefer self.gpa.free(bytes);
        var doc = try Document.initFromOwnedFileBytes(self.gpa, id, path, bytes);
        if (self.restore_session) doc.disk_digest = session_mod.digest(bytes);
        self.applyDocSettings(&doc);
        return doc;
    }

    fn reportOpenError(self: *App, err: anyerror) void {
        const message = switch (err) {
            error.UnsupportedTextFile => "Sweep opens UTF-8 text files, not binary files or other encodings.",
            error.FileTooLarge => "The file exceeds the 256 MiB limit.",
            else => @errorName(err),
        };
        if (self.initial_layout_pending) {
            self.startup_open_error = message;
        } else {
            self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Open Failed", message);
        }
    }

    pub fn newScratchDoc(self: *App) !*Document {
        const id = self.next_doc_id;
        self.next_doc_id += 1;
        var name_buf: [32]u8 = undefined;
        const name = if (id == 1) "untitled" else try std.fmt.bufPrint(&name_buf, "untitled-{d}", .{id});
        const doc = try self.gpa.create(Document);
        errdefer self.gpa.destroy(doc);
        doc.* = try Document.initEmpty(self.gpa, id, name);
        errdefer doc.deinit(self.gpa);
        self.applyDocSettings(doc);
        try self.docs.append(self.gpa, doc);
        self.assignDocToFocusedEditorPane(doc.id);
        if (!self.initial_layout_pending) self.updateWindowTitle();
        return doc;
    }

    pub fn openFile(self: *App, path: []const u8) !void {
        // Focus existing tab if already open.
        if (self.findDocByPath(path)) |doc| {
            self.sidebar_focused = false;
            self.assignDocToFocusedEditorPane(doc.id);
            if (!self.initial_layout_pending) {
                self.updateWindowTitle();
                platform.c.sweep_window_invalidate();
            }
            return;
        }

        var loaded = self.readNamedDoc(self.next_doc_id, path) catch |err| {
            self.reportOpenError(err);
            return;
        };
        errdefer loaded.deinit(self.gpa);
        const doc = try self.gpa.create(Document);
        errdefer self.gpa.destroy(doc);
        doc.* = loaded;
        self.next_doc_id += 1;

        // Replace untouched initial empty scratch doc.
        if (self.docs.items.len == 1 and self.panes.root.?.kind == .leaf and
            self.docs.items[0].path == null and !self.docs.items[0].isDirty() and self.docs.items[0].table.totalBytes() == 0)
        {
            const old = self.docs.items[0];
            if (old.recovery_key) |key| self.obsolete_recovery.append(self.gpa, key) catch {};
            old.deinit(self.gpa);
            self.gpa.destroy(old);
            self.docs.items[0] = doc;
        } else {
            try self.docs.append(self.gpa, doc);
        }

        self.sidebar_focused = false;
        self.assignDocToFocusedEditorPane(doc.id);
        if (!self.initial_layout_pending) {
            self.updateWindowTitle();
            self.resetCursorBlink();
            platform.c.sweep_window_invalidate();
        }
    }

    pub fn openFolder(self: *App, dir_path: []const u8, source: enum { explicit, restore }) !void {
        if (!self.initial_layout_pending) self.stopWorkspaceTools(null);
        try self.tree.setRoot(self.gpa, dir_path);
        self.dismissWorkspaceTrustPrompt();
        const prompt_was_pending = self.trust_prompt_pending;
        self.trust_prompt_pending = source == .explicit;
        defer if (!prompt_was_pending) self.queueWorkspaceTrustPrompt();
        self.cancelWorkspaceIndex();
        if (self.sidebar_inline_kind != .none) self.cancelSidebarInline();
        self.context_menu.close();
        self.pressed_sidebar_btn = null;
        self.last_toggled_dir_idx = null;
        self.hovered_sidebar_row = null;
        self.hovered_sidebar_action = null;
        self.selected_sidebar_node = null;
        self.sidebar_scroll = 0;
        self.target_sidebar_scroll = 0;
        self.scheduleSession();
        self.workspace_index_initial = true;
        if (!self.initial_layout_pending) {
            self.startSidebarToggle(true);
            platform.c.sweep_window_invalidate();
            if (self.watchWorkspace()) return;
        }
        errdefer self.workspace_index_initial = false;
        self.workspace_index = try file_index.ScanJob.start(self.gpa, self.tree.root_path.?, self.workspaceIndexTarget());
    }

    pub fn closeFolder(self: *App) void {
        if (self.tree.root_path == null) return;
        self.trust_prompt_pending = false;
        self.dismissWorkspaceTrustPrompt();
        _ = platform.c.sweep_window_watch_workspace(null, 0, null);
        self.cancelWorkspaceIndex();
        self.cancelSidebarInline();
        self.context_menu.close();
        self.pressed_sidebar_btn = null;
        self.stopWorkspaceTools(null);
        self.tree.clear(self.gpa);
        self.scheduleSession();
        self.selected_sidebar_node = null;
        self.hovered_sidebar_row = null;
        self.hovered_sidebar_action = null;
        self.last_toggled_dir_idx = null;
        self.sidebar_scroll = 0;
        self.target_sidebar_scroll = 0;
        self.sidebar_focused = false;
    }

    pub fn refreshFileTree(self: *App, extra_expand_rel: ?[]const u8) !void {
        const root = self.tree.root_path orelse return;
        var next: FileTree = .init();
        defer next.deinit(self.gpa);
        try next.setRoot(self.gpa, root);
        try file_index.scan(&next, self.gpa, root);
        try self.installFileTree(&next, extra_expand_rel);
        self.cancelWorkspaceIndex();
    }

    fn installFileTree(self: *App, next: *FileTree, extra_expand_rel: ?[]const u8) !void {
        self.selected_sidebar_node = try next.inheritView(self.gpa, &self.tree, self.selected_sidebar_node, extra_expand_rel);
        std.mem.swap(FileTree, &self.tree, next);
        self.hovered_sidebar_row = null;
        self.hovered_sidebar_action = null;
        self.last_toggled_dir_idx = null;
        const scroll_max = self.sidebarScrollMetrics(0).max_scroll;
        self.sidebar_scroll = @min(self.sidebar_scroll, scroll_max);
        self.target_sidebar_scroll = @min(self.target_sidebar_scroll, scroll_max);
        if (self.active_dialog == .quick_open) self.updateQuickOpenItems(self.quick_open_query.items);
        platform.c.sweep_window_invalidate();
    }

    fn workspaceIndexTarget(self: *const App) ?*anyopaque {
        return if (self.initial_layout_pending) null else platform.c.sweep_window_workspace_index_target();
    }

    fn watchWorkspace(self: *App) bool {
        const root = self.tree.root_path orelse return false;
        return platform.c.sweep_window_watch_workspace(root.ptr, root.len, file_index.changeAffectsIndex);
    }

    fn cancelWorkspaceIndex(self: *App) void {
        if (self.workspace_index) |job| job.cancel();
        self.workspace_index = null;
        self.workspace_index_initial = false;
        self.workspace_index_manual = false;
        self.workspace_index_pending = .none;
        self.workspace_index_deferred = false;
        if (!self.initial_layout_pending) platform.c.sweep_window_schedule_workspace_index_wake(false);
    }

    fn onWorkspaceChanged(ctx: ?*anyopaque, rescan: bool) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        if (rescan or (self.workspace_index_initial and self.workspace_index == null)) self.requestWorkspaceRefresh(false);
    }

    pub fn requestWorkspaceRefresh(self: *App, manual: bool) void {
        const root = self.tree.root_path orelse return;
        if (self.workspace_index != null) {
            if (manual or self.workspace_index_pending == .none) self.workspace_index_pending = if (manual) .manual else .automatic;
            return;
        }
        self.workspace_index = file_index.ScanJob.start(self.gpa, root, self.workspaceIndexTarget()) catch {
            if (manual or self.workspace_index_initial) self.reportWorkspaceIndexError();
            if (self.workspace_index_initial) {
                self.workspace_index_initial = false;
                platform.c.sweep_window_invalidate();
            }
            return;
        };
        self.workspace_index_manual = manual;
    }

    fn reportWorkspaceIndexError(self: *App) void {
        self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Workspace Index", "Could not index the workspace.");
    }

    fn sidebarUsesTreeIndices(self: *const App) bool {
        return self.sidebar_inline_kind != .none or self.pressed_sidebar_btn != null or self.scrollbars.dragging == .sidebar_v or
            (self.context_menu.is_open and self.context_menu.target_node_idx != null);
    }

    pub fn resumeWorkspaceIndex(self: *App) void {
        if (!self.workspace_index_deferred or self.sidebarUsesTreeIndices()) return;
        self.workspace_index_deferred = false;
        if (self.workspaceIndexTarget()) |target| platform.c.sweep_window_post_workspace_index_done(target);
    }

    fn onWorkspaceIndexWake(ctx: ?*anyopaque) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        const job = self.workspace_index orelse return;
        if (!job.ready()) return;
        platform.c.sweep_window_schedule_workspace_index_wake(false);
        if (self.sidebarUsesTreeIndices()) {
            self.workspace_index_deferred = true;
            return;
        }

        self.workspace_index = null;
        const initial = self.workspace_index_initial;
        const report_error = initial or self.workspace_index_manual;
        const pending = self.workspace_index_pending;
        self.workspace_index_initial = false;
        self.workspace_index_manual = false;
        self.workspace_index_pending = .none;
        self.workspace_index_deferred = false;
        defer job.release();

        if (job.take()) |tree| {
            var next = tree;
            defer next.deinit(self.gpa);
            if (!self.tree.sameStructure(&next)) self.installFileTree(&next, null) catch {
                if (report_error) self.reportWorkspaceIndexError();
            };
        } else if (report_error) {
            self.reportWorkspaceIndexError();
        }
        if (initial) platform.c.sweep_window_invalidate();
        if (pending != .none) self.requestWorkspaceRefresh(pending == .manual);
    }

    pub fn findDoc(self: *const App, doc_id: u32) ?*Document {
        for (self.docs.items) |d| {
            if (d.id == doc_id) return d;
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

    pub fn assignDocToFocusedEditorPane(self: *App, doc_id: u32) void {
        const doc = self.findDoc(doc_id) orelse return;
        if (!self.ensureDocLoaded(doc)) return;
        defer self.scheduleSession();
        self.editor_chord_deadline = null;
        self.column_selection = null;
        if (!self.initial_layout_pending) self.dismissCompletion();
        if (self.panes.focusedLeaf()) |leaf| {
            if (leaf.kind == .editor) {
                leaf.active_doc_id = doc_id;
                return;
            }
        }
        var leaves: std.ArrayList(*PaneSlot) = .empty;
        defer leaves.deinit(self.gpa);
        self.panes.collectLeaves(self.gpa, &leaves) catch return;
        for (leaves.items) |leaf| {
            if (leaf.kind == .editor) {
                leaf.active_doc_id = doc_id;
                self.panes.focused_pane_id = leaf.id;
                return;
            }
        }
    }

    pub fn saveDocument(self: *App, doc: *Document, force_dialog: bool, after: format_save.After) void {
        self.beginSave(doc, force_dialog, after) catch |err| {
            self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Save Failed", @errorName(err));
            self.finishSave(doc.id, after, false);
        };
    }

    fn beginSave(self: *App, doc: *Document, force_dialog: bool, after: format_save.After) !void {
        if (!self.ensureDocLoaded(doc)) {
            self.finishSave(doc.id, after, false);
            return;
        }
        if (force_dialog) {
            if (self.findSaveJob(doc.id)) |job| {
                if (job.after != .none) return;
            }
        }
        if (force_dialog or doc.path == null) {
            self.prepareForModal(false);
            var path_buf: [4096]u8 = undefined;
            var out_len: usize = 0;
            const ok = platform.c.sweep_save_file_dialog(
                doc.display_name.ptr,
                doc.display_name.len,
                &path_buf,
                path_buf.len,
                &out_len,
            );
            if (!ok or out_len == 0) {
                self.finishSave(doc.id, after, false);
                return;
            }
            try self.setDocumentPath(doc, path_buf[0..out_len]);
            doc.disk_digest = null;
        }
        const path = doc.path.?;

        // Repeated requests for the current snapshot share one subprocess.
        if (self.findSaveJob(doc.id)) |job| {
            job.save_requested = true;
            if (after != .none) job.after = after;
            job.discarded = false;
            job.repeat_revision = if (saveSnapshotMatches(doc, path, job)) null else doc.table.revision;
            return;
        }

        const bytes = try doc.exportBytes(self.gpa);
        var warning: ?[]const u8 = null;
        if (self.settings.format_on_save and !doc.usesLargeFileMode() and bytes.len != 0 and bytes.len <= formatter.max_bytes and formatter.supports(path)) {
            if (self.startFormatJob(doc, path, bytes, after, true)) |_| {
                return; // The job owns bytes.
            } else |err| {
                if (err != error.WorkspaceRestricted) warning = "Could not start formatter; saved without formatting.";
            }
        }
        defer self.gpa.free(bytes);
        self.finishSave(doc.id, after, self.persistDocument(doc, path, bytes, warning));
    }

    pub fn formatDocument(self: *App, doc: *Document) void {
        const path = doc.path orelse {
            self.showToast(platform.c.SWEEP_NOTICE_WARNING, "Format Document", "Save the document with a supported file extension first.");
            return;
        };
        if (!formatter.supports(path) or doc.usesLargeFileMode()) {
            self.showToast(platform.c.SWEEP_NOTICE_WARNING, "Format Document", "No compatible formatter, or the document is too large.");
            return;
        }
        if (self.findSaveJob(doc.id) != null or doc.table.totalBytes() == 0) return;
        self.startFormatJob(doc, path, null, .none, false) catch |err| switch (err) {
            error.WorkspaceRestricted => self.showToast(platform.c.SWEEP_NOTICE_INFO, "Format Document Restricted", "External tools require a trusted folder. See Workspace: Show Trust Status."),
            else => self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Format Document", "Could not start formatter."),
        };
    }

    pub fn findSaveJob(self: *const App, doc_id: u32) ?*format_save.Job {
        var next = self.save_jobs;
        while (next) |job| : (next = job.next) {
            if (job.doc_id == doc_id) return job;
        }
        return null;
    }

    fn startFormatJob(self: *App, doc: *const Document, path: []const u8, snapshot: ?[]u8, after: format_save.After, save_requested: bool) !void {
        var scratch: workspace_trust.Paths = .{};
        self.trust.ensureLoaded(self.gpa);
        const granted = try self.trust.authorize(self.tree.root_path, path, save_requested, &scratch);
        const bytes = snapshot orelse try doc.exportBytes(self.gpa);
        errdefer if (snapshot == null) self.gpa.free(bytes);
        const target = platform.c.sweep_window_formatter_target() orelse return error.NoWindow;
        const job = try self.gpa.create(format_save.Job);
        errdefer self.gpa.destroy(job);
        const owned_path = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(owned_path);
        const tool_folder = try self.gpa.dupe(u8, granted.folder);
        errdefer self.gpa.free(tool_folder);
        const tool_path = try self.gpa.dupe(u8, granted.path);
        errdefer self.gpa.free(tool_path);
        job.* = .{
            .doc_id = doc.id,
            .revision = doc.table.revision,
            .path = owned_path,
            .tool_folder = tool_folder,
            .tool_path = tool_path,
            .input = bytes,
            .target = target,
            .next = self.save_jobs,
            .after = after,
            .save_requested = save_requested,
        };
        try job.start();
        self.save_jobs = job;
    }

    fn saveSnapshotMatches(doc: *const Document, path: []const u8, job: *const format_save.Job) bool {
        return doc.table.revision == job.revision and std.mem.eql(u8, path, job.path);
    }

    fn onFormatterDone(ctx: ?*anyopaque, completed: ?*anyopaque) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        var link = &self.save_jobs;
        while (link.*) |job| : (link = &job.next) {
            if (@as(*anyopaque, @ptrCast(job)) != completed) continue;
            link.* = job.next;
            job.thread.join();
            defer job.destroy(self.gpa);
            if (job.discarded) return;
            const doc = self.findDoc(job.doc_id) orelse {
                self.finishSave(job.doc_id, job.after, false);
                return;
            };
            if (job.repeat_revision) |revision| {
                if (revision == doc.table.revision) {
                    self.saveDocument(doc, false, job.after);
                    return;
                }
            }
            const path = doc.path orelse "";
            if (job.repeat_revision != null or !saveSnapshotMatches(doc, path, job)) {
                if (job.save_requested) {
                    self.showToast(platform.c.SWEEP_NOTICE_WARNING, "Save Canceled", "Document changed during formatting. Save again.");
                } else {
                    self.showToast(platform.c.SWEEP_NOTICE_WARNING, "Format Canceled", "Document changed during formatting.");
                }
                self.finishSave(doc.id, job.after, false);
                return;
            }

            if (job.revoked.load(.acquire) or (job.result == .formatted and !workspace_trust.matchesFile(job.tool_path, path))) {
                if (job.save_requested) self.finishSave(doc.id, job.after, self.persistDocument(doc, path, job.input, null));
                return;
            }

            var bytes: []const u8 = job.input;
            var warning = if (job.save_requested) job.result.warning() else job.result.issue();
            if (job.result == .formatted) {
                const formatted = job.formattedBytes();
                const changed = doc.applyFormatted(self.gpa, bytes, formatted, platform.tickMs()) catch blk: {
                    warning = if (job.save_requested) "Could not apply formatter output; saved without formatting." else "Could not apply formatter output.";
                    break :blk false;
                };
                if (changed) {
                    bytes = formatted;
                    self.afterFormatEdit(doc);
                    if (!job.save_requested) self.markDocChanged(doc) else self.scheduleSession();
                }
            }
            if (job.save_requested) {
                self.finishSave(doc.id, job.after, self.persistDocument(doc, path, bytes, warning));
            } else {
                self.updateWindowTitle();
                if (warning) |message| self.showToast(platform.c.SWEEP_NOTICE_WARNING, "Format Document", message);
                platform.c.sweep_window_invalidate();
            }
            return;
        }
    }

    fn afterFormatEdit(self: *App, doc: *Document) void {
        if (self.focusedEditorDocument() == doc) {
            self.dismissCompletion();
            if (self.panes.focusedLeaf()) |pane| self.ensureCaretVisible(doc, pane);
        }
        if (doc.search.query.items.len != 0) {
            doc.search.findAll(self.gpa, &doc.table, doc.cursors.primarySelection().head) catch {};
            if (self.active_dialog == .find_replace and self.activeEditorDoc() == doc) {
                const current: u32 = if (doc.search.active_match) |idx| @intCast(idx + 1) else 0;
                platform.c.sweep_dialog_update_match_status(current, @intCast(doc.search.matches.items.len));
            }
        }
    }

    fn persistDocument(self: *App, doc: *Document, target_path: []const u8, bytes: []const u8, warning: ?[]const u8) bool {
        platform.writeFile(target_path, bytes) catch |err| {
            self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Save Failed", @errorName(err));
            platform.c.sweep_window_invalidate();
            return false;
        };
        doc.markSaved();
        if (self.restore_session) doc.disk_digest = session_mod.digest(bytes);
        if (doc.recovery_key != null) {
            // Only rememberSession deletes the snapshot, after session.json drops it.
            if (!self.flushSession()) self.scheduleSession();
        } else {
            self.scheduleSession();
        }
        self.lsp.saved(self.gpa, doc);
        self.updateWindowTitle();
        if (warning) |message| {
            self.showToast(platform.c.SWEEP_NOTICE_WARNING, "Saved", message);
        } else {
            self.showToast(platform.c.SWEEP_NOTICE_SUCCESS, "Saved", doc.display_name);
        }
        platform.c.sweep_window_invalidate();
        return true;
    }

    fn finishSave(self: *App, doc_id: u32, after: format_save.After, saved: bool) void {
        switch (after) {
            .none => {},
            .close_tab => if (saved) self.closeDocById(doc_id, true) catch {},
            .quit => if (saved) platform.c.sweep_window_close() else self.cancelQuitDiscards(),
        }
    }

    pub fn cancelQuitDiscards(self: *App) void {
        if (self.quit_discarded.items.len == 0) return;
        self.quit_discarded.clearRetainingCapacity();
        self.scheduleSession();
    }

    pub fn setDocumentPath(self: *App, doc: *Document, path: []const u8) !void {
        self.dismissCompletion();
        self.lsp.forget(self.gpa, doc);
        if (self.lsp_focused_doc == doc.id) self.lsp_focused_doc = null;
        try doc.setFilePath(self.gpa, path);
        if (self.findSaveJob(doc.id)) |job| job.repeat_revision = null;
        doc.tab_size = self.effectiveTabSize(doc.language);
        self.scheduleSession();
    }

    pub fn closeDocById(self: *App, doc_id: u32, force: bool) !void {
        const doc = self.findDoc(doc_id) orelse return;
        if (!force) {
            if (self.findSaveJob(doc_id)) |job| {
                if (job.after != .none or !doc.isDirty()) {
                    if (job.after == .none) job.after = .close_tab;
                    return;
                }
            }
        }
        if (!force and doc.isDirty()) {
            self.pending_close_doc_id = doc_id;
            self.openConfirmCloseDialog(doc.display_name);
            return;
        }
        var leaves: std.ArrayList(*PaneSlot) = .empty;
        defer leaves.deinit(self.gpa);
        try self.panes.collectLeaves(self.gpa, &leaves);
        const old_recovery = doc.recovery_key;
        self.dismissCompletion();
        self.lsp.forget(self.gpa, doc);
        var replacement_idx: usize = 0;
        for (self.docs.items, 0..) |d, idx| {
            if (d.id == doc_id) {
                _ = self.docs.orderedRemove(idx);
                replacement_idx = idx;
                d.deinit(self.gpa);
                self.gpa.destroy(d);
                break;
            }
        }
        var replacement: ?u32 = if (self.docs.items.len == 0) (try self.newScratchDoc()).id else null;
        for (leaves.items) |leaf| {
            if (leaf.kind != .editor or leaf.active_doc_id != doc_id) continue;
            if (replacement == null) {
                const next = self.docs.items[@min(replacement_idx, self.docs.items.len - 1)];
                const loaded = if (self.ensureDocLoaded(next)) next else self.firstUsableDoc() orelse try self.newScratchDoc();
                replacement = loaded.id;
            }
            leaf.active_doc_id = replacement;
        }
        if (old_recovery) |key| {
            self.obsolete_recovery.append(self.gpa, key) catch {};
            if (!self.flushSession()) self.scheduleSession();
        } else {
            self.scheduleSession();
        }
        self.updateWindowTitle();
        platform.c.sweep_window_invalidate();
    }

    pub fn toggleTerminal(self: *App) !void {
        // If focused pane is terminal, hide it; if another terminal is visible, focus it;
        // otherwise restore any hidden terminal sessions or open a new split.
        var leaves: std.ArrayList(*PaneSlot) = .empty;
        defer leaves.deinit(self.gpa);
        try self.panes.collectLeaves(self.gpa, &leaves);

        for (leaves.items) |leaf| {
            if (leaf.kind == .terminal) {
                if (self.panes.focused_pane_id == leaf.id) {
                    self.hideTerminalPane(leaf.id);
                    return;
                } else {
                    self.panes.focused_pane_id = leaf.id;
                    platform.c.sweep_window_invalidate();
                    return;
                }
            }
        }

        if (try self.restoreHiddenTerminals()) return;

        self.openNewTerminalSplit(null);
    }

    fn restoreHiddenTerminals(self: *App) !bool {
        var restored = false;
        for (self.terminals.items) |term| {
            if (term.pane_id != null) continue;
            const target = self.panes.focusedLeaf() orelse break;
            const ratio: f32 = if (target.kind == .terminal) 0.5 else 0.74;
            const pane_id = try self.panes.splitPane(self.gpa, target.id, .vertical, ratio, .terminal, null, term.id);
            term.pane_id = pane_id;
            term.force_full_snapshot = true;
            term.dirty = true;
            restored = true;
        }
        if (restored) {
            self.layoutWorkspace();
            platform.c.sweep_window_invalidate();
        }
        return restored;
    }

    pub fn customProfiles(self: *const App) []const *const custom_shell.Profile {
        return self.visible_shells[0..self.visible_shells_len];
    }

    fn containsCustomProfile(self: *const App, name: []const u8) bool {
        for (self.customProfiles()) |profile| {
            if (std.ascii.eqlIgnoreCase(profile.name, name)) return true;
        }
        return false;
    }

    pub fn ensureShellProfilesLoaded(self: *App) void {
        if (self.shell_profiles_loaded) return;
        self.shell_profiles_loaded = true;
        self.ui_shells = shell_settings.Store.load(self.gpa) catch .{ .writable = false };
        self.rebuildShellProfiles();
        if (!self.ui_shells.writable) {
            self.showToast(platform.c.SWEEP_NOTICE_WARNING, "Saved shell profiles could not be loaded", "Check %LOCALAPPDATA%\\Sweep\\shell-profiles.json.");
        } else if (self.shell_profiles_omitted) {
            self.showToast(platform.c.SWEEP_NOTICE_WARNING, "Some Lua shell profiles were skipped", "Check for duplicate names or more than 10 custom profiles.");
        }
    }

    fn rebuildShellProfiles(self: *App) void {
        self.visible_shells_len = 0;
        self.shell_profiles_omitted = false;
        for (self.ui_shells.items[0..self.ui_shells.len]) |*profile| {
            self.visible_shells[self.visible_shells_len] = profile;
            self.visible_shells_len += 1;
        }
        for (self.custom_shells.profiles) |*profile| {
            if (self.visible_shells_len == self.visible_shells.len or self.containsCustomProfile(profile.name)) {
                self.shell_profiles_omitted = true;
                continue;
            }
            self.visible_shells[self.visible_shells_len] = profile;
            self.visible_shells_len += 1;
        }
        self.shell_catalog = null;
    }

    fn onSettingsAddShell(ctx: ?*anyopaque, name: platform.c.SweepText, executable: platform.c.SweepText, args: platform.c.SweepText) callconv(.c) [*c]const u8 {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        self.ensureShellProfilesLoaded();
        const profile: custom_shell.Profile = .{
            .name = if (name.length != 0) std.mem.trim(u8, name.bytes[0..name.length], " ") else "",
            .executable = if (executable.length != 0) std.mem.trim(u8, executable.bytes[0..executable.length], " ") else "",
            .args = if (args.length != 0) args.bytes[0..args.length] else "",
        };
        profile.validate() catch |err| return switch (err) {
            error.InvalidName => "Enter a name (up to 128 UTF-8 bytes).",
            error.InvalidExecutable => "Enter the full path to an .exe file.",
            error.InvalidArguments => "Arguments are too long or contain invalid text.",
        };
        if (self.containsCustomProfile(profile.name)) return "A custom profile already has that name.";
        if (self.visible_shells_len == self.visible_shells.len) return "The 10-profile limit has been reached.";
        const path = profile.executable;
        if (!platform.c.sweep_path_exists(path.ptr, path.len) or platform.c.sweep_path_is_dir(path.ptr, path.len)) {
            return "The executable was not found.";
        }
        self.ui_shells.append(self.gpa, profile) catch return "Could not save shell-profiles.json.";
        self.rebuildShellProfiles();
        return null;
    }

    pub fn shellCatalog(self: *App) *shell_profiles.Catalog {
        self.ensureShellProfilesLoaded();
        if (self.shell_catalog == null) self.shell_catalog = shell_profiles.Catalog.load(self.customProfiles());
        return &self.shell_catalog.?;
    }

    pub fn openNewTerminalSplit(self: *App, requested: ?shell_profiles.Profile) void {
        const profile = requested orelse self.defaultShell() orelse {
            self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Terminal unavailable", "No installed shell profile was found.");
            return;
        };
        self.spawnTerminal(profile) catch {
            self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Could not open terminal", profile.label());
        };
    }

    pub fn defaultShell(self: *App) ?shell_profiles.Profile {
        self.ensureShellProfilesLoaded();
        return shell_profiles.Catalog.resolveDefault(self.customProfiles()) orelse if (self.visible_shells_len == 0)
            null
        else
            .{ .custom = self.visible_shells[0] };
    }

    fn spawnTerminal(self: *App, profile: shell_profiles.Profile) !void {
        const api_ptr = self.ensureGhostty() orelse {
            self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Terminal unavailable", "ghostty-vt.dll could not be loaded");
            return;
        };

        const tid = self.next_term_id;
        self.next_term_id += 1;
        const tok = self.next_pty_token;
        self.next_pty_token += 1;

        try self.terminals.ensureUnusedCapacity(self.gpa, 1);
        const sess = try self.gpa.create(TerminalSession);
        errdefer self.gpa.destroy(sess);
        const old_focus = self.panes.focused_pane_id;
        const old_zoom = self.panes.zoomed_pane_id;
        const leaf = self.panes.focusedLeaf() orelse return error.PaneNotFound;
        const ratio: f32 = if (leaf.kind == .terminal) 0.5 else 0.74;
        const pane_id = try self.panes.splitPane(self.gpa, old_focus, .vertical, ratio, .terminal, null, tid);
        errdefer {
            _ = self.panes.closePane(self.gpa, pane_id);
            self.panes.focused_pane_id = old_focus;
            self.panes.zoomed_pane_id = old_zoom;
            self.layoutWorkspaceImpl(false);
        }
        self.layoutWorkspaceImpl(false);
        const pane = self.panes.focusedLeaf() orelse unreachable;
        sess.* = try TerminalSession.init(tid, pane_id, tok, api_ptr, self.terminalGrid(pane.bounds), profile, self.tree.root_path, self.currentAppearance().terminal);
        self.resizeTerminalPanes();
        self.terminals.appendAssumeCapacity(sess);
        platform.c.sweep_window_invalidate();
    }

    fn destroyTerminalById(self: *App, tid: u32) void {
        for (self.terminals.items, 0..) |t, idx| {
            if (t.id == tid) {
                _ = self.terminals.orderedRemove(idx);
                t.deinit(self.gpa);
                self.gpa.destroy(t);
                return;
            }
        }
    }

    fn clearTerminalPointerForPane(self: *App, pid: u32) void {
        if (self.terminal_hover) |h| {
            if (h.pane_id == pid) self.terminal_hover = null;
        }
        if (self.terminal_press) |p| {
            if (p.pane_id == pid) self.terminal_press = null;
        }
    }

    fn detachOrReplaceTerminalLeaf(self: *App, pid: u32) void {
        if (!self.panes.closePane(self.gpa, pid)) {
            if (self.panes.findLeaf(pid)) |leaf| {
                const doc_id: ?u32 = if (self.firstUsableDoc()) |d|
                    d.id
                else if (self.newScratchDoc()) |d|
                    d.id
                else |_|
                    null;
                leaf.kind = .editor;
                leaf.active_doc_id = doc_id;
                leaf.terminal_id = null;
            }
        }
        self.scheduleSession();
    }

    pub fn hideTerminalPane(self: *App, pid: u32) void {
        const leaf = self.panes.findLeaf(pid) orelse return;
        if (leaf.kind != .terminal) return;
        const tid = leaf.terminal_id;
        if (tid) |id| {
            if (self.findTerminal(id)) |term| term.pane_id = null;
        }
        self.clearTerminalPointerForPane(pid);
        self.detachOrReplaceTerminalLeaf(pid);
        self.layoutWorkspace();
        platform.c.sweep_window_invalidate();
    }

    pub fn killTerminalPane(self: *App, pid: u32) void {
        const leaf = self.panes.findLeaf(pid) orelse return;
        if (leaf.kind != .terminal) return;
        const tid = leaf.terminal_id;
        self.clearTerminalPointerForPane(pid);
        self.detachOrReplaceTerminalLeaf(pid);
        if (tid) |id| self.destroyTerminalById(id);
        self.layoutWorkspace();
        platform.c.sweep_window_invalidate();
    }

    pub fn killFocusedTerminal(self: *App) void {
        if (self.panes.focusedLeaf()) |leaf| {
            if (leaf.kind == .terminal) {
                self.killTerminalPane(leaf.id);
                return;
            }
        }
        var leaves: std.ArrayList(*PaneSlot) = .empty;
        defer leaves.deinit(self.gpa);
        self.panes.collectLeaves(self.gpa, &leaves) catch {};
        for (leaves.items) |leaf| {
            if (leaf.kind == .terminal) {
                self.killTerminalPane(leaf.id);
                return;
            }
        }
        if (self.terminals.items.len > 0) {
            self.destroyTerminalById(self.terminals.items[self.terminals.items.len - 1].id);
            platform.c.sweep_window_invalidate();
        }
    }

    pub fn closeFocusedPane(self: *App) void {
        self.closePane(self.panes.focused_pane_id);
    }

    fn closePane(self: *App, pid: u32) void {
        const leaf = self.panes.findLeaf(pid) orelse return;
        if (leaf.kind == .terminal) {
            self.hideTerminalPane(pid);
            return;
        }
        if (self.panes.closePane(self.gpa, pid)) {
            self.scheduleSession();
            self.layoutWorkspace();
            platform.c.sweep_window_invalidate();
        }
    }

    pub fn refreshSystemAppearance(self: *App) void {
        ui_layout.refreshSystemAppearance(self);
    }
    pub fn currentAppearance(self: *const App) *const theme.Appearance {
        return ui_layout.currentAppearance(self);
    }
    pub fn currentChromePalette(self: *const App) theme.ChromePalette {
        return ui_layout.currentChromePalette(self);
    }
    pub fn saveThemeChoice(self: *App, choice: theme.Choice) void {
        ui_layout.saveThemeChoice(self, choice);
    }
    pub fn setTheme(self: *App, choice: theme.Choice) void {
        ui_layout.setTheme(self, choice);
    }
    pub fn syncPlatformThemeAndMetrics(self: *const App) void {
        ui_layout.syncPlatformThemeAndMetrics(self);
    }
    pub fn applyFontSettings(self: *App) void {
        ui_layout.applyFontSettings(self);
    }
    pub fn effectiveSidebarWidth(self: *const App) f32 {
        return ui_layout.effectiveSidebarWidth(self);
    }
    pub fn startSidebarToggle(self: *App, show: bool) void {
        ui_layout.startSidebarToggle(self, show);
    }
    pub fn workspaceRect(self: *const App) Rect {
        return ui_layout.workspaceRect(self);
    }
    pub fn sidebarRect(self: *const App) Rect {
        return ui_layout.sidebarRect(self);
    }
    pub fn gutterWidth(self: *const App, doc: *const Document) f32 {
        return ui_layout.gutterWidth(self, doc);
    }
    pub fn docForLeaf(self: *const App, leaf: *const PaneSlot) ?*Document {
        return ui_layout.docForLeaf(self, leaf);
    }
    pub fn editorViewportRect(self: *const App, pane: *const PaneSlot) Rect {
        return ui_layout.editorViewportRect(self, pane);
    }
    pub fn maxScrollY(self: *const App, doc: *const Document, viewport_h: f32) f32 {
        return ui_layout.maxScrollY(self, doc, viewport_h);
    }
    pub fn editorVMetrics(self: *const App, leaf: *const PaneSlot, doc: *const Document, hover_t: f32) scrollbar_mod.Metrics {
        return ui_layout.editorVMetrics(self, leaf, doc, hover_t);
    }
    pub fn editorHMetrics(self: *const App, leaf: *const PaneSlot, doc: *const Document, hover_t: f32) scrollbar_mod.Metrics {
        return ui_layout.editorHMetrics(self, leaf, doc, hover_t);
    }
    pub fn sidebarScrollMetrics(self: *const App, hover_t: f32) scrollbar_mod.Metrics {
        return ui_layout.sidebarScrollMetrics(self, hover_t);
    }
    pub fn scrollInfoFor(self: *const App, t: scrollbar_mod.Target) ?ui_layout.ScrollInfo {
        return ui_layout.scrollInfoFor(self, t);
    }
    pub fn setScrollForTarget(self: *App, t: scrollbar_mod.Target, value: f32, mode: ui_layout.ScrollMode) void {
        ui_layout.setScrollForTarget(self, t, value, mode);
    }
    pub fn scrollbarHitAt(self: *const App, x: f32, y: f32) ?ui_layout.ScrollbarHit {
        return ui_layout.scrollbarHitAt(self, x, y);
    }
    pub fn beginScrollbarInteraction(self: *App, sb: ui_layout.ScrollbarHit) void {
        ui_layout.beginScrollbarInteraction(self, sb);
    }
    pub fn updateTabLayout(self: *App) void {
        ui_layout.updateTabLayout(self);
    }
    pub fn selectTab(self: *App, idx: usize) void {
        ui_layout.selectTab(self, idx);
    }
    pub fn layoutWorkspace(self: *App) void {
        ui_layout.layoutWorkspace(self);
    }
    pub fn layoutWorkspaceImpl(self: *App, resize_pty: bool) void {
        ui_layout.layoutWorkspaceImpl(self, resize_pty);
    }
    pub fn terminalGrid(self: *const App, bounds: Rect) term_sess.Grid {
        return ui_layout.terminalGrid(self, bounds);
    }
    pub fn resizeTerminalPanes(self: *App) void {
        ui_layout.resizeTerminalPanes(self);
    }
    pub fn updateWindowTitle(self: *const App) void {
        ui_layout.updateWindowTitle(self);
    }
    pub fn showToast(self: *const App, kind: u32, title: []const u8, msg: []const u8) void {
        ui_layout.showToast(self, kind, title, msg);
    }
    pub fn resetCursorBlink(self: *App) void {
        ui_layout.resetCursorBlink(self);
    }
    pub fn ensureCaretVisible(self: *App, doc: *Document, pane: *const PaneSlot) void {
        ui_layout.ensureCaretVisible(self, doc, pane);
    }
    pub fn multiplePanesVisible(self: *const App) bool {
        return ui_layout.multiplePanesVisible(self);
    }
    pub fn dismissTabPath(self: *App) void {
        ui_layout.dismissTabPath(self);
    }
    pub fn rememberCursor(self: *App, doc: *Document) void {
        ui_layout.rememberCursor(self, doc);
    }
    pub fn revealEditorSelection(self: *App, doc: *Document) void {
        ui_layout.revealEditorSelection(self, doc);
    }
    pub fn selectFindMatches(self: *App, doc: *Document) void {
        ui_layout.selectFindMatches(self, doc);
    }

    pub fn clearDialogBuffers(self: *App) void {
        ui_dialogs.clearDialogBuffers(self);
    }
    pub fn makeUserSettingsStruct(self: *const App) platform.UserSettings {
        return ui_dialogs.makeUserSettingsStruct(self);
    }
    pub fn currentChromeStruct(self: *const App) platform.ChromePalette {
        return ui_dialogs.currentChromeStruct(self);
    }
    pub fn prepareForModal(self: *App, close_existing_dialog: bool) void {
        ui_dialogs.prepareForModal(self, close_existing_dialog);
    }
    pub fn openDialog(self: *App, dialog_kind: ActiveDialog, req: platform.c.SweepDialogRequest) void {
        ui_dialogs.openDialog(self, dialog_kind, req);
    }
    pub fn openCommandPalette(self: *App) void {
        ui_dialogs.openCommandPalette(self);
    }
    pub fn openQuickOpen(self: *App) void {
        ui_dialogs.openQuickOpen(self);
    }
    pub fn updateQuickOpenItems(self: *App, query: []const u8) void {
        ui_dialogs.updateQuickOpenItems(self, query);
    }
    pub fn openGoToLine(self: *App) void {
        ui_dialogs.openGoToLine(self);
    }
    pub fn openFindReplace(self: *App, replace_mode: bool) void {
        ui_dialogs.openFindReplace(self, replace_mode);
    }
    pub fn openSettings(self: *App) void {
        ui_dialogs.openSettings(self);
    }
    pub fn openConfirmCloseDialog(self: *App, file_name: []const u8) void {
        ui_dialogs.openConfirmCloseDialog(self, file_name);
    }

    pub fn beginSidebarNewFile(self: *App, target: file_tree.CreateTarget) void {
        ui_sidebar.beginSidebarNewFile(self, target);
    }
    pub fn beginSidebarNewFolder(self: *App, target: file_tree.CreateTarget) void {
        ui_sidebar.beginSidebarNewFolder(self, target);
    }
    pub fn beginSidebarRename(self: *App, path: []const u8, is_dir: bool) void {
        ui_sidebar.beginSidebarRename(self, path, is_dir);
    }
    pub fn beginSidebarDelete(self: *App, path: []const u8, is_dir: bool) void {
        ui_sidebar.beginSidebarDelete(self, path, is_dir);
    }
    pub fn beginSidebarInlineRename(self: *App, node_idx: usize) void {
        ui_sidebar.beginSidebarInlineRename(self, node_idx);
    }
    pub fn ensureSidebarVisRowVisible(self: *App, vis_idx: usize) void {
        ui_sidebar.ensureSidebarVisRowVisible(self, vis_idx);
    }
    pub fn cancelSidebarInline(self: *App) void {
        ui_sidebar.cancelSidebarInline(self);
    }
    pub fn commitSidebarInline(self: *App) void {
        ui_sidebar.commitSidebarInline(self);
    }
    pub fn inlineInsertText(self: *App, text: []const u8) void {
        ui_sidebar.inlineInsertText(self, text);
    }
    pub fn handleSidebarInlineKey(self: *App, vk: u32, ctrl: bool, shift: bool, alt: bool) bool {
        return ui_sidebar.handleSidebarInlineKey(self, vk, ctrl, shift, alt);
    }
    pub fn collapseAllFolders(self: *App) void {
        ui_sidebar.collapseAllFolders(self);
    }
    pub fn currentSelectedOrActiveTarget(self: *const App) ?ui_sidebar.SelectedTarget {
        return ui_sidebar.currentSelectedOrActiveTarget(self);
    }

    pub fn openSidebarContextMenu(self: *App, x: f32, y: f32, target_node: ?usize) void {
        ui_menus.openSidebarContextMenu(self, x, y, target_node);
    }
    pub fn openEditorContextMenu(self: *App, x: f32, y: f32) void {
        ui_menus.openEditorContextMenu(self, x, y);
    }
    pub fn openTerminalContextMenu(self: *App, x: f32, y: f32) void {
        ui_menus.openTerminalContextMenu(self, x, y);
    }
    pub fn openShellMenu(self: *App, choose_default: bool) void {
        ui_menus.openShellMenu(self, choose_default);
    }
    pub fn openTabContextMenu(self: *App, x: f32, y: f32, doc_id: u32) void {
        ui_menus.openTabContextMenu(self, x, y, doc_id);
    }
    pub fn executeContextMenuAction(self: *App, action: context_menu_mod.Action) void {
        ui_menus.executeContextMenuAction(self, action);
    }

    pub fn executeCommand(self: *App, cmd: CommandId) void {
        ui_commands.executeCommand(self, cmd);
    }
    pub fn queueWorkspaceTrustPrompt(self: *App) void {
        ui_commands.queueWorkspaceTrustPrompt(self);
    }
    pub fn dismissWorkspaceTrustPrompt(self: *App) void {
        ui_commands.dismissWorkspaceTrustPrompt(self);
    }
    pub fn acceptWorkspaceTrust(self: *App, shown_folder: []const u8) void {
        ui_commands.acceptWorkspaceTrust(self, shown_folder);
    }
    pub fn stopWorkspaceTools(self: *App, folder: ?[]const u8) void {
        ui_commands.stopWorkspaceTools(self, folder);
    }
    pub fn cycleRegionFocus(self: *App, reverse: bool) void {
        ui_commands.cycleRegionFocus(self, reverse);
    }

    pub fn observeLspFocus(self: *App, doc_id: ?u32, is_editor: bool) void {
        ui_lsp.observeLspFocus(self, doc_id, is_editor);
    }
    pub fn rescheduleLspWake(self: *App) void {
        ui_lsp.rescheduleLspWake(self);
    }
    pub fn clearHover(self: *App) void {
        ui_lsp.clearHover(self);
    }
    pub fn markDocChanged(self: *App, doc: *Document) void {
        ui_lsp.markDocChanged(self, doc);
    }
    pub fn triggerHoverAt(self: *App, doc: *Document, offset: usize) void {
        ui_lsp.triggerHoverAt(self, doc, offset);
    }
    pub fn jumpDiagnostic(self: *App, forward: bool) void {
        ui_lsp.jumpDiagnostic(self, forward);
    }
    pub fn focusedEditorDocument(self: *const App) ?*Document {
        return ui_lsp.focusedEditorDocument(self);
    }
    pub fn completionEditor(self: *const App) ?*Document {
        return ui_lsp.completionEditor(self);
    }
    pub fn dismissCompletion(self: *App) void {
        ui_lsp.dismissCompletion(self);
    }
    pub fn scheduleCompletion(self: *App, doc: *Document, typed: []const u8) void {
        ui_lsp.scheduleCompletion(self, doc, typed);
    }
    pub fn reportLspFailure(self: *App) void {
        ui_lsp.reportLspFailure(self);
    }
    pub fn acceptCompletion(self: *App, doc: *Document) void {
        ui_lsp.acceptCompletion(self, doc);
    }
    pub fn moveCompletionSelection(self: *App, rows: usize, down: bool) void {
        ui_lsp.moveCompletionSelection(self, rows, down);
    }
    pub fn pageCompletionSelection(self: *App, rows: usize, down: bool) void {
        ui_lsp.pageCompletionSelection(self, rows, down);
    }

    pub fn closeDocsMatching(self: *App, keep_id: u32, mode: CloseMode) void {
        var ids: std.ArrayList(u32) = .empty;
        defer ids.deinit(self.gpa);
        var seen_keep = false;
        var kept_dirty: usize = 0;
        for (self.docs.items) |d| {
            if (d.id == keep_id) {
                seen_keep = true;
                continue;
            }
            if (mode == .right and !seen_keep) continue;
            if (d.isDirty()) {
                kept_dirty += 1;
                continue;
            }
            ids.append(self.gpa, d.id) catch return;
        }
        for (ids.items) |id| self.closeDocById(id, true) catch {};
        if (kept_dirty > 0) {
            self.showToast(platform.c.SWEEP_NOTICE_INFO, "Unsaved tabs kept open", "Save or close them individually");
        }
    }

    // ---- Rendering ----
    fn render(self: *App) void {
        render_frame.render(self);
    }

    pub fn hitTerminalButton(self: *const App, x: f32, y: f32) ?TerminalButtonHit {
        if (self.terminals.items.len == 0) return null;
        const id = self.panes.hitTestPane(x, y) orelse return null;
        return terminalButtonAt(self.panes.findLeaf(id) orelse return null, x, y);
    }

    pub fn terminalButtonAt(pane: *const PaneSlot, x: f32, y: f32) ?TerminalButtonHit {
        if (pane.kind != .terminal or y >= pane.bounds.y + terminal_header_h) return null;
        inline for (.{ TerminalButton.profiles, TerminalButton.kill, TerminalButton.close }) |button| {
            if (button.bounds(pane.bounds)) |r| {
                if (r.contains(x, y)) return .{ .pane_id = pane.id, .button = button };
            }
        }
        return null;
    }

    pub fn setTerminalHover(self: *App, hit: ?TerminalButtonHit) void {
        if (std.meta.eql(self.terminal_hover, hit)) return;
        self.terminal_hover = hit;
        platform.c.sweep_window_invalidate();
    }

    pub fn clearTerminalLinkHover(self: *App) void {
        if (self.terminal_link_hover == null) return;
        self.terminal_link_hover = null;
        platform.c.sweep_window_invalidate();
    }

    fn terminalLinkAt(self: *App, pane: *const PaneSlot, x: f32, y: f32) ?TerminalLinkHit {
        if (pane.kind != .terminal or !pane.bounds.contains(x, y)) return null;
        const term = self.findTerminal(pane.terminal_id orelse return null) orelse return null;
        if (term.starting or term.dirty) return null;
        const col = @floor((x - pane.bounds.x - terminal_pad_x) / self.term_cell_w);
        const row = @floor((y - pane.bounds.y - terminal_header_h - terminal_pad_y) / self.term_cell_h);
        if (col < 0 or col >= @as(f32, @floatFromInt(term.snapshot_cols)) or
            row < 0 or row >= @as(f32, @floatFromInt(term.snapshot_rows))) return null;
        const index = @as(usize, @intFromFloat(row)) * term.snapshot_cols + @as(usize, @intFromFloat(col));
        if (self.terminal_link_hover) |hit| {
            if (hit.pane_id == pane.id and hit.terminal_id == term.id and hit.viewport_revision == term.viewport_revision and
                index >= hit.link.cells.start and index < hit.link.cells.end) return hit;
        }
        const link = term.linkAt(index, &self.terminal_link_uri) orelse return null;
        return .{ .pane_id = pane.id, .terminal_id = term.id, .viewport_revision = term.viewport_revision, .link = link };
    }

    pub fn updateTerminalLinkHover(self: *App, pane: ?*const PaneSlot, x: f32, y: f32) ?TerminalLinkHit {
        const hit = if (pane) |leaf| self.terminalLinkAt(leaf, x, y) else null;
        if (!std.meta.eql(hit, self.terminal_link_hover)) {
            self.terminal_link_hover = hit;
            platform.c.sweep_window_invalidate();
        }
        return hit;
    }

    // ---- Input & Platform Callbacks ----
    fn onResize(ctx: ?*anyopaque, w: f32, h: f32, dpi: f32, ew: f32, eh: f32, tw: f32, th: f32) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        input_pointer.onCancelInput(ctx);
        self.client_w = w;
        self.client_h = h;
        self.dpi = dpi;
        self.ed_cell_w = ew;
        self.ed_cell_h = eh;
        self.term_cell_w = tw;
        self.term_cell_h = th;
        if (self.initial_layout_pending) {
            self.finishInitialLayout();
        } else {
            self.layoutWorkspace();
        }
    }

    fn finishInitialLayout(self: *App) void {
        self.initial_layout_pending = false;
        // Cold startup starts the scan early; the watch's first wake covers that gap.
        _ = self.watchWorkspace();
        if (self.workspace_index) |job| {
            if (job.ready()) onWorkspaceIndexWake(self) else platform.c.sweep_window_schedule_workspace_index_wake(true);
        }
        self.layoutWorkspace();
        for (self.docs.items) |doc| {
            if (doc.pending_view) |view| {
                self.restoreDocView(doc, view);
                if (view.scroll_y == null) {
                    if (self.panes.focusedLeaf()) |pane| self.ensureCaretVisible(doc, pane);
                }
            }
        }
        if (!self.session_layout_restored) {
            if (self.panes.focusedLeaf()) |pane| {
                if (self.activeEditorDoc()) |doc| self.ensureCaretVisible(doc, pane);
            }
        }
        self.updateWindowTitle();
        self.resetCursorBlink();
        if (self.config_failed) self.showToast(platform.c.SWEEP_NOTICE_WARNING, "Lua configuration ignored", "Check %LOCALAPPDATA%\\Sweep\\config.lua.");
        if (self.startup_open_error) |msg| {
            self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Open Failed", msg);
            self.startup_open_error = null;
        }
        if (self.session_restore_failed) {
            self.showToast(platform.c.SWEEP_NOTICE_WARNING, "Session recovery could not be loaded", "Sweep left the existing recovery files in %LOCALAPPDATA%\\Sweep.");
        } else if (self.session_conflict) {
            self.showToast(platform.c.SWEEP_NOTICE_WARNING, "Unsaved changes opened as a recovered copy", "The original file changed, is unavailable, or is already open.");
        } else if (self.restore_session and self.session_lock == null) {
            self.showToast(platform.c.SWEEP_NOTICE_WARNING, "Session recovery unavailable", "Only one Sweep window can own the session store at a time.");
        }
        self.queueWorkspaceTrustPrompt();
    }

    fn onPaint(ctx: ?*anyopaque) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        self.render();
    }

    fn onPtyOutput(ctx: ?*anyopaque, token: u32, bytes: [*c]const u8, len: usize) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        if (bytes == null or len == 0) return;
        for (self.terminals.items) |term| {
            if (term.token == token) {
                term.feedOutput(bytes[0..len]);
                platform.c.sweep_window_invalidate();
                return;
            }
        }
    }

    fn onPtyStarted(ctx: ?*anyopaque, token: u32, error_code: u32) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        for (self.terminals.items) |term| {
            if (term.token != token) continue;
            if (error_code == 0) {
                term.starting = false;
                platform.c.sweep_window_invalidate();
            } else {
                const label = term.profile.label();
                var buf: [192]u8 = undefined;
                const detail = std.fmt.bufPrint(&buf, "{s} (Windows error 0x{X})", .{ label, error_code }) catch label;
                if (term.pane_id) |pid| {
                    self.killTerminalPane(pid);
                } else {
                    self.destroyTerminalById(term.id);
                }
                self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Could not open terminal", detail);
            }
            return;
        }
    }

    fn onPtyExited(ctx: ?*anyopaque, token: u32, exit_code: u32) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        for (self.terminals.items) |term| {
            if (term.token == token) {
                term.exited = true;
                term.exit_code = exit_code;
                platform.c.sweep_window_invalidate();
                return;
            }
        }
    }

    fn onTick(ctx: ?*anyopaque) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        const now = platform.tickMs();
        const now_ms = platform.timeMs();
        const raw_dt = if (self.last_tick_ms_f > 0) now_ms - self.last_tick_ms_f else 16.0;
        const dt_ms: f32 = @floatCast(std.math.clamp(raw_dt, 1.0, 50.0));
        const dt_s: f32 = dt_ms * 0.001;
        const anim_on = platform.c.sweep_animations_enabled();
        var any_anim = false;

        for (self.docs.items) |doc| {
            if (!anim_on) {
                doc.scroll_y = doc.target_scroll_y;
                doc.scroll_x = doc.target_scroll_x;
            } else {
                if (motion.expSmooth(&doc.scroll_y, doc.target_scroll_y, dt_ms, 28.0, 0.35)) any_anim = true;
                if (motion.expSmooth(&doc.scroll_x, doc.target_scroll_x, dt_ms, 28.0, 0.35)) any_anim = true;
            }
        }
        if (!anim_on) {
            self.sidebar_scroll = self.target_sidebar_scroll;
        } else if (motion.expSmooth(&self.sidebar_scroll, self.target_sidebar_scroll, dt_ms, 26.0, 0.35)) {
            any_anim = true;
        }

        if (self.sidebar_anim_active) {
            const target: f32 = if (self.settings.show_sidebar) self.settings.sidebar_width else 0.0;
            if (!anim_on) {
                self.sidebar_spring.snap(target);
                self.sidebar_anim_width = target;
                self.sidebar_anim_active = false;
                self.layoutWorkspaceImpl(true);
            } else {
                const moving = self.sidebar_spring.step(target, 0.16, dt_s, 0.35);
                self.sidebar_anim_width = @max(self.sidebar_spring.pos, 0.0);
                if (!moving) {
                    self.sidebar_anim_width = target;
                    self.sidebar_anim_active = false;
                    self.layoutWorkspaceImpl(true);
                } else {
                    self.layoutWorkspaceImpl(false);
                    any_anim = true;
                }
            }
        }

        if (self.tab_bar.tick(dt_s, anim_on)) any_anim = true;
        if (self.tab_bar.tickPath(dt_ms, anim_on)) any_anim = true;
        if (self.scrollbars.tick(now)) any_anim = true;
        if (self.context_menu.isAnimating(now_ms, anim_on)) any_anim = true;

        if (self.completion_was_open and anim_on) {
            if (now_ms - self.completion_opened_ms < 135.0) any_anim = true;
            if (self.completion_popup) |popup| {
                if (self.completion_sel_init and self.lsp.selected >= popup.first and self.lsp.selected < popup.first + popup.count) {
                    const target_rel_y = @as(f32, @floatFromInt(self.lsp.selected - popup.first)) * intellisense_ui.completion_row_height;
                    if (motion.expSmooth(&self.completion_sel_y, target_rel_y, dt_ms, 26.0, 0.25)) any_anim = true;
                }
            }
        }

        if (self.pane_focus_t < 1.0) {
            if (!anim_on) {
                self.pane_focus_t = 1.0;
            } else {
                self.pane_focus_t = @min(1.0, self.pane_focus_t + dt_ms / 130.0);
                if (self.pane_focus_t < 1.0) any_anim = true;
            }
        }

        if (self.hovered_sidebar_row != null and self.sidebar_hover_alpha < 1.0) {
            if (!anim_on) {
                self.sidebar_hover_alpha = 1.0;
            } else {
                self.sidebar_hover_alpha = @min(1.0, self.sidebar_hover_alpha + dt_ms / 120.0);
                if (self.sidebar_hover_alpha < 1.0) any_anim = true;
            }
        }

        if (self.last_toggled_dir_idx != null) {
            if (anim_on and (now_ms - self.dir_expand_start_ms) < 140.0) {
                any_anim = true;
            } else {
                self.last_toggled_dir_idx = null;
            }
        }

        // Don't advance a new animation by time spent idle between ticks.
        self.last_tick_ms_f = if (any_anim) now_ms else 0;
        if (any_anim) platform.c.sweep_window_request_animation_frame();
    }

    fn onCursorWake(ctx: ?*anyopaque) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        if (self.settings.cursor_blink) {
            self.cursor_visible = !self.cursor_visible;
            platform.c.sweep_window_schedule_cursor_wake(530);
            platform.c.sweep_window_invalidate();
        } else {
            self.cursor_visible = true;
        }
    }

    fn onCloseRequested(ctx: ?*anyopaque) callconv(.c) bool {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        if (self.pending_quit_after_close and self.pending_close_doc_id != null) return false;
        var next = self.save_jobs;
        while (next) |job| : (next = job.next) {
            if (job.after == .quit) return false;
        }
        // Finish user-requested saves before taking the final workspace snapshot.
        next = self.save_jobs;
        while (next) |job| : (next = job.next) {
            if (!job.save_requested or job.discarded or self.findDoc(job.doc_id) == null) continue;
            job.after = .quit;
            return false;
        }
        if (self.session_lock != null and !self.session_restore_failed) {
            if (self.rememberSession()) |_| {
                return true;
            } else |err| {
                std.log.warn("could not save Sweep session: {s}", .{@errorName(err)});
            }
        }
        // If hot exit cannot make unsaved text durable, don't exit without asking.
        for (self.docs.items) |doc| {
            if (doc.isDirty() and std.mem.indexOfScalar(u32, self.quit_discarded.items, doc.id) == null) {
                self.pending_close_doc_id = doc.id;
                self.pending_quit_after_close = true;
                self.openConfirmCloseDialog(doc.display_name);
                return false;
            }
        }
        return true;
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

fn utf8DisplayCols(slice: []const u8) usize {
    var cols: usize = 0;
    for (slice) |b| {
        if ((b & 0xC0) != 0x80) cols += 1;
    }
    return cols;
}
