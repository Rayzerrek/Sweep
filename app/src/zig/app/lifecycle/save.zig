const std = @import("std");
const platform = @import("../../windows/platform.zig");
const doc_mod = @import("../../editor/document.zig");
const format_save = @import("../format_save.zig");
const formatter = @import("../formatter.zig");
const lsp = @import("../lsp.zig");
const session_mod = @import("../session.zig");
const workspace_trust = @import("../workspace_trust.zig");
const app_mod = @import("../state.zig");
const lifecycle_startup = @import("startup.zig");
const lifecycle_workspace = @import("workspace.zig");
const ui_dialogs = @import("../ui/dialogs.zig");
const ui_layout = @import("../ui/layout.zig");
const ui_lsp = @import("../ui/lsp_bridge.zig");

const App = app_mod.App;
const Document = doc_mod.Document;

pub fn saveDocument(app: *App, doc: *Document, force_dialog: bool, after: format_save.After) void {
    beginSave(app, doc, force_dialog, after) catch |err| {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Save Failed", @errorName(err));
        finishSave(app, doc.id, after, false);
    };
}

fn beginSave(app: *App, doc: *Document, force_dialog: bool, after: format_save.After) !void {
    if (!lifecycle_startup.ensureDocLoaded(app, doc)) {
        finishSave(app, doc.id, after, false);
        return;
    }
    if (force_dialog) {
        if (findSaveJob(app, doc.id)) |job| {
            if (job.after != .none) return;
        }
    }
    if (force_dialog or doc.path == null) {
        ui_dialogs.prepareForModal(app, false);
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
            finishSave(app, doc.id, after, false);
            return;
        }
        try lifecycle_workspace.setDocumentPath(app, doc, path_buf[0..out_len]);
        doc.disk_digest = null;
        doc.disk_conflict = false;
    }
    if (!canWriteDocument(app, doc)) {
        finishSave(app, doc.id, after, false);
        return;
    }
    const path = doc.path.?;

    // Repeated requests for the current snapshot share one subprocess.
    if (findSaveJob(app, doc.id)) |job| {
        job.save_requested = true;
        if (after != .none) job.after = after;
        job.discarded = false;
        job.repeat_revision = if (saveSnapshotMatches(doc, path, job)) null else doc.table.revision;
        return;
    }

    const bytes = try doc.exportBytes(app.gpa);
    var warning: ?[]const u8 = null;
    if (app.settings.format_on_save and !doc.usesLargeFileMode() and bytes.len != 0 and bytes.len <= formatter.max_bytes and formatter.supports(path)) {
        if (startFormatJob(app, doc, path, bytes, after, true)) |_| {
            return; // The job owns bytes.
        } else |err| {
            if (err != error.WorkspaceRestricted) warning = "Could not start formatter; saved without formatting.";
        }
    }
    defer app.gpa.free(bytes);
    finishSave(app, doc.id, after, persistDocument(app, doc, path, bytes, warning));
}

pub fn formatDocument(app: *App, doc: *Document) void {
    const path = doc.path orelse {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_WARNING, "Format Document", "Save the document with a supported file extension first.");
        return;
    };
    if (!formatter.supports(path) or doc.usesLargeFileMode()) {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_WARNING, "Format Document", "No compatible formatter, or the document is too large.");
        return;
    }
    if (findSaveJob(app, doc.id) != null or doc.table.totalBytes() == 0) return;
    startFormatJob(app, doc, path, null, .none, false) catch |err| switch (err) {
        error.WorkspaceRestricted => ui_layout.showToast(app, platform.c.SWEEP_NOTICE_INFO, "Format Document Restricted", "External tools require a trusted folder. See Workspace: Show Trust Status."),
        else => ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Format Document", "Could not start formatter."),
    };
}

pub fn showToolStatus(app: *App, doc_opt: ?*const Document) void {
    const doc = doc_opt orelse return ui_layout.showToast(app, platform.c.SWEEP_NOTICE_INFO, "Tools: Show Status", "Open a saved file first.");
    const path = doc.path orelse return ui_layout.showToast(app, platform.c.SWEEP_NOTICE_INFO, "Tools: Show Status", "Save the file first.");
    var scratch: workspace_trust.Paths = .{};
    app.trust.ensureLoaded(app.gpa);
    const granted = app.trust.authorize(app.tree.root_path, path, false, &scratch) catch {
        return ui_layout.showToast(app, platform.c.SWEEP_NOTICE_INFO, "Tools: Show Status", "External tools require a trusted folder.");
    };
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const gpa = arena.allocator();
    var io: std.Io.Threaded = .init_single_threaded;
    defer io.deinit();
    const large = doc.usesLargeFileMode();
    const format_text = if (large)
        "Disabled for large files"
    else if (!formatter.supports(path))
        "Unsupported file type"
    else blk: {
        const result = formatter.resolveDetailed(gpa, io.io(), granted.path, granted.folder) catch break :blk "Discovery failed";
        break :blk switch (result) {
            .selected => |tool| std.fmt.allocPrint(gpa, "{s}\r\n{s}", .{ tool.name, tool.argv[0] }) catch return,
            .missing => "No compatible formatter found",
            .ambiguous => "Several formatters are equally preferred; none selected",
        };
    };
    const status = app.lsp.statusFor(doc);
    const lsp_text = if (status) |server| blk: {
        var image_buf: workspace_trust.PathBuffer = undefined;
        const image = app.lsp.serverPathFor(doc, &image_buf);
        break :blk std.fmt.allocPrint(gpa, "{s} ({s}){s}{s}", .{
            server.name_buf[0..server.name_len], @tagName(server.phase), if (image.len != 0) "\r\n" else "", image,
        }) catch return;
    } else if (!app.lsp_enabled or large)
        "Disabled"
    else if (!lsp.supports(path))
        "Unsupported file type"
    else
        "No active server (use LSP: Restart Language Servers to retry)";

    var linter_buf: [lsp.max_doc_servers]lsp.LinterStatus = undefined;
    const linters = app.lsp.linterStatusesFor(doc, &linter_buf);
    const linter_text = if (!app.lsp_enabled or large)
        "Disabled"
    else if (linters.len == 0)
        "None active"
    else blk: {
        var list: std.ArrayList(u8) = .empty;
        for (linters, 0..) |ls, i| {
            if (i > 0) list.appendSlice(gpa, "\r\n") catch return;
            var lpath_buf: workspace_trust.PathBuffer = undefined;
            const lpath = app.lsp.serverPathForToken(ls.token, &lpath_buf);
            const entry = std.fmt.allocPrint(gpa, "{s} ({s}){s}{s}", .{
                ls.status.name(), @tagName(ls.status.phase),
                if (lpath.len != 0) " — " else "",
                lpath,
            }) catch return;
            list.appendSlice(gpa, entry) catch return;
        }
        break :blk list.items;
    };

    const report = std.fmt.allocPrint(gpa, "Project: {s}\r\n\r\nLSP: {s}\r\n\r\nLinters: {s}\r\n\r\nFormatter: {s}\r\nFormat on save: {s}", .{
        app.lsp.sessionRootFor(doc) orelse granted.folder, lsp_text, linter_text, format_text, if (app.settings.format_on_save) "On" else "Off",
    }) catch return;
    ui_dialogs.prepareForModal(app, false);
    platform.c.sweep_window_tool_status(platform.text(report));
}

pub fn findSaveJob(app: *const App, doc_id: u32) ?*format_save.Job {
    var next = app.save_jobs;
    while (next) |job| : (next = job.next) {
        if (job.doc_id == doc_id) return job;
    }
    return null;
}

fn startFormatJob(app: *App, doc: *const Document, path: []const u8, snapshot: ?[]u8, after: format_save.After, save_requested: bool) !void {
    var scratch: workspace_trust.Paths = .{};
    app.trust.ensureLoaded(app.gpa);
    const granted = try app.trust.authorize(app.tree.root_path, path, save_requested, &scratch);
    const bytes = snapshot orelse try doc.exportBytes(app.gpa);
    errdefer if (snapshot == null) app.gpa.free(bytes);
    const target = platform.c.sweep_window_formatter_target() orelse return error.NoWindow;
    const job = try app.gpa.create(format_save.Job);
    errdefer app.gpa.destroy(job);
    const owned_path = try app.gpa.dupe(u8, path);
    errdefer app.gpa.free(owned_path);
    const tool_folder = try app.gpa.dupe(u8, granted.folder);
    errdefer app.gpa.free(tool_folder);
    const tool_path = try app.gpa.dupe(u8, granted.path);
    errdefer app.gpa.free(tool_path);
    job.* = .{
        .doc_id = doc.id,
        .revision = doc.table.revision,
        .path = owned_path,
        .tool_folder = tool_folder,
        .tool_path = tool_path,
        .input = bytes,
        .target = target,
        .next = app.save_jobs,
        .after = after,
        .save_requested = save_requested,
    };
    try job.start();
    app.save_jobs = job;
}

fn saveSnapshotMatches(doc: *const Document, path: []const u8, job: *const format_save.Job) bool {
    return doc.table.revision == job.revision and std.mem.eql(u8, path, job.path);
}

pub fn onFormatterDone(ctx: ?*anyopaque, completed: ?*anyopaque) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    var link = &app.save_jobs;
    while (link.*) |job| : (link = &job.next) {
        if (@as(*anyopaque, @ptrCast(job)) != completed) continue;
        link.* = job.next;
        job.thread.join();
        defer job.destroy(app.gpa);
        if (job.discarded) return;
        const doc = app.findDoc(job.doc_id) orelse {
            finishSave(app, job.doc_id, job.after, false);
            return;
        };
        if (job.repeat_revision) |revision| {
            if (revision == doc.table.revision) {
                saveDocument(app, doc, false, job.after);
                return;
            }
        }
        const path = doc.path orelse "";
        if (job.repeat_revision != null or !saveSnapshotMatches(doc, path, job)) {
            if (job.save_requested) {
                ui_layout.showToast(app, platform.c.SWEEP_NOTICE_WARNING, "Save Canceled", "Document changed during formatting. Save again.");
            } else {
                ui_layout.showToast(app, platform.c.SWEEP_NOTICE_WARNING, "Format Canceled", "Document changed during formatting.");
            }
            finishSave(app, doc.id, job.after, false);
            return;
        }

        if (job.save_requested and !canWriteDocument(app, doc)) {
            finishSave(app, doc.id, job.after, false);
            return;
        }
        if (job.revoked.load(.acquire) or (job.result == .formatted and !workspace_trust.matchesFile(job.tool_path, path))) {
            if (job.save_requested) finishSave(app, doc.id, job.after, persistDocument(app, doc, path, job.input, null));
            return;
        }

        var bytes: []const u8 = job.input;
        var warning = if (job.save_requested) job.result.warning() else job.result.issue();
        if (job.result == .formatted) {
            const formatted = job.formattedBytes();
            const changed = doc.applyFormatted(app.gpa, bytes, formatted, platform.tickMs()) catch blk: {
                warning = if (job.save_requested) "Could not apply formatter output; saved without formatting." else "Could not apply formatter output.";
                break :blk false;
            };
            if (changed) {
                bytes = formatted;
                afterFormatEdit(app, doc);
                if (!job.save_requested) ui_lsp.markDocChanged(app, doc) else lifecycle_startup.scheduleSession(app);
            }
        }
        if (job.save_requested) {
            finishSave(app, doc.id, job.after, persistDocument(app, doc, path, bytes, warning));
        } else {
            ui_layout.updateWindowTitle(app);
            if (warning) |message| ui_layout.showToast(app, platform.c.SWEEP_NOTICE_WARNING, "Format Document", message);
            platform.c.sweep_window_invalidate();
        }
        return;
    }
}

fn afterFormatEdit(app: *App, doc: *Document) void {
    if (ui_lsp.focusedEditorDocument(app) == doc) {
        ui_lsp.dismissCompletion(app);
        if (app.panes.focusedLeaf()) |pane| ui_layout.ensureCaretVisible(app, doc, pane);
    }
    if (doc.search.query.items.len != 0) {
        doc.search.findAll(app.gpa, &doc.table, doc.cursors.primarySelection().head) catch {};
        if (app.active_dialog == .find_replace and app.activeEditorDoc() == doc) {
            const current: u32 = if (doc.search.active_match) |idx| @intCast(idx + 1) else 0;
            platform.c.sweep_dialog_update_match_status(current, @intCast(doc.search.matches.items.len));
        }
    }
}

fn canWriteDocument(app: *App, doc: *const Document) bool {
    if (!doc.disk_conflict) return true;
    ui_layout.showToast(app, platform.c.SWEEP_NOTICE_WARNING, "Save Canceled", "File changed on disk. Use Save As to keep your version.");
    return false;
}

fn persistDocument(app: *App, doc: *Document, target_path: []const u8, bytes: []const u8, warning: ?[]const u8) bool {
    const normalized = prepareEditorConfigSave(app, doc, bytes) catch |err| {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Save Failed", @errorName(err));
        platform.c.sweep_window_invalidate();
        return false;
    };
    defer if (normalized) |owned| app.gpa.free(owned);
    const saved_bytes = normalized orelse bytes;
    platform.writeFile(target_path, saved_bytes) catch |err| {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Save Failed", @errorName(err));
        ui_layout.updateWindowTitle(app);
        platform.c.sweep_window_invalidate();
        return false;
    };
    doc.markSaved();
    doc.disk_digest = session_mod.digest(saved_bytes);
    doc.disk_generation +%= 1;
    if (doc.recovery_key != null) {
        // Only rememberSession deletes the snapshot, after session.json drops it.
        if (!lifecycle_startup.flushSession(app)) lifecycle_startup.scheduleSession(app);
    } else {
        lifecycle_startup.scheduleSession(app);
    }
    app.lsp.saved(app.gpa, doc);
    ui_layout.updateWindowTitle(app);
    if (warning) |message| {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_WARNING, "Saved", message);
    } else {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_SUCCESS, "Saved", doc.display_name);
    }
    platform.c.sweep_window_invalidate();
    return true;
}

fn prepareEditorConfigSave(app: *App, doc: *Document, bytes: []const u8) !?[]u8 {
    const normalized = (try doc.normalizedSaveBytes(app.gpa, bytes)) orelse return null;
    errdefer app.gpa.free(normalized);
    // Keep undo, the recovery snapshot, and the LSP buffer in sync with disk.
    if (try doc.applyFormatted(app.gpa, bytes, normalized, platform.tickMs())) {
        afterFormatEdit(app, doc);
        ui_lsp.markDocChanged(app, doc);
    }
    return normalized;
}

fn finishSave(app: *App, doc_id: u32, after: format_save.After, saved: bool) void {
    switch (after) {
        .none => {},
        .close_tab => if (saved) lifecycle_workspace.closeDocById(app, doc_id, true) catch {},
        .quit => if (saved) platform.c.sweep_window_close() else cancelQuitDiscards(app),
    }
}

pub fn cancelQuitDiscards(app: *App) void {
    if (app.quit_discarded.items.len == 0) return;
    app.quit_discarded.clearRetainingCapacity();
    lifecycle_startup.scheduleSession(app);
}
