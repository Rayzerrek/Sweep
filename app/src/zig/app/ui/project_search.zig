const std = @import("std");
const platform = @import("../../windows/platform.zig");
const search = @import("../../workspace/project_search.zig");
const App = @import("../state.zig").App;
const Selection = @import("../../editor/document.zig").Selection;
const workspace = @import("../lifecycle/workspace.zig");
const dialogs = @import("dialogs.zig");
const layout = @import("layout.zig");

const idle = "Type to search saved files (case-sensitive).";
const job_allocator = std.heap.page_allocator;

pub const State = struct {
    job: ?*Job = null,
    query: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *State, gpa: std.mem.Allocator) void {
        if (self.job) |job| {
            job.cancelled.store(true, .release);
            job.release();
        }
        self.query.deinit(gpa);
    }
};

// The worker and window each own one reference; cancellation never waits on disk I/O.
const Job = struct {
    arena: std.heap.ArenaAllocator = .init(job_allocator),
    root: []const u8 = undefined,
    query: []const u8 = undefined,
    target: *anyopaque,
    refs: std.atomic.Value(u8) = .init(2),
    cancelled: std.atomic.Value(bool) = .init(false),
    ready: std.atomic.Value(bool) = .init(false),
    results: ?search.Results = null,

    fn start(root: []const u8, query: []const u8, target: *anyopaque) !*Job {
        const self = try job_allocator.create(Job);
        errdefer job_allocator.destroy(self);
        self.* = .{ .target = target };
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();
        self.root = try arena.dupe(u8, root);
        self.query = try arena.dupe(u8, query);
        const thread = try std.Thread.spawn(.{}, run, .{self});
        thread.detach();
        return self;
    }

    fn release(self: *Job) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.arena.deinit();
        job_allocator.destroy(self);
    }

    fn run(self: *Job) void {
        defer self.release();
        self.results = self.scan() catch null;
        self.ready.store(true, .release);
        platform.c.sweep_window_post_project_search_done(self.target);
    }

    fn scan(self: *Job) !search.Results {
        if (self.cancelled.load(.acquire)) return error.Cancelled;
        var threaded: std.Io.Threaded = .init_single_threaded;
        defer threaded.deinit();
        const io = threaded.io();
        const root = try std.Io.Dir.cwd().openDir(io, self.root, .{ .iterate = true });
        defer root.close(io);
        return search.scan(self.arena.allocator(), io, root, self.query, &self.cancelled);
    }
};

pub fn open(app: *App) void {
    if (app.tree.root_path == null) {
        layout.showToast(app, platform.c.SWEEP_NOTICE_INFO, "Find in Files", "Open a folder to search its files.");
        return;
    }
    dialogs.openDialog(app, .project_search, dialogs.request(app, platform.c.SWEEP_DIALOG_PROJECT_SEARCH, "Find in Files", idle));
}

pub fn cancel(app: *App) void {
    app.project_search.query.clearRetainingCapacity();
    if (app.project_search.job) |job| {
        job.cancelled.store(true, .release);
        if (job.ready.load(.acquire)) {
            app.project_search.job = null;
            job.release();
        }
    }
}

fn setStatus(status: []const u8) void {
    platform.c.sweep_dialog_update_project_search_status(platform.text(status));
}

pub fn updateQuery(app: *App, query: []const u8) void {
    cancel(app);
    platform.c.sweep_dialog_update_items(null, 0, 0);
    if (query.len == 0) {
        setStatus(idle);
        return;
    }
    app.project_search.query.appendSlice(app.gpa, query) catch {
        setStatus("Could not start search.");
        return;
    };
    setStatus("Searching…");
    startPending(app);
}

fn startPending(app: *App) void {
    if (app.active_dialog != .project_search or app.project_search.job != null or app.project_search.query.items.len == 0) return;
    const root = app.tree.root_path orelse return;
    const target = platform.c.sweep_window_project_search_target() orelse return;
    app.project_search.job = Job.start(root, app.project_search.query.items, target) catch {
        setStatus("Could not start search.");
        return;
    };
}

pub fn onWake(ctx: ?*anyopaque) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    const job = app.project_search.job orelse return;
    if (!job.ready.load(.acquire)) return;
    if (job.cancelled.load(.acquire)) {
        app.project_search.job = null;
        job.release();
        startPending(app);
        return;
    }
    if (app.active_dialog != .project_search) return;
    const results = job.results orelse {
        setStatus("Could not search this folder.");
        return;
    };
    updateItems(app, results) catch setStatus("Could not display search results.");
}

fn updateItems(app: *App, results: search.Results) !void {
    dialogs.clearDialogBuffers(app);
    defer dialogs.clearDialogBuffers(app);
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    try app.dialog_items.ensureUnusedCapacity(app.gpa, results.matches.items.len);
    for (results.matches.items, 0..) |match, i| {
        // Keep the filename within the picker's fixed 256-wide-character detail buffer.
        var path_start = match.path.len -| 230;
        while (path_start < match.path.len and match.path[path_start] & 0xc0 == 0x80) path_start += 1;
        const detail = try std.fmt.allocPrint(arena.allocator(), "{s}{s}:{d}", .{
            if (path_start > 0) "…" else "",
            match.path[path_start..],
            match.line + 1,
        });
        const preview = std.mem.trim(u8, match.preview, " \t");
        app.dialog_items.appendAssumeCapacity(.{
            .value = @intCast(i),
            .label = platform.text(if (preview.len == 0) match.preview else preview),
            .detail = platform.text(detail),
        });
    }
    platform.c.sweep_dialog_update_items(if (app.dialog_items.items.len == 0) null else app.dialog_items.items.ptr, app.dialog_items.items.len, 0);
    var status_buf: [96]u8 = undefined;
    const status = try std.fmt.bufPrint(&status_buf, "{d} matching {s}{s}", .{
        results.matches.items.len,
        if (results.matches.items.len == 1) "line" else "lines",
        if (results.limited) " · Search limit reached" else "",
    });
    setStatus(status);
}

pub fn choose(app: *App, index: usize) void {
    defer cancel(app);
    const job = app.project_search.job orelse return;
    if (!job.ready.load(.acquire) or job.cancelled.load(.acquire)) return;
    const results = job.results orelse return;
    if (index >= results.matches.items.len) return;
    const match = results.matches.items[index];
    const path = std.fs.path.join(app.gpa, &.{ job.root, match.path }) catch return;
    defer app.gpa.free(path);
    const doc = (workspace.openFileDocument(app, path) catch return) orelse return;
    const leaf = app.panes.focusedLeaf() orelse return;
    if (leaf.kind != .editor or leaf.active_doc_id != doc.id or doc.deferred_view != null) return;
    const range = doc.table.lineRange(@min(match.line, doc.lineCount() -| 1));
    var offset = @min(range.start + match.column, range.end);
    // The buffer can have unsaved edits since this disk position was found.
    while (offset > range.start and (doc.table.byteAt(offset) orelse 0) & 0xc0 == 0x80) offset -= 1;
    layout.rememberCursor(app, doc);
    doc.cursors.setSingle(app.gpa, Selection.caret(offset)) catch return;
    layout.ensureCaretVisible(app, doc, leaf);
    layout.resetCursorBlink(app);
}

pub fn smokeTest(app: *App, temp_path: []const u8) !void {
    const root = try std.mem.concat(app.gpa, u8, &.{ temp_path, ".search" });
    defer app.gpa.free(root);
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    const io = threaded.io();
    const cwd = std.Io.Dir.cwd();
    try cwd.createDir(io, root, .default_dir);
    defer cwd.deleteTree(io, root) catch {};
    const file = try std.fs.path.join(app.gpa, &.{ root, "fixture.txt" });
    defer app.gpa.free(file);
    const current = comptime blk: {
        var query: [511 * "漢".len]u8 = undefined;
        for (0..511) |i| @memcpy(query[i * "漢".len ..][0.."漢".len], "漢");
        break :blk query;
    };
    try platform.writeFile(file, "stale\r\nα " ++ current ++ "\n");
    try app.tree.setRoot(app.gpa, root);
    defer app.tree.clear(app.gpa);
    defer dialogs.closeProjectSearch(app);

    const mods = platform.c.SWEEP_MOD_CTRL | platform.c.SWEEP_MOD_SHIFT;
    const keyboard = @import("../input/keyboard.zig");
    if (!keyboard.onKey(app, 'F', 0, mods, true) or app.active_dialog != .project_search) return error.SearchShortcutFailed;
    const settings = dialogs.makeUserSettingsStruct(app);
    const stale = "stale";
    dialogs.onDialogEvent(app, platform.c.SWEEP_DIALOG_EV_QUERY, 0, stale, stale.len, null, 0, settings);
    if (!platform.c.sweep_dialog_smoke_type_query(platform.text(&current))) return error.SearchEditRejectedLongQuery;
    if (!std.mem.eql(u8, app.project_search.query.items, &current)) return error.SearchDidNotReceiveLongQuery;

    const deadline = platform.tickMs() + 3000;
    while (true) {
        if (platform.tickMs() >= deadline) return error.SearchDidNotFinish;
        platform.c.sweep_window_smoke_pump();
        if (app.project_search.job) |job| {
            if (!job.ready.load(.acquire) or job.cancelled.load(.acquire)) continue;
            const results = job.results orelse return error.SearchFailed;
            const matches = results.matches.items;
            if (matches.len != 1 or matches[0].line != 1 or matches[0].column != 3) return error.SearchDidNotReplaceStaleQuery;
            break;
        }
    }
    platform.c.sweep_dialog_close();
    dialogs.onDialogEvent(app, platform.c.SWEEP_DIALOG_EV_CHOOSE, 0, null, 0, null, 0, settings);
    const doc = app.activeEditorDoc() orelse return error.NoEditorDocument;
    if (!std.mem.eql(u8, doc.path orelse "", file) or doc.cursors.primarySelection().head != 10) return error.SearchDidNotJumpToMatch;

    const folded = try std.fs.path.join(app.gpa, &.{ root, "Fixture.txt" });
    defer app.gpa.free(folded);
    if (platform.c.sweep_path_exists(folded.ptr, folded.len) and app.findDocByPath(folded) != doc) return error.DidNotReuseCaseInsensitiveAlias;
    try cwd.deleteFile(io, file);
    if (app.findDocByPath(file) != doc or app.findDocByPath(folded) != null) return error.ReusedUnverifiedCaseAlias;

    open(app);
    if (app.active_dialog != .project_search) return error.SearchReopenFailed;
    dialogs.onDialogEvent(app, platform.c.SWEEP_DIALOG_EV_QUERY, 0, &current, current.len, null, 0, settings);
    platform.c.sweep_dialog_close();
    dialogs.onDialogEvent(app, platform.c.SWEEP_DIALOG_EV_CANCEL, 0, null, 0, null, 0, settings);
    if (app.active_dialog != .none or app.project_search.query.items.len != 0) return error.SearchCancelFailed;
    if (app.project_search.job) |job| {
        if (!job.cancelled.load(.acquire)) return error.SearchWorkerNotCancelled;
    }
}
