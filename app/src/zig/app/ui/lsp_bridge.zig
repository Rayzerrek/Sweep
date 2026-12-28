const std = @import("std");
const platform = @import("../../windows/platform.zig");
const doc_mod = @import("../../editor/document.zig");
const emmet = @import("../../editor/emmet.zig");
const css_frameworks = @import("../css_frameworks.zig");
const lsp_mod = @import("../lsp.zig");
const navigation = @import("../navigation_history.zig");
const snippet_mod = @import("../snippet.zig");
const app_mod = @import("../state.zig");
const lifecycle_startup = @import("../lifecycle/startup.zig");
const lifecycle_workspace = @import("../lifecycle/workspace.zig");
const ui_layout = @import("layout.zig");

const App = app_mod.App;
const Document = doc_mod.Document;
const Selection = doc_mod.Selection;

// Paint already traverses the focused pane. Defer activation to the window
// queue so opening a document never serializes text inside a GPU frame.
pub fn observeLspFocus(app: *App, doc_id: ?u32, is_editor: bool) void {
    const next = if (is_editor) doc_id else null;
    if (!app.lsp_enabled or app.lsp_focused_doc == next) return;
    app.lsp_focused_doc = next;
    app.lsp_warm_pending = false;
    app.lsp_warm_deadline = null;
    app.lsp.dismissSignatureHelp();
    clearHover(app);
    const doc = app.findDoc(next orelse return) orelse return;
    if (doc.usesLargeFileMode() or !lsp_mod.supports(doc.path orelse return)) return;
    app.lsp_warm_pending = true;
    app.lsp_warm_deadline = platform.tickMs() + 1;
    rescheduleLspWake(app);
}

pub fn rescheduleLspWake(app: *App) void {
    const now = platform.tickMs();
    var earliest: ?i64 = null;
    inline for ([_]?i64{
        app.lsp_warm_deadline,
        if (app.completion_wake) |w| w.deadline else null,
        app.doc_sync_deadline,
        app.hover_dwell_deadline,
        app.tab_bar.path_deadline,
        app.tooltip.nextWakeMs(),
        app.lsp.nextPendingWakeMs(),
        app.scrollbars.nextFadeWakeMs(now),
    }) |cand| {
        if (cand) |d| {
            earliest = if (earliest) |e| @min(e, d) else d;
        }
    }
    const target = earliest orelse {
        if (app.lsp_wake_deadline != 0) {
            app.lsp_wake_deadline = 0;
            platform.c.sweep_window_schedule_lsp_wake(0);
        }
        return;
    };
    if (app.lsp_wake_deadline != 0 and app.lsp_wake_deadline <= target) return;
    const delay: u32 = if (target <= now) 1 else @intCast(@min(target - now, 60_000));
    app.lsp_wake_deadline = target;
    platform.c.sweep_window_schedule_lsp_wake(delay);
}

pub fn clearHover(app: *App) void {
    app.hover_dwell_deadline = null;
    app.hover_dwell_offset = null;
    app.hover_dwell_doc_id = null;
    app.hover_active_offset = null;
    app.hover_bounds = null;
    app.lsp.dismissHover();
}

pub fn markDocChanged(app: *App, doc: *Document) void {
    lifecycle_startup.scheduleSession(app);
    clearHover(app);
    if (!app.lsp_enabled or !lsp_mod.supports(doc.path orelse "")) return;
    if (doc.usesLargeFileMode()) {
        app.lsp.forget(app.gpa, doc);
        return;
    }
    if (app.doc_sync_doc_id) |previous| {
        if (previous != doc.id) {
            if (app.findDoc(previous)) |other| app.lsp.flushDoc(app.gpa, other);
            app.doc_sync_deadline = null;
        }
    }
    const now = platform.tickMs();
    app.lsp.noteDocEdited(doc, now);
    app.doc_sync_doc_id = doc.id;
    app.doc_sync_deadline = app.lsp.syncDeadline(doc, now, app.doc_sync_deadline);
    rescheduleLspWake(app);
}

pub fn triggerHoverAt(app: *App, doc: *Document, offset: usize) void {
    if (app.lsp.hasDiagnosticAt(doc, offset)) platform.c.sweep_window_invalidate();
    if (lsp_mod.supports(doc.path orelse "")) {
        app.lsp.requestHover(app.gpa, doc, app.tree.root_path, offset);
        if (app.lsp.nextPendingWakeMs() != null) rescheduleLspWake(app);
    }
}

pub fn jumpDiagnostic(app: *App, forward: bool) void {
    const doc = app.activeEditorDoc() orelse return;
    const diags = app.lsp.diagnosticsFor(doc);
    if (diags.len == 0) {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_INFO, "Problems", "No diagnostics in current file");
        return;
    }
    const head = doc.cursors.primarySelection().head;
    var chosen: usize = 0;
    if (forward) {
        chosen = 0;
        for (diags, 0..) |d, i| {
            if (d.start > head) {
                chosen = i;
                break;
            }
        }
    } else {
        chosen = diags.len - 1;
        var i = diags.len;
        while (i > 0) {
            i -= 1;
            if (diags[i].start < head) {
                chosen = i;
                break;
            }
        }
    }
    const target = diags[chosen];
    doc.cursors.setSingle(app.gpa, Selection.caret(@min(target.start, doc.table.totalBytes()))) catch {};
    if (app.panes.focusedLeaf()) |leaf| ui_layout.ensureCaretVisible(app, doc, leaf);
    app.hover_active_offset = target.start;
    app.lsp.dismissHover();
    ui_layout.resetCursorBlink(app);
    platform.c.sweep_window_invalidate();
}

pub fn focusedEditorDocument(app: *const App) ?*Document {
    const pane = app.panes.focusedLeaf() orelse return null;
    if (pane.kind != .editor) return null;
    return app.findDoc(pane.active_doc_id orelse return null);
}

pub fn completionEditor(app: *const App) ?*Document {
    if (app.sidebar_focused or app.sidebar_inline_kind != .none or (app.active_dialog != .none and app.active_dialog != .find_replace) or app.context_menu.is_open) return null;
    return focusedEditorDocument(app);
}

pub fn dismissCompletion(app: *App) void {
    app.completion_wake = null;
    app.completion_popup = null;
    app.completion_first = 0;
    app.completion_hover = null;
    app.completion_pressed = null;
    app.completion_was_open = false;
    const repaint = app.lsp.items.items.len != 0;
    app.lsp.clear(app.gpa);
    rescheduleLspWake(app);
    if (repaint) platform.c.sweep_window_invalidate();
}

pub fn tryCssFrameworkCompletion(app: *App, doc: *Document, allow_empty_token: bool) bool {
    if (doc.usesLargeFileMode()) return false;
    const fmt = emmet.formatFromPath(doc.path);
    if (fmt == .none) return false;
    if (completionEditor(app) != doc or doc.cursors.items.items.len != 1) return false;
    const sel = doc.cursors.primarySelection();
    if (!sel.isEmpty()) return false;

    const lc = doc.table.offsetToLineCol(sel.head);
    const lr = doc.table.lineRange(lc.line);
    if (sel.head < lr.start or sel.head > lr.end) return false;
    const prefix_len = sel.head - lr.start;
    if (prefix_len == 0 or prefix_len > 2048) return false;

    var line_buf: [2048]u8 = undefined;
    _ = doc.table.copyRange(lr.start, sel.head, line_buf[0..prefix_len]);
    const ctx = css_frameworks.extractClassContext(line_buf[0..prefix_len], doc.path) orelse return false;
    if (!allow_empty_token and ctx.token.len == 0) return false;

    var detected = app.css_frameworks.resolveWorkspace(app.gpa, app.tree.root_path);
    if (fmt == .html) {
        var head_buf: [2048]u8 = undefined;
        const head_len = @min(doc.table.totalBytes(), head_buf.len);
        if (head_len > 0) {
            _ = doc.table.copyRange(0, head_len, head_buf[0..head_len]);
            detected = css_frameworks.mergeFromHtmlHead(detected, head_buf[0..head_len]);
        }
    }
    if (!detected.any()) return false;

    var arena = std.heap.ArenaAllocator.init(app.gpa);
    var items: std.ArrayList(lsp_mod.Item) = .empty;
    css_frameworks.complete(
        arena.allocator(),
        detected,
        ctx.token,
        lr.start + ctx.replace_start,
        lr.start + ctx.replace_end,
        &items,
    ) catch {
        arena.deinit();
        return false;
    };

    const was_open = app.lsp.visible(doc);
    if (items.items.len == 0) {
        arena.deinit();
        if (was_open) dismissCompletion(app);
        return false;
    }

    return showLocalCompletions(app, doc, sel.head, arena, items.items);
}

pub fn tryEmmetCompletion(app: *App, doc: *Document) bool {
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    const owned = arena.allocator();
    const suggestion = (emmet.suggest(doc, app.gpa, owned) catch null) orelse {
        arena.deinit();
        return false;
    };
    const expanded = suggestion.expansion;
    const edits = owned.alloc(lsp_mod.Edit, 1) catch {
        arena.deinit();
        return false;
    };
    edits[0] = .{ .start = suggestion.start, .end = suggestion.end, .text = expanded.text };
    var preview_len = @min(expanded.text.len, 1024);
    while (preview_len < expanded.text.len and expanded.text[preview_len] & 0xC0 == 0x80) preview_len -= 1;
    return showLocalCompletions(app, doc, suggestion.end, arena, &.{.{
        .kind = 15,
        .label = suggestion.label,
        .detail = "Emmet",
        .documentation = expanded.text[0..preview_len],
        .selection = .{ .anchor = expanded.anchor, .head = expanded.head },
        .edits = edits,
        .primary = 0,
    }});
}

fn showLocalCompletions(app: *App, doc: *Document, caret: usize, arena: std.heap.ArenaAllocator, items: []const lsp_mod.Item) bool {
    app.completion_wake = null;
    app.lsp.setLocalCompletions(app.gpa, doc, caret, arena, items);
    app.completion_popup = null;
    app.completion_first = 0;
    app.completion_hover = null;
    app.completion_pressed = null;
    rescheduleLspWake(app);
    platform.c.sweep_window_invalidate();
    return app.lsp.visible(doc);
}

pub fn scheduleCompletion(app: *App, doc: *Document, typed: []const u8) void {
    if (typed.len == 0) return;
    if (doc.usesLargeFileMode() or completionEditor(app) != doc or doc.cursors.items.items.len != 1) {
        dismissCompletion(app);
        return;
    }
    const b = typed[typed.len - 1];
    if (std.ascii.isWhitespace(b)) {
        dismissCompletion(app);
        return;
    }
    if (tryCssFrameworkCompletion(app, doc, false)) return;

    const trigger: ?u8 = if (app.lsp_enabled and typed.len == 1 and app.lsp.isCompletionTrigger(doc, b)) b else null;
    const request_lsp = app.lsp_enabled and lsp_mod.supports(doc.path orelse "") and
        (trigger != null or std.ascii.isAlphanumeric(b) or b == '_' or b == '$' or b >= 0x80);
    if (!request_lsp and emmet.formatFromPath(doc.path) == .none) {
        dismissCompletion(app);
        return;
    }
    app.completion_wake = null;
    app.lsp.cancelPending(app.gpa);
    const can_retarget = request_lsp and trigger == null and !app.lsp.is_incomplete and app.lsp.retargetToCaret(doc);
    if (can_retarget) {
        app.completion_first = 0;
        app.completion_hover = null;
        app.completion_pressed = null;
        app.lsp.resolveSelected(app.gpa);
        platform.c.sweep_window_invalidate();
        if (emmet.formatFromPath(doc.path) == .none) {
            rescheduleLspWake(app);
            return;
        }
    } else {
        app.completion_popup = null;
        app.completion_hover = null;
        app.completion_pressed = null;
    }
    const want_lsp = request_lsp and !can_retarget;
    const debounce_ms: u32 = if (trigger != null) 10 else 25;
    app.completion_wake = .{
        .doc_id = doc.id,
        .revision = doc.table.revision,
        .head = doc.cursors.primarySelection().head,
        .deadline = platform.tickMs() + debounce_ms,
        .trigger = trigger,
        .request_lsp = want_lsp,
    };
    rescheduleLspWake(app);
}

pub fn onLspWake(ctx: ?*anyopaque) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    app.lsp_wake_deadline = 0;
    const now = platform.tickMs();

    if (app.tab_bar.showPathIfDue(now)) {
        if (!platform.c.sweep_animations_enabled()) _ = app.tab_bar.tickPath(0, false);
        ui_layout.syncPointerTooltip(app);
        platform.c.sweep_window_request_animation_frame();
        platform.c.sweep_window_invalidate();
    }
    if (app.tooltip.wake(now, platform.c.sweep_animations_enabled())) {
        platform.c.sweep_window_request_animation_frame();
        platform.c.sweep_window_invalidate();
    }
    if (app.scrollbars.dragging == .none and app.scrollbars.activity_t > 0.001 and now - app.scrollbars.last_activity_ms > 500) {
        platform.c.sweep_window_request_animation_frame();
    }

    if (app.lsp_warm_deadline) |wd| {
        if (wd <= now) {
            app.lsp_warm_deadline = null;
            if (app.lsp_warm_pending) {
                app.lsp_warm_pending = false;
                if (focusedEditorDocument(app)) |doc| {
                    if (app.lsp_focused_doc == doc.id) app.lsp.activate(app.gpa, doc, app.tree.root_path);
                }
            }
        }
    }

    if (app.completion_wake) |wake| {
        if (wake.deadline <= now) {
            app.completion_wake = null;
            if (completionEditor(app)) |doc| {
                if (doc.id == wake.doc_id and doc.table.revision == wake.revision and
                    doc.cursors.primarySelection().head == wake.head)
                {
                    if (!tryEmmetCompletion(app, doc) and !app.lsp.visible(doc)) dismissCompletion(app);
                    if (wake.request_lsp) {
                        app.lsp.request(app.gpa, doc, app.tree.root_path, if (wake.trigger) |b| &.{b} else null) catch {};
                    }
                }
            }
        }
    }

    if (app.doc_sync_deadline) |sd| {
        if (sd <= now) {
            app.doc_sync_deadline = null;
            if (app.doc_sync_doc_id) |did| {
                if (app.findDoc(did)) |doc| app.lsp.flushDocAt(app.gpa, doc, now);
            }
            app.doc_sync_doc_id = null;
        }
    }
    app.lsp.flushPending(app.gpa, now);

    if (app.hover_dwell_deadline) |hd| {
        if (hd <= now) {
            app.hover_dwell_deadline = null;
            if (app.hover_dwell_doc_id) |did| {
                if (app.hover_dwell_offset) |off| {
                    if (completionEditor(app)) |doc| {
                        if (doc.id == did and app.completion_popup == null) {
                            app.hover_active_offset = off;
                            triggerHoverAt(app, doc, off);
                        }
                    }
                }
            }
        }
    }

    rescheduleLspWake(app);
}

fn openNavigationDocument(app: *App, path: []const u8) ?*Document {
    const doc = (lifecycle_workspace.openFileDocument(app, path) catch return null) orelse return null;
    if (focusedEditorDocument(app) != doc or doc.deferred_view != null) return null;
    return doc;
}

fn showNavigationCaret(app: *App, doc: *Document, offset: usize) bool {
    var off = @min(offset, doc.table.totalBytes());
    // A saved byte column may fall inside a UTF-8 character after an edit.
    while (off > 0) : (off -= 1) {
        const byte = doc.table.byteAt(off) orelse break;
        if (byte & 0xC0 != 0x80) break;
    }
    doc.cursors.setSingle(app.gpa, Selection.caret(off)) catch return false;
    clearHover(app);
    app.lsp.dismissSignatureHelp();
    if (app.panes.focusedLeaf()) |leaf| ui_layout.ensureCaretVisible(app, doc, leaf);
    lifecycle_startup.scheduleSession(app);
    ui_layout.resetCursorBlink(app);
    platform.c.sweep_window_invalidate();
    return true;
}

pub fn navigateHistory(app: *App, direction: navigation.Direction) void {
    while (app.navigation_history.step(direction)) |target| {
        const doc = openNavigationDocument(app, target.path) orelse continue;
        if (showNavigationCaret(app, doc, doc.table.lineColToOffset(target.line, target.col))) {
            app.lsp.cancelDefinition(app.gpa);
            return;
        }
    }
}

fn jumpToDefinition(app: *App, target: lsp_mod.DefinitionTarget) void {
    const origin_doc = completionEditor(app) orelse return;
    const path = origin_doc.path orelse return;
    const origin = origin_doc.table.offsetToLineCol(origin_doc.cursors.primarySelection().head);
    const doc = openNavigationDocument(app, target.path) orelse return;
    const offset = lsp_mod.utf16ToOffset(&doc.table, target.line, target.character) orelse
        doc.table.lineColToOffset(target.line, target.character);
    if (!showNavigationCaret(app, doc, offset)) return;
    const destination = doc.table.offsetToLineCol(doc.cursors.primarySelection().head);
    app.navigation_history.record(app.gpa, .{ .path = path, .line = origin.line, .col = origin.col }, .{
        .path = doc.path.?,
        .line = destination.line,
        .col = destination.col,
    }) catch {};
}

pub fn onLspMessage(ctx: ?*anyopaque, token: u32, bytes: [*c]const u8, len: usize) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    const had_pending = app.lsp.pending != null;
    if (app.lsp.receive(app.gpa, token, if (bytes != null) bytes[0..len] else null, completionEditor(app))) {
        if (had_pending and app.lsp.pending == null) {
            app.completion_hover = null;
            app.completion_pressed = null;
        }
        app.completion_popup = null;
        platform.c.sweep_window_invalidate();
    }
    if (app.lsp.takeDefinition(app.gpa)) |def_val| {
        var def = def_val;
        defer def.deinit(app.gpa);
        if (def.empty_explicit) {
            ui_layout.showToast(app, platform.c.SWEEP_NOTICE_INFO, "Definition", "No definition found");
        } else if (def.path.len > 0) {
            jumpToDefinition(app, def);
        }
    }
    reportLspFailure(app);
    if (app.lsp.nextPendingWakeMs() != null) rescheduleLspWake(app);
}

pub fn reportLspFailure(app: *App) void {
    const message = app.lsp.failureMessage();
    if (app.lsp.takeFailure()) |server| {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_WARNING, server.label(), if (message.len != 0) message else "Check the language server installation and PATH.");
    }
}

pub fn acceptCompletion(app: *App, doc: *Document) void {
    if (!app.lsp.visible(doc)) return;
    if (app.lsp.selected >= app.lsp.items.items.len) return;
    const item = app.lsp.items.items[app.lsp.selected];
    if (item.primary >= item.edits.len or item.edits.len > 64) {
        dismissCompletion(app);
        return;
    }
    var edits_buf: [64]lsp_mod.Edit = undefined;
    var expansion: ?snippet_mod.Expanded = null;
    defer if (expansion) |exp| app.gpa.free(exp.text);
    var selection = item.selection;
    const edits = if (selection == null) blk: {
        const exp = expandCompletionSnippet(app, doc, item) catch {
            dismissCompletion(app);
            return;
        };
        expansion = exp;
        selection = .{ .anchor = exp.anchor, .head = exp.head };
        const buf = edits_buf[0..item.edits.len];
        @memcpy(buf, item.edits);
        buf[item.primary].text = exp.text;
        break :blk buf;
    } else item.edits;

    doc.applyTextEditsWithSelection(
        app.gpa,
        edits,
        item.primary,
        selection,
        platform.tickMs(),
    ) catch {
        dismissCompletion(app);
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_WARNING, "Completion unavailable", "Could not apply the selected edit.");
        return;
    };
    const inside_parens = if (expansion) |exp| exp.inside_call_parens else false;
    dismissCompletion(app);
    markDocChanged(app, doc);
    if (inside_parens) {
        app.lsp.requestSignatureHelp(app.gpa, doc, app.tree.root_path, "(", false);
    }
    ui_layout.updateWindowTitle(app);
    if (app.panes.focusedLeaf()) |pane| ui_layout.ensureCaretVisible(app, doc, pane);
    ui_layout.resetCursorBlink(app);
    platform.c.sweep_window_invalidate();
}

fn expandCompletionSnippet(app: *App, doc: *const Document, item: lsp_mod.Item) !snippet_mod.Expanded {
    const pe = item.edits[item.primary];
    const line_idx = doc.table.offsetToLineCol(pe.start).line;
    const lr = doc.table.lineRange(line_idx);
    var indent_end = lr.start;
    var indent_buf: [256]u8 = undefined;
    while (indent_end < lr.end and indent_end - lr.start < indent_buf.len) {
        const b = doc.table.byteAt(indent_end) orelse break;
        if (b != ' ' and b != '\t') break;
        indent_end += 1;
    }
    const indent_len = indent_end - lr.start;
    _ = doc.table.copyRange(lr.start, lr.start + indent_len, indent_buf[0..indent_len]);
    const followed_paren = doc.table.byteAt(pe.end) == '(';
    const is_callable = item.kind == 2 or item.kind == 3 or item.kind == 4;

    return snippet_mod.expand(app.gpa, pe.text, .{
        .is_snippet = item.insert_format == 2,
        .line_ending = doc.lineEnding().bytes(),
        .base_indent = indent_buf[0..indent_len],
        .tab_size = doc.tab_size,
        .insert_spaces = doc.insert_spaces,
        .followed_by_open_paren = followed_paren,
        .is_callable = is_callable,
    });
}

pub fn moveCompletionSelection(app: *App, rows: usize, down: bool) void {
    const last = app.lsp.items.items.len - 1;
    if (down) {
        app.lsp.selected = if (app.lsp.selected >= last) 0 else app.lsp.selected + 1;
    } else {
        app.lsp.selected = if (app.lsp.selected == 0) last else app.lsp.selected - 1;
    }
    app.completion_first = if (app.lsp.selected < app.completion_first)
        app.lsp.selected
    else
        @max(app.completion_first, app.lsp.selected + 1 -| rows);
    app.completion_hover = null;
    app.lsp.resolveSelected(app.gpa);
    if (platform.c.sweep_animations_enabled()) platform.c.sweep_window_request_animation_frame();
}

pub fn pageCompletionSelection(app: *App, rows: usize, down: bool) void {
    const last = app.lsp.items.items.len - 1;
    app.lsp.selected = if (down) @min(app.lsp.selected + rows, last) else app.lsp.selected -| rows;
    app.completion_first = if (app.lsp.selected < app.completion_first)
        app.lsp.selected
    else
        @max(app.completion_first, app.lsp.selected + 1 -| rows);
    app.completion_hover = null;
    app.lsp.resolveSelected(app.gpa);
    if (platform.c.sweep_animations_enabled()) platform.c.sweep_window_request_animation_frame();
}
