const std = @import("std");
const platform = @import("../../windows/platform.zig");
const doc_mod = @import("../../editor/document.zig");
const commands = @import("../../workspace/commands.zig");
const lsp_mod = @import("../lsp.zig");
const workspace_trust = @import("../workspace_trust.zig");
const app_mod = @import("../application.zig");

const App = app_mod.App;
const Document = doc_mod.Document;
const CommandId = commands.CommandId;

pub fn executeCommand(app: *App, cmd: CommandId) void {
    const now = platform.tickMs();
    const doc_opt = app.activeEditorDoc();
    switch (cmd) {
        .new_file => _ = app.newScratchDoc() catch {},
        .open_file => {
            app.prepareForModal(false);
            var buf: [4096]u8 = undefined;
            var len: usize = 0;
            if (platform.c.sweep_open_file_dialog(&buf, buf.len, &len) and len > 0) {
                app.openFile(buf[0..len]) catch {};
            }
        },
        .open_folder => {
            app.prepareForModal(false);
            var buf: [4096]u8 = undefined;
            var len: usize = 0;
            if (platform.c.sweep_open_folder_dialog(&buf, buf.len, &len) and len > 0) {
                app.openFolder(buf[0..len], .explicit) catch {};
            }
        },
        .save_file => if (doc_opt) |d| {
            app.saveDocument(d, false, .none);
        },
        .save_file_as => if (doc_opt) |d| {
            app.saveDocument(d, true, .none);
        },
        .close_tab => if (doc_opt) |d| {
            app.closeDocById(d.id, false) catch {};
        },
        .quick_open => app.openQuickOpen(),
        .goto_line => app.openGoToLine(),
        .find => app.openFindReplace(false),
        .find_replace => app.openFindReplace(true),
        .toggle_sidebar => {
            app.startSidebarToggle(!app.settings.show_sidebar);
        },
        .toggle_terminal => app.toggleTerminal() catch {},
        .split_terminal => app.openNewTerminalSplit(null),
        .kill_terminal => app.killFocusedTerminal(),
        .open_terminal_profile => app.openShellMenu(false),
        .select_default_terminal_profile => app.openShellMenu(true),
        .split_editor_right => {
            const did = if (doc_opt) |d| d.id else null;
            _ = app.panes.splitPane(app.gpa, app.panes.focused_pane_id, .horizontal, 0.5, .editor, did, null) catch {};
            app.scheduleSession();
            app.layoutWorkspace();
        },
        .split_editor_down => {
            const did = if (doc_opt) |d| d.id else null;
            _ = app.panes.splitPane(app.gpa, app.panes.focused_pane_id, .vertical, 0.5, .editor, did, null) catch {};
            app.scheduleSession();
            app.layoutWorkspace();
        },
        .toggle_zoom_pane => {
            if (app.panes.zoomed_pane_id != null) {
                app.panes.zoomed_pane_id = null;
            } else {
                app.panes.zoomed_pane_id = app.panes.focused_pane_id;
            }
            app.layoutWorkspace();
        },
        .close_pane => app.closeFocusedPane(),
        .next_tab => cycleTab(app, 1),
        .prev_tab => cycleTab(app, -1),
        .open_settings => app.openSettings(),
        .toggle_theme => app.setTheme(if (app.currentAppearance().chrome.is_dark) .light else .dark),
        .theme_auto => app.setTheme(.auto),
        .theme_dark => app.setTheme(.dark),
        .theme_light => app.setTheme(.light),
        .focus_next_region => cycleRegionFocus(app, false),
        .toggle_line_numbers => app.settings.show_line_numbers = !app.settings.show_line_numbers,
        .toggle_cursor_blink => {
            app.settings.cursor_blink = !app.settings.cursor_blink;
            app.resetCursorBlink();
        },
        .select_next_occurrence => if (doc_opt) |d| {
            app.rememberCursor(d);
            _ = d.selectNextOccurrence(app.gpa) catch {};
            if (app.panes.focusedLeaf()) |leaf| app.ensureCaretVisible(d, leaf);
        },
        .toggle_line_comment => if (doc_opt) |d| {
            d.toggleLineComment(app.gpa, now) catch {};
            app.markDocChanged(d);
        },
        .move_line_up => if (doc_opt) |d| {
            d.moveLinesUp(app.gpa, now) catch {};
            app.markDocChanged(d);
        },
        .move_line_down => if (doc_opt) |d| {
            d.moveLinesDown(app.gpa, now) catch {};
            app.markDocChanged(d);
        },
        .duplicate_line, .copy_line_up => if (doc_opt) |d| {
            const revision = d.table.revision;
            if (cmd == .copy_line_up) d.duplicateLinesUp(app.gpa, now) catch {} else d.duplicateLines(app.gpa, now) catch {};
            if (d.table.revision != revision) {
                app.markDocChanged(d);
                app.updateWindowTitle();
            }
            app.revealEditorSelection(d);
        },
        .format_document => if (doc_opt) |d| app.formatDocument(d),
        .delete_line => if (doc_opt) |d| {
            d.deleteLines(app.gpa, now) catch {};
            app.markDocChanged(d);
        },
        .undo => if (doc_opt) |d| {
            _ = d.undo(app.gpa) catch {};
            app.markDocChanged(d);
            app.updateWindowTitle();
        },
        .redo => if (doc_opt) |d| {
            _ = d.redo(app.gpa) catch {};
            app.markDocChanged(d);
            app.updateWindowTitle();
        },
        .zoom_in => {
            if (app.settings.editor_font_size < 32) {
                app.settings.editor_font_size += 1;
                app.applyFontSettings();
            }
        },
        .zoom_out => {
            if (app.settings.editor_font_size > 9) {
                app.settings.editor_font_size -= 1;
                app.applyFontSettings();
            }
        },
        .zoom_reset => {
            app.settings.editor_font_size = 14;
            app.applyFontSettings();
        },
        .new_file_in_workspace => app.beginSidebarNewFile(.{ .selection = app.selected_sidebar_node }),
        .new_folder_in_workspace => app.beginSidebarNewFolder(.{ .selection = app.selected_sidebar_node }),
        .rename_file => {
            if (app.currentSelectedOrActiveTarget()) |tgt| {
                app.beginSidebarRename(tgt.path, tgt.is_dir);
            }
        },
        .delete_file => {
            if (app.currentSelectedOrActiveTarget()) |tgt| {
                app.beginSidebarDelete(tgt.path, tgt.is_dir);
            }
        },
        .reveal_in_explorer => {
            if (app.currentSelectedOrActiveTarget()) |tgt| {
                _ = platform.c.sweep_reveal_in_explorer(tgt.path.ptr, tgt.path.len);
            } else if (app.tree.root_path) |r| {
                _ = platform.c.sweep_reveal_in_explorer(r.ptr, r.len);
            }
        },
        .collapse_folders => app.collapseAllFolders(),
        .trigger_suggest => {
            if (app.completionEditor()) |doc| {
                if (app.lsp_enabled and lsp_mod.supports(doc.path orelse "") and doc.cursors.items.items.len == 1 and doc.cursors.primarySelection().isEmpty()) {
                    app.completion_wake = null;
                    app.dismissCompletion();
                    app.lsp.requestExplicit(app.gpa, doc, app.tree.root_path) catch {};
                    app.reportLspFailure();
                }
            }
        },
        .trigger_parameter_hints => {
            if (app.completionEditor()) |doc| {
                if (app.lsp_enabled and lsp_mod.supports(doc.path orelse "") and doc.cursors.items.items.len == 1) {
                    app.lsp.requestSignatureHelp(app.gpa, doc, app.tree.root_path, null, false);
                }
            }
        },
        .show_hover => {
            if (app.completionEditor()) |doc| {
                if (app.lsp_enabled and doc.cursors.items.items.len == 1) {
                    const off = doc.cursors.primarySelection().head;
                    app.hover_active_offset = off;
                    app.triggerHoverAt(doc, off);
                }
            }
        },
        .goto_definition => {
            if (app.completionEditor()) |doc| {
                if (app.lsp_enabled and lsp_mod.supports(doc.path orelse "")) {
                    app.lsp.requestDefinition(app.gpa, doc, app.tree.root_path, doc.cursors.primarySelection().head, true);
                }
            }
        },
        .next_problem => app.jumpDiagnostic(true),
        .prev_problem => app.jumpDiagnostic(false),
        .toggle_line_ending => {
            if (doc_opt) |d| {
                const next_eol: doc_mod.LineEnding = if (d.table.line_ending == .lf) .crlf else .lf;
                d.convertLineEndings(app.gpa, next_eol, now) catch {};
                app.markDocChanged(d);
                app.updateWindowTitle();
                app.showToast(platform.c.SWEEP_NOTICE_INFO, "Line Endings", next_eol.label());
            }
        },
        .trust_workspace => workspaceTrustAction(app, doc_opt, true),
        .revoke_workspace_trust => workspaceTrustAction(app, doc_opt, false),
        .workspace_trust_status => workspaceTrustAction(app, doc_opt, null),
        .restart_lsp => {
            if (app.lsp_enabled) {
                resetLanguageServers(app);
                if (app.focusedEditorDocument()) |doc| {
                    app.observeLspFocus(doc.id, true);
                }
                app.showToast(platform.c.SWEEP_NOTICE_INFO, "Language Servers Restarted", "LSP sessions will reinitialize on demand.");
            }
        },
    }
    platform.c.sweep_window_invalidate();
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

    app.openDialog(.workspace_trust, .{
        .kind = platform.c.SWEEP_DIALOG_WORKSPACE_TRUST,
        .selected = 0,
        .title = platform.text("Trust this folder?"),
        .description = platform.text(folder),
        .initial_query = platform.text(""),
        .replace_text = platform.text(""),
        .items = null,
        .item_count = 0,
        .settings = app.makeUserSettingsStruct(),
        .palette = app.currentChromeStruct(),
        .find_replace_mode = false,
        .find_case_sensitive = false,
        .find_whole_word = false,
        .match_current = 0,
        .match_total = 0,
    });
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
        app.showToast(platform.c.SWEEP_NOTICE_ERROR, "Could Not Save Trust", "The folder remains restricted.");
        return false;
    };
    app.lsp_focused_doc = null;
    return true;
}

fn workspaceTrustAction(app: *App, doc: ?*Document, approve: ?bool) void {
    const path = if (doc) |d| d.path else null;
    var scratch: workspace_trust.PathBuffer = undefined;
    const folder = workspace_trust.effectiveFolder(app.tree.root_path, path, &scratch) catch {
        app.showToast(platform.c.SWEEP_NOTICE_INFO, "Workspace Restricted", "Open an existing folder or saved file to manage trust.");
        return;
    };
    app.trust.ensureLoaded(app.gpa);
    if (approve) |allow| {
        if (allow) {
            if (!approveWorkspaceFolder(app, folder)) return;
        } else {
            stopWorkspaceTools(app, folder);
            app.trust.revoke(app.gpa, folder) catch {
                app.showToast(platform.c.SWEEP_NOTICE_ERROR, "Could Not Save Revocation", "The folder is restricted for this window, but the revocation could not be saved.");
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
    app.showToast(platform.c.SWEEP_NOTICE_INFO, title, folder);
}

pub fn stopWorkspaceTools(app: *App, folder: ?[]const u8) void {
    var next = app.save_jobs;
    while (next) |job| : (next = job.next) {
        if (folder == null or workspace_trust.sameFolder(job.tool_folder, folder.?)) job.revoked.store(true, .release);
    }
    resetLanguageServers(app);
}

pub fn resetLanguageServers(app: *App) void {
    app.dismissCompletion();
    app.clearHover();
    app.lsp.restartAll(app.gpa);
    app.lsp_focused_doc = null;
    app.lsp_warm_pending = false;
    app.lsp_warm_deadline = null;
    app.rescheduleLspWake();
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
    app.selectTab(next_idx);
}

pub fn cycleRegionFocus(app: *App, reverse: bool) void {
    const has_sidebar = app.effectiveSidebarWidth() > 0.5 and app.tree.root_path != null;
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
        if (app.selected_sidebar_node == null and app.tree.visible_indices.items.len > 0) {
            app.selected_sidebar_node = app.tree.visible_indices.items[0];
        }
    } else {
        app.sidebar_focused = false;
        const pane_idx = next_slot - @intFromBool(has_sidebar);
        app.panes.focused_pane_id = visible_ids[pane_idx];
    }
    app.resetCursorBlink();
    platform.c.sweep_window_invalidate();
}
