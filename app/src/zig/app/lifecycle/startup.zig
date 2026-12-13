const std = @import("std");
const platform = @import("../../windows/platform.zig");
const doc_mod = @import("../../editor/document.zig");
const wrap = @import("../../editor/wrap.zig");
const pane_tree = @import("../../workspace/pane_tree.zig");
const config_mod = @import("../config.zig");
const session_mod = @import("../session.zig");
const app_mod = @import("../state.zig");
const ui_commands = @import("../ui/commands.zig");
const ui_layout = @import("../ui/layout.zig");
const ui_lsp = @import("../ui/lsp_bridge.zig");
const lifecycle_workspace = @import("workspace.zig");
const lifecycle_reload = @import("reload.zig");

const App = app_mod.App;
const Document = doc_mod.Document;
const Selection = doc_mod.Selection;
const PaneTree = pane_tree.PaneTree;
const PaneSlot = pane_tree.PaneSlot;

pub fn loadConfig(gpa: std.mem.Allocator) !config_mod.Config {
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

pub fn loadStartupState(app: *App, show_sidebar: bool, smoke_test: bool) !void {
    const explicit = if (smoke_test) false else try processStartupArgs(app);
    if (app.restore_session) {
        app.session_lock = platform.c.sweep_lock_session();
        if (app.session_lock != null) restoreSession(app, !explicit) catch {
            app.session_restore_failed = true;
        };
    }
    app.settings.show_sidebar = app.tree.root_path != null and show_sidebar;
    app.sidebar_anim_width = if (app.settings.show_sidebar) app.settings.sidebar_width else 0;
    app.sidebar_spring.snap(app.sidebar_anim_width);
    app.sidebar_anim_active = false;
    if (app.docs.items.len == 0) _ = try lifecycle_workspace.newScratchDoc(app);
}

pub fn loadStartupWorker(app: *App, show_sidebar: bool) void {
    loadStartupState(app, show_sidebar, false) catch {
        app.startup_failed = true;
    };
}

pub fn joinStartup(app: *App) void {
    if (app.startup_thread) |thread| {
        thread.join();
        app.startup_thread = null;
    }
}

pub fn onAwaitStartupState(ctx: ?*anyopaque) callconv(.c) bool {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    joinStartup(app);
    return !app.startup_failed;
}

fn processStartupArgs(app: *App) !bool {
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
        const path = platform.absolutePath(app.gpa, arg) catch continue;
        defer app.gpa.free(path);
        switch (platform.c.sweep_path_kind(path.ptr, path.len)) {
            platform.c.SWEEP_PATH_DIRECTORY => try lifecycle_workspace.openFolder(app, path, .explicit),
            platform.c.SWEEP_PATH_FILE => try lifecycle_workspace.openFile(app, path),
            else => {},
        }
    }
    return explicit;
}

fn restoreSession(app: *App, restore_workspace: bool) !void {
    const saved = (try session_mod.load(app.gpa)) orelse return;
    defer saved.deinit();
    const state = saved.value;
    if (restore_workspace) {
        if (state.folder) |folder| {
            if (platform.c.sweep_path_is_dir(folder.ptr, folder.len)) lifecycle_workspace.openFolder(app, folder, .restore) catch {};
        }
    }

    for (state.tabs) |tab| app.next_doc_id = @max(app.next_doc_id, tab.id + 1);
    for (state.tabs) |tab| {
        if (tab.recovery == null and !restore_workspace) continue;
        const id = if (restore_workspace or app.findDoc(tab.id) == null) tab.id else blk: {
            defer app.next_doc_id += 1;
            break :blk app.next_doc_id;
        };
        try app.docs.ensureUnusedCapacity(app.gpa, 1);
        if (try restoreTab(app, tab, id, restore_workspace)) |doc| app.docs.appendAssumeCapacity(doc);
    }
    if (!restore_workspace) {
        if (ui_lsp.focusedEditorDocument(app) == null and app.docs.items.len != 0) {
            lifecycle_workspace.assignDocToFocusedEditorPane(app, app.docs.items[0].id);
        }
        return;
    }

    var panes = try PaneTree.initEditorLayout(app.gpa, state.layout, state.active orelse if (app.docs.items.len != 0) app.docs.items[0].id else null);
    errdefer panes.deinit(app.gpa);
    var leaves: std.ArrayList(*PaneSlot) = .empty;
    defer leaves.deinit(app.gpa);
    try panes.collectLeaves(app.gpa, &leaves);
    for (leaves.items) |leaf| {
        if (app.findDoc(leaf.active_doc_id orelse continue)) |doc| {
            if (ensureDocLoaded(app, doc)) continue;
        }
        leaf.active_doc_id = null;
    }
    const fallback = panes.focusedLeaf().?.active_doc_id orelse blk: {
        for (leaves.items) |leaf| {
            if (leaf.active_doc_id) |id| break :blk id;
        }
        const doc = firstUsableDoc(app) orelse try lifecycle_workspace.newScratchDoc(app);
        break :blk doc.id;
    };
    for (leaves.items) |leaf| {
        if (leaf.active_doc_id == null) leaf.active_doc_id = fallback;
    }
    app.panes.deinit(app.gpa);
    app.panes = panes;
    app.session_layout_restored = true;
}

fn restoreTab(app: *App, tab: session_mod.Tab, id: u32, restore_workspace: bool) !?*Document {
    if (tab.recovery) |recovery| {
        const snapshot = session_mod.readRecovery(recovery.key) catch blk: {
            // Do not replace the manifest if a snapshot could not be read.
            app.session_restore_failed = true;
            break :blk null;
        };
        if (snapshot) |buffer| {
            defer buffer.deinit();
            var path = tab.path;
            var baseline = recovery.base;
            var dirty = true;
            var recovered_name: ?[]const u8 = null;
            defer if (recovered_name) |name| app.gpa.free(name);
            if (path) |original| {
                const disk = platform.readFileAlloc(app.gpa, original, .bytes) catch null;
                defer if (disk) |bytes| app.gpa.free(bytes);
                const on_disk = if (disk) |bytes| session_mod.digest(bytes) else null;
                const disposition = if (disk) |bytes|
                    session_mod.recoveryDisposition(baseline, bytes, on_disk.?, buffer.bytes)
                else
                    .detached;
                if (disposition == .already_saved) {
                    // Keep the snapshot on disk until session.json drops its reference.
                    app.obsolete_recovery.append(app.gpa, recovery.key) catch {};
                    if (!restore_workspace) return null;
                    dirty = false;
                    baseline = on_disk;
                } else if (disposition == .detached or app.findDocByPath(original) != null) {
                    path = null;
                    baseline = null;
                    app.session_conflict = true;
                    recovered_name = try std.fmt.allocPrint(app.gpa, "Recovered - {s}", .{app_mod.baseName(original)});
                }
            }
            const doc = try app.gpa.create(Document);
            errdefer app.gpa.destroy(doc);
            doc.* = try Document.initFromFileBytes(app.gpa, id, path, buffer.bytes);
            errdefer doc.deinit(app.gpa);
            if (path == null) try restoreUntitledName(app, doc, recovered_name orelse tab.name);
            doc.disk_digest = baseline;
            if (dirty) {
                doc.markRecovered();
                doc.recovery_key = recovery.key;
                doc.recovery_revision = doc.table.revision;
            }
            lifecycle_workspace.resolveDocSettings(app, doc);
            restoreDocView(app, doc, tab.view());
            return doc;
        }
        // Missing recovery snapshot: keep the existing manifest intact and warn the user.
        app.session_restore_failed = true;
    }
    if (!restore_workspace) return null;

    if (tab.path) |path| {
        if (app.findDocByPath(path) != null) return null;
    }
    const doc = try app.gpa.create(Document);
    errdefer app.gpa.destroy(doc);
    if (tab.path) |path| {
        doc.* = try Document.initFromFileBytes(app.gpa, id, path, "");
        doc.deferred_view = tab.view();
    } else {
        doc.* = try Document.initEmpty(app.gpa, id, tab.name orelse "untitled");
        restoreDocView(app, doc, tab.view());
    }
    lifecycle_workspace.applyDocSettings(app, doc);
    return doc;
}

fn restoreUntitledName(app: *App, doc: *Document, name: ?[]const u8) !void {
    const replacement = try app.gpa.dupe(u8, name orelse return);
    app.gpa.free(doc.display_name);
    doc.display_name = replacement;
}

pub fn restoreDocView(app: *App, doc: *Document, view: Document.View) void {
    var caret = @min(view.caret, doc.table.totalBytes());
    while (caret != 0) : (caret -= 1) {
        const byte = doc.table.byteAt(caret) orelse break;
        if (byte & 0xc0 != 0x80) break;
    }
    doc.cursors.items.items[0] = Selection.caret(caret);
    if (app.initial_layout_pending) {
        // Defer scroll clamping until DirectWrite font metrics arrive in finishInitialLayout.
        doc.pending_view = view;
        return;
    }
    doc.pending_view = null;
    const cols = if (wrap.supports(&doc.table)) view.wrap_columns else null;
    const rows = wrap.CacheSet.prepare(&doc.table, app.gpa, cols, doc.tab_size);
    doc.wrap_scroll_columns = if (rows.cache != null) cols else null;
    const caret_y = app.ed_cell_h * @as(f32, @floatFromInt(rows.rowForOffset(caret).index));
    const max_y = app.ed_cell_h * @as(f32, @floatFromInt(rows.count() - 1));
    const max_x = app.ed_cell_w * @as(f32, @floatFromInt(doc.table.totalBytes())) * @as(f32, @floatFromInt(doc.tab_size));
    doc.scroll_y = @min(view.scroll_y orelse caret_y, max_y);
    doc.target_scroll_y = doc.scroll_y;
    doc.scroll_x = @min(view.scroll_x orelse 0, max_x);
    doc.target_scroll_x = doc.scroll_x;
}

pub fn ensureDocLoaded(app: *App, doc: *Document) bool {
    const view = doc.deferred_view orelse return true;
    const loaded = lifecycle_workspace.readNamedDoc(app, doc.id, doc.path.?) catch |err| {
        lifecycle_workspace.reportOpenError(app, err);
        return false;
    };
    doc.deinit(app.gpa);
    doc.* = loaded;
    restoreDocView(app, doc, view);
    lifecycle_reload.attach(app, doc);
    return true;
}

pub fn firstUsableDoc(app: *App) ?*Document {
    for (app.docs.items) |doc| {
        if (doc.deferred_view == null) return doc;
    }
    for (app.docs.items) |doc| {
        if (ensureDocLoaded(app, doc)) return doc;
    }
    return null;
}

fn snapshotDocument(app: *App, doc: *const Document) !Document.RecoveryKey {
    if (doc.table.totalBytes() > session_mod.max_recovery_bytes) return error.RecoveryTooLarge;
    if (doc.table.singleSlice()) |bytes| return session_mod.writeRecovery(bytes);
    const bytes = try doc.exportBytes(app.gpa);
    defer app.gpa.free(bytes);
    return session_mod.writeRecovery(bytes);
}

pub fn rememberSession(app: *App) !void {
    const Update = struct { doc: *Document, key: ?Document.RecoveryKey };
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    const tabs = try scratch.alloc(session_mod.Tab, app.docs.items.len);
    const updates = try scratch.alloc(Update, tabs.len);
    var prune_keys: std.ArrayList(Document.RecoveryKey) = .empty;
    if (app.recovery_prune_pending) try prune_keys.ensureTotalCapacity(scratch, tabs.len);
    var update_count: usize = 0;
    var committed = false;
    defer if (!committed) {
        for (updates[0..update_count]) |update| {
            if (update.key) |key| session_mod.removeRecovery(key);
        }
    };
    var snapshot_error: ?anyerror = null;
    for (app.docs.items, tabs) |doc, *tab| {
        const view: Document.View = doc.deferred_view orelse doc.pending_view orelse .{
            .caret = doc.cursors.primarySelection().head,
            .scroll_x = doc.target_scroll_x,
            .scroll_y = doc.target_scroll_y,
            .wrap_columns = doc.wrap_scroll_columns,
        };
        const dirty = doc.isDirty() and std.mem.indexOfScalar(u32, app.quit_discarded.items, doc.id) == null;
        const key = if (!dirty) null else if (doc.recovery_key != null and doc.recovery_revision == doc.table.revision)
            doc.recovery_key
        else
            snapshotDocument(app, doc) catch |err| blk: {
                // A large or unwritable buffer must not block other recovery.
                snapshot_error = err;
                break :blk doc.recovery_key;
            };
        if (!std.meta.eql(key, doc.recovery_key)) {
            updates[update_count] = .{ .doc = doc, .key = key };
            update_count += 1;
        }
        if (app.recovery_prune_pending) {
            if (key) |snapshot| prune_keys.appendAssumeCapacity(snapshot);
        }
        tab.* = .{
            .id = doc.id,
            .path = doc.path,
            .name = if (doc.path == null) doc.display_name else null,
            .caret = view.caret,
            .scroll_x = view.scroll_x,
            .scroll_y = view.scroll_y,
            .wrap_columns = view.wrap_columns,
            .recovery = if (key) |snapshot| .{ .key = snapshot, .base = doc.disk_digest } else null,
        };
    }

    var editor_panes = app.panes;
    if (editor_panes.focusedLeaf()) |leaf| {
        if (leaf.kind == .terminal) {
            if (app.session_editor_focus) |id| {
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
    try session_mod.save(scratch, .{ .folder = app.tree.root_path, .tabs = tabs, .active = active, .layout = layout });
    committed = true;
    // Old snapshots remain readable until the new manifest is durable.
    for (updates[0..update_count]) |update| {
        removeDocRecovery(app, update.doc);
        update.doc.recovery_key = update.key;
        update.doc.recovery_revision = update.doc.table.revision;
    }
    if (app.session_lock != null and !app.session_restore_failed) {
        for (app.obsolete_recovery.items) |stale| session_mod.removeRecovery(stale);
    }
    app.obsolete_recovery.clearRetainingCapacity();
    // Sweep orphaned files once, after a successful checkpoint rather than before first paint.
    if (app.recovery_prune_pending) {
        session_mod.pruneRecovery(prune_keys.items);
        app.recovery_prune_pending = false;
    }
    if (snapshot_error) |err| return err;
}

fn removeDocRecovery(app: *App, doc: *Document) void {
    if (app.session_lock != null and !app.session_restore_failed) {
        if (doc.recovery_key) |key| session_mod.removeRecovery(key);
    }
    doc.recovery_key = null;
}

pub fn flushSession(app: *App) bool {
    if (app.session_lock == null or app.session_restore_failed or app.initial_layout_pending) return false;
    app.session_deadline = null;
    platform.c.sweep_window_schedule_session_wake(0);
    rememberSession(app) catch |err| {
        if (!app.session_write_warned) ui_layout.showToast(app, platform.c.SWEEP_NOTICE_WARNING, "Session recovery not updated", @errorName(err));
        app.session_write_warned = true;
        return false;
    };
    app.session_write_warned = false;
    return true;
}

pub fn scheduleSession(app: *App) void {
    if (app.session_lock == null or app.session_restore_failed or app.initial_layout_pending) return;
    const delay = 750;
    const now = platform.tickMs();
    if (app.session_deadline == null) {
        app.session_max_deadline = now + 4000;
        platform.c.sweep_window_schedule_session_wake(delay);
    }
    app.session_deadline = @min(now + delay, app.session_max_deadline);
}

pub fn onSessionWake(ctx: ?*anyopaque) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    const deadline = app.session_deadline orelse return;
    const now = platform.tickMs();
    if (deadline > now) {
        platform.c.sweep_window_schedule_session_wake(@intCast(deadline - now));
        return;
    }
    app.session_deadline = null;
    rememberSession(app) catch |err| {
        if (!app.session_write_warned) ui_layout.showToast(app, platform.c.SWEEP_NOTICE_WARNING, "Session recovery not updated", @errorName(err));
        app.session_write_warned = true;
        return;
    };
    app.session_write_warned = false;
}

pub fn finishInitialLayout(app: *App) void {
    app.initial_layout_pending = false;
    // Cold startup already launched the initial ScanJob; skip the watcher's redundant arm rescan.
    const had_index = app.workspace_index != null;
    app.workspace_watch_initial_skip = had_index and lifecycle_workspace.watchWorkspace(app);
    if (app.workspace_index) |job| {
        if (job.ready()) lifecycle_workspace.onWorkspaceIndexWake(app) else platform.c.sweep_window_schedule_workspace_index_wake(true);
    }
    ui_layout.layoutWorkspace(app);
    for (app.docs.items) |doc| {
        lifecycle_reload.attach(app, doc);
        if (doc.pending_view) |view| {
            restoreDocView(app, doc, view);
            if (view.scroll_y == null) {
                if (app.panes.focusedLeaf()) |pane| ui_layout.ensureCaretVisible(app, doc, pane);
            }
        }
    }
    if (!app.session_layout_restored) {
        if (app.panes.focusedLeaf()) |pane| {
            if (app.activeEditorDoc()) |doc| ui_layout.ensureCaretVisible(app, doc, pane);
        }
    }
    ui_layout.updateWindowTitle(app);
    ui_layout.resetCursorBlink(app);
    if (app.config_failed) ui_layout.showToast(app, platform.c.SWEEP_NOTICE_WARNING, "Lua configuration ignored", "Check %LOCALAPPDATA%\\Sweep\\config.lua.");
    if (app.startup_open_error) |msg| {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Open Failed", msg);
        app.startup_open_error = null;
    }
    if (app.session_restore_failed) {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_WARNING, "Session recovery could not be loaded", "Sweep left the existing recovery files in %LOCALAPPDATA%\\Sweep.");
    } else if (app.session_conflict) {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_WARNING, "Unsaved changes opened as a recovered copy", "The original file changed, is unavailable, or is already open.");
    } else if (app.restore_session and app.session_lock == null) {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_WARNING, "Session recovery unavailable", "Only one Sweep window can own the session store at a time.");
    }
    ui_commands.queueWorkspaceTrustPrompt(app);
}
