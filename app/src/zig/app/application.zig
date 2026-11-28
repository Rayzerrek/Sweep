const std = @import("std");
const platform = @import("../windows/platform.zig");
const doc_mod = @import("../editor/document.zig");
const visual_col = @import("../editor/visual_col.zig");
const syntax = @import("../editor/syntax.zig");
const fuzzy = @import("../workspace/fuzzy.zig");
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
const snippet_mod = @import("snippet.zig");
const intellisense_ui = @import("intellisense_ui.zig");
const config_mod = @import("config.zig");
const session_mod = @import("session.zig");
const format_save = @import("format_save.zig");
const formatter = @import("formatter.zig");
const workspace_trust = @import("workspace_trust.zig");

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

const TerminalButton = enum {
    profiles,
    kill,
    close,

    fn bounds(self: TerminalButton, pane: Rect) ?Rect {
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

    fn tooltip(self: TerminalButton) struct { label: []const u8, shortcut: []const u8 } {
        return switch (self) {
            .profiles => .{ .label = "Terminal Profiles...", .shortcut = "" },
            .kill => .{ .label = "Kill Terminal Session", .shortcut = "Ctrl+Shift+Q" },
            .close => .{ .label = "Hide Terminal", .shortcut = "Ctrl+`" },
        };
    }
};

const TerminalButtonHit = struct { pane_id: u32, button: TerminalButton };
const TerminalLinkHit = struct {
    pane_id: u32,
    terminal_id: u32,
    viewport_revision: u64,
    link: term_sess.Link,
};
const terminal_header_h: f32 = 22;
const terminal_pad_x: f32 = 7;
const terminal_pad_y: f32 = 3;

const SidebarInlineKind = enum {
    none,
    new_file,
    new_folder,
    rename,
};

const SidebarActionKind = enum {
    open_folder,
    header_new_file,
    header_new_folder,
    header_refresh,
    header_close_folder,
    row_delete,
    row_rename,
    row_new_file,
};

const sidebar_header_actions = [_]SidebarActionKind{ .header_new_file, .header_new_folder, .header_refresh, .header_close_folder };

const SidebarActionHit = struct {
    kind: SidebarActionKind,
    node_idx: ?usize = null,
};

const CloseMode = enum { others, right };

const CompletionWake = struct {
    doc_id: u32,
    revision: u64,
    head: usize,
    deadline: i64,
    trigger: ?u8,
};

const CompletionPopup = intellisense_ui.CompletionPopup;

const ActiveDialog = enum {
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
    column_selection: ?ColumnSelection = null,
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
            .key = onKey,
            .text = onText,
            .paste = onPaste,
            .scroll = onScroll,
            .mouse_button = onMouseButton,
            .mouse_move = onMouseMove,
            .cancel_input = onCancelInput,
            .drop_file = onDropFile,
            .pty_output = onPtyOutput,
            .pty_exited = onPtyExited,
            .pty_started = onPtyStarted,
            .lsp_message = onLspMessage,
            .lsp_wake = onLspWake,
            .formatter_done = onFormatterDone,
            .tick = onTick,
            .cursor_wake = onCursorWake,
            .session_wake = onSessionWake,
            .close_requested = onCloseRequested,
            .dialog_event = onDialogEvent,
            .settings_add_shell = onSettingsAddShell,
            .await_startup_state = if (load_in_background) onAwaitStartupState else null,
            .workspace_index_wake = onWorkspaceIndexWake,
            .workspace_changed = onWorkspaceChanged,
            .workspace_trust_prompt = onWorkspaceTrustPrompt,
            .system_theme_changed = onSystemThemeChanged,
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

    fn ensureDocLoaded(self: *App, doc: *Document) bool {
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

    fn scheduleSession(self: *App) void {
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

    fn effectiveTabSize(self: *const App, lang: syntax.Language) u8 {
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

    fn newScratchDoc(self: *App) !*Document {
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

    fn openFile(self: *App, path: []const u8) !void {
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

    fn openFolder(self: *App, dir_path: []const u8, source: enum { explicit, restore }) !void {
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

    fn closeFolder(self: *App) void {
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

    fn refreshFileTree(self: *App, extra_expand_rel: ?[]const u8) !void {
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

    fn onSystemThemeChanged(ctx: ?*anyopaque) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        const prev_dark = self.system_is_dark;
        self.refreshSystemAppearance();
        if (self.system_is_dark != prev_dark and self.settings.theme == .auto) {
            self.syncPlatformThemeAndMetrics();
            platform.c.sweep_window_invalidate();
        }
    }

    fn requestWorkspaceRefresh(self: *App, manual: bool) void {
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

    fn resumeWorkspaceIndex(self: *App) void {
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

    fn findDoc(self: *const App, doc_id: u32) ?*Document {
        for (self.docs.items) |d| {
            if (d.id == doc_id) return d;
        }
        return null;
    }

    fn findTerminal(self: *const App, term_id: u32) ?*TerminalSession {
        for (self.terminals.items) |t| {
            if (t.id == term_id) return t;
        }
        return null;
    }

    fn activeEditorDoc(self: *const App) ?*Document {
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

    fn assignDocToFocusedEditorPane(self: *App, doc_id: u32) void {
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

    fn saveDocument(self: *App, doc: *Document, force_dialog: bool, after: format_save.After) void {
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

    fn formatDocument(self: *App, doc: *Document) void {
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

    fn findSaveJob(self: *const App, doc_id: u32) ?*format_save.Job {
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

    fn cancelQuitDiscards(self: *App) void {
        if (self.quit_discarded.items.len == 0) return;
        self.quit_discarded.clearRetainingCapacity();
        self.scheduleSession();
    }

    fn setDocumentPath(self: *App, doc: *Document, path: []const u8) !void {
        self.dismissCompletion();
        self.lsp.forget(self.gpa, doc);
        if (self.lsp_focused_doc == doc.id) self.lsp_focused_doc = null;
        try doc.setFilePath(self.gpa, path);
        if (self.findSaveJob(doc.id)) |job| job.repeat_revision = null;
        doc.tab_size = self.effectiveTabSize(doc.language);
        self.scheduleSession();
    }

    fn closeDocById(self: *App, doc_id: u32, force: bool) !void {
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

    fn toggleTerminal(self: *App) !void {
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

    fn customProfiles(self: *const App) []const *const custom_shell.Profile {
        return self.visible_shells[0..self.visible_shells_len];
    }

    fn containsCustomProfile(self: *const App, name: []const u8) bool {
        for (self.customProfiles()) |profile| {
            if (std.ascii.eqlIgnoreCase(profile.name, name)) return true;
        }
        return false;
    }

    fn ensureShellProfilesLoaded(self: *App) void {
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

    fn shellCatalog(self: *App) *shell_profiles.Catalog {
        self.ensureShellProfilesLoaded();
        if (self.shell_catalog == null) self.shell_catalog = shell_profiles.Catalog.load(self.customProfiles());
        return &self.shell_catalog.?;
    }

    fn openNewTerminalSplit(self: *App, requested: ?shell_profiles.Profile) void {
        const profile = requested orelse self.defaultShell() orelse {
            self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Terminal unavailable", "No installed shell profile was found.");
            return;
        };
        self.spawnTerminal(profile) catch {
            self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Could not open terminal", profile.label());
        };
    }

    fn defaultShell(self: *App) ?shell_profiles.Profile {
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

    fn hideTerminalPane(self: *App, pid: u32) void {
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

    fn killTerminalPane(self: *App, pid: u32) void {
        const leaf = self.panes.findLeaf(pid) orelse return;
        if (leaf.kind != .terminal) return;
        const tid = leaf.terminal_id;
        self.clearTerminalPointerForPane(pid);
        self.detachOrReplaceTerminalLeaf(pid);
        if (tid) |id| self.destroyTerminalById(id);
        self.layoutWorkspace();
        platform.c.sweep_window_invalidate();
    }

    fn killFocusedTerminal(self: *App) void {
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

    fn closeFocusedPane(self: *App) void {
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

    fn refreshSystemAppearance(self: *App) void {
        self.system_is_dark = platform.c.sweep_system_uses_dark_theme();
    }

    fn currentAppearance(self: *const App) *const theme.Appearance {
        return self.settings.theme.appearanceFor(self.system_is_dark);
    }

    fn currentChromePalette(self: *const App) theme.ChromePalette {
        return self.currentAppearance().chrome;
    }

    fn saveThemeChoice(self: *App, choice: theme.Choice) void {
        self.settings.theme = choice;
        const mode: i32 = switch (choice) {
            .dark => 0,
            .light => 1,
            .auto => 2,
        };
        if (!platform.c.sweep_set_theme_preference(mode)) {
            self.showToast(platform.c.SWEEP_NOTICE_WARNING, "Theme preference not saved", "The theme may revert when Sweep restarts.");
        }
    }

    fn setTheme(self: *App, choice: theme.Choice) void {
        if (choice == .auto) self.refreshSystemAppearance();
        self.saveThemeChoice(choice);
        self.syncPlatformThemeAndMetrics();
        platform.c.sweep_window_invalidate();
    }

    fn syncPlatformThemeAndMetrics(self: *const App) void {
        const t = self.currentAppearance().terminal;
        const chrome = self.currentChromeStruct();
        platform.c.sweep_window_set_chrome_palette(chrome);
        if (self.active_dialog != .none) {
            platform.c.sweep_dialog_set_palette(chrome);
        }
        platform.c.sweep_window_set_caption_drag_region(180.0, 138.0, self.settings.metrics().titlebar_height);
        for (self.terminals.items) |term| {
            term.applyTheme(t);
        }
    }

    fn applyFontSettings(self: *App) void {
        const fam = self.settings.fontFamilySlice();
        var ew: f32 = self.ed_cell_w;
        var eh: f32 = self.ed_cell_h;
        var tw: f32 = self.term_cell_w;
        var th: f32 = self.term_cell_h;
        platform.c.sweep_window_set_fonts(
            fam.ptr,
            fam.len,
            @floatFromInt(self.settings.editor_font_size),
            @floatFromInt(self.settings.terminal_font_size),
            &ew,
            &eh,
            &tw,
            &th,
        );
        self.ed_cell_w = ew;
        self.ed_cell_h = eh;
        self.term_cell_w = tw;
        self.term_cell_h = th;
        for (self.docs.items) |d| d.max_line_w = 0;
        self.layoutWorkspace();
        platform.c.sweep_window_invalidate();
    }

    fn effectiveSidebarWidth(self: *const App) f32 {
        if (self.sidebar_anim_active) return self.sidebar_anim_width;
        return if (self.settings.show_sidebar) self.settings.sidebar_width else 0.0;
    }

    fn startSidebarToggle(self: *App, show: bool) void {
        self.settings.show_sidebar = show;
        const target: f32 = if (show) self.settings.sidebar_width else 0.0;
        const cur = self.effectiveSidebarWidth();
        if (platform.c.sweep_animations_enabled() and !std.math.approxEqAbs(f32, cur, target, 0.5)) {
            if (!self.sidebar_anim_active) self.sidebar_spring.snap(cur);
            self.sidebar_anim_width = self.sidebar_spring.pos;
            self.sidebar_anim_active = true;
            platform.c.sweep_window_request_animation_frame();
        } else {
            self.sidebar_spring.snap(target);
            self.sidebar_anim_width = target;
            self.sidebar_anim_active = false;
        }
        self.layoutWorkspaceImpl(!self.sidebar_anim_active);
    }

    fn workspaceRect(self: *const App) Rect {
        const m = self.settings.metrics();
        const sb_w = self.effectiveSidebarWidth();
        const x = sb_w + m.workspace_padding;
        const y = m.titlebar_height + m.workspace_padding;
        const w = @max(self.client_w - sb_w - m.workspace_padding * 2.0, 40.0);
        const h = @max(self.client_h - m.titlebar_height - m.workspace_padding * 2.0, 40.0);
        return .{ .x = x, .y = y, .width = w, .height = h };
    }

    fn sidebarRect(self: *const App) Rect {
        const m = self.settings.metrics();
        return .{
            .x = 0,
            .y = m.titlebar_height,
            .width = self.effectiveSidebarWidth(),
            .height = @max(self.client_h - m.titlebar_height, 0),
        };
    }

    fn gutterWidth(self: *const App, doc: *const Document) f32 {
        if (!self.settings.show_line_numbers) return 0.0;
        const m = self.settings.metrics();
        const digits: f32 = @floatFromInt(digitCount(doc.table.lineCount()));
        return @max(36.0, digits * self.ed_cell_w + m.gutter_padding * 1.5);
    }

    fn docForLeaf(self: *const App, leaf: *const PaneSlot) ?*Document {
        return (if (leaf.active_doc_id) |id| self.findDoc(id) else null) orelse self.activeEditorDoc();
    }

    fn editorViewportRect(self: *const App, pane: *const PaneSlot) Rect {
        const m = self.settings.metrics();
        const header_h: f32 = if (self.multiplePanesVisible()) m.pane_header_height else 0;
        return .{
            .x = pane.bounds.x,
            .y = pane.bounds.y + header_h,
            .width = pane.bounds.width,
            .height = @max(pane.bounds.height - header_h, 0),
        };
    }

    fn maxScrollY(self: *const App, doc: *const Document, viewport_h: f32) f32 {
        const content = @as(f32, @floatFromInt(doc.table.lineCount())) * self.ed_cell_h;
        if (content <= viewport_h) return 0.0;
        return @max(content - self.ed_cell_h * 2.0, 0.0);
    }

    fn editorHContentLen(self: *const App, doc: *const Document, viewport_w: f32) f32 {
        if (doc.max_line_w <= 0.0) return viewport_w;
        const m = self.settings.metrics();
        return self.gutterWidth(doc) + m.code_padding_left + doc.max_line_w + 24.0;
    }

    fn editorVMetrics(self: *const App, leaf: *const PaneSlot, doc: *const Document, hover_t: f32) scrollbar_mod.Metrics {
        const vp = self.editorViewportRect(leaf);
        const has_h = self.editorHContentLen(doc, vp.width) > vp.width + 1.0;
        return scrollbar_mod.computeVertical(vp, self.maxScrollY(doc, vp.height) + vp.height, doc.scroll_y, hover_t, has_h);
    }

    fn editorHMetrics(self: *const App, leaf: *const PaneSlot, doc: *const Document, hover_t: f32) scrollbar_mod.Metrics {
        const vp = self.editorViewportRect(leaf);
        const has_v = self.maxScrollY(doc, vp.height) > 1.0;
        return scrollbar_mod.computeHorizontal(vp, self.editorHContentLen(doc, vp.width), doc.scroll_x, hover_t, has_v);
    }

    fn sidebarScrollMetrics(self: *const App, hover_t: f32) scrollbar_mod.Metrics {
        const sr = self.sidebarRect();
        const extra: usize = if (self.sidebar_inline_kind == .new_file or self.sidebar_inline_kind == .new_folder) 1 else 0;
        const rows: f32 = @floatFromInt(self.tree.visible_indices.items.len + extra);
        const vp = Rect{ .x = sr.x, .y = sr.y + 34.0, .width = @max(sr.width - 4.0, 0.0), .height = @max(sr.height - 34.0, 0.0) };
        return scrollbar_mod.computeVertical(vp, rows * 24.0 + 8.0, self.sidebar_scroll, hover_t, false);
    }

    const ScrollInfo = struct {
        m: scrollbar_mod.Metrics,
        o: scrollbar_mod.Orientation,
    };

    fn scrollInfoFor(self: *const App, t: scrollbar_mod.Target) ?ScrollInfo {
        switch (t) {
            .none => return null,
            .sidebar_v => return .{ .m = self.sidebarScrollMetrics(0), .o = .vertical },
            .editor_v => |pid| {
                const leaf = self.panes.findLeaf(pid) orelse return null;
                const doc = self.docForLeaf(leaf) orelse return null;
                return .{ .m = self.editorVMetrics(leaf, doc, 0), .o = .vertical };
            },
            .editor_h => |pid| {
                const leaf = self.panes.findLeaf(pid) orelse return null;
                const doc = self.docForLeaf(leaf) orelse return null;
                return .{ .m = self.editorHMetrics(leaf, doc, 0), .o = .horizontal };
            },
        }
    }

    const ScrollMode = enum { absolute, page, wheel, hold };

    fn setScrollForTarget(self: *App, t: scrollbar_mod.Target, value: f32, mode: ScrollMode) void {
        const info = self.scrollInfoFor(t) orelse return;
        const offsets: struct { current: *f32, target: *f32 } = switch (t) {
            .none => return,
            .sidebar_v => .{ .current = &self.sidebar_scroll, .target = &self.target_sidebar_scroll },
            .editor_v, .editor_h => |pid| blk: {
                const leaf = self.panes.findLeaf(pid) orelse return;
                const doc = self.docForLeaf(leaf) orelse return;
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
            if (t != .sidebar_v) self.scheduleSession();
        }
        if (mode == .absolute or mode == .hold or !platform.c.sweep_animations_enabled()) {
            offsets.current.* = v;
        }
    }

    const ScrollbarHit = struct {
        target: scrollbar_mod.Target,
        info: ScrollInfo,
        hit: scrollbar_mod.HitResult,
    };

    fn scrollbarHitAt(self: *const App, x: f32, y: f32) ?ScrollbarHit {
        if (self.effectiveSidebarWidth() > 10.0 and self.tree.root_path != null and self.sidebarRect().contains(x, y)) {
            const sm = self.sidebarScrollMetrics(0);
            const hit = scrollbar_mod.hitTest(sm, .vertical, x, y);
            if (hit.part != .none) return .{ .target = .sidebar_v, .info = .{ .m = sm, .o = .vertical }, .hit = hit };
        }
        if (self.panes.hitTestPane(x, y)) |pid| {
            const leaf = self.panes.findLeaf(pid) orelse return null;
            if (leaf.kind != .editor) return null;
            const doc = self.docForLeaf(leaf) orelse return null;
            const vm = self.editorVMetrics(leaf, doc, 0);
            const vh = scrollbar_mod.hitTest(vm, .vertical, x, y);
            if (vh.part != .none) return .{ .target = .{ .editor_v = pid }, .info = .{ .m = vm, .o = .vertical }, .hit = vh };
            const hm = self.editorHMetrics(leaf, doc, 0);
            const hh = scrollbar_mod.hitTest(hm, .horizontal, x, y);
            if (hh.part != .none) return .{ .target = .{ .editor_h = pid }, .info = .{ .m = hm, .o = .horizontal }, .hit = hh };
        }
        return null;
    }

    fn beginScrollbarInteraction(self: *App, sb: ScrollbarHit) void {
        const now = platform.tickMs();
        switch (sb.hit.part) {
            .thumb => {
                // Stop any wheel animation before capturing a moving thumb.
                self.setScrollForTarget(sb.target, 0, .hold);
                self.scrollbars.dragging = sb.target;
                self.scrollbars.drag_grab_offset = sb.hit.grab_offset;
                self.scrollbars.notifyScroll(now);
            },
            .track_before, .track_after => {
                const dir: f32 = if (sb.hit.part == .track_before) -1.0 else 1.0;
                const page = sb.info.m.viewport_len * 0.85;
                self.setScrollForTarget(sb.target, dir * page, .page);
                self.scrollbars.notifyScroll(now);
            },
            .none => {},
        }
        platform.c.sweep_window_request_animation_frame();
        platform.c.sweep_window_invalidate();
    }

    fn updateTabLayout(self: *App) void {
        const pane = self.panes.focusedLeaf();
        const active_id = if (pane) |leaf| leaf.active_doc_id else null;
        self.tab_bar.layout(self.docs.items, active_id, self.client_w, self.settings.metrics().titlebar_height, 138.0);
    }

    fn selectTab(self: *App, idx: usize) void {
        self.sidebar_focused = false;
        self.assignDocToFocusedEditorPane(self.docs.items[idx].id);
        self.updateWindowTitle();
        platform.c.sweep_window_invalidate();
    }

    fn layoutWorkspace(self: *App) void {
        self.layoutWorkspaceImpl(true);
    }

    fn layoutWorkspaceImpl(self: *App, resize_pty: bool) void {
        const m = self.settings.metrics();
        self.panes.layout(self.workspaceRect(), m.pane_gap);
        if (resize_pty) self.resizeTerminalPanes();
    }

    fn terminalGrid(self: *const App, bounds: Rect) term_sess.Grid {
        const usable_w = bounds.width - terminal_pad_x * 2;
        const usable_h = bounds.height - terminal_header_h - terminal_pad_y * 2;
        const scale = self.dpi / 96.0;
        return .{
            .cols = @intFromFloat(std.math.clamp(@floor(usable_w / self.term_cell_w), 2, 32767)),
            .rows = @intFromFloat(std.math.clamp(@floor(usable_h / self.term_cell_h), 1, 32767)),
            .cell_w_px = @intFromFloat(@max(1, @round(self.term_cell_w * scale))),
            .cell_h_px = @intFromFloat(@max(1, @round(self.term_cell_h * scale))),
        };
    }

    fn resizeTerminalPanes(self: *App) void {
        for (self.terminals.items) |term| {
            const pid = term.pane_id orelse continue;
            if (self.panes.zoomed_pane_id) |zoomed| {
                if (zoomed != pid) continue;
            }
            if (self.panes.findLeaf(pid)) |pane| term.resize(self.terminalGrid(pane.bounds));
        }
    }

    fn updateWindowTitle(self: *const App) void {
        var buf: [512]u8 = undefined;
        if (self.activeEditorDoc()) |doc| {
            const dirty_mark = if (doc.isDirty()) " \u{25CF}" else "";
            const title = std.fmt.bufPrint(&buf, "{s}{s} - Sweep", .{ doc.display_name, dirty_mark }) catch "Sweep";
            platform.c.sweep_window_set_title(title.ptr, title.len);
        } else {
            const title = "Sweep";
            platform.c.sweep_window_set_title(title.ptr, title.len);
        }
    }

    fn showToast(self: *const App, kind: u32, title: []const u8, msg: []const u8) void {
        _ = self;
        platform.c.sweep_window_toast(kind, title.ptr, title.len, msg.ptr, msg.len);
    }

    fn resetCursorBlink(self: *App) void {
        self.scheduleSession();
        self.cursor_visible = true;
        if (self.settings.cursor_blink) {
            platform.c.sweep_window_schedule_cursor_wake(530);
        } else {
            platform.c.sweep_window_schedule_cursor_wake(0);
        }
    }

    fn ensureCaretVisible(self: *App, doc: *Document, pane: *const PaneSlot) void {
        const m = self.settings.metrics();
        const vp = self.editorViewportRect(pane);
        const viewport_h = @max(vp.height - 8.0, self.ed_cell_h);
        const prim = doc.cursors.primarySelection();
        const lc = doc.table.offsetToLineCol(prim.head);
        const caret_y = @as(f32, @floatFromInt(lc.line)) * self.ed_cell_h;
        if (caret_y < doc.target_scroll_y) {
            doc.target_scroll_y = caret_y;
            doc.scroll_y = caret_y;
        } else if (caret_y + self.ed_cell_h > doc.target_scroll_y + viewport_h) {
            doc.target_scroll_y = caret_y + self.ed_cell_h - viewport_h;
            doc.scroll_y = doc.target_scroll_y;
        }

        const view_w = @max(vp.width - self.gutterWidth(doc) - m.code_padding_left - 16.0, self.ed_cell_w * 4.0);
        const lr = doc.table.lineRange(lc.line);
        const prefix_len = @min(prim.head - lr.start, 4096);
        var vis_col: usize = prefix_len;
        if (prefix_len > 0) {
            self.line_buf.resize(self.gpa, prefix_len) catch {};
            if (self.line_buf.items.len >= prefix_len) {
                _ = doc.table.copyRange(lr.start, lr.start + prefix_len, self.line_buf.items[0..prefix_len]);
                vis_col = visual_col.visualColAtByte(self.line_buf.items[0..prefix_len], prefix_len, doc.tab_size);
            }
        }
        const caret_x = @as(f32, @floatFromInt(vis_col)) * self.ed_cell_w;
        if (caret_x < doc.scroll_x) {
            doc.scroll_x = caret_x;
            doc.target_scroll_x = caret_x;
        } else if (caret_x + self.ed_cell_w * 2.0 > doc.scroll_x + view_w) {
            doc.scroll_x = caret_x + self.ed_cell_w * 2.0 - view_w;
            doc.target_scroll_x = doc.scroll_x;
        }
    }
    fn multiplePanesVisible(self: *const App) bool {
        if (self.panes.zoomed_pane_id != null) return false;
        if (self.panes.root) |r| return r.kind == .branch;
        return false;
    }

    // ---- Modal helpers ----
    fn clearDialogBuffers(self: *App) void {
        self.dialog_items.clearRetainingCapacity();
    }

    fn makeUserSettingsStruct(self: *const App) platform.UserSettings {
        var us = std.mem.zeroes(platform.UserSettings);
        us.editor_font_size = self.settings.editor_font_size;
        us.terminal_font_size = self.settings.terminal_font_size;
        us.tab_size = if (self.activeEditorDoc()) |d| d.tab_size else self.settings.tab_size;
        us.insert_spaces = self.settings.insert_spaces;
        us.show_line_numbers = self.settings.show_line_numbers;
        us.highlight_active_line = self.settings.highlight_active_line;
        us.cursor_blink = self.settings.cursor_blink;
        us.theme_mode = switch (self.settings.theme) {
            .dark => 0,
            .light => 1,
            .auto => 2,
        };
        us.transparent_background = self.settings.transparent_background;
        @memcpy(&us.font_family, &self.settings.font_family);
        return us;
    }

    fn currentChromeStruct(self: *const App) platform.ChromePalette {
        const cp = self.currentChromePalette();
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
    fn filterCommandPaletteItems(self: *App, query: []const u8) !void {
        self.clearDialogBuffers();
        const Scored = struct { idx: usize, score: i32 };
        var matches: std.ArrayList(Scored) = .empty;
        defer matches.deinit(self.gpa);

        for (commands.catalog, 0..) |cmd, idx| {
            if (fuzzy.matchScore(query, cmd.label)) |score| {
                try matches.append(self.gpa, .{ .idx = idx, .score = score });
            }
        }
        const Cmp = struct {
            fn less(_: void, a: Scored, b: Scored) bool {
                return a.score > b.score;
            }
        };
        std.mem.sort(Scored, matches.items, {}, Cmp.less);

        for (matches.items) |m| {
            const cmd = commands.catalog[m.idx];
            try self.dialog_items.append(self.gpa, .{
                .value = @backingInt(cmd.id),
                .label = platform.text(cmd.label),
                .detail = platform.text(cmd.shortcut),
            });
        }
    }

    fn filterQuickOpenItems(self: *App, raw_query: []const u8) !void {
        self.clearDialogBuffers();
        const parsed = fuzzy.splitPathAndLine(raw_query);

        const Scored = struct { node_idx: usize, score: i32 };
        var matches: std.ArrayList(Scored) = .empty;
        defer matches.deinit(self.gpa);

        for (self.tree.flat_files.items) |nidx| {
            const node = self.tree.nodes.items[nidx];
            if (fuzzy.matchScore(parsed.query, node.rel_path)) |sc| {
                try matches.append(self.gpa, .{ .node_idx = nidx, .score = sc });
            }
        }

        const Cmp = struct {
            fn less(_: void, a: Scored, b: Scored) bool {
                return a.score > b.score;
            }
        };
        std.mem.sort(Scored, matches.items, {}, Cmp.less);

        const limit = @min(matches.items.len, 128);
        for (matches.items[0..limit]) |m| {
            const node = self.tree.nodes.items[m.node_idx];
            try self.dialog_items.append(self.gpa, .{
                .value = @intCast(m.node_idx),
                .label = platform.text(node.name),
                .detail = platform.text(node.rel_path),
            });
        }
    }

    fn prepareForModal(self: *App, close_existing_dialog: bool) void {
        defer self.resumeWorkspaceIndex();
        self.editor_chord_deadline = null;
        self.clearPointerPress();
        self.dismissCompletion();
        self.clearHover();
        self.context_menu.close();
        if (close_existing_dialog and self.active_dialog != .none) {
            self.active_dialog = .none;
            platform.c.sweep_dialog_close();
        }
    }

    fn openDialog(self: *App, dialog_kind: ActiveDialog, req: platform.c.SweepDialogRequest) void {
        self.prepareForModal(false);
        self.active_dialog = dialog_kind;
        if (platform.c.sweep_dialog_open(req) != 0) self.active_dialog = .none;
        platform.c.sweep_window_invalidate();
    }

    fn openCommandPalette(self: *App) void {
        self.filterCommandPaletteItems("") catch return;
        self.openDialog(.command_palette, .{
            .kind = platform.c.SWEEP_DIALOG_COMMAND_PALETTE,
            .selected = 0,
            .title = platform.text("Command Palette"),
            .description = platform.text(""),
            .initial_query = platform.text(""),
            .replace_text = platform.text(""),
            .items = self.dialog_items.items.ptr,
            .item_count = self.dialog_items.items.len,
            .settings = self.makeUserSettingsStruct(),
            .palette = self.currentChromeStruct(),
            .find_replace_mode = false,
            .find_case_sensitive = false,
            .find_whole_word = false,
            .match_current = 0,
            .match_total = 0,
        });
    }

    fn openQuickOpen(self: *App) void {
        self.quick_open_query.clearRetainingCapacity();
        self.filterQuickOpenItems("") catch return;
        self.openDialog(.quick_open, .{
            .kind = platform.c.SWEEP_DIALOG_QUICK_OPEN,
            .selected = 0,
            .title = platform.text("Quick Open"),
            .description = platform.text(""),
            .initial_query = platform.text(""),
            .replace_text = platform.text(""),
            .items = if (self.dialog_items.items.len > 0) self.dialog_items.items.ptr else null,
            .item_count = self.dialog_items.items.len,
            .settings = self.makeUserSettingsStruct(),
            .palette = self.currentChromeStruct(),
            .find_replace_mode = false,
            .find_case_sensitive = false,
            .find_whole_word = false,
            .match_current = 0,
            .match_total = 0,
        });
    }

    fn updateQuickOpenItems(self: *App, query: []const u8) void {
        self.filterQuickOpenItems(query) catch {};
        platform.c.sweep_dialog_update_items(
            if (self.dialog_items.items.len > 0) self.dialog_items.items.ptr else null,
            self.dialog_items.items.len,
            0,
        );
    }

    fn openGoToLine(self: *App) void {
        self.openDialog(.goto_line, .{
            .kind = platform.c.SWEEP_DIALOG_QUICK_INPUT,
            .selected = 0,
            .title = platform.text("Go to Line[:Column]"),
            .description = platform.text("Enter line number (e.g. 42 or 42:10)"),
            .initial_query = platform.text(""),
            .replace_text = platform.text(""),
            .items = null,
            .item_count = 0,
            .settings = self.makeUserSettingsStruct(),
            .palette = self.currentChromeStruct(),
            .find_replace_mode = false,
            .find_case_sensitive = false,
            .find_whole_word = false,
            .match_current = 0,
            .match_total = 0,
        });
    }

    fn openFindReplace(self: *App, replace_mode: bool) void {
        const doc = self.activeEditorDoc() orelse return;
        const prim = doc.cursors.primarySelection();
        if (!prim.isEmpty() and prim.end() - prim.start() < 256) {
            const sel_bytes = doc.table.copyRangeAlloc(self.gpa, prim.start(), prim.end()) catch null;
            if (sel_bytes) |sb| {
                defer self.gpa.free(sb);
                if (std.mem.indexOfScalar(u8, sb, '\n') == null) {
                    self.search_query.clearRetainingCapacity();
                    self.search_query.appendSlice(self.gpa, sb) catch {};
                    doc.search.setQuery(self.gpa, sb) catch {};
                    doc.search.findAll(self.gpa, &doc.table, prim.start()) catch {};
                }
            }
        }
        const cur: u32 = if (doc.search.active_match) |idx| @intCast(idx + 1) else 0;
        const tot: u32 = @intCast(doc.search.matches.items.len);
        self.openDialog(.find_replace, .{
            .kind = platform.c.SWEEP_DIALOG_FIND_REPLACE,
            .selected = 0,
            .title = platform.text("Find"),
            .description = platform.text(""),
            .initial_query = platform.text(self.search_query.items),
            .replace_text = platform.text(self.replace_query.items),
            .items = null,
            .item_count = 0,
            .settings = self.makeUserSettingsStruct(),
            .palette = self.currentChromeStruct(),
            .find_replace_mode = replace_mode,
            .find_case_sensitive = doc.search.options.case_sensitive,
            .find_whole_word = doc.search.options.whole_word,
            .match_current = cur,
            .match_total = tot,
        });
    }

    fn openSettings(self: *App) void {
        self.ensureShellProfilesLoaded();
        self.openDialog(.settings, .{
            .kind = platform.c.SWEEP_DIALOG_SETTINGS,
            .selected = 0,
            .title = platform.text("Settings"),
            .description = platform.text(""),
            .initial_query = platform.text(""),
            .replace_text = platform.text(""),
            .items = null,
            .item_count = 0,
            .settings = self.makeUserSettingsStruct(),
            .palette = self.currentChromeStruct(),
            .find_replace_mode = false,
            .find_case_sensitive = false,
            .find_whole_word = false,
            .match_current = 0,
            .match_total = 0,
        });
    }
    fn openQuickInput(self: *App, kind: ActiveDialog, title: []const u8, desc: []const u8, initial: []const u8) void {
        self.openDialog(kind, .{
            .kind = platform.c.SWEEP_DIALOG_QUICK_INPUT,
            .selected = 0,
            .title = platform.text(title),
            .description = platform.text(desc),
            .initial_query = platform.text(initial),
            .replace_text = platform.text(""),
            .items = null,
            .item_count = 0,
            .settings = self.makeUserSettingsStruct(),
            .palette = self.currentChromeStruct(),
            .find_replace_mode = false,
            .find_case_sensitive = false,
            .find_whole_word = false,
            .match_current = 0,
            .match_total = 0,
        });
    }

    fn setSidebarTarget(self: *App, path: []const u8, is_dir: bool) void {
        self.sidebar_target_path.clearRetainingCapacity();
        self.sidebar_target_path.appendSlice(self.gpa, path) catch {};
        self.sidebar_target_is_dir = is_dir;
    }

    fn findNodeByPath(self: *const App, path: []const u8) ?usize {
        for (self.tree.nodes.items, 0..) |n, idx| {
            if (std.ascii.eqlIgnoreCase(n.full_path, path)) return idx;
        }
        return null;
    }

    fn beginSidebarInlineNew(self: *App, kind: SidebarInlineKind, target: file_tree.CreateTarget) void {
        if (self.tree.root_path == null) {
            if (kind == .new_file) _ = self.newScratchDoc() catch {} else self.executeCommand(.open_folder);
            return;
        }
        if (!self.settings.show_sidebar) self.startSidebarToggle(true);

        if (target == .root) {
            self.selected_sidebar_node = null;
        }
        const parent_node = self.tree.resolveParentDir(target);
        if (parent_node) |pid| {
            self.tree.expandAncestors(self.gpa, pid) catch {};
        }

        var insert_vis: usize = 0;
        var depth: u16 = 0;
        if (parent_node) |pid| {
            depth = self.tree.nodes.items[pid].depth + 1;
            for (self.tree.visible_indices.items, 0..) |nidx, vi| {
                if (nidx == pid) {
                    insert_vis = vi + 1;
                    break;
                }
            }
        }

        self.sidebar_inline_kind = kind;
        self.sidebar_inline_parent_node = parent_node;
        self.sidebar_inline_target_node = null;
        self.sidebar_inline_depth = depth;
        self.sidebar_inline_insert_vis_idx = insert_vis;
        self.sidebar_inline_buf.clearRetainingCapacity();
        self.sidebar_inline_cursor = 0;
        self.sidebar_inline_anchor = 0;
        self.sidebar_focused = true;
        self.ensureSidebarVisRowVisible(insert_vis);
        self.resetCursorBlink();
        platform.c.sweep_window_invalidate();
    }

    fn beginSidebarInlineRename(self: *App, node_idx: usize) void {
        if (node_idx >= self.tree.nodes.items.len) return;
        if (!self.settings.show_sidebar) self.startSidebarToggle(true);

        const node = self.tree.nodes.items[node_idx];
        self.sidebar_inline_kind = .rename;
        self.sidebar_inline_parent_node = node.parent;
        self.sidebar_inline_target_node = node_idx;
        self.sidebar_inline_depth = node.depth;
        self.sidebar_inline_buf.clearRetainingCapacity();
        self.sidebar_inline_buf.appendSlice(self.gpa, node.name) catch return;

        // Pre-select the filename stem while keeping extension after caret (like VS Code).
        var end_sel = node.name.len;
        if (!node.is_dir) {
            if (std.mem.lastIndexOfScalar(u8, node.name, '.')) |dot| {
                if (dot > 0) end_sel = dot;
            }
        }
        self.sidebar_inline_anchor = 0;
        self.sidebar_inline_cursor = end_sel;
        self.sidebar_focused = true;

        for (self.tree.visible_indices.items, 0..) |nidx, vi| {
            if (nidx == node_idx) {
                self.ensureSidebarVisRowVisible(vi);
                break;
            }
        }
        self.resetCursorBlink();
        platform.c.sweep_window_invalidate();
    }

    fn ensureSidebarVisRowVisible(self: *App, vis_idx: usize) void {
        const view_h = self.sidebarScrollMetrics(0).viewport_len;
        const row_top = @as(f32, @floatFromInt(vis_idx)) * 24.0;
        var v = self.target_sidebar_scroll;
        if (row_top < v) {
            v = row_top;
        } else if (row_top + 24.0 > v + view_h) {
            v = row_top + 24.0 - view_h;
        }
        self.setScrollForTarget(.sidebar_v, v, .absolute);
    }
    fn cancelSidebarInline(self: *App) void {
        self.sidebar_inline_kind = .none;
        self.sidebar_inline_parent_node = null;
        self.sidebar_inline_target_node = null;
        platform.c.sweep_window_invalidate();
    }

    fn commitSidebarInline(self: *App) void {
        const kind = self.sidebar_inline_kind;
        if (kind == .none) return;
        const raw_text = std.mem.trim(u8, self.sidebar_inline_buf.items, " \t\r\n");
        const target_node_opt = self.sidebar_inline_target_node;
        const parent_node_opt = self.sidebar_inline_parent_node;
        self.sidebar_inline_kind = .none;

        if (raw_text.len == 0) {
            platform.c.sweep_window_invalidate();
            return;
        }

        if (kind == .rename) {
            if (target_node_opt) |tidx| {
                if (tidx < self.tree.nodes.items.len) {
                    const node = self.tree.nodes.items[tidx];
                    const old_path = node.full_path;
                    const is_dir = node.is_dir;
                    if (!std.mem.eql(u8, raw_text, node.name)) {
                        const parent_dir = std.fs.path.dirname(old_path) orelse "";
                        const new_path_res = if (parent_dir.len > 0)
                            std.fs.path.join(self.gpa, &.{ parent_dir, raw_text })
                        else
                            self.gpa.dupe(u8, raw_text);
                        if (new_path_res) |new_path| {
                            defer self.gpa.free(new_path);
                            if (platform.c.sweep_rename_path(old_path.ptr, old_path.len, new_path.ptr, new_path.len)) {
                                for (self.docs.items) |d| {
                                    if (d.path) |dp| {
                                        if (std.ascii.eqlIgnoreCase(dp, old_path)) {
                                            self.setDocumentPath(d, new_path) catch {};
                                        } else if (is_dir and dp.len > old_path.len and (dp[old_path.len] == '\\' or dp[old_path.len] == '/') and std.ascii.eqlIgnoreCase(dp[0..old_path.len], old_path)) {
                                            if (std.fmt.allocPrint(self.gpa, "{s}{s}", .{ new_path, dp[old_path.len..] })) |updated| {
                                                defer self.gpa.free(updated);
                                                self.setDocumentPath(d, updated) catch {};
                                            } else |_| {}
                                        }
                                    }
                                }
                                self.updateWindowTitle();
                                self.refreshFileTree(null) catch {};
                                self.selected_sidebar_node = self.findNodeByPath(new_path);
                                self.showToast(platform.c.SWEEP_NOTICE_SUCCESS, "Renamed", baseName(new_path));
                            } else {
                                self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Rename Failed", raw_text);
                            }
                        } else |_| {}
                    }
                }
            }
            platform.c.sweep_window_invalidate();
            return;
        }

        const base_dir = if (parent_node_opt) |pid| blk: {
            if (pid < self.tree.nodes.items.len) break :blk self.tree.nodes.items[pid].full_path;
            break :blk self.tree.root_path orelse return;
        } else self.tree.root_path orelse return;

        const full_path = std.fs.path.join(self.gpa, &.{ base_dir, raw_text }) catch return;
        defer self.gpa.free(full_path);

        if (kind == .new_file) {
            if (std.fs.path.dirname(full_path)) |pdir| {
                _ = platform.c.sweep_create_dir(pdir.ptr, pdir.len);
            }
            platform.writeFile(full_path, "") catch |err| {
                self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Create Failed", @errorName(err));
                return;
            };
            var expand_rel: ?[]const u8 = null;
            if (self.tree.root_path) |root| {
                if (full_path.len > root.len + 1) {
                    expand_rel = std.fs.path.dirname(full_path[root.len + 1 ..]);
                }
            }
            self.refreshFileTree(expand_rel) catch {};
            self.selected_sidebar_node = self.findNodeByPath(full_path);
            self.openFile(full_path) catch {};
            self.showToast(platform.c.SWEEP_NOTICE_SUCCESS, "Created File", baseName(full_path));
        } else if (kind == .new_folder) {
            if (platform.c.sweep_create_dir(full_path.ptr, full_path.len)) {
                var expand_rel: ?[]const u8 = null;
                if (self.tree.root_path) |root| {
                    if (full_path.len > root.len + 1) {
                        expand_rel = full_path[root.len + 1 ..];
                    }
                }
                self.refreshFileTree(expand_rel) catch {};
                self.selected_sidebar_node = self.findNodeByPath(full_path);
                self.showToast(platform.c.SWEEP_NOTICE_SUCCESS, "Created Folder", baseName(full_path));
            } else {
                self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Create Folder Failed", raw_text);
            }
        }
        platform.c.sweep_window_invalidate();
    }

    fn inlineDeleteSelection(self: *App) void {
        const s = @min(self.sidebar_inline_anchor, self.sidebar_inline_cursor);
        const e = @max(self.sidebar_inline_anchor, self.sidebar_inline_cursor);
        if (e > s and e <= self.sidebar_inline_buf.items.len) {
            const tail = self.sidebar_inline_buf.items[e..];
            std.mem.copyForwards(u8, self.sidebar_inline_buf.items[s..], tail);
            self.sidebar_inline_buf.items.len -= (e - s);
            self.sidebar_inline_cursor = s;
            self.sidebar_inline_anchor = s;
        }
    }

    fn inlineInsertText(self: *App, text: []const u8) void {
        // Strip newlines from pasted or typed filenames
        for (text) |ch| {
            if (ch == '\r' or ch == '\n') continue;
            self.inlineDeleteSelection();
            const c = std.math.clamp(self.sidebar_inline_cursor, 0, self.sidebar_inline_buf.items.len);
            self.sidebar_inline_buf.insert(self.gpa, c, ch) catch return;
            self.sidebar_inline_cursor = c + 1;
            self.sidebar_inline_anchor = self.sidebar_inline_cursor;
        }
        self.resetCursorBlink();
        platform.c.sweep_window_invalidate();
    }

    fn handleSidebarInlineKey(self: *App, vk: u32, ctrl: bool, shift: bool, alt: bool) bool {
        if (self.sidebar_inline_kind == .none) return false;
        if (alt) return true;

        const len = self.sidebar_inline_buf.items.len;
        self.sidebar_inline_cursor = @min(self.sidebar_inline_cursor, len);
        self.sidebar_inline_anchor = @min(self.sidebar_inline_anchor, len);

        if (ctrl) {
            switch (vk) {
                'A' => {
                    self.sidebar_inline_anchor = 0;
                    self.sidebar_inline_cursor = len;
                },
                'C' => {
                    const s = @min(self.sidebar_inline_anchor, self.sidebar_inline_cursor);
                    const e = @max(self.sidebar_inline_anchor, self.sidebar_inline_cursor);
                    if (e > s) platform.writeClipboard(self.sidebar_inline_buf.items[s..e]);
                },
                'X' => {
                    const s = @min(self.sidebar_inline_anchor, self.sidebar_inline_cursor);
                    const e = @max(self.sidebar_inline_anchor, self.sidebar_inline_cursor);
                    if (e > s) {
                        platform.writeClipboard(self.sidebar_inline_buf.items[s..e]);
                        self.inlineDeleteSelection();
                    }
                },
                'V' => {
                    platform.c.sweep_window_paste_clipboard();
                },
                0x08 => { // Ctrl+Backspace
                    if (self.sidebar_inline_anchor != self.sidebar_inline_cursor) {
                        self.inlineDeleteSelection();
                    } else if (self.sidebar_inline_cursor > 0) {
                        var pos = self.sidebar_inline_cursor;
                        while (pos > 0 and self.sidebar_inline_buf.items[pos - 1] == ' ') pos -= 1;
                        while (pos > 0 and self.sidebar_inline_buf.items[pos - 1] != ' ' and self.sidebar_inline_buf.items[pos - 1] != '.' and self.sidebar_inline_buf.items[pos - 1] != '/' and self.sidebar_inline_buf.items[pos - 1] != '\\') pos -= 1;
                        if (pos == self.sidebar_inline_cursor and pos > 0) pos -= 1;
                        self.sidebar_inline_anchor = pos;
                        self.inlineDeleteSelection();
                    }
                },
                0x25 => { // Ctrl+Left
                    var pos = self.sidebar_inline_cursor;
                    while (pos > 0 and self.sidebar_inline_buf.items[pos - 1] == ' ') pos -= 1;
                    while (pos > 0 and self.sidebar_inline_buf.items[pos - 1] != '.' and self.sidebar_inline_buf.items[pos - 1] != '/' and self.sidebar_inline_buf.items[pos - 1] != '\\') pos -= 1;
                    self.sidebar_inline_cursor = pos;
                    if (!shift) self.sidebar_inline_anchor = pos;
                },
                0x27 => { // Ctrl+Right
                    var pos = self.sidebar_inline_cursor;
                    while (pos < len and (self.sidebar_inline_buf.items[pos] == '.' or self.sidebar_inline_buf.items[pos] == '/' or self.sidebar_inline_buf.items[pos] == '\\')) pos += 1;
                    while (pos < len and self.sidebar_inline_buf.items[pos] != '.' and self.sidebar_inline_buf.items[pos] != '/' and self.sidebar_inline_buf.items[pos] != '\\') pos += 1;
                    self.sidebar_inline_cursor = pos;
                    if (!shift) self.sidebar_inline_anchor = pos;
                },
                else => return false,
            }
            self.resetCursorBlink();
            platform.c.sweep_window_invalidate();
            return true;
        }

        switch (vk) {
            0x0D => self.commitSidebarInline(),
            0x1B => self.cancelSidebarInline(),
            0x08 => {
                if (self.sidebar_inline_anchor != self.sidebar_inline_cursor) {
                    self.inlineDeleteSelection();
                } else if (self.sidebar_inline_cursor > 0) {
                    var prev = self.sidebar_inline_cursor - 1;
                    while (prev > 0 and (self.sidebar_inline_buf.items[prev] & 0xC0) == 0x80) prev -= 1;
                    self.sidebar_inline_anchor = prev;
                    self.inlineDeleteSelection();
                }
            },
            0x2E => {
                if (self.sidebar_inline_anchor != self.sidebar_inline_cursor) {
                    self.inlineDeleteSelection();
                } else if (self.sidebar_inline_cursor < len) {
                    var next = self.sidebar_inline_cursor + 1;
                    while (next < len and (self.sidebar_inline_buf.items[next] & 0xC0) == 0x80) next += 1;
                    self.sidebar_inline_anchor = next;
                    self.inlineDeleteSelection();
                }
            },
            0x25 => { // Left
                if (!shift and self.sidebar_inline_anchor != self.sidebar_inline_cursor) {
                    const s = @min(self.sidebar_inline_anchor, self.sidebar_inline_cursor);
                    self.sidebar_inline_cursor = s;
                    self.sidebar_inline_anchor = s;
                } else if (self.sidebar_inline_cursor > 0) {
                    var prev = self.sidebar_inline_cursor - 1;
                    while (prev > 0 and (self.sidebar_inline_buf.items[prev] & 0xC0) == 0x80) prev -= 1;
                    self.sidebar_inline_cursor = prev;
                    if (!shift) self.sidebar_inline_anchor = prev;
                }
            },
            0x27 => { // Right
                if (!shift and self.sidebar_inline_anchor != self.sidebar_inline_cursor) {
                    const e = @max(self.sidebar_inline_anchor, self.sidebar_inline_cursor);
                    self.sidebar_inline_cursor = e;
                    self.sidebar_inline_anchor = e;
                } else if (self.sidebar_inline_cursor < len) {
                    var next = self.sidebar_inline_cursor + 1;
                    while (next < len and (self.sidebar_inline_buf.items[next] & 0xC0) == 0x80) next += 1;
                    self.sidebar_inline_cursor = next;
                    if (!shift) self.sidebar_inline_anchor = next;
                }
            },
            0x24 => { // Home
                self.sidebar_inline_cursor = 0;
                if (!shift) self.sidebar_inline_anchor = 0;
            },
            0x23 => { // End
                self.sidebar_inline_cursor = len;
                if (!shift) self.sidebar_inline_anchor = len;
            },
            else => return false,
        }
        self.resetCursorBlink();
        platform.c.sweep_window_invalidate();
        return true;
    }

    fn beginSidebarNewFile(self: *App, target: file_tree.CreateTarget) void {
        self.beginSidebarInlineNew(.new_file, target);
    }

    fn beginSidebarNewFolder(self: *App, target: file_tree.CreateTarget) void {
        self.beginSidebarInlineNew(.new_folder, target);
    }

    fn beginSidebarRename(self: *App, path: []const u8, is_dir: bool) void {
        if (self.findNodeByPath(path)) |nidx| {
            self.beginSidebarInlineRename(nidx);
            return;
        }
        self.setSidebarTarget(path, is_dir);
        self.openQuickInput(.sidebar_rename, "Rename", "Enter new name", baseName(path));
    }

    fn beginSidebarDelete(self: *App, path: []const u8, is_dir: bool) void {
        self.setSidebarTarget(path, is_dir);
        var msg_buf: [512]u8 = undefined;
        const name = baseName(path);
        const title = if (is_dir) "Delete Folder" else "Delete File";
        const desc = std.fmt.bufPrint(&msg_buf, "Move '{s}' to the Recycle Bin?", .{name}) catch "Move item to Recycle Bin?";
        self.openDialog(.sidebar_confirm_delete, .{
            .kind = platform.c.SWEEP_DIALOG_CONFIRM_CLOSE,
            .selected = 0,
            .title = platform.text(title),
            .description = platform.text(desc),
            .initial_query = platform.text(""),
            .replace_text = platform.text(""),
            .items = null,
            .item_count = 0,
            .settings = self.makeUserSettingsStruct(),
            .palette = self.currentChromeStruct(),
            .find_replace_mode = false,
            .find_case_sensitive = false,
            .find_whole_word = false,
            .match_current = 0,
            .match_total = 0,
        });
    }

    fn collapseAllFolders(self: *App) void {
        for (self.tree.nodes.items) |*n| {
            if (n.is_dir) n.expanded = false;
        }
        self.tree.rebuildVisible(self.gpa) catch {};
        self.sidebar_scroll = 0;
        self.target_sidebar_scroll = 0;
        platform.c.sweep_window_invalidate();
    }

    fn currentSelectedOrActiveTarget(self: *const App) ?struct { path: []const u8, is_dir: bool } {
        if (self.sidebar_focused) {
            if (self.selected_sidebar_node) |idx| {
                if (idx < self.tree.nodes.items.len) {
                    const n = self.tree.nodes.items[idx];
                    return .{ .path = n.full_path, .is_dir = n.is_dir };
                }
            }
        }
        if (self.activeEditorDoc()) |d| {
            if (d.path) |p| return .{ .path = p, .is_dir = false };
        }
        if (self.selected_sidebar_node) |idx| {
            if (idx < self.tree.nodes.items.len) {
                const n = self.tree.nodes.items[idx];
                return .{ .path = n.full_path, .is_dir = n.is_dir };
            }
        }
        return null;
    }

    fn openMenu(self: *App, x: f32, y: f32, items: []const context_menu_mod.Item) void {
        self.clearPointerPress();
        const m = self.settings.metrics();
        self.context_menu.open(x, y, self.client_w, self.client_h, m.titlebar_height, items);
    }

    fn openSidebarContextMenu(self: *App, x: f32, y: f32, target_node: ?usize) void {
        self.context_menu.target_node_idx = target_node;
        self.context_menu.target_doc_id = null;
        const has_target = target_node != null;

        var items: [8]context_menu_mod.Item = undefined;
        var n: usize = 0;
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
        self.openMenu(x, y, items[0..n]);
    }

    fn openEditorContextMenu(self: *App, x: f32, y: f32) void {
        self.context_menu.target_doc_id = null;
        self.context_menu.target_node_idx = null;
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
        self.openMenu(x, y, &items);
    }

    fn openTerminalContextMenu(self: *App, x: f32, y: f32) void {
        self.context_menu.target_doc_id = null;
        self.context_menu.target_node_idx = null;
        const items = [_]context_menu_mod.Item{
            .{ .action = .term_paste, .label = "Paste", .shortcut = "Ctrl+Shift+V", .icon = .paste },
            .{ .action = .term_split, .label = "New Terminal Split", .shortcut = "Ctrl+Shift+`", .icon = .terminal, .separator_before = true },
            .{ .action = .term_profiles, .label = "New Terminal with Profile...", .icon = .terminal },
            .{ .action = .term_hide, .label = "Hide Terminal", .shortcut = "Ctrl+`", .icon = .close, .separator_before = true },
            .{ .action = .term_kill, .label = "Kill Terminal Session", .shortcut = "Ctrl+Shift+Q", .icon = .trash },
        };
        self.openMenu(x, y, &items);
    }

    fn terminalMenuAnchor(self: *const App) struct { x: f32, y: f32 } {
        if (self.panes.focusedLeaf()) |leaf| {
            if (leaf.kind == .terminal) {
                if (TerminalButton.profiles.bounds(leaf.bounds)) |button| {
                    return .{ .x = button.x, .y = leaf.bounds.y + terminal_header_h };
                }
            }
            return .{ .x = leaf.bounds.x + 8, .y = leaf.bounds.y + terminal_header_h };
        }
        return .{ .x = 8, .y = self.settings.metrics().titlebar_height + 4 };
    }

    fn openShellMenu(self: *App, choose_default: bool) void {
        const catalog = self.shellCatalog().*;
        const selected = if (choose_default) catalog.preferred else self.defaultShell();
        var items: [shell_profiles.builtins.len + custom_shell.max_count]context_menu_mod.Item = undefined;
        comptime std.debug.assert(items.len <= context_menu_mod.max_items);
        var n: usize = 0;
        for (shell_profiles.builtins) |builtin| {
            if (builtin == .auto) {
                if (!choose_default) continue;
            } else if (!catalog.has(builtin)) continue;
            items[n] = shellMenuItem(.{ .builtin = builtin }, choose_default, selected);
            n += 1;
        }
        for (self.customProfiles(), 0..) |profile, i| {
            items[n] = shellMenuItem(.{ .custom = profile }, choose_default, selected);
            items[n].separator_before = i == 0 and n > 0;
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
        self.context_menu.target_node_idx = null;
        self.context_menu.target_doc_id = null;
        const anchor = self.terminalMenuAnchor();
        self.openMenu(anchor.x, anchor.y, items[0..n]);
    }

    fn shellMenuItem(profile: shell_profiles.Profile, choose_default: bool, selected: ?shell_profiles.Profile) context_menu_mod.Item {
        return .{
            .action = if (choose_default) .{ .term_set_default = profile } else .{ .term_open_profile = profile },
            .label = profile.label(),
            .shortcut = if (std.meta.eql(selected, @as(?shell_profiles.Profile, profile))) "Default" else "",
            .icon = .terminal,
        };
    }

    fn openTabContextMenu(self: *App, x: f32, y: f32, doc_id: u32) void {
        const doc = self.findDoc(doc_id) orelse return;
        self.context_menu.target_doc_id = doc_id;
        self.context_menu.target_node_idx = null;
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
        self.openMenu(x, y, &items);
    }

    fn closeDocsMatching(self: *App, keep_id: u32, mode: CloseMode) void {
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

    fn executeContextMenuAction(self: *App, action: context_menu_mod.Action) void {
        const node = self.context_menu.target_node_idx;
        const entry = if (node) |idx| self.tree.nodes.items[idx] else null;
        const tab_doc = self.context_menu.target_doc_id;
        const doc = if (tab_doc) |id| self.findDoc(id) else null;
        const path = if (entry) |e| e.full_path else if (doc) |d| d.path else null;
        const create_target: file_tree.CreateTarget = if (node) |idx| .{ .node = idx } else .root;
        switch (action) {
            .sb_new_file => self.beginSidebarNewFile(create_target),
            .sb_new_folder => self.beginSidebarNewFolder(create_target),
            .sb_rename => {
                if (node) |idx| self.beginSidebarInlineRename(idx);
            },
            .sb_delete => {
                if (entry) |e| self.beginSidebarDelete(e.full_path, e.is_dir);
            },
            .sb_copy_path, .tab_copy_path => {
                if (path) |p| {
                    platform.writeClipboard(p);
                    self.showToast(platform.c.SWEEP_NOTICE_INFO, "Copied Path", baseName(p));
                }
            },
            .sb_reveal, .tab_reveal => {
                const reveal = path orelse self.tree.root_path orelse return;
                _ = platform.c.sweep_reveal_in_explorer(reveal.ptr, reveal.len);
            },
            .sb_collapse_all => self.collapseAllFolders(),
            .sb_close_folder => self.closeFolder(),
            .ed_cut => {
                if (self.activeEditorDoc()) |d| {
                    if (d.cutText(self.gpa, platform.tickMs())) |txt| {
                        defer self.gpa.free(txt);
                        platform.writeClipboard(txt);
                        self.markDocChanged(d);
                        self.updateWindowTitle();
                    } else |_| {}
                }
            },
            .ed_copy => {
                if (self.activeEditorDoc()) |d| {
                    if (d.copyText(self.gpa)) |txt| {
                        defer self.gpa.free(txt);
                        platform.writeClipboard(txt);
                    } else |_| {}
                }
            },
            .ed_paste, .term_paste => platform.c.sweep_window_paste_clipboard(),
            .ed_select_all => {
                if (self.activeEditorDoc()) |d| d.cursors.selectAll(self.gpa, &d.table) catch {};
            },
            .ed_goto_definition => self.executeCommand(.goto_definition),
            .ed_toggle_comment => self.executeCommand(.toggle_line_comment),
            .ed_find => self.executeCommand(.find),
            .ed_split_right => self.executeCommand(.split_editor_right),
            .ed_split_down => self.executeCommand(.split_editor_down),
            .ed_command_palette => self.openCommandPalette(),
            .tab_close => {
                if (tab_doc) |id| self.closeDocById(id, false) catch {};
            },
            .tab_close_others => {
                if (tab_doc) |id| self.closeDocsMatching(id, .others);
            },
            .tab_close_right => {
                if (tab_doc) |id| self.closeDocsMatching(id, .right);
            },
            .tab_split_right, .tab_split_down => {
                if (tab_doc) |id| {
                    if (!self.ensureDocLoaded(self.findDoc(id) orelse return)) return;
                    const axis: pane_tree.SplitAxis = if (action == .tab_split_right) .horizontal else .vertical;
                    _ = self.panes.splitPane(self.gpa, self.panes.focused_pane_id, axis, 0.5, .editor, id, null) catch {};
                    self.scheduleSession();
                    self.layoutWorkspace();
                }
            },
            .term_split => self.openNewTerminalSplit(null),
            .term_profiles => self.openShellMenu(false),
            .term_choose_default => self.openShellMenu(true),
            .term_open_profile => |profile| self.openNewTerminalSplit(profile),
            .term_set_default => |profile| {
                if (!self.shellCatalog().setDefault(profile)) {
                    self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Could not save the default shell", profile.label());
                }
            },
            .term_hide => if (self.panes.focusedLeaf()) |leaf| {
                if (leaf.kind == .terminal) self.hideTerminalPane(leaf.id);
            },
            .term_kill => self.killFocusedTerminal(),
        }
        platform.c.sweep_window_invalidate();
    }
    fn openConfirmCloseDialog(self: *App, file_name: []const u8) void {
        var msg_buf: [512]u8 = undefined;
        const desc = std.fmt.bufPrint(&msg_buf, "Do you want to save changes to '{s}' before closing?", .{file_name}) catch "Save changes before closing?";
        self.openDialog(.confirm_close, .{
            .kind = platform.c.SWEEP_DIALOG_CONFIRM_CLOSE,
            .selected = 0,
            .title = platform.text("Unsaved Changes"),
            .description = platform.text(desc),
            .initial_query = platform.text(""),
            .replace_text = platform.text(""),
            .items = null,
            .item_count = 0,
            .settings = self.makeUserSettingsStruct(),
            .palette = self.currentChromeStruct(),
            .find_replace_mode = false,
            .find_case_sensitive = false,
            .find_whole_word = false,
            .match_current = 0,
            .match_total = 0,
        });
    }

    fn executeCommand(self: *App, cmd: CommandId) void {
        const now = platform.tickMs();
        const doc_opt = self.activeEditorDoc();
        switch (cmd) {
            .new_file => _ = self.newScratchDoc() catch {},
            .open_file => {
                self.prepareForModal(false);
                var buf: [4096]u8 = undefined;
                var len: usize = 0;
                if (platform.c.sweep_open_file_dialog(&buf, buf.len, &len) and len > 0) {
                    self.openFile(buf[0..len]) catch {};
                }
            },
            .open_folder => {
                self.prepareForModal(false);
                var buf: [4096]u8 = undefined;
                var len: usize = 0;
                if (platform.c.sweep_open_folder_dialog(&buf, buf.len, &len) and len > 0) {
                    self.openFolder(buf[0..len], .explicit) catch {};
                }
            },
            .save_file => if (doc_opt) |d| {
                self.saveDocument(d, false, .none);
            },
            .save_file_as => if (doc_opt) |d| {
                self.saveDocument(d, true, .none);
            },
            .close_tab => if (doc_opt) |d| {
                self.closeDocById(d.id, false) catch {};
            },
            .quick_open => self.openQuickOpen(),
            .goto_line => self.openGoToLine(),
            .find => self.openFindReplace(false),
            .find_replace => self.openFindReplace(true),
            .toggle_sidebar => {
                self.startSidebarToggle(!self.settings.show_sidebar);
            },
            .toggle_terminal => self.toggleTerminal() catch {},
            .split_terminal => self.openNewTerminalSplit(null),
            .kill_terminal => self.killFocusedTerminal(),
            .open_terminal_profile => self.openShellMenu(false),
            .select_default_terminal_profile => self.openShellMenu(true),
            .split_editor_right => {
                const did = if (doc_opt) |d| d.id else null;
                _ = self.panes.splitPane(self.gpa, self.panes.focused_pane_id, .horizontal, 0.5, .editor, did, null) catch {};
                self.scheduleSession();
                self.layoutWorkspace();
            },
            .split_editor_down => {
                const did = if (doc_opt) |d| d.id else null;
                _ = self.panes.splitPane(self.gpa, self.panes.focused_pane_id, .vertical, 0.5, .editor, did, null) catch {};
                self.scheduleSession();
                self.layoutWorkspace();
            },
            .toggle_zoom_pane => {
                if (self.panes.zoomed_pane_id != null) {
                    self.panes.zoomed_pane_id = null;
                } else {
                    self.panes.zoomed_pane_id = self.panes.focused_pane_id;
                }
                self.layoutWorkspace();
            },
            .close_pane => self.closeFocusedPane(),
            .next_tab => self.cycleTab(1),
            .prev_tab => self.cycleTab(-1),
            .open_settings => self.openSettings(),
            .toggle_theme => self.setTheme(if (self.currentAppearance().chrome.is_dark) .light else .dark),
            .theme_auto => self.setTheme(.auto),
            .theme_dark => self.setTheme(.dark),
            .theme_light => self.setTheme(.light),
            .focus_next_region => self.cycleRegionFocus(false),
            .toggle_line_numbers => self.settings.show_line_numbers = !self.settings.show_line_numbers,
            .toggle_cursor_blink => {
                self.settings.cursor_blink = !self.settings.cursor_blink;
                self.resetCursorBlink();
            },
            .select_next_occurrence => if (doc_opt) |d| {
                self.rememberCursor(d);
                _ = d.selectNextOccurrence(self.gpa) catch {};
                if (self.panes.focusedLeaf()) |leaf| self.ensureCaretVisible(d, leaf);
            },
            .toggle_line_comment => if (doc_opt) |d| {
                d.toggleLineComment(self.gpa, now) catch {};
                self.markDocChanged(d);
            },
            .move_line_up => if (doc_opt) |d| {
                d.moveLinesUp(self.gpa, now) catch {};
                self.markDocChanged(d);
            },
            .move_line_down => if (doc_opt) |d| {
                d.moveLinesDown(self.gpa, now) catch {};
                self.markDocChanged(d);
            },
            .duplicate_line, .copy_line_up => if (doc_opt) |d| {
                const revision = d.table.revision;
                if (cmd == .copy_line_up) d.duplicateLinesUp(self.gpa, now) catch {} else d.duplicateLines(self.gpa, now) catch {};
                if (d.table.revision != revision) {
                    self.markDocChanged(d);
                    self.updateWindowTitle();
                }
                self.revealEditorSelection(d);
            },
            .format_document => if (doc_opt) |d| self.formatDocument(d),
            .delete_line => if (doc_opt) |d| {
                d.deleteLines(self.gpa, now) catch {};
                self.markDocChanged(d);
            },
            .undo => if (doc_opt) |d| {
                _ = d.undo(self.gpa) catch {};
                self.markDocChanged(d);
                self.updateWindowTitle();
            },
            .redo => if (doc_opt) |d| {
                _ = d.redo(self.gpa) catch {};
                self.markDocChanged(d);
                self.updateWindowTitle();
            },
            .zoom_in => {
                if (self.settings.editor_font_size < 32) {
                    self.settings.editor_font_size += 1;
                    self.applyFontSettings();
                }
            },
            .zoom_out => {
                if (self.settings.editor_font_size > 9) {
                    self.settings.editor_font_size -= 1;
                    self.applyFontSettings();
                }
            },
            .zoom_reset => {
                self.settings.editor_font_size = 14;
                self.applyFontSettings();
            },
            .new_file_in_workspace => self.beginSidebarNewFile(.{ .selection = self.selected_sidebar_node }),
            .new_folder_in_workspace => self.beginSidebarNewFolder(.{ .selection = self.selected_sidebar_node }),
            .rename_file => {
                if (self.currentSelectedOrActiveTarget()) |tgt| {
                    self.beginSidebarRename(tgt.path, tgt.is_dir);
                }
            },
            .delete_file => {
                if (self.currentSelectedOrActiveTarget()) |tgt| {
                    self.beginSidebarDelete(tgt.path, tgt.is_dir);
                }
            },
            .reveal_in_explorer => {
                if (self.currentSelectedOrActiveTarget()) |tgt| {
                    _ = platform.c.sweep_reveal_in_explorer(tgt.path.ptr, tgt.path.len);
                } else if (self.tree.root_path) |r| {
                    _ = platform.c.sweep_reveal_in_explorer(r.ptr, r.len);
                }
            },
            .collapse_folders => self.collapseAllFolders(),
            .trigger_suggest => {
                if (self.completionEditor()) |doc| {
                    if (self.lsp_enabled and lsp_mod.supports(doc.path orelse "") and doc.cursors.items.items.len == 1 and doc.cursors.primarySelection().isEmpty()) {
                        self.completion_wake = null;
                        self.dismissCompletion();
                        self.lsp.requestExplicit(self.gpa, doc, self.tree.root_path) catch {};
                        self.reportLspFailure();
                    }
                }
            },
            .trigger_parameter_hints => {
                if (self.completionEditor()) |doc| {
                    if (self.lsp_enabled and lsp_mod.supports(doc.path orelse "") and doc.cursors.items.items.len == 1) {
                        self.lsp.requestSignatureHelp(self.gpa, doc, self.tree.root_path, null, false);
                    }
                }
            },
            .show_hover => {
                if (self.completionEditor()) |doc| {
                    if (self.lsp_enabled and doc.cursors.items.items.len == 1) {
                        const off = doc.cursors.primarySelection().head;
                        self.hover_active_offset = off;
                        self.triggerHoverAt(doc, off);
                    }
                }
            },
            .goto_definition => {
                if (self.completionEditor()) |doc| {
                    if (self.lsp_enabled and lsp_mod.supports(doc.path orelse "")) {
                        self.lsp.requestDefinition(self.gpa, doc, self.tree.root_path, doc.cursors.primarySelection().head, true);
                    }
                }
            },
            .next_problem => self.jumpDiagnostic(true),
            .prev_problem => self.jumpDiagnostic(false),
            .toggle_line_ending => {
                if (doc_opt) |d| {
                    const next_eol: doc_mod.LineEnding = if (d.table.line_ending == .lf) .crlf else .lf;
                    d.convertLineEndings(self.gpa, next_eol, now) catch {};
                    self.markDocChanged(d);
                    self.updateWindowTitle();
                    self.showToast(platform.c.SWEEP_NOTICE_INFO, "Line Endings", next_eol.label());
                }
            },
            .trust_workspace => self.workspaceTrustAction(doc_opt, true),
            .revoke_workspace_trust => self.workspaceTrustAction(doc_opt, false),
            .workspace_trust_status => self.workspaceTrustAction(doc_opt, null),
            .restart_lsp => {
                if (self.lsp_enabled) {
                    self.resetLanguageServers();
                    if (self.focusedEditorDocument()) |doc| {
                        self.observeLspFocus(doc.id, true);
                    }
                    self.showToast(platform.c.SWEEP_NOTICE_INFO, "Language Servers Restarted", "LSP sessions will reinitialize on demand.");
                }
            },
        }
        platform.c.sweep_window_invalidate();
    }

    fn queueWorkspaceTrustPrompt(self: *App) void {
        if (!self.trust_prompt_pending or self.initial_layout_pending) return;
        self.trust_prompt_pending = platform.c.sweep_window_post_workspace_trust_prompt();
    }

    fn dismissWorkspaceTrustPrompt(self: *App) void {
        if (self.active_dialog != .workspace_trust) return;
        self.active_dialog = .none;
        platform.c.sweep_dialog_close();
    }

    fn onWorkspaceTrustPrompt(ctx: ?*anyopaque) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        if (!self.trust_prompt_pending) return;
        self.trust_prompt_pending = false;
        if (self.active_dialog != .none) return;
        const root = self.tree.root_path orelse return;
        var scratch: workspace_trust.PathBuffer = undefined;
        const folder = workspace_trust.effectiveFolder(root, null, &scratch) catch return;
        self.trust.ensureLoaded(self.gpa);
        if (self.trust.isTrusted(folder)) return;

        self.openDialog(.workspace_trust, .{
            .kind = platform.c.SWEEP_DIALOG_WORKSPACE_TRUST,
            .selected = 0,
            .title = platform.text("Trust this folder?"),
            .description = platform.text(folder),
            .initial_query = platform.text(""),
            .replace_text = platform.text(""),
            .items = null,
            .item_count = 0,
            .settings = self.makeUserSettingsStruct(),
            .palette = self.currentChromeStruct(),
            .find_replace_mode = false,
            .find_case_sensitive = false,
            .find_whole_word = false,
            .match_current = 0,
            .match_total = 0,
        });
    }

    fn acceptWorkspaceTrust(self: *App, shown_folder: []const u8) void {
        if (self.active_dialog != .workspace_trust) return;
        self.active_dialog = .none;
        // A directory link may have been redirected while the prompt was open.
        const root = self.tree.root_path orelse return;
        var scratch: workspace_trust.PathBuffer = undefined;
        const folder = workspace_trust.effectiveFolder(root, null, &scratch) catch return;
        if (!workspace_trust.sameFolder(shown_folder, folder)) return;
        if (self.approveWorkspaceFolder(folder)) platform.c.sweep_window_invalidate();
    }

    fn approveWorkspaceFolder(self: *App, folder: []const u8) bool {
        self.trust.approve(self.gpa, folder) catch {
            self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Could Not Save Trust", "The folder remains restricted.");
            return false;
        };
        self.lsp_focused_doc = null;
        return true;
    }

    fn workspaceTrustAction(self: *App, doc: ?*Document, approve: ?bool) void {
        const path = if (doc) |d| d.path else null;
        var scratch: workspace_trust.PathBuffer = undefined;
        const folder = workspace_trust.effectiveFolder(self.tree.root_path, path, &scratch) catch {
            self.showToast(platform.c.SWEEP_NOTICE_INFO, "Workspace Restricted", "Open an existing folder or saved file to manage trust.");
            return;
        };
        self.trust.ensureLoaded(self.gpa);
        if (approve) |allow| {
            if (allow) {
                if (!self.approveWorkspaceFolder(folder)) return;
            } else {
                self.stopWorkspaceTools(folder);
                self.trust.revoke(self.gpa, folder) catch {
                    self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Could Not Save Revocation", "The folder is restricted for this window, but the revocation could not be saved.");
                    return;
                };
            }
        }
        const title = if (!self.trust.isTrusted(folder))
            "Workspace Restricted"
        else if (path != null and !workspace_trust.containsFile(folder, path.?))
            "Folder Trusted; Active File Restricted"
        else
            "Workspace Trusted";
        self.showToast(platform.c.SWEEP_NOTICE_INFO, title, folder);
    }

    fn stopWorkspaceTools(self: *App, folder: ?[]const u8) void {
        var next = self.save_jobs;
        while (next) |job| : (next = job.next) {
            if (folder == null or workspace_trust.sameFolder(job.tool_folder, folder.?)) job.revoked.store(true, .release);
        }
        self.resetLanguageServers();
    }

    fn resetLanguageServers(self: *App) void {
        self.dismissCompletion();
        self.clearHover();
        self.lsp.restartAll(self.gpa);
        self.lsp_focused_doc = null;
        self.lsp_warm_pending = false;
        self.lsp_warm_deadline = null;
        self.rescheduleLspWake();
    }

    fn cycleTab(self: *App, delta: isize) void {
        if (self.docs.items.len <= 1) return;
        const active = self.activeEditorDoc() orelse return;
        var cur: usize = 0;
        for (self.docs.items, 0..) |d, i| {
            if (d.id == active.id) {
                cur = i;
                break;
            }
        }
        const n: isize = @intCast(self.docs.items.len);
        const next_idx: usize = @intCast(@mod(@as(isize, @intCast(cur)) + delta, n));
        self.selectTab(next_idx);
    }

    fn cycleRegionFocus(self: *App, reverse: bool) void {
        const has_sidebar = self.effectiveSidebarWidth() > 0.5 and self.tree.root_path != null;
        var leaves: std.ArrayList(*PaneSlot) = .empty;
        defer leaves.deinit(self.gpa);
        self.panes.collectLeaves(self.gpa, &leaves) catch return;

        var visible_count: usize = 0;
        var visible_ids: [32]u32 = undefined;
        for (leaves.items) |leaf| {
            if (self.panes.zoomed_pane_id) |zid| {
                if (leaf.id != zid) continue;
            }
            if (visible_count < visible_ids.len) {
                visible_ids[visible_count] = leaf.id;
                visible_count += 1;
            }
        }
        const total = visible_count + @intFromBool(has_sidebar);
        if (total <= 1) return;

        var current_slot: usize = 0;
        if (self.sidebar_focused and has_sidebar) {
            current_slot = 0;
        } else {
            const offset: usize = @intFromBool(has_sidebar);
            current_slot = offset;
            for (visible_ids[0..visible_count], 0..) |id, i| {
                if (id == self.panes.focused_pane_id) {
                    current_slot = offset + i;
                    break;
                }
            }
        }
        const next_slot = if (reverse) (if (current_slot == 0) total - 1 else current_slot - 1) else ((current_slot + 1) % total);
        if (has_sidebar and next_slot == 0) {
            self.sidebar_focused = true;
            if (self.selected_sidebar_node == null and self.tree.visible_indices.items.len > 0) {
                self.selected_sidebar_node = self.tree.visible_indices.items[0];
            }
        } else {
            self.sidebar_focused = false;
            const pane_idx = next_slot - @intFromBool(has_sidebar);
            self.panes.focused_pane_id = visible_ids[pane_idx];
        }
        self.resetCursorBlink();
        platform.c.sweep_window_invalidate();
    }

    // ---- Rendering ----
    fn render(self: *App) void {
        const appearance = self.currentAppearance();
        const cp = self.currentChromePalette();
        const sp = appearance.syntax;
        const m = self.settings.metrics();

        if (self.panes.focused_pane_id != self.pane_focus_last_id) {
            self.pane_focus_last_id = self.panes.focused_pane_id;
            if (platform.c.sweep_animations_enabled()) {
                self.pane_focus_t = 0.0;
                platform.c.sweep_window_request_animation_frame();
            } else {
                self.pane_focus_t = 1.0;
            }
        }

        self.renderTitlebar(cp, m);

        // Sidebar
        if (self.effectiveSidebarWidth() > 0.5) {
            self.renderSidebar(cp, sp, m);
        }

        // Workspace Panes
        self.render_leaves.clearRetainingCapacity();
        self.panes.collectLeaves(self.gpa, &self.render_leaves) catch return;

        const multi = self.multiplePanesVisible();
        var focused_vp: ?Rect = null;
        for (self.render_leaves.items) |leaf| {
            if (self.panes.zoomed_pane_id) |zid| {
                if (leaf.id != zid) continue;
            }
            const focused = leaf.id == self.panes.focused_pane_id;
            if (focused) self.observeLspFocus(leaf.active_doc_id, leaf.kind == .editor);
            if (leaf.kind == .editor) {
                if (focused) {
                    self.session_editor_focus = leaf.id;
                    focused_vp = self.editorViewportRect(leaf);
                }
                self.renderEditorPane(leaf, focused, multi, cp, sp, m);
            } else {
                self.renderTerminalPane(leaf, focused, multi, cp, m);
            }
            const pane_rad: f32 = if (m.pane_gap > 1) 6 else 0;
            if (multi and !focused and self.settings.inactive_pane_dim) {
                // Dim inactive split panes so focus reads immediately (like Windows Rex).
                const dim_alpha: u8 = if (cp.is_dark) 44 else 28;
                platform.drawRoundedRect(leaf.bounds.x, leaf.bounds.y, leaf.bounds.width, leaf.bounds.height, pane_rad, 0, cp.pane_bg, dim_alpha);
            }
            const active_border = focused and !self.sidebar_focused;
            const border_alpha: u8 = if (multi and active_border)
                @intFromFloat(@round(75.0 + 85.0 * self.pane_focus_t))
            else
                75;
            platform.drawRoundedRect(leaf.bounds.x, leaf.bounds.y, leaf.bounds.width, leaf.bounds.height, pane_rad, 1.0, cp.border, border_alpha);
        }

        self.completion_popup = null;
        if (self.completionEditor()) |cdoc| {
            if (focused_vp) |vp| {
                const code_x = vp.x + self.gutterWidth(cdoc) + m.code_padding_left;
                self.completion_popup = intellisense_ui.layoutCompletion(
                    &self.lsp,
                    cdoc,
                    vp,
                    code_x,
                    self.ed_cell_w,
                    self.ed_cell_h,
                    &self.completion_first,
                    &self.line_buf,
                    self.gpa,
                );
                if (self.completion_popup) |popup| {
                    if (!self.completion_was_open) {
                        self.completion_was_open = true;
                        self.completion_opened_ms = platform.timeMs();
                        self.completion_sel_init = false;
                        if (platform.c.sweep_animations_enabled()) platform.c.sweep_window_request_animation_frame();
                    }
                    intellisense_ui.drawCompletion(
                        &self.lsp,
                        cdoc,
                        popup,
                        self.completion_hover,
                        self.completion_pressed,
                        self.completion_opened_ms,
                        &self.completion_sel_y,
                        &self.completion_sel_init,
                        cp,
                        sp,
                    );
                } else {
                    self.completion_was_open = false;
                    self.completion_sel_init = false;
                }

                if (self.lsp.signatureFor(cdoc)) |sh| {
                    intellisense_ui.drawSignatureHelp(
                        sh,
                        cdoc,
                        vp,
                        code_x,
                        self.ed_cell_w,
                        self.ed_cell_h,
                        self.completion_popup,
                        &self.line_buf,
                        self.gpa,
                        cp,
                    );
                }

                self.hover_bounds = null;
                if (self.completion_popup == null and !self.context_menu.is_open) {
                    const hv_opt = self.lsp.hoverFor(cdoc);
                    const diags = self.lsp.diagnosticsFor(cdoc);
                    if (hv_opt != null or self.hover_active_offset != null) {
                        self.hover_bounds = intellisense_ui.drawHoverPopover(
                            hv_opt,
                            diags,
                            self.hover_active_offset,
                            cdoc,
                            vp,
                            code_x,
                            self.ed_cell_w,
                            self.ed_cell_h,
                            &self.line_buf,
                            self.gpa,
                            cp,
                        );
                    }
                }
            }
        } else {
            self.completion_was_open = false;
            self.completion_sel_init = false;
            self.hover_bounds = null;
        }

        // Paint tooltips and popup last, above the workspace.
        self.renderPointerTooltip(cp);
        self.context_menu.render(cp, platform.timeMs(), platform.c.sweep_animations_enabled());
    }

    // Paint already traverses the focused pane. Defer activation to the window
    // queue so opening a document never serializes text inside a GPU frame.
    fn observeLspFocus(self: *App, doc_id: ?u32, is_editor: bool) void {
        const next = if (is_editor) doc_id else null;
        if (!self.lsp_enabled or self.lsp_focused_doc == next) return;
        self.lsp_focused_doc = next;
        self.lsp_warm_pending = false;
        self.lsp_warm_deadline = null;
        self.lsp.dismissSignatureHelp();
        self.clearHover();
        const doc = self.findDoc(next orelse return) orelse return;
        if (doc.usesLargeFileMode() or !lsp_mod.supports(doc.path orelse return)) return;
        self.lsp_warm_pending = true;
        self.lsp_warm_deadline = platform.tickMs() + 1;
        self.rescheduleLspWake();
    }

    fn rescheduleLspWake(self: *App) void {
        var earliest: ?i64 = null;
        inline for ([_]?i64{
            self.lsp_warm_deadline,
            if (self.completion_wake) |w| w.deadline else null,
            self.doc_sync_deadline,
            self.hover_dwell_deadline,
            self.tab_bar.path_deadline,
        }) |cand| {
            if (cand) |d| {
                earliest = if (earliest) |e| @min(e, d) else d;
            }
        }
        const target = earliest orelse {
            if (self.lsp_wake_deadline != 0) {
                self.lsp_wake_deadline = 0;
                platform.c.sweep_window_schedule_lsp_wake(0);
            }
            return;
        };
        if (self.lsp_wake_deadline != 0 and self.lsp_wake_deadline <= target) return;
        const now = platform.tickMs();
        const delay: u32 = if (target <= now) 1 else @intCast(@min(target - now, 60_000));
        self.lsp_wake_deadline = target;
        platform.c.sweep_window_schedule_lsp_wake(delay);
    }

    fn clearHover(self: *App) void {
        self.hover_dwell_deadline = null;
        self.hover_dwell_offset = null;
        self.hover_dwell_doc_id = null;
        self.hover_active_offset = null;
        self.hover_bounds = null;
        self.lsp.dismissHover();
    }

    fn markDocChanged(self: *App, doc: *Document) void {
        self.scheduleSession();
        self.clearHover();
        if (!self.lsp_enabled or !lsp_mod.supports(doc.path orelse "")) return;
        if (doc.usesLargeFileMode()) {
            self.lsp.forget(self.gpa, doc);
            return;
        }
        self.doc_sync_doc_id = doc.id;
        self.doc_sync_deadline = platform.tickMs() + 120;
        self.rescheduleLspWake();
    }

    fn triggerHoverAt(self: *App, doc: *Document, offset: usize) void {
        const diags = self.lsp.diagnosticsFor(doc);
        var has_diag = false;
        for (diags) |d| {
            if (offset >= d.start and offset <= @max(d.end, d.start + 1)) {
                has_diag = true;
                break;
            }
        }
        if (has_diag) platform.c.sweep_window_invalidate();
        if (lsp_mod.supports(doc.path orelse "")) {
            self.lsp.requestHover(self.gpa, doc, self.tree.root_path, offset);
        }
    }

    fn jumpDiagnostic(self: *App, forward: bool) void {
        const doc = self.activeEditorDoc() orelse return;
        const diags = self.lsp.diagnosticsFor(doc);
        if (diags.len == 0) {
            self.showToast(platform.c.SWEEP_NOTICE_INFO, "Problems", "No diagnostics in current file");
            return;
        }
        const head = doc.cursors.primarySelection().head;
        var chosen: usize = 0;
        if (forward) {
            chosen = 0;
            for (diags, 0..) |d, i| {
                if (d.start > head) {
                    chosen = i;
                    break;
                }
            }
        } else {
            chosen = diags.len - 1;
            var i = diags.len;
            while (i > 0) {
                i -= 1;
                if (diags[i].start < head) {
                    chosen = i;
                    break;
                }
            }
        }
        const target = diags[chosen];
        doc.cursors.setSingle(self.gpa, Selection.caret(@min(target.start, doc.table.totalBytes()))) catch {};
        if (self.panes.focusedLeaf()) |leaf| self.ensureCaretVisible(doc, leaf);
        self.hover_active_offset = target.start;
        self.lsp.dismissHover();
        self.resetCursorBlink();
        platform.c.sweep_window_invalidate();
    }

    fn focusedEditorDocument(self: *const App) ?*Document {
        const pane = self.panes.focusedLeaf() orelse return null;
        if (pane.kind != .editor) return null;
        return self.findDoc(pane.active_doc_id orelse return null);
    }

    fn completionEditor(self: *const App) ?*Document {
        if (self.sidebar_focused or (self.active_dialog != .none and self.active_dialog != .find_replace) or self.context_menu.is_open) return null;
        return self.focusedEditorDocument();
    }

    fn dismissCompletion(self: *App) void {
        self.completion_wake = null;
        self.completion_popup = null;
        self.completion_first = 0;
        self.completion_hover = null;
        self.completion_pressed = null;
        self.completion_was_open = false;
        self.completion_sel_init = false;
        const repaint = self.lsp.items.items.len != 0;
        self.lsp.clear(self.gpa);
        self.rescheduleLspWake();
        if (repaint) platform.c.sweep_window_invalidate();
    }

    fn scheduleCompletion(self: *App, doc: *Document, typed: []const u8) void {
        if (!self.lsp_enabled or doc.usesLargeFileMode()) return;
        const b = typed[0];
        const trigger: ?u8 = if (typed.len == 1 and self.lsp.isCompletionTrigger(doc, b)) b else null;
        if (trigger == null and !std.ascii.isAlphanumeric(b) and b != '_' and b != '$' and b < 0x80) {
            self.dismissCompletion();
            return;
        }
        if (!lsp_mod.supports(doc.path orelse {
            self.dismissCompletion();
            return;
        })) {
            self.dismissCompletion();
            return;
        }
        if (self.completionEditor() != doc or doc.cursors.items.items.len != 1) {
            self.dismissCompletion();
            return;
        }
        self.completion_wake = null;
        self.lsp.cancelPending(self.gpa);
        const can_retarget = trigger == null and !self.lsp.is_incomplete and self.lsp.retargetToCaret(doc);
        if (can_retarget) {
            self.completion_first = 0;
            self.completion_hover = null;
            self.completion_pressed = null;
            self.lsp.resolveSelected(self.gpa);
            platform.c.sweep_window_invalidate();
        } else if (trigger != null or self.lsp.items.items.len == 0) {
            if (self.lsp.items.items.len == 0) {
                self.completion_popup = null;
                self.completion_first = 0;
                self.completion_hover = null;
                self.completion_pressed = null;
                self.completion_was_open = false;
                self.completion_sel_init = false;
            }
        }
        const debounce_ms: u32 = if (trigger != null) 10 else 25;
        self.completion_wake = .{
            .doc_id = doc.id,
            .revision = doc.table.revision,
            .head = doc.cursors.primarySelection().head,
            .deadline = platform.tickMs() + debounce_ms,
            .trigger = trigger,
        };
        self.rescheduleLspWake();
    }

    fn onLspWake(ctx: ?*anyopaque) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        self.lsp_wake_deadline = 0;
        const now = platform.tickMs();

        if (self.tab_bar.showPathIfDue(now)) {
            if (!platform.c.sweep_animations_enabled()) _ = self.tab_bar.tickPath(0, false);
            platform.c.sweep_window_request_animation_frame();
            platform.c.sweep_window_invalidate();
        }

        if (self.lsp_warm_deadline) |wd| {
            if (wd <= now) {
                self.lsp_warm_deadline = null;
                if (self.lsp_warm_pending) {
                    self.lsp_warm_pending = false;
                    if (self.focusedEditorDocument()) |doc| {
                        if (self.lsp_focused_doc == doc.id) self.lsp.activate(self.gpa, doc, self.tree.root_path);
                    }
                }
            }
        }

        if (self.completion_wake) |wake| {
            if (wake.deadline <= now) {
                self.completion_wake = null;
                if (self.completionEditor()) |doc| {
                    if (doc.id == wake.doc_id and doc.table.revision == wake.revision and
                        doc.cursors.primarySelection().head == wake.head)
                    {
                        self.lsp.request(self.gpa, doc, self.tree.root_path, if (wake.trigger) |b| &.{b} else null) catch {};
                    }
                }
            }
        }

        if (self.doc_sync_deadline) |sd| {
            if (sd <= now) {
                self.doc_sync_deadline = null;
                if (self.doc_sync_doc_id) |did| {
                    if (self.findDoc(did)) |doc| self.lsp.flushDoc(self.gpa, doc);
                }
                self.doc_sync_doc_id = null;
            }
        }

        if (self.hover_dwell_deadline) |hd| {
            if (hd <= now) {
                self.hover_dwell_deadline = null;
                if (self.hover_dwell_doc_id) |did| {
                    if (self.hover_dwell_offset) |off| {
                        if (self.completionEditor()) |doc| {
                            if (doc.id == did and self.completion_popup == null) {
                                self.hover_active_offset = off;
                                self.triggerHoverAt(doc, off);
                            }
                        }
                    }
                }
            }
        }

        self.rescheduleLspWake();
    }

    fn onLspMessage(ctx: ?*anyopaque, token: u32, bytes: [*c]const u8, len: usize) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        if (self.lsp.receive(self.gpa, token, if (bytes != null) bytes[0..len] else null, self.completionEditor())) {
            self.completion_popup = null;
            platform.c.sweep_window_invalidate();
        }
        if (self.lsp.takeDefinition(self.gpa)) |def_val| {
            var def = def_val;
            defer def.deinit(self.gpa);
            if (def.empty_explicit) {
                self.showToast(platform.c.SWEEP_NOTICE_INFO, "Definition", "No definition found");
            } else if (def.path.len > 0) {
                self.openFile(def.path) catch {};
                if (self.activeEditorDoc()) |doc| {
                    const target_off = lsp_mod.utf16ToOffset(&doc.table, def.line, def.character) orelse
                        doc.table.lineColToOffset(def.line, def.character);
                    doc.cursors.setSingle(self.gpa, Selection.caret(target_off)) catch {};
                    if (self.panes.focusedLeaf()) |leaf| self.ensureCaretVisible(doc, leaf);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                }
            }
        }
        self.reportLspFailure();
    }

    fn reportLspFailure(self: *App) void {
        const message = self.lsp.failureMessage();
        if (self.lsp.takeFailure()) |server| {
            self.showToast(platform.c.SWEEP_NOTICE_WARNING, server.label(), if (message.len != 0) message else "Check the language server installation and PATH.");
        }
    }

    fn acceptCompletion(self: *App, doc: *Document) void {
        if (!self.lsp.visible(doc)) return;
        const item = self.lsp.items.items[self.lsp.selected];
        if (item.primary >= item.edits.len) {
            self.dismissCompletion();
            return;
        }
        const pe = item.edits[item.primary];
        const line_idx = doc.table.offsetToLineCol(pe.start).line;
        const lr = doc.table.lineRange(line_idx);
        var indent_end = lr.start;
        while (indent_end < lr.end) {
            const b = doc.table.byteAt(indent_end) orelse break;
            if (b != ' ' and b != '\t') break;
            indent_end += 1;
        }
        var indent_buf: [256]u8 = undefined;
        const indent_len = @min(indent_end - lr.start, indent_buf.len);
        _ = doc.table.copyRange(lr.start, lr.start + indent_len, indent_buf[0..indent_len]);
        const followed_paren = doc.table.byteAt(pe.end) == '(';
        const is_callable = item.kind == 2 or item.kind == 3 or item.kind == 4;

        const exp = snippet_mod.expand(self.gpa, pe.text, .{
            .is_snippet = item.insert_format == 2,
            .line_ending = doc.table.line_ending.bytes(),
            .base_indent = indent_buf[0..indent_len],
            .tab_size = doc.tab_size,
            .insert_spaces = doc.insert_spaces,
            .followed_by_open_paren = followed_paren,
            .is_callable = is_callable,
        }) catch {
            self.dismissCompletion();
            return;
        };
        defer self.gpa.free(exp.text);

        var edits_buf: [64]lsp_mod.Edit = undefined;
        const n = @min(item.edits.len, edits_buf.len);
        @memcpy(edits_buf[0..n], item.edits[0..n]);
        edits_buf[item.primary].text = exp.text;

        doc.applyTextEditsWithSelection(
            self.gpa,
            edits_buf[0..n],
            item.primary,
            .{ .anchor = exp.anchor, .head = exp.head },
            platform.tickMs(),
        ) catch {
            self.dismissCompletion();
            self.showToast(platform.c.SWEEP_NOTICE_WARNING, "Completion unavailable", "Could not apply the selected edit.");
            return;
        };
        const inside_parens = exp.inside_call_parens;
        self.dismissCompletion();
        self.markDocChanged(doc);
        if (inside_parens) {
            self.lsp.requestSignatureHelp(self.gpa, doc, self.tree.root_path, "(", false);
        }
        self.updateWindowTitle();
        if (self.panes.focusedLeaf()) |pane| self.ensureCaretVisible(doc, pane);
        self.resetCursorBlink();
        platform.c.sweep_window_invalidate();
    }

    fn moveCompletionSelection(self: *App, rows: usize, down: bool) void {
        const last = self.lsp.items.items.len - 1;
        if (down) {
            self.lsp.selected = if (self.lsp.selected >= last) 0 else self.lsp.selected + 1;
        } else {
            self.lsp.selected = if (self.lsp.selected == 0) last else self.lsp.selected - 1;
        }
        self.completion_first = if (self.lsp.selected < self.completion_first)
            self.lsp.selected
        else
            @max(self.completion_first, self.lsp.selected + 1 -| rows);
        self.completion_hover = null;
        self.lsp.resolveSelected(self.gpa);
        if (platform.c.sweep_animations_enabled()) platform.c.sweep_window_request_animation_frame();
    }

    fn pageCompletionSelection(self: *App, rows: usize, down: bool) void {
        const last = self.lsp.items.items.len - 1;
        self.lsp.selected = if (down) @min(self.lsp.selected + rows, last) else self.lsp.selected -| rows;
        self.completion_first = if (self.lsp.selected < self.completion_first)
            self.lsp.selected
        else
            @max(self.completion_first, self.lsp.selected + 1 -| rows);
        self.completion_hover = null;
        self.lsp.resolveSelected(self.gpa);
        if (platform.c.sweep_animations_enabled()) platform.c.sweep_window_request_animation_frame();
    }

    fn renderTitlebar(self: *App, cp: theme.ChromePalette, m: settings_mod.UiMetrics) void {
        const has_backdrop = platform.c.sweep_window_has_backdrop();
        const win_active = platform.c.sweep_window_is_active();
        if (!has_backdrop) {
            platform.drawRect(0, 0, self.client_w, m.titlebar_height, cp.titlebar_bg, 255);
            platform.drawLine(0, m.titlebar_height - 0.5, self.client_w, m.titlebar_height - 0.5, 1.0, false, cp.border, 130);
        }

        self.updateTabLayout();
        self.tab_bar.render(self.docs.items, cp, has_backdrop, win_active);
        platform.c.sweep_window_set_caption_drag_region(self.tab_bar.captionStart(), 138.0, m.titlebar_height);
    }

    fn renderSidebarInlineBox(
        self: *const App,
        slide_x: f32,
        full_w: f32,
        ry: f32,
        depth: u16,
        is_dir: bool,
        cp: theme.ChromePalette,
        sp: theme.SyntaxPalette,
    ) void {
        const row_h: f32 = 24;
        const indent = 12.0 + @as(f32, @floatFromInt(depth)) * 14.0;
        if (is_dir) {
            const cx = slide_x + indent + 4;
            const cy = ry + row_h * 0.5;
            platform.drawLine(cx - 1.5, cy - 3, cx + 2, cy, 1.2, true, cp.text_muted, 220);
            platform.drawLine(cx + 2, cy, cx - 1.5, cy + 3, 1.2, true, cp.text_muted, 220);
        }

        const box_x = slide_x + indent + 11.0;
        const box_y = ry + 1.0;
        const box_w = @max(full_w - indent - 18.0, 48.0);
        const box_h: f32 = 22.0;

        platform.drawRoundedRect(box_x, box_y, box_w, box_h, 4, 0, cp.pane_bg, 255);
        platform.drawRoundedRect(box_x, box_y, box_w, box_h, 4, 1.0, cp.text_muted, 195);

        platform.pushClip(box_x + 3.0, box_y + 1.0, @max(box_w - 6.0, 10.0), box_h - 2.0);
        defer platform.popClip();

        const txt = self.sidebar_inline_buf.items;
        const inner_x = box_x + 5.0;
        const inner_w = @max(box_w - 10.0, 8.0);
        const text_y = box_y + 2.5;

        const c_idx = @min(self.sidebar_inline_cursor, txt.len);
        const a_idx = @min(self.sidebar_inline_anchor, txt.len);
        const caret_w = if (c_idx > 0) platform.c.sweep_measure_text_ui(txt.ptr, c_idx, 0) else 0.0;
        const scroll_x: f32 = if (caret_w > inner_w - 3.0) caret_w - (inner_w - 3.0) else 0.0;

        if (txt.len > 0) {
            if (a_idx != c_idx) {
                const s_idx = @min(a_idx, c_idx);
                const e_idx = @max(a_idx, c_idx);
                const sx = if (s_idx > 0) platform.c.sweep_measure_text_ui(txt.ptr, s_idx, 0) else 0.0;
                const ex = if (e_idx > 0) platform.c.sweep_measure_text_ui(txt.ptr, e_idx, 0) else 0.0;
                if (ex > sx) {
                    platform.drawRoundedRect(inner_x + sx - scroll_x, box_y + 3.0, ex - sx, box_h - 6.0, 2.5, 0, sp.selection_bg, 255);
                }
            }
            platform.drawTextUi(inner_x - scroll_x, text_y, @max(inner_w + scroll_x + 32.0, 200.0), box_h - 4.0, txt, 0, cp.text_primary, 255);
        } else {
            const ph = if (self.sidebar_inline_kind == .new_folder) "folder name" else "file.ext";
            platform.drawTextUi(inner_x, text_y, inner_w, box_h - 4.0, ph, 0, cp.text_muted, 150);
        }

        if (self.cursor_visible) {
            const cx = std.math.clamp(inner_x + caret_w - scroll_x, inner_x, box_x + box_w - 4.0);
            platform.drawRect(cx, box_y + 4.0, 1.5, box_h - 8.0, cp.text_primary, 240);
        }
    }

    fn sidebarHeaderActionX(width: f32, action: u8) f32 {
        return width - 96.0 + 22.0 * @as(f32, @floatFromInt(action));
    }

    fn renderSidebar(self: *App, cp: theme.ChromePalette, sp: theme.SyntaxPalette, m: settings_mod.UiMetrics) void {
        const sr = self.sidebarRect();
        if (sr.width <= 0.5) return;
        const full_w = @max(m.sidebar_width, 140.0);
        const slide_x = sr.width - full_w;

        const has_backdrop = platform.c.sweep_window_has_backdrop();
        if (has_backdrop) {
            // Subtle translucent tint over Windows 11 Mica Alt keeps sidebar hierarchy clear.
            const tint_a: u8 = if (cp.is_dark) 42 else 56;
            platform.drawRect(sr.x, sr.y, sr.width, sr.height, cp.sidebar_bg, tint_a);
        } else {
            platform.drawRect(sr.x, sr.y, sr.width, sr.height, cp.sidebar_bg, 255);
            platform.drawLine(sr.x + sr.width - 0.5, sr.y, sr.x + sr.width - 0.5, sr.y + sr.height, 1.0, false, cp.border, 150);
        }

        platform.pushClip(sr.x, sr.y, sr.width - 1, sr.height);
        defer platform.popClip();

        if (self.tree.root_path == null) {
            const btn_x = slide_x + 14.0;
            const btn_y = sr.y + 16.0;
            const btn_w = full_w - 28.0;
            const bg = if (self.hovered_sidebar_action == .open_folder) cp.active_tab_bg else cp.inactive_tab_hover_bg;
            platform.drawRoundedRect(btn_x, btn_y, btn_w, 28, 6, 0, bg, 220);
            platform.drawRoundedRect(btn_x, btn_y, btn_w, 28, 6, 1.0, cp.border, 160);
            platform.drawTextUi(btn_x + 12, btn_y + 5, btn_w - 24, 18, "Open Folder...", 1, cp.text_primary, 240);
            return;
        }

        const root_label = baseName(self.tree.root_path.?);
        platform.drawTextUi(slide_x + 12, sr.y + 8, full_w - 110, 18, root_label, 1, cp.text_muted, 235);

        const act_y = sr.y + 6.0;
        for (sidebar_header_actions, 0..) |kind, i| {
            const x = sidebarHeaderActionX(sr.width, @intCast(i));
            if (self.hovered_sidebar_action == kind) {
                const pressed = if (self.pressed_sidebar_btn) |hit| hit.kind == kind else false;
                platform.drawRoundedRect(x, act_y, 20, 20, 4, 0, cp.inactive_tab_hover_bg, if (pressed) 255 else 235);
            }
            const ic = if (self.hovered_sidebar_action == kind) cp.text_primary else cp.text_muted;
            const cx = x + 10.0;
            const cy = act_y + 10.0;
            if (kind == .header_new_file) {
                platform.drawLine(cx - 4, cy, cx + 4, cy, 1.2, true, ic, 230);
                platform.drawLine(cx, cy - 4, cx, cy + 4, 1.2, true, ic, 230);
            } else if (kind == .header_new_folder) {
                platform.drawRoundedRect(cx - 5.5, cy - 3.5, 11, 8, 1.5, 1.1, ic, 225);
                platform.drawLine(cx - 5.0, cy - 5.0, cx - 1.0, cy - 5.0, 1.2, true, ic, 225);
            } else if (kind == .header_refresh) {
                const points = [_][2]f32{ .{ 4.5, 0.5 }, .{ 3.2, 3.6 }, .{ 0, 4.8 }, .{ -3.4, 3.4 }, .{ -4.8, 0 }, .{ -3.4, -3.4 }, .{ 0, -4.8 }, .{ 3.4, -3.4 }, .{ 4.5, -1.7 } };
                for (points[0 .. points.len - 1], points[1..]) |a, b| {
                    platform.drawLine(cx + a[0], cy + a[1], cx + b[0], cy + b[1], 1.2, true, ic, 230);
                }
                platform.drawLine(cx + 4.5, cy - 1.7, cx + 4.5, cy - 5.2, 1.2, true, ic, 230);
                platform.drawLine(cx + 4.5, cy - 1.7, cx + 1.0, cy - 1.7, 1.2, true, ic, 230);
            } else {
                platform.drawLine(cx - 3, cy - 3, cx + 3, cy + 3, 1.2, true, ic, 230);
                platform.drawLine(cx - 3, cy + 3, cx + 3, cy - 3, 1.2, true, ic, 230);
            }
        }

        if (self.workspace_index_initial and self.sidebar_inline_kind == .none) {
            platform.drawTextUi(slide_x + 12, sr.y + 39, full_w - 24, 18, "Indexing files…", 0, cp.text_muted, 235);
            return;
        }

        const active_doc = self.activeEditorDoc();
        const active_path = if (active_doc) |d| d.path else null;

        const row_h: f32 = 24;
        const top_y = sr.y + 34;
        const now_ms = platform.timeMs();
        const inserting = (self.sidebar_inline_kind == .new_file or self.sidebar_inline_kind == .new_folder);

        if (inserting) {
            const ins_ry = top_y + @as(f32, @floatFromInt(self.sidebar_inline_insert_vis_idx)) * row_h - self.sidebar_scroll;
            if (ins_ry + row_h >= sr.y + 28 and ins_ry <= sr.y + sr.height) {
                self.renderSidebarInlineBox(slide_x, full_w, ins_ry, self.sidebar_inline_depth, self.sidebar_inline_kind == .new_folder, cp, sp);
            }
        }

        const first_row: usize = @intFromFloat(@max(0, @floor(self.sidebar_scroll / row_h) - 1));
        const first_vis = @min(self.tree.visible_indices.items.len, if (inserting and first_row > self.sidebar_inline_insert_vis_idx) first_row - 1 else first_row);
        for (self.tree.visible_indices.items[first_vis..], first_vis..) |node_idx, vis_i| {
            const shift_row: usize = if (inserting and vis_i >= self.sidebar_inline_insert_vis_idx) vis_i + 1 else vis_i;
            const ry = top_y + @as(f32, @floatFromInt(shift_row)) * row_h - self.sidebar_scroll;
            if (ry + row_h < sr.y + 28) continue;
            if (ry > sr.y + sr.height) break;

            const node = self.tree.nodes.items[node_idx];
            if (self.sidebar_inline_kind == .rename and self.sidebar_inline_target_node == node_idx) {
                self.renderSidebarInlineBox(slide_x, full_w, ry, node.depth, node.is_dir, cp, sp);
                continue;
            }

            const is_active_doc = if (active_path) |ap| std.ascii.eqlIgnoreCase(ap, node.full_path) else false;
            const is_selected = is_active_doc or (self.selected_sidebar_node == node_idx);
            const is_row_hover = self.hovered_sidebar_row == vis_i;

            if (is_selected) {
                if (has_backdrop) {
                    const sel_veil: u32 = if (cp.is_dark) 0xFFFFFF else 0x000000;
                    platform.drawRoundedRect(slide_x + 6, ry + 1, full_w - 12, row_h - 2, 5, 0, sel_veil, if (cp.is_dark) 22 else 16);
                } else {
                    platform.drawRoundedRect(slide_x + 6, ry + 1, full_w - 12, row_h - 2, 5, 0, cp.active_tab_bg, 255);
                }
            } else if (is_row_hover) {
                const ha: u8 = @intFromFloat(@round((if (has_backdrop) @as(f32, if (cp.is_dark) 16.0 else 11.0) else 205.0) * self.sidebar_hover_alpha));
                if (ha > 2) {
                    const hover_col = if (has_backdrop) (if (cp.is_dark) @as(u32, 0xFFFFFF) else 0x000000) else cp.inactive_tab_hover_bg;
                    platform.drawRoundedRect(slide_x + 6, ry + 1, full_w - 12, row_h - 2, 5, 0, hover_col, ha);
                }
            }

            const indent = 12.0 + @as(f32, @floatFromInt(node.depth)) * 14.0;
            if (node.is_dir) {
                const cx = slide_x + indent + 4;
                const cy = ry + row_h * 0.5;
                var open_t: f32 = if (node.expanded) 1.0 else 0.0;
                if (self.last_toggled_dir_idx == node_idx and platform.c.sweep_animations_enabled()) {
                    const el: f32 = @floatCast(@max(0.0, (now_ms - self.dir_expand_start_ms) / 140.0));
                    if (el < 1.0) {
                        const e = motion.easeOut(el);
                        open_t = if (node.expanded) e else (1.0 - e);
                    }
                }
                const ax = cx - 1.5 - 1.5 * open_t;
                const ay = cy - 3.0 + 1.5 * open_t;
                const bx = cx + 2.0 - 2.0 * open_t;
                const by = cy + 2.0 * open_t;
                const ccx = cx - 1.5 + 4.5 * open_t;
                const ccy = cy + 3.0 - 4.5 * open_t;
                platform.drawLine(ax, ay, bx, by, 1.2, true, cp.text_muted, 220);
                platform.drawLine(bx, by, ccx, ccy, 1.2, true, cp.text_muted, 220);
            }

            const action_reserve: f32 = if (is_row_hover) (if (node.is_dir) 66.0 else 46.0) else 22.0;
            const label_col = if (is_selected) cp.text_primary else if (node.is_dir) cp.text_primary else cp.text_muted;
            platform.drawTextUi(slide_x + indent + 14, ry + 3, @max(full_w - indent - action_reserve, 20.0), row_h - 4, node.name, if (node.is_dir) 1 else 0, label_col, 255);

            // Inline hover action icons on row right edge
            if (is_row_hover) {
                const rx_del = slide_x + full_w - 26.0;
                const rx_ren = rx_del - 20.0;
                const rx_new = rx_ren - 20.0;
                const ay = ry + 3.0;

                if (node.is_dir) {
                    if (self.hovered_sidebar_action == .row_new_file) {
                        platform.drawRoundedRect(rx_new, ay, 18, 18, 4, 0, cp.active_tab_bg, 235);
                    }
                    const ic3 = if (self.hovered_sidebar_action == .row_new_file) cp.text_primary else cp.text_muted;
                    platform.drawLine(rx_new + 5, ay + 9, rx_new + 13, ay + 9, 1.1, true, ic3, 225);
                    platform.drawLine(rx_new + 9, ay + 5, rx_new + 9, ay + 13, 1.1, true, ic3, 225);
                }

                if (self.hovered_sidebar_action == .row_rename) {
                    platform.drawRoundedRect(rx_ren, ay, 18, 18, 4, 0, cp.active_tab_bg, 235);
                }
                const ic4 = if (self.hovered_sidebar_action == .row_rename) cp.text_primary else cp.text_muted;
                platform.drawLine(rx_ren + 5, ay + 13, rx_ren + 12.5, ay + 5.5, 1.2, true, ic4, 225);
                platform.drawLine(rx_ren + 5, ay + 13, rx_ren + 8, ay + 13, 1.1, true, ic4, 200);

                if (self.hovered_sidebar_action == .row_delete) {
                    platform.drawRoundedRect(rx_del, ay, 18, 18, 4, 0, cp.active_tab_bg, 235);
                }
                const ic5 = if (self.hovered_sidebar_action == .row_delete) cp.text_primary else cp.text_muted;
                platform.drawLine(rx_del + 5.5, ay + 5.5, rx_del + 12.5, ay + 12.5, 1.1, true, ic5, 225);
                platform.drawLine(rx_del + 12.5, ay + 5.5, rx_del + 5.5, ay + 12.5, 1.1, true, ic5, 225);
            }
        }

        // Native-feel overlay scrollbar for sidebar
        const sb_hover = self.scrollbars.hoverFor(.sidebar_v);
        const sb_m = self.sidebarScrollMetrics(sb_hover);
        scrollbar_mod.render(sb_m, .vertical, cp, sb_hover, self.scrollbars.isDragging(.sidebar_v), self.scrollbars.activity_t);
    }

    fn renderEditorPane(
        self: *App,
        pane: *const PaneSlot,
        focused: bool,
        multi: bool,
        cp: theme.ChromePalette,
        sp: theme.SyntaxPalette,
        m: settings_mod.UiMetrics,
    ) void {
        const b = pane.bounds;
        const pane_rad: f32 = if (m.pane_gap > 1) 6 else 0;
        platform.drawRoundedRect(b.x, b.y, b.width, b.height, pane_rad, 0, cp.pane_bg, 255);

        const doc = (if (pane.active_doc_id) |id| self.findDoc(id) else null) orelse self.activeEditorDoc() orelse return;
        const header_h: f32 = if (multi) m.pane_header_height else 0;
        if (multi) {
            if (pane_rad > 0) {
                platform.pushClip(b.x, b.y, b.width, header_h);
                platform.drawRoundedRect(b.x, b.y, b.width, header_h + pane_rad, pane_rad, 0, cp.pane_header_bg, 255);
                platform.popClip();
            } else {
                platform.drawRect(b.x, b.y, b.width, header_h, cp.pane_header_bg, 255);
            }
            platform.drawTextUi(b.x + 12, b.y + (header_h - 17) * 0.5, b.width - 40, 18, doc.display_name, if (focused) 1 else 0, if (focused) cp.text_primary else cp.text_muted, 240);
            platform.drawLine(b.x, b.y + header_h - 0.5, b.x + b.width, b.y + header_h - 0.5, 1.0, false, cp.border, 120);
        }

        const content_y = b.y + header_h;
        const content_h = @max(b.height - header_h, 0);
        if (content_h <= 2) return;

        platform.pushClip(b.x, content_y, b.width, content_h);
        defer platform.popClip();

        const total_lines = doc.table.lineCount();
        const gutter_w = self.gutterWidth(doc);
        const code_x = b.x + gutter_w + m.code_padding_left;

        const first_vis_line: usize = @intFromFloat(@max(0.0, @floor(doc.scroll_y / self.ed_cell_h)));
        const vis_rows: usize = @intFromFloat(@ceil(content_h / self.ed_cell_h) + 2);
        const last_vis_line = @min(total_lines, first_vis_line + vis_rows);

        const prim_lc = doc.table.offsetToLineCol(doc.cursors.primarySelection().head);

        const highlight = self.settings.syntax_highlighting and doc.language != .plain and !doc.usesLargeFileMode();
        const tracks_state = highlight and doc.language.tracksLineState();
        if (tracks_state) doc.ensureSyntaxStateBefore(self.gpa, first_vis_line) catch {};

        var num_buf: [16]u8 = undefined;
        var max_vis_cols: usize = 0;
        const diags = self.lsp.diagnosticsFor(doc);
        const search_matches = doc.search.matches.items;

        for (first_vis_line..last_vis_line) |line_idx| {
            const ly = content_y + 4.0 + @as(f32, @floatFromInt(line_idx)) * self.ed_cell_h - doc.scroll_y;
            const range = doc.table.lineRange(line_idx);
            const line_len = range.end - range.start;
            const draw_end = range.start + @min(line_len, 4096);
            // Read at most one extra byte to see if the display limit splits a UTF-8 sequence.
            const read_end = draw_end + @intFromBool(draw_end < range.end);
            const bytes = doc.table.contiguousSlice(range.start, read_end) orelse blk: {
                self.line_buf.resize(self.gpa, read_end - range.start) catch continue;
                _ = doc.table.copyRange(range.start, read_end, self.line_buf.items);
                break :blk self.line_buf.items;
            };
            var draw_len = draw_end - range.start;
            if (read_end != draw_end) {
                while (draw_len > 0 and bytes[draw_len] & 0xC0 == 0x80) draw_len -= 1;
            }
            const line_slice = bytes[0..draw_len];

            // Active line highlight
            if (self.settings.highlight_active_line and line_idx == prim_lc.line) {
                platform.drawRect(b.x, ly, b.width, self.ed_cell_h, sp.active_line_bg, 255);
            }

            // Line number
            if (self.settings.show_line_numbers) {
                const num_str = std.fmt.bufPrint(&num_buf, "{d}", .{line_idx + 1}) catch "";
                const num_x = b.x + gutter_w - m.gutter_padding * 0.5 - @as(f32, @floatFromInt(num_str.len)) * self.ed_cell_w;
                const num_col = if (line_idx == prim_lc.line) sp.gutter_active_fg else sp.gutter_fg;
                platform.drawTextCode(num_x, ly, gutter_w, self.ed_cell_h, num_str, 0, num_col, 255, false);
            }

            // Seek per visible row so a clipped line with many matches cannot stall paint.
            const first_match = doc.search.firstMatchEndingAfter(range.start);
            for (search_matches[first_match..], first_match..) |m_range, m_idx| {
                if (m_range.start >= range.start + line_slice.len) break;
                const hs_b = @min(@max(m_range.start, range.start) - range.start, line_slice.len);
                const he_b = @min(@min(m_range.end, range.end) - range.start, line_slice.len);
                const hs = visual_col.visualColAtByte(line_slice, hs_b, doc.tab_size);
                const he = visual_col.visualColAtByte(line_slice, he_b, doc.tab_size);
                if (he > hs) {
                    const hx = code_x + @as(f32, @floatFromInt(hs)) * self.ed_cell_w - doc.scroll_x;
                    const hw = @as(f32, @floatFromInt(he - hs)) * self.ed_cell_w;
                    const is_cur = doc.search.active_match == m_idx;
                    platform.drawRoundedRect(hx, ly, hw, self.ed_cell_h, 3, 0, if (is_cur) sp.search_active_bg else sp.search_match_bg, 230);
                }
            }

            // Selection highlights on this line
            for (doc.cursors.items.items) |sel| {
                if (sel.isEmpty()) continue;
                const s = sel.start();
                const e = sel.end();
                if (e <= range.start or s > range.end_with_eol) continue;
                const b_s = if (s <= range.start) 0 else @min(s - range.start, line_slice.len);
                const b_e = if (e >= range.end) line_slice.len else @min(e - range.start, line_slice.len);
                const vis_s = visual_col.visualColAtByte(line_slice, b_s, doc.tab_size);
                const vis_e = visual_col.visualColAtByte(line_slice, b_e, doc.tab_size) + @intFromBool(e > range.end);
                if (vis_e > vis_s) {
                    const sx = code_x + @as(f32, @floatFromInt(vis_s)) * self.ed_cell_w - doc.scroll_x;
                    const sw = @as(f32, @floatFromInt(vis_e - vis_s)) * self.ed_cell_w;
                    platform.drawRect(sx, ly, sw, self.ed_cell_h, sp.selection_bg, 255);
                }
            }

            // Diagnostics squiggles & gutter dot on this line
            intellisense_ui.drawLineDiagnostics(
                diags,
                range.start,
                range.end,
                line_slice,
                doc.tab_size,
                b.x,
                code_x,
                doc.scroll_x,
                ly,
                self.ed_cell_w,
                self.ed_cell_h,
                b.x + b.width,
                cp,
            );

            if (line_slice.len != 0 or (tracks_state and doc.syntax_cache.dirty_from == line_idx)) {
                const plain_run = [1]syntax.Token{.{ .start = 0, .len = @intCast(line_slice.len), .kind = .plain }};
                var runs: []const syntax.Token = &plain_run;
                if (highlight and (!tracks_state or doc.syntax_cache.dirty_from >= line_idx)) {
                    const st_before = if (tracks_state) doc.syntax_cache.stateBeforeLine(line_idx) else .normal;
                    if (syntax.tokenizeLine(self.gpa, doc.language, line_slice, st_before, &self.tokens_buf)) |st_after| {
                        runs = self.tokens_buf.items;
                        if (tracks_state and doc.syntax_cache.dirty_from == line_idx and draw_len == line_len) {
                            doc.syntax_cache.recordEndState(self.gpa, line_idx, st_after) catch {};
                        }
                    } else |_| {}
                    // A clipped or failed token pass cannot establish the next line's state.
                    if (tracks_state and doc.syntax_cache.dirty_from == line_idx) {
                        doc.ensureSyntaxStateBefore(self.gpa, line_idx + 1) catch {};
                    }
                }

                var col_cursor: usize = 0;
                for (runs) |tok| {
                    const tok_slice = line_slice[tok.start .. tok.start + tok.len];
                    const tok_vis_w = visual_col.visualSpanWidth(tok_slice, col_cursor, doc.tab_size);
                    const tx = code_x + @as(f32, @floatFromInt(col_cursor)) * self.ed_cell_w - doc.scroll_x;
                    const tw = @as(f32, @floatFromInt(tok_vis_w)) * self.ed_cell_w + 8.0;
                    if (tx + tw >= code_x and tx < b.x + b.width) {
                        var has_ink = false;
                        for (tok_slice) |ch| {
                            if (ch != ' ' and ch != '\t') {
                                has_ink = true;
                                break;
                            }
                        }
                        if (has_ink) {
                            const draw_slice = visual_col.expandTabs(self.gpa, tok_slice, col_cursor, doc.tab_size, &self.tab_expand_buf) catch tok_slice;
                            const t_col = sp.colorForToken(tok.kind);
                            platform.drawTextCode(tx, ly, tw, self.ed_cell_h, draw_slice, 0, t_col, 255, false);
                        }
                    }
                    col_cursor += tok_vis_w;
                }
                max_vis_cols = @max(max_vis_cols, col_cursor);
            }

            // Draw carets from the same visible line data as the text, with no input lag.
            if (focused and self.cursor_visible) {
                for (doc.cursors.items.items) |sel| {
                    if (sel.head >= range.start and (sel.head <= range.end or sel.head < range.end_with_eol)) {
                        const col_bytes = @min(sel.head - range.start, line_slice.len);
                        const visual_c = visual_col.visualColAtByte(line_slice, col_bytes, doc.tab_size);
                        const cx = code_x + @as(f32, @floatFromInt(visual_c)) * self.ed_cell_w - doc.scroll_x;
                        platform.drawRoundedRect(cx, ly + 1, 2.0, self.ed_cell_h - 2, 1.0, 0, sp.cursor, 255);
                    }
                }
            }
        }

        const vis_w = @as(f32, @floatFromInt(max_vis_cols)) * self.ed_cell_w;
        if (first_vis_line == 0 and last_vis_line == total_lines) {
            doc.max_line_w = vis_w;
        } else if (vis_w > doc.max_line_w) {
            doc.max_line_w = vis_w;
        }

        // Native-feel vertical & horizontal overlay scrollbars
        const v_t = scrollbar_mod.Target{ .editor_v = pane.id };
        const h_t = scrollbar_mod.Target{ .editor_h = pane.id };
        const v_hover = self.scrollbars.hoverFor(v_t);
        const h_hover = self.scrollbars.hoverFor(h_t);
        const vm = self.editorVMetrics(pane, doc, v_hover);
        const hm = self.editorHMetrics(pane, doc, h_hover);
        scrollbar_mod.render(vm, .vertical, cp, v_hover, self.scrollbars.isDragging(v_t), self.scrollbars.activity_t);
        scrollbar_mod.render(hm, .horizontal, cp, h_hover, self.scrollbars.isDragging(h_t), self.scrollbars.activity_t);
    }

    fn renderTerminalPane(
        self: *App,
        pane: *const PaneSlot,
        focused: bool,
        _: bool,
        cp: theme.ChromePalette,
        m: settings_mod.UiMetrics,
    ) void {
        const tid = pane.terminal_id orelse return;
        const term = self.findTerminal(tid) orelse return;
        const b = pane.bounds;
        const pane_rad: f32 = if (m.pane_gap > 1) 6 else 0;
        platform.drawRoundedRect(b.x, b.y, b.width, b.height, pane_rad, 0, cp.pane_bg, 255);

        const header_h = @min(terminal_header_h, b.height);
        platform.pushClip(b.x, b.y, b.width, header_h);
        platform.drawRoundedRect(b.x, b.y, b.width, header_h + pane_rad, pane_rad, 0, cp.pane_header_bg, 255);
        const label_w = b.width - 74;
        if (label_w > 0) {
            platform.drawTextUi(b.x + terminal_pad_x, b.y + (header_h - 18) * 0.5, label_w, 18, term.profile.label(), 4, if (focused) cp.text_primary else cp.text_muted, 255);
        }
        inline for (.{ TerminalButton.profiles, TerminalButton.kill, TerminalButton.close }) |button| {
            if (button.bounds(b)) |r| self.drawTerminalButton(pane.id, button, r, cp);
        }
        platform.popClip();
        platform.drawLine(b.x, b.y + header_h - 0.5, b.x + b.width, b.y + header_h - 0.5, 1.0, false, cp.border, 120);

        if (term.starting) {
            const width = b.width - terminal_pad_x * 2;
            if (width > 0 and b.height >= header_h + 18) {
                platform.drawTextUi(b.x + terminal_pad_x, b.y + header_h + terminal_pad_y, width, 16, "Starting shell...", 4, cp.text_muted, 255);
            }
            return;
        }

        term.updateSnapshot(self.gpa) catch return;

        const gx = b.x + terminal_pad_x;
        const gy = b.y + header_h + terminal_pad_y;
        platform.pushClip(b.x, b.y + header_h, b.width, @max(b.height - header_h, 0));
        defer platform.popClip();

        const cols: usize = term.grid.cols;
        if (term.cells.items.len >= cols * term.grid.rows) {
            for (0..term.grid.rows) |r| {
                const ry = gy + @as(f32, @floatFromInt(r)) * self.term_cell_h;
                const row_cells = term.cells.items[r * cols .. (r + 1) * cols];

                // Merge contiguous non-default cell backgrounds on each row.
                var bg_c: usize = 0;
                while (bg_c < row_cells.len) {
                    const bg_col = row_cells[bg_c].bg;
                    if (bg_col == term.default_bg) {
                        bg_c += 1;
                        continue;
                    }
                    var bg_end = bg_c + 1;
                    while (bg_end < row_cells.len and row_cells[bg_end].bg == bg_col) : (bg_end += 1) {}
                    const bx = gx + @as(f32, @floatFromInt(bg_c)) * self.term_cell_w;
                    const bw = @as(f32, @floatFromInt(bg_end - bg_c)) * self.term_cell_w;
                    platform.drawRect(bx, ry, bw, self.term_cell_h, bg_col, 255);
                    bg_c = bg_end;
                }

                // Batch contiguous same-style ASCII runs while preserving exact grid placement for wide/Unicode cells.
                var c_idx: usize = 0;
                while (c_idx < row_cells.len) {
                    const cell = &row_cells[c_idx];
                    if (cell.wide == 2 or cell.text_len == 0) {
                        c_idx += 1;
                        continue;
                    }
                    const cx = gx + @as(f32, @floatFromInt(c_idx)) * self.term_cell_w;
                    const style_flags: u32 = (@as(u32, @intFromBool(cell.bold))) | (@as(u32, @intFromBool(cell.italic)) << 1);
                    const cell_txt = term.cellText(cell);
                    if (cell.wide == 1 or cell_txt.len != 1 or cell_txt[0] >= 0x80) {
                        const w_cells: f32 = if (cell.wide == 1) 2.0 else 1.0;
                        platform.drawTextCode(cx, ry, self.term_cell_w * w_cells + 4.0, self.term_cell_h, cell_txt, style_flags, cell.fg, 255, true);
                        if (cell.underline or cell.hyperlink) {
                            platform.drawLine(cx, ry + self.term_cell_h - 2, cx + self.term_cell_w * w_cells, ry + self.term_cell_h - 2, 1.0, false, cell.fg, 220);
                        }
                        c_idx += 1;
                        continue;
                    }

                    self.line_buf.clearRetainingCapacity();
                    var run_end = c_idx;
                    while (run_end < row_cells.len) {
                        const rc = &row_cells[run_end];
                        if (rc.wide != 0 or rc.fg != cell.fg or rc.bold != cell.bold or rc.italic != cell.italic or
                            rc.underline != cell.underline or rc.hyperlink != cell.hyperlink) break;
                        if (rc.text_len == 0) {
                            if (run_end + 1 < row_cells.len) {
                                const nxt = &row_cells[run_end + 1];
                                const nxt_txt = if (nxt.text_len > 0) term.cellText(nxt) else "";
                                if (nxt.wide == 0 and nxt_txt.len == 1 and nxt_txt[0] < 0x80 and
                                    nxt.hyperlink == cell.hyperlink and
                                    nxt.fg == cell.fg and nxt.bold == cell.bold and nxt.italic == cell.italic and nxt.underline == cell.underline)
                                {
                                    self.line_buf.append(self.gpa, ' ') catch break;
                                    run_end += 1;
                                    continue;
                                }
                            }
                            break;
                        }
                        const rt = term.cellText(rc);
                        if (rt.len != 1 or rt[0] >= 0x80) break;
                        self.line_buf.append(self.gpa, rt[0]) catch break;
                        run_end += 1;
                    }
                    const run_cols = run_end - c_idx;
                    if (self.line_buf.items.len > 0) {
                        const run_w = self.term_cell_w * @as(f32, @floatFromInt(run_cols));
                        platform.drawTextCode(cx, ry, run_w + 6.0, self.term_cell_h, self.line_buf.items, style_flags, cell.fg, 255, true);
                        if (cell.underline or cell.hyperlink) {
                            platform.drawLine(cx, ry + self.term_cell_h - 2, cx + run_w, ry + self.term_cell_h - 2, 1.0, false, cell.fg, 220);
                        }
                    }
                    c_idx = @max(run_end, c_idx + 1);
                }
            }
        }
        if (self.terminal_link_hover) |hit| {
            if (hit.pane_id == pane.id and hit.terminal_id == tid and hit.viewport_revision == term.viewport_revision) {
                const range = hit.link.cells;
                for (range.start / cols..(range.end - 1) / cols + 1) |row| {
                    const first = range.start -| (row * cols);
                    const last = @min(cols, range.end - row * cols);
                    const y = gy + @as(f32, @floatFromInt(row + 1)) * self.term_cell_h - 2;
                    platform.drawLine(gx + @as(f32, @floatFromInt(first)) * self.term_cell_w, y, gx + @as(f32, @floatFromInt(last)) * self.term_cell_w, y, 1, false, cp.accent, 255);
                }
            }
        }

        if (focused and term.cursor.visible and self.cursor_visible) {
            const cx = gx + @as(f32, @floatFromInt(term.cursor.col)) * self.term_cell_w;
            const cy = gy + @as(f32, @floatFromInt(term.cursor.row)) * self.term_cell_h;
            if (term.cursor.style == 1) {
                platform.drawRect(cx, cy, self.term_cell_w, self.term_cell_h, cp.accent, 140);
            } else {
                platform.drawRect(cx, cy + 1, 2.0, self.term_cell_h - 2, cp.accent, 255);
            }
        }
    }

    fn drawTerminalButton(self: *const App, pane_id: u32, button: TerminalButton, r: Rect, cp: theme.ChromePalette) void {
        const hit = TerminalButtonHit{ .pane_id = pane_id, .button = button };
        const hovered = std.meta.eql(self.terminal_hover, @as(?TerminalButtonHit, hit));
        const pressed = std.meta.eql(self.terminal_press, @as(?TerminalButtonHit, hit));
        if (hovered) {
            platform.drawRoundedRect(r.x, r.y, r.width, r.height, 3, 0, cp.text_primary, if (pressed) 43 else 24);
        }
        const cx = r.x + r.width * 0.5;
        const cy = r.y + r.height * 0.5;
        const color = if (hovered) cp.text_primary else cp.text_muted;
        switch (button) {
            .profiles => {
                platform.drawLine(cx - 3, cy - 1.5, cx, cy + 1.5, 1.2, true, color, 255);
                platform.drawLine(cx, cy + 1.5, cx + 3, cy - 1.5, 1.2, true, color, 255);
            },
            .kill => {
                platform.drawLine(cx - 4.0, cy - 2.5, cx + 4.0, cy - 2.5, 1.1, true, color, 255);
                platform.drawRoundedRect(cx - 3.0, cy - 1.5, 6.0, 6.0, 1.2, 1.1, color, 255);
                platform.drawLine(cx - 1.2, cy - 4.0, cx + 1.2, cy - 4.0, 1.1, true, color, 255);
            },
            .close => {
                platform.drawLine(cx - 3, cy - 3, cx + 3, cy + 3, 1.2, true, color, 255);
                platform.drawLine(cx - 3, cy + 3, cx + 3, cy - 3, 1.2, true, color, 255);
            },
        }
    }

    fn dismissTabPath(self: *App) void {
        if (self.tab_bar.dismissPath()) platform.c.sweep_window_invalidate();
    }

    fn renderPointerTooltip(self: *const App, cp: theme.ChromePalette) void {
        if (self.context_menu.is_open or self.active_dialog != .none) return;
        if (self.terminal_link_hover) |hit| {
            const term = self.findTerminal(hit.terminal_id) orelse return;
            if (self.terminal_link_press != null or hit.viewport_revision != term.viewport_revision) return;
            if (self.panes.zoomed_pane_id) |zoomed| {
                if (zoomed != hit.pane_id) return;
            }
            const pane = self.panes.findLeaf(hit.pane_id) orelse return;
            const col = hit.link.cells.start % term.snapshot_cols;
            const row = hit.link.cells.start / term.snapshot_cols;
            self.drawPointerTooltip(.{
                .x = pane.bounds.x + terminal_pad_x + @as(f32, @floatFromInt(col)) * self.term_cell_w,
                .y = pane.bounds.y + terminal_header_h + terminal_pad_y + @as(f32, @floatFromInt(row)) * self.term_cell_h,
                .width = self.term_cell_w,
                .height = self.term_cell_h,
            }, self.terminal_link_uri[0..hit.link.uri_len], "", cp, 1);
        } else if (self.terminal_hover) |hit| {
            if (self.terminal_press != null) return;
            const pane = self.panes.findLeaf(hit.pane_id) orelse return;
            if (pane.kind != .terminal) return;
            const btn = hit.button.bounds(pane.bounds) orelse return;
            const info = hit.button.tooltip();
            self.drawPointerTooltip(btn, info.label, info.shortcut, cp, 1);
        } else if (self.hovered_sidebar_action) |kind| {
            if (self.pressed_sidebar_btn != null) return;
            const label = switch (kind) {
                .header_refresh => "Refresh File Tree",
                .header_close_folder => "Close Folder",
                else => return,
            };
            const sidebar = self.sidebarRect();
            const i = std.mem.indexOfScalar(SidebarActionKind, &sidebar_header_actions, kind).?;
            self.drawPointerTooltip(.{ .x = sidebarHeaderActionX(sidebar.width, @intCast(i)), .y = sidebar.y + 6, .width = 20, .height = 20 }, label, "", cp, 1);
        } else if (platform.c.sweep_window_is_active()) {
            if (self.tab_bar.pathTooltip(self.docs.items)) |tip| {
                self.drawPointerTooltip(.{ .x = tip.x, .y = 0, .width = self.tab_bar.width, .height = self.tab_bar.height }, tip.path, "", cp, tip.opacity);
            }
        }
    }

    fn drawPointerTooltip(self: *const App, btn: Rect, label: []const u8, shortcut: []const u8, cp: theme.ChromePalette, opacity: f32) void {
        if (opacity <= 0) return;
        const sc_w: f32 = if (shortcut.len > 0) platform.measureTextUi(shortcut, 4) + 10.0 else 0.0;
        const gap: f32 = if (sc_w > 0) 8.0 else 0.0;
        const max_label_w = @max(0, @min(520, self.client_w - 24 - sc_w - gap));
        const label_w = @min(max_label_w, platform.measureTextUi(label, 4));
        const w = label_w + gap + sc_w + 16.0;
        const h: f32 = 24.0;
        const m = self.settings.metrics();
        const x = std.math.clamp(btn.x + btn.width * 0.5 - w * 0.5, 4.0, @max(4.0, self.client_w - w - 4.0));
        const above_y = btn.y - h - 5.0;
        const y = if (above_y >= m.titlebar_height + 2.0) above_y else btn.y + btn.height + 5.0;

        const bg = theme.mix(cp.pane_bg, cp.text_primary, 0.05);
        const border = theme.mix(bg, cp.text_primary, 0.18);
        platform.drawRoundedRect(x - 2.0, y - 1.0, w + 4.0, h + 4.0, 7.0, 0, 0x000000, @intFromFloat(38 * opacity));
        const fade: u8 = @intFromFloat(255 * opacity);
        platform.drawRoundedRect(x, y, w, h, 5.0, 0, bg, fade);
        platform.drawRoundedRect(x + 0.5, y + 0.5, w - 1.0, h - 1.0, 4.5, 1.0, border, fade);

        platform.drawTextUi(x + 8.0, y + 4.0, label_w + 2.0, 16.0, label, 4, cp.text_primary, @intFromFloat(245 * opacity));
        if (sc_w > 0) {
            const sx = x + 8.0 + label_w + gap;
            platform.drawRoundedRect(sx, y + 4.0, sc_w, 16.0, 3.5, 0, theme.mix(bg, cp.text_primary, 0.10), 255);
            platform.drawTextUi(sx + 5.0, y + 4.0, sc_w - 8.0, 16.0, shortcut, 4, cp.text_muted, 240);
        }
    }

    fn hitTerminalButton(self: *const App, x: f32, y: f32) ?TerminalButtonHit {
        if (self.terminals.items.len == 0) return null;
        const id = self.panes.hitTestPane(x, y) orelse return null;
        return terminalButtonAt(self.panes.findLeaf(id) orelse return null, x, y);
    }

    fn terminalButtonAt(pane: *const PaneSlot, x: f32, y: f32) ?TerminalButtonHit {
        if (pane.kind != .terminal or y >= pane.bounds.y + terminal_header_h) return null;
        inline for (.{ TerminalButton.profiles, TerminalButton.kill, TerminalButton.close }) |button| {
            if (button.bounds(pane.bounds)) |r| {
                if (r.contains(x, y)) return .{ .pane_id = pane.id, .button = button };
            }
        }
        return null;
    }

    fn setTerminalHover(self: *App, hit: ?TerminalButtonHit) void {
        if (std.meta.eql(self.terminal_hover, hit)) return;
        self.terminal_hover = hit;
        platform.c.sweep_window_invalidate();
    }

    fn clearTerminalLinkHover(self: *App) void {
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

    fn updateTerminalLinkHover(self: *App, pane: ?*const PaneSlot, x: f32, y: f32) ?TerminalLinkHit {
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
        onCancelInput(ctx);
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

    fn rememberCursor(self: *App, doc: *Document) void {
        doc.cursor_undo.remember(self.gpa, doc.table.revision, &doc.cursors) catch {};
    }

    fn revealEditorSelection(self: *App, doc: *Document) void {
        if (self.panes.focusedLeaf()) |leaf| self.ensureCaretVisible(doc, leaf);
        self.resetCursorBlink();
        platform.c.sweep_window_invalidate();
    }

    fn selectFindMatches(self: *App, doc: *Document) void {
        if (doc.search.query.items.len == 0) return;
        const cursors = &doc.cursors;
        const head = cursors.primarySelection().head;
        doc.search.findAll(self.gpa, &doc.table, head) catch return;
        const matches = doc.search.matches.items;
        if (matches.len == 0) return;
        self.rememberCursor(doc);
        cursors.items.ensureTotalCapacity(self.gpa, matches.len) catch return;
        cursors.items.clearRetainingCapacity();
        for (matches) |m| cursors.items.appendAssumeCapacity(.{ .anchor = m.start, .head = m.end });
        cursors.primary = doc.search.active_match orelse 0;
        self.revealEditorSelection(doc);
    }

    fn handleEditorShortcut(self: *App, doc: *Document, vk: u32, ctrl: bool, shift: bool, alt: bool) bool {
        const now = platform.tickMs();
        const revision = doc.table.revision;
        if (self.editor_chord_deadline) |deadline| {
            // The modifier may be released and pressed again between chord strokes.
            if (vk == 0x10 or vk == 0x11 or vk == 0x12) return false;
            self.editor_chord_deadline = null;
            if (now <= deadline) {
                if (ctrl and !alt and !shift) switch (vk) {
                    'C' => doc.setLineComment(self.gpa, now, true) catch {},
                    'U' => doc.setLineComment(self.gpa, now, false) catch {},
                    'X' => doc.trimTrailingWhitespace(self.gpa, now) catch {},
                    'D' => {
                        self.rememberCursor(doc);
                        _ = doc.cursors.skipNextOccurrence(self.gpa, &doc.table) catch false;
                    },
                    'I' => self.executeCommand(.show_hover),
                    else => {},
                };
                if (doc.table.revision != revision) {
                    self.markDocChanged(doc);
                    self.updateWindowTitle();
                }
                self.revealEditorSelection(doc);
                return true;
            }
        }

        if (ctrl and !shift and !alt) {
            switch (vk) {
                'K' => {
                    self.editor_chord_deadline = now + 5000;
                    return true;
                },
                'L' => {
                    self.rememberCursor(doc);
                    doc.cursors.selectLines(self.gpa, &doc.table) catch {};
                },
                'U' => doc.cursor_undo.undo(self.gpa, revision, &doc.cursors) catch {},
                0x71 => {
                    self.rememberCursor(doc);
                    _ = doc.cursors.selectAllWords(self.gpa, &doc.table) catch 0;
                },
                0xDB => doc.outdentLines(self.gpa, now) catch {},
                0xDD => doc.indentLines(self.gpa, now) catch {},
                0x0D => doc.insertLineBelow(self.gpa, now) catch {},
                0x26, 0x28 => {
                    self.scrollEditorShortcut(doc, vk == 0x28, false);
                    return true;
                },
                else => return false,
            }
        } else if (ctrl and shift and !alt) {
            switch (vk) {
                'K' => doc.deleteLines(self.gpa, now) catch {},
                'L' => {
                    self.rememberCursor(doc);
                    _ = doc.selectAllOccurrences(self.gpa) catch 0;
                },
                'Z' => {
                    self.executeCommand(.redo);
                    return true;
                },
                0x0D => doc.insertLineAbove(self.gpa, now) catch {},
                0xDC => {
                    self.rememberCursor(doc);
                    doc.cursors.jumpToBracket(&doc.table);
                },
                else => return false,
            }
        } else if (alt and shift and !ctrl) {
            switch (vk) {
                'A' => doc.toggleBlockComment(self.gpa, now) catch {},
                'F' => {
                    self.executeCommand(.format_document);
                    return true;
                },
                'I' => {
                    self.rememberCursor(doc);
                    doc.cursors.insertCursorsAtLineEnds(self.gpa, &doc.table) catch {};
                },
                0x26, 0x28 => {
                    self.executeCommand(if (vk == 0x26) .copy_line_up else .duplicate_line);
                    return true;
                },
                else => return false,
            }
        } else if (ctrl and alt and !shift and (vk == 0x26 or vk == 0x28)) {
            self.rememberCursor(doc);
            doc.cursors.addCursorVertical(self.gpa, &doc.table, if (vk == 0x26) -1 else 1) catch {};
        } else if (alt and !ctrl and !shift) {
            switch (vk) {
                0x26 => doc.moveLinesUp(self.gpa, now) catch {},
                0x28 => doc.moveLinesDown(self.gpa, now) catch {},
                0x21, 0x22 => {
                    self.scrollEditorShortcut(doc, vk == 0x22, true);
                    return true;
                },
                0x0D => {
                    if (self.active_dialog != .find_replace) return false;
                    platform.c.sweep_dialog_close();
                    self.active_dialog = .none;
                    self.selectFindMatches(doc);
                    return true;
                },
                else => return false,
            }
        } else return false;

        if (doc.table.revision != revision) {
            self.markDocChanged(doc);
            self.updateWindowTitle();
        }
        self.revealEditorSelection(doc);
        return true;
    }

    const ColumnSelection = struct { anchor_line: usize, anchor_col: usize, line: usize, col: usize };

    fn columnSelect(self: *App, doc: *Document, vk: u32) !void {
        const leaf = self.panes.focusedLeaf().?;
        const viewport = self.editorViewportRect(leaf);
        const page: usize = @intFromFloat(@max(1, @floor(viewport.height / self.ed_cell_h) - 1));
        const primary = doc.cursors.primarySelection();
        const anchor = doc.table.offsetToLineCol(primary.anchor);
        const head = doc.table.offsetToLineCol(primary.head);
        var selection = self.column_selection orelse ColumnSelection{
            .anchor_line = anchor.line,
            .anchor_col = visual_col.visualColAtByte(try self.columnSelectionLine(doc, anchor.line), anchor.col, doc.tab_size),
            .line = head.line,
            .col = visual_col.visualColAtByte(try self.columnSelectionLine(doc, head.line), head.col, doc.tab_size),
        };
        const last_line = doc.table.lineCount() - 1;
        switch (vk) {
            0x21 => selection.line -|= page,
            0x22 => selection.line = @min(last_line, selection.line + page),
            0x25 => selection.col -|= 1,
            0x26 => selection.line -|= 1,
            0x27 => selection.col +|= 1,
            0x28 => selection.line = @min(last_line, selection.line + 1),
            else => unreachable,
        }
        const first = @min(selection.anchor_line, selection.line);
        const last = @max(selection.anchor_line, selection.line);
        const cursors = &doc.cursors;
        var width: usize = 0;
        for (first..last + 1) |line| width = @max(width, doc.table.lineRange(line).end - doc.table.lineRange(line).start);
        try self.line_buf.ensureTotalCapacity(self.gpa, width);
        try cursors.items.ensureTotalCapacity(self.gpa, last - first + 1);
        self.rememberCursor(doc);
        cursors.items.clearRetainingCapacity();
        for (first..last + 1) |line| {
            const start = doc.table.lineRange(line).start;
            const text = try self.columnSelectionLine(doc, line);
            cursors.items.appendAssumeCapacity(.{
                .anchor = start + visual_col.byteOffsetAtVisualCol(text, selection.anchor_col, doc.tab_size),
                .head = start + visual_col.byteOffsetAtVisualCol(text, selection.col, doc.tab_size),
            });
        }
        cursors.primary = selection.line - first;
        self.column_selection = selection;
        self.revealEditorSelection(doc);
    }

    fn columnSelectionLine(self: *App, doc: *const Document, line: usize) ![]const u8 {
        const range = doc.table.lineRange(line);
        try self.line_buf.resize(self.gpa, range.end - range.start);
        _ = doc.table.copyRange(range.start, range.end, self.line_buf.items);
        return self.line_buf.items;
    }

    fn scrollEditorShortcut(self: *App, doc: *Document, down: bool, page: bool) void {
        const viewport = self.editorViewportRect(self.panes.focusedLeaf().?);
        const step = if (page) @max(self.ed_cell_h, viewport.height - self.ed_cell_h) else self.ed_cell_h;
        const delta = if (down) step else -step;
        doc.scroll_y = std.math.clamp(doc.scroll_y + delta, 0, self.maxScrollY(doc, viewport.height));
        doc.target_scroll_y = doc.scroll_y;
        self.scheduleSession();
        platform.c.sweep_window_invalidate();
    }

    fn onKey(ctx: ?*anyopaque, vk: u32, _: u32, mods: u32, down: bool) callconv(.c) bool {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        if (!down) return false;
        defer self.resumeWorkspaceIndex();
        self.dismissTabPath();

        const ctrl = (mods & platform.c.SWEEP_MOD_CTRL) != 0;
        const shift = (mods & platform.c.SWEEP_MOD_SHIFT) != 0;
        const alt = (mods & platform.c.SWEEP_MOD_ALT) != 0;
        const column_key = ctrl and shift and alt and switch (vk) {
            0x21, 0x22, 0x25...0x28 => true,
            else => false,
        };
        if (!column_key and vk != 0x10 and vk != 0x11 and vk != 0x12) self.column_selection = null;

        const explicit_completion = self.lsp_enabled and ctrl and !shift and !alt and vk == 0x20;
        if (if (explicit_completion or self.lsp.items.items.len != 0) self.completionEditor() else null) |doc| {
            if (explicit_completion) {
                if (doc.path) |path| {
                    if (lsp_mod.supports(path) and doc.cursors.items.items.len == 1 and doc.cursors.primarySelection().isEmpty()) {
                        self.dismissCompletion();
                        self.lsp.requestExplicit(self.gpa, doc, self.tree.root_path) catch {};
                        self.reportLspFailure();
                        return true;
                    }
                }
            }
            const completion_key = switch (vk) {
                0x09, 0x0D, 0x1B, 0x21, 0x22, 0x26, 0x28 => true,
                else => false,
            };
            if (completion_key and !ctrl and !shift and !alt and self.completion_popup != null and self.lsp.visible(doc)) {
                const rows = self.completion_popup.?.count;
                switch (vk) {
                    0x26, 0x28 => self.moveCompletionSelection(rows, vk == 0x28),
                    0x21, 0x22 => self.pageCompletionSelection(rows, vk == 0x22),
                    0x09, 0x0D => {
                        self.acceptCompletion(doc);
                        return true;
                    },
                    0x1B => {
                        self.dismissCompletion();
                        return true;
                    },
                    else => unreachable,
                }
                platform.c.sweep_window_invalidate();
                return true;
            }
        }
        const is_nav_or_chord = (ctrl and vk != 0x20) or alt or switch (vk) {
            0x09, 0x0D, 0x1B, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x2E => true,
            else => false,
        };
        if (is_nav_or_chord) {
            self.dismissCompletion();
            if (vk != 0x1B) self.lsp.dismissSignatureHelp();
            self.clearHover();
        }

        switch (self.context_menu.handleKey(vk)) {
            .not_open => {},
            .consumed => return true,
            .trigger => |act| {
                self.executeContextMenuAction(act);
                return true;
            },
        }
        if (vk != 0x10 and vk != 0x11 and vk != 0x12 and self.tab_bar.clearPress()) {
            platform.c.sweep_window_invalidate();
            if (vk == 0x1B) return true;
        }

        if (!ctrl and !alt and (vk == 0x5D or (shift and vk == 0x79))) {
            self.openFocusedContextMenu();
            return true;
        }

        if (self.sidebar_inline_kind != .none) {
            if (self.handleSidebarInlineKey(vk, ctrl, shift, alt)) return true;
        }
        if (self.completionEditor()) |doc| {
            if (self.handleEditorShortcut(doc, vk, ctrl, shift, alt)) return true;
            if (column_key) {
                self.columnSelect(doc, vk) catch {};
                return true;
            }
        } else self.editor_chord_deadline = null;

        if (!ctrl and !shift and !alt and vk == 0x70) { // F1
            self.openCommandPalette();
            return true;
        }
        if (!ctrl and !alt and vk == 0x75) { // F6 / Shift+F6: cycle Windows UI region focus
            self.cycleRegionFocus(shift);
            return true;
        }
        // Global shortcuts
        if (ctrl and shift and !alt) {
            switch (vk) {
                'P' => {
                    self.openCommandPalette();
                    return true;
                },
                'O' => {
                    self.executeCommand(.open_folder);
                    return true;
                },
                'S' => {
                    self.executeCommand(.save_file_as);
                    return true;
                },
                'W' => {
                    self.executeCommand(.close_pane);
                    return true;
                },
                'Q' => {
                    self.executeCommand(.kill_terminal);
                    return true;
                },
                'E' => {
                    self.executeCommand(.toggle_zoom_pane);
                    return true;
                },
                0x20 => {
                    self.executeCommand(.trigger_parameter_hints);
                    return true;
                },
                0xC0 => {
                    self.executeCommand(.split_terminal);
                    return true;
                }, // Ctrl+Shift+`
                0x09 => {
                    self.executeCommand(.prev_tab);
                    return true;
                }, // Ctrl+Shift+Tab
                else => {},
            }
        }
        if (ctrl and !shift and !alt) {
            switch (vk) {
                'N' => {
                    if (self.sidebar_focused and self.tree.root_path != null) {
                        self.beginSidebarNewFile(.{ .selection = self.selected_sidebar_node });
                    } else {
                        self.executeCommand(.new_file);
                    }
                    return true;
                },
                'O' => {
                    self.executeCommand(.open_file);
                    return true;
                },
                'S' => {
                    self.executeCommand(.save_file);
                    return true;
                },
                'W', 0x73 => { // Ctrl+W or Ctrl+F4
                    self.executeCommand(.close_tab);
                    return true;
                },
                'P' => {
                    self.executeCommand(.quick_open);
                    return true;
                },
                'G' => {
                    self.executeCommand(.goto_line);
                    return true;
                },
                'F' => {
                    self.executeCommand(.find);
                    return true;
                },
                'H' => {
                    self.executeCommand(.find_replace);
                    return true;
                },
                'B' => {
                    self.executeCommand(.toggle_sidebar);
                    return true;
                },
                0x20 => { // Ctrl+Space: trigger LSP completion
                    self.executeCommand(.trigger_suggest);
                    return true;
                },
                0xC0 => {
                    self.executeCommand(.toggle_terminal);
                    return true;
                }, // Ctrl+`
                0xDC => {
                    self.executeCommand(.split_editor_right);
                    return true;
                }, // Ctrl+\
                0xBC => {
                    self.executeCommand(.open_settings);
                    return true;
                }, // Ctrl+,
                0xBB => {
                    self.executeCommand(.zoom_in);
                    return true;
                }, // Ctrl+=
                0xBD => {
                    self.executeCommand(.zoom_out);
                    return true;
                }, // Ctrl+-
                '0' => {
                    self.executeCommand(.zoom_reset);
                    return true;
                },
                '1'...'9' => {
                    const tab_idx = vk - '1';
                    if (tab_idx < self.docs.items.len) {
                        self.assignDocToFocusedEditorPane(self.docs.items[tab_idx].id);
                        self.updateWindowTitle();
                        platform.c.sweep_window_invalidate();
                    }
                    return true;
                },
                0x09, 0x22 => { // Ctrl+Tab or Ctrl+PageDown
                    self.executeCommand(.next_tab);
                    return true;
                },
                0x21 => { // Ctrl+PageUp
                    self.executeCommand(.prev_tab);
                    return true;
                },
                else => {},
            }
        }
        if (alt and !ctrl and !shift) {
            switch (vk) {
                0x25 => {
                    if (self.panes.focusDirection(self.gpa, .left) catch false) self.scheduleSession();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x26 => {
                    if (self.panes.focusDirection(self.gpa, .up) catch false) self.scheduleSession();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x27 => {
                    if (self.panes.focusDirection(self.gpa, .right) catch false) self.scheduleSession();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x28 => {
                    if (self.panes.focusDirection(self.gpa, .down) catch false) self.scheduleSession();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                else => {},
            }
        }

        if (!ctrl and !alt and vk == 0x77) { // F8 / Shift+F8 next/prev diagnostic
            self.executeCommand(if (shift) .prev_problem else .next_problem);
            return true;
        }
        if (!ctrl and !shift and !alt and vk == 0x7B) { // F12 Go to Definition
            self.executeCommand(.goto_definition);
            return true;
        }

        if (!ctrl and !alt and vk == 0x72) { // F3 / Shift+F3 find next/prev
            if (self.completionEditor()) |d| {
                if (d.search.query.items.len > 0) {
                    if (d.search.matches.items.len == 0) {
                        d.search.findAll(self.gpa, &d.table, d.cursors.primarySelection().head) catch {};
                    }
                    const match_opt = if (shift) d.search.prevMatch() else d.search.nextMatch();
                    if (match_opt) |mr| {
                        self.rememberCursor(d);
                        d.cursors.setSingle(self.gpa, .{ .anchor = mr.start, .head = mr.end }) catch {};
                        if (self.panes.focusedLeaf()) |l| self.ensureCaretVisible(d, l);
                        self.resetCursorBlink();
                        platform.c.sweep_window_invalidate();
                    }
                }
            }
            return true;
        }

        if (!ctrl and !shift and !alt) {
            if (vk == 0x71) { // F2
                self.executeCommand(.rename_file);
                return true;
            }
            if (self.sidebar_focused) {
                if (vk == 0x2E) { // Delete in sidebar
                    self.executeCommand(.delete_file);
                    return true;
                }
                const vis = self.tree.visible_indices.items;
                if (vis.len > 0) {
                    if (vk == 0x26 or vk == 0x28) { // Up / Down
                        var cur_vis: usize = 0;
                        if (self.selected_sidebar_node) |sel| {
                            for (vis, 0..) |nid, idx| {
                                if (nid == sel) {
                                    cur_vis = idx;
                                    break;
                                }
                            }
                        }
                        const next_vis = if (vk == 0x26)
                            (if (cur_vis > 0) cur_vis - 1 else 0)
                        else
                            @min(cur_vis + 1, vis.len - 1);
                        self.selected_sidebar_node = vis[next_vis];
                        self.ensureSidebarVisRowVisible(next_vis);
                        platform.c.sweep_window_invalidate();
                        return true;
                    } else if (vk == 0x25 or vk == 0x27) { // Left / Right
                        if (self.selected_sidebar_node) |sel| {
                            if (sel < self.tree.nodes.items.len) {
                                const node = self.tree.nodes.items[sel];
                                if (vk == 0x25) {
                                    if (node.is_dir and node.expanded) {
                                        self.last_toggled_dir_idx = sel;
                                        self.dir_expand_start_ms = platform.timeMs();
                                        self.tree.toggleDir(self.gpa, sel) catch {};
                                    } else if (node.parent) |par| {
                                        self.selected_sidebar_node = par;
                                    }
                                } else if (node.is_dir and !node.expanded) {
                                    self.last_toggled_dir_idx = sel;
                                    self.dir_expand_start_ms = platform.timeMs();
                                    self.tree.toggleDir(self.gpa, sel) catch {};
                                }
                                platform.c.sweep_window_invalidate();
                                return true;
                            }
                        }
                    } else if (vk == 0x0D or vk == 0x20) { // Enter / Space
                        if (self.selected_sidebar_node) |sel| {
                            if (sel < self.tree.nodes.items.len) {
                                const node = self.tree.nodes.items[sel];
                                if (node.is_dir) {
                                    self.last_toggled_dir_idx = sel;
                                    self.dir_expand_start_ms = platform.timeMs();
                                    self.tree.toggleDir(self.gpa, sel) catch {};
                                } else {
                                    self.openFile(node.full_path) catch {};
                                }
                                platform.c.sweep_window_invalidate();
                                return true;
                            }
                        }
                    }
                }
            }
        }

        // Route to focused terminal pane if active
        if (self.panes.focusedLeaf()) |leaf| {
            if (leaf.kind == .terminal) {
                if (ctrl and shift and vk == 'V') {
                    platform.c.sweep_window_paste_clipboard();
                    return true;
                }
                if (leaf.terminal_id) |tid| {
                    if (self.findTerminal(tid)) |term| {
                        if (term.sendKey(vk, mods, down)) return true;
                    }
                }
                return false;
            }
        }

        // Editor pane key handling
        const doc = self.completionEditor() orelse return false;
        const leaf = self.panes.focusedLeaf();
        const now = platform.tickMs();

        if (ctrl and !alt) {
            const moves_cursor = switch (vk) {
                0x23, 0x24, 0x25, 0x27 => true,
                else => false,
            };
            if (moves_cursor or (!shift and vk == 'A')) self.rememberCursor(doc);
            if (shift and !moves_cursor) return false;
            switch (vk) {
                'Z' => {
                    self.executeCommand(.undo);
                    return true;
                },
                'Y' => {
                    self.executeCommand(.redo);
                    return true;
                },
                'D' => {
                    self.executeCommand(.select_next_occurrence);
                    return true;
                },
                0xBF => {
                    self.executeCommand(.toggle_line_comment);
                    return true;
                }, // Ctrl+/
                'A' => {
                    doc.cursors.selectAll(self.gpa, &doc.table) catch {};
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                'C' => {
                    if (doc.copyText(self.gpa)) |txt| {
                        defer self.gpa.free(txt);
                        platform.writeClipboard(txt);
                    } else |_| {}
                    return true;
                },
                'X' => {
                    if (doc.cutText(self.gpa, now)) |txt| {
                        defer self.gpa.free(txt);
                        platform.writeClipboard(txt);
                        self.markDocChanged(doc);
                        self.updateWindowTitle();
                        platform.c.sweep_window_invalidate();
                    } else |_| {}
                    return true;
                },
                'V', 0x2D => {
                    if (vk == 0x2D) { // Ctrl+Insert: copy
                        if (doc.copyText(self.gpa)) |txt| {
                            defer self.gpa.free(txt);
                            platform.writeClipboard(txt);
                        } else |_| {}
                        return true;
                    }
                    platform.c.sweep_window_paste_clipboard();
                    return true;
                },
                0x25 => {
                    doc.cursors.moveWordLeft(&doc.table, shift);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x27 => {
                    doc.cursors.moveWordRight(&doc.table, shift);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x24 => {
                    doc.cursors.moveDocStart(self.gpa, shift) catch {};
                    if (leaf) |l| self.ensureCaretVisible(doc, l);
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x23 => {
                    doc.cursors.moveDocEnd(self.gpa, &doc.table, shift) catch {};
                    if (leaf) |l| self.ensureCaretVisible(doc, l);
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x08 => {
                    doc.backspace(self.gpa, true, now) catch {};
                    self.markDocChanged(doc);
                    self.updateWindowTitle();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x2E => {
                    doc.deleteForward(self.gpa, true, now) catch {};
                    self.markDocChanged(doc);
                    self.updateWindowTitle();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                else => {},
            }
        }

        if (!ctrl and !alt) {
            switch (vk) {
                0x1B, 0x21...0x28 => self.rememberCursor(doc),
                else => {},
            }
            switch (vk) {
                0x1B => { // Escape
                    if (self.lsp.sig_help != null or self.lsp.hover_info != null or self.hover_active_offset != null) {
                        self.lsp.dismissSignatureHelp();
                        self.clearHover();
                    } else if (self.active_dialog == .find_replace) {
                        platform.c.sweep_dialog_close();
                        self.active_dialog = .none;
                        doc.search.clear();
                    } else {
                        doc.cursors.collapseToPrimary();
                    }
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x08 => {
                    const revision = doc.table.revision;
                    doc.backspace(self.gpa, false, now) catch return true;
                    if (doc.table.revision != revision) self.markDocChanged(doc);
                    if (doc.table.revision != revision and doc.cursors.items.items.len == 1) {
                        if (self.lsp.is_incomplete or !self.lsp.retargetToCaret(doc)) {
                            const head = doc.cursors.primarySelection().head;
                            if (head > 0 and doc.path != null) {
                                if (doc.table.byteAt(head - 1)) |b| self.scheduleCompletion(doc, &.{b});
                            } else {
                                self.dismissCompletion();
                            }
                        } else {
                            self.lsp.resolveSelected(self.gpa);
                        }
                    } else {
                        self.dismissCompletion();
                    }
                    self.updateWindowTitle();
                    if (leaf) |l| self.ensureCaretVisible(doc, l);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x2E => {
                    if (shift) {
                        if (doc.cutText(self.gpa, now)) |txt| {
                            defer self.gpa.free(txt);
                            platform.writeClipboard(txt);
                            self.markDocChanged(doc);
                            self.updateWindowTitle();
                            platform.c.sweep_window_invalidate();
                        } else |_| {}
                        return true;
                    }
                    doc.deleteForward(self.gpa, false, now) catch {};
                    self.markDocChanged(doc);
                    self.updateWindowTitle();
                    if (leaf) |l| self.ensureCaretVisible(doc, l);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x2D => {
                    if (shift) { // Shift+Insert: paste
                        platform.c.sweep_window_paste_clipboard();
                        return true;
                    }
                },
                0x0D => {
                    doc.insertNewline(self.gpa, now) catch {};
                    self.markDocChanged(doc);
                    self.updateWindowTitle();
                    if (leaf) |l| self.ensureCaretVisible(doc, l);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x09 => {
                    if (shift) doc.outdentLines(self.gpa, now) catch {} else doc.indentOrTab(self.gpa, now) catch {};
                    self.markDocChanged(doc);
                    self.updateWindowTitle();
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x25 => {
                    doc.cursors.moveLeft(&doc.table, shift);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x27 => {
                    doc.cursors.moveRight(&doc.table, shift);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x26 => {
                    doc.cursors.moveVertical(&doc.table, -1, shift);
                    if (leaf) |l| self.ensureCaretVisible(doc, l);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x28 => {
                    doc.cursors.moveVertical(&doc.table, 1, shift);
                    if (leaf) |l| self.ensureCaretVisible(doc, l);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x24 => {
                    doc.cursors.moveHome(&doc.table, shift);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x23 => {
                    doc.cursors.moveEnd(&doc.table, shift);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x21, 0x22 => {
                    const height = if (leaf) |l| self.editorViewportRect(l).height else self.client_h;
                    const page: isize = @intFromFloat(@max(1, @floor(height / self.ed_cell_h) - 1));
                    doc.cursors.moveVertical(&doc.table, if (vk == 0x21) -page else page, shift);
                    if (leaf) |l| self.ensureCaretVisible(doc, l);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                else => {},
            }
        }
        return false;
    }

    fn onText(ctx: ?*anyopaque, utf8: [*c]const u8, len: usize) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        if (self.context_menu.is_open) return;
        if (utf8 == null or len == 0) return;
        const slice = utf8[0..len];

        if (self.sidebar_inline_kind != .none) {
            self.inlineInsertText(slice);
            return;
        }

        if (self.panes.focusedLeaf()) |leaf| {
            if (leaf.kind == .terminal) {
                if (leaf.terminal_id) |tid| {
                    if (self.findTerminal(tid)) |term| term.sendBytes(slice);
                }
                return;
            }
        }

        const doc = self.activeEditorDoc() orelse return;
        const prev_rev = doc.table.revision;
        doc.typeText(self.gpa, slice, platform.tickMs()) catch return;
        if (doc.table.revision != prev_rev) self.markDocChanged(doc);
        self.scheduleCompletion(doc, slice);
        if (self.lsp_enabled and slice.len == 1 and doc.cursors.items.items.len == 1) {
            const ch = slice[0];
            if (ch == ')') {
                self.lsp.dismissSignatureHelp();
            } else if (self.lsp.isSignatureTrigger(doc, ch) or (self.lsp.sig_help != null and ch != ' ' and ch != '\t')) {
                self.lsp.requestSignatureHelp(self.gpa, doc, self.tree.root_path, slice, self.lsp.sig_help != null);
            }
        }
        self.updateWindowTitle();
        if (self.panes.focusedLeaf()) |l| self.ensureCaretVisible(doc, l);
        self.resetCursorBlink();
        platform.c.sweep_window_invalidate();
    }

    fn onPaste(ctx: ?*anyopaque, utf8: [*c]const u8, len: usize) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        if (utf8 == null or len == 0) return;
        const slice = utf8[0..len];
        self.dismissCompletion();
        self.lsp.dismissSignatureHelp();
        self.clearHover();

        if (self.sidebar_inline_kind != .none) {
            self.inlineInsertText(slice);
            return;
        }

        if (self.panes.focusedLeaf()) |leaf| {
            if (leaf.kind == .terminal) {
                if (leaf.terminal_id) |tid| {
                    if (self.findTerminal(tid)) |term| term.sendBytes(slice);
                }
                return;
            }
        }

        const doc = self.activeEditorDoc() orelse return;
        doc.pasteText(self.gpa, slice, platform.tickMs()) catch return;
        self.markDocChanged(doc);
        self.updateWindowTitle();
        if (self.panes.focusedLeaf()) |l| self.ensureCaretVisible(doc, l);
        self.resetCursorBlink();
        platform.c.sweep_window_invalidate();
    }

    fn onScroll(ctx: ?*anyopaque, delta_y: i32, delta_x: i32, x: f32, y: f32, mods: u32) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        self.dismissTabPath();
        if (self.completion_popup) |popup| {
            if (delta_y != 0 and popup.bounds.contains(x, y)) {
                const steps: usize = @max(1, @abs(@divTrunc(delta_y, 120))) * 3;
                const max_first = self.lsp.items.items.len - popup.count;
                self.completion_first = if (delta_y < 0) @min(max_first, self.completion_first + steps) else self.completion_first -| steps;
                self.lsp.selected = std.math.clamp(self.lsp.selected, self.completion_first, self.completion_first + popup.count - 1);
                self.completion_hover = null;
                self.completion_pressed = null;
                platform.c.sweep_window_invalidate();
                return;
            }
        }
        self.dismissCompletion();
        self.context_menu.close();
        const now = platform.tickMs();
        const notches = @as(f32, @floatFromInt(delta_y)) / 120.0;

        if (y >= 0 and y < self.settings.metrics().titlebar_height) {
            const step: isize = if (delta_y != 0)
                (if (delta_y < 0) @as(isize, 1) else -1)
            else if (delta_x != 0)
                (if (delta_x > 0) @as(isize, 1) else -1)
            else
                0;
            self.updateTabLayout();
            if (step != 0 and self.tab_bar.scrollBy(step)) {
                platform.c.sweep_window_invalidate();
            }
            return;
        }

        if (self.settings.show_sidebar and self.sidebarRect().contains(x, y)) {
            self.setScrollForTarget(.sidebar_v, -notches * 48.0, .wheel);
            self.scrollbars.notifyScroll(now);
            platform.c.sweep_window_request_animation_frame();
            platform.c.sweep_window_invalidate();
            return;
        }

        if (self.panes.hitTestPane(x, y)) |pid| {
            if (self.panes.findLeaf(pid)) |leaf| {
                if (leaf.kind == .terminal) {
                    if (leaf.terminal_id) |tid| {
                        if (self.findTerminal(tid)) |term| {
                            if (term.scrollWheel(delta_y)) platform.c.sweep_window_invalidate();
                        }
                    }
                    return;
                }
                if (self.docForLeaf(leaf) == null) return;
                if (delta_x != 0 or (mods & platform.c.SWEEP_MOD_SHIFT) != 0) {
                    const dx = if (delta_x != 0)
                        (@as(f32, @floatFromInt(delta_x)) / 120.0) * self.ed_cell_w * 4.0
                    else
                        -notches * self.ed_cell_w * 4.0;
                    self.setScrollForTarget(.{ .editor_h = pid }, dx, .wheel);
                } else {
                    self.setScrollForTarget(.{ .editor_v = pid }, -notches * self.ed_cell_h * 3.5, .wheel);
                }
                self.scrollbars.notifyScroll(now);
                platform.c.sweep_window_request_animation_frame();
                platform.c.sweep_window_invalidate();
            }
        }
    }

    fn editorOffsetAt(self: *const App, doc: *const Document, pane: *const PaneSlot, px: f32, py: f32) usize {
        const m = self.settings.metrics();
        const header_h: f32 = if (self.multiplePanesVisible()) m.pane_header_height else 0;
        const total_lines = doc.table.lineCount();
        const digits: f32 = @floatFromInt(digitCount(total_lines));
        const gutter_w: f32 = if (self.settings.show_line_numbers)
            @max(36.0, digits * self.ed_cell_w + m.gutter_padding * 1.5)
        else
            0.0;
        const code_x = pane.bounds.x + gutter_w + m.code_padding_left;
        const rel_y = @max(0.0, py - (pane.bounds.y + header_h + 4.0) + doc.scroll_y);
        const line_idx = @min(@as(usize, @intFromFloat(@floor(rel_y / self.ed_cell_h))), total_lines - 1);
        const rel_x = @max(0.0, px - code_x + doc.scroll_x);
        const vis_col: usize = @intFromFloat(@round(rel_x / self.ed_cell_w));
        const lr = doc.table.lineRange(line_idx);
        const line_len = lr.end - lr.start;
        if (line_len == 0) return lr.start;
        var stack_buf: [4096]u8 = undefined;
        const copy_len = @min(line_len, stack_buf.len);
        _ = doc.table.copyRange(lr.start, lr.start + copy_len, stack_buf[0..copy_len]);
        return lr.start + visual_col.byteOffsetAtVisualCol(stack_buf[0..copy_len], vis_col, doc.tab_size);
    }

    fn sidebarVisibleRowAt(self: *const App, y: f32) ?usize {
        const m = self.settings.metrics();
        const rel_y = y - (m.titlebar_height + 34.0) + self.sidebar_scroll;
        if (rel_y < 0) return null;
        const raw_row: usize = @intFromFloat(@floor(rel_y / 24.0));
        const inserting = (self.sidebar_inline_kind == .new_file or self.sidebar_inline_kind == .new_folder);
        if (inserting) {
            if (raw_row == self.sidebar_inline_insert_vis_idx) return null;
            return if (raw_row > self.sidebar_inline_insert_vis_idx) raw_row - 1 else raw_row;
        }
        return raw_row;
    }

    fn hitSidebarAction(self: *const App, x: f32, y: f32) ?SidebarActionHit {
        const m = self.settings.metrics();
        const sb_w = self.effectiveSidebarWidth();
        if (sb_w <= 10.0 or !self.sidebarRect().contains(x, y)) return null;
        if (self.tree.root_path == null) {
            if (y >= m.titlebar_height + 16.0 and y <= m.titlebar_height + 44.0) {
                return .{ .kind = .open_folder };
            }
            return null;
        }
        if (y < m.titlebar_height + 32.0) {
            if (y < m.titlebar_height + 6.0 or y >= m.titlebar_height + 26.0) return null;
            for (sidebar_header_actions, 0..) |kind, i| {
                const hx = sidebarHeaderActionX(sb_w, @intCast(i));
                if (x >= hx and x < hx + 20.0) return .{ .kind = kind };
            }
            return null;
        }
        const vis_i = self.sidebarVisibleRowAt(y) orelse return null;
        if (vis_i >= self.tree.visible_indices.items.len) return null;
        const node_idx = self.tree.visible_indices.items[vis_i];
        const node = self.tree.nodes.items[node_idx];
        const allow_row_actions = (self.hovered_sidebar_row == vis_i) or
            (if (self.pressed_sidebar_btn) |p| p.node_idx == node_idx else false);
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

    fn finishSidebarClick(self: *App, x: f32, y: f32) void {
        const pressed = self.pressed_sidebar_btn orelse return;
        const over = self.hitSidebarAction(x, y);
        self.clearPointerPress();
        const hit = over orelse return;
        if (!std.meta.eql(hit, pressed)) return;
        switch (hit.kind) {
            .open_folder => self.executeCommand(.open_folder),
            .header_new_file => self.beginSidebarNewFile(.{ .selection = self.selected_sidebar_node }),
            .header_new_folder => self.beginSidebarNewFolder(.{ .selection = self.selected_sidebar_node }),
            .header_refresh => self.requestWorkspaceRefresh(true),
            .header_close_folder => self.closeFolder(),
            .row_delete => if (hit.node_idx) |idx| {
                if (idx < self.tree.nodes.items.len) {
                    const node = self.tree.nodes.items[idx];
                    self.beginSidebarDelete(node.full_path, node.is_dir);
                }
            },
            .row_rename => if (hit.node_idx) |idx| {
                if (idx < self.tree.nodes.items.len) {
                    self.beginSidebarInlineRename(idx);
                }
            },
            .row_new_file => if (hit.node_idx) |idx| {
                if (idx < self.tree.nodes.items.len and self.tree.nodes.items[idx].is_dir) {
                    self.beginSidebarNewFile(.{ .node = idx });
                }
            },
        }
    }

    fn finishMiddleTabClick(self: *App, x: f32, y: f32) void {
        const close_id = self.middle_pressed_tab_doc orelse return;
        self.middle_pressed_tab_doc = null;
        const m = self.settings.metrics();
        if (y >= m.titlebar_height) return;
        self.updateTabLayout();
        switch (self.tab_bar.hitTest(x, y)) {
            .tab, .close => |idx| {
                const id = self.docs.items[idx].id;
                if (id == close_id) self.closeDocById(id, false) catch {};
            },
            else => {},
        }
    }

    fn clearPointerPress(self: *App) void {
        self.dragging_divider_id = null;
        self.dragging_sidebar_edge = false;
        self.selecting_editor = false;
        self.pressed_sidebar_btn = null;
        self.middle_pressed_tab_doc = null;
        self.terminal_link_press = null;
        if (self.terminal_press != null) {
            self.terminal_press = null;
            platform.c.sweep_window_invalidate();
        }
        if (self.scrollbars.dragging != .none) {
            self.scrollbars.dragging = .none;
            platform.c.sweep_window_request_animation_frame();
            platform.c.sweep_window_invalidate();
        }
        if (self.tab_bar.clearPress()) {
            platform.c.sweep_window_invalidate();
        }
    }

    fn onCancelInput(ctx: ?*anyopaque) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        defer self.resumeWorkspaceIndex();
        self.editor_chord_deadline = null;
        self.column_selection = null;
        self.dismissCompletion();
        self.clearPointerPress();
        self.context_menu.close();
        self.setTerminalHover(null);
        self.clearTerminalLinkHover();
        self.dismissTabPath();
        if (self.tab_bar.setHover(.none)) platform.c.sweep_window_invalidate();
    }

    fn openFocusedContextMenu(self: *App) void {
        const m = self.settings.metrics();
        if (self.sidebar_focused and self.tree.root_path != null) {
            const node = self.selected_sidebar_node;
            const anchor = m.titlebar_height + 34;
            if (node) |idx| {
                if (idx < self.tree.nodes.items.len) {
                    const row = std.mem.indexOfScalar(usize, self.tree.visible_indices.items, idx);
                    const y = if (row) |i| anchor + @as(f32, @floatFromInt(i + 1)) * 24 - self.sidebar_scroll else anchor;
                    self.openSidebarContextMenu(20, std.math.clamp(y, anchor, @max(anchor, self.client_h - 8)), idx);
                    return;
                }
            }
            self.openSidebarContextMenu(20, anchor, null);
            return;
        }
        const leaf = self.panes.focusedLeaf() orelse return;
        if (leaf.kind == .terminal) {
            self.openTerminalContextMenu(leaf.bounds.x + terminal_pad_x, leaf.bounds.y + terminal_header_h);
            return;
        }
        const doc = self.docForLeaf(leaf) orelse return;
        const vp = self.editorViewportRect(leaf);
        const lc = doc.table.offsetToLineCol(doc.cursors.primarySelection().head);
        const lr = doc.table.lineRange(lc.line);
        const plen = @min(doc.cursors.primarySelection().head - lr.start, 4096);
        var vis_c: usize = plen;
        if (plen > 0) {
            self.line_buf.resize(self.gpa, plen) catch {};
            if (self.line_buf.items.len >= plen) {
                _ = doc.table.copyRange(lr.start, lr.start + plen, self.line_buf.items[0..plen]);
                vis_c = visual_col.visualColAtByte(self.line_buf.items[0..plen], plen, doc.tab_size);
            }
        }
        const code_x = vp.x + self.gutterWidth(doc) + m.code_padding_left;
        const x = code_x + @as(f32, @floatFromInt(vis_c)) * self.ed_cell_w - doc.scroll_x;
        const y = vp.y + 4 + @as(f32, @floatFromInt(lc.line + 1)) * self.ed_cell_h - doc.scroll_y;
        self.openEditorContextMenu(
            std.math.clamp(x, code_x, @max(code_x, vp.x + vp.width - 8)),
            std.math.clamp(y, vp.y + 4, @max(vp.y + 4, vp.y + vp.height - 8)),
        );
    }

    fn finishTitlebarClick(self: *App, x: f32, y: f32) void {
        const pressed = self.tab_bar.pressed;
        if (pressed == .none) return;
        self.updateTabLayout();
        const over = self.tab_bar.hitTest(x, y);
        const close_id = self.tab_bar.pressed_doc;
        self.clearPointerPress();
        if (!std.meta.eql(over, pressed)) return;
        switch (over) {
            .close => |idx| {
                const id = self.docs.items[idx].id;
                if (close_id == id) self.closeDocById(id, false) catch {};
            },
            else => {},
        }
    }

    fn openPointerContextMenu(self: *App, x: f32, y: f32) void {
        const m = self.settings.metrics();
        if (y < m.titlebar_height) {
            self.updateTabLayout();
            switch (self.tab_bar.hitTest(x, y)) {
                .tab, .close => |idx| self.openTabContextMenu(x, y, self.docs.items[idx].id),
                else => {},
            }
            return;
        }
        if (self.effectiveSidebarWidth() > 10 and self.sidebarRect().contains(x, y) and self.tree.root_path != null) {
            const was_inserting = (self.sidebar_inline_kind == .new_file or self.sidebar_inline_kind == .new_folder);
            const ins_vis = self.sidebar_inline_insert_vis_idx;
            if (self.sidebar_inline_kind != .none) self.cancelSidebarInline();
            self.sidebar_focused = true;
            const row_y = y - (m.titlebar_height + 34) + self.sidebar_scroll;
            if (y >= m.titlebar_height + 34 and row_y >= 0) {
                const raw_row: usize = @intFromFloat(@floor(row_y / 24));
                const vis_row_opt: ?usize = if (was_inserting) blk: {
                    if (raw_row == ins_vis) break :blk null;
                    break :blk if (raw_row > ins_vis) raw_row - 1 else raw_row;
                } else raw_row;
                if (vis_row_opt) |row| {
                    if (row < self.tree.visible_indices.items.len) {
                        const idx = self.tree.visible_indices.items[row];
                        self.selected_sidebar_node = idx;
                        self.openSidebarContextMenu(x, y, idx);
                        return;
                    }
                }
            }
            self.selected_sidebar_node = null;
            self.openSidebarContextMenu(x, y, null);
            return;
        }
        const id = self.panes.hitTestPane(x, y) orelse return;
        const leaf = self.panes.findLeaf(id) orelse return;
        self.sidebar_focused = false;
        self.panes.focused_pane_id = id;
        if (leaf.kind == .terminal) {
            self.openTerminalContextMenu(x, y);
        } else if (self.docForLeaf(leaf)) |doc| {
            if (self.editorViewportRect(leaf).contains(x, y)) {
                const offset = self.editorOffsetAt(doc, leaf, x, y);
                for (doc.cursors.items.items) |selection| {
                    if (offset >= selection.start() and offset < selection.end()) break;
                } else {
                    doc.cursors.setSingle(self.gpa, Selection.caret(offset)) catch {};
                    self.resetCursorBlink();
                }
            }
            self.updateWindowTitle();
            self.openEditorContextMenu(x, y);
        }
    }

    fn onMouseButton(ctx: ?*anyopaque, btn: u32, down: bool, clicks: u32, x: f32, y: f32, mods: u32) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        defer self.resumeWorkspaceIndex();
        if (down) self.dismissTabPath();
        if (btn == 0) {
            if (!down and self.completion_pressed != null) {
                const pressed = self.completion_pressed.?;
                self.completion_pressed = null;
                if (self.completion_popup) |popup| {
                    if (popup.rowAt(x, y)) |row| {
                        if (popup.first + row == pressed) {
                            if (self.completionEditor()) |doc| {
                                self.lsp.selected = pressed;
                                self.acceptCompletion(doc);
                            }
                        }
                    }
                }
                platform.c.sweep_window_invalidate();
                return;
            }
            if (down) {
                if (self.completion_popup) |popup| {
                    if (popup.bounds.contains(x, y)) {
                        if (popup.rowAt(x, y)) |row| {
                            const idx = popup.first + row;
                            self.completion_pressed = idx;
                            if (self.lsp.selected != idx) {
                                self.lsp.selected = idx;
                                self.lsp.resolveSelected(self.gpa);
                            }
                        } else {
                            self.completion_pressed = null;
                        }
                        platform.c.sweep_window_invalidate();
                        return;
                    }
                    if (popup.containsAny(x, y)) return;
                }
            }
        }
        if (down) {
            self.dismissCompletion();
            self.clearHover();
        }
        const m = self.settings.metrics();

        if (btn == 1) {
            if (!down and !self.context_menu.contains(x, y)) {
                self.context_menu.close();
                self.openPointerContextMenu(x, y);
            }
            return;
        }
        if (self.context_menu.is_open) {
            if (down) {
                if (self.context_menu.contains(x, y)) {
                    self.context_menu.handleMouseDown(btn, x, y);
                } else {
                    self.context_menu.close();
                }
            } else if (self.context_menu.handleMouseUp(btn, x, y)) |act| {
                self.executeContextMenuAction(act);
            }
            return;
        }
        if (!down) {
            if (btn == 0) {
                if (self.terminal_link_press) |pressed| {
                    self.clearPointerPress();
                    const pane = if (self.panes.hitTestPane(x, y)) |id| self.panes.findLeaf(id) else null;
                    const over = self.updateTerminalLinkHover(pane, x, y);
                    if (std.meta.eql(over, @as(?TerminalLinkHit, pressed))) {
                        if (!platform.c.sweep_open_web_url(&self.terminal_link_uri, pressed.link.uri_len)) {
                            self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Could not open link", "Check your default browser.");
                        }
                    }
                    platform.c.sweep_window_invalidate();
                    return;
                }
                if (self.terminal_press) |pressed| {
                    self.clearPointerPress();
                    if (std.meta.eql(self.hitTerminalButton(x, y), @as(?TerminalButtonHit, pressed))) {
                        switch (pressed.button) {
                            .profiles => {
                                self.panes.focused_pane_id = pressed.pane_id;
                                self.openShellMenu(false);
                            },
                            .kill => {
                                self.setTerminalHover(null);
                                self.killTerminalPane(pressed.pane_id);
                            },
                            .close => {
                                self.setTerminalHover(null);
                                self.hideTerminalPane(pressed.pane_id);
                            },
                        }
                    }
                    return;
                }
                self.finishTitlebarClick(x, y);
                self.finishSidebarClick(x, y);
                self.clearPointerPress();
            } else if (btn == 2) {
                self.finishMiddleTabClick(x, y);
            }
            return;
        }

        // Middle-click tab closes on release
        if (btn == 2 and y < m.titlebar_height) {
            self.updateTabLayout();
            switch (self.tab_bar.hitTest(x, y)) {
                .tab, .close => |idx| self.middle_pressed_tab_doc = self.docs.items[idx].id,
                else => self.middle_pressed_tab_doc = null,
            }
            return;
        }

        if (btn != 0) return;

        // Clicking outside an active inline input box commits non-empty input or cancels empty input
        if (self.sidebar_inline_kind != .none) {
            var keep_inline = false;
            if (self.sidebarRect().contains(x, y) and y >= m.titlebar_height + 34.0) {
                const rel_y_check = y - (m.titlebar_height + 34.0) + self.sidebar_scroll;
                if (rel_y_check >= 0) {
                    const vis_row: usize = @intFromFloat(@floor(rel_y_check / 24.0));
                    if (self.sidebar_inline_kind == .rename) {
                        if (self.sidebar_inline_target_node) |tn| {
                            if (vis_row < self.tree.visible_indices.items.len and self.tree.visible_indices.items[vis_row] == tn) {
                                keep_inline = true;
                            }
                        }
                    } else if (vis_row == self.sidebar_inline_insert_vis_idx) {
                        keep_inline = true;
                    }
                }
            }
            if (keep_inline) return;
            self.commitSidebarInline();
        }

        // Titlebar hits
        if (y < m.titlebar_height) {
            self.sidebar_focused = false;
            self.updateTabLayout();
            const hit = self.tab_bar.hitTest(x, y);
            switch (hit) {
                .tab => |idx| {
                    self.tab_bar.beginDrag(self.docs.items[idx].id, idx, x);
                    self.selectTab(idx);
                },
                .close => |idx| {
                    self.tab_bar.pressed = hit;
                    self.tab_bar.pressed_doc = self.docs.items[idx].id;
                    _ = self.tab_bar.setHover(hit);
                    platform.c.sweep_window_invalidate();
                },
                .none => {},
            }
            return;
        }

        // Scrollbar thumb / track hit-testing (before sidebar rows or editor selection)
        if (self.scrollbarHitAt(x, y)) |sb| {
            self.beginScrollbarInteraction(sb);
            return;
        }

        // Sidebar edge drag
        const sb_w = self.effectiveSidebarWidth();
        if (self.settings.show_sidebar and sb_w > 10.0 and @abs(x - sb_w) <= 4.0) {
            self.dragging_sidebar_edge = true;
            return;
        }

        // Sidebar clicks (header actions, Open Folder CTA, inline row actions, tree selection)
        if (sb_w > 10.0 and self.sidebarRect().contains(x, y)) {
            self.sidebar_focused = true;
            if (self.hitSidebarAction(x, y)) |hit| {
                self.pressed_sidebar_btn = hit;
                if (hit.node_idx) |idx| self.selected_sidebar_node = idx;
                platform.c.sweep_window_invalidate();
                return;
            }
            if (self.tree.root_path == null) return;

            if (self.sidebarVisibleRowAt(y)) |vis_i| {
                if (vis_i < self.tree.visible_indices.items.len) {
                    const node_idx = self.tree.visible_indices.items[vis_i];
                    const node = self.tree.nodes.items[node_idx];
                    self.selected_sidebar_node = node_idx;

                    if (node.is_dir) {
                        self.last_toggled_dir_idx = node_idx;
                        self.dir_expand_start_ms = platform.timeMs();
                        self.tree.toggleDir(self.gpa, node_idx) catch {};
                        if (platform.c.sweep_animations_enabled()) {
                            platform.c.sweep_window_request_animation_frame();
                        }
                        platform.c.sweep_window_invalidate();
                    } else {
                        self.openFile(node.full_path) catch {};
                    }
                } else {
                    self.selected_sidebar_node = null;
                    platform.c.sweep_window_invalidate();
                }
            } else {
                self.selected_sidebar_node = null;
                platform.c.sweep_window_invalidate();
            }
            return;
        }

        self.sidebar_focused = false;
        self.editor_chord_deadline = null;
        self.column_selection = null;
        if (self.hitTerminalButton(x, y)) |hit| {
            self.terminal_press = hit;
            self.terminal_hover = hit;
            platform.c.sweep_window_invalidate();
            return;
        }

        // Divider drag
        if (self.panes.hitTestDivider(x, y, 4.0)) |bid| {
            self.dragging_divider_id = bid;
            return;
        }

        // Pane click
        if (self.panes.hitTestPane(x, y)) |pid| {
            self.panes.focused_pane_id = pid;
            self.scheduleSession();
            const leaf = self.panes.findLeaf(pid) orelse return;
            if (leaf.kind == .terminal and clicks == 1) {
                self.terminal_link_press = self.updateTerminalLinkHover(leaf, x, y);
            }
            if (leaf.kind == .editor) {
                const doc = (if (leaf.active_doc_id) |id| self.findDoc(id) else null) orelse self.activeEditorDoc() orelse return;
                const off = self.editorOffsetAt(doc, leaf, x, y);
                self.rememberCursor(doc);
                if (clicks >= 3) {
                    const line_idx = doc.table.offsetToLineCol(off).line;
                    doc.cursors.selectLineAt(self.gpa, &doc.table, line_idx) catch {};
                } else if (clicks == 2) {
                    doc.cursors.selectWordAt(self.gpa, &doc.table, off) catch {};
                } else if ((mods & platform.c.SWEEP_MOD_ALT) != 0) {
                    doc.cursors.addCursor(self.gpa, Selection.caret(off)) catch {};
                } else if ((mods & platform.c.SWEEP_MOD_CTRL) != 0 and (mods & platform.c.SWEEP_MOD_SHIFT) == 0) {
                    doc.cursors.setSingle(self.gpa, Selection.caret(off)) catch {};
                    if (self.lsp_enabled and lsp_mod.supports(doc.path orelse "")) {
                        self.lsp.requestDefinition(self.gpa, doc, self.tree.root_path, off, true);
                    }
                } else if ((mods & platform.c.SWEEP_MOD_SHIFT) != 0) {
                    const anchor = doc.cursors.primarySelection().anchor;
                    doc.cursors.setSingle(self.gpa, .{ .anchor = anchor, .head = off }) catch {};
                } else {
                    doc.cursors.setSingle(self.gpa, Selection.caret(off)) catch {};
                    self.selecting_editor = true;
                }
                self.resetCursorBlink();
            }
            platform.c.sweep_window_invalidate();
        }
    }

    fn onMouseMove(ctx: ?*anyopaque, x: f32, y: f32, mods: u32) callconv(.c) u32 {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        if (self.completion_popup) |popup| {
            const hover = if (popup.rowAt(x, y)) |row| popup.first + row else null;
            if (self.completion_hover != hover) {
                self.completion_hover = hover;
                platform.c.sweep_window_invalidate();
            }
            if (popup.containsAny(x, y)) {
                self.clearTerminalLinkHover();
                return platform.c.SWEEP_CURSOR_ARROW;
            }
        }
        const m = self.settings.metrics();

        if (self.context_menu.handleMouseMove(x, y)) {
            self.setTerminalHover(null);
            self.clearTerminalLinkHover();
            return platform.c.SWEEP_CURSOR_ARROW;
        }

        if (self.scrollbars.dragging != .none) {
            if (self.scrollInfoFor(self.scrollbars.dragging)) |info| {
                const pos = if (info.o == .vertical) y else x;
                const val = scrollbar_mod.pointerToScroll(info.m, info.o, pos, self.scrollbars.drag_grab_offset);
                self.setScrollForTarget(self.scrollbars.dragging, val, .absolute);
                self.scrollbars.notifyScroll(platform.tickMs());
                platform.c.sweep_window_invalidate();
            }
            return platform.c.SWEEP_CURSOR_ARROW;
        }

        if (self.tab_bar.drag_id != null) {
            self.updateTabLayout();
            if (self.tab_bar.dragMove(self.docs.items, x, platform.c.sweep_animations_enabled())) {
                self.scheduleSession();
                platform.c.sweep_window_invalidate();
            }
            return platform.c.SWEEP_CURSOR_ARROW;
        }

        if (self.dragging_sidebar_edge) {
            self.settings.sidebar_width = std.math.clamp(x, 140.0, 480.0);
            self.sidebar_anim_width = self.settings.sidebar_width;
            self.sidebar_anim_active = false;
            self.syncPlatformThemeAndMetrics();
            self.layoutWorkspace();
            platform.c.sweep_window_invalidate();
            return platform.c.SWEEP_CURSOR_SIZE_WE;
        }

        if (self.dragging_divider_id) |bid| {
            if (self.panes.findBranch(bid)) |branch| {
                const wr = self.workspaceRect();
                switch (branch.kind.branch.axis) {
                    .horizontal => branch.kind.branch.ratio = std.math.clamp((x - wr.x) / @max(wr.width, 1.0), 0.15, 0.85),
                    .vertical => branch.kind.branch.ratio = std.math.clamp((y - wr.y) / @max(wr.height, 1.0), 0.15, 0.85),
                }
                self.scheduleSession();
                self.layoutWorkspace();
                platform.c.sweep_window_invalidate();
                return if (branch.kind.branch.axis == .horizontal) platform.c.SWEEP_CURSOR_SIZE_WE else platform.c.SWEEP_CURSOR_SIZE_NS;
            }
        }

        if (self.selecting_editor) {
            if (self.panes.focusedLeaf()) |leaf| {
                if (leaf.kind == .editor) {
                    const doc = (if (leaf.active_doc_id) |id| self.findDoc(id) else null) orelse self.activeEditorDoc() orelse return platform.c.SWEEP_CURSOR_IBEAM;
                    const off = self.editorOffsetAt(doc, leaf, x, y);
                    const anchor = doc.cursors.primarySelection().anchor;
                    doc.cursors.setSingle(self.gpa, .{ .anchor = anchor, .head = off }) catch {};
                    platform.c.sweep_window_invalidate();
                }
            }
            return platform.c.SWEEP_CURSOR_IBEAM;
        }

        // Hover updates (tabs, scrollbars, sidebar header/rows & inline row actions)
        var tab_hit: tab_bar_mod.Hit = .none;
        if (y >= 0 and y < m.titlebar_height) {
            self.updateTabLayout();
            tab_hit = self.tab_bar.hitTest(x, y);
        }

        var new_sb_row: ?usize = null;
        var new_sb_action: ?SidebarActionKind = null;
        const sb_w = self.effectiveSidebarWidth();
        if (sb_w > 10.0 and self.sidebarRect().contains(x, y)) {
            const full_w = @max(m.sidebar_width, 140.0);
            const slide_x = sb_w - full_w;
            if (self.tree.root_path == null) {
                if (y >= m.titlebar_height + 16.0 and y <= m.titlebar_height + 44.0) {
                    new_sb_action = .open_folder;
                }
            } else if (y < m.titlebar_height + 32.0) {
                if (self.hitSidebarAction(x, y)) |hit| new_sb_action = hit.kind;
            } else {
                const rel_y = y - (m.titlebar_height + 34.0) + self.sidebar_scroll;
                if (rel_y >= 0) {
                    const raw_row: usize = @intFromFloat(@floor(rel_y / 24.0));
                    const inserting = (self.sidebar_inline_kind == .new_file or self.sidebar_inline_kind == .new_folder);
                    const vis_i_opt: ?usize = if (inserting) blk: {
                        if (raw_row == self.sidebar_inline_insert_vis_idx) break :blk null;
                        break :blk if (raw_row > self.sidebar_inline_insert_vis_idx) raw_row - 1 else raw_row;
                    } else raw_row;
                    if (vis_i_opt) |vis_i| {
                        if (vis_i < self.tree.visible_indices.items.len) {
                            new_sb_row = vis_i;
                            const node = self.tree.nodes.items[self.tree.visible_indices.items[vis_i]];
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
        if (self.tab_bar.setHover(tab_hit)) hover_dirty = true;
        if (self.tab_bar.updatePathHover(self.docs.items, tab_hit, platform.tickMs())) {
            self.rescheduleLspWake();
            if (self.tab_bar.path_visible != null) {
                if (!platform.c.sweep_animations_enabled()) _ = self.tab_bar.tickPath(0, false);
                platform.c.sweep_window_request_animation_frame();
                hover_dirty = true;
            }
        }
        const sb_target = if (self.scrollbarHitAt(x, y)) |sb| sb.target else scrollbar_mod.Target.none;
        if (self.scrollbars.setHovered(sb_target, platform.tickMs())) {
            hover_dirty = true;
            platform.c.sweep_window_request_animation_frame();
        }
        if (new_sb_row != self.hovered_sidebar_row) {
            self.hovered_sidebar_row = new_sb_row;
            self.sidebar_hover_alpha = if (new_sb_row != null and platform.c.sweep_animations_enabled()) 0.25 else if (new_sb_row != null) 1.0 else 0.0;
            if (new_sb_row != null and platform.c.sweep_animations_enabled()) {
                platform.c.sweep_window_request_animation_frame();
            }
            hover_dirty = true;
        }
        if (new_sb_action != self.hovered_sidebar_action) {
            self.hovered_sidebar_action = new_sb_action;
            hover_dirty = true;
        }
        if (hover_dirty) platform.c.sweep_window_invalidate();

        const pane = if (self.panes.hitTestPane(x, y)) |id| self.panes.findLeaf(id) else null;
        const terminal_hit = if (pane) |leaf| terminalButtonAt(leaf, x, y) else null;
        self.setTerminalHover(terminal_hit);
        const over_link = self.updateTerminalLinkHover(if (terminal_hit == null and self.terminal_press == null) pane else null, x, y);
        if (terminal_hit != null or self.terminal_press != null) return platform.c.SWEEP_CURSOR_ARROW;

        if (sb_target != .none) return platform.c.SWEEP_CURSOR_ARROW;

        if (self.settings.show_sidebar and sb_w > 10.0 and @abs(x - sb_w) <= 4.0 and y >= m.titlebar_height) {
            return platform.c.SWEEP_CURSOR_SIZE_WE;
        }

        if (self.panes.hitTestDivider(x, y, 4.0)) |bid| {
            if (self.panes.findBranch(bid)) |branch| {
                return if (branch.kind.branch.axis == .horizontal) platform.c.SWEEP_CURSOR_SIZE_WE else platform.c.SWEEP_CURSOR_SIZE_NS;
            }
        }

        if (over_link != null) return platform.c.SWEEP_CURSOR_HAND;

        if (pane) |leaf| {
            if (leaf.kind == .editor and y >= leaf.bounds.y + (if (self.multiplePanesVisible()) m.pane_header_height else 0)) {
                if (self.lsp_enabled and self.completion_popup == null and (self.active_dialog == .none or self.active_dialog == .find_replace) and !self.selecting_editor) {
                    if (self.hover_bounds) |hb| {
                        if (hb.contains(x, y)) return platform.c.SWEEP_CURSOR_ARROW;
                    }
                    if (self.docForLeaf(leaf)) |doc| {
                        const off = self.editorOffsetAt(doc, leaf, x, y);
                        if ((mods & platform.c.SWEEP_MOD_CTRL) != 0) {
                            return platform.c.SWEEP_CURSOR_HAND;
                        }
                        if (self.hover_dwell_doc_id != doc.id or self.hover_dwell_offset != off) {
                            const keep_existing = if (self.lsp.hoverFor(doc)) |hi|
                                (off >= hi.range.start and off <= hi.range.end)
                            else
                                false;
                            if (!keep_existing and self.hover_active_offset != off) {
                                self.clearHover();
                                self.hover_dwell_doc_id = doc.id;
                                self.hover_dwell_offset = off;
                                self.hover_dwell_deadline = platform.tickMs() + 380;
                                self.rescheduleLspWake();
                            }
                        }
                    }
                }
                return platform.c.SWEEP_CURSOR_IBEAM;
            }
        }
        if (self.hover_dwell_deadline != null or self.hover_active_offset != null or self.lsp.hover_info != null) {
            self.clearHover();
            platform.c.sweep_window_invalidate();
        }
        return platform.c.SWEEP_CURSOR_ARROW;
    }

    fn onDropFile(ctx: ?*anyopaque, path_utf8: [*c]const u8, len: usize) callconv(.c) void {
        onCancelInput(ctx);
        const self: *App = @ptrCast(@alignCast(ctx.?));
        if (path_utf8 == null or len == 0) return;
        const p = path_utf8[0..len];
        if (platform.c.sweep_path_is_dir(p.ptr, p.len)) {
            self.openFolder(p, .explicit) catch {};
        } else {
            self.openFile(p) catch {};
        }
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

    fn onDialogEvent(
        ctx: ?*anyopaque,
        ev: u32,
        value: u32,
        text_ptr: [*c]const u8,
        len: usize,
        text2_ptr: [*c]const u8,
        len2: usize,
        us: platform.UserSettings,
    ) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        defer self.resumeWorkspaceIndex();
        const t1 = if (text_ptr != null and len > 0) text_ptr[0..len] else "";
        const t2 = if (text2_ptr != null and len2 > 0) text2_ptr[0..len2] else "";

        switch (ev) {
            platform.c.SWEEP_DIALOG_EV_TRUST_FOLDER => self.acceptWorkspaceTrust(t1),
            platform.c.SWEEP_DIALOG_EV_CANCEL => {
                if (self.active_dialog == .find_replace) {
                    if (self.activeEditorDoc()) |d| d.search.clear();
                }
                self.pending_close_doc_id = null;
                self.pending_quit_after_close = false;
                self.cancelQuitDiscards();
                self.active_dialog = .none;
                platform.c.sweep_window_invalidate();
            },
            platform.c.SWEEP_DIALOG_EV_QUERY => {
                if (self.active_dialog == .command_palette) {
                    self.filterCommandPaletteItems(t1) catch {};
                    platform.c.sweep_dialog_update_items(
                        if (self.dialog_items.items.len > 0) self.dialog_items.items.ptr else null,
                        self.dialog_items.items.len,
                        0,
                    );
                } else if (self.active_dialog == .quick_open) {
                    self.quick_open_query.clearRetainingCapacity();
                    self.quick_open_query.appendSlice(self.gpa, t1) catch {};
                    self.updateQuickOpenItems(t1);
                } else if (self.active_dialog == .find_replace) {
                    self.search_query.clearRetainingCapacity();
                    self.search_query.appendSlice(self.gpa, t1) catch {};
                    if (self.activeEditorDoc()) |doc| {
                        doc.search.setQuery(self.gpa, t1) catch {};
                        doc.search.findAll(self.gpa, &doc.table, doc.cursors.primarySelection().start()) catch {};
                        const cur: u32 = if (doc.search.active_match) |idx| @intCast(idx + 1) else 0;
                        platform.c.sweep_dialog_update_match_status(cur, @intCast(doc.search.matches.items.len));
                        platform.c.sweep_window_invalidate();
                    }
                }
            },
            platform.c.SWEEP_DIALOG_EV_CHOOSE => {
                const dlg = self.active_dialog;
                self.active_dialog = .none;
                switch (dlg) {
                    .command_palette => {
                        const cmd: CommandId = @fromBackingInt(@intCast(value));
                        self.executeCommand(cmd);
                    },
                    .quick_open => {
                        if (value < self.tree.nodes.items.len) {
                            const node = self.tree.nodes.items[value];
                            self.openFile(node.full_path) catch {};
                            const parsed = fuzzy.splitPathAndLine(t1);
                            if (parsed.line) |ln| {
                                if (self.activeEditorDoc()) |doc| {
                                    const off = doc.table.lineColToOffset(ln -| 1, 0);
                                    doc.cursors.setSingle(self.gpa, Selection.caret(off)) catch {};
                                    if (self.panes.focusedLeaf()) |l| self.ensureCaretVisible(doc, l);
                                }
                            }
                        }
                    },
                    .goto_line => {
                        if (self.activeEditorDoc()) |doc| {
                            var it = std.mem.splitScalar(u8, std.mem.trim(u8, t1, " \t"), ':');
                            if (it.next()) |line_s| {
                                if (std.fmt.parseInt(usize, line_s, 10)) |ln| {
                                    const col: usize = if (it.next()) |cs| (std.fmt.parseInt(usize, cs, 10) catch 1) -| 1 else 0;
                                    const off = doc.table.lineColToOffset(ln -| 1, col);
                                    doc.cursors.setSingle(self.gpa, Selection.caret(off)) catch {};
                                    if (self.panes.focusedLeaf()) |l| self.ensureCaretVisible(doc, l);
                                    self.resetCursorBlink();
                                } else |_| {}
                            }
                        }
                    },
                    .sidebar_rename => {
                        const new_name = std.mem.trim(u8, t1, " \t\r\n");
                        const old_path = self.sidebar_target_path.items;
                        if (new_name.len > 0 and old_path.len > 0 and !std.mem.eql(u8, new_name, baseName(old_path))) {
                            const parent = std.fs.path.dirname(old_path) orelse "";
                            const new_path_res = if (parent.len > 0)
                                std.fs.path.join(self.gpa, &.{ parent, new_name })
                            else
                                self.gpa.dupe(u8, new_name);
                            if (new_path_res) |new_path| {
                                defer self.gpa.free(new_path);
                                if (platform.c.sweep_rename_path(old_path.ptr, old_path.len, new_path.ptr, new_path.len)) {
                                    for (self.docs.items) |d| {
                                        if (d.path) |dp| {
                                            if (std.ascii.eqlIgnoreCase(dp, old_path)) {
                                                self.setDocumentPath(d, new_path) catch {};
                                            } else if (self.sidebar_target_is_dir and dp.len > old_path.len and (dp[old_path.len] == '\\' or dp[old_path.len] == '/') and std.ascii.eqlIgnoreCase(dp[0..old_path.len], old_path)) {
                                                if (std.fmt.allocPrint(self.gpa, "{s}{s}", .{ new_path, dp[old_path.len..] })) |updated| {
                                                    defer self.gpa.free(updated);
                                                    self.setDocumentPath(d, updated) catch {};
                                                } else |_| {}
                                            }
                                        }
                                    }
                                    self.updateWindowTitle();
                                    self.refreshFileTree(null) catch {};
                                    self.showToast(platform.c.SWEEP_NOTICE_SUCCESS, "Renamed", new_name);
                                } else {
                                    self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Rename Failed", new_name);
                                }
                            } else |_| {}
                        }
                    },
                    else => {},
                }
                platform.c.sweep_window_invalidate();
            },
            platform.c.SWEEP_DIALOG_EV_SETTINGS => {
                const font_end = std.mem.indexOfScalar(u8, &us.font_family, 0) orelse us.font_family.len;
                const new_fam = us.font_family[0..font_end];
                const font_changed = !std.mem.eql(u8, new_fam, self.settings.fontFamilySlice()) or
                    us.editor_font_size != self.settings.editor_font_size or
                    us.terminal_font_size != self.settings.terminal_font_size;

                self.settings.editor_font_size = @intCast(std.math.clamp(us.editor_font_size, 9, 32));
                self.settings.terminal_font_size = @intCast(std.math.clamp(us.terminal_font_size, 9, 32));
                const new_tab_size: u8 = @intCast(std.math.clamp(us.tab_size, 2, 8));
                const prev_shown_tab_size: u8 = if (self.activeEditorDoc()) |d| d.tab_size else self.settings.tab_size;
                if (new_tab_size != prev_shown_tab_size) {
                    self.tab_size_overridden = true;
                    self.settings.tab_size = new_tab_size;
                } else if (self.tab_size_overridden) {
                    self.settings.tab_size = new_tab_size;
                }
                self.settings.insert_spaces = us.insert_spaces;
                self.settings.show_line_numbers = us.show_line_numbers;
                self.settings.highlight_active_line = us.highlight_active_line;
                self.settings.cursor_blink = us.cursor_blink;
                if (self.settings.transparent_background != us.transparent_background) {
                    self.settings.transparent_background = us.transparent_background;
                    platform.c.sweep_window_set_transparent_background(us.transparent_background);
                }
                self.settings.setFontFamily(new_fam);
                const new_theme: theme.Choice = switch (us.theme_mode) {
                    0 => .dark,
                    1 => .light,
                    else => .auto,
                };
                if (new_theme != self.settings.theme) {
                    if (new_theme == .auto) self.refreshSystemAppearance();
                    self.saveThemeChoice(new_theme);
                }

                for (self.docs.items) |d| {
                    d.tab_size = self.effectiveTabSize(d.language);
                    d.insert_spaces = self.settings.insert_spaces;
                    d.auto_closing_brackets = self.settings.auto_closing_brackets;
                    d.auto_indent = self.settings.auto_indent;
                }
                self.syncPlatformThemeAndMetrics();
                if (font_changed) self.applyFontSettings() else self.layoutWorkspace();
                self.resetCursorBlink();
                platform.c.sweep_window_invalidate();
            },
            platform.c.SWEEP_DIALOG_EV_FIND_NEXT,
            platform.c.SWEEP_DIALOG_EV_FIND_PREV,
            platform.c.SWEEP_DIALOG_EV_FIND_OPTIONS,
            => {
                const doc = self.activeEditorDoc() orelse return;
                if (ev == platform.c.SWEEP_DIALOG_EV_FIND_OPTIONS) {
                    doc.search.options.case_sensitive = (value & 1) != 0;
                    doc.search.options.whole_word = (value & 2) != 0;
                }
                doc.search.setQuery(self.gpa, t1) catch {};
                doc.search.findAll(self.gpa, &doc.table, doc.cursors.primarySelection().head) catch {};
                const match_opt = if (ev == platform.c.SWEEP_DIALOG_EV_FIND_PREV)
                    doc.search.prevMatch()
                else if (ev == platform.c.SWEEP_DIALOG_EV_FIND_NEXT)
                    doc.search.nextMatch()
                else if (doc.search.active_match) |idx|
                    doc.search.matches.items[idx]
                else
                    null;

                if (match_opt) |mr| {
                    self.rememberCursor(doc);
                    doc.cursors.setSingle(self.gpa, .{ .anchor = mr.start, .head = mr.end }) catch {};
                    if (self.panes.focusedLeaf()) |l| self.ensureCaretVisible(doc, l);
                }
                const cur: u32 = if (doc.search.active_match) |idx| @intCast(idx + 1) else 0;
                platform.c.sweep_dialog_update_match_status(cur, @intCast(doc.search.matches.items.len));
                platform.c.sweep_window_invalidate();
            },
            platform.c.SWEEP_DIALOG_EV_FIND_SELECT_ALL => {
                self.active_dialog = .none;
                const doc = self.focusedEditorDocument() orelse return;
                doc.search.setQuery(self.gpa, t1) catch return;
                self.selectFindMatches(doc);
            },
            platform.c.SWEEP_DIALOG_EV_REPLACE, platform.c.SWEEP_DIALOG_EV_REPLACE_ALL => {
                const doc = self.activeEditorDoc() orelse return;
                self.replace_query.clearRetainingCapacity();
                self.replace_query.appendSlice(self.gpa, t2) catch {};
                doc.search.setQuery(self.gpa, t1) catch {};
                if (doc.search.matches.items.len == 0) {
                    doc.search.findAll(self.gpa, &doc.table, 0) catch {};
                }
                const now = platform.tickMs();
                const revision = doc.table.revision;
                if (ev == platform.c.SWEEP_DIALOG_EV_REPLACE) {
                    _ = doc.replaceCurrent(self.gpa, t2, now) catch false;
                } else {
                    _ = doc.replaceAll(self.gpa, t2, now) catch 0;
                }
                if (doc.table.revision != revision) self.markDocChanged(doc);
                const cur: u32 = if (doc.search.active_match) |idx| @intCast(idx + 1) else 0;
                platform.c.sweep_dialog_update_match_status(cur, @intCast(doc.search.matches.items.len));
                self.updateWindowTitle();
                platform.c.sweep_window_invalidate();
            },
            platform.c.SWEEP_DIALOG_EV_SAVE_CLOSE, platform.c.SWEEP_DIALOG_EV_DISCARD_CLOSE => {
                const was_delete = self.active_dialog == .sidebar_confirm_delete;
                self.active_dialog = .none;
                if (was_delete and ev == platform.c.SWEEP_DIALOG_EV_SAVE_CLOSE) {
                    const target = self.sidebar_target_path.items;
                    if (target.len > 0) {
                        if (platform.c.sweep_delete_path(target.ptr, target.len)) {
                            var i: usize = self.docs.items.len;
                            while (i > 0) {
                                i -= 1;
                                const d = self.docs.items[i];
                                if (d.path) |dp| {
                                    const match = std.ascii.eqlIgnoreCase(dp, target) or
                                        (self.sidebar_target_is_dir and dp.len > target.len and (dp[target.len] == '\\' or dp[target.len] == '/') and std.ascii.eqlIgnoreCase(dp[0..target.len], target));
                                    if (match and !d.isDirty()) {
                                        self.closeDocById(d.id, true) catch {};
                                    }
                                }
                            }
                            self.refreshFileTree(null) catch {};
                            self.showToast(platform.c.SWEEP_NOTICE_SUCCESS, "Deleted", baseName(target));
                        } else {
                            self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Delete Failed", baseName(target));
                        }
                    }
                    platform.c.sweep_window_invalidate();
                    return;
                }
                if (self.pending_close_doc_id) |did| {
                    self.pending_close_doc_id = null;
                    if (ev == platform.c.SWEEP_DIALOG_EV_SAVE_CLOSE) {
                        if (self.findDoc(did)) |doc| {
                            const after: format_save.After = if (self.pending_quit_after_close) .quit else .close_tab;
                            self.pending_quit_after_close = false;
                            self.saveDocument(doc, false, after);
                            return;
                        }
                    } else if (self.pending_quit_after_close) {
                        self.quit_discarded.append(self.gpa, did) catch {
                            self.pending_quit_after_close = false;
                            self.cancelQuitDiscards();
                            return;
                        };
                        if (self.findSaveJob(did)) |job| job.discarded = true;
                    }
                    if (!self.pending_quit_after_close) self.closeDocById(did, true) catch {};
                }
                if (self.pending_quit_after_close) {
                    self.pending_quit_after_close = false;
                    platform.c.sweep_window_close();
                }
            },
            else => {},
        }
    }
};

fn baseName(path: []const u8) []const u8 {
    var i = path.len;
    while (i > 0) : (i -= 1) {
        if (path[i - 1] == '/' or path[i - 1] == '\\') return path[i..];
    }
    return path;
}

fn digitCount(n_in: usize) usize {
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
