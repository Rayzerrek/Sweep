const std = @import("std");
const platform = @import("../../windows/platform.zig");
const doc_mod = @import("../../editor/document.zig");
const visual_col = @import("../../editor/visual_col.zig");
const pane_tree = @import("../../workspace/pane_tree.zig");
const commands = @import("../../workspace/commands.zig");
const lsp_mod = @import("../lsp.zig");
const app_mod = @import("../state.zig");
const lifecycle_startup = @import("../lifecycle/startup.zig");
const lifecycle_terminal = @import("../lifecycle/terminal.zig");
const lifecycle_workspace = @import("../lifecycle/workspace.zig");
const ui_commands = @import("../ui/commands.zig");
const ui_dialogs = @import("../ui/dialogs.zig");
const ui_layout = @import("../ui/layout.zig");
const ui_lsp = @import("../ui/lsp_bridge.zig");
const ui_menus = @import("../ui/menus.zig");
const ui_sidebar = @import("../ui/sidebar.zig");
const pointer = @import("pointer.zig");

const App = app_mod.App;
const Document = doc_mod.Document;
const PaneSlot = pane_tree.PaneSlot;
const CommandId = commands.CommandId;
const ColumnSelection = app_mod.ColumnSelection;

fn isModifierVk(vk: u32) bool {
    return vk == 0x10 or vk == 0x11 or vk == 0x12;
}

pub fn copySelectionToClipboard(app: *App, doc: *Document) void {
    if (doc.copyText(app.gpa)) |txt| {
        defer app.gpa.free(txt);
        platform.writeClipboard(txt);
    } else |_| {}
}

pub fn cutSelectionToClipboard(app: *App, doc: *Document, now: i64) void {
    if (doc.cutText(app.gpa, now)) |txt| {
        defer app.gpa.free(txt);
        platform.writeClipboard(txt);
        ui_lsp.markDocChanged(app, doc);
        ui_layout.updateWindowTitle(app);
        platform.c.sweep_window_invalidate();
    } else |_| {}
}

fn finishEditorEdit(app: *App, doc: *Document, leaf: ?*const PaneSlot, reveal: bool, reset_blink: bool) void {
    ui_lsp.markDocChanged(app, doc);
    ui_layout.updateWindowTitle(app);
    if (reveal) {
        if (leaf) |l| ui_layout.ensureCaretVisible(app, doc, l);
    }
    if (reset_blink) ui_layout.resetCursorBlink(app);
    platform.c.sweep_window_invalidate();
}

fn finishEditorMove(app: *App, doc: *Document, leaf: ?*const PaneSlot, reveal: bool, reset_blink: bool) void {
    if (reveal) {
        if (leaf) |l| ui_layout.ensureCaretVisible(app, doc, l);
    }
    if (reset_blink) ui_layout.resetCursorBlink(app);
    platform.c.sweep_window_invalidate();
}

fn toggleSidebarDir(app: *App, sel: usize) void {
    app.last_toggled_dir_idx = sel;
    app.dir_expand_start_ms = platform.timeMs();
    app.tree.toggleDir(app.gpa, sel) catch {};
    app.sidebar_selection.pruneHidden(app.gpa, &app.tree) catch {};
}

fn sendToFocusedTerminal(app: *App, slice: []const u8, is_paste: bool) bool {
    const leaf = app.panes.focusedLeaf() orelse return false;
    if (leaf.kind != .terminal) return false;
    if (leaf.terminal_id) |tid| {
        if (app.findTerminal(tid)) |term| {
            if (is_paste) {
                term.pasteText(app.gpa, slice);
            } else {
                term.prepareForTextInput();
                term.sendBytes(slice);
            }
            platform.c.sweep_window_invalidate();
        }
    }
    return true;
}

fn handleEditorShortcut(app: *App, doc: *Document, vk: u32, ctrl: bool, shift: bool, alt: bool) bool {
    const now = platform.tickMs();
    const revision = doc.table.revision;
    if (app.editor_chord_deadline) |deadline| {
        // The modifier may be released and pressed again between chord strokes.
        if (isModifierVk(vk)) return false;
        app.editor_chord_deadline = null;
        if (now <= deadline) {
            if (ctrl and !alt and !shift) switch (vk) {
                'C' => doc.setLineComment(app.gpa, now, true) catch {},
                'U' => doc.setLineComment(app.gpa, now, false) catch {},
                'X' => doc.trimTrailingWhitespace(app.gpa, now) catch {},
                'D' => {
                    ui_layout.rememberCursor(app, doc);
                    _ = doc.cursors.skipNextOccurrence(app.gpa, &doc.table) catch false;
                },
                'I' => ui_commands.executeCommand(app, .show_hover),
                else => {},
            };
            if (doc.table.revision != revision) {
                ui_lsp.markDocChanged(app, doc);
                ui_layout.updateWindowTitle(app);
            }
            ui_layout.revealEditorSelection(app, doc);
            return true;
        }
    }

    if (ctrl and !shift and !alt) {
        switch (vk) {
            'E' => {
                ui_commands.executeCommand(app, .emmet_expand);
                return true;
            },
            'K' => {
                app.editor_chord_deadline = now + 5000;
                return true;
            },
            'L' => {
                ui_layout.rememberCursor(app, doc);
                doc.cursors.selectLines(app.gpa, &doc.table) catch {};
            },
            'U' => doc.cursor_undo.undo(app.gpa, revision, &doc.cursors) catch {},
            0x71 => {
                ui_layout.rememberCursor(app, doc);
                _ = doc.cursors.selectAllWords(app.gpa, &doc.table) catch 0;
            },
            0xDB => doc.outdentLines(app.gpa, now) catch {},
            0xDD => doc.indentLines(app.gpa, now) catch {},
            0x0D => doc.insertLineBelow(app.gpa, now) catch {},
            0x26, 0x28 => {
                scrollEditorShortcut(app, doc, vk == 0x28, false);
                return true;
            },
            else => return false,
        }
    } else if (ctrl and shift and !alt) {
        switch (vk) {
            'K' => doc.deleteLines(app.gpa, now) catch {},
            'L' => {
                ui_layout.rememberCursor(app, doc);
                _ = doc.selectAllOccurrences(app.gpa) catch 0;
            },
            'Z' => {
                ui_commands.executeCommand(app, .redo);
                return true;
            },
            0x0D => doc.insertLineAbove(app.gpa, now) catch {},
            0xDC => {
                ui_layout.rememberCursor(app, doc);
                doc.cursors.jumpToBracket(&doc.table);
            },
            0x26, 0x28 => {
                ui_commands.executeCommand(app, if (vk == 0x26) .copy_line_up else .duplicate_line);
                return true;
            },
            else => return false,
        }
    } else if (alt and shift and !ctrl) {
        switch (vk) {
            'A' => doc.toggleBlockComment(app.gpa, now) catch {},
            'F' => {
                ui_commands.executeCommand(app, .format_document);
                return true;
            },
            'I' => {
                ui_layout.rememberCursor(app, doc);
                doc.cursors.insertCursorsAtLineEnds(app.gpa, &doc.table) catch {};
            },
            0x26, 0x28 => {
                ui_commands.executeCommand(app, if (vk == 0x26) .copy_line_up else .duplicate_line);
                return true;
            },
            else => return false,
        }
    } else if (ctrl and alt and !shift and (vk == 0x26 or vk == 0x28)) {
        ui_layout.rememberCursor(app, doc);
        doc.cursors.addCursorVertical(app.gpa, &doc.table, if (vk == 0x26) -1 else 1) catch {};
    } else if (alt and !ctrl and !shift) {
        switch (vk) {
            0x26 => doc.moveLinesUp(app.gpa, now) catch {},
            0x28 => doc.moveLinesDown(app.gpa, now) catch {},
            0x21, 0x22 => {
                scrollEditorShortcut(app, doc, vk == 0x22, true);
                return true;
            },
            0x0D => {
                if (app.active_dialog != .find_replace) return false;
                platform.c.sweep_dialog_close();
                app.active_dialog = .none;
                ui_layout.selectFindMatches(app, doc);
                return true;
            },
            else => return false,
        }
    } else return false;

    if (doc.table.revision != revision) {
        ui_lsp.markDocChanged(app, doc);
        ui_layout.updateWindowTitle(app);
    }
    ui_layout.revealEditorSelection(app, doc);
    return true;
}

fn columnSelect(app: *App, doc: *Document, vk: u32) !void {
    const leaf = app.panes.focusedLeaf().?;
    const viewport = ui_layout.editorViewportRect(app, leaf);
    const page: usize = @intFromFloat(@max(1, @floor(viewport.height / app.ed_cell_h) - 1));
    const primary = doc.cursors.primarySelection();
    const anchor = doc.table.offsetToLineCol(primary.anchor);
    const head = doc.table.offsetToLineCol(primary.head);
    var selection = app.column_selection orelse ColumnSelection{
        .anchor_line = anchor.line,
        .anchor_col = visual_col.visualColAtByte(try columnSelectionLine(app, doc, anchor.line), anchor.col, doc.tab_size),
        .line = head.line,
        .col = visual_col.visualColAtByte(try columnSelectionLine(app, doc, head.line), head.col, doc.tab_size),
    };
    const last_line = doc.table.lineCount() - 1;
    switch (vk) {
        0x21 => selection.line -|= page,
        0x22 => selection.line = @min(last_line, selection.line + page),
        0x25 => selection.col -|= 1,
        0x26 => selection.line -|= 1,
        0x27 => selection.col +|= 1,
        0x28 => selection.line = @min(last_line, selection.line + 1),
        else => unreachable,
    }
    const first = @min(selection.anchor_line, selection.line);
    const last = @max(selection.anchor_line, selection.line);
    const cursors = &doc.cursors;
    var width: usize = 0;
    for (first..last + 1) |line| width = @max(width, doc.table.lineRange(line).end - doc.table.lineRange(line).start);
    try app.line_buf.ensureTotalCapacity(app.gpa, width);
    try cursors.items.ensureTotalCapacity(app.gpa, last - first + 1);
    ui_layout.rememberCursor(app, doc);
    cursors.items.clearRetainingCapacity();
    for (first..last + 1) |line| {
        const start = doc.table.lineRange(line).start;
        const text = try columnSelectionLine(app, doc, line);
        cursors.items.appendAssumeCapacity(.{
            .anchor = start + visual_col.byteOffsetAtVisualCol(text, selection.anchor_col, doc.tab_size),
            .head = start + visual_col.byteOffsetAtVisualCol(text, selection.col, doc.tab_size),
        });
    }
    cursors.primary = selection.line - first;
    app.column_selection = selection;
    ui_layout.revealEditorSelection(app, doc);
}

fn columnSelectionLine(app: *App, doc: *const Document, line: usize) ![]const u8 {
    const range = doc.table.lineRange(line);
    try app.line_buf.resize(app.gpa, range.end - range.start);
    _ = doc.table.copyRange(range.start, range.end, app.line_buf.items);
    return app.line_buf.items;
}

fn scrollEditorShortcut(app: *App, doc: *Document, down: bool, page: bool) void {
    const viewport = ui_layout.editorViewportRect(app, app.panes.focusedLeaf().?);
    const step = if (page) @max(app.ed_cell_h, viewport.height - app.ed_cell_h) else app.ed_cell_h;
    const delta = if (down) step else -step;
    ui_layout.syncEditorScroll(app, doc, viewport);
    const view = ui_layout.editorView(app, doc, viewport);
    doc.scroll_y = std.math.clamp(view.scroll_y + delta, 0, ui_layout.maxScrollY(app, view.rows.count(), viewport.height));
    doc.target_scroll_y = doc.scroll_y;
    lifecycle_startup.scheduleSession(app);
    platform.c.sweep_window_invalidate();
}

fn handleCompletionKey(app: *App, vk: u32, ctrl: bool, shift: bool, alt: bool) bool {
    if (app.lsp.items.items.len == 0 and app.completion_wake == null and app.lsp.pending == null) return false;
    if (ui_lsp.completionEditor(app)) |doc| {
        const completion_key = switch (vk) {
            0x09, 0x0D, 0x1B, 0x21, 0x22, 0x26, 0x28 => true,
            else => false,
        };
        if (completion_key and !ctrl and !shift and !alt and app.completion_popup != null and app.lsp.visible(doc)) {
            const rows = app.completion_popup.?.count;
            switch (vk) {
                0x26, 0x28 => ui_lsp.moveCompletionSelection(app, rows, vk == 0x28),
                0x21, 0x22 => ui_lsp.pageCompletionSelection(app, rows, vk == 0x22),
                0x09, 0x0D => {
                    ui_lsp.acceptCompletion(app, doc);
                    return true;
                },
                0x1B => {
                    ui_lsp.dismissCompletion(app);
                    return true;
                },
                else => unreachable,
            }
            platform.c.sweep_window_invalidate();
            return true;
        }
    }
    const is_nav_or_chord = (ctrl and vk != 0x20) or alt or switch (vk) {
        0x09, 0x0D, 0x1B, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x2E => true,
        else => false,
    };
    if (is_nav_or_chord) {
        ui_lsp.dismissCompletion(app);
        if (vk != 0x1B) app.lsp.dismissSignatureHelp();
        ui_lsp.clearHover(app);
    }
    return false;
}

fn handleGlobalShortcut(app: *App, vk: u32, ctrl: bool, shift: bool, alt: bool) bool {
    if (!ctrl and !shift and !alt and vk == 0x70) { // F1
        ui_dialogs.openCommandPalette(app);
        return true;
    }
    if (!ctrl and !alt and vk == 0x75) { // F6 / Shift+F6: cycle Windows UI region focus
        ui_commands.cycleRegionFocus(app, shift);
        return true;
    }
    if (ctrl and shift and !alt) {
        const cmd: ?CommandId = switch (vk) {
            'P' => {
                ui_dialogs.openCommandPalette(app);
                return true;
            },
            'O' => .open_folder,
            'F' => .find_in_files,
            'S' => .save_file_as,
            'W' => .close_pane,
            'Q' => .kill_terminal,
            'E' => .toggle_zoom_pane,
            'B' => .toggle_sidebar,
            0x20 => .trigger_parameter_hints,
            0xC0 => .split_terminal, // Ctrl+Shift+`
            0x09 => .prev_tab, // Ctrl+Shift+Tab
            else => null,
        };
        if (cmd) |id| {
            ui_commands.executeCommand(app, id);
            return true;
        }
    }
    if (ctrl and !shift and !alt) {
        switch (vk) {
            'Z' => if (app.sidebar_focused and app.tree.root_path != null) {
                ui_sidebar.undoDelete(app);
                return true;
            },
            'N' => {
                if (app.sidebar_focused and app.tree.root_path != null) {
                    ui_sidebar.beginSidebarNewFile(app, .{ .selection = app.sidebar_selection.primary });
                } else {
                    ui_commands.executeCommand(app, .new_file);
                }
                return true;
            },
            '1'...'9' => {
                const tab_idx = vk - '1';
                if (tab_idx < app.docs.items.len) {
                    lifecycle_workspace.assignDocToFocusedEditorPane(app, app.docs.items[tab_idx].id);
                    ui_layout.updateWindowTitle(app);
                    platform.c.sweep_window_invalidate();
                }
                return true;
            },
            else => {
                const cmd: ?CommandId = switch (vk) {
                    'O' => .open_file,
                    'S' => .save_file,
                    'W', 0x73 => .close_tab, // Ctrl+W or Ctrl+F4
                    'P' => .quick_open,
                    'G' => .goto_line,
                    'F' => .find,
                    'H' => .find_replace,
                    'B' => .toggle_sidebar,
                    0x20 => .trigger_suggest, // Ctrl+Space
                    0xC0 => .toggle_terminal, // Ctrl+`
                    0xDC => .split_editor_right, // Ctrl+\
                    0xBC => .open_settings, // Ctrl+,
                    0xBB => .zoom_in, // Ctrl+=
                    0xBD => .zoom_out, // Ctrl+-
                    '0' => .zoom_reset,
                    0x09, 0x22 => .next_tab, // Ctrl+Tab or Ctrl+PageDown
                    0x21 => .prev_tab, // Ctrl+PageUp
                    else => null,
                };
                if (cmd) |id| {
                    ui_commands.executeCommand(app, id);
                    return true;
                }
            },
        }
    }
    if (alt and !ctrl and !shift) {
        if (vk == 'Z') {
            ui_commands.executeCommand(app, .toggle_word_wrap);
            return true;
        }
        const dir: ?pane_tree.Direction = switch (vk) {
            0x25 => .left,
            0x26 => .up,
            0x27 => .right,
            0x28 => .down,
            else => null,
        };
        if (dir) |d| {
            if (app.panes.focusDirection(app.gpa, d) catch false) lifecycle_startup.scheduleSession(app);
            platform.c.sweep_window_invalidate();
            return true;
        }
    }
    if (ctrl and alt and !shift and (vk == 0x25 or vk == 0x27)) {
        ui_commands.executeCommand(app, if (vk == 0x25) .navigate_back else .navigate_forward);
        return true;
    }
    if (!ctrl and !alt and vk == 0x77) { // F8 / Shift+F8 next/prev diagnostic
        ui_commands.executeCommand(app, if (shift) .prev_problem else .next_problem);
        return true;
    }
    if (!ctrl and !shift and !alt and vk == 0x7B) { // F12 Go to Definition
        ui_commands.executeCommand(app, .goto_definition);
        return true;
    }
    if (!ctrl and !alt and vk == 0x72) { // F3 / Shift+F3 find next/prev
        if (ui_lsp.completionEditor(app)) |d| {
            if (d.search.query.items.len > 0) {
                if (d.search.matches.items.len == 0) {
                    d.search.findAll(app.gpa, &d.table, d.cursors.primarySelection().head) catch {};
                }
                const match_opt = if (shift) d.search.prevMatch() else d.search.nextMatch();
                if (match_opt) |mr| {
                    ui_layout.rememberCursor(app, d);
                    d.cursors.setSingle(app.gpa, .{ .anchor = mr.start, .head = mr.end }) catch {};
                    finishEditorMove(app, d, app.panes.focusedLeaf(), true, true);
                }
            }
        }
        return true;
    }
    if (!ctrl and !shift and !alt and vk == 0x71) { // F2
        ui_commands.executeCommand(app, .rename_file);
        return true;
    }
    return false;
}

fn handleSidebarKey(app: *App, vk: u32, ctrl: bool, shift: bool) bool {
    if (ctrl) {
        if (!shift and vk == 'A') {
            app.sidebar_selection.selectAllVisible(app.gpa, &app.tree) catch {};
            platform.c.sweep_window_invalidate();
            return true;
        }
        return false;
    }
    if (vk == 0x2E) { // Delete or Shift+Delete in sidebar
        ui_commands.executeCommand(app, .delete_file);
        return true;
    }
    if (!shift and vk == 0x1B) { // Escape collapses multi-selection, or returns focus to editor
        if (app.sidebar_selection.count() > 1) {
            app.sidebar_selection.collapseToSingle(app.gpa);
        } else {
            app.sidebar_focused = false;
            lifecycle_terminal.syncTerminalFocus(app);
        }
        platform.c.sweep_window_invalidate();
        return true;
    }
    const vis = app.tree.visible_indices.items;
    if (vis.len == 0) return false;
    if (vk == 0x26 or vk == 0x28 or vk == 0x24 or vk == 0x23) { // Up / Down / Home / End
        const next_vis: usize = switch (vk) {
            0x24 => 0,
            0x23 => vis.len - 1,
            0x26, 0x28 => blk: {
                const cur_vis = if (app.sidebar_selection.primary) |sel| std.mem.indexOfScalar(usize, vis, sel) else null;
                break :blk if (cur_vis) |row|
                    (if (vk == 0x26) row -| 1 else @min(row + 1, vis.len - 1))
                else
                    (if (vk == 0x26) vis.len - 1 else 0);
            },
            else => unreachable,
        };
        if (shift) {
            app.sidebar_selection.selectRange(app.gpa, &app.tree, vis[next_vis], false) catch {};
        } else {
            app.sidebar_selection.setSingle(app.gpa, vis[next_vis]) catch {};
        }
        ui_sidebar.ensureSidebarVisRowVisible(app, next_vis);
        platform.c.sweep_window_invalidate();
        return true;
    }
    if (shift) return false;
    const sel = app.sidebar_selection.primary orelse return false;
    if (sel >= app.tree.nodes.items.len) return false;
    const node = app.tree.nodes.items[sel];
    switch (vk) {
        0x25 => { // Left
            if (node.is_dir and node.expanded) {
                toggleSidebarDir(app, sel);
            } else if (node.parent) |par| {
                app.sidebar_selection.setSingle(app.gpa, par) catch {};
                if (std.mem.indexOfScalar(usize, vis, par)) |row| ui_sidebar.ensureSidebarVisRowVisible(app, row);
            }
        },
        0x27 => { // Right
            if (node.is_dir and !node.expanded) toggleSidebarDir(app, sel);
        },
        0x0D, 0x20 => { // Enter / Space
            if (node.is_dir) {
                toggleSidebarDir(app, sel);
            } else {
                lifecycle_workspace.openFile(app, node.full_path) catch {};
                if (vk == 0x20) app.sidebar_focused = true;
                lifecycle_terminal.syncTerminalFocus(app);
            }
        },
        else => return false,
    }
    platform.c.sweep_window_invalidate();
    return true;
}

fn handleEditorCtrlKey(app: *App, doc: *Document, leaf: ?*const PaneSlot, vk: u32, shift: bool, now: i64) bool {
    const moves_cursor = switch (vk) {
        0x23, 0x24, 0x25, 0x27 => true,
        else => false,
    };
    if (moves_cursor or (!shift and vk == 'A')) ui_layout.rememberCursor(app, doc);
    if (shift and !moves_cursor) return false;
    switch (vk) {
        'Z' => ui_commands.executeCommand(app, .undo),
        'Y' => ui_commands.executeCommand(app, .redo),
        'D' => ui_commands.executeCommand(app, .select_next_occurrence),
        0xBF => ui_commands.executeCommand(app, .toggle_line_comment), // Ctrl+/
        'A' => {
            doc.cursors.selectAll(app.gpa, &doc.table) catch {};
            platform.c.sweep_window_invalidate();
        },
        'C', 0x2D => copySelectionToClipboard(app, doc), // Ctrl+C or Ctrl+Insert
        'X' => cutSelectionToClipboard(app, doc, now),
        'V' => platform.c.sweep_window_paste_clipboard(),
        0x25 => {
            doc.cursors.moveWordLeft(&doc.table, shift);
            finishEditorMove(app, doc, leaf, false, true);
        },
        0x27 => {
            doc.cursors.moveWordRight(&doc.table, shift);
            finishEditorMove(app, doc, leaf, false, true);
        },
        0x24 => {
            doc.cursors.moveDocStart(app.gpa, shift) catch {};
            finishEditorMove(app, doc, leaf, true, false);
        },
        0x23 => {
            doc.cursors.moveDocEnd(app.gpa, &doc.table, shift) catch {};
            finishEditorMove(app, doc, leaf, true, false);
        },
        0x08 => {
            doc.backspace(app.gpa, true, now) catch {};
            finishEditorEdit(app, doc, leaf, false, false);
        },
        0x2E => {
            doc.deleteForward(app.gpa, true, now) catch {};
            finishEditorEdit(app, doc, leaf, false, false);
        },
        else => return false,
    }
    return true;
}

fn handleEditorNavKey(app: *App, doc: *Document, leaf: ?*const PaneSlot, vk: u32, shift: bool, now: i64) bool {
    switch (vk) {
        0x1B, 0x21...0x28 => ui_layout.rememberCursor(app, doc),
        else => {},
    }
    switch (vk) {
        0x1B => { // Escape
            if (app.lsp.sig_help != null or app.lsp.hover_info != null or app.hover_active_offset != null) {
                app.lsp.dismissSignatureHelp();
                ui_lsp.clearHover(app);
            } else if (app.active_dialog == .find_replace) {
                platform.c.sweep_dialog_close();
                app.active_dialog = .none;
                doc.search.clear();
            } else {
                doc.cursors.collapseToPrimary();
            }
            platform.c.sweep_window_invalidate();
        },
        0x08 => {
            const revision = doc.table.revision;
            doc.backspace(app.gpa, false, now) catch return true;
            if (doc.table.revision != revision) ui_lsp.markDocChanged(app, doc);
            if (doc.table.revision != revision and doc.cursors.items.items.len == 1) {
                if (app.lsp.is_incomplete or !app.lsp.retargetToCaret(doc)) {
                    const head = doc.cursors.primarySelection().head;
                    if (head > 0 and doc.path != null) {
                        if (doc.table.byteAt(head - 1)) |b| ui_lsp.scheduleCompletion(app, doc, &.{b});
                    } else {
                        ui_lsp.dismissCompletion(app);
                    }
                } else {
                    app.lsp.resolveSelected(app.gpa);
                }
            } else {
                ui_lsp.dismissCompletion(app);
            }
            ui_layout.updateWindowTitle(app);
            finishEditorMove(app, doc, leaf, true, true);
        },
        0x2E => {
            if (shift) {
                cutSelectionToClipboard(app, doc, now);
                return true;
            }
            doc.deleteForward(app.gpa, false, now) catch {};
            finishEditorEdit(app, doc, leaf, true, true);
        },
        0x2D => {
            if (!shift) return false; // Shift+Insert: paste
            platform.c.sweep_window_paste_clipboard();
        },
        0x0D => {
            doc.insertNewline(app.gpa, now) catch {};
            finishEditorEdit(app, doc, leaf, true, true);
        },
        0x09 => {
            if (!shift and (doc.expandEmmet(app.gpa, now) catch false)) {
                finishEditorEdit(app, doc, leaf, true, true);
                return true;
            }
            if (shift) doc.outdentLines(app.gpa, now) catch {} else doc.indentOrTab(app.gpa, now) catch {};
            finishEditorEdit(app, doc, leaf, false, true);
        },
        0x25 => {
            doc.cursors.moveLeft(&doc.table, shift);
            finishEditorMove(app, doc, leaf, false, true);
        },
        0x27 => {
            doc.cursors.moveRight(&doc.table, shift);
            finishEditorMove(app, doc, leaf, false, true);
        },
        0x26, 0x28 => {
            moveEditorVertical(app, doc, leaf, if (vk == 0x26) -1 else 1, shift);
            finishEditorMove(app, doc, leaf, true, true);
        },
        0x24 => {
            doc.cursors.moveHome(&doc.table, shift);
            finishEditorMove(app, doc, leaf, false, true);
        },
        0x23 => {
            doc.cursors.moveEnd(&doc.table, shift);
            finishEditorMove(app, doc, leaf, false, true);
        },
        0x21, 0x22 => {
            const height = if (leaf) |l| ui_layout.editorViewportRect(app, l).height else app.client_h;
            const page: isize = @intFromFloat(@max(1, @floor(height / app.ed_cell_h) - 1));
            moveEditorVertical(app, doc, leaf, if (vk == 0x21) -page else page, shift);
            finishEditorMove(app, doc, leaf, true, true);
        },
        else => return false,
    }
    return true;
}

fn moveEditorVertical(app: *App, doc: *Document, pane: ?*const PaneSlot, delta: isize, extend: bool) void {
    const leaf = pane orelse return doc.cursors.moveVertical(&doc.table, delta, extend);
    const view = ui_layout.editorView(app, doc, ui_layout.editorViewportRect(app, leaf));
    view.moveVertical(&doc.cursors, delta, extend, app.gpa, &app.line_buf);
}

pub fn onKey(ctx: ?*anyopaque, vk: u32, _: u32, mods: u32, down: bool) callconv(.c) bool {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (!down) return false;
    defer lifecycle_workspace.resumeWorkspaceIndex(app);
    ui_layout.dismissTabPath(app);
    ui_layout.dismissPointerTooltip(app);

    const ctrl = (mods & platform.c.SWEEP_MOD_CTRL) != 0;
    const shift = (mods & platform.c.SWEEP_MOD_SHIFT) != 0;
    const alt = (mods & platform.c.SWEEP_MOD_ALT) != 0;
    const column_key = ctrl and shift and alt and switch (vk) {
        0x21, 0x22, 0x25...0x28 => true,
        else => false,
    };
    if (!column_key and !isModifierVk(vk)) app.column_selection = null;

    if (handleCompletionKey(app, vk, ctrl, shift, alt)) return true;

    switch (app.context_menu.handleKey(vk)) {
        .not_open => {},
        .consumed => return true,
        .trigger => |act| {
            ui_menus.executeContextMenuAction(app, act);
            return true;
        },
    }
    if (!isModifierVk(vk) and app.tab_bar.clearPress()) {
        platform.c.sweep_window_invalidate();
        if (vk == 0x1B) return true;
    }

    if (app.sidebar_inline_kind != .none) return ui_sidebar.handleSidebarInlineKey(app, vk, ctrl, shift, alt);

    if (!ctrl and !alt and (vk == 0x5D or (shift and vk == 0x79))) {
        pointer.openFocusedContextMenu(app);
        return true;
    }
    if (ui_lsp.completionEditor(app)) |doc| {
        if (handleEditorShortcut(app, doc, vk, ctrl, shift, alt)) return true;
        if (column_key) {
            columnSelect(app, doc, vk) catch {};
            return true;
        }
    } else app.editor_chord_deadline = null;

    if (handleGlobalShortcut(app, vk, ctrl, shift, alt)) return true;

    if (app.sidebar_focused) return !alt and handleSidebarKey(app, vk, ctrl, shift);

    // Route to focused terminal pane if active
    if (app.panes.focusedLeaf()) |leaf| {
        if (leaf.kind == .terminal) {
            if (leaf.terminal_id) |tid| {
                if (app.findTerminal(tid)) |term| {
                    if (term.exited and !ctrl and !shift and !alt and vk == 0x0D) {
                        lifecycle_terminal.restartTerminalPane(app, leaf.id);
                        return true;
                    }
                    if (((ctrl and shift and !alt and vk == 'V') or (!ctrl and shift and !alt and vk == 0x2D))) {
                        platform.c.sweep_window_paste_clipboard();
                        return true;
                    }
                    if (((ctrl and shift and !alt and vk == 'C') or (ctrl and !shift and !alt and vk == 0x2D))) {
                        if (lifecycle_terminal.copyFocusedTerminalSelection(app)) {
                            term.clearSelection();
                            platform.c.sweep_window_invalidate();
                        }
                        return true;
                    }
                    if (ctrl and !shift and !alt and vk == 'C' and term.hasSelection()) {
                        if (lifecycle_terminal.copyFocusedTerminalSelection(app)) {
                            term.clearSelection();
                            platform.c.sweep_window_invalidate();
                        }
                        return true;
                    }
                    if (ctrl and shift and !alt and vk == 'A') {
                        lifecycle_terminal.selectAllFocusedTerminal(app);
                        return true;
                    }
                    if (!ctrl and shift and !alt) {
                        switch (vk) {
                            0x21 => { // Shift+PageUp
                                term.scrollPage(-1);
                                app.scrollbars.notifyScroll(platform.tickMs());
                                platform.c.sweep_window_request_animation_frame();
                                platform.c.sweep_window_invalidate();
                                return true;
                            },
                            0x22 => { // Shift+PageDown
                                term.scrollPage(1);
                                app.scrollbars.notifyScroll(platform.tickMs());
                                platform.c.sweep_window_request_animation_frame();
                                platform.c.sweep_window_invalidate();
                                return true;
                            },
                            0x24 => { // Shift+Home
                                term.scrollToTop();
                                app.scrollbars.notifyScroll(platform.tickMs());
                                platform.c.sweep_window_request_animation_frame();
                                platform.c.sweep_window_invalidate();
                                return true;
                            },
                            0x23 => { // Shift+End
                                term.scrollToBottom();
                                app.scrollbars.notifyScroll(platform.tickMs());
                                platform.c.sweep_window_request_animation_frame();
                                platform.c.sweep_window_invalidate();
                                return true;
                            },
                            else => {},
                        }
                    }
                    if (term.sendKey(vk, mods, down)) return true;
                }
            }
            return false;
        }
    }

    const doc = ui_lsp.completionEditor(app) orelse return false;
    const leaf = app.panes.focusedLeaf();
    const now = platform.tickMs();
    if (ctrl and !alt) return handleEditorCtrlKey(app, doc, leaf, vk, shift, now);
    if (!ctrl and !alt) return handleEditorNavKey(app, doc, leaf, vk, shift, now);
    return false;
}

pub fn onText(ctx: ?*anyopaque, utf8: [*c]const u8, len: usize) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (app.context_menu.is_open) return;
    if (utf8 == null or len == 0) return;
    const slice = utf8[0..len];

    if (app.sidebar_inline_kind != .none) {
        ui_sidebar.inlineInsertText(app, slice);
        return;
    }
    if (app.sidebar_focused or sendToFocusedTerminal(app, slice, false)) return;

    const doc = app.activeEditorDoc() orelse return;
    const prev_rev = doc.table.revision;
    doc.typeText(app.gpa, slice, platform.tickMs()) catch return;
    if (doc.table.revision != prev_rev) ui_lsp.markDocChanged(app, doc);
    ui_lsp.scheduleCompletion(app, doc, slice);
    if (app.lsp_enabled and slice.len == 1 and doc.cursors.items.items.len == 1) {
        const ch = slice[0];
        if (ch == ')') {
            app.lsp.dismissSignatureHelp();
        } else if (app.lsp.isSignatureTrigger(doc, ch) or (app.lsp.sig_help != null and ch != ' ' and ch != '\t')) {
            app.lsp.requestSignatureHelp(app.gpa, doc, app.tree.root_path, slice, app.lsp.sig_help != null);
        }
    }
    ui_layout.updateWindowTitle(app);
    finishEditorMove(app, doc, app.panes.focusedLeaf(), true, true);
}

pub fn onPaste(ctx: ?*anyopaque, utf8: [*c]const u8, len: usize) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (app.context_menu.is_open or utf8 == null or len == 0) return;
    const slice = utf8[0..len];
    ui_lsp.dismissCompletion(app);
    app.lsp.dismissSignatureHelp();
    ui_lsp.clearHover(app);

    if (app.sidebar_inline_kind != .none) {
        ui_sidebar.inlineInsertText(app, slice);
        return;
    }
    if (app.sidebar_focused or sendToFocusedTerminal(app, slice, true)) return;

    const doc = app.activeEditorDoc() orelse return;
    doc.pasteText(app.gpa, slice, platform.tickMs()) catch return;
    finishEditorEdit(app, doc, app.panes.focusedLeaf(), true, true);
}
