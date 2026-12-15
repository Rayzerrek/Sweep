const std = @import("std");
const platform = @import("../../windows/platform.zig");
const doc_mod = @import("../../editor/document.zig");
const syntax = @import("../../editor/syntax.zig");
const editorconfig = @import("../../workspace/editorconfig.zig");
const file_tree = @import("../../workspace/file_tree.zig");
const pane_tree = @import("../../workspace/pane_tree.zig");
const file_index = @import("../file_index.zig");
const session_mod = @import("../session.zig");
const app_mod = @import("../state.zig");
const lifecycle_save = @import("save.zig");
const lifecycle_reload = @import("reload.zig");
const lifecycle_startup = @import("startup.zig");
const ui_commands = @import("../ui/commands.zig");
const ui_dialogs = @import("../ui/dialogs.zig");
const ui_layout = @import("../ui/layout.zig");
const ui_lsp = @import("../ui/lsp_bridge.zig");
const ui_sidebar = @import("../ui/sidebar.zig");

const App = app_mod.App;
const Document = doc_mod.Document;
const FileTree = file_tree.FileTree;
const PaneSlot = pane_tree.PaneSlot;
const CloseMode = app_mod.CloseMode;

pub const OpenFolderSource = enum { explicit, restore };

pub fn effectiveTabSize(app: *const App, lang: syntax.Language) u8 {
    return if (app.tab_size_overridden) app.settings.tab_size else lang.defaultTabSize();
}

pub fn applyDocSettings(app: *const App, doc: *Document) void {
    doc.applyIndentSettings(effectiveTabSize(app, doc.language), app.settings.insert_spaces);
    doc.print_width = doc.editorconfig.printWidth(app.settings.print_width);
    doc.auto_closing_brackets = app.settings.auto_closing_brackets;
    doc.auto_indent = app.settings.auto_indent;
}

pub fn resolveDocSettings(app: *const App, doc: *Document) void {
    doc.editorconfig = if (doc.path) |path| blk: {
        var io: std.Io.Threaded = .init_single_threaded;
        defer io.deinit();
        break :blk editorconfig.resolve(app.gpa, io.io(), path);
    } else .{};
    applyDocSettings(app, doc);
}

pub fn readNamedDoc(app: *const App, id: u32, path: []const u8) !Document {
    const bytes = try platform.readFileAlloc(app.gpa, path, .text);
    errdefer app.gpa.free(bytes);
    var doc = try Document.initFromOwnedFileBytes(app.gpa, id, path, bytes);
    doc.disk_digest = session_mod.digest(bytes);
    resolveDocSettings(app, &doc);
    return doc;
}

pub fn reportOpenError(app: *App, err: anyerror) void {
    const message = switch (err) {
        error.UnsupportedTextFile => "Sweep opens UTF-8 text files, not binary files or other encodings.",
        error.FileTooLarge => "The file exceeds the 256 MiB limit.",
        else => @errorName(err),
    };
    if (app.initial_layout_pending) {
        app.startup_open_error = message;
    } else {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Open Failed", message);
    }
}

pub fn newScratchDoc(app: *App) !*Document {
    const id = app.next_doc_id;
    app.next_doc_id += 1;
    var name_buf: [32]u8 = undefined;
    const name = if (id == 1) "untitled" else try std.fmt.bufPrint(&name_buf, "untitled-{d}", .{id});
    const doc = try app.gpa.create(Document);
    errdefer app.gpa.destroy(doc);
    doc.* = try Document.initEmpty(app.gpa, id, name);
    errdefer doc.deinit(app.gpa);
    applyDocSettings(app, doc);
    try app.docs.append(app.gpa, doc);
    assignDocToFocusedEditorPane(app, doc.id);
    if (!app.initial_layout_pending) ui_layout.updateWindowTitle(app);
    return doc;
}

pub fn openFile(app: *App, path: []const u8) !void {
    _ = try openFileDocument(app, path);
}

pub fn openFileDocument(app: *App, path: []const u8) !?*Document {
    // Focus existing tab if already open.
    if (app.findDocByPath(path)) |doc| {
        app.sidebar_focused = false;
        assignDocToFocusedEditorPane(app, doc.id);
        if (!app.initial_layout_pending) {
            ui_layout.updateWindowTitle(app);
            platform.c.sweep_window_invalidate();
        }
        return doc;
    }

    var loaded = readNamedDoc(app, app.next_doc_id, path) catch |err| {
        reportOpenError(app, err);
        return null;
    };
    errdefer loaded.deinit(app.gpa);
    const doc = try app.gpa.create(Document);
    errdefer app.gpa.destroy(doc);
    doc.* = loaded;
    app.next_doc_id += 1;

    // Replace untouched initial empty scratch doc.
    if (app.docs.items.len == 1 and app.panes.root.?.kind == .leaf and
        app.docs.items[0].path == null and !app.docs.items[0].isDirty() and app.docs.items[0].table.totalBytes() == 0)
    {
        const old = app.docs.items[0];
        if (old.recovery_key) |key| app.obsolete_recovery.append(app.gpa, key) catch {};
        old.deinit(app.gpa);
        app.gpa.destroy(old);
        app.docs.items[0] = doc;
    } else {
        try app.docs.append(app.gpa, doc);
    }

    app.sidebar_focused = false;
    assignDocToFocusedEditorPane(app, doc.id);
    lifecycle_reload.attach(app, doc);
    if (!app.initial_layout_pending) {
        ui_layout.updateWindowTitle(app);
        ui_layout.resetCursorBlink(app);
        platform.c.sweep_window_invalidate();
    }
    return doc;
}

fn resetSidebarState(app: *App) void {
    ui_dialogs.closeProjectSearch(app);
    ui_commands.dismissWorkspaceTrustPrompt(app);
    cancelWorkspaceIndex(app);
    if (app.sidebar_inline_kind != .none) ui_sidebar.cancelSidebarInline(app);
    ui_sidebar.clearDeletedPaths(app);
    app.context_menu.close();
    app.pressed_sidebar_btn = null;
    app.last_toggled_dir_idx = null;
    app.hovered_sidebar_row = null;
    app.hovered_sidebar_action = null;
    app.sidebar_selection.clear();
    ui_sidebar.clearSidebarDeleteTargets(app);
    app.sidebar_scroll = 0;
    app.target_sidebar_scroll = 0;
    lifecycle_startup.scheduleSession(app);
}

pub fn openFolder(app: *App, dir_path: []const u8, source: OpenFolderSource) !void {
    if (!app.initial_layout_pending) ui_commands.stopWorkspaceTools(app, null);
    app.workspace_watch_initial_skip = false;
    app.css_frameworks.invalidate();
    try app.tree.setRoot(app.gpa, dir_path);
    const prompt_was_pending = app.trust_prompt_pending;
    resetSidebarState(app);
    app.trust_prompt_pending = source == .explicit;
    defer if (!prompt_was_pending) ui_commands.queueWorkspaceTrustPrompt(app);
    app.workspace_index_initial = true;
    if (!app.initial_layout_pending) {
        ui_layout.startSidebarToggle(app, true);
        platform.c.sweep_window_invalidate();
        if (watchWorkspace(app)) return;
    }
    errdefer app.workspace_index_initial = false;
    app.workspace_index = try file_index.ScanJob.start(app.gpa, app.tree.root_path.?, workspaceIndexTarget(app));
}

pub fn closeFolder(app: *App) void {
    if (app.tree.root_path == null) return;
    app.css_frameworks.invalidate();
    app.trust_prompt_pending = false;
    app.workspace_watch_initial_skip = false;
    _ = platform.c.sweep_window_watch_workspace(null, 0, null);
    ui_commands.stopWorkspaceTools(app, null);
    app.tree.clear(app.gpa);
    resetSidebarState(app);
    app.sidebar_focused = false;
}

pub fn refreshFileTree(app: *App, extra_expand_rel: ?[]const u8) !void {
    const root = app.tree.root_path orelse return;
    var next: FileTree = .init();
    defer next.deinit(app.gpa);
    try next.setRoot(app.gpa, root);
    try file_index.scan(&next, app.gpa, root);
    try installFileTree(app, &next, extra_expand_rel);
    cancelWorkspaceIndex(app);
}

fn installFileTree(app: *App, next: *FileTree, extra_expand_rel: ?[]const u8) !void {
    _ = try next.inheritView(app.gpa, &app.tree, app.sidebar_selection.primary, extra_expand_rel);
    try app.sidebar_selection.remapAfterRefresh(app.gpa, &app.tree, next);
    std.mem.swap(FileTree, &app.tree, next);
    app.hovered_sidebar_row = null;
    app.hovered_sidebar_action = null;
    app.last_toggled_dir_idx = null;
    const scroll_max = ui_layout.sidebarScrollMetrics(app, 0).max_scroll;
    app.sidebar_scroll = @min(app.sidebar_scroll, scroll_max);
    app.target_sidebar_scroll = @min(app.target_sidebar_scroll, scroll_max);
    if (app.active_dialog == .quick_open) ui_dialogs.updateQuickOpenItems(app, app.quick_open_query.items);
    platform.c.sweep_window_invalidate();
}

fn workspaceIndexTarget(app: *const App) ?*anyopaque {
    return if (app.initial_layout_pending) null else platform.c.sweep_window_workspace_index_target();
}

pub fn watchWorkspace(app: *App) bool {
    const root = app.tree.root_path orelse return false;
    return platform.c.sweep_window_watch_workspace(root.ptr, root.len, file_index.changeAffectsIndex);
}

fn cancelWorkspaceIndex(app: *App) void {
    if (app.workspace_index) |job| job.cancel();
    app.workspace_index = null;
    app.workspace_index_initial = false;
    app.workspace_index_manual = false;
    app.workspace_index_pending = .none;
    app.workspace_index_deferred = false;
    app.workspace_watch_initial_skip = false;
    if (!app.initial_layout_pending) platform.c.sweep_window_schedule_workspace_index_wake(false);
}

pub fn onWorkspaceChanged(ctx: ?*anyopaque, rescan: bool) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (app.workspace_watch_initial_skip) {
        app.workspace_watch_initial_skip = false;
        return;
    }
    if (rescan or (app.workspace_index_initial and app.workspace_index == null)) requestWorkspaceRefresh(app, false);
}

pub fn requestWorkspaceRefresh(app: *App, manual: bool) void {
    const root = app.tree.root_path orelse return;
    if (app.workspace_index != null) {
        if (manual or app.workspace_index_pending == .none) app.workspace_index_pending = if (manual) .manual else .automatic;
        return;
    }
    app.workspace_index = file_index.ScanJob.start(app.gpa, root, workspaceIndexTarget(app)) catch {
        if (manual or app.workspace_index_initial) reportWorkspaceIndexError(app);
        if (app.workspace_index_initial) {
            app.workspace_index_initial = false;
            platform.c.sweep_window_invalidate();
        }
        return;
    };
    app.workspace_index_manual = manual;
}

fn reportWorkspaceIndexError(app: *App) void {
    ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Workspace Index", "Could not index the workspace.");
}

fn sidebarUsesTreeIndices(app: *const App) bool {
    return app.sidebar_inline_kind != .none or app.pressed_sidebar_btn != null or app.scrollbars.dragging == .sidebar_v or
        (app.context_menu.is_open and app.context_menu.target_node_idx != null);
}

pub fn resumeWorkspaceIndex(app: *App) void {
    if (!app.workspace_index_deferred or sidebarUsesTreeIndices(app)) return;
    app.workspace_index_deferred = false;
    if (workspaceIndexTarget(app)) |target| platform.c.sweep_window_post_workspace_index_done(target);
}

pub fn onWorkspaceIndexWake(ctx: ?*anyopaque) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    const job = app.workspace_index orelse return;
    if (!job.ready()) return;
    platform.c.sweep_window_schedule_workspace_index_wake(false);
    if (sidebarUsesTreeIndices(app)) {
        app.workspace_index_deferred = true;
        return;
    }

    app.workspace_index = null;
    const initial = app.workspace_index_initial;
    const report_error = initial or app.workspace_index_manual;
    const pending = app.workspace_index_pending;
    app.workspace_index_initial = false;
    app.workspace_index_manual = false;
    app.workspace_index_pending = .none;
    app.workspace_index_deferred = false;
    defer job.release();

    if (job.take()) |tree| {
        var next = tree;
        defer next.deinit(app.gpa);
        if (!app.tree.sameStructure(&next)) installFileTree(app, &next, null) catch {
            if (report_error) reportWorkspaceIndexError(app);
        };
    } else if (report_error) {
        reportWorkspaceIndexError(app);
    }
    if (initial) platform.c.sweep_window_invalidate();
    if (pending != .none) requestWorkspaceRefresh(app, pending == .manual);
}

pub fn assignDocToFocusedEditorPane(app: *App, doc_id: u32) void {
    const doc = app.findDoc(doc_id) orelse return;
    if (!lifecycle_startup.ensureDocLoaded(app, doc)) return;
    defer lifecycle_startup.scheduleSession(app);
    app.editor_chord_deadline = null;
    app.column_selection = null;
    if (!app.initial_layout_pending) ui_lsp.dismissCompletion(app);
    if (app.panes.focusedLeaf()) |leaf| {
        if (leaf.kind == .editor) {
            leaf.active_doc_id = doc_id;
            return;
        }
    }
    app.render_leaves.clearRetainingCapacity();
    app.panes.collectLeaves(app.gpa, &app.render_leaves) catch return;
    for (app.render_leaves.items) |leaf| {
        if (leaf.kind == .editor) {
            leaf.active_doc_id = doc_id;
            app.panes.focused_pane_id = leaf.id;
            return;
        }
    }
}

pub fn setDocumentPath(app: *App, doc: *Document, path: []const u8) !void {
    ui_lsp.dismissCompletion(app);
    app.lsp.forget(app.gpa, doc);
    if (app.lsp_focused_doc == doc.id) app.lsp_focused_doc = null;
    try doc.setFilePath(app.gpa, path);
    doc.disk_generation +%= 1;
    lifecycle_reload.detach(app, doc);
    lifecycle_reload.attach(app, doc);
    if (lifecycle_save.findSaveJob(app, doc.id)) |job| job.repeat_revision = null;
    resolveDocSettings(app, doc);
    lifecycle_startup.scheduleSession(app);
}

pub fn closeDocById(app: *App, doc_id: u32, force: bool) !void {
    const doc = app.findDoc(doc_id) orelse return;
    if (!force) {
        if (lifecycle_save.findSaveJob(app, doc_id)) |job| {
            if (job.after != .none or !doc.isDirty()) {
                if (job.after == .none) job.after = .close_tab;
                return;
            }
        }
    }
    if (!force and doc.isDirty()) {
        app.pending_close_doc_id = doc_id;
        ui_dialogs.openConfirmCloseDialog(app, doc.display_name);
        return;
    }
    // Keep a local slice because newScratchDoc -> assignDocToFocusedEditorPane reuses app.render_leaves.
    var leaves: std.ArrayList(*PaneSlot) = .empty;
    defer leaves.deinit(app.gpa);
    try app.panes.collectLeaves(app.gpa, &leaves);
    const old_recovery = doc.recovery_key;
    ui_lsp.dismissCompletion(app);
    app.lsp.forget(app.gpa, doc);
    var replacement_idx: usize = 0;
    for (app.docs.items, 0..) |d, idx| {
        if (d.id == doc_id) {
            _ = app.docs.orderedRemove(idx);
            replacement_idx = idx;
            lifecycle_reload.detach(app, d);
            d.deinit(app.gpa);
            app.gpa.destroy(d);
            break;
        }
    }
    var replacement: ?u32 = if (app.docs.items.len == 0) (try newScratchDoc(app)).id else null;
    for (leaves.items) |leaf| {
        if (leaf.kind != .editor or leaf.active_doc_id != doc_id) continue;
        if (replacement == null) {
            const next = app.docs.items[@min(replacement_idx, app.docs.items.len - 1)];
            const loaded = if (lifecycle_startup.ensureDocLoaded(app, next)) next else lifecycle_startup.firstUsableDoc(app) orelse try newScratchDoc(app);
            replacement = loaded.id;
        }
        leaf.active_doc_id = replacement;
    }
    if (old_recovery) |key| {
        app.obsolete_recovery.append(app.gpa, key) catch {};
        if (!lifecycle_startup.flushSession(app)) lifecycle_startup.scheduleSession(app);
    } else {
        lifecycle_startup.scheduleSession(app);
    }
    ui_layout.updateWindowTitle(app);
    platform.c.sweep_window_invalidate();
}

pub fn closeDocsMatching(app: *App, keep_id: u32, mode: CloseMode) void {
    var ids: std.ArrayList(u32) = .empty;
    defer ids.deinit(app.gpa);
    var seen_keep = false;
    var kept_dirty: usize = 0;
    for (app.docs.items) |d| {
        if (d.id == keep_id) {
            seen_keep = true;
            continue;
        }
        if (mode == .right and !seen_keep) continue;
        if (d.isDirty()) {
            kept_dirty += 1;
            continue;
        }
        ids.append(app.gpa, d.id) catch return;
    }
    for (ids.items) |id| closeDocById(app, id, true) catch {};
    if (kept_dirty > 0) {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_INFO, "Unsaved tabs kept open", "Save or close them individually");
    }
}
