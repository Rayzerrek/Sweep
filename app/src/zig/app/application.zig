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
const file_index = @import("file_index.zig");
const format_save = @import("format_save.zig");
const workspace_trust = @import("workspace_trust.zig");

const lifecycle_startup = @import("lifecycle/startup.zig");
const lifecycle_workspace = @import("lifecycle/workspace.zig");
const lifecycle_save = @import("lifecycle/save.zig");
const lifecycle_terminal = @import("lifecycle/terminal.zig");
const ui_layout = @import("ui/layout.zig");
const ui_dialogs = @import("ui/dialogs.zig");
const ui_sidebar = @import("ui/sidebar.zig");
const ui_menus = @import("ui/menus.zig");
const ui_commands = @import("ui/commands.zig");
const ui_lsp = @import("ui/lsp_bridge.zig");
const render_frame = @import("render/frame.zig");
const input_keyboard = @import("input/keyboard.zig");
const input_pointer = @import("input/pointer.zig");

const Document = doc_mod.Document;
const Settings = settings_mod.Settings;
const CommandId = commands.CommandId;
const FileTree = file_tree.FileTree;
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

    pub fn run(self: *App, smoke_test: bool) !i32 {
        const cfg = if (smoke_test) config_mod.Config{} else lifecycle_startup.loadConfig(self.gpa) catch blk: {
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
        if (!load_in_background) try lifecycle_startup.loadStartupState(self, show_sidebar, smoke_test);
        if (smoke_test) {
            const api = lifecycle_terminal.ensureGhostty(self) orelse return error.TerminalUnavailable;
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
            .pty_output = lifecycle_terminal.onPtyOutput,
            .pty_exited = lifecycle_terminal.onPtyExited,
            .pty_started = lifecycle_terminal.onPtyStarted,
            .lsp_message = ui_lsp.onLspMessage,
            .lsp_wake = ui_lsp.onLspWake,
            .formatter_done = lifecycle_save.onFormatterDone,
            .tick = onTick,
            .cursor_wake = onCursorWake,
            .session_wake = lifecycle_startup.onSessionWake,
            .close_requested = onCloseRequested,
            .dialog_event = ui_dialogs.onDialogEvent,
            .settings_add_shell = lifecycle_terminal.onSettingsAddShell,
            .await_startup_state = if (load_in_background) lifecycle_startup.onAwaitStartupState else null,
            .workspace_index_wake = lifecycle_workspace.onWorkspaceIndexWake,
            .workspace_changed = lifecycle_workspace.onWorkspaceChanged,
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
            self.startup_thread = std.Thread.spawn(.{}, lifecycle_startup.loadStartupWorker, .{ self, show_sidebar }) catch blk: {
                try lifecycle_startup.loadStartupState(self, show_sidebar, false);
                break :blk null;
            };
        }
        defer lifecycle_startup.joinStartup(self);
        return platform.c.sweep_window_run(callbacks, smoke_test);
    }

    // ---- Core state accessors ----
    pub fn findDoc(self: *const App, doc_id: u32) ?*Document {
        for (self.docs.items) |d| {
            if (d.id == doc_id) return d;
        }
        return null;
    }

    pub fn findDocByPath(self: *const App, path: []const u8) ?*Document {
        for (self.docs.items) |doc| {
            if (std.ascii.eqlIgnoreCase(doc.path orelse continue, path)) return doc;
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

    // ---- Core window loop callbacks ----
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
            lifecycle_startup.finishInitialLayout(self);
        } else {
            self.layoutWorkspace();
        }
    }

    fn onPaint(ctx: ?*anyopaque) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        render_frame.render(self);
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
            if (lifecycle_startup.rememberSession(self)) |_| {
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

    // ---- Subsystem delegates ----
    pub fn ensureDocLoaded(self: *App, doc: *Document) bool {
        return lifecycle_startup.ensureDocLoaded(self, doc);
    }
    pub fn firstUsableDoc(self: *App) ?*Document {
        return lifecycle_startup.firstUsableDoc(self);
    }
    pub fn flushSession(self: *App) bool {
        return lifecycle_startup.flushSession(self);
    }
    pub fn scheduleSession(self: *App) void {
        lifecycle_startup.scheduleSession(self);
    }

    pub fn effectiveTabSize(self: *const App, lang: syntax.Language) u8 {
        return lifecycle_workspace.effectiveTabSize(self, lang);
    }
    pub fn newScratchDoc(self: *App) !*Document {
        return lifecycle_workspace.newScratchDoc(self);
    }
    pub fn openFile(self: *App, path: []const u8) !void {
        return lifecycle_workspace.openFile(self, path);
    }
    pub fn openFolder(self: *App, dir_path: []const u8, source: lifecycle_workspace.OpenFolderSource) !void {
        return lifecycle_workspace.openFolder(self, dir_path, source);
    }
    pub fn closeFolder(self: *App) void {
        lifecycle_workspace.closeFolder(self);
    }
    pub fn refreshFileTree(self: *App, extra_expand_rel: ?[]const u8) !void {
        return lifecycle_workspace.refreshFileTree(self, extra_expand_rel);
    }
    pub fn requestWorkspaceRefresh(self: *App, manual: bool) void {
        lifecycle_workspace.requestWorkspaceRefresh(self, manual);
    }
    pub fn resumeWorkspaceIndex(self: *App) void {
        lifecycle_workspace.resumeWorkspaceIndex(self);
    }
    pub fn assignDocToFocusedEditorPane(self: *App, doc_id: u32) void {
        lifecycle_workspace.assignDocToFocusedEditorPane(self, doc_id);
    }
    pub fn setDocumentPath(self: *App, doc: *Document, path: []const u8) !void {
        return lifecycle_workspace.setDocumentPath(self, doc, path);
    }
    pub fn closeDocById(self: *App, doc_id: u32, force: bool) !void {
        return lifecycle_workspace.closeDocById(self, doc_id, force);
    }
    pub fn closeDocsMatching(self: *App, keep_id: u32, mode: CloseMode) void {
        lifecycle_workspace.closeDocsMatching(self, keep_id, mode);
    }

    pub fn saveDocument(self: *App, doc: *Document, force_dialog: bool, after: format_save.After) void {
        lifecycle_save.saveDocument(self, doc, force_dialog, after);
    }
    pub fn formatDocument(self: *App, doc: *Document) void {
        lifecycle_save.formatDocument(self, doc);
    }
    pub fn findSaveJob(self: *const App, doc_id: u32) ?*format_save.Job {
        return lifecycle_save.findSaveJob(self, doc_id);
    }
    pub fn cancelQuitDiscards(self: *App) void {
        lifecycle_save.cancelQuitDiscards(self);
    }

    pub fn toggleTerminal(self: *App) !void {
        return lifecycle_terminal.toggleTerminal(self);
    }
    pub fn customProfiles(self: *const App) []const *const custom_shell.Profile {
        return lifecycle_terminal.customProfiles(self);
    }
    pub fn ensureShellProfilesLoaded(self: *App) void {
        lifecycle_terminal.ensureShellProfilesLoaded(self);
    }
    pub fn shellCatalog(self: *App) *shell_profiles.Catalog {
        return lifecycle_terminal.shellCatalog(self);
    }
    pub fn openNewTerminalSplit(self: *App, requested: ?shell_profiles.Profile) void {
        lifecycle_terminal.openNewTerminalSplit(self, requested);
    }
    pub fn defaultShell(self: *App) ?shell_profiles.Profile {
        return lifecycle_terminal.defaultShell(self);
    }
    pub fn hideTerminalPane(self: *App, pid: u32) void {
        lifecycle_terminal.hideTerminalPane(self, pid);
    }
    pub fn killTerminalPane(self: *App, pid: u32) void {
        lifecycle_terminal.killTerminalPane(self, pid);
    }
    pub fn killFocusedTerminal(self: *App) void {
        lifecycle_terminal.killFocusedTerminal(self);
    }
    pub fn closeFocusedPane(self: *App) void {
        lifecycle_terminal.closeFocusedPane(self);
    }
    pub fn hitTerminalButton(self: *const App, x: f32, y: f32) ?TerminalButtonHit {
        return lifecycle_terminal.hitTerminalButton(self, x, y);
    }
    pub fn terminalButtonAt(pane: *const PaneSlot, x: f32, y: f32) ?TerminalButtonHit {
        return lifecycle_terminal.terminalButtonAt(pane, x, y);
    }
    pub fn setTerminalHover(self: *App, hit: ?TerminalButtonHit) void {
        lifecycle_terminal.setTerminalHover(self, hit);
    }
    pub fn clearTerminalLinkHover(self: *App) void {
        lifecycle_terminal.clearTerminalLinkHover(self);
    }
    pub fn updateTerminalLinkHover(self: *App, pane: ?*const PaneSlot, x: f32, y: f32) ?TerminalLinkHit {
        return lifecycle_terminal.updateTerminalLinkHover(self, pane, x, y);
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
