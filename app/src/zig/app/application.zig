const std = @import("std");
const platform = @import("../windows/platform.zig");
const file_tree = @import("../workspace/file_tree.zig");
const pane_tree = @import("../workspace/pane_tree.zig");
const ghostty_api = @import("../terminal/ghostty_api.zig");
const term_sess = @import("../terminal/terminal_session.zig");
const motion = @import("motion.zig");
const config_mod = @import("config.zig");

pub const state = @import("state.zig");
pub const App = state.App;
const Document = @import("../editor/document.zig").Document;

const lifecycle_startup = @import("lifecycle/startup.zig");
const lifecycle_workspace = @import("lifecycle/workspace.zig");
const lifecycle_save = @import("lifecycle/save.zig");
const lifecycle_reload = @import("lifecycle/reload.zig");
const lifecycle_terminal = @import("lifecycle/terminal.zig");
const ui_layout = @import("ui/layout.zig");
const ui_dialogs = @import("ui/dialogs.zig");
const ui_project_search = @import("ui/project_search.zig");
const ui_commands = @import("ui/commands.zig");
const ui_lsp = @import("ui/lsp_bridge.zig");
const render_frame = @import("render/frame.zig");
const input_keyboard = @import("input/keyboard.zig");
const input_pointer = @import("input/pointer.zig");

pub fn init(gpa: std.mem.Allocator) !*App {
    const app = try gpa.create(App);
    errdefer gpa.destroy(app);

    var panes = try pane_tree.PaneTree.initEditor(gpa, null);
    errdefer panes.deinit(gpa);

    app.* = .{
        .gpa = gpa,
        .docs = .empty,
        .terminals = .empty,
        .panes = panes,
        .tree = file_tree.FileTree.init(),
        .settings = .{},
        .ghostty = null,
        .ghostty_attempted = false,
    };
    app.sidebar_anim_width = if (app.settings.show_sidebar) app.settings.sidebar_width else 0;
    return app;
}

pub fn deinit(app: *App) void {
    if (app.workspace_index) |job| job.cancel();
    app.file_reload.deinit(app.gpa);
    app.quick_open_query.deinit(app.gpa);
    app.project_search.deinit(app.gpa);
    while (app.save_jobs) |job| {
        app.save_jobs = job.next;
        job.thread.join();
        job.destroy(app.gpa);
    }
    app.lsp.deinit(app.gpa);
    app.css_frameworks.deinit(app.gpa);
    app.navigation_history.deinit(app.gpa);
    app.trust.deinit(app.gpa);
    app.quit_discarded.deinit(app.gpa);
    app.obsolete_recovery.deinit(app.gpa);
    if (app.session_lock) |lock| platform.c.sweep_unlock_session(lock);
    ui_dialogs.clearDialogBuffers(app);
    app.dialog_items.deinit(app.gpa);
    app.line_buf.deinit(app.gpa);
    app.tab_expand_buf.deinit(app.gpa);
    app.tokens_buf.deinit(app.gpa);
    app.render_leaves.deinit(app.gpa);
    app.search_query.deinit(app.gpa);
    app.replace_query.deinit(app.gpa);
    app.sidebar_target_path.deinit(app.gpa);
    for (app.sidebar_delete_targets.items) |t| app.gpa.free(t.path);
    app.sidebar_delete_targets.deinit(app.gpa);
    for (app.deleted_batches.items) |*b| b.deinit(app.gpa);
    app.deleted_batches.deinit(app.gpa);
    app.sidebar_selection.deinit(app.gpa);
    app.sidebar_inline_buf.deinit(app.gpa);

    for (app.terminals.items) |t| {
        t.deinit(app.gpa);
        app.gpa.destroy(t);
    }
    app.terminals.deinit(app.gpa);
    app.custom_shells.deinit(app.gpa);
    app.ui_shells.deinit(app.gpa);
    platform.c.sweep_pty_drain_closed();

    for (app.docs.items) |d| {
        d.deinit(app.gpa);
        app.gpa.destroy(d);
    }
    app.docs.deinit(app.gpa);

    app.panes.deinit(app.gpa);
    app.tree.deinit(app.gpa);
    app.gpa.destroy(app);
}

pub fn run(app: *App, smoke_test: bool) !i32 {
    const cfg = if (smoke_test) config_mod.Config{} else lifecycle_startup.loadConfig(app.gpa) catch blk: {
        app.config_failed = true;
        break :blk config_mod.Config{};
    };
    app.settings = cfg.editor;
    if (app.settings.word_wrap != .off) app.word_wrap_on_mode = app.settings.word_wrap;
    // The last choice made in the app overrides the Lua startup default.
    if (!smoke_test) {
        switch (platform.c.sweep_theme_preference()) {
            0 => app.settings.theme = .dark,
            1 => app.settings.theme = .light,
            2 => app.settings.theme = .auto,
            else => {},
        }
        ui_layout.refreshSystemAppearance(app);
    }
    app.custom_shells = cfg.custom_shells;
    app.tab_size_overridden = !smoke_test and cfg.tab_size_set;
    app.restore_session = !smoke_test and cfg.restore_session;
    app.lsp_enabled = !smoke_test and cfg.lsp_enabled;
    app.lsp.workspace_tools = cfg.workspace_tools;
    app.lsp.setSearchPaths(cfg.lspSearchPaths());
    app.trust.loaded = smoke_test;
    app.lsp.trust = &app.trust;
    const show_sidebar = app.settings.show_sidebar;
    const load_in_background = !smoke_test and (app.restore_session or platform.c.sweep_get_args_count() > 1);
    if (!load_in_background) try lifecycle_startup.loadStartupState(app, show_sidebar, smoke_test);
    if (smoke_test) {
        const api = lifecycle_terminal.ensureGhostty(app) orelse return error.TerminalUnavailable;
        try term_sess.smokeTestLinks(app.gpa, api, ui_layout.currentAppearance(app).terminal);
        try term_sess.smokeTestSelectionAndPaste(app.gpa, api, ui_layout.currentAppearance(app).terminal);
    }

    const callbacks = platform.WindowCallbacks{
        .context = app,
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
        .settings_shells = lifecycle_terminal.onSettingsShells,
        .settings_set_default_shell = lifecycle_terminal.onSettingsSetDefaultShell,
        .settings_toggle_shell = lifecycle_terminal.onSettingsToggleShell,
        .await_startup_state = if (load_in_background) lifecycle_startup.onAwaitStartupState else null,
        .workspace_index_wake = lifecycle_workspace.onWorkspaceIndexWake,
        .project_search_done = ui_project_search.onWake,
        .workspace_changed = lifecycle_workspace.onWorkspaceChanged,
        .workspace_trust_prompt = ui_commands.onWorkspaceTrustPrompt,
        .system_theme_changed = ui_layout.onSystemThemeChanged,
        .files_changed = lifecycle_reload.onFilesChanged,
        .file_reload_done = lifecycle_reload.onReloadDone,
        .window_activated = lifecycle_reload.onWindowActivated,
        .smoke_test_file_changes = if (smoke_test) onSmokeTestFileChanges else null,
    };

    platform.c.sweep_window_set_transparent_background(app.settings.transparent_background);
    platform.c.sweep_window_set_mouse_hide_while_typing(app.settings.mouse_hide_while_typing);
    ui_layout.syncPlatformThemeAndMetrics(app);
    ui_layout.applyFontSettings(app);
    if (load_in_background) {
        // Only the worker owns the workspace until Win32 finishes setting up
        // the renderer. No App input or paint callbacks run before the join.
        app.startup_thread = std.Thread.spawn(.{}, lifecycle_startup.loadStartupWorker, .{ app, show_sidebar }) catch blk: {
            try lifecycle_startup.loadStartupState(app, show_sidebar, false);
            break :blk null;
        };
    }
    defer lifecycle_startup.joinStartup(app);
    return platform.c.sweep_window_run(callbacks, smoke_test);
}

fn onSmokeTestFileChanges(ctx: ?*anyopaque, path_ptr: [*c]const u8, len: usize) callconv(.c) bool {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    smokeTestFileChanges(app, path_ptr[0..len]) catch |err| {
        std.log.err("file change smoke test: {s}", .{@errorName(err)});
        return false;
    };
    smokeTestWrap(app) catch |err| {
        std.log.err("word wrap smoke test: {s}", .{@errorName(err)});
        return false;
    };
    ui_project_search.smokeTest(app, path_ptr[0..len]) catch |err| {
        std.log.err("project search smoke test: {s}", .{@errorName(err)});
        return false;
    };
    return true;
}

extern "kernel32" fn MoveFileExW(from: [*:0]const u16, to: [*:0]const u16, flags: u32) callconv(.winapi) i32;
extern "kernel32" fn DeleteFileW(path: [*:0]const u16) callconv(.winapi) i32;

fn smokeTestFileChanges(app: *App, path: []const u8) !void {
    try platform.writeFile(path, "before\nsecond\n");
    try lifecycle_workspace.openFile(app, path);
    const doc = app.activeEditorDoc() orelse return error.NoEditorDocument;
    if (!smokeDocEquals(doc, "before\nsecond\n")) return error.OpenDidNotLoadFile;
    try doc.cursors.setSingle(app.gpa, .caret(8));
    try platform.writeFile(path, "updated\nsecond\n");
    try smokeWaitForFileText(doc, "updated\nsecond\n");
    if (app.activeEditorDoc() != doc or doc.isDirty() or doc.cursors.primarySelection().head != 9) return error.ReloadChangedEditorState;
    try platform.writeFile(path, "changed\nsecond\n");
    try smokeWaitForFileText(doc, "changed\nsecond\n");

    const replacement = try std.mem.concat(app.gpa, u8, &.{ path, ".swap" });
    defer app.gpa.free(replacement);
    const replacement_w = try std.unicode.utf8ToUtf16LeAllocZ(app.gpa, replacement);
    defer app.gpa.free(replacement_w);
    const path_w = try std.unicode.utf8ToUtf16LeAllocZ(app.gpa, path);
    defer app.gpa.free(path_w);
    defer _ = DeleteFileW(replacement_w);
    try platform.writeFile(replacement, "replaced\n");
    if (MoveFileExW(replacement_w, path_w, 1) == 0) return error.AtomicReplaceFailed;
    try smokeWaitForFileText(doc, "replaced\n");

    try doc.insertText(app.gpa, "unsaved ", platform.tickMs());
    const local = try doc.exportBytes(app.gpa);
    defer app.gpa.free(local);
    try platform.writeFile(path, "external while dirty\n");
    const deadline = platform.tickMs() + 3000;
    while (!doc.disk_conflict) {
        if (platform.tickMs() >= deadline) return error.DirtyEditConflictNotDetected;
        platform.c.sweep_window_smoke_pump();
    }
    if (!doc.isDirty() or !smokeDocEquals(doc, local)) return error.UnsavedChangesLost;
    lifecycle_save.saveDocument(app, doc, false, .none);
    const disk = try platform.readFileAlloc(app.gpa, path, .text);
    defer app.gpa.free(disk);
    if (!std.mem.eql(u8, disk, "external while dirty\n")) return error.ExternalChangesOverwritten;
    ui_commands.executeCommand(app, .undo);
    try smokeWaitForFileText(doc, "external while dirty\n");
    if (doc.isDirty() or doc.disk_conflict) return error.ConflictNotClearedByReload;

    try doc.insertText(app.gpa, "saved ", platform.tickMs());
    const revision = doc.table.revision;
    lifecycle_save.saveDocument(app, doc, false, .none);
    if (doc.isDirty()) return error.SaveFailed;
    const settle = platform.tickMs() + 300;
    while (platform.tickMs() < settle or app.file_reload.job != null) {
        if (platform.tickMs() > settle + 3000) return error.ReloadJobDidNotFinish;
        platform.c.sweep_window_smoke_pump();
    }
    if (doc.disk_conflict or doc.table.revision != revision) return error.OwnSaveTriggeredReload;

    if (DeleteFileW(path_w) == 0) return error.DeleteFailed;
    const deletion_deadline = platform.tickMs() + 3000;
    while (!doc.disk_conflict) {
        if (platform.tickMs() >= deletion_deadline) return error.DeletionNotDetected;
        platform.c.sweep_window_smoke_pump();
    }
    if (doc.table.revision != revision or doc.isDirty()) return error.DeletionChangedBuffer;
    try platform.writeFile(path, "recreated\n");
    try smokeWaitForFileText(doc, "recreated\n");
    if (doc.disk_conflict) return error.RecreatedFileStillConflicted;
}

fn smokeTestWrap(app: *App) !void {
    const literal: [800]u8 = @splat('x');
    const source = "const value = \"" ++ literal ++ "\";\nconst next = 1;";
    const doc = try lifecycle_workspace.newScratchDoc(app);
    doc.language = .zig;
    try doc.insertText(app.gpa, source, platform.tickMs());
    doc.markSaved();
    const revision = doc.table.revision;
    const pane = app.panes.focusedLeaf() orelse return error.NoEditorPane;
    const viewport = ui_layout.editorViewportRect(app, pane);
    const view = ui_layout.editorView(app, doc, viewport);
    if (view.rows.count() <= 2 or doc.lineCount() != 2) return error.NoSoftWrap;
    const continuation = view.rows.rowAt(1);
    if (!continuation.continuation or continuation.line != 0) return error.WrapLostLogicalLine;
    const offset = continuation.start + 3;
    const p = view.pointAt(offset, app.gpa, &app.line_buf);
    const hit = view.offsetAt(p.x, p.y + view.cell_h * 0.5, app.gpa, &app.line_buf);
    if (hit != offset) return error.WrappedHitTestMismatch;
    try doc.cursors.setSingle(app.gpa, .caret(hit));
    if (!input_keyboard.onKey(app, 0x28, 0, platform.c.SWEEP_MOD_SHIFT, true)) return error.WrapKeyNotHandled;
    const selection = doc.cursors.primarySelection();
    if (selection.anchor != offset or view.rows.rowForOffset(selection.head).index != 2) return error.WrappedVerticalSelectionMismatch;

    if (!input_keyboard.onKey(app, 'Z', 0, platform.c.SWEEP_MOD_ALT, true)) return error.WrapKeyNotHandled;
    if (ui_layout.editorView(app, doc, viewport).rows.count() != 2) return error.WrapToggleFailed;
    if (!input_keyboard.onKey(app, 'Z', 0, platform.c.SWEEP_MOD_ALT, true)) return error.WrapKeyNotHandled;
    const wide_count = ui_layout.editorView(app, doc, viewport).rows.count();
    const narrower = ui_layout.editorView(app, doc, .{ .x = viewport.x, .y = viewport.y, .width = viewport.width * 0.5, .height = viewport.height });
    if (narrower.rows.count() <= wide_count) return error.WrapDidNotReflow;
    if (doc.table.revision != revision or doc.isDirty() or !smokeDocEquals(doc, source)) return error.WrapMutatedDocument;
}

fn smokeDocEquals(doc: *const Document, expected: []const u8) bool {
    const bytes = doc.exportBytes(std.heap.c_allocator) catch return false;
    defer std.heap.c_allocator.free(bytes);
    return std.mem.eql(u8, bytes, expected);
}

fn smokeWaitForFileText(doc: *const Document, expected: []const u8) !void {
    const deadline = platform.tickMs() + 3000;
    while (!smokeDocEquals(doc, expected)) {
        if (platform.tickMs() >= deadline) return error.ExternalEditNotReloaded;
        platform.c.sweep_window_smoke_pump();
    }
}

fn onResize(ctx: ?*anyopaque, w: f32, h: f32, dpi: f32, ew: f32, eh: f32, tw: f32, th: f32) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    input_pointer.onCancelInput(ctx);
    app.client_w = w;
    app.client_h = h;
    app.dpi = dpi;
    app.ed_cell_w = ew;
    app.ed_cell_h = eh;
    app.term_cell_w = tw;
    app.term_cell_h = th;
    if (app.initial_layout_pending) {
        lifecycle_startup.finishInitialLayout(app);
    } else {
        ui_layout.layoutWorkspace(app);
    }
}

fn onPaint(ctx: ?*anyopaque) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    render_frame.render(app);
}

fn onTick(ctx: ?*anyopaque) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    const now = platform.tickMs();
    const now_ms = platform.timeMs();
    const raw_dt = if (app.last_tick_ms_f > 0) now_ms - app.last_tick_ms_f else 16.0;
    const dt_ms: f32 = @floatCast(std.math.clamp(raw_dt, 1.0, 50.0));
    const dt_s: f32 = dt_ms * 0.001;
    const anim_on = platform.c.sweep_animations_enabled();
    var any_anim = false;

    for (app.docs.items) |doc| {
        if (!anim_on) {
            doc.scroll_y = doc.target_scroll_y;
            doc.scroll_x = doc.target_scroll_x;
        } else {
            if (motion.expSmooth(&doc.scroll_y, doc.target_scroll_y, dt_ms, 28.0, 0.35)) any_anim = true;
            if (motion.expSmooth(&doc.scroll_x, doc.target_scroll_x, dt_ms, 28.0, 0.35)) any_anim = true;
        }
    }
    if (!anim_on) {
        app.sidebar_scroll = app.target_sidebar_scroll;
    } else if (motion.expSmooth(&app.sidebar_scroll, app.target_sidebar_scroll, dt_ms, 26.0, 0.35)) {
        any_anim = true;
    }

    if (app.sidebar_anim_active) {
        const target: f32 = if (app.settings.show_sidebar) app.settings.sidebar_width else 0.0;
        if (!anim_on) {
            app.sidebar_spring.snap(target);
            app.sidebar_anim_width = target;
            app.sidebar_anim_active = false;
            ui_layout.layoutWorkspaceImpl(app, true);
        } else {
            // Closing is quicker than opening: the user is dismissing it, not waiting to read it.
            const response: f32 = if (app.settings.show_sidebar) 0.2 else 0.15;
            const moving = app.sidebar_spring.step(target, response, dt_s, 0.35);
            app.sidebar_anim_width = @max(app.sidebar_spring.pos, 0.0);
            if (!moving) {
                app.sidebar_anim_width = target;
                app.sidebar_anim_active = false;
                ui_layout.layoutWorkspaceImpl(app, true);
            } else {
                ui_layout.layoutWorkspaceImpl(app, false);
                any_anim = true;
            }
        }
    }

    if (app.tab_bar.tick(dt_s, anim_on)) any_anim = true;
    if (app.tab_bar.tickPath(dt_ms, anim_on)) any_anim = true;
    if (app.scrollbars.tick(now)) any_anim = true;
    if (app.context_menu.isAnimating(now_ms, anim_on)) any_anim = true;

    if (app.completion_was_open and anim_on and now_ms - app.completion_opened_ms < 135.0) any_anim = true;

    if (app.pane_focus_t < 1.0) {
        if (!anim_on) {
            app.pane_focus_t = 1.0;
        } else {
            app.pane_focus_t = @min(1.0, app.pane_focus_t + dt_ms / 130.0);
            if (app.pane_focus_t < 1.0) any_anim = true;
        }
    }

    if (app.hovered_sidebar_row != null and app.sidebar_hover_alpha < 1.0) {
        if (!anim_on) {
            app.sidebar_hover_alpha = 1.0;
        } else {
            app.sidebar_hover_alpha = @min(1.0, app.sidebar_hover_alpha + dt_ms / 120.0);
            if (app.sidebar_hover_alpha < 1.0) any_anim = true;
        }
    }

    if (app.last_toggled_dir_idx != null) {
        if (anim_on and (now_ms - app.dir_expand_start_ms) < 140.0) {
            any_anim = true;
        } else {
            app.last_toggled_dir_idx = null;
        }
    }

    if (app.selecting_terminal_pane) |pid| {
        if (app.panes.findLeaf(pid)) |leaf| {
            if (leaf.kind == .terminal) {
                if (app.findTerminal(leaf.terminal_id orelse 0)) |term| {
                    const dir = term.autoscrollDirection();
                    if (dir != ghostty_api.c.GHOSTTY_SELECTION_GESTURE_AUTOSCROLL_NONE) {
                        any_anim = true;
                        if (now - app.terminal_autoscroll_last_ms >= 40) {
                            app.terminal_autoscroll_last_ms = now;
                            if (lifecycle_terminal.terminalCellAt(app, leaf, term, app.terminal_drag_x, app.terminal_drag_y, true)) |pos| {
                                const screen_h: u32 = @intFromFloat(@max(1.0, leaf.bounds.height * (app.dpi / 96.0)));
                                const pad_left: u32 = @intFromFloat(@max(0.0, state.terminal_pad_x * (app.dpi / 96.0)));
                                if (term.autoscrollSelectionTick(pos.col, pos.row, pos.local_x, pos.local_y, app.terminal_drag_alt, screen_h, pad_left)) {
                                    platform.c.sweep_window_invalidate();
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // Don't advance a new animation by time spent idle between ticks.
    app.last_tick_ms_f = if (any_anim) now_ms else 0;
    if (any_anim) {
        platform.c.sweep_window_request_animation_frame();
    } else if (app.scrollbars.nextFadeWakeMs(now) != null) {
        ui_lsp.rescheduleLspWake(app);
    }
}

fn onCursorWake(ctx: ?*anyopaque) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (app.settings.cursor_blink and platform.c.sweep_window_is_active()) {
        app.cursor_visible = !app.cursor_visible;
        platform.c.sweep_window_schedule_cursor_wake(530);
        platform.c.sweep_window_invalidate();
    } else {
        app.cursor_visible = true;
    }
}

fn onCloseRequested(ctx: ?*anyopaque) callconv(.c) bool {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (app.pending_quit_after_close and app.pending_close_doc_id != null) return false;
    var next = app.save_jobs;
    while (next) |job| : (next = job.next) {
        if (job.after == .quit) return false;
    }
    // Finish user-requested saves before taking the final workspace snapshot.
    next = app.save_jobs;
    while (next) |job| : (next = job.next) {
        if (!job.save_requested or job.discarded or app.findDoc(job.doc_id) == null) continue;
        job.after = .quit;
        return false;
    }
    if (app.session_lock != null and !app.session_restore_failed) {
        if (lifecycle_startup.rememberSession(app)) |_| {
            return true;
        } else |err| {
            std.log.warn("could not save Sweep session: {s}", .{@errorName(err)});
        }
    }
    // If hot exit cannot make unsaved text durable, don't exit without asking.
    for (app.docs.items) |doc| {
        if (doc.isDirty() and std.mem.indexOfScalar(u32, app.quit_discarded.items, doc.id) == null) {
            app.pending_close_doc_id = doc.id;
            app.pending_quit_after_close = true;
            ui_dialogs.openConfirmCloseDialog(app, doc.display_name);
            return false;
        }
    }
    return true;
}
