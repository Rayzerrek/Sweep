const std = @import("std");
const platform = @import("../../windows/platform.zig");
const doc_mod = @import("../../editor/document.zig");
const fuzzy = @import("../../workspace/fuzzy.zig");
const theme = @import("../../workspace/theme.zig");
const commands = @import("../../workspace/commands.zig");
const file_tree = @import("../../workspace/file_tree.zig");
const format_save = @import("../format_save.zig");
const app_mod = @import("../state.zig");
const lifecycle_save = @import("../lifecycle/save.zig");
const lifecycle_terminal = @import("../lifecycle/terminal.zig");
const lifecycle_workspace = @import("../lifecycle/workspace.zig");
const ui_commands = @import("commands.zig");
const ui_layout = @import("layout.zig");
const ui_lsp = @import("lsp_bridge.zig");
const input_pointer = @import("../input/pointer.zig");

const App = app_mod.App;
const ActiveDialog = app_mod.ActiveDialog;
const CommandId = commands.CommandId;
const Selection = doc_mod.Selection;

pub fn clearDialogBuffers(app: *App) void {
    app.dialog_items.clearRetainingCapacity();
}

pub fn makeUserSettingsStruct(app: *const App) platform.UserSettings {
    var us = std.mem.zeroes(platform.UserSettings);
    us.editor_font_size = app.settings.editor_font_size;
    us.terminal_font_size = app.settings.terminal_font_size;
    us.tab_size = if (app.activeEditorDoc()) |d| d.tab_size else app.settings.tab_size;
    us.insert_spaces = app.settings.insert_spaces;
    us.show_line_numbers = app.settings.show_line_numbers;
    us.highlight_active_line = app.settings.highlight_active_line;
    us.cursor_blink = app.settings.cursor_blink;
    us.theme_mode = switch (app.settings.theme) {
        .dark => 0,
        .light => 1,
        .auto => 2,
    };
    us.transparent_background = app.settings.transparent_background;
    @memcpy(&us.font_family, &app.settings.font_family);
    return us;
}

pub fn filterCommandPaletteItems(app: *App, query: []const u8) !void {
    clearDialogBuffers(app);
    const Scored = struct { idx: usize, score: i32 };
    var matches_buf: [commands.catalog.len]Scored = undefined;
    var match_count: usize = 0;

    for (commands.catalog, 0..) |cmd, idx| {
        if (fuzzy.matchScore(query, cmd.label)) |score| {
            matches_buf[match_count] = .{ .idx = idx, .score = score };
            match_count += 1;
        }
    }
    const matches = matches_buf[0..match_count];
    const Cmp = struct {
        fn less(_: void, a: Scored, b: Scored) bool {
            return a.score > b.score;
        }
    };
    std.mem.sort(Scored, matches, {}, Cmp.less);

    try app.dialog_items.ensureUnusedCapacity(app.gpa, matches.len);
    for (matches) |m| {
        const cmd = commands.catalog[m.idx];
        app.dialog_items.appendAssumeCapacity(.{
            .value = @backingInt(cmd.id),
            .label = platform.text(cmd.label),
            .detail = platform.text(cmd.shortcut),
        });
    }
}

pub fn filterQuickOpenItems(app: *App, raw_query: []const u8) !void {
    clearDialogBuffers(app);
    const parsed = fuzzy.splitPathAndLine(raw_query);

    var storage: [128]file_tree.RankedFile = undefined;
    const matches = app.tree.rankFiles(parsed.query, &storage);
    try app.dialog_items.ensureUnusedCapacity(app.gpa, matches.len);
    for (matches) |m| {
        const node = &app.tree.nodes.items[m.node_idx];
        app.dialog_items.appendAssumeCapacity(.{
            .value = @intCast(m.node_idx),
            .label = platform.text(node.name),
            .detail = platform.text(node.rel_path),
        });
    }
}

pub fn prepareForModal(app: *App, close_existing_dialog: bool) void {
    defer lifecycle_workspace.resumeWorkspaceIndex(app);
    app.editor_chord_deadline = null;
    input_pointer.clearPointerPress(app);
    ui_lsp.dismissCompletion(app);
    ui_lsp.clearHover(app);
    app.context_menu.close();
    if (close_existing_dialog and app.active_dialog != .none) {
        app.active_dialog = .none;
        platform.c.sweep_dialog_close();
    }
}

pub fn openDialog(app: *App, dialog_kind: ActiveDialog, req: platform.c.SweepDialogRequest) void {
    prepareForModal(app, false);
    app.active_dialog = dialog_kind;
    if (platform.c.sweep_dialog_open(req) != 0) app.active_dialog = .none;
    platform.c.sweep_window_invalidate();
}

pub fn openCommandPalette(app: *App) void {
    filterCommandPaletteItems(app, "") catch return;
    openDialog(app, .command_palette, .{
        .kind = platform.c.SWEEP_DIALOG_COMMAND_PALETTE,
        .selected = 0,
        .title = platform.text("Command Palette"),
        .description = platform.text(""),
        .initial_query = platform.text(""),
        .replace_text = platform.text(""),
        .items = app.dialog_items.items.ptr,
        .item_count = app.dialog_items.items.len,
        .settings = makeUserSettingsStruct(app),
        .palette = ui_layout.currentChromeStruct(app),
        .find_replace_mode = false,
        .find_case_sensitive = false,
        .find_whole_word = false,
        .match_current = 0,
        .match_total = 0,
    });
}

pub fn openQuickOpen(app: *App) void {
    app.quick_open_query.clearRetainingCapacity();
    filterQuickOpenItems(app, "") catch return;
    openDialog(app, .quick_open, .{
        .kind = platform.c.SWEEP_DIALOG_QUICK_OPEN,
        .selected = 0,
        .title = platform.text("Quick Open"),
        .description = platform.text(""),
        .initial_query = platform.text(""),
        .replace_text = platform.text(""),
        .items = if (app.dialog_items.items.len > 0) app.dialog_items.items.ptr else null,
        .item_count = app.dialog_items.items.len,
        .settings = makeUserSettingsStruct(app),
        .palette = ui_layout.currentChromeStruct(app),
        .find_replace_mode = false,
        .find_case_sensitive = false,
        .find_whole_word = false,
        .match_current = 0,
        .match_total = 0,
    });
}

pub fn updateQuickOpenItems(app: *App, query: []const u8) void {
    filterQuickOpenItems(app, query) catch {};
    platform.c.sweep_dialog_update_items(
        if (app.dialog_items.items.len > 0) app.dialog_items.items.ptr else null,
        app.dialog_items.items.len,
        0,
    );
}

pub fn openGoToLine(app: *App) void {
    openDialog(app, .goto_line, .{
        .kind = platform.c.SWEEP_DIALOG_QUICK_INPUT,
        .selected = 0,
        .title = platform.text("Go to Line[:Column]"),
        .description = platform.text("Enter line number (e.g. 42 or 42:10)"),
        .initial_query = platform.text(""),
        .replace_text = platform.text(""),
        .items = null,
        .item_count = 0,
        .settings = makeUserSettingsStruct(app),
        .palette = ui_layout.currentChromeStruct(app),
        .find_replace_mode = false,
        .find_case_sensitive = false,
        .find_whole_word = false,
        .match_current = 0,
        .match_total = 0,
    });
}

pub fn openFindReplace(app: *App, replace_mode: bool) void {
    const doc = app.activeEditorDoc() orelse return;
    const prim = doc.cursors.primarySelection();
    if (!prim.isEmpty() and prim.end() - prim.start() < 256) {
        var sel_buf: [256]u8 = undefined;
        const n = doc.table.copyRange(prim.start(), prim.end(), &sel_buf);
        const sb = sel_buf[0..n];
        if (std.mem.indexOfScalar(u8, sb, '\n') == null) {
            app.search_query.clearRetainingCapacity();
            app.search_query.appendSlice(app.gpa, sb) catch {};
            doc.search.setQuery(app.gpa, sb) catch {};
            doc.search.findAll(app.gpa, &doc.table, prim.start()) catch {};
        }
    }
    const cur: u32 = if (doc.search.active_match) |idx| @intCast(idx + 1) else 0;
    const tot: u32 = @intCast(doc.search.matches.items.len);
    openDialog(app, .find_replace, .{
        .kind = platform.c.SWEEP_DIALOG_FIND_REPLACE,
        .selected = 0,
        .title = platform.text("Find"),
        .description = platform.text(""),
        .initial_query = platform.text(app.search_query.items),
        .replace_text = platform.text(app.replace_query.items),
        .items = null,
        .item_count = 0,
        .settings = makeUserSettingsStruct(app),
        .palette = ui_layout.currentChromeStruct(app),
        .find_replace_mode = replace_mode,
        .find_case_sensitive = doc.search.options.case_sensitive,
        .find_whole_word = doc.search.options.whole_word,
        .match_current = cur,
        .match_total = tot,
    });
}

pub fn openSettings(app: *App) void {
    lifecycle_terminal.ensureShellProfilesLoaded(app);
    openDialog(app, .settings, .{
        .kind = platform.c.SWEEP_DIALOG_SETTINGS,
        .selected = 0,
        .title = platform.text("Settings"),
        .description = platform.text(""),
        .initial_query = platform.text(""),
        .replace_text = platform.text(""),
        .items = null,
        .item_count = 0,
        .settings = makeUserSettingsStruct(app),
        .palette = ui_layout.currentChromeStruct(app),
        .find_replace_mode = false,
        .find_case_sensitive = false,
        .find_whole_word = false,
        .match_current = 0,
        .match_total = 0,
    });
}

pub fn openQuickInput(app: *App, kind: ActiveDialog, title: []const u8, desc: []const u8, initial: []const u8) void {
    openDialog(app, kind, .{
        .kind = platform.c.SWEEP_DIALOG_QUICK_INPUT,
        .selected = 0,
        .title = platform.text(title),
        .description = platform.text(desc),
        .initial_query = platform.text(initial),
        .replace_text = platform.text(""),
        .items = null,
        .item_count = 0,
        .settings = makeUserSettingsStruct(app),
        .palette = ui_layout.currentChromeStruct(app),
        .find_replace_mode = false,
        .find_case_sensitive = false,
        .find_whole_word = false,
        .match_current = 0,
        .match_total = 0,
    });
}

pub fn openConfirmCloseDialog(app: *App, file_name: []const u8) void {
    var msg_buf: [512]u8 = undefined;
    const desc = std.fmt.bufPrint(&msg_buf, "Do you want to save changes to '{s}' before closing?", .{file_name}) catch "Save changes before closing?";
    openDialog(app, .confirm_close, .{
        .kind = platform.c.SWEEP_DIALOG_CONFIRM_CLOSE,
        .selected = 0,
        .title = platform.text("Unsaved Changes"),
        .description = platform.text(desc),
        .initial_query = platform.text(""),
        .replace_text = platform.text(""),
        .items = null,
        .item_count = 0,
        .settings = makeUserSettingsStruct(app),
        .palette = ui_layout.currentChromeStruct(app),
        .find_replace_mode = false,
        .find_case_sensitive = false,
        .find_whole_word = false,
        .match_current = 0,
        .match_total = 0,
    });
}

pub fn onDialogEvent(
    ctx: ?*anyopaque,
    ev: u32,
    value: u32,
    text_ptr: [*c]const u8,
    len: usize,
    text2_ptr: [*c]const u8,
    len2: usize,
    us: platform.UserSettings,
) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    defer lifecycle_workspace.resumeWorkspaceIndex(app);
    const t1 = if (text_ptr != null and len > 0) text_ptr[0..len] else "";
    const t2 = if (text2_ptr != null and len2 > 0) text2_ptr[0..len2] else "";

    switch (ev) {
        platform.c.SWEEP_DIALOG_EV_TRUST_FOLDER => ui_commands.acceptWorkspaceTrust(app, t1),
        platform.c.SWEEP_DIALOG_EV_CANCEL => {
            if (app.active_dialog == .find_replace) {
                if (app.activeEditorDoc()) |d| d.search.clear();
            }
            app.pending_close_doc_id = null;
            app.pending_quit_after_close = false;
            lifecycle_save.cancelQuitDiscards(app);
            app.active_dialog = .none;
            platform.c.sweep_window_invalidate();
        },
        platform.c.SWEEP_DIALOG_EV_QUERY => {
            if (app.active_dialog == .command_palette) {
                filterCommandPaletteItems(app, t1) catch {};
                platform.c.sweep_dialog_update_items(
                    if (app.dialog_items.items.len > 0) app.dialog_items.items.ptr else null,
                    app.dialog_items.items.len,
                    0,
                );
            } else if (app.active_dialog == .quick_open) {
                app.quick_open_query.clearRetainingCapacity();
                app.quick_open_query.appendSlice(app.gpa, t1) catch {};
                updateQuickOpenItems(app, t1);
            } else if (app.active_dialog == .find_replace) {
                app.search_query.clearRetainingCapacity();
                app.search_query.appendSlice(app.gpa, t1) catch {};
                if (app.activeEditorDoc()) |doc| {
                    doc.search.setQuery(app.gpa, t1) catch {};
                    doc.search.findAll(app.gpa, &doc.table, doc.cursors.primarySelection().start()) catch {};
                    const cur: u32 = if (doc.search.active_match) |idx| @intCast(idx + 1) else 0;
                    platform.c.sweep_dialog_update_match_status(cur, @intCast(doc.search.matches.items.len));
                    platform.c.sweep_window_invalidate();
                }
            }
        },
        platform.c.SWEEP_DIALOG_EV_CHOOSE => {
            const dlg = app.active_dialog;
            app.active_dialog = .none;
            switch (dlg) {
                .command_palette => {
                    const cmd: CommandId = @fromBackingInt(@intCast(value));
                    ui_commands.executeCommand(app, cmd);
                },
                .quick_open => {
                    if (value < app.tree.nodes.items.len) {
                        const node = app.tree.nodes.items[value];
                        lifecycle_workspace.openFile(app, node.full_path) catch {};
                        const parsed = fuzzy.splitPathAndLine(t1);
                        if (parsed.line) |ln| {
                            if (app.activeEditorDoc()) |doc| {
                                const off = doc.table.lineColToOffset(ln -| 1, 0);
                                doc.cursors.setSingle(app.gpa, Selection.caret(off)) catch {};
                                if (app.panes.focusedLeaf()) |l| ui_layout.ensureCaretVisible(app, doc, l);
                            }
                        }
                    }
                },
                .goto_line => {
                    if (app.activeEditorDoc()) |doc| {
                        var it = std.mem.splitScalar(u8, std.mem.trim(u8, t1, " \t"), ':');
                        if (it.next()) |line_s| {
                            if (std.fmt.parseInt(usize, line_s, 10)) |ln| {
                                const col: usize = if (it.next()) |cs| (std.fmt.parseInt(usize, cs, 10) catch 1) -| 1 else 0;
                                const off = doc.table.lineColToOffset(ln -| 1, col);
                                doc.cursors.setSingle(app.gpa, Selection.caret(off)) catch {};
                                if (app.panes.focusedLeaf()) |l| ui_layout.ensureCaretVisible(app, doc, l);
                                ui_layout.resetCursorBlink(app);
                            } else |_| {}
                        }
                    }
                },
                .sidebar_rename => {
                    const new_name = std.mem.trim(u8, t1, " \t\r\n");
                    const old_path = app.sidebar_target_path.items;
                    if (new_name.len > 0 and old_path.len > 0 and !std.mem.eql(u8, new_name, app_mod.baseName(old_path))) {
                        if (!file_tree.isSafeRelativeName(new_name, false)) {
                            ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Invalid Name", "Name cannot contain path separators or traversal segments.");
                            platform.c.sweep_window_invalidate();
                            return;
                        }
                        const parent = std.fs.path.dirname(old_path) orelse "";
                        const new_path_res = if (parent.len > 0)
                            std.fs.path.join(app.gpa, &.{ parent, new_name })
                        else
                            app.gpa.dupe(u8, new_name);
                        if (new_path_res) |new_path| {
                            defer app.gpa.free(new_path);
                            if (platform.c.sweep_rename_path(old_path.ptr, old_path.len, new_path.ptr, new_path.len)) {
                                for (app.docs.items) |d| {
                                    if (d.path) |dp| {
                                        if (std.ascii.eqlIgnoreCase(dp, old_path)) {
                                            lifecycle_workspace.setDocumentPath(app, d, new_path) catch {};
                                        } else if (app.sidebar_target_is_dir and dp.len > old_path.len and (dp[old_path.len] == '\\' or dp[old_path.len] == '/') and std.ascii.eqlIgnoreCase(dp[0..old_path.len], old_path)) {
                                            if (std.fmt.allocPrint(app.gpa, "{s}{s}", .{ new_path, dp[old_path.len..] })) |updated| {
                                                defer app.gpa.free(updated);
                                                lifecycle_workspace.setDocumentPath(app, d, updated) catch {};
                                            } else |_| {}
                                        }
                                    }
                                }
                                ui_layout.updateWindowTitle(app);
                                lifecycle_workspace.refreshFileTree(app, null) catch {};
                                ui_layout.showToast(app, platform.c.SWEEP_NOTICE_SUCCESS, "Renamed", new_name);
                            } else {
                                ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Rename Failed", new_name);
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
            const font_changed = !std.mem.eql(u8, new_fam, app.settings.fontFamilySlice()) or
                us.editor_font_size != app.settings.editor_font_size or
                us.terminal_font_size != app.settings.terminal_font_size;

            app.settings.editor_font_size = @intCast(std.math.clamp(us.editor_font_size, 9, 32));
            app.settings.terminal_font_size = @intCast(std.math.clamp(us.terminal_font_size, 9, 32));
            const new_tab_size: u8 = @intCast(std.math.clamp(us.tab_size, 2, 8));
            const prev_shown_tab_size: u8 = if (app.activeEditorDoc()) |d| d.tab_size else app.settings.tab_size;
            if (new_tab_size != prev_shown_tab_size) {
                app.tab_size_overridden = true;
                app.settings.tab_size = new_tab_size;
            } else if (app.tab_size_overridden) {
                app.settings.tab_size = new_tab_size;
            }
            app.settings.insert_spaces = us.insert_spaces;
            app.settings.show_line_numbers = us.show_line_numbers;
            app.settings.highlight_active_line = us.highlight_active_line;
            app.settings.cursor_blink = us.cursor_blink;
            if (app.settings.transparent_background != us.transparent_background) {
                app.settings.transparent_background = us.transparent_background;
                platform.c.sweep_window_set_transparent_background(us.transparent_background);
            }
            app.settings.setFontFamily(new_fam);
            const new_theme: theme.Choice = switch (us.theme_mode) {
                0 => .dark,
                1 => .light,
                else => .auto,
            };
            if (new_theme != app.settings.theme) {
                if (new_theme == .auto) ui_layout.refreshSystemAppearance(app);
                ui_layout.saveThemeChoice(app, new_theme);
            }

            for (app.docs.items) |d| {
                d.tab_size = lifecycle_workspace.effectiveTabSize(app, d.language);
                d.insert_spaces = app.settings.insert_spaces;
                d.auto_closing_brackets = app.settings.auto_closing_brackets;
                d.auto_indent = app.settings.auto_indent;
            }
            ui_layout.syncPlatformThemeAndMetrics(app);
            if (font_changed) ui_layout.applyFontSettings(app) else ui_layout.layoutWorkspace(app);
            ui_layout.resetCursorBlink(app);
            platform.c.sweep_window_invalidate();
        },
        platform.c.SWEEP_DIALOG_EV_FIND_NEXT,
        platform.c.SWEEP_DIALOG_EV_FIND_PREV,
        platform.c.SWEEP_DIALOG_EV_FIND_OPTIONS,
        => {
            const doc = app.activeEditorDoc() orelse return;
            if (ev == platform.c.SWEEP_DIALOG_EV_FIND_OPTIONS) {
                doc.search.options.case_sensitive = (value & 1) != 0;
                doc.search.options.whole_word = (value & 2) != 0;
            }
            doc.search.setQuery(app.gpa, t1) catch {};
            doc.search.findAll(app.gpa, &doc.table, doc.cursors.primarySelection().head) catch {};
            const match_opt = if (ev == platform.c.SWEEP_DIALOG_EV_FIND_PREV)
                doc.search.prevMatch()
            else if (ev == platform.c.SWEEP_DIALOG_EV_FIND_NEXT)
                doc.search.nextMatch()
            else if (doc.search.active_match) |idx|
                doc.search.matches.items[idx]
            else
                null;

            if (match_opt) |mr| {
                ui_layout.rememberCursor(app, doc);
                doc.cursors.setSingle(app.gpa, .{ .anchor = mr.start, .head = mr.end }) catch {};
                if (app.panes.focusedLeaf()) |l| ui_layout.ensureCaretVisible(app, doc, l);
            }
            const cur: u32 = if (doc.search.active_match) |idx| @intCast(idx + 1) else 0;
            platform.c.sweep_dialog_update_match_status(cur, @intCast(doc.search.matches.items.len));
            platform.c.sweep_window_invalidate();
        },
        platform.c.SWEEP_DIALOG_EV_FIND_SELECT_ALL => {
            app.active_dialog = .none;
            const doc = ui_lsp.focusedEditorDocument(app) orelse return;
            doc.search.setQuery(app.gpa, t1) catch return;
            ui_layout.selectFindMatches(app, doc);
        },
        platform.c.SWEEP_DIALOG_EV_REPLACE, platform.c.SWEEP_DIALOG_EV_REPLACE_ALL => {
            const doc = app.activeEditorDoc() orelse return;
            app.replace_query.clearRetainingCapacity();
            app.replace_query.appendSlice(app.gpa, t2) catch {};
            doc.search.setQuery(app.gpa, t1) catch {};
            if (doc.search.matches.items.len == 0) {
                doc.search.findAll(app.gpa, &doc.table, 0) catch {};
            }
            const now = platform.tickMs();
            const revision = doc.table.revision;
            if (ev == platform.c.SWEEP_DIALOG_EV_REPLACE) {
                _ = doc.replaceCurrent(app.gpa, t2, now) catch false;
            } else {
                _ = doc.replaceAll(app.gpa, t2, now) catch 0;
            }
            if (doc.table.revision != revision) ui_lsp.markDocChanged(app, doc);
            const cur: u32 = if (doc.search.active_match) |idx| @intCast(idx + 1) else 0;
            platform.c.sweep_dialog_update_match_status(cur, @intCast(doc.search.matches.items.len));
            ui_layout.updateWindowTitle(app);
            platform.c.sweep_window_invalidate();
        },
        platform.c.SWEEP_DIALOG_EV_SAVE_CLOSE, platform.c.SWEEP_DIALOG_EV_DISCARD_CLOSE => {
            const was_delete = app.active_dialog == .sidebar_confirm_delete;
            app.active_dialog = .none;
            if (was_delete and ev == platform.c.SWEEP_DIALOG_EV_SAVE_CLOSE) {
                const target = app.sidebar_target_path.items;
                if (target.len > 0) {
                    if (platform.c.sweep_delete_path(target.ptr, target.len)) {
                        var i: usize = app.docs.items.len;
                        while (i > 0) {
                            i -= 1;
                            const d = app.docs.items[i];
                            if (d.path) |dp| {
                                const match = std.ascii.eqlIgnoreCase(dp, target) or
                                    (app.sidebar_target_is_dir and dp.len > target.len and (dp[target.len] == '\\' or dp[target.len] == '/') and std.ascii.eqlIgnoreCase(dp[0..target.len], target));
                                if (match and !d.isDirty()) {
                                    lifecycle_workspace.closeDocById(app, d.id, true) catch {};
                                }
                            }
                        }
                        lifecycle_workspace.refreshFileTree(app, null) catch {};
                        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_SUCCESS, "Deleted", app_mod.baseName(target));
                    } else {
                        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Delete Failed", app_mod.baseName(target));
                    }
                }
                platform.c.sweep_window_invalidate();
                return;
            }
            if (app.pending_close_doc_id) |did| {
                app.pending_close_doc_id = null;
                if (ev == platform.c.SWEEP_DIALOG_EV_SAVE_CLOSE) {
                    if (app.findDoc(did)) |doc| {
                        const after: format_save.After = if (app.pending_quit_after_close) .quit else .close_tab;
                        app.pending_quit_after_close = false;
                        lifecycle_save.saveDocument(app, doc, false, after);
                        return;
                    }
                } else if (app.pending_quit_after_close) {
                    app.quit_discarded.append(app.gpa, did) catch {
                        app.pending_quit_after_close = false;
                        lifecycle_save.cancelQuitDiscards(app);
                        return;
                    };
                    if (lifecycle_save.findSaveJob(app, did)) |job| job.discarded = true;
                }
                if (!app.pending_quit_after_close) lifecycle_workspace.closeDocById(app, did, true) catch {};
            }
            if (app.pending_quit_after_close) {
                app.pending_quit_after_close = false;
                platform.c.sweep_window_close();
            }
        },
        else => {},
    }
}
