const std = @import("std");
const platform = @import("../../windows/platform.zig");
const doc_mod = @import("../../editor/document.zig");
const visual_col = @import("../../editor/visual_col.zig");
const lsp_mod = @import("../lsp.zig");
const app_mod = @import("../application.zig");
const pointer = @import("pointer.zig");

const App = app_mod.App;
const Document = doc_mod.Document;

pub const ColumnSelection = struct {
    anchor_line: usize,
    anchor_col: usize,
    line: usize,
    col: usize,
};

fn handleEditorShortcut(app: *App, doc: *Document, vk: u32, ctrl: bool, shift: bool, alt: bool) bool {
    const now = platform.tickMs();
    const revision = doc.table.revision;
    if (app.editor_chord_deadline) |deadline| {
        // The modifier may be released and pressed again between chord strokes.
        if (vk == 0x10 or vk == 0x11 or vk == 0x12) return false;
        app.editor_chord_deadline = null;
        if (now <= deadline) {
            if (ctrl and !alt and !shift) switch (vk) {
                'C' => doc.setLineComment(app.gpa, now, true) catch {},
                'U' => doc.setLineComment(app.gpa, now, false) catch {},
                'X' => doc.trimTrailingWhitespace(app.gpa, now) catch {},
                'D' => {
                    app.rememberCursor(doc);
                    _ = doc.cursors.skipNextOccurrence(app.gpa, &doc.table) catch false;
                },
                'I' => app.executeCommand(.show_hover),
                else => {},
            };
            if (doc.table.revision != revision) {
                app.markDocChanged(doc);
                app.updateWindowTitle();
            }
            app.revealEditorSelection(doc);
            return true;
        }
    }

    if (ctrl and !shift and !alt) {
        switch (vk) {
            'K' => {
                app.editor_chord_deadline = now + 5000;
                return true;
            },
            'L' => {
                app.rememberCursor(doc);
                doc.cursors.selectLines(app.gpa, &doc.table) catch {};
            },
            'U' => doc.cursor_undo.undo(app.gpa, revision, &doc.cursors) catch {},
            0x71 => {
                app.rememberCursor(doc);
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
                app.rememberCursor(doc);
                _ = doc.selectAllOccurrences(app.gpa) catch 0;
            },
            'Z' => {
                app.executeCommand(.redo);
                return true;
            },
            0x0D => doc.insertLineAbove(app.gpa, now) catch {},
            0xDC => {
                app.rememberCursor(doc);
                doc.cursors.jumpToBracket(&doc.table);
            },
            else => return false,
        }
    } else if (alt and shift and !ctrl) {
        switch (vk) {
            'A' => doc.toggleBlockComment(app.gpa, now) catch {},
            'F' => {
                app.executeCommand(.format_document);
                return true;
            },
            'I' => {
                app.rememberCursor(doc);
                doc.cursors.insertCursorsAtLineEnds(app.gpa, &doc.table) catch {};
            },
            0x26, 0x28 => {
                app.executeCommand(if (vk == 0x26) .copy_line_up else .duplicate_line);
                return true;
            },
            else => return false,
        }
    } else if (ctrl and alt and !shift and (vk == 0x26 or vk == 0x28)) {
        app.rememberCursor(doc);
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
                app.selectFindMatches(doc);
                return true;
            },
            else => return false,
        }
    } else return false;

    if (doc.table.revision != revision) {
        app.markDocChanged(doc);
        app.updateWindowTitle();
    }
    app.revealEditorSelection(doc);
    return true;
}

fn columnSelect(app: *App, doc: *Document, vk: u32) !void {
    const leaf = app.panes.focusedLeaf().?;
    const viewport = app.editorViewportRect(leaf);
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
    app.rememberCursor(doc);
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
    app.revealEditorSelection(doc);
}

fn columnSelectionLine(app: *App, doc: *const Document, line: usize) ![]const u8 {
    const range = doc.table.lineRange(line);
    try app.line_buf.resize(app.gpa, range.end - range.start);
    _ = doc.table.copyRange(range.start, range.end, app.line_buf.items);
    return app.line_buf.items;
}

fn scrollEditorShortcut(app: *App, doc: *Document, down: bool, page: bool) void {
    const viewport = app.editorViewportRect(app.panes.focusedLeaf().?);
    const step = if (page) @max(app.ed_cell_h, viewport.height - app.ed_cell_h) else app.ed_cell_h;
    const delta = if (down) step else -step;
    doc.scroll_y = std.math.clamp(doc.scroll_y + delta, 0, app.maxScrollY(doc, viewport.height));
    doc.target_scroll_y = doc.scroll_y;
    app.scheduleSession();
    platform.c.sweep_window_invalidate();
}

pub fn onKey(ctx: ?*anyopaque, vk: u32, _: u32, mods: u32, down: bool) callconv(.c) bool {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (!down) return false;
    defer app.resumeWorkspaceIndex();
    app.dismissTabPath();

    const ctrl = (mods & platform.c.SWEEP_MOD_CTRL) != 0;
    const shift = (mods & platform.c.SWEEP_MOD_SHIFT) != 0;
    const alt = (mods & platform.c.SWEEP_MOD_ALT) != 0;
    const column_key = ctrl and shift and alt and switch (vk) {
        0x21, 0x22, 0x25...0x28 => true,
        else => false,
    };
    if (!column_key and vk != 0x10 and vk != 0x11 and vk != 0x12) app.column_selection = null;

    const explicit_completion = app.lsp_enabled and ctrl and !shift and !alt and vk == 0x20;
    if (if (explicit_completion or app.lsp.items.items.len != 0) app.completionEditor() else null) |doc| {
        if (explicit_completion) {
            if (doc.path) |path| {
                if (lsp_mod.supports(path) and doc.cursors.items.items.len == 1 and doc.cursors.primarySelection().isEmpty()) {
                    app.dismissCompletion();
                    app.lsp.requestExplicit(app.gpa, doc, app.tree.root_path) catch {};
                    app.reportLspFailure();
                    return true;
                }
            }
        }
        const completion_key = switch (vk) {
            0x09, 0x0D, 0x1B, 0x21, 0x22, 0x26, 0x28 => true,
            else => false,
        };
        if (completion_key and !ctrl and !shift and !alt and app.completion_popup != null and app.lsp.visible(doc)) {
            const rows = app.completion_popup.?.count;
            switch (vk) {
                0x26, 0x28 => app.moveCompletionSelection(rows, vk == 0x28),
                0x21, 0x22 => app.pageCompletionSelection(rows, vk == 0x22),
                0x09, 0x0D => {
                    app.acceptCompletion(doc);
                    return true;
                },
                0x1B => {
                    app.dismissCompletion();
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
        app.dismissCompletion();
        if (vk != 0x1B) app.lsp.dismissSignatureHelp();
        app.clearHover();
    }

    switch (app.context_menu.handleKey(vk)) {
        .not_open => {},
        .consumed => return true,
        .trigger => |act| {
            app.executeContextMenuAction(act);
            return true;
        },
    }
    if (vk != 0x10 and vk != 0x11 and vk != 0x12 and app.tab_bar.clearPress()) {
        platform.c.sweep_window_invalidate();
        if (vk == 0x1B) return true;
    }

    if (!ctrl and !alt and (vk == 0x5D or (shift and vk == 0x79))) {
        pointer.openFocusedContextMenu(app);
        return true;
    }

    if (app.sidebar_inline_kind != .none) {
        if (app.handleSidebarInlineKey(vk, ctrl, shift, alt)) return true;
    }
    if (app.completionEditor()) |doc| {
        if (handleEditorShortcut(app, doc, vk, ctrl, shift, alt)) return true;
        if (column_key) {
            columnSelect(app, doc, vk) catch {};
            return true;
        }
    } else app.editor_chord_deadline = null;

    if (!ctrl and !shift and !alt and vk == 0x70) { // F1
        app.openCommandPalette();
        return true;
    }
    if (!ctrl and !alt and vk == 0x75) { // F6 / Shift+F6: cycle Windows UI region focus
        app.cycleRegionFocus(shift);
        return true;
    }
    // Global shortcuts
    if (ctrl and shift and !alt) {
        switch (vk) {
            'P' => {
                app.openCommandPalette();
                return true;
            },
            'O' => {
                app.executeCommand(.open_folder);
                return true;
            },
            'S' => {
                app.executeCommand(.save_file_as);
                return true;
            },
            'W' => {
                app.executeCommand(.close_pane);
                return true;
            },
            'Q' => {
                app.executeCommand(.kill_terminal);
                return true;
            },
            'E' => {
                app.executeCommand(.toggle_zoom_pane);
                return true;
            },
            0x20 => {
                app.executeCommand(.trigger_parameter_hints);
                return true;
            },
            0xC0 => {
                app.executeCommand(.split_terminal);
                return true;
            }, // Ctrl+Shift+`
            0x09 => {
                app.executeCommand(.prev_tab);
                return true;
            }, // Ctrl+Shift+Tab
            else => {},
        }
    }
    if (ctrl and !shift and !alt) {
        switch (vk) {
            'N' => {
                if (app.sidebar_focused and app.tree.root_path != null) {
                    app.beginSidebarNewFile(.{ .selection = app.selected_sidebar_node });
                } else {
                    app.executeCommand(.new_file);
                }
                return true;
            },
            'O' => {
                app.executeCommand(.open_file);
                return true;
            },
            'S' => {
                app.executeCommand(.save_file);
                return true;
            },
            'W', 0x73 => { // Ctrl+W or Ctrl+F4
                app.executeCommand(.close_tab);
                return true;
            },
            'P' => {
                app.executeCommand(.quick_open);
                return true;
            },
            'G' => {
                app.executeCommand(.goto_line);
                return true;
            },
            'F' => {
                app.executeCommand(.find);
                return true;
            },
            'H' => {
                app.executeCommand(.find_replace);
                return true;
            },
            'B' => {
                app.executeCommand(.toggle_sidebar);
                return true;
            },
            0x20 => { // Ctrl+Space: trigger LSP completion
                app.executeCommand(.trigger_suggest);
                return true;
            },
            0xC0 => {
                app.executeCommand(.toggle_terminal);
                return true;
            }, // Ctrl+`
            0xDC => {
                app.executeCommand(.split_editor_right);
                return true;
            }, // Ctrl+\
            0xBC => {
                app.executeCommand(.open_settings);
                return true;
            }, // Ctrl+,
            0xBB => {
                app.executeCommand(.zoom_in);
                return true;
            }, // Ctrl+=
            0xBD => {
                app.executeCommand(.zoom_out);
                return true;
            }, // Ctrl+-
            '0' => {
                app.executeCommand(.zoom_reset);
                return true;
            },
            '1'...'9' => {
                const tab_idx = vk - '1';
                if (tab_idx < app.docs.items.len) {
                    app.assignDocToFocusedEditorPane(app.docs.items[tab_idx].id);
                    app.updateWindowTitle();
                    platform.c.sweep_window_invalidate();
                }
                return true;
            },
            0x09, 0x22 => { // Ctrl+Tab or Ctrl+PageDown
                app.executeCommand(.next_tab);
                return true;
            },
            0x21 => { // Ctrl+PageUp
                app.executeCommand(.prev_tab);
                return true;
            },
            else => {},
        }
    }
    if (alt and !ctrl and !shift) {
        switch (vk) {
            0x25 => {
                if (app.panes.focusDirection(app.gpa, .left) catch false) app.scheduleSession();
                platform.c.sweep_window_invalidate();
                return true;
            },
            0x26 => {
                if (app.panes.focusDirection(app.gpa, .up) catch false) app.scheduleSession();
                platform.c.sweep_window_invalidate();
                return true;
            },
            0x27 => {
                if (app.panes.focusDirection(app.gpa, .right) catch false) app.scheduleSession();
                platform.c.sweep_window_invalidate();
                return true;
            },
            0x28 => {
                if (app.panes.focusDirection(app.gpa, .down) catch false) app.scheduleSession();
                platform.c.sweep_window_invalidate();
                return true;
            },
            else => {},
        }
    }

    if (!ctrl and !alt and vk == 0x77) { // F8 / Shift+F8 next/prev diagnostic
        app.executeCommand(if (shift) .prev_problem else .next_problem);
        return true;
    }
    if (!ctrl and !shift and !alt and vk == 0x7B) { // F12 Go to Definition
        app.executeCommand(.goto_definition);
        return true;
    }

    if (!ctrl and !alt and vk == 0x72) { // F3 / Shift+F3 find next/prev
        if (app.completionEditor()) |d| {
            if (d.search.query.items.len > 0) {
                if (d.search.matches.items.len == 0) {
                    d.search.findAll(app.gpa, &d.table, d.cursors.primarySelection().head) catch {};
                }
                const match_opt = if (shift) d.search.prevMatch() else d.search.nextMatch();
                if (match_opt) |mr| {
                    app.rememberCursor(d);
                    d.cursors.setSingle(app.gpa, .{ .anchor = mr.start, .head = mr.end }) catch {};
                    if (app.panes.focusedLeaf()) |l| app.ensureCaretVisible(d, l);
                    app.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                }
            }
        }
        return true;
    }

    if (!ctrl and !shift and !alt) {
        if (vk == 0x71) { // F2
            app.executeCommand(.rename_file);
            return true;
        }
        if (app.sidebar_focused) {
            if (vk == 0x2E) { // Delete in sidebar
                app.executeCommand(.delete_file);
                return true;
            }
            const vis = app.tree.visible_indices.items;
            if (vis.len > 0) {
                if (vk == 0x26 or vk == 0x28) { // Up / Down
                    var cur_vis: usize = 0;
                    if (app.selected_sidebar_node) |sel| {
                        for (vis, 0..) |nid, idx| {
                            if (nid == sel) {
                                cur_vis = idx;
                                break;
                            }
                        }
                    }
                    const next_vis = if (vk == 0x26)
                        (if (cur_vis > 0) cur_vis - 1 else 0)
                    else
                        @min(cur_vis + 1, vis.len - 1);
                    app.selected_sidebar_node = vis[next_vis];
                    app.ensureSidebarVisRowVisible(next_vis);
                    platform.c.sweep_window_invalidate();
                    return true;
                } else if (vk == 0x25 or vk == 0x27) { // Left / Right
                    if (app.selected_sidebar_node) |sel| {
                        if (sel < app.tree.nodes.items.len) {
                            const node = app.tree.nodes.items[sel];
                            if (vk == 0x25) {
                                if (node.is_dir and node.expanded) {
                                    app.last_toggled_dir_idx = sel;
                                    app.dir_expand_start_ms = platform.timeMs();
                                    app.tree.toggleDir(app.gpa, sel) catch {};
                                } else if (node.parent) |par| {
                                    app.selected_sidebar_node = par;
                                }
                            } else if (node.is_dir and !node.expanded) {
                                app.last_toggled_dir_idx = sel;
                                app.dir_expand_start_ms = platform.timeMs();
                                app.tree.toggleDir(app.gpa, sel) catch {};
                            }
                            platform.c.sweep_window_invalidate();
                            return true;
                        }
                    }
                } else if (vk == 0x0D or vk == 0x20) { // Enter / Space
                    if (app.selected_sidebar_node) |sel| {
                        if (sel < app.tree.nodes.items.len) {
                            const node = app.tree.nodes.items[sel];
                            if (node.is_dir) {
                                app.last_toggled_dir_idx = sel;
                                app.dir_expand_start_ms = platform.timeMs();
                                app.tree.toggleDir(app.gpa, sel) catch {};
                            } else {
                                app.openFile(node.full_path) catch {};
                            }
                            platform.c.sweep_window_invalidate();
                            return true;
                        }
                    }
                }
            }
        }
    }

    // Route to focused terminal pane if active
    if (app.panes.focusedLeaf()) |leaf| {
        if (leaf.kind == .terminal) {
            if (ctrl and shift and vk == 'V') {
                platform.c.sweep_window_paste_clipboard();
                return true;
            }
            if (leaf.terminal_id) |tid| {
                if (app.findTerminal(tid)) |term| {
                    if (term.sendKey(vk, mods, down)) return true;
                }
            }
            return false;
        }
    }

    // Editor pane key handling
    const doc = app.completionEditor() orelse return false;
    const leaf = app.panes.focusedLeaf();
    const now = platform.tickMs();

    if (ctrl and !alt) {
        const moves_cursor = switch (vk) {
            0x23, 0x24, 0x25, 0x27 => true,
            else => false,
        };
        if (moves_cursor or (!shift and vk == 'A')) app.rememberCursor(doc);
        if (shift and !moves_cursor) return false;
        switch (vk) {
            'Z' => {
                app.executeCommand(.undo);
                return true;
            },
            'Y' => {
                app.executeCommand(.redo);
                return true;
            },
            'D' => {
                app.executeCommand(.select_next_occurrence);
                return true;
            },
            0xBF => {
                app.executeCommand(.toggle_line_comment);
                return true;
            }, // Ctrl+/
            'A' => {
                doc.cursors.selectAll(app.gpa, &doc.table) catch {};
                platform.c.sweep_window_invalidate();
                return true;
            },
            'C' => {
                if (doc.copyText(app.gpa)) |txt| {
                    defer app.gpa.free(txt);
                    platform.writeClipboard(txt);
                } else |_| {}
                return true;
            },
            'X' => {
                if (doc.cutText(app.gpa, now)) |txt| {
                    defer app.gpa.free(txt);
                    platform.writeClipboard(txt);
                    app.markDocChanged(doc);
                    app.updateWindowTitle();
                    platform.c.sweep_window_invalidate();
                } else |_| {}
                return true;
            },
            'V', 0x2D => {
                if (vk == 0x2D) { // Ctrl+Insert: copy
                    if (doc.copyText(app.gpa)) |txt| {
                        defer app.gpa.free(txt);
                        platform.writeClipboard(txt);
                    } else |_| {}
                    return true;
                }
                platform.c.sweep_window_paste_clipboard();
                return true;
            },
            0x25 => {
                doc.cursors.moveWordLeft(&doc.table, shift);
                app.resetCursorBlink();
                platform.c.sweep_window_invalidate();
                return true;
            },
            0x27 => {
                doc.cursors.moveWordRight(&doc.table, shift);
                app.resetCursorBlink();
                platform.c.sweep_window_invalidate();
                return true;
            },
            0x24 => {
                doc.cursors.moveDocStart(app.gpa, shift) catch {};
                if (leaf) |l| app.ensureCaretVisible(doc, l);
                platform.c.sweep_window_invalidate();
                return true;
            },
            0x23 => {
                doc.cursors.moveDocEnd(app.gpa, &doc.table, shift) catch {};
                if (leaf) |l| app.ensureCaretVisible(doc, l);
                platform.c.sweep_window_invalidate();
                return true;
            },
            0x08 => {
                doc.backspace(app.gpa, true, now) catch {};
                app.markDocChanged(doc);
                app.updateWindowTitle();
                platform.c.sweep_window_invalidate();
                return true;
            },
            0x2E => {
                doc.deleteForward(app.gpa, true, now) catch {};
                app.markDocChanged(doc);
                app.updateWindowTitle();
                platform.c.sweep_window_invalidate();
                return true;
            },
            else => {},
        }
    }

    if (!ctrl and !alt) {
        switch (vk) {
            0x1B, 0x21...0x28 => app.rememberCursor(doc),
            else => {},
        }
        switch (vk) {
            0x1B => { // Escape
                if (app.lsp.sig_help != null or app.lsp.hover_info != null or app.hover_active_offset != null) {
                    app.lsp.dismissSignatureHelp();
                    app.clearHover();
                } else if (app.active_dialog == .find_replace) {
                    platform.c.sweep_dialog_close();
                    app.active_dialog = .none;
                    doc.search.clear();
                } else {
                    doc.cursors.collapseToPrimary();
                }
                platform.c.sweep_window_invalidate();
                return true;
            },
            0x08 => {
                const revision = doc.table.revision;
                doc.backspace(app.gpa, false, now) catch return true;
                if (doc.table.revision != revision) app.markDocChanged(doc);
                if (doc.table.revision != revision and doc.cursors.items.items.len == 1) {
                    if (app.lsp.is_incomplete or !app.lsp.retargetToCaret(doc)) {
                        const head = doc.cursors.primarySelection().head;
                        if (head > 0 and doc.path != null) {
                            if (doc.table.byteAt(head - 1)) |b| app.scheduleCompletion(doc, &.{b});
                        } else {
                            app.dismissCompletion();
                        }
                    } else {
                        app.lsp.resolveSelected(app.gpa);
                    }
                } else {
                    app.dismissCompletion();
                }
                app.updateWindowTitle();
                if (leaf) |l| app.ensureCaretVisible(doc, l);
                app.resetCursorBlink();
                platform.c.sweep_window_invalidate();
                return true;
            },
            0x2E => {
                if (shift) {
                    if (doc.cutText(app.gpa, now)) |txt| {
                        defer app.gpa.free(txt);
                        platform.writeClipboard(txt);
                        app.markDocChanged(doc);
                        app.updateWindowTitle();
                        platform.c.sweep_window_invalidate();
                    } else |_| {}
                    return true;
                }
                doc.deleteForward(app.gpa, false, now) catch {};
                app.markDocChanged(doc);
                app.updateWindowTitle();
                if (leaf) |l| app.ensureCaretVisible(doc, l);
                app.resetCursorBlink();
                platform.c.sweep_window_invalidate();
                return true;
            },
            0x2D => {
                if (shift) { // Shift+Insert: paste
                    platform.c.sweep_window_paste_clipboard();
                    return true;
                }
            },
            0x0D => {
                doc.insertNewline(app.gpa, now) catch {};
                app.markDocChanged(doc);
                app.updateWindowTitle();
                if (leaf) |l| app.ensureCaretVisible(doc, l);
                app.resetCursorBlink();
                platform.c.sweep_window_invalidate();
                return true;
            },
            0x09 => {
                if (shift) doc.outdentLines(app.gpa, now) catch {} else doc.indentOrTab(app.gpa, now) catch {};
                app.markDocChanged(doc);
                app.updateWindowTitle();
                app.resetCursorBlink();
                platform.c.sweep_window_invalidate();
                return true;
            },
            0x25 => {
                doc.cursors.moveLeft(&doc.table, shift);
                app.resetCursorBlink();
                platform.c.sweep_window_invalidate();
                return true;
            },
            0x27 => {
                doc.cursors.moveRight(&doc.table, shift);
                app.resetCursorBlink();
                platform.c.sweep_window_invalidate();
                return true;
            },
            0x26 => {
                doc.cursors.moveVertical(&doc.table, -1, shift);
                if (leaf) |l| app.ensureCaretVisible(doc, l);
                app.resetCursorBlink();
                platform.c.sweep_window_invalidate();
                return true;
            },
            0x28 => {
                doc.cursors.moveVertical(&doc.table, 1, shift);
                if (leaf) |l| app.ensureCaretVisible(doc, l);
                app.resetCursorBlink();
                platform.c.sweep_window_invalidate();
                return true;
            },
            0x24 => {
                doc.cursors.moveHome(&doc.table, shift);
                app.resetCursorBlink();
                platform.c.sweep_window_invalidate();
                return true;
            },
            0x23 => {
                doc.cursors.moveEnd(&doc.table, shift);
                app.resetCursorBlink();
                platform.c.sweep_window_invalidate();
                return true;
            },
            0x21, 0x22 => {
                const height = if (leaf) |l| app.editorViewportRect(l).height else app.client_h;
                const page: isize = @intFromFloat(@max(1, @floor(height / app.ed_cell_h) - 1));
                doc.cursors.moveVertical(&doc.table, if (vk == 0x21) -page else page, shift);
                if (leaf) |l| app.ensureCaretVisible(doc, l);
                app.resetCursorBlink();
                platform.c.sweep_window_invalidate();
                return true;
            },
            else => {},
        }
    }
    return false;
}

pub fn onText(ctx: ?*anyopaque, utf8: [*c]const u8, len: usize) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (app.context_menu.is_open) return;
    if (utf8 == null or len == 0) return;
    const slice = utf8[0..len];

    if (app.sidebar_inline_kind != .none) {
        app.inlineInsertText(slice);
        return;
    }

    if (app.panes.focusedLeaf()) |leaf| {
        if (leaf.kind == .terminal) {
            if (leaf.terminal_id) |tid| {
                if (app.findTerminal(tid)) |term| term.sendBytes(slice);
            }
            return;
        }
    }

    const doc = app.activeEditorDoc() orelse return;
    const prev_rev = doc.table.revision;
    doc.typeText(app.gpa, slice, platform.tickMs()) catch return;
    if (doc.table.revision != prev_rev) app.markDocChanged(doc);
    app.scheduleCompletion(doc, slice);
    if (app.lsp_enabled and slice.len == 1 and doc.cursors.items.items.len == 1) {
        const ch = slice[0];
        if (ch == ')') {
            app.lsp.dismissSignatureHelp();
        } else if (app.lsp.isSignatureTrigger(doc, ch) or (app.lsp.sig_help != null and ch != ' ' and ch != '\t')) {
            app.lsp.requestSignatureHelp(app.gpa, doc, app.tree.root_path, slice, app.lsp.sig_help != null);
        }
    }
    app.updateWindowTitle();
    if (app.panes.focusedLeaf()) |l| app.ensureCaretVisible(doc, l);
    app.resetCursorBlink();
    platform.c.sweep_window_invalidate();
}

pub fn onPaste(ctx: ?*anyopaque, utf8: [*c]const u8, len: usize) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (utf8 == null or len == 0) return;
    const slice = utf8[0..len];
    app.dismissCompletion();
    app.lsp.dismissSignatureHelp();
    app.clearHover();

    if (app.sidebar_inline_kind != .none) {
        app.inlineInsertText(slice);
        return;
    }

    if (app.panes.focusedLeaf()) |leaf| {
        if (leaf.kind == .terminal) {
            if (leaf.terminal_id) |tid| {
                if (app.findTerminal(tid)) |term| term.sendBytes(slice);
            }
            return;
        }
    }

    const doc = app.activeEditorDoc() orelse return;
    doc.pasteText(app.gpa, slice, platform.tickMs()) catch return;
    app.markDocChanged(doc);
    app.updateWindowTitle();
    if (app.panes.focusedLeaf()) |l| app.ensureCaretVisible(doc, l);
    app.resetCursorBlink();
    platform.c.sweep_window_invalidate();
}
