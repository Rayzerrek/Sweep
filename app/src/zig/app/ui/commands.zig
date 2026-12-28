const std = @import("std");
const platform = @import("../../windows/platform.zig");
const doc_mod = @import("../../editor/document.zig");
const commands = @import("../../workspace/commands.zig");
const pane_tree = @import("../../workspace/pane_tree.zig");
const lsp_mod = @import("../lsp.zig");
const workspace_trust = @import("../workspace_trust.zig");
const app_mod = @import("../state.zig");
const lifecycle_save = @import("../lifecycle/save.zig");
const lifecycle_reload = @import("../lifecycle/reload.zig");
const lifecycle_startup = @import("../lifecycle/startup.zig");
const lifecycle_terminal = @import("../lifecycle/terminal.zig");
const lifecycle_workspace = @import("../lifecycle/workspace.zig");
const ui_dialogs = @import("dialogs.zig");
const ui_layout = @import("layout.zig");
const ui_lsp = @import("lsp_bridge.zig");
const ui_menus = @import("menus.zig");
const ui_sidebar = @import("sidebar.zig");

const App = app_mod.App;
const Document = doc_mod.Document;
const CommandId = commands.CommandId;

pub fn executeCommand(app: *App, cmd: CommandId) void {
    const now = platform.tickMs();
    const doc_opt = app.activeEditorDoc();
    switch (cmd) {
        .new_file => _ = lifecycle_workspace.newScratchDoc(app) catch {},
        .open_file => {
            ui_dialogs.prepareForModal(app, false);
            var buf: [4096]u8 = undefined;
            var len: usize = 0;
            if (platform.c.sweep_open_file_dialog(&buf, buf.len, &len) and len > 0) {
                lifecycle_workspace.openFile(app, buf[0..len]) catch {};
            }
        },
        .open_folder => {
            ui_dialogs.prepareForModal(app, false);
            var buf: [4096]u8 = undefined;
            var len: usize = 0;
            if (platform.c.sweep_open_folder_dialog(&buf, buf.len, &len) and len > 0) {
                lifecycle_workspace.openFolder(app, buf[0..len], .explicit) catch {};
            }
        },
        .save_file => if (doc_opt) |d| {
            lifecycle_save.saveDocument(app, d, false, .none);
        },
        .save_file_as => if (doc_opt) |d| {
            lifecycle_save.saveDocument(app, d, true, .none);
        },
        .close_tab => if (doc_opt) |d| {
            lifecycle_workspace.closeDocById(app, d.id, false) catch {};
        },
        .quick_open => ui_dialogs.openQuickOpen(app),
        .goto_line => ui_dialogs.openGoToLine(app),
        .find => ui_dialogs.openFindReplace(app, false),
        .find_replace => ui_dialogs.openFindReplace(app, true),
        .find_in_files => ui_dialogs.openProjectSearch(app),
        .toggle_sidebar => {
            ui_layout.startSidebarToggle(app, !app.settings.show_sidebar);
        },
        .toggle_terminal => lifecycle_terminal.toggleTerminal(app) catch {},
        .split_terminal => lifecycle_terminal.openNewTerminalSplit(app, null),
        .kill_terminal => lifecycle_terminal.killFocusedTerminal(app),
        .open_terminal_profile => ui_menus.openShellMenu(app, false),
        .select_default_terminal_profile => ui_menus.openShellMenu(app, true),
        .split_editor_right => {
            const did = if (doc_opt) |d| d.id else null;
            splitEditorPane(app, .horizontal, did);
        },
        .split_editor_down => {
            const did = if (doc_opt) |d| d.id else null;
            splitEditorPane(app, .vertical, did);
        },
        .toggle_zoom_pane => {
            if (app.panes.zoomed_pane_id != null) {
                app.panes.zoomed_pane_id = null;
            } else {
                app.panes.zoomed_pane_id = app.panes.focused_pane_id;
            }
            ui_layout.layoutWorkspace(app);
        },
        .close_pane => lifecycle_terminal.closeFocusedPane(app),
        .next_tab => cycleTab(app, 1),
        .prev_tab => cycleTab(app, -1),
        .open_settings => ui_dialogs.openSettings(app),
        .open_config => {
            var buf: [4096]u8 = undefined;
            var len: usize = 0;
            if (!platform.c.sweep_config_path(&buf, buf.len, &len)) {
                ui_layout.showToast(app, platform.c.SWEEP_NOTICE_WARNING, "Configuration", "Could not locate config.lua.");
            } else {
                lifecycle_workspace.openFile(app, buf[0..len]) catch {};
            }
        },
        .toggle_theme => ui_layout.setTheme(app, if (ui_layout.currentAppearance(app).chrome.is_dark) .light else .dark),
        .theme_auto => ui_layout.setTheme(app, .auto),
        .theme_dark => ui_layout.setTheme(app, .dark),
        .theme_light => ui_layout.setTheme(app, .light),
        .focus_next_region => cycleRegionFocus(app, false),
        .toggle_line_numbers => app.settings.show_line_numbers = !app.settings.show_line_numbers,
        .toggle_word_wrap => {
            app.settings.word_wrap = !app.settings.word_wrap;
            ui_layout.forgetPreferredColumns(app);
            if (doc_opt) |d| {
                if (app.panes.focusedLeaf()) |leaf| ui_layout.ensureCaretVisible(app, d, leaf);
            }
        },
        .toggle_cursor_blink => {
            app.settings.cursor_blink = !app.settings.cursor_blink;
            ui_layout.resetCursorBlink(app);
        },
        .select_next_occurrence => if (doc_opt) |d| {
            ui_layout.rememberCursor(app, d);
            _ = d.selectNextOccurrence(app.gpa) catch {};
            if (app.panes.focusedLeaf()) |leaf| ui_layout.ensureCaretVisible(app, d, leaf);
        },
        .toggle_line_comment => if (doc_opt) |d| {
            d.toggleLineComment(app.gpa, now) catch {};
            ui_lsp.markDocChanged(app, d);
        },
        .move_line_up => if (doc_opt) |d| {
            d.moveLinesUp(app.gpa, now) catch {};
            ui_lsp.markDocChanged(app, d);
        },
        .move_line_down => if (doc_opt) |d| {
            d.moveLinesDown(app.gpa, now) catch {};
            ui_lsp.markDocChanged(app, d);
        },
        .duplicate_line, .copy_line_up => if (doc_opt) |d| {
            const revision = d.table.revision;
            if (cmd == .copy_line_up) d.duplicateLinesUp(app.gpa, now) catch {} else d.duplicateLines(app.gpa, now) catch {};
            if (d.table.revision != revision) {
                ui_lsp.markDocChanged(app, d);
                ui_layout.updateWindowTitle(app);
            }
            ui_layout.revealEditorSelection(app, d);
        },
        .format_document => if (doc_opt) |d| lifecycle_save.formatDocument(app, d),
        .emmet_expand => if (doc_opt) |d| {
            ui_lsp.dismissCompletion(app);
            if (d.expandEmmet(app.gpa, now) catch false) {
                ui_lsp.markDocChanged(app, d);
                ui_layout.updateWindowTitle(app);
                ui_layout.revealEditorSelection(app, d);
            }
        },
        .delete_line => if (doc_opt) |d| {
            d.deleteLines(app.gpa, now) catch {};
            ui_lsp.markDocChanged(app, d);
        },
        .undo => if (doc_opt) |d| {
            _ = d.undo(app.gpa) catch {};
            lifecycle_reload.checkAfterUndo(app, d);
            ui_lsp.markDocChanged(app, d);
            ui_layout.updateWindowTitle(app);
        },
        .redo => if (doc_opt) |d| {
            _ = d.redo(app.gpa) catch {};
            lifecycle_reload.checkAfterUndo(app, d);
            ui_lsp.markDocChanged(app, d);
            ui_layout.updateWindowTitle(app);
        },
        .zoom_in => {
            if (app.settings.editor_font_size < 32) {
                app.settings.editor_font_size += 1;
                ui_layout.applyFontSettings(app);
            }
        },
        .zoom_out => {
            if (app.settings.editor_font_size > 9) {
                app.settings.editor_font_size -= 1;
                ui_layout.applyFontSettings(app);
            }
        },
        .zoom_reset => {
            app.settings.editor_font_size = 14;
            ui_layout.applyFontSettings(app);
        },
        .new_file_in_workspace => ui_sidebar.beginSidebarNewFile(app, ui_sidebar.sidebarCreateTarget(app)),
        .new_folder_in_workspace => ui_sidebar.beginSidebarNewFolder(app, ui_sidebar.sidebarCreateTarget(app)),
        .rename_file => {
            if (app.sidebar_focused and app.sidebar_selection.count() > 1) return;
            if (ui_sidebar.currentSelectedOrActiveTarget(app)) |tgt| {
                ui_sidebar.beginSidebarRename(app, tgt.path, tgt.is_dir);
            }
        },
        .delete_file => {
            if (app.sidebar_focused and app.sidebar_selection.count() > 1) {
                ui_sidebar.beginSidebarDeleteSelection(app);
            } else if (ui_sidebar.currentSelectedOrActiveTarget(app)) |tgt| {
                ui_sidebar.beginSidebarDelete(app, tgt.path, tgt.is_dir);
            }
        },
        .reveal_in_explorer => {
            if (ui_sidebar.currentSelectedOrActiveTarget(app)) |tgt| {
                _ = platform.c.sweep_reveal_in_explorer(tgt.path.ptr, tgt.path.len);
            } else if (app.tree.root_path) |r| {
                _ = platform.c.sweep_reveal_in_explorer(r.ptr, r.len);
            }
        },
        .collapse_folders => ui_sidebar.collapseAllFolders(app),
        .trigger_suggest => {
            if (ui_lsp.completionEditor(app)) |doc| {
                if (ui_lsp.tryCssFrameworkCompletion(app, doc, true)) return;
                ui_lsp.dismissCompletion(app);
                const has_emmet = ui_lsp.tryEmmetCompletion(app, doc);
                if (app.lsp_enabled and lsp_mod.supports(doc.path orelse "") and doc.cursors.items.items.len == 1 and doc.cursors.primarySelection().isEmpty()) {
                    app.lsp.requestExplicit(app.gpa, doc, app.tree.root_path) catch {};
                    if (!has_emmet) ui_lsp.reportLspFailure(app);
                }
            }
        },
        .trigger_parameter_hints => {
            if (ui_lsp.completionEditor(app)) |doc| {
                if (app.lsp_enabled and lsp_mod.supports(doc.path orelse "") and doc.cursors.items.items.len == 1) {
                    app.lsp.requestSignatureHelp(app.gpa, doc, app.tree.root_path, null, false);
                }
            }
        },
        .show_hover => {
            if (ui_lsp.completionEditor(app)) |doc| {
                if (app.lsp_enabled and doc.cursors.items.items.len == 1) {
                    const off = doc.cursors.primarySelection().head;
                    app.hover_active_offset = off;
                    ui_lsp.triggerHoverAt(app, doc, off);
                }
            }
        },
        .goto_definition => {
            if (ui_lsp.completionEditor(app)) |doc| {
                if (app.lsp_enabled and lsp_mod.supports(doc.path orelse "")) {
                    app.lsp.requestDefinition(app.gpa, doc, app.tree.root_path, doc.cursors.primarySelection().head, true);
                }
            }
        },
        .navigate_back => ui_lsp.navigateHistory(app, .back),
        .navigate_forward => ui_lsp.navigateHistory(app, .forward),
        .next_problem => ui_lsp.jumpDiagnostic(app, true),
        .prev_problem => ui_lsp.jumpDiagnostic(app, false),
        .toggle_line_ending => {
            if (doc_opt) |d| {
                if (d.editorconfig.lineEnding() != null) {
                    ui_layout.showToast(app, platform.c.SWEEP_NOTICE_INFO, "Line Endings", "This file's line endings are set by .editorconfig.");
                    return;
                }
                const next_eol: doc_mod.LineEnding = if (d.table.line_ending == .lf) .crlf else .lf;
                d.convertLineEndings(app.gpa, next_eol, now) catch {};
                ui_lsp.markDocChanged(app, d);
                ui_layout.updateWindowTitle(app);
                ui_layout.showToast(app, platform.c.SWEEP_NOTICE_INFO, "Line Endings", next_eol.label());
            }
        },
        .trust_workspace => workspaceTrustAction(app, doc_opt, true),
        .revoke_workspace_trust => workspaceTrustAction(app, doc_opt, false),
        .workspace_trust_status => workspaceTrustAction(app, doc_opt, null),
        .tool_status => lifecycle_save.showToolStatus(app, doc_opt),
        .restart_lsp => {
            if (app.lsp_enabled) {
                resetLanguageServers(app);
                if (ui_lsp.focusedEditorDocument(app)) |doc| {
                    ui_lsp.observeLspFocus(app, doc.id, true);
                }
                ui_layout.showToast(app, platform.c.SWEEP_NOTICE_INFO, "Language Servers Restarted", "LSP sessions will reinitialize on demand.");
            }
        },
    }
    platform.c.sweep_window_invalidate();
}

pub fn splitEditorPane(app: *App, axis: pane_tree.SplitAxis, doc_id: ?u32) void {
    const wr = ui_layout.workspaceRect(app);
    const gap = app.settings.metrics().pane_gap;
    const bounds = app.panes.unzoomedLeafBounds(wr, gap, app.panes.focused_pane_id) orelse return;
    const ratio = pane_tree.fitSplitRatio(bounds, axis, 0.5, gap) orelse {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_INFO, "Not enough space", "Resize the window or close a pane before splitting.");
        return;
    };
    _ = app.panes.splitPane(app.gpa, app.panes.focused_pane_id, axis, ratio, .editor, doc_id, null) catch return;
    lifecycle_startup.scheduleSession(app);
    ui_layout.layoutWorkspace(app);
}

pub fn queueWorkspaceTrustPrompt(app: *App) void {
    if (!app.trust_prompt_pending or app.initial_layout_pending) return;
    app.trust_prompt_pending = platform.c.sweep_window_post_workspace_trust_prompt();
}

pub fn dismissWorkspaceTrustPrompt(app: *App) void {
    if (app.active_dialog != .workspace_trust) return;
    app.active_dialog = .none;
    platform.c.sweep_dialog_close();
}

pub fn onWorkspaceTrustPrompt(ctx: ?*anyopaque) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (!app.trust_prompt_pending) return;
    app.trust_prompt_pending = false;
    if (app.active_dialog != .none) return;
    const root = app.tree.root_path orelse return;
    var scratch: workspace_trust.PathBuffer = undefined;
    const folder = workspace_trust.effectiveFolder(root, null, &scratch) catch return;
    app.trust.ensureLoaded(app.gpa);
    if (app.trust.isTrusted(folder)) return;

    ui_dialogs.openDialog(app, .workspace_trust, ui_dialogs.request(
        app,
        platform.c.SWEEP_DIALOG_WORKSPACE_TRUST,
        "Trust this folder?",
        folder,
    ));
}

pub fn acceptWorkspaceTrust(app: *App, shown_folder: []const u8) void {
    if (app.active_dialog != .workspace_trust) return;
    app.active_dialog = .none;
    // A directory link may have been redirected while the prompt was open.
    const root = app.tree.root_path orelse return;
    var scratch: workspace_trust.PathBuffer = undefined;
    const folder = workspace_trust.effectiveFolder(root, null, &scratch) catch return;
    if (!workspace_trust.sameFolder(shown_folder, folder)) return;
    if (approveWorkspaceFolder(app, folder)) platform.c.sweep_window_invalidate();
}

fn approveWorkspaceFolder(app: *App, folder: []const u8) bool {
    app.trust.approve(app.gpa, folder) catch {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Could Not Save Trust", "The folder remains restricted.");
        return false;
    };
    app.lsp_focused_doc = null;
    return true;
}

fn workspaceTrustAction(app: *App, doc: ?*Document, approve: ?bool) void {
    const path = if (doc) |d| d.path else null;
    var scratch: workspace_trust.PathBuffer = undefined;
    const folder = workspace_trust.effectiveFolder(app.tree.root_path, path, &scratch) catch {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_INFO, "Workspace Restricted", "Open an existing folder or saved file to manage trust.");
        return;
    };
    app.trust.ensureLoaded(app.gpa);
    if (approve) |allow| {
        if (allow) {
            if (!approveWorkspaceFolder(app, folder)) return;
        } else {
            stopWorkspaceTools(app, folder);
            app.trust.revoke(app.gpa, folder) catch {
                ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Could Not Save Revocation", "The folder is restricted for this window, but the revocation could not be saved.");
                return;
            };
        }
    }
    const title = if (!app.trust.isTrusted(folder))
        "Workspace Restricted"
    else if (path != null and !workspace_trust.containsFile(folder, path.?))
        "Folder Trusted; Active File Restricted"
    else
        "Workspace Trusted";
    ui_layout.showToast(app, platform.c.SWEEP_NOTICE_INFO, title, folder);
}

pub fn stopWorkspaceTools(app: *App, folder: ?[]const u8) void {
    var next = app.save_jobs;
    while (next) |job| : (next = job.next) {
        if (folder == null or workspace_trust.sameFolder(job.tool_folder, folder.?)) job.revoked.store(true, .release);
    }
    resetLanguageServers(app);
}

pub fn resetLanguageServers(app: *App) void {
    ui_lsp.dismissCompletion(app);
    ui_lsp.clearHover(app);
    app.lsp.restartAll(app.gpa);
    app.lsp_focused_doc = null;
    app.lsp_warm_pending = false;
    app.lsp_warm_deadline = null;
    ui_lsp.rescheduleLspWake(app);
}

pub fn cycleTab(app: *App, delta: isize) void {
    if (app.docs.items.len <= 1) return;
    const active = app.activeEditorDoc() orelse return;
    var cur: usize = 0;
    for (app.docs.items, 0..) |d, i| {
        if (d.id == active.id) {
            cur = i;
            break;
        }
    }
    const n: isize = @intCast(app.docs.items.len);
    const next_idx: usize = @intCast(@mod(@as(isize, @intCast(cur)) + delta, n));
    ui_layout.selectTab(app, next_idx);
}

pub fn cycleRegionFocus(app: *App, reverse: bool) void {
    const has_sidebar = ui_layout.effectiveSidebarWidth(app) > 0.5 and app.tree.root_path != null;
    app.render_leaves.clearRetainingCapacity();
    app.panes.collectLeaves(app.gpa, &app.render_leaves) catch return;

    var visible_count: usize = 0;
    var visible_ids: [32]u32 = undefined;
    for (app.render_leaves.items) |leaf| {
        if (app.panes.zoomed_pane_id) |zid| {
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
    if (app.sidebar_focused and has_sidebar) {
        current_slot = 0;
    } else {
        const offset: usize = @intFromBool(has_sidebar);
        current_slot = offset;
        for (visible_ids[0..visible_count], 0..) |id, i| {
            if (id == app.panes.focused_pane_id) {
                current_slot = offset + i;
                break;
            }
        }
    }
    const next_slot = if (reverse) (if (current_slot == 0) total - 1 else current_slot - 1) else ((current_slot + 1) % total);
    if (has_sidebar and next_slot == 0) {
        app.sidebar_focused = true;
        app.sidebar_selection.pruneHidden(app.gpa, &app.tree) catch {};
        if (app.sidebar_selection.isEmpty()) {
            const initial = app.tree.visibleSelection(ui_sidebar.activeSidebarNode(app)) orelse
                (if (app.tree.visible_indices.items.len > 0) app.tree.visible_indices.items[0] else null);
            ui_sidebar.setSingleSidebarSelection(app, initial);
        }
        if (app.sidebar_selection.primary) |idx| {
            if (std.mem.indexOfScalar(usize, app.tree.visible_indices.items, idx)) |row| {
                ui_sidebar.ensureSidebarVisRowVisible(app, row);
            }
        }
    } else {
        app.sidebar_focused = false;
        const pane_idx = next_slot - @intFromBool(has_sidebar);
        app.panes.focused_pane_id = visible_ids[pane_idx];
    }
    ui_layout.resetCursorBlink(app);
    platform.c.sweep_window_invalidate();
}
