const std = @import("std");
const platform = @import("../../windows/platform.zig");
const Document = @import("../../editor/document.zig").Document;
const App = @import("../state.zig").App;
const session = @import("../session.zig");
const startup = @import("startup.zig");
const workspace = @import("workspace.zig");
const ui_layout = @import("../ui/layout.zig");
const ui_lsp = @import("../ui/lsp_bridge.zig");
const Allocator = std.mem.Allocator;

const Watch = struct {
    id: usize,
    dir: []const u8,
    stop: ?*anyopaque,
    users: usize = 1,
};

pub const State = struct {
    watches: std.ArrayList(Watch) = .empty,
    next_id: usize = 0,
    job: ?*Job = null,

    pub fn deinit(self: *State, gpa: Allocator) void {
        if (self.job) |job| {
            job.cancelled.store(true, .release);
            job.release();
        }
        for (self.watches.items) |watch| stopWatch(gpa, watch);
        self.watches.deinit(gpa);
    }
};

fn stopWatch(gpa: Allocator, watch: Watch) void {
    platform.c.sweep_window_stop_open_file_watch(watch.stop);
    gpa.free(watch.dir);
}

pub fn attach(app: *App, doc: *Document) void {
    if (app.initial_layout_pending or doc.deferred_view != null or doc.watch_id != null) return;
    const path = doc.path orelse return;
    const dir = std.fs.path.dirnameWindows(path) orelse return;
    const state = &app.file_reload;
    for (state.watches.items) |*watch| {
        if (!std.ascii.eqlIgnoreCase(dir, watch.dir)) continue;
        if (watch.stop == null) {
            watch.stop = platform.c.sweep_window_watch_open_files(watch.dir.ptr, watch.dir.len, watch.id, watchNameMask);
        }
        watch.users += 1;
        doc.watch_id = watch.id;
        return;
    }
    state.watches.ensureUnusedCapacity(app.gpa, 1) catch return;
    const owned = app.gpa.dupe(u8, dir) catch return;
    state.next_id += 1;
    const id = state.next_id;
    const stop = platform.c.sweep_window_watch_open_files(owned.ptr, owned.len, id, watchNameMask);
    state.watches.appendAssumeCapacity(.{ .id = id, .dir = owned, .stop = stop });
    doc.watch_id = id;
}

pub fn detach(app: *App, doc: *Document) void {
    const id = doc.watch_id orelse return;
    doc.watch_id = null;
    doc.reload_pending = false;
    for (app.file_reload.watches.items, 0..) |*watch, i| {
        if (watch.id != id) continue;
        watch.users -= 1;
        if (watch.users == 0) stopWatch(app.gpa, app.file_reload.watches.swapRemove(i));
        return;
    }
}

// A lossy filename filter travels in one Win32 message, with no cross-thread
// allocation. Collisions only cause extra checks. Fall back for Unicode casing
// and DOS short-name aliases so that neither can hide a change.
fn nameMask(name: anytype) u64 {
    var hash: u32 = 2166136261;
    for (name) |ch| {
        if (ch > 127 or ch == '~') return std.math.maxInt(u64);
        hash = (hash ^ std.ascii.toLower(@intCast(ch))) *% 16777619;
    }
    return @as(u64, 1) << @as(u6, @truncate(hash ^ (hash >> 16)));
}

fn watchNameMask(name: [*c]const u16, len: usize) callconv(.c) u64 {
    return nameMask(name[0..len]);
}

pub fn onFilesChanged(ctx: ?*anyopaque, id: usize, mask: u64) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    for (app.file_reload.watches.items) |*watch| {
        if (watch.id != id) continue;
        if (mask == 0) {
            platform.c.sweep_window_stop_open_file_watch(watch.stop);
            watch.stop = null;
        }
        for (app.docs.items) |doc| {
            if (doc.watch_id == id and (mask == 0 or mask & nameMask(doc.display_name) != 0)) {
                if (mask != 0 and !doc.isDirty()) {
                    if (doc.last_save_stamp) |saved_stamp| {
                        doc.last_save_stamp = null;
                        if (platform.fileStamp(doc.path orelse "")) |disk_stamp| {
                            if (disk_stamp.size == saved_stamp.size and disk_stamp.write_time == saved_stamp.write_time) continue;
                        }
                    }
                }
                doc.reload_pending = true;
            }
        }
        startNext(app);
        return;
    }
}

pub fn onWindowActivated(ctx: ?*anyopaque) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (app.initial_layout_pending) return;
    if (app.settings.cursor_blink) {
        app.cursor_visible = true;
        platform.c.sweep_window_schedule_cursor_wake(530);
    }
    // Retry unavailable directory watches on focus, not on a periodic timer.
    for (app.file_reload.watches.items) |*watch| {
        if (watch.stop != null) continue;
        watch.stop = platform.c.sweep_window_watch_open_files(watch.dir.ptr, watch.dir.len, watch.id, watchNameMask);
        if (watch.stop == null) {
            for (app.docs.items) |doc| {
                if (doc.watch_id == watch.id) doc.reload_pending = true;
            }
        }
    }
    startNext(app);
}

pub fn checkAfterUndo(app: *App, doc: *Document) void {
    if (!doc.disk_conflict or doc.isDirty()) return;
    doc.reload_pending = true;
    startNext(app);
}

fn startNext(app: *App) void {
    if (app.file_reload.job != null) return;
    const target = platform.c.sweep_window_workspace_index_target() orelse return;
    for (app.docs.items) |doc| {
        if (!doc.reload_pending) continue;
        doc.reload_pending = false;
        app.file_reload.job = Job.start(app.gpa, target, doc) catch continue;
        return;
    }
}

const Job = struct {
    gpa: Allocator,
    target: *anyopaque,
    path: []u8,
    id: u32,
    generation: u64,
    baseline: Document.Digest,
    refs: std.atomic.Value(u8) = .init(2),
    cancelled: std.atomic.Value(bool) = .init(false),
    ready: std.atomic.Value(bool) = .init(false),
    result: union(enum) { unavailable, unchanged, loaded: Document } = .unavailable,

    fn start(gpa: Allocator, target: *anyopaque, doc: *Document) !*Job {
        const baseline = doc.disk_digest orelse return error.NoDiskBaseline;
        const path = try gpa.dupe(u8, doc.path orelse return error.NoPath);
        errdefer gpa.free(path);
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        job.* = .{ .gpa = gpa, .target = target, .path = path, .id = doc.id, .generation = doc.disk_generation, .baseline = baseline };
        const thread = try std.Thread.spawn(.{}, run, .{job});
        thread.detach();
        return job;
    }

    fn run(self: *Job) void {
        defer self.release();
        self.read() catch {};
        self.ready.store(true, .release);
        if (!self.cancelled.load(.acquire)) platform.c.sweep_window_post_file_reload_done(self.target);
    }

    fn read(self: *Job) !void {
        const bytes = try platform.readFileAlloc(self.gpa, self.path, .stable_text);
        errdefer self.gpa.free(bytes);
        const digest = session.digest(bytes);
        if (std.mem.eql(u8, &digest, &self.baseline)) {
            self.gpa.free(bytes);
            self.result = .unchanged;
            return;
        }
        var doc = try Document.initFromOwnedFileBytes(self.gpa, self.id, self.path, bytes);
        doc.disk_digest = digest;
        self.result = .{ .loaded = doc };
    }

    fn release(self: *Job) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.result == .loaded) self.result.loaded.deinit(self.gpa);
        self.gpa.free(self.path);
        self.gpa.destroy(self);
    }
};

pub fn onReloadDone(ctx: ?*anyopaque) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    const job = app.file_reload.job orelse return;
    if (!job.ready.load(.acquire)) return;
    app.file_reload.job = null;
    defer startNext(app);
    defer job.release();
    const doc = app.findDoc(job.id) orelse return;
    if (doc.disk_generation != job.generation) return;
    // If a second notification arrived during the read, do not install a stale snapshot.
    if (doc.reload_pending) return;
    switch (job.result) {
        .unchanged => doc.disk_conflict = false,
        .unavailable => warnConflict(app, doc, "File missing or unreadable on disk; kept the open copy."),
        .loaded => |loaded| {
            if (doc.isDirty()) {
                warnConflict(app, doc, "Unsaved edits kept. Use Save As to keep both versions.");
                return;
            }
            job.result = .unchanged; // The live document takes ownership.
            install(app, doc, loaded);
        },
    }
}

fn warnConflict(app: *App, doc: *Document, reason: []const u8) void {
    if (doc.disk_conflict) return;
    doc.disk_conflict = true;
    var text: [256]u8 = undefined;
    const message = std.fmt.bufPrint(&text, "{s}: {s}", .{ doc.display_name, reason }) catch reason;
    ui_layout.showToast(app, platform.c.SWEEP_NOTICE_WARNING, "File Changed on Disk", message);
}

fn install(app: *App, doc: *Document, loaded: Document) void {
    const pos = doc.table.offsetToLineCol(doc.cursors.primarySelection().head);
    var next = loaded;
    next.editorconfig = doc.editorconfig;
    workspace.applyDocSettings(app, &next);
    next.table.revision = doc.table.revision +% 1;
    next.table.change_observer = doc.table.change_observer;
    next.watch_id = doc.watch_id;
    next.disk_generation = doc.disk_generation +% 1;
    next.recovery_key = doc.recovery_key;
    next.recovery_revision = doc.recovery_revision;
    std.mem.swap(@TypeOf(doc.search), &next.search, &doc.search);
    const view: Document.View = .{
        .caret = next.table.lineColToOffset(@min(pos.line, next.lineCount() - 1), pos.col),
        .scroll_x = doc.target_scroll_x,
        .scroll_y = doc.target_scroll_y,
        .wrap_columns = doc.wrap_scroll_columns,
    };
    const was_large = doc.usesLargeFileMode();
    if (ui_lsp.focusedEditorDocument(app) == doc) {
        app.column_selection = null;
        app.selecting_editor = false;
        ui_lsp.dismissCompletion(app);
        ui_lsp.clearHover(app);
        ui_layout.resetCursorBlink(app);
    } else if (app.hover_dwell_doc_id == doc.id) {
        ui_lsp.clearHover(app);
    }
    doc.deinit(app.gpa);
    doc.* = next;
    startup.restoreDocView(app, doc, view);
    const search_active = doc.search.scanned != null or (app.active_dialog == .find_replace and app.activeEditorDoc() == doc);
    if (doc.search.query.items.len != 0 and search_active) {
        doc.search.findAll(app.gpa, &doc.table, doc.cursors.primarySelection().head) catch {};
        if (app.active_dialog == .find_replace and app.activeEditorDoc() == doc) {
            const current: u32 = if (doc.search.active_match) |idx| @intCast(idx + 1) else 0;
            platform.c.sweep_dialog_update_match_status(current, @intCast(doc.search.matches.items.len));
        }
    } else {
        doc.search.clear();
    }
    if (doc.usesLargeFileMode()) {
        app.lsp.forget(app.gpa, doc);
    } else if (was_large and app.lsp_focused_doc == doc.id) {
        ui_lsp.observeLspFocus(app, null, false);
    } else {
        app.lsp.reloaded(app.gpa, doc);
    }
    startup.scheduleSession(app);
    ui_layout.updateWindowTitle(app);
    platform.c.sweep_window_invalidate();
}
