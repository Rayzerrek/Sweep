const std = @import("std");
const platform = @import("../windows/platform.zig");
const doc_mod = @import("../editor/document.zig");
const syntax = @import("../editor/syntax.zig");
const fuzzy = @import("../workspace/fuzzy.zig");
const theme = @import("../workspace/theme.zig");
const settings_mod = @import("../workspace/settings.zig");
const commands = @import("../workspace/commands.zig");
const file_tree = @import("../workspace/file_tree.zig");
const pane_tree = @import("../workspace/pane_tree.zig");
const ghostty_api = @import("../terminal/ghostty_api.zig");
const term_sess = @import("../terminal/terminal_session.zig");

const Document = doc_mod.Document;
const Selection = doc_mod.Selection;
const Settings = settings_mod.Settings;
const UiDensity = settings_mod.UiDensity;
const CommandId = commands.CommandId;
const FileTree = file_tree.FileTree;
const PaneTree = pane_tree.PaneTree;
const PaneSlot = pane_tree.PaneSlot;
const Rect = pane_tree.Rect;
const TerminalSession = term_sess.TerminalSession;

const SidebarInlineKind = enum {
    none,
    new_file,
    new_folder,
    rename,
};

const ActiveDialog = enum {
    none,
    command_palette,
    quick_open,
    goto_line,
    find_replace,
    theme_studio,
    settings,
    confirm_close,
    sidebar_new_file,
    sidebar_new_folder,
    sidebar_rename,
    sidebar_confirm_delete,
};

pub const App = struct {
    gpa: std.mem.Allocator,
    docs: std.ArrayList(*Document),
    terminals: std.ArrayList(*TerminalSession),
    panes: PaneTree,
    tree: FileTree,
    settings: Settings,
    ghostty: ?ghostty_api.Api,

    client_w: f32 = 1280,
    client_h: f32 = 800,
    dpi: f32 = 96,
    ed_cell_w: f32 = 8,
    ed_cell_h: f32 = 19,
    term_cell_w: f32 = 8,
    term_cell_h: f32 = 18,

    next_doc_id: u32 = 1,
    next_term_id: u32 = 1,
    next_pty_token: u32 = 1,

    sidebar_scroll: f32 = 0,
    hovered_tab: ?usize = null,
    hovered_sidebar_row: ?usize = null,
    selected_sidebar_node: ?usize = null,
    sidebar_focused: bool = false,
    hovered_sidebar_action: ?u8 = null, // 0=hdr_new_file, 1=hdr_new_folder, 2=hdr_collapse, 3=row_new_file, 4=row_rename, 5=row_delete
    hovered_titlebar_btn: ?u8 = null, // 0=sidebar, 1=new_tab, 2=palette, 3=terminal
    pressed_titlebar_btn: ?u8 = null,

    sidebar_anim_width: f32 = 0,
    sidebar_anim_from: f32 = 0,
    sidebar_anim_to: f32 = 0,
    sidebar_anim_start_ms: i64 = 0,
    sidebar_anim_active: bool = false,

    sidebar_hover_alpha: f32 = 0,
    sidebar_hover_last_ms: i64 = 0,
    tab_hover_alpha: f32 = 0,
    tab_hover_last_ms: i64 = 0,
    last_toggled_dir_idx: ?usize = null,
    dir_expand_start_ms: i64 = 0,

    dragging_divider_id: ?u32 = null,
    dragging_sidebar_edge: bool = false,
    selecting_editor: bool = false,
    pending_close_doc_id: ?u32 = null,
    pending_quit_after_close: bool = false,

    cursor_visible: bool = true,
    active_dialog: ActiveDialog = .none,
    theme_before_studio: usize = 0,

    // Scratch buffers reused across frames (zero per-frame heap churn for normal lines).
    line_buf: std.ArrayList(u8) = .empty,
    tokens_buf: std.ArrayList(syntax.Token) = .empty,
    dialog_items: std.ArrayList(platform.DialogItem) = .empty,
    dialog_strings: std.ArrayList([]u8) = .empty,
    search_query: std.ArrayList(u8) = .empty,
    replace_query: std.ArrayList(u8) = .empty,
    sidebar_target_path: std.ArrayList(u8) = .empty,
    sidebar_target_is_dir: bool = false,

    sidebar_inline_kind: SidebarInlineKind = .none,
    sidebar_inline_parent_node: ?usize = null,
    sidebar_inline_target_node: ?usize = null,
    sidebar_inline_depth: u16 = 0,
    sidebar_inline_insert_vis_idx: usize = 0,
    sidebar_inline_buf: std.ArrayList(u8) = .empty,
    sidebar_inline_cursor: usize = 0,
    sidebar_inline_anchor: usize = 0,

    pub fn init(gpa: std.mem.Allocator) !*App {
        const self = try gpa.create(App);
        errdefer gpa.destroy(self);

        var panes = try PaneTree.initEditor(gpa, null);
        errdefer panes.deinit(gpa);

        self.* = .{
            .gpa = gpa,
            .docs = .empty,
            .terminals = .empty,
            .panes = panes,
            .tree = FileTree.init(),
            .settings = .{},
            .ghostty = ghostty_api.Api.load() catch null,
        };
        self.sidebar_anim_width = if (self.settings.show_sidebar) self.settings.sidebar_width else 0;
        return self;
    }

    pub fn deinit(self: *App) void {
        self.clearDialogBuffers();
        self.dialog_items.deinit(self.gpa);
        self.dialog_strings.deinit(self.gpa);
        self.line_buf.deinit(self.gpa);
        self.tokens_buf.deinit(self.gpa);
        self.search_query.deinit(self.gpa);
        self.replace_query.deinit(self.gpa);
        self.sidebar_target_path.deinit(self.gpa);
        self.sidebar_inline_buf.deinit(self.gpa);

        for (self.terminals.items) |t| {
            t.deinit(self.gpa);
            self.gpa.destroy(t);
        }
        self.terminals.deinit(self.gpa);
        platform.c.sweep_pty_drain_closed();

        for (self.docs.items) |d| {
            d.deinit(self.gpa);
            self.gpa.destroy(d);
        }
        self.docs.deinit(self.gpa);

        self.panes.deinit(self.gpa);
        self.tree.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    pub fn run(self: *App, smoke_test: bool) !i32 {
        try self.processStartupArgs();
        if (self.docs.items.len == 0) {
            _ = try self.newScratchDoc();
        }
        if (smoke_test) {
            // Exercise libghostty-vt symbol loading and VT parsing deterministically in CI.
            if (self.ghostty) |api| {
                var term_handle: ghostty_api.c.GhosttyTerminal = null;
                if (api.terminal_new(null, &term_handle, 80, 24) == ghostty_api.c.GHOSTTY_SUCCESS and term_handle != null) {
                    const sample = "sweep smoke ok\r\n";
                    api.terminal_vt_write(term_handle.?, sample.ptr, sample.len);
                    api.terminal_free(term_handle.?);
                }
            }
        }

        const callbacks = platform.WindowCallbacks{
            .context = self,
            .resize = onResize,
            .paint = onPaint,
            .key = onKey,
            .text = onText,
            .paste = onPaste,
            .scroll = onScroll,
            .mouse_button = onMouseButton,
            .mouse_move = onMouseMove,
            .drop_file = onDropFile,
            .pty_output = onPtyOutput,
            .pty_exited = onPtyExited,
            .tick = onTick,
            .cursor_wake = onCursorWake,
            .close_requested = onCloseRequested,
            .dialog_event = onDialogEvent,
        };

        self.syncPlatformThemeAndMetrics();
        const code = platform.c.sweep_window_run(callbacks, smoke_test);
        return code;
    }

    fn processStartupArgs(self: *App) !void {
        const argc = platform.c.sweep_get_args_count();
        var arg_buf: [4096]u8 = undefined;
        var i: usize = 1;
        while (i < argc) : (i += 1) {
            var len: usize = 0;
            if (!platform.c.sweep_get_arg(i, &arg_buf, arg_buf.len, &len)) continue;
            const arg = arg_buf[0..len];
            if (std.mem.eql(u8, arg, "--smoke-test")) continue;
            if (platform.c.sweep_path_is_dir(arg.ptr, arg.len)) {
                try self.openFolder(arg);
            } else if (platform.c.sweep_path_exists(arg.ptr, arg.len)) {
                try self.openFile(arg);
            }
        }
        if (self.tree.root_path == null) {
            self.settings.show_sidebar = false;
            self.sidebar_anim_width = 0;
        }
    }

    fn newScratchDoc(self: *App) !*Document {
        const id = self.next_doc_id;
        self.next_doc_id += 1;
        var name_buf: [32]u8 = undefined;
        const name = if (id == 1) "untitled" else try std.fmt.bufPrint(&name_buf, "untitled-{d}", .{id});
        const doc = try self.gpa.create(Document);
        errdefer self.gpa.destroy(doc);
        doc.* = try Document.initEmpty(self.gpa, id, name);
        doc.tab_size = self.settings.tab_size;
        doc.insert_spaces = self.settings.insert_spaces;
        try self.docs.append(self.gpa, doc);
        self.assignDocToFocusedEditorPane(doc.id);
        self.updateWindowTitle();
        return doc;
    }

    fn openFile(self: *App, path: []const u8) !void {
        // Focus existing tab if already open.
        for (self.docs.items) |d| {
            if (d.path) |p| {
                if (std.ascii.eqlIgnoreCase(p, path)) {
                    self.assignDocToFocusedEditorPane(d.id);
                    self.updateWindowTitle();
                    platform.c.sweep_window_invalidate();
                    return;
                }
            }
        }

        const bytes = platform.readFileAlloc(self.gpa, path) catch |err| {
            self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Open Failed", @errorName(err));
            return;
        };
        defer self.gpa.free(bytes);

        const id = self.next_doc_id;
        self.next_doc_id += 1;
        const doc = try self.gpa.create(Document);
        errdefer self.gpa.destroy(doc);
        doc.* = try Document.initFromFileBytes(self.gpa, id, path, bytes);
        doc.tab_size = self.settings.tab_size;
        doc.insert_spaces = self.settings.insert_spaces;

        // Replace untouched initial empty scratch doc.
        if (self.docs.items.len == 1 and self.docs.items[0].path == null and !self.docs.items[0].isDirty() and self.docs.items[0].table.totalBytes() == 0) {
            const old = self.docs.items[0];
            old.deinit(self.gpa);
            self.gpa.destroy(old);
            self.docs.items[0] = doc;
        } else {
            try self.docs.append(self.gpa, doc);
        }

        self.assignDocToFocusedEditorPane(doc.id);
        self.updateWindowTitle();
        self.resetCursorBlink();
        platform.c.sweep_window_invalidate();
    }

    fn openFolder(self: *App, dir_path: []const u8) !void {
        try self.tree.setRoot(self.gpa, dir_path);
        try self.walkDirectory(dir_path, "", 0, null, 0);
        try self.tree.rebuildVisible(self.gpa);
        self.selected_sidebar_node = null;
        self.sidebar_scroll = 0;
        self.startSidebarToggle(true);
        platform.c.sweep_window_invalidate();
    }

    fn refreshFileTree(self: *App, extra_expand_rel: ?[]const u8) !void {
        const root = self.tree.root_path orelse return;
        const root_copy = try self.gpa.dupe(u8, root);
        defer self.gpa.free(root_copy);

        var expanded_map = std.StringHashMap(void).init(self.gpa);
        defer {
            var it = expanded_map.keyIterator();
            while (it.next()) |k| self.gpa.free(k.*);
            expanded_map.deinit();
        }
        for (self.tree.nodes.items) |n| {
            if (n.is_dir and n.expanded) {
                const key = try self.gpa.dupe(u8, n.rel_path);
                expanded_map.put(key, {}) catch self.gpa.free(key);
            }
        }
        if (extra_expand_rel) |rel| {
            const key = try self.gpa.dupe(u8, rel);
            expanded_map.put(key, {}) catch self.gpa.free(key);
        }

        try self.tree.setRoot(self.gpa, root_copy);
        try self.walkDirectory(root_copy, "", 0, null, 0);
        for (self.tree.nodes.items) |*n| {
            if (n.is_dir) {
                n.expanded = expanded_map.contains(n.rel_path);
            }
        }
        try self.tree.rebuildVisible(self.gpa);
        self.selected_sidebar_node = null;
        platform.c.sweep_window_invalidate();
    }

    fn walkDirectory(self: *App, abs_dir: []const u8, rel_prefix: []const u8, depth: u16, parent: ?usize, total_added_in: usize) !void {
        if (depth > 8 or self.tree.nodes.items.len > 4000) return;
        _ = total_added_in;

        var entries_ptr: ?[*]platform.DirEntry = null;
        var count: usize = 0;
        if (!platform.c.sweep_list_dir(abs_dir.ptr, abs_dir.len, @ptrCast(&entries_ptr), &count)) return;
        defer platform.c.sweep_free_dir_entries(entries_ptr, count);
        if (count == 0 or entries_ptr == null) return;

        const slice = entries_ptr.?[0..count];
        var dirs: std.ArrayList([]const u8) = .empty;
        defer dirs.deinit(self.gpa);
        var files: std.ArrayList([]const u8) = .empty;
        defer files.deinit(self.gpa);

        for (slice) |e| {
            if (e.name == null or e.name_len == 0) continue;
            const name = e.name[0..e.name_len];
            if (e.is_dir) {
                if (!FileTree.shouldSkipDir(name)) try dirs.append(self.gpa, name);
            } else {
                try files.append(self.gpa, name);
            }
        }

        const Less = struct {
            fn cmp(_: void, a: []const u8, b: []const u8) bool {
                return std.ascii.orderIgnoreCase(a, b) == .lt;
            }
        };
        std.mem.sort([]const u8, dirs.items, {}, Less.cmp);
        std.mem.sort([]const u8, files.items, {}, Less.cmp);

        for (dirs.items) |name| {
            if (self.tree.nodes.items.len > 4000) return;
            const full = try std.fs.path.join(self.gpa, &.{ abs_dir, name });
            defer self.gpa.free(full);
            const rel = if (rel_prefix.len == 0)
                try self.gpa.dupe(u8, name)
            else
                try std.fs.path.join(self.gpa, &.{ rel_prefix, name });
            defer self.gpa.free(rel);
            const idx = try self.tree.addNode(self.gpa, name, full, rel, true, depth, parent);
            if (depth < 3) {
                try self.walkDirectory(full, rel, depth + 1, idx, self.tree.nodes.items.len);
            }
        }

        for (files.items) |name| {
            if (self.tree.nodes.items.len > 4000) return;
            const full = try std.fs.path.join(self.gpa, &.{ abs_dir, name });
            defer self.gpa.free(full);
            const rel = if (rel_prefix.len == 0)
                try self.gpa.dupe(u8, name)
            else
                try std.fs.path.join(self.gpa, &.{ rel_prefix, name });
            defer self.gpa.free(rel);
            _ = try self.tree.addNode(self.gpa, name, full, rel, false, depth, parent);
        }
    }

    fn findDoc(self: *const App, doc_id: u32) ?*Document {
        for (self.docs.items) |d| {
            if (d.id == doc_id) return d;
        }
        return null;
    }

    fn findTerminal(self: *const App, term_id: u32) ?*TerminalSession {
        for (self.terminals.items) |t| {
            if (t.id == term_id) return t;
        }
        return null;
    }

    fn activeEditorDoc(self: *const App) ?*Document {
        if (self.panes.focusedLeaf()) |leaf| {
            if (leaf.kind == .editor) {
                if (leaf.active_doc_id) |id| {
                    if (self.findDoc(id)) |d| return d;
                }
            }
        }
        if (self.docs.items.len > 0) return self.docs.items[0];
        return null;
    }

    fn assignDocToFocusedEditorPane(self: *App, doc_id: u32) void {
        if (self.panes.focusedLeaf()) |leaf| {
            if (leaf.kind == .editor) {
                leaf.active_doc_id = doc_id;
                return;
            }
        }
        var leaves: std.ArrayList(*PaneSlot) = .empty;
        defer leaves.deinit(self.gpa);
        self.panes.collectLeaves(self.gpa, &leaves) catch return;
        for (leaves.items) |leaf| {
            if (leaf.kind == .editor) {
                leaf.active_doc_id = doc_id;
                self.panes.focused_pane_id = leaf.id;
                return;
            }
        }
    }

    fn saveDocument(self: *App, doc: *Document, force_dialog: bool) !bool {
        var path_buf: [4096]u8 = undefined;
        var target_path: []const u8 = doc.path orelse "";

        if (force_dialog or target_path.len == 0) {
            var out_len: usize = 0;
            const ok = platform.c.sweep_save_file_dialog(
                doc.display_name.ptr,
                doc.display_name.len,
                &path_buf,
                path_buf.len,
                &out_len,
            );
            if (!ok or out_len == 0) return false;
            target_path = path_buf[0..out_len];
            try doc.setFilePath(self.gpa, target_path);
        }

        const bytes = try doc.exportBytes(self.gpa);
        defer self.gpa.free(bytes);
        platform.writeFile(target_path, bytes) catch |err| {
            self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Save Failed", @errorName(err));
            return false;
        };
        doc.markSaved();
        self.updateWindowTitle();
        self.showToast(platform.c.SWEEP_NOTICE_SUCCESS, "Saved", doc.display_name);
        platform.c.sweep_window_invalidate();
        return true;
    }

    fn closeDocById(self: *App, doc_id: u32, force: bool) !void {
        const doc = self.findDoc(doc_id) orelse return;
        if (!force and doc.isDirty()) {
            self.pending_close_doc_id = doc_id;
            self.openConfirmCloseDialog(doc.display_name);
            return;
        }
        for (self.docs.items, 0..) |d, idx| {
            if (d.id == doc_id) {
                _ = self.docs.orderedRemove(idx);
                d.deinit(self.gpa);
                self.gpa.destroy(d);
                break;
            }
        }
        if (self.docs.items.len == 0) {
            _ = try self.newScratchDoc();
        } else {
            var leaves: std.ArrayList(*PaneSlot) = .empty;
            defer leaves.deinit(self.gpa);
            try self.panes.collectLeaves(self.gpa, &leaves);
            for (leaves.items) |leaf| {
                if (leaf.kind == .editor and leaf.active_doc_id == doc_id) {
                    leaf.active_doc_id = self.docs.items[0].id;
                }
            }
        }
        self.updateWindowTitle();
        platform.c.sweep_window_invalidate();
    }

    fn toggleTerminal(self: *App) !void {
        // If focused pane is terminal, or any terminal pane exists, toggle focus or close/open.
        var leaves: std.ArrayList(*PaneSlot) = .empty;
        defer leaves.deinit(self.gpa);
        try self.panes.collectLeaves(self.gpa, &leaves);

        for (leaves.items) |leaf| {
            if (leaf.kind == .terminal) {
                if (self.panes.focused_pane_id == leaf.id) {
                    // Close terminal pane if user toggles it while focused.
                    if (leaf.terminal_id) |tid| self.destroyTerminalById(tid);
                    _ = self.panes.closePane(self.gpa, leaf.id);
                    self.layoutWorkspace();
                    platform.c.sweep_window_invalidate();
                    return;
                } else {
                    self.panes.focused_pane_id = leaf.id;
                    platform.c.sweep_window_invalidate();
                    return;
                }
            }
        }

        try self.openNewTerminalSplit(.vertical);
    }

    fn openNewTerminalSplit(self: *App, axis: pane_tree.SplitAxis) !void {
        const api_ptr = &(self.ghostty orelse {
            self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Terminal Unavailable", "ghostty-vt.dll could not be loaded");
            return;
        });

        var shell_buf: [512]u8 = undefined;
        var shell_len: usize = 0;
        _ = platform.c.sweep_default_shell(&shell_buf, shell_buf.len, &shell_len);
        const shell = shell_buf[0..shell_len];

        var cwd_buf: [4096]u8 = undefined;
        var cwd_len: usize = 0;
        const cwd: ?[]const u8 = if (self.tree.root_path) |r|
            r
        else if (platform.c.sweep_current_dir(&cwd_buf, cwd_buf.len, &cwd_len))
            cwd_buf[0..cwd_len]
        else
            null;

        const tid = self.next_term_id;
        self.next_term_id += 1;
        const tok = self.next_pty_token;
        self.next_pty_token += 1;

        const sess = try self.gpa.create(TerminalSession);
        errdefer self.gpa.destroy(sess);
        sess.* = try TerminalSession.init(self.gpa, tid, tok, api_ptr, 80, 16, shell, cwd, self.settings.activeTheme());
        errdefer sess.deinit(self.gpa);

        try self.terminals.append(self.gpa, sess);
        const ratio: f32 = if (axis == .vertical) 0.68 else 0.5;
        _ = try self.panes.splitPane(self.gpa, self.panes.focused_pane_id, axis, ratio, .terminal, null, tid);
        self.layoutWorkspace();
        platform.c.sweep_window_invalidate();
    }

    fn destroyTerminalById(self: *App, tid: u32) void {
        for (self.terminals.items, 0..) |t, idx| {
            if (t.id == tid) {
                _ = self.terminals.orderedRemove(idx);
                t.deinit(self.gpa);
                self.gpa.destroy(t);
                return;
            }
        }
    }

    fn closeFocusedPane(self: *App) void {
        const leaf = self.panes.focusedLeaf() orelse return;
        const pid = leaf.id;
        const tid = leaf.terminal_id;
        if (self.panes.closePane(self.gpa, pid)) {
            if (tid) |id| self.destroyTerminalById(id);
            self.layoutWorkspace();
            platform.c.sweep_window_invalidate();
        }
    }

    fn syncPlatformThemeAndMetrics(self: *const App) void {
        const t = self.settings.activeTheme();
        const cp = t.chromePalette();
        platform.c.sweep_window_set_chrome_palette(.{
            .window_bg = cp.window_bg,
            .titlebar_bg = cp.titlebar_bg,
            .sidebar_bg = cp.sidebar_bg,
            .border = cp.border,
            .pane_bg = cp.pane_bg,
            .pane_header_bg = cp.pane_header_bg,
            .active_tab_bg = cp.active_tab_bg,
            .active_tab_border = cp.active_tab_border,
            .inactive_tab_hover_bg = cp.inactive_tab_hover_bg,
            .statusbar_bg = cp.statusbar_bg,
            .text_primary = cp.text_primary,
            .text_muted = cp.text_muted,
            .accent = cp.accent,
            .is_dark = cp.is_dark,
        });

        const m = self.settings.metrics();
        platform.c.sweep_window_set_metrics(.{
            .titlebar_height = m.titlebar_height,
            .sidebar_width = m.sidebar_width,
            .statusbar_height = m.statusbar_height,
            .pane_header_height = m.pane_header_height,
            .pane_gap = m.pane_gap,
            .workspace_padding = m.workspace_padding,
            .tab_height = m.tab_height,
            .tab_max_width = m.tab_max_width,
        });
        platform.c.sweep_window_set_caption_layout(138.0, m.titlebar_height);

        for (self.terminals.items) |term| {
            term.applyTheme(t);
        }
    }

    fn applyFontSettings(self: *App) void {
        const fam = self.settings.fontFamilySlice();
        var ew: f32 = self.ed_cell_w;
        var eh: f32 = self.ed_cell_h;
        var tw: f32 = self.term_cell_w;
        var th: f32 = self.term_cell_h;
        platform.c.sweep_window_set_fonts(
            fam.ptr,
            fam.len,
            @floatFromInt(self.settings.editor_font_size),
            @floatFromInt(self.settings.terminal_font_size),
            &ew,
            &eh,
            &tw,
            &th,
        );
        self.ed_cell_w = ew;
        self.ed_cell_h = eh;
        self.term_cell_w = tw;
        self.term_cell_h = th;
        self.layoutWorkspace();
        platform.c.sweep_window_invalidate();
    }

    fn easeOutCubic(t: f32) f32 {
        const c = std.math.clamp(t, 0.0, 1.0);
        const inv = 1.0 - c;
        return 1.0 - inv * inv * inv;
    }

    fn effectiveSidebarWidth(self: *const App) f32 {
        if (self.sidebar_anim_active) return self.sidebar_anim_width;
        return if (self.settings.show_sidebar) self.settings.sidebar_width else 0.0;
    }

    fn startSidebarToggle(self: *App, show: bool) void {
        self.settings.show_sidebar = show;
        const target: f32 = if (show) self.settings.sidebar_width else 0.0;
        if (platform.c.sweep_animations_enabled() and !std.math.approxEqAbs(f32, self.effectiveSidebarWidth(), target, 0.5)) {
            self.sidebar_anim_from = self.effectiveSidebarWidth();
            self.sidebar_anim_to = target;
            self.sidebar_anim_width = self.sidebar_anim_from;
            self.sidebar_anim_start_ms = platform.tickMs();
            self.sidebar_anim_active = true;
            platform.c.sweep_window_request_animation_frame();
        } else {
            self.sidebar_anim_width = target;
            self.sidebar_anim_active = false;
        }
        self.syncPlatformThemeAndMetrics();
        self.layoutWorkspaceImpl(!self.sidebar_anim_active);
    }

    fn workspaceRect(self: *const App) Rect {
        const m = self.settings.metrics();
        const sb_w = self.effectiveSidebarWidth();
        const x = sb_w + m.workspace_padding;
        const y = m.titlebar_height + m.workspace_padding;
        const w = @max(self.client_w - sb_w - m.workspace_padding * 2.0, 40.0);
        const h = @max(self.client_h - m.titlebar_height - m.statusbar_height - m.workspace_padding * 2.0, 40.0);
        return .{ .x = x, .y = y, .width = w, .height = h };
    }

    fn sidebarRect(self: *const App) Rect {
        const m = self.settings.metrics();
        return .{
            .x = 0,
            .y = m.titlebar_height,
            .width = self.effectiveSidebarWidth(),
            .height = @max(self.client_h - m.titlebar_height - m.statusbar_height, 0),
        };
    }

    fn layoutWorkspace(self: *App) void {
        self.layoutWorkspaceImpl(true);
    }

    fn layoutWorkspaceImpl(self: *App, resize_pty: bool) void {
        const m = self.settings.metrics();
        self.panes.layout(self.workspaceRect(), m.pane_gap);
        if (!resize_pty) return;

        var leaves: std.ArrayList(*PaneSlot) = .empty;
        defer leaves.deinit(self.gpa);
        self.panes.collectLeaves(self.gpa, &leaves) catch return;
        for (leaves.items) |leaf| {
            if (leaf.kind == .terminal) {
                if (leaf.terminal_id) |tid| {
                    if (self.findTerminal(tid)) |term| {
                        const header_h = m.pane_header_height;
                        const pad_x: f32 = 10.0;
                        const pad_y: f32 = 6.0;
                        const usable_w = @max(leaf.bounds.width - pad_x * 2.0, self.term_cell_w * 2.0);
                        const usable_h = @max(leaf.bounds.height - header_h - pad_y * 2.0, self.term_cell_h);
                        const cols: u16 = @intFromFloat(@max(2.0, @floor(usable_w / self.term_cell_w)));
                        const rows: u16 = @intFromFloat(@max(1.0, @floor(usable_h / self.term_cell_h)));
                        term.resize(cols, rows, @intFromFloat(self.term_cell_w), @intFromFloat(self.term_cell_h));
                    }
                }
            }
        }
    }

    fn updateWindowTitle(self: *const App) void {
        var buf: [512]u8 = undefined;
        if (self.activeEditorDoc()) |doc| {
            const dirty_mark = if (doc.isDirty()) " \u{25CF}" else "";
            const title = std.fmt.bufPrint(&buf, "{s}{s} - Sweep", .{ doc.display_name, dirty_mark }) catch "Sweep";
            platform.c.sweep_window_set_title(title.ptr, title.len);
        } else {
            const title = "Sweep";
            platform.c.sweep_window_set_title(title.ptr, title.len);
        }
    }

    fn showToast(self: *const App, kind: u32, title: []const u8, msg: []const u8) void {
        _ = self;
        platform.c.sweep_window_toast(kind, title.ptr, title.len, msg.ptr, msg.len);
    }

    fn resetCursorBlink(self: *App) void {
        self.cursor_visible = true;
        if (self.settings.cursor_blink) {
            platform.c.sweep_window_schedule_cursor_wake(530);
        } else {
            platform.c.sweep_window_schedule_cursor_wake(0);
        }
    }

    fn ensureCaretVisible(self: *App, doc: *Document, pane: *const PaneSlot) void {
        const m = self.settings.metrics();
        const show_header = self.multiplePanesVisible();
        const header_h: f32 = if (show_header) m.pane_header_height else 0;
        const viewport_h = @max(pane.bounds.height - header_h - 8.0, self.ed_cell_h);
        const prim = doc.cursors.primarySelection();
        const lc = doc.table.offsetToLineCol(prim.head);
        const caret_y = @as(f32, @floatFromInt(lc.line)) * self.ed_cell_h;
        if (caret_y < doc.target_scroll_y) {
            doc.target_scroll_y = caret_y;
            doc.scroll_y = caret_y;
        } else if (caret_y + self.ed_cell_h > doc.target_scroll_y + viewport_h) {
            doc.target_scroll_y = caret_y + self.ed_cell_h - viewport_h;
            doc.scroll_y = doc.target_scroll_y;
        }
    }

    fn multiplePanesVisible(self: *const App) bool {
        if (self.panes.zoomed_pane_id != null) return false;
        if (self.panes.root) |r| return r.kind == .branch;
        return false;
    }

    // ---- Modal helpers ----
    fn clearDialogBuffers(self: *App) void {
        self.dialog_items.clearRetainingCapacity();
        for (self.dialog_strings.items) |s| self.gpa.free(s);
        self.dialog_strings.clearRetainingCapacity();
    }

    fn makeUserSettingsStruct(self: *const App) platform.UserSettings {
        var us = std.mem.zeroes(platform.UserSettings);
        us.theme_index = @intCast(self.settings.theme_index);
        us.ui_density = @backingInt(self.settings.ui_density);
        us.editor_font_size = self.settings.editor_font_size;
        us.terminal_font_size = self.settings.terminal_font_size;
        us.tab_size = self.settings.tab_size;
        us.insert_spaces = self.settings.insert_spaces;
        us.show_line_numbers = self.settings.show_line_numbers;
        us.highlight_active_line = self.settings.highlight_active_line;
        us.cursor_blink = self.settings.cursor_blink;
        us.show_sidebar = self.settings.show_sidebar;
        us.show_minimap = self.settings.show_minimap;
        @memcpy(&us.font_family, &self.settings.font_family);
        return us;
    }

    fn currentChromeStruct(self: *const App) platform.ChromePalette {
        const cp = self.settings.activeTheme().chromePalette();
        return .{
            .window_bg = cp.window_bg,
            .titlebar_bg = cp.titlebar_bg,
            .sidebar_bg = cp.sidebar_bg,
            .border = cp.border,
            .pane_bg = cp.pane_bg,
            .pane_header_bg = cp.pane_header_bg,
            .active_tab_bg = cp.active_tab_bg,
            .active_tab_border = cp.active_tab_border,
            .inactive_tab_hover_bg = cp.inactive_tab_hover_bg,
            .statusbar_bg = cp.statusbar_bg,
            .text_primary = cp.text_primary,
            .text_muted = cp.text_muted,
            .accent = cp.accent,
            .is_dark = cp.is_dark,
        };
    }

    fn filterCommandPaletteItems(self: *App, query: []const u8) !void {
        self.clearDialogBuffers();
        const Scored = struct { idx: usize, score: i32 };
        var matches: std.ArrayList(Scored) = .empty;
        defer matches.deinit(self.gpa);

        for (commands.catalog, 0..) |cmd, idx| {
            if (fuzzy.matchScore(query, cmd.label)) |score| {
                try matches.append(self.gpa, .{ .idx = idx, .score = score });
            }
        }
        const Cmp = struct {
            fn less(_: void, a: Scored, b: Scored) bool {
                return a.score > b.score;
            }
        };
        std.mem.sort(Scored, matches.items, {}, Cmp.less);

        for (matches.items) |m| {
            const cmd = commands.catalog[m.idx];
            try self.dialog_items.append(self.gpa, .{
                .value = @backingInt(cmd.id),
                .label = platform.text(cmd.label),
                .detail = platform.text(cmd.shortcut),
                .background = 0,
                .foreground = 0,
                .accent = 0,
                .swatches = .{ 0, 0, 0, 0, 0 },
                .is_dark = true,
            });
        }
    }

    fn filterQuickOpenItems(self: *App, raw_query: []const u8) !void {
        self.clearDialogBuffers();
        const parsed = fuzzy.splitPathAndLine(raw_query);

        const Scored = struct { node_idx: usize, score: i32 };
        var matches: std.ArrayList(Scored) = .empty;
        defer matches.deinit(self.gpa);

        for (self.tree.flat_files.items) |nidx| {
            const node = self.tree.nodes.items[nidx];
            if (fuzzy.matchScore(parsed.query, node.rel_path)) |sc| {
                try matches.append(self.gpa, .{ .node_idx = nidx, .score = sc });
            }
        }

        const Cmp = struct {
            fn less(_: void, a: Scored, b: Scored) bool {
                return a.score > b.score;
            }
        };
        std.mem.sort(Scored, matches.items, {}, Cmp.less);

        const limit = @min(matches.items.len, 128);
        for (matches.items[0..limit]) |m| {
            const node = self.tree.nodes.items[m.node_idx];
            try self.dialog_items.append(self.gpa, .{
                .value = @intCast(m.node_idx),
                .label = platform.text(node.name),
                .detail = platform.text(node.rel_path),
                .background = 0,
                .foreground = 0,
                .accent = 0,
                .swatches = .{ 0, 0, 0, 0, 0 },
                .is_dark = true,
            });
        }
    }

    fn openCommandPalette(self: *App) void {
        self.filterCommandPaletteItems("") catch return;
        self.active_dialog = .command_palette;
        _ = platform.c.sweep_dialog_open(.{
            .kind = platform.c.SWEEP_DIALOG_COMMAND_PALETTE,
            .selected = 0,
            .title = platform.text("Command Palette"),
            .description = platform.text(""),
            .initial_query = platform.text(""),
            .replace_text = platform.text(""),
            .items = self.dialog_items.items.ptr,
            .item_count = self.dialog_items.items.len,
            .settings = self.makeUserSettingsStruct(),
            .palette = self.currentChromeStruct(),
            .find_replace_mode = false,
            .find_case_sensitive = false,
            .find_whole_word = false,
            .match_current = 0,
            .match_total = 0,
        });
    }

    fn openQuickOpen(self: *App) void {
        self.filterQuickOpenItems("") catch return;
        self.active_dialog = .quick_open;
        _ = platform.c.sweep_dialog_open(.{
            .kind = platform.c.SWEEP_DIALOG_QUICK_OPEN,
            .selected = 0,
            .title = platform.text("Quick Open"),
            .description = platform.text(""),
            .initial_query = platform.text(""),
            .replace_text = platform.text(""),
            .items = if (self.dialog_items.items.len > 0) self.dialog_items.items.ptr else null,
            .item_count = self.dialog_items.items.len,
            .settings = self.makeUserSettingsStruct(),
            .palette = self.currentChromeStruct(),
            .find_replace_mode = false,
            .find_case_sensitive = false,
            .find_whole_word = false,
            .match_current = 0,
            .match_total = 0,
        });
    }

    fn openGoToLine(self: *App) void {
        self.active_dialog = .goto_line;
        _ = platform.c.sweep_dialog_open(.{
            .kind = platform.c.SWEEP_DIALOG_QUICK_INPUT,
            .selected = 0,
            .title = platform.text("Go to Line[:Column]"),
            .description = platform.text("Enter line number (e.g. 42 or 42:10)"),
            .initial_query = platform.text(""),
            .replace_text = platform.text(""),
            .items = null,
            .item_count = 0,
            .settings = self.makeUserSettingsStruct(),
            .palette = self.currentChromeStruct(),
            .find_replace_mode = false,
            .find_case_sensitive = false,
            .find_whole_word = false,
            .match_current = 0,
            .match_total = 0,
        });
    }

    fn openFindReplace(self: *App, replace_mode: bool) void {
        const doc = self.activeEditorDoc() orelse return;
        const prim = doc.cursors.primarySelection();
        if (!prim.isEmpty() and prim.end() - prim.start() < 256) {
            const sel_bytes = doc.table.copyRangeAlloc(self.gpa, prim.start(), prim.end()) catch null;
            if (sel_bytes) |sb| {
                defer self.gpa.free(sb);
                if (std.mem.indexOfScalar(u8, sb, '\n') == null) {
                    self.search_query.clearRetainingCapacity();
                    self.search_query.appendSlice(self.gpa, sb) catch {};
                    doc.search.setQuery(self.gpa, sb) catch {};
                    doc.search.findAll(self.gpa, &doc.table, prim.start()) catch {};
                }
            }
        }
        self.active_dialog = .find_replace;
        const cur: u32 = if (doc.search.active_match) |idx| @intCast(idx + 1) else 0;
        const tot: u32 = @intCast(doc.search.matches.items.len);
        _ = platform.c.sweep_dialog_open(.{
            .kind = platform.c.SWEEP_DIALOG_FIND_REPLACE,
            .selected = 0,
            .title = platform.text("Find"),
            .description = platform.text(""),
            .initial_query = platform.text(self.search_query.items),
            .replace_text = platform.text(self.replace_query.items),
            .items = null,
            .item_count = 0,
            .settings = self.makeUserSettingsStruct(),
            .palette = self.currentChromeStruct(),
            .find_replace_mode = replace_mode,
            .find_case_sensitive = doc.search.options.case_sensitive,
            .find_whole_word = doc.search.options.whole_word,
            .match_current = cur,
            .match_total = tot,
        });
        platform.c.sweep_window_invalidate();
    }

    fn populateThemeItems(self: *App) !void {
        self.clearDialogBuffers();
        for (theme.themes, 0..) |t, idx| {
            try self.dialog_items.append(self.gpa, .{
                .value = @intCast(idx),
                .label = platform.text(t.name),
                .detail = platform.text(t.subtitle),
                .background = t.background,
                .foreground = t.foreground,
                .accent = t.accent,
                .swatches = .{ t.ansi[1], t.ansi[2], t.ansi[3], t.ansi[4], t.ansi[5] },
                .is_dark = t.is_dark,
            });
        }
    }

    fn openThemeStudio(self: *App) void {
        self.populateThemeItems() catch return;
        self.theme_before_studio = self.settings.theme_index;
        self.active_dialog = .theme_studio;
        _ = platform.c.sweep_dialog_open(.{
            .kind = platform.c.SWEEP_DIALOG_THEME_STUDIO,
            .selected = @intCast(self.settings.theme_index),
            .title = platform.text("Theme Studio"),
            .description = platform.text(""),
            .initial_query = platform.text(""),
            .replace_text = platform.text(""),
            .items = self.dialog_items.items.ptr,
            .item_count = self.dialog_items.items.len,
            .settings = self.makeUserSettingsStruct(),
            .palette = self.currentChromeStruct(),
            .find_replace_mode = false,
            .find_case_sensitive = false,
            .find_whole_word = false,
            .match_current = 0,
            .match_total = 0,
        });
    }

    fn openSettings(self: *App) void {
        self.populateThemeItems() catch return;
        self.active_dialog = .settings;
        _ = platform.c.sweep_dialog_open(.{
            .kind = platform.c.SWEEP_DIALOG_SETTINGS,
            .selected = @intCast(self.settings.theme_index),
            .title = platform.text("Settings"),
            .description = platform.text(""),
            .initial_query = platform.text(""),
            .replace_text = platform.text(""),
            .items = self.dialog_items.items.ptr,
            .item_count = self.dialog_items.items.len,
            .settings = self.makeUserSettingsStruct(),
            .palette = self.currentChromeStruct(),
            .find_replace_mode = false,
            .find_case_sensitive = false,
            .find_whole_word = false,
            .match_current = 0,
            .match_total = 0,
        });
    }

    fn openQuickInput(self: *App, kind: ActiveDialog, title: []const u8, desc: []const u8, initial: []const u8) void {
        self.active_dialog = kind;
        _ = platform.c.sweep_dialog_open(.{
            .kind = platform.c.SWEEP_DIALOG_QUICK_INPUT,
            .selected = 0,
            .title = platform.text(title),
            .description = platform.text(desc),
            .initial_query = platform.text(initial),
            .replace_text = platform.text(""),
            .items = null,
            .item_count = 0,
            .settings = self.makeUserSettingsStruct(),
            .palette = self.currentChromeStruct(),
            .find_replace_mode = false,
            .find_case_sensitive = false,
            .find_whole_word = false,
            .match_current = 0,
            .match_total = 0,
        });
    }

    fn sidebarBaseDir(self: *const App, target_path_opt: ?[]const u8, is_dir: bool) ?[]const u8 {
        if (target_path_opt) |p| {
            if (is_dir) return p;
            return std.fs.path.dirname(p) orelse self.tree.root_path;
        }
        if (self.selected_sidebar_node) |nidx| {
            if (nidx < self.tree.nodes.items.len) {
                const n = self.tree.nodes.items[nidx];
                if (n.is_dir) return n.full_path;
                return std.fs.path.dirname(n.full_path) orelse self.tree.root_path;
            }
        }
        return self.tree.root_path;
    }

    fn setSidebarTarget(self: *App, path: []const u8, is_dir: bool) void {
        self.sidebar_target_path.clearRetainingCapacity();
        self.sidebar_target_path.appendSlice(self.gpa, path) catch {};
        self.sidebar_target_is_dir = is_dir;
    }

    fn findNodeByPath(self: *const App, path: []const u8) ?usize {
        for (self.tree.nodes.items, 0..) |n, idx| {
            if (std.ascii.eqlIgnoreCase(n.full_path, path)) return idx;
        }
        return null;
    }

    fn beginSidebarInlineNew(self: *App, kind: SidebarInlineKind, target_node_opt: ?usize) void {
        if (self.tree.root_path == null) {
            if (kind == .new_file) _ = self.newScratchDoc() catch {} else self.executeCommand(.open_folder);
            return;
        }
        if (!self.settings.show_sidebar) self.startSidebarToggle(true);

        const seed = target_node_opt orelse self.selected_sidebar_node;
        var parent_node: ?usize = null;
        if (seed) |idx| {
            if (idx < self.tree.nodes.items.len) {
                const n = self.tree.nodes.items[idx];
                parent_node = if (n.is_dir) idx else n.parent;
            }
        }
        if (parent_node) |pid| {
            if (pid < self.tree.nodes.items.len and !self.tree.nodes.items[pid].expanded) {
                self.tree.nodes.items[pid].expanded = true;
                self.tree.rebuildVisible(self.gpa) catch {};
            }
        }

        var insert_vis: usize = 0;
        var depth: u16 = 0;
        if (parent_node) |pid| {
            depth = self.tree.nodes.items[pid].depth + 1;
            for (self.tree.visible_indices.items, 0..) |nidx, vi| {
                if (nidx == pid) {
                    insert_vis = vi + 1;
                    break;
                }
            }
        }

        self.sidebar_inline_kind = kind;
        self.sidebar_inline_parent_node = parent_node;
        self.sidebar_inline_target_node = null;
        self.sidebar_inline_depth = depth;
        self.sidebar_inline_insert_vis_idx = insert_vis;
        self.sidebar_inline_buf.clearRetainingCapacity();
        self.sidebar_inline_cursor = 0;
        self.sidebar_inline_anchor = 0;
        self.sidebar_focused = true;
        self.ensureSidebarVisRowVisible(insert_vis);
        self.resetCursorBlink();
        platform.c.sweep_window_invalidate();
    }

    fn beginSidebarInlineRename(self: *App, node_idx: usize) void {
        if (node_idx >= self.tree.nodes.items.len) return;
        if (!self.settings.show_sidebar) self.startSidebarToggle(true);

        const node = self.tree.nodes.items[node_idx];
        self.sidebar_inline_kind = .rename;
        self.sidebar_inline_parent_node = node.parent;
        self.sidebar_inline_target_node = node_idx;
        self.sidebar_inline_depth = node.depth;
        self.sidebar_inline_buf.clearRetainingCapacity();
        self.sidebar_inline_buf.appendSlice(self.gpa, node.name) catch return;

        // Pre-select the filename stem while keeping extension after caret (like VS Code).
        var end_sel = node.name.len;
        if (!node.is_dir) {
            if (std.mem.lastIndexOfScalar(u8, node.name, '.')) |dot| {
                if (dot > 0) end_sel = dot;
            }
        }
        self.sidebar_inline_anchor = 0;
        self.sidebar_inline_cursor = end_sel;
        self.sidebar_focused = true;

        for (self.tree.visible_indices.items, 0..) |nidx, vi| {
            if (nidx == node_idx) {
                self.ensureSidebarVisRowVisible(vi);
                break;
            }
        }
        self.resetCursorBlink();
        platform.c.sweep_window_invalidate();
    }

    fn ensureSidebarVisRowVisible(self: *App, vis_idx: usize) void {
        const sr = self.sidebarRect();
        const view_h = @max(sr.height - 38.0, 24.0);
        const row_top = @as(f32, @floatFromInt(vis_idx)) * 24.0;
        if (row_top < self.sidebar_scroll) {
            self.sidebar_scroll = row_top;
        } else if (row_top + 24.0 > self.sidebar_scroll + view_h) {
            self.sidebar_scroll = row_top + 24.0 - view_h;
        }
    }

    fn cancelSidebarInline(self: *App) void {
        self.sidebar_inline_kind = .none;
        self.sidebar_inline_parent_node = null;
        self.sidebar_inline_target_node = null;
        platform.c.sweep_window_invalidate();
    }

    fn commitSidebarInline(self: *App) void {
        const kind = self.sidebar_inline_kind;
        if (kind == .none) return;
        const raw_text = std.mem.trim(u8, self.sidebar_inline_buf.items, " \t\r\n");
        const target_node_opt = self.sidebar_inline_target_node;
        const parent_node_opt = self.sidebar_inline_parent_node;
        self.sidebar_inline_kind = .none;

        if (raw_text.len == 0) {
            platform.c.sweep_window_invalidate();
            return;
        }

        if (kind == .rename) {
            if (target_node_opt) |tidx| {
                if (tidx < self.tree.nodes.items.len) {
                    const node = self.tree.nodes.items[tidx];
                    const old_path = node.full_path;
                    const is_dir = node.is_dir;
                    if (!std.mem.eql(u8, raw_text, node.name)) {
                        const parent_dir = std.fs.path.dirname(old_path) orelse "";
                        const new_path_res = if (parent_dir.len > 0)
                            std.fs.path.join(self.gpa, &.{ parent_dir, raw_text })
                        else
                            self.gpa.dupe(u8, raw_text);
                        if (new_path_res) |new_path| {
                            defer self.gpa.free(new_path);
                            if (platform.c.sweep_rename_path(old_path.ptr, old_path.len, new_path.ptr, new_path.len)) {
                                for (self.docs.items) |d| {
                                    if (d.path) |dp| {
                                        if (std.ascii.eqlIgnoreCase(dp, old_path)) {
                                            d.setFilePath(self.gpa, new_path) catch {};
                                        } else if (is_dir and dp.len > old_path.len and (dp[old_path.len] == '\\' or dp[old_path.len] == '/') and std.ascii.eqlIgnoreCase(dp[0..old_path.len], old_path)) {
                                            if (std.fmt.allocPrint(self.gpa, "{s}{s}", .{ new_path, dp[old_path.len..] })) |updated| {
                                                defer self.gpa.free(updated);
                                                d.setFilePath(self.gpa, updated) catch {};
                                            } else |_| {}
                                        }
                                    }
                                }
                                self.updateWindowTitle();
                                self.refreshFileTree(null) catch {};
                                self.selected_sidebar_node = self.findNodeByPath(new_path);
                                self.showToast(platform.c.SWEEP_NOTICE_SUCCESS, "Renamed", baseName(new_path));
                            } else {
                                self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Rename Failed", raw_text);
                            }
                        } else |_| {}
                    }
                }
            }
            platform.c.sweep_window_invalidate();
            return;
        }

        const base_dir = if (parent_node_opt) |pid| blk: {
            if (pid < self.tree.nodes.items.len) break :blk self.tree.nodes.items[pid].full_path;
            break :blk self.tree.root_path orelse return;
        } else self.tree.root_path orelse return;

        const full_path = std.fs.path.join(self.gpa, &.{ base_dir, raw_text }) catch return;
        defer self.gpa.free(full_path);

        if (kind == .new_file) {
            if (std.fs.path.dirname(full_path)) |pdir| {
                _ = platform.c.sweep_create_dir(pdir.ptr, pdir.len);
            }
            platform.writeFile(full_path, "") catch |err| {
                self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Create Failed", @errorName(err));
                return;
            };
            var expand_rel: ?[]const u8 = null;
            if (self.tree.root_path) |root| {
                if (full_path.len > root.len + 1) {
                    expand_rel = std.fs.path.dirname(full_path[root.len + 1 ..]);
                }
            }
            self.refreshFileTree(expand_rel) catch {};
            self.selected_sidebar_node = self.findNodeByPath(full_path);
            self.openFile(full_path) catch {};
            self.sidebar_focused = false;
            self.showToast(platform.c.SWEEP_NOTICE_SUCCESS, "Created File", baseName(full_path));
        } else if (kind == .new_folder) {
            if (platform.c.sweep_create_dir(full_path.ptr, full_path.len)) {
                var expand_rel: ?[]const u8 = null;
                if (self.tree.root_path) |root| {
                    if (full_path.len > root.len + 1) {
                        expand_rel = full_path[root.len + 1 ..];
                    }
                }
                self.refreshFileTree(expand_rel) catch {};
                self.selected_sidebar_node = self.findNodeByPath(full_path);
                self.showToast(platform.c.SWEEP_NOTICE_SUCCESS, "Created Folder", baseName(full_path));
            } else {
                self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Create Folder Failed", raw_text);
            }
        }
        platform.c.sweep_window_invalidate();
    }

    fn inlineDeleteSelection(self: *App) void {
        const s = @min(self.sidebar_inline_anchor, self.sidebar_inline_cursor);
        const e = @max(self.sidebar_inline_anchor, self.sidebar_inline_cursor);
        if (e > s and e <= self.sidebar_inline_buf.items.len) {
            const tail = self.sidebar_inline_buf.items[e..];
            std.mem.copyForwards(u8, self.sidebar_inline_buf.items[s..], tail);
            self.sidebar_inline_buf.items.len -= (e - s);
            self.sidebar_inline_cursor = s;
            self.sidebar_inline_anchor = s;
        }
    }

    fn inlineInsertText(self: *App, text: []const u8) void {
        // Strip newlines from pasted or typed filenames
        for (text) |ch| {
            if (ch == '\r' or ch == '\n') continue;
            self.inlineDeleteSelection();
            const c = std.math.clamp(self.sidebar_inline_cursor, 0, self.sidebar_inline_buf.items.len);
            self.sidebar_inline_buf.insert(self.gpa, c, ch) catch return;
            self.sidebar_inline_cursor = c + 1;
            self.sidebar_inline_anchor = self.sidebar_inline_cursor;
        }
        self.resetCursorBlink();
        platform.c.sweep_window_invalidate();
    }

    fn handleSidebarInlineKey(self: *App, vk: u32, ctrl: bool, shift: bool, alt: bool) bool {
        if (self.sidebar_inline_kind == .none) return false;
        if (alt) return true;

        const len = self.sidebar_inline_buf.items.len;
        self.sidebar_inline_cursor = @min(self.sidebar_inline_cursor, len);
        self.sidebar_inline_anchor = @min(self.sidebar_inline_anchor, len);

        if (ctrl) {
            switch (vk) {
                'A' => {
                    self.sidebar_inline_anchor = 0;
                    self.sidebar_inline_cursor = len;
                },
                'C' => {
                    const s = @min(self.sidebar_inline_anchor, self.sidebar_inline_cursor);
                    const e = @max(self.sidebar_inline_anchor, self.sidebar_inline_cursor);
                    if (e > s) platform.writeClipboard(self.sidebar_inline_buf.items[s..e]);
                },
                'X' => {
                    const s = @min(self.sidebar_inline_anchor, self.sidebar_inline_cursor);
                    const e = @max(self.sidebar_inline_anchor, self.sidebar_inline_cursor);
                    if (e > s) {
                        platform.writeClipboard(self.sidebar_inline_buf.items[s..e]);
                        self.inlineDeleteSelection();
                    }
                },
                'V' => {
                    platform.c.sweep_window_paste_clipboard();
                },
                0x08 => { // Ctrl+Backspace
                    if (self.sidebar_inline_anchor != self.sidebar_inline_cursor) {
                        self.inlineDeleteSelection();
                    } else if (self.sidebar_inline_cursor > 0) {
                        var pos = self.sidebar_inline_cursor;
                        while (pos > 0 and self.sidebar_inline_buf.items[pos - 1] == ' ') pos -= 1;
                        while (pos > 0 and self.sidebar_inline_buf.items[pos - 1] != ' ' and self.sidebar_inline_buf.items[pos - 1] != '.' and self.sidebar_inline_buf.items[pos - 1] != '/' and self.sidebar_inline_buf.items[pos - 1] != '\\') pos -= 1;
                        if (pos == self.sidebar_inline_cursor and pos > 0) pos -= 1;
                        self.sidebar_inline_anchor = pos;
                        self.inlineDeleteSelection();
                    }
                },
                0x25 => { // Ctrl+Left
                    var pos = self.sidebar_inline_cursor;
                    while (pos > 0 and self.sidebar_inline_buf.items[pos - 1] == ' ') pos -= 1;
                    while (pos > 0 and self.sidebar_inline_buf.items[pos - 1] != '.' and self.sidebar_inline_buf.items[pos - 1] != '/' and self.sidebar_inline_buf.items[pos - 1] != '\\') pos -= 1;
                    self.sidebar_inline_cursor = pos;
                    if (!shift) self.sidebar_inline_anchor = pos;
                },
                0x27 => { // Ctrl+Right
                    var pos = self.sidebar_inline_cursor;
                    while (pos < len and (self.sidebar_inline_buf.items[pos] == '.' or self.sidebar_inline_buf.items[pos] == '/' or self.sidebar_inline_buf.items[pos] == '\\')) pos += 1;
                    while (pos < len and self.sidebar_inline_buf.items[pos] != '.' and self.sidebar_inline_buf.items[pos] != '/' and self.sidebar_inline_buf.items[pos] != '\\') pos += 1;
                    self.sidebar_inline_cursor = pos;
                    if (!shift) self.sidebar_inline_anchor = pos;
                },
                else => return false,
            }
            self.resetCursorBlink();
            platform.c.sweep_window_invalidate();
            return true;
        }

        switch (vk) {
            0x0D => self.commitSidebarInline(),
            0x1B => self.cancelSidebarInline(),
            0x08 => {
                if (self.sidebar_inline_anchor != self.sidebar_inline_cursor) {
                    self.inlineDeleteSelection();
                } else if (self.sidebar_inline_cursor > 0) {
                    var prev = self.sidebar_inline_cursor - 1;
                    while (prev > 0 and (self.sidebar_inline_buf.items[prev] & 0xC0) == 0x80) prev -= 1;
                    self.sidebar_inline_anchor = prev;
                    self.inlineDeleteSelection();
                }
            },
            0x2E => {
                if (self.sidebar_inline_anchor != self.sidebar_inline_cursor) {
                    self.inlineDeleteSelection();
                } else if (self.sidebar_inline_cursor < len) {
                    var next = self.sidebar_inline_cursor + 1;
                    while (next < len and (self.sidebar_inline_buf.items[next] & 0xC0) == 0x80) next += 1;
                    self.sidebar_inline_anchor = next;
                    self.inlineDeleteSelection();
                }
            },
            0x25 => { // Left
                if (!shift and self.sidebar_inline_anchor != self.sidebar_inline_cursor) {
                    const s = @min(self.sidebar_inline_anchor, self.sidebar_inline_cursor);
                    self.sidebar_inline_cursor = s;
                    self.sidebar_inline_anchor = s;
                } else if (self.sidebar_inline_cursor > 0) {
                    var prev = self.sidebar_inline_cursor - 1;
                    while (prev > 0 and (self.sidebar_inline_buf.items[prev] & 0xC0) == 0x80) prev -= 1;
                    self.sidebar_inline_cursor = prev;
                    if (!shift) self.sidebar_inline_anchor = prev;
                }
            },
            0x27 => { // Right
                if (!shift and self.sidebar_inline_anchor != self.sidebar_inline_cursor) {
                    const e = @max(self.sidebar_inline_anchor, self.sidebar_inline_cursor);
                    self.sidebar_inline_cursor = e;
                    self.sidebar_inline_anchor = e;
                } else if (self.sidebar_inline_cursor < len) {
                    var next = self.sidebar_inline_cursor + 1;
                    while (next < len and (self.sidebar_inline_buf.items[next] & 0xC0) == 0x80) next += 1;
                    self.sidebar_inline_cursor = next;
                    if (!shift) self.sidebar_inline_anchor = next;
                }
            },
            0x24 => { // Home
                self.sidebar_inline_cursor = 0;
                if (!shift) self.sidebar_inline_anchor = 0;
            },
            0x23 => { // End
                self.sidebar_inline_cursor = len;
                if (!shift) self.sidebar_inline_anchor = len;
            },
            else => return false,
        }
        self.resetCursorBlink();
        platform.c.sweep_window_invalidate();
        return true;
    }

    fn beginSidebarNewFile(self: *App, target_node_opt: ?usize) void {
        self.beginSidebarInlineNew(.new_file, target_node_opt);
    }

    fn beginSidebarNewFolder(self: *App, target_node_opt: ?usize) void {
        self.beginSidebarInlineNew(.new_folder, target_node_opt);
    }

    fn beginSidebarRename(self: *App, path: []const u8, is_dir: bool) void {
        if (self.findNodeByPath(path)) |nidx| {
            self.beginSidebarInlineRename(nidx);
            return;
        }
        self.setSidebarTarget(path, is_dir);
        self.openQuickInput(.sidebar_rename, "Rename", "Enter new name", baseName(path));
    }

    fn beginSidebarDelete(self: *App, path: []const u8, is_dir: bool) void {
        self.setSidebarTarget(path, is_dir);
        var msg_buf: [512]u8 = undefined;
        const name = baseName(path);
        const title = if (is_dir) "Delete Folder" else "Delete File";
        const desc = std.fmt.bufPrint(&msg_buf, "Move '{s}' to the Recycle Bin?", .{name}) catch "Move item to Recycle Bin?";
        self.active_dialog = .sidebar_confirm_delete;
        _ = platform.c.sweep_dialog_open(.{
            .kind = platform.c.SWEEP_DIALOG_CONFIRM_CLOSE,
            .selected = 0,
            .title = platform.text(title),
            .description = platform.text(desc),
            .initial_query = platform.text(""),
            .replace_text = platform.text(""),
            .items = null,
            .item_count = 0,
            .settings = self.makeUserSettingsStruct(),
            .palette = self.currentChromeStruct(),
            .find_replace_mode = false,
            .find_case_sensitive = false,
            .find_whole_word = false,
            .match_current = 0,
            .match_total = 0,
        });
    }

    fn collapseAllFolders(self: *App) void {
        for (self.tree.nodes.items) |*n| {
            if (n.is_dir) n.expanded = false;
        }
        self.tree.rebuildVisible(self.gpa) catch {};
        self.sidebar_scroll = 0;
        platform.c.sweep_window_invalidate();
    }

    fn currentSelectedOrActiveTarget(self: *const App) ?struct { path: []const u8, is_dir: bool } {
        if (self.sidebar_focused) {
            if (self.selected_sidebar_node) |idx| {
                if (idx < self.tree.nodes.items.len) {
                    const n = self.tree.nodes.items[idx];
                    return .{ .path = n.full_path, .is_dir = n.is_dir };
                }
            }
        }
        if (self.activeEditorDoc()) |d| {
            if (d.path) |p| return .{ .path = p, .is_dir = false };
        }
        if (self.selected_sidebar_node) |idx| {
            if (idx < self.tree.nodes.items.len) {
                const n = self.tree.nodes.items[idx];
                return .{ .path = n.full_path, .is_dir = n.is_dir };
            }
        }
        return null;
    }

    fn executeSidebarContextAction(self: *App, cmd: u32, target_node_opt: ?usize, target_path_opt: ?[]const u8, target_is_dir: bool) void {
        switch (cmd) {
            1 => self.beginSidebarNewFile(target_node_opt),
            2 => self.beginSidebarNewFolder(target_node_opt),
            3 => if (target_node_opt) |nidx| self.beginSidebarInlineRename(nidx) else if (target_path_opt) |p| self.beginSidebarRename(p, target_is_dir),
            4 => if (target_path_opt) |p| self.beginSidebarDelete(p, target_is_dir),
            5 => if (target_path_opt) |p| {
                platform.writeClipboard(p);
                self.showToast(platform.c.SWEEP_NOTICE_INFO, "Copied Path", baseName(p));
            },
            6 => {
                const reveal = target_path_opt orelse self.tree.root_path orelse return;
                _ = platform.c.sweep_reveal_in_explorer(reveal.ptr, reveal.len);
            },
            7 => self.collapseAllFolders(),
            else => {},
        }
    }

    fn openConfirmCloseDialog(self: *App, file_name: []const u8) void {
        var msg_buf: [512]u8 = undefined;
        const desc = std.fmt.bufPrint(&msg_buf, "Do you want to save changes to '{s}' before closing?", .{file_name}) catch "Save changes before closing?";
        self.active_dialog = .confirm_close;
        _ = platform.c.sweep_dialog_open(.{
            .kind = platform.c.SWEEP_DIALOG_CONFIRM_CLOSE,
            .selected = 0,
            .title = platform.text("Unsaved Changes"),
            .description = platform.text(desc),
            .initial_query = platform.text(""),
            .replace_text = platform.text(""),
            .items = null,
            .item_count = 0,
            .settings = self.makeUserSettingsStruct(),
            .palette = self.currentChromeStruct(),
            .find_replace_mode = false,
            .find_case_sensitive = false,
            .find_whole_word = false,
            .match_current = 0,
            .match_total = 0,
        });
    }

    fn executeCommand(self: *App, cmd: CommandId) void {
        const now = platform.tickMs();
        const doc_opt = self.activeEditorDoc();
        switch (cmd) {
            .new_file => _ = self.newScratchDoc() catch {},
            .open_file => {
                var buf: [4096]u8 = undefined;
                var len: usize = 0;
                if (platform.c.sweep_open_file_dialog(&buf, buf.len, &len) and len > 0) {
                    self.openFile(buf[0..len]) catch {};
                }
            },
            .open_folder => {
                var buf: [4096]u8 = undefined;
                var len: usize = 0;
                if (platform.c.sweep_open_folder_dialog(&buf, buf.len, &len) and len > 0) {
                    self.openFolder(buf[0..len]) catch {};
                }
            },
            .save_file => if (doc_opt) |d| {
                _ = self.saveDocument(d, false) catch {};
            },
            .save_file_as => if (doc_opt) |d| {
                _ = self.saveDocument(d, true) catch {};
            },
            .close_tab => if (doc_opt) |d| {
                self.closeDocById(d.id, false) catch {};
            },
            .quick_open => self.openQuickOpen(),
            .goto_line => self.openGoToLine(),
            .find => self.openFindReplace(false),
            .find_replace => self.openFindReplace(true),
            .toggle_sidebar => {
                self.startSidebarToggle(!self.settings.show_sidebar);
            },
            .toggle_terminal => self.toggleTerminal() catch {},
            .split_terminal => self.openNewTerminalSplit(.vertical) catch {},
            .split_editor_right => {
                const did = if (doc_opt) |d| d.id else null;
                _ = self.panes.splitPane(self.gpa, self.panes.focused_pane_id, .horizontal, 0.5, .editor, did, null) catch {};
                self.layoutWorkspace();
            },
            .split_editor_down => {
                const did = if (doc_opt) |d| d.id else null;
                _ = self.panes.splitPane(self.gpa, self.panes.focused_pane_id, .vertical, 0.5, .editor, did, null) catch {};
                self.layoutWorkspace();
            },
            .toggle_zoom_pane => {
                if (self.panes.zoomed_pane_id != null) {
                    self.panes.zoomed_pane_id = null;
                } else {
                    self.panes.zoomed_pane_id = self.panes.focused_pane_id;
                }
                self.layoutWorkspace();
            },
            .close_pane => self.closeFocusedPane(),
            .next_tab => self.cycleTab(1),
            .prev_tab => self.cycleTab(-1),
            .theme_studio => self.openThemeStudio(),
            .open_settings => self.openSettings(),
            .density_compact => {
                self.settings.ui_density = .compact;
                self.syncPlatformThemeAndMetrics();
                self.layoutWorkspace();
            },
            .density_comfortable => {
                self.settings.ui_density = .comfortable;
                self.syncPlatformThemeAndMetrics();
                self.layoutWorkspace();
            },
            .density_spacious => {
                self.settings.ui_density = .spacious;
                self.syncPlatformThemeAndMetrics();
                self.layoutWorkspace();
            },
            .toggle_line_numbers => self.settings.show_line_numbers = !self.settings.show_line_numbers,
            .toggle_cursor_blink => {
                self.settings.cursor_blink = !self.settings.cursor_blink;
                self.resetCursorBlink();
            },
            .toggle_minimap => self.settings.show_minimap = !self.settings.show_minimap,
            .select_next_occurrence => if (doc_opt) |d| {
                _ = d.selectNextOccurrence(self.gpa) catch {};
                if (self.panes.focusedLeaf()) |leaf| self.ensureCaretVisible(d, leaf);
            },
            .toggle_line_comment => if (doc_opt) |d| {
                d.toggleLineComment(self.gpa, now) catch {};
            },
            .move_line_up => if (doc_opt) |d| {
                d.moveLinesUp(self.gpa, now) catch {};
            },
            .move_line_down => if (doc_opt) |d| {
                d.moveLinesDown(self.gpa, now) catch {};
            },
            .duplicate_line => if (doc_opt) |d| {
                d.duplicateLines(self.gpa, now) catch {};
            },
            .delete_line => if (doc_opt) |d| {
                d.deleteLines(self.gpa, now) catch {};
            },
            .undo => if (doc_opt) |d| {
                _ = d.undo(self.gpa) catch {};
                self.updateWindowTitle();
            },
            .redo => if (doc_opt) |d| {
                _ = d.redo(self.gpa) catch {};
                self.updateWindowTitle();
            },
            .zoom_in => {
                if (self.settings.editor_font_size < 32) {
                    self.settings.editor_font_size += 1;
                    self.applyFontSettings();
                }
            },
            .zoom_out => {
                if (self.settings.editor_font_size > 9) {
                    self.settings.editor_font_size -= 1;
                    self.applyFontSettings();
                }
            },
            .zoom_reset => {
                self.settings.editor_font_size = 14;
                self.applyFontSettings();
            },
            .new_file_in_workspace => self.beginSidebarNewFile(null),
            .new_folder_in_workspace => self.beginSidebarNewFolder(null),
            .rename_file => {
                if (self.currentSelectedOrActiveTarget()) |tgt| {
                    self.beginSidebarRename(tgt.path, tgt.is_dir);
                }
            },
            .delete_file => {
                if (self.currentSelectedOrActiveTarget()) |tgt| {
                    self.beginSidebarDelete(tgt.path, tgt.is_dir);
                }
            },
            .reveal_in_explorer => {
                if (self.currentSelectedOrActiveTarget()) |tgt| {
                    _ = platform.c.sweep_reveal_in_explorer(tgt.path.ptr, tgt.path.len);
                } else if (self.tree.root_path) |r| {
                    _ = platform.c.sweep_reveal_in_explorer(r.ptr, r.len);
                }
            },
            .collapse_folders => self.collapseAllFolders(),
        }
        platform.c.sweep_window_invalidate();
    }

    fn cycleTab(self: *App, delta: isize) void {
        if (self.docs.items.len <= 1) return;
        const active = self.activeEditorDoc() orelse return;
        var cur: usize = 0;
        for (self.docs.items, 0..) |d, i| {
            if (d.id == active.id) {
                cur = i;
                break;
            }
        }
        const n: isize = @intCast(self.docs.items.len);
        const next_idx: usize = @intCast(@mod(@as(isize, @intCast(cur)) + delta, n));
        self.assignDocToFocusedEditorPane(self.docs.items[next_idx].id);
        self.updateWindowTitle();
        platform.c.sweep_window_invalidate();
    }

    // ---- Rendering ----
    fn render(self: *App) void {
        const t = self.settings.activeTheme();
        const cp = t.chromePalette();
        const sp = t.syntaxPalette();
        const m = self.settings.metrics();

        // Titlebar + Horizontal Tab Strip
        self.renderTitlebar(cp, m);

        // Sidebar
        if (self.effectiveSidebarWidth() > 0.5) {
            self.renderSidebar(cp, sp, m);
        }

        // Workspace Panes
        var leaves: std.ArrayList(*PaneSlot) = .empty;
        defer leaves.deinit(self.gpa);
        self.panes.collectLeaves(self.gpa, &leaves) catch return;

        const multi = self.multiplePanesVisible();
        for (leaves.items) |leaf| {
            if (self.panes.zoomed_pane_id) |zid| {
                if (leaf.id != zid) continue;
            }
            const focused = leaf.id == self.panes.focused_pane_id;
            if (leaf.kind == .editor) {
                self.renderEditorPane(leaf, focused, multi, cp, sp, m);
            } else {
                self.renderTerminalPane(leaf, focused, cp, m);
            }
        }

        // Status Bar
        self.renderStatusBar(cp, m);
    }

    fn renderTitlebar(self: *App, cp: theme.ChromePalette, m: settings_mod.UiMetrics) void {
        platform.drawRect(0, 0, self.client_w, m.titlebar_height, cp.titlebar_bg, 228);
        platform.drawLine(0, m.titlebar_height - 0.5, self.client_w, m.titlebar_height - 0.5, 1.0, false, cp.border, 130);

        // Sidebar toggle button
        const sb_x: f32 = 8;
        const sb_y_base: f32 = (m.titlebar_height - 26) * 0.5;
        const sb_press: f32 = if (self.pressed_titlebar_btn == 0) 1.0 else 0.0;
        const sb_y = sb_y_base + sb_press;
        if (self.settings.show_sidebar) {
            platform.drawRoundedRect(sb_x, sb_y, 28, 26, 6, 0, cp.active_tab_bg, 225);
        } else if (self.hovered_titlebar_btn == 0) {
            platform.drawRoundedRect(sb_x, sb_y, 28, 26, 6, 0, cp.inactive_tab_hover_bg, 210);
        }
        platform.drawRoundedRect(sb_x + 6, sb_y + 6, 16, 14, 2.5, 1.2, cp.text_primary, 210);
        platform.drawLine(sb_x + 11, sb_y + 6, sb_x + 11, sb_y + 20, 1.2, false, cp.text_primary, 210);

        // Tabs (Rex-style unified horizontal strip, no trailing '+' or caption utility icons)
        const active_doc = self.activeEditorDoc();
        const active_id = if (active_doc) |d| d.id else 0;
        const right_reserved: f32 = 126;
        var tx: f32 = 44;
        const max_tabs_right = @max(self.client_w - right_reserved, tx + 80);
        const raw_w = (max_tabs_right - tx) / @as(f32, @floatFromInt(@max(self.docs.items.len, 1)));
        const tab_w = std.math.clamp(raw_w, 90.0, m.tab_max_width);
        const tab_y = (m.titlebar_height - m.tab_height) * 0.5;

        for (self.docs.items, 0..) |doc, idx| {
            if (tx + tab_w > max_tabs_right) break;
            const is_active = doc.id == active_id;
            const is_hover = self.hovered_tab == idx;
            const prev_active = idx > 0 and self.docs.items[idx - 1].id == active_id;
            if (idx > 0 and !is_active and !prev_active) {
                platform.drawLine(tx - 1.5, tab_y + 6, tx - 1.5, tab_y + m.tab_height - 6, 1.0, false, cp.border, 85);
            }
            if (is_active) {
                platform.drawRoundedRect(tx, tab_y, tab_w - 4, m.tab_height, 6, 0, cp.active_tab_bg, 255);
                platform.drawRoundedRect(tx, tab_y, tab_w - 4, m.tab_height, 6, 1.0, cp.active_tab_border, 90);
            } else if (is_hover) {
                const ha: u8 = @intFromFloat(@round(215.0 * self.tab_hover_alpha));
                if (ha > 2) {
                    platform.drawRoundedRect(tx, tab_y, tab_w - 4, m.tab_height, 6, 0, cp.inactive_tab_hover_bg, ha);
                }
            }

            const title_col = if (is_active) cp.text_primary else cp.text_muted;
            platform.drawTextUi(tx + 10, tab_y + (m.tab_height - 17) * 0.5, tab_w - 34, 18, doc.display_name, if (is_active) 1 else 0, title_col, 255);

            if (doc.isDirty()) {
                platform.c.sweep_draw_ellipse(tx + tab_w - 16, tab_y + m.tab_height * 0.5, 3.0, 3.0, 0, cp.text_primary, 200);
            } else if (is_hover or is_active) {
                const cx = tx + tab_w - 16;
                const cy = tab_y + m.tab_height * 0.5;
                platform.drawLine(cx - 3, cy - 3, cx + 3, cy + 3, 1.1, true, cp.text_muted, 210);
                platform.drawLine(cx + 3, cy - 3, cx - 3, cy + 3, 1.1, true, cp.text_muted, 210);
            }
            tx += tab_w;
        }

        // Everything between the last tab and the 120px caption buttons is draggable HTCAPTION.
        platform.c.sweep_window_set_caption_drag_region(tx + 4.0, 120.0, m.titlebar_height);
    }

    fn renderSidebarInlineBox(
        self: *const App,
        slide_x: f32,
        full_w: f32,
        ry: f32,
        depth: u16,
        is_dir: bool,
        cp: theme.ChromePalette,
        sp: theme.SyntaxPalette,
    ) void {
        const row_h: f32 = 24;
        const indent = 12.0 + @as(f32, @floatFromInt(depth)) * 14.0;
        if (is_dir) {
            const cx = slide_x + indent + 4;
            const cy = ry + row_h * 0.5;
            platform.drawLine(cx - 1.5, cy - 3, cx + 2, cy, 1.2, true, cp.text_muted, 220);
            platform.drawLine(cx + 2, cy, cx - 1.5, cy + 3, 1.2, true, cp.text_muted, 220);
        }

        const box_x = slide_x + indent + 11.0;
        const box_y = ry + 1.0;
        const box_w = @max(full_w - indent - 18.0, 48.0);
        const box_h: f32 = 22.0;

        platform.drawRoundedRect(box_x, box_y, box_w, box_h, 4, 0, cp.pane_bg, 255);
        platform.drawRoundedRect(box_x, box_y, box_w, box_h, 4, 1.0, cp.text_muted, 195);

        platform.pushClip(box_x + 3.0, box_y + 1.0, @max(box_w - 6.0, 10.0), box_h - 2.0);
        defer platform.popClip();

        const txt = self.sidebar_inline_buf.items;
        const inner_x = box_x + 5.0;
        const inner_w = @max(box_w - 10.0, 8.0);
        const text_y = box_y + 2.5;

        const c_idx = @min(self.sidebar_inline_cursor, txt.len);
        const a_idx = @min(self.sidebar_inline_anchor, txt.len);
        const caret_w = if (c_idx > 0) platform.c.sweep_measure_text_ui(txt.ptr, c_idx, 0) else 0.0;
        const scroll_x: f32 = if (caret_w > inner_w - 3.0) caret_w - (inner_w - 3.0) else 0.0;

        if (txt.len > 0) {
            if (a_idx != c_idx) {
                const s_idx = @min(a_idx, c_idx);
                const e_idx = @max(a_idx, c_idx);
                const sx = if (s_idx > 0) platform.c.sweep_measure_text_ui(txt.ptr, s_idx, 0) else 0.0;
                const ex = if (e_idx > 0) platform.c.sweep_measure_text_ui(txt.ptr, e_idx, 0) else 0.0;
                if (ex > sx) {
                    platform.drawRoundedRect(inner_x + sx - scroll_x, box_y + 3.0, ex - sx, box_h - 6.0, 2.5, 0, sp.selection_bg, 255);
                }
            }
            platform.drawTextUi(inner_x - scroll_x, text_y, @max(inner_w + scroll_x + 32.0, 200.0), box_h - 4.0, txt, 0, cp.text_primary, 255);
        } else {
            const ph = if (self.sidebar_inline_kind == .new_folder) "folder name" else "file.ext";
            platform.drawTextUi(inner_x, text_y, inner_w, box_h - 4.0, ph, 0, cp.text_muted, 150);
        }

        if (self.cursor_visible) {
            const cx = std.math.clamp(inner_x + caret_w - scroll_x, inner_x, box_x + box_w - 4.0);
            platform.drawRect(cx, box_y + 4.0, 1.5, box_h - 8.0, cp.text_primary, 240);
        }
    }

    fn renderSidebar(self: *App, cp: theme.ChromePalette, sp: theme.SyntaxPalette, m: settings_mod.UiMetrics) void {
        const sr = self.sidebarRect();
        if (sr.width <= 0.5) return;
        const full_w = @max(m.sidebar_width, 140.0);
        const slide_x = sr.width - full_w;

        platform.drawRect(sr.x, sr.y, sr.width, sr.height, cp.sidebar_bg, 240);
        platform.drawLine(sr.x + sr.width - 0.5, sr.y, sr.x + sr.width - 0.5, sr.y + sr.height, 1.0, false, cp.border, 150);

        platform.pushClip(sr.x, sr.y, sr.width - 1, sr.height);
        defer platform.popClip();

        if (self.tree.root_path == null) {
            const btn_x = slide_x + 14.0;
            const btn_y = sr.y + 16.0;
            const btn_w = full_w - 28.0;
            const bg = if (self.hovered_sidebar_action == 0) cp.active_tab_bg else cp.inactive_tab_hover_bg;
            platform.drawRoundedRect(btn_x, btn_y, btn_w, 28, 6, 0, bg, 220);
            platform.drawRoundedRect(btn_x, btn_y, btn_w, 28, 6, 1.0, cp.border, 160);
            platform.drawTextUi(btn_x + 12, btn_y + 5, btn_w - 24, 18, "Open Folder...", 1, cp.text_primary, 240);
            return;
        }

        const root_label = baseName(self.tree.root_path.?);
        platform.drawTextUi(slide_x + 12, sr.y + 8, full_w - 92, 18, root_label, 1, cp.text_muted, 235);

        // Sidebar header action buttons: New File (0), New Folder (1), Collapse All (2)
        const act_y = sr.y + 6.0;
        const hx0 = slide_x + full_w - 74.0;
        const hx1 = slide_x + full_w - 52.0;
        const hx2 = slide_x + full_w - 30.0;
        for ([_]struct { id: u8, x: f32 }{
            .{ .id = 0, .x = hx0 },
            .{ .id = 1, .x = hx1 },
            .{ .id = 2, .x = hx2 },
        }) |btn| {
            if (self.hovered_sidebar_action == btn.id) {
                platform.drawRoundedRect(btn.x, act_y, 20, 20, 4, 0, cp.inactive_tab_hover_bg, 235);
            }
            const ic = if (self.hovered_sidebar_action == btn.id) cp.text_primary else cp.text_muted;
            const cx = btn.x + 10.0;
            const cy = act_y + 10.0;
            if (btn.id == 0) {
                platform.drawLine(cx - 4, cy, cx + 4, cy, 1.2, true, ic, 230);
                platform.drawLine(cx, cy - 4, cx, cy + 4, 1.2, true, ic, 230);
            } else if (btn.id == 1) {
                platform.drawRoundedRect(cx - 5.5, cy - 3.5, 11, 8, 1.5, 1.1, ic, 225);
                platform.drawLine(cx - 5.0, cy - 5.0, cx - 1.0, cy - 5.0, 1.2, true, ic, 225);
            } else {
                platform.drawLine(cx - 4.5, cy - 2.5, cx + 4.5, cy - 2.5, 1.2, true, ic, 225);
                platform.drawLine(cx - 4.5, cy + 2.5, cx + 4.5, cy + 2.5, 1.2, true, ic, 225);
            }
        }

        const active_doc = self.activeEditorDoc();
        const active_path = if (active_doc) |d| d.path else null;

        const row_h: f32 = 24;
        const top_y = sr.y + 34;
        const now_ms = platform.tickMs();
        const inserting = (self.sidebar_inline_kind == .new_file or self.sidebar_inline_kind == .new_folder);

        if (inserting) {
            const ins_ry = top_y + @as(f32, @floatFromInt(self.sidebar_inline_insert_vis_idx)) * row_h - self.sidebar_scroll;
            if (ins_ry + row_h >= sr.y + 28 and ins_ry <= sr.y + sr.height) {
                self.renderSidebarInlineBox(slide_x, full_w, ins_ry, self.sidebar_inline_depth, self.sidebar_inline_kind == .new_folder, cp, sp);
            }
        }

        for (self.tree.visible_indices.items, 0..) |node_idx, vis_i| {
            const shift_row: usize = if (inserting and vis_i >= self.sidebar_inline_insert_vis_idx) vis_i + 1 else vis_i;
            const ry = top_y + @as(f32, @floatFromInt(shift_row)) * row_h - self.sidebar_scroll;
            if (ry + row_h < sr.y + 28) continue;
            if (ry > sr.y + sr.height) break;

            const node = self.tree.nodes.items[node_idx];
            if (self.sidebar_inline_kind == .rename and self.sidebar_inline_target_node == node_idx) {
                self.renderSidebarInlineBox(slide_x, full_w, ry, node.depth, node.is_dir, cp, sp);
                continue;
            }

            const is_active_doc = if (active_path) |ap| std.ascii.eqlIgnoreCase(ap, node.full_path) else false;
            const is_selected = is_active_doc or (self.selected_sidebar_node == node_idx);
            const is_row_hover = self.hovered_sidebar_row == vis_i;

            if (is_selected) {
                platform.drawRoundedRect(slide_x + 6, ry + 1, full_w - 12, row_h - 2, 5, 0, cp.active_tab_bg, 255);
            } else if (is_row_hover) {
                const ha: u8 = @intFromFloat(@round(205.0 * self.sidebar_hover_alpha));
                if (ha > 2) {
                    platform.drawRoundedRect(slide_x + 6, ry + 1, full_w - 12, row_h - 2, 5, 0, cp.inactive_tab_hover_bg, ha);
                }
            }

            const indent = 12.0 + @as(f32, @floatFromInt(node.depth)) * 14.0;
            if (node.is_dir) {
                const cx = slide_x + indent + 4;
                const cy = ry + row_h * 0.5;
                var open_t: f32 = if (node.expanded) 1.0 else 0.0;
                if (self.last_toggled_dir_idx == node_idx and platform.c.sweep_animations_enabled()) {
                    const el = @as(f32, @floatFromInt(now_ms - self.dir_expand_start_ms)) / 140.0;
                    if (el < 1.0) {
                        const e = easeOutCubic(el);
                        open_t = if (node.expanded) e else (1.0 - e);
                    }
                }
                const ax = cx - 1.5 - 1.5 * open_t;
                const ay = cy - 3.0 + 1.5 * open_t;
                const bx = cx + 2.0 - 2.0 * open_t;
                const by = cy + 2.0 * open_t;
                const ccx = cx - 1.5 + 4.5 * open_t;
                const ccy = cy + 3.0 - 4.5 * open_t;
                platform.drawLine(ax, ay, bx, by, 1.2, true, cp.text_muted, 220);
                platform.drawLine(bx, by, ccx, ccy, 1.2, true, cp.text_muted, 220);
            }

            const action_reserve: f32 = if (is_row_hover) (if (node.is_dir) 66.0 else 46.0) else 22.0;
            const label_col = if (is_selected) cp.text_primary else if (node.is_dir) cp.text_primary else cp.text_muted;
            platform.drawTextUi(slide_x + indent + 14, ry + 3, @max(full_w - indent - action_reserve, 20.0), row_h - 4, node.name, if (node.is_dir) 1 else 0, label_col, 255);

            // Inline hover action icons on row right edge
            if (is_row_hover) {
                const rx_del = slide_x + full_w - 26.0;
                const rx_ren = rx_del - 20.0;
                const rx_new = rx_ren - 20.0;
                const ay = ry + 3.0;

                if (node.is_dir) {
                    if (self.hovered_sidebar_action == 3) {
                        platform.drawRoundedRect(rx_new, ay, 18, 18, 4, 0, cp.active_tab_bg, 235);
                    }
                    const ic3 = if (self.hovered_sidebar_action == 3) cp.text_primary else cp.text_muted;
                    platform.drawLine(rx_new + 5, ay + 9, rx_new + 13, ay + 9, 1.1, true, ic3, 225);
                    platform.drawLine(rx_new + 9, ay + 5, rx_new + 9, ay + 13, 1.1, true, ic3, 225);
                }

                if (self.hovered_sidebar_action == 4) {
                    platform.drawRoundedRect(rx_ren, ay, 18, 18, 4, 0, cp.active_tab_bg, 235);
                }
                const ic4 = if (self.hovered_sidebar_action == 4) cp.text_primary else cp.text_muted;
                platform.drawLine(rx_ren + 5, ay + 13, rx_ren + 12.5, ay + 5.5, 1.2, true, ic4, 225);
                platform.drawLine(rx_ren + 5, ay + 13, rx_ren + 8, ay + 13, 1.1, true, ic4, 200);

                if (self.hovered_sidebar_action == 5) {
                    platform.drawRoundedRect(rx_del, ay, 18, 18, 4, 0, cp.active_tab_bg, 235);
                }
                const ic5 = if (self.hovered_sidebar_action == 5) cp.text_primary else cp.text_muted;
                platform.drawLine(rx_del + 5.5, ay + 5.5, rx_del + 12.5, ay + 12.5, 1.1, true, ic5, 225);
                platform.drawLine(rx_del + 12.5, ay + 5.5, rx_del + 5.5, ay + 12.5, 1.1, true, ic5, 225);
            }
        }

        // Sleek 3px translucent overlay scrollbar for sidebar
        const total_sb_h = @as(f32, @floatFromInt(self.tree.visible_indices.items.len)) * row_h;
        const sb_view_h = @max(sr.height - 38.0, 24.0);
        if (total_sb_h > sb_view_h) {
            const max_s = total_sb_h - sb_view_h;
            const thumb_h = std.math.clamp(sb_view_h * (sb_view_h / total_sb_h), 24.0, sb_view_h);
            const thumb_y = (sr.y + 34.0) + (sb_view_h - thumb_h) * std.math.clamp(self.sidebar_scroll / max_s, 0.0, 1.0);
            platform.drawRoundedRect(sr.x + sr.width - 5.5, thumb_y, 3.0, thumb_h, 1.5, 0, cp.text_muted, 85);
        }
    }

    fn renderEditorPane(
        self: *App,
        pane: *const PaneSlot,
        focused: bool,
        multi: bool,
        cp: theme.ChromePalette,
        sp: theme.SyntaxPalette,
        m: settings_mod.UiMetrics,
    ) void {
        const b = pane.bounds;
        platform.drawRoundedRect(b.x, b.y, b.width, b.height, if (m.pane_gap > 1) 6 else 0, 0, cp.pane_bg, 255);
        if (multi) {
            platform.drawRoundedRect(b.x, b.y, b.width, b.height, if (m.pane_gap > 1) 6 else 0, 1.0, cp.border, if (focused) 140 else 75);
        }

        const doc = (if (pane.active_doc_id) |id| self.findDoc(id) else null) orelse self.activeEditorDoc() orelse return;
        const header_h: f32 = if (multi) m.pane_header_height else 0;
        if (multi) {
            platform.drawRect(b.x, b.y, b.width, header_h, cp.pane_header_bg, 255);
            platform.drawTextUi(b.x + 12, b.y + (header_h - 17) * 0.5, b.width - 40, 18, doc.display_name, if (focused) 1 else 0, if (focused) cp.text_primary else cp.text_muted, 240);
            platform.drawLine(b.x, b.y + header_h - 0.5, b.x + b.width, b.y + header_h - 0.5, 1.0, false, cp.border, 120);
        }

        const content_y = b.y + header_h;
        const content_h = @max(b.height - header_h, 0);
        if (content_h <= 2) return;

        platform.pushClip(b.x, content_y, b.width, content_h);
        defer platform.popClip();

        const total_lines = doc.table.lineCount();
        const digits: f32 = @floatFromInt(digitCount(total_lines));
        const gutter_w: f32 = if (self.settings.show_line_numbers)
            @max(36.0, digits * self.ed_cell_w + m.gutter_padding * 1.5)
        else
            0.0;
        const code_x = b.x + gutter_w + m.code_padding_left;
        const code_w = @max(b.width - gutter_w - m.code_padding_left - (if (self.settings.show_minimap) @as(f32, 64) else @as(f32, 8)), 40.0);

        const first_vis_line: usize = @intFromFloat(@max(0.0, @floor(doc.scroll_y / self.ed_cell_h)));
        const vis_rows: usize = @intFromFloat(@ceil(content_h / self.ed_cell_h) + 2);
        const last_vis_line = @min(total_lines, first_vis_line + vis_rows);

        const prim_lc = doc.table.offsetToLineCol(doc.cursors.primarySelection().head);

        // Ensure syntax states up to last_vis_line
        doc.syntax_cache.ensureLineCount(self.gpa, total_lines) catch {};
        if (doc.syntax_cache.dirty_from < last_vis_line) {
            var sl = doc.syntax_cache.dirty_from;
            while (sl < last_vis_line) : (sl += 1) {
                const st_before = doc.syntax_cache.stateBeforeLine(sl);
                const lr = doc.table.lineRange(sl);
                const len = lr.end - lr.start;
                self.line_buf.resize(self.gpa, len) catch break;
                _ = doc.table.copyRange(lr.start, lr.end, self.line_buf.items);
                const st_after = syntax.tokenizeLine(self.gpa, doc.language, self.line_buf.items, st_before, &self.tokens_buf) catch .normal;
                doc.syntax_cache.recordEndState(self.gpa, sl, st_after) catch {};
            }
        }

        var num_buf: [16]u8 = undefined;

        for (first_vis_line..last_vis_line) |line_idx| {
            const ly = content_y + 4.0 + @as(f32, @floatFromInt(line_idx)) * self.ed_cell_h - doc.scroll_y;
            const range = doc.table.lineRange(line_idx);

            // Active line highlight
            if (self.settings.highlight_active_line and line_idx == prim_lc.line) {
                platform.drawRect(b.x, ly, b.width, self.ed_cell_h, sp.active_line_bg, 255);
            }

            // Line number
            if (self.settings.show_line_numbers) {
                const num_str = std.fmt.bufPrint(&num_buf, "{d}", .{line_idx + 1}) catch "";
                const num_x = b.x + gutter_w - m.gutter_padding * 0.5 - @as(f32, @floatFromInt(num_str.len)) * self.ed_cell_w;
                const num_col = if (line_idx == prim_lc.line) sp.gutter_active_fg else sp.gutter_fg;
                platform.drawTextCode(num_x, ly, gutter_w, self.ed_cell_h, num_str, 0, num_col, 255, false);
            }

            // Search match highlights on this line
            for (doc.search.matches.items, 0..) |m_range, m_idx| {
                if (m_range.end <= range.start or m_range.start >= range.end) continue;
                const hs = @max(m_range.start, range.start) - range.start;
                const he = @min(m_range.end, range.end) - range.start;
                const hx = code_x + @as(f32, @floatFromInt(hs)) * self.ed_cell_w - doc.scroll_x;
                const hw = @as(f32, @floatFromInt(he - hs)) * self.ed_cell_w;
                const is_cur = doc.search.active_match == m_idx;
                platform.drawRoundedRect(hx, ly, hw, self.ed_cell_h, 3, 0, if (is_cur) sp.search_active_bg else sp.search_match_bg, 230);
            }

            // Selection highlights on this line
            for (doc.cursors.items.items) |sel| {
                if (sel.isEmpty()) continue;
                const s = sel.start();
                const e = sel.end();
                if (e <= range.start or s > range.end_with_eol) continue;
                const col_s = if (s <= range.start) 0 else s - range.start;
                const col_e = if (e >= range.end) (range.end - range.start) + @intFromBool(e > range.end) else e - range.start;
                if (col_e > col_s) {
                    const sx = code_x + @as(f32, @floatFromInt(col_s)) * self.ed_cell_w - doc.scroll_x;
                    const sw = @as(f32, @floatFromInt(col_e - col_s)) * self.ed_cell_w;
                    platform.drawRect(sx, ly, sw, self.ed_cell_h, sp.selection_bg, 255);
                }
            }

            // Syntax-highlighted code tokens
            const line_len = range.end - range.start;
            if (line_len > 0) {
                const max_draw_len = @min(line_len, 4096);
                self.line_buf.resize(self.gpa, max_draw_len) catch continue;
                _ = doc.table.copyRange(range.start, range.start + max_draw_len, self.line_buf.items);

                const st_before = doc.syntax_cache.stateBeforeLine(line_idx);
                _ = syntax.tokenizeLine(self.gpa, doc.language, self.line_buf.items, st_before, &self.tokens_buf) catch .normal;

                var col_cursor: usize = 0;
                for (self.tokens_buf.items) |tok| {
                    const tok_slice = self.line_buf.items[tok.start .. tok.start + tok.len];
                    const tx = code_x + @as(f32, @floatFromInt(col_cursor)) * self.ed_cell_w - doc.scroll_x;
                    const tw = @as(f32, @floatFromInt(tok_slice.len)) * self.ed_cell_w + 8.0;
                    if (tx + tw >= code_x and tx < b.x + b.width) {
                        const t_col = sp.colorForToken(tok.kind);
                        platform.drawTextCode(tx, ly, tw, self.ed_cell_h, tok_slice, 0, t_col, 255, false);
                    }
                    col_cursor += utf8DisplayCols(tok_slice);
                }
            }

            // Carets on this line
            if (focused and self.cursor_visible) {
                for (doc.cursors.items.items) |sel| {
                    if (sel.head >= range.start and sel.head <= range.end) {
                        const col_bytes = sel.head - range.start;
                        var visual_col = col_bytes;
                        if (col_bytes > 0 and col_bytes <= self.line_buf.items.len and line_len > 0) {
                            visual_col = utf8DisplayCols(self.line_buf.items[0..@min(col_bytes, self.line_buf.items.len)]);
                        }
                        const cx = code_x + @as(f32, @floatFromInt(visual_col)) * self.ed_cell_w - doc.scroll_x;
                        platform.drawRect(cx, ly + 1, 2.0, self.ed_cell_h - 2, sp.cursor, 255);
                    }
                }
            }
        }

        // Optional Minimap
        if (self.settings.show_minimap and b.width > 240) {
            const mx = b.x + b.width - 60;
            platform.drawRect(mx, content_y, 60, content_h, cp.sidebar_bg, 180);
            const max_mm = @min(total_lines, @as(usize, @intFromFloat(content_h / 3.0)));
            for (0..max_mm) |mi| {
                const lr = doc.table.lineRange(mi);
                const w = @min(@as(f32, @floatFromInt(lr.end - lr.start)) * 0.5, 48.0);
                if (w > 1) {
                    platform.drawRect(mx + 6, content_y + 4 + @as(f32, @floatFromInt(mi)) * 3.0, w, 1.5, cp.text_muted, 90);
                }
            }
        }

        // Sleek 3px overlay scrollbar thumb for editor pane
        const total_doc_h = @as(f32, @floatFromInt(total_lines)) * self.ed_cell_h;
        if (total_doc_h > content_h) {
            const max_s = @max(total_doc_h - self.ed_cell_h * 2.0, 1.0);
            const thumb_h = std.math.clamp(content_h * (content_h / total_doc_h), 24.0, content_h);
            const thumb_y = content_y + (content_h - thumb_h) * std.math.clamp(doc.scroll_y / max_s, 0.0, 1.0);
            const sb_right = if (self.settings.show_minimap and b.width > 240) b.x + b.width - 64.0 else b.x + b.width - 5.5;
            platform.drawRoundedRect(sb_right, thumb_y, 3.0, thumb_h, 1.5, 0, cp.text_muted, 85);
        }
        _ = code_w;
    }

    fn renderTerminalPane(
        self: *App,
        pane: *const PaneSlot,
        focused: bool,
        cp: theme.ChromePalette,
        m: settings_mod.UiMetrics,
    ) void {
        const b = pane.bounds;
        platform.drawRoundedRect(b.x, b.y, b.width, b.height, if (m.pane_gap > 1) 6 else 0, 0, cp.pane_bg, 255);
        platform.drawRoundedRect(b.x, b.y, b.width, b.height, if (m.pane_gap > 1) 6 else 0, 1.0, cp.border, if (focused) 140 else 75);

        const header_h = m.pane_header_height;
        platform.drawRect(b.x, b.y, b.width, header_h, cp.pane_header_bg, 255);
        platform.drawTextUi(b.x + 12, b.y + (header_h - 17) * 0.5, b.width - 40, 18, "Terminal", if (focused) 1 else 0, if (focused) cp.text_primary else cp.text_muted, 240);
        platform.drawLine(b.x, b.y + header_h - 0.5, b.x + b.width, b.y + header_h - 0.5, 1.0, false, cp.border, 120);

        const tid = pane.terminal_id orelse return;
        const term = self.findTerminal(tid) orelse return;
        term.updateSnapshot(self.gpa) catch return;

        const gx = b.x + 10.0;
        const gy = b.y + header_h + 6.0;
        platform.pushClip(b.x, b.y + header_h, b.width, @max(b.height - header_h, 0));
        defer platform.popClip();

        if (term.cells.items.len >= @as(usize, term.cols) * term.rows) {
            for (0..term.rows) |r| {
                const ry = gy + @as(f32, @floatFromInt(r)) * self.term_cell_h;
                const row_cells = term.cells.items[r * term.cols .. (r + 1) * term.cols];

                // Draw non-default cell backgrounds
                for (row_cells, 0..) |cell, c_idx| {
                    if (cell.bg != term.default_bg) {
                        const cx = gx + @as(f32, @floatFromInt(c_idx)) * self.term_cell_w;
                        platform.drawRect(cx, ry, self.term_cell_w, self.term_cell_h, cell.bg, 255);
                    }
                }

                // Batch contiguous same-style text runs on the row
                var c_idx: usize = 0;
                while (c_idx < row_cells.len) {
                    const cell = row_cells[c_idx];
                    if (cell.wide == 2 or cell.text_len == 0) {
                        c_idx += 1;
                        continue;
                    }
                    const txt = term.cellText(cell);
                    const cx = gx + @as(f32, @floatFromInt(c_idx)) * self.term_cell_w;
                    const w_cells: f32 = if (cell.wide == 1) 2.0 else 1.0;
                    const style_flags: u32 = (@as(u32, @intFromBool(cell.bold))) | (@as(u32, @intFromBool(cell.italic)) << 1);
                    platform.drawTextCode(cx, ry, self.term_cell_w * w_cells + 4.0, self.term_cell_h, txt, style_flags, cell.fg, 255, true);
                    if (cell.underline) {
                        platform.drawLine(cx, ry + self.term_cell_h - 2, cx + self.term_cell_w * w_cells, ry + self.term_cell_h - 2, 1.0, false, cell.fg, 220);
                    }
                    c_idx += 1;
                }
            }
        }

        if (focused and term.cursor.visible and self.cursor_visible) {
            const cx = gx + @as(f32, @floatFromInt(term.cursor.col)) * self.term_cell_w;
            const cy = gy + @as(f32, @floatFromInt(term.cursor.row)) * self.term_cell_h;
            if (term.cursor.style == 1) {
                platform.drawRect(cx, cy, self.term_cell_w, self.term_cell_h, cp.accent, 140);
            } else {
                platform.drawRect(cx, cy + 1, 2.0, self.term_cell_h - 2, cp.accent, 255);
            }
        }
    }

    fn renderStatusBar(self: *App, cp: theme.ChromePalette, m: settings_mod.UiMetrics) void {
        const sy = self.client_h - m.statusbar_height;
        platform.drawRect(0, sy, self.client_w, m.statusbar_height, cp.statusbar_bg, 240);
        platform.drawLine(0, sy, self.client_w, sy, 1.0, false, cp.border, 150);

        const leaf = self.panes.focusedLeaf();
        var left_buf: [512]u8 = undefined;
        var right_buf: [256]u8 = undefined;

        if (leaf != null and leaf.?.kind == .terminal) {
            const left = "Terminal (ConPTY + libghostty-vt)";
            platform.drawTextUi(12, sy + 3, self.client_w * 0.5, m.statusbar_height - 4, left, 4, cp.text_muted, 240);
            const right = self.settings.defaultShellSlice();
            platform.drawTextUi(self.client_w - 140, sy + 3, 128, m.statusbar_height - 4, right, 4, cp.text_muted, 240);
            return;
        }

        const doc = self.activeEditorDoc() orelse return;
        const left_str = if (doc.path) |p| p else doc.display_name;
        const left_text = std.fmt.bufPrint(&left_buf, "{s}{s}", .{ left_str, if (doc.isDirty()) "  [Modified]" else "" }) catch doc.display_name;
        platform.drawTextUi(12, sy + 3, self.client_w * 0.55, m.statusbar_height - 4, left_text, 4, cp.text_muted, 245);

        const prim = doc.cursors.primarySelection();
        const lc = doc.table.offsetToLineCol(prim.head);
        const cur_count = doc.cursors.items.items.len;
        const right_text = if (cur_count > 1)
            std.fmt.bufPrint(&right_buf, "{d} cursors   \u{00B7}   {s}   \u{00B7}   {s}   \u{00B7}   UTF-8", .{
                cur_count,
                doc.language.displayName(),
                doc.table.line_ending.label(),
            }) catch ""
        else
            std.fmt.bufPrint(&right_buf, "Ln {d}, Col {d}   \u{00B7}   {s}: {d}   \u{00B7}   {s}   \u{00B7}   {s}   \u{00B7}   UTF-8", .{
                lc.line + 1,
                lc.col + 1,
                if (doc.insert_spaces) "Spaces" else "Tabs",
                doc.tab_size,
                doc.table.line_ending.label(),
                doc.language.displayName(),
            }) catch "";

        const est_w = @as(f32, @floatFromInt(right_text.len)) * 6.5 + 16.0;
        platform.drawTextUi(@max(self.client_w - est_w, self.client_w * 0.45), sy + 3, est_w, m.statusbar_height - 4, right_text, 4, cp.text_muted, 245);
    }

    // ---- Input & Platform Callbacks ----
    fn onResize(ctx: ?*anyopaque, w: f32, h: f32, dpi: f32, ew: f32, eh: f32, tw: f32, th: f32) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        self.client_w = w;
        self.client_h = h;
        self.dpi = dpi;
        self.ed_cell_w = ew;
        self.ed_cell_h = eh;
        self.term_cell_w = tw;
        self.term_cell_h = th;
        self.layoutWorkspace();
    }

    fn onPaint(ctx: ?*anyopaque) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        self.render();
    }

    fn onKey(ctx: ?*anyopaque, vk: u32, _: u32, mods: u32, down: bool) callconv(.c) bool {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        if (!down) return false;

        const ctrl = (mods & platform.c.SWEEP_MOD_CTRL) != 0;
        const shift = (mods & platform.c.SWEEP_MOD_SHIFT) != 0;
        const alt = (mods & platform.c.SWEEP_MOD_ALT) != 0;

        if (self.sidebar_inline_kind != .none) {
            if (self.handleSidebarInlineKey(vk, ctrl, shift, alt)) return true;
        }

        // Global shortcuts
        if (ctrl and shift and !alt) {
            switch (vk) {
                'P' => {
                    self.openCommandPalette();
                    return true;
                },
                'M' => {
                    self.openThemeStudio();
                    return true;
                },
                'O' => {
                    self.executeCommand(.open_folder);
                    return true;
                },
                'S' => {
                    self.executeCommand(.save_file_as);
                    return true;
                },
                'W' => {
                    self.executeCommand(.close_pane);
                    return true;
                },
                'E' => {
                    self.executeCommand(.toggle_zoom_pane);
                    return true;
                },
                'K' => {
                    self.executeCommand(.delete_line);
                    return true;
                },
                'D' => {
                    self.executeCommand(.duplicate_line);
                    return true;
                },
                'L' => {
                    if (self.activeEditorDoc()) |d| {
                        _ = d.selectAllOccurrences(self.gpa) catch {};
                        self.resetCursorBlink();
                        platform.c.sweep_window_invalidate();
                        return true;
                    }
                },
                'Z' => {
                    self.executeCommand(.redo);
                    return true;
                },
                0x0D => { // Ctrl+Shift+Enter: insert line above
                    if (self.activeEditorDoc()) |d| {
                        d.insertLineAbove(self.gpa, platform.tickMs()) catch {};
                        self.updateWindowTitle();
                        if (self.panes.focusedLeaf()) |l| self.ensureCaretVisible(d, l);
                        self.resetCursorBlink();
                        platform.c.sweep_window_invalidate();
                        return true;
                    }
                },
                0xC0 => {
                    self.executeCommand(.split_terminal);
                    return true;
                }, // Ctrl+Shift+`
                0xDC => {
                    self.executeCommand(.split_editor_down);
                    return true;
                }, // Ctrl+Shift+\
                0x09 => {
                    self.executeCommand(.prev_tab);
                    return true;
                }, // Ctrl+Shift+Tab
                else => {},
            }
        }
        if (ctrl and !shift and !alt) {
            switch (vk) {
                'N' => {
                    if (self.sidebar_focused and self.tree.root_path != null) {
                        self.beginSidebarNewFile(self.selected_sidebar_node);
                    } else {
                        self.executeCommand(.new_file);
                    }
                    return true;
                },
                'O' => {
                    self.executeCommand(.open_file);
                    return true;
                },
                'S' => {
                    self.executeCommand(.save_file);
                    return true;
                },
                'W', 0x73 => { // Ctrl+W or Ctrl+F4
                    self.executeCommand(.close_tab);
                    return true;
                },
                'P' => {
                    self.executeCommand(.quick_open);
                    return true;
                },
                'G' => {
                    self.executeCommand(.goto_line);
                    return true;
                },
                'F' => {
                    self.executeCommand(.find);
                    return true;
                },
                'H' => {
                    self.executeCommand(.find_replace);
                    return true;
                },
                'L' => {
                    if (self.activeEditorDoc()) |d| {
                        d.cursors.selectLines(self.gpa, &d.table) catch {};
                        if (self.panes.focusedLeaf()) |l| self.ensureCaretVisible(d, l);
                        self.resetCursorBlink();
                        platform.c.sweep_window_invalidate();
                        return true;
                    }
                },
                'B' => {
                    self.executeCommand(.toggle_sidebar);
                    return true;
                },
                0xC0 => {
                    self.executeCommand(.toggle_terminal);
                    return true;
                }, // Ctrl+`
                0xDC => {
                    self.executeCommand(.split_editor_right);
                    return true;
                }, // Ctrl+\
                0xBC => {
                    self.executeCommand(.open_settings);
                    return true;
                }, // Ctrl+,
                0xBB => {
                    self.executeCommand(.zoom_in);
                    return true;
                }, // Ctrl+=
                0xBD => {
                    self.executeCommand(.zoom_out);
                    return true;
                }, // Ctrl+-
                '0' => {
                    self.executeCommand(.zoom_reset);
                    return true;
                },
                '1'...'9' => {
                    const tab_idx = vk - '1';
                    if (tab_idx < self.docs.items.len) {
                        self.assignDocToFocusedEditorPane(self.docs.items[tab_idx].id);
                        self.updateWindowTitle();
                        platform.c.sweep_window_invalidate();
                    }
                    return true;
                },
                0x09, 0x22 => { // Ctrl+Tab or Ctrl+PageDown
                    self.executeCommand(.next_tab);
                    return true;
                },
                0x21 => { // Ctrl+PageUp
                    self.executeCommand(.prev_tab);
                    return true;
                },
                0x0D => { // Ctrl+Enter: insert line below
                    if (self.activeEditorDoc()) |d| {
                        d.insertLineBelow(self.gpa, platform.tickMs()) catch {};
                        self.updateWindowTitle();
                        if (self.panes.focusedLeaf()) |l| self.ensureCaretVisible(d, l);
                        self.resetCursorBlink();
                        platform.c.sweep_window_invalidate();
                        return true;
                    }
                },
                0x26 => { // Ctrl+Up: scroll line up
                    if (self.panes.focusedLeaf()) |l| {
                        if (l.kind == .editor) {
                            const d = (if (l.active_doc_id) |id| self.findDoc(id) else null) orelse self.activeEditorDoc() orelse return true;
                            const max_scroll = @max(0.0, @as(f32, @floatFromInt(d.table.lineCount())) * self.ed_cell_h - self.ed_cell_h * 2.0);
                            d.target_scroll_y = std.math.clamp(d.target_scroll_y - self.ed_cell_h * 2.0, 0.0, max_scroll);
                            platform.c.sweep_window_request_animation_frame();
                            return true;
                        }
                    }
                },
                0x28 => { // Ctrl+Down: scroll line down
                    if (self.panes.focusedLeaf()) |l| {
                        if (l.kind == .editor) {
                            const d = (if (l.active_doc_id) |id| self.findDoc(id) else null) orelse self.activeEditorDoc() orelse return true;
                            const max_scroll = @max(0.0, @as(f32, @floatFromInt(d.table.lineCount())) * self.ed_cell_h - self.ed_cell_h * 2.0);
                            d.target_scroll_y = std.math.clamp(d.target_scroll_y + self.ed_cell_h * 2.0, 0.0, max_scroll);
                            platform.c.sweep_window_request_animation_frame();
                            return true;
                        }
                    }
                },
                else => {},
            }
        }
        if (ctrl and alt and !shift) {
            if (vk == 0x26 or vk == 0x28) {
                if (self.activeEditorDoc()) |d| {
                    const delta: isize = if (vk == 0x26) -1 else 1;
                    d.cursors.addCursorVertical(self.gpa, &d.table, delta) catch {};
                    if (self.panes.focusedLeaf()) |l| self.ensureCaretVisible(d, l);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                }
            }
        }
        if (!ctrl and alt and shift) {
            if (vk == 0x26) {
                if (self.activeEditorDoc()) |d| {
                    d.duplicateLinesUp(self.gpa, platform.tickMs()) catch {};
                    self.updateWindowTitle();
                    if (self.panes.focusedLeaf()) |l| self.ensureCaretVisible(d, l);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                }
            } else if (vk == 0x28) {
                self.executeCommand(.duplicate_line);
                return true;
            }
        }
        if (alt and !ctrl and !shift) {
            switch (vk) {
                0x25 => {
                    _ = self.panes.focusDirection(self.gpa, .left) catch {};
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x26 => {
                    if (self.panes.focusedLeaf()) |l| {
                        if (l.kind == .editor) {
                            self.executeCommand(.move_line_up);
                            return true;
                        }
                    }
                    _ = self.panes.focusDirection(self.gpa, .up) catch {};
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x27 => {
                    _ = self.panes.focusDirection(self.gpa, .right) catch {};
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x28 => {
                    if (self.panes.focusedLeaf()) |l| {
                        if (l.kind == .editor) {
                            self.executeCommand(.move_line_down);
                            return true;
                        }
                    }
                    _ = self.panes.focusDirection(self.gpa, .down) catch {};
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                else => {},
            }
        }

        if (!ctrl and !alt and vk == 0x72) { // F3 / Shift+F3 find next/prev
            if (self.activeEditorDoc()) |d| {
                if (d.search.query.items.len > 0) {
                    if (d.search.matches.items.len == 0) {
                        d.search.findAll(self.gpa, &d.table, d.cursors.primarySelection().head) catch {};
                    }
                    const match_opt = if (shift) d.search.prevMatch() else d.search.nextMatch();
                    if (match_opt) |mr| {
                        d.cursors.setSingle(self.gpa, .{ .anchor = mr.start, .head = mr.end }) catch {};
                        if (self.panes.focusedLeaf()) |l| self.ensureCaretVisible(d, l);
                        self.resetCursorBlink();
                        platform.c.sweep_window_invalidate();
                    }
                }
            }
            return true;
        }

        if (!ctrl and !shift and !alt) {
            if (vk == 0x71) { // F2
                self.executeCommand(.rename_file);
                return true;
            }
            if (self.sidebar_focused) {
                if (vk == 0x2E) { // Delete in sidebar
                    self.executeCommand(.delete_file);
                    return true;
                }
                const vis = self.tree.visible_indices.items;
                if (vis.len > 0) {
                    if (vk == 0x26 or vk == 0x28) { // Up / Down
                        var cur_vis: usize = 0;
                        if (self.selected_sidebar_node) |sel| {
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
                        self.selected_sidebar_node = vis[next_vis];
                        self.ensureSidebarVisRowVisible(next_vis);
                        platform.c.sweep_window_invalidate();
                        return true;
                    } else if (vk == 0x25 or vk == 0x27) { // Left / Right
                        if (self.selected_sidebar_node) |sel| {
                            if (sel < self.tree.nodes.items.len) {
                                const node = self.tree.nodes.items[sel];
                                if (vk == 0x25) {
                                    if (node.is_dir and node.expanded) {
                                        self.last_toggled_dir_idx = sel;
                                        self.dir_expand_start_ms = platform.tickMs();
                                        self.tree.toggleDir(self.gpa, sel) catch {};
                                    } else if (node.parent) |par| {
                                        self.selected_sidebar_node = par;
                                    }
                                } else if (node.is_dir and !node.expanded) {
                                    self.last_toggled_dir_idx = sel;
                                    self.dir_expand_start_ms = platform.tickMs();
                                    self.tree.toggleDir(self.gpa, sel) catch {};
                                }
                                platform.c.sweep_window_invalidate();
                                return true;
                            }
                        }
                    } else if (vk == 0x0D or vk == 0x20) { // Enter / Space
                        if (self.selected_sidebar_node) |sel| {
                            if (sel < self.tree.nodes.items.len) {
                                const node = self.tree.nodes.items[sel];
                                if (node.is_dir) {
                                    self.last_toggled_dir_idx = sel;
                                    self.dir_expand_start_ms = platform.tickMs();
                                    self.tree.toggleDir(self.gpa, sel) catch {};
                                } else {
                                    self.openFile(node.full_path) catch {};
                                    self.sidebar_focused = false;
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
        if (self.panes.focusedLeaf()) |leaf| {
            if (leaf.kind == .terminal) {
                if (ctrl and shift and vk == 'V') {
                    platform.c.sweep_window_paste_clipboard();
                    return true;
                }
                if (leaf.terminal_id) |tid| {
                    if (self.findTerminal(tid)) |term| {
                        if (term.sendKey(vk, mods, down)) return true;
                    }
                }
                return false;
            }
        }

        // Editor pane key handling
        const doc = self.activeEditorDoc() orelse return false;
        const leaf = self.panes.focusedLeaf();
        const now = platform.tickMs();

        if (ctrl and !alt) {
            switch (vk) {
                'Z' => {
                    self.executeCommand(.undo);
                    return true;
                },
                'Y' => {
                    self.executeCommand(.redo);
                    return true;
                },
                'D' => {
                    self.executeCommand(.select_next_occurrence);
                    return true;
                },
                0xBF => {
                    self.executeCommand(.toggle_line_comment);
                    return true;
                }, // Ctrl+/
                'A' => {
                    doc.cursors.selectAll(self.gpa, &doc.table) catch {};
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                'C' => {
                    if (doc.copyText(self.gpa)) |txt| {
                        defer self.gpa.free(txt);
                        platform.writeClipboard(txt);
                    } else |_| {}
                    return true;
                },
                'X' => {
                    if (doc.cutText(self.gpa, now)) |txt| {
                        defer self.gpa.free(txt);
                        platform.writeClipboard(txt);
                        self.updateWindowTitle();
                        platform.c.sweep_window_invalidate();
                    } else |_| {}
                    return true;
                },
                'V', 0x2D => {
                    if (vk == 0x2D) { // Ctrl+Insert: copy
                        if (doc.copyText(self.gpa)) |txt| {
                            defer self.gpa.free(txt);
                            platform.writeClipboard(txt);
                        } else |_| {}
                        return true;
                    }
                    platform.c.sweep_window_paste_clipboard();
                    return true;
                },
                0x25 => {
                    doc.cursors.moveWordLeft(&doc.table, shift);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x27 => {
                    doc.cursors.moveWordRight(&doc.table, shift);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x24 => {
                    doc.cursors.moveDocStart(self.gpa, shift) catch {};
                    if (leaf) |l| self.ensureCaretVisible(doc, l);
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x23 => {
                    doc.cursors.moveDocEnd(self.gpa, &doc.table, shift) catch {};
                    if (leaf) |l| self.ensureCaretVisible(doc, l);
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x08 => {
                    doc.backspace(self.gpa, true, now) catch {};
                    self.updateWindowTitle();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x2E => {
                    doc.deleteForward(self.gpa, true, now) catch {};
                    self.updateWindowTitle();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                else => {},
            }
        }

        if (!ctrl and !alt) {
            switch (vk) {
                0x1B => { // Escape
                    if (self.active_dialog == .find_replace) {
                        platform.c.sweep_dialog_close();
                        self.active_dialog = .none;
                        doc.search.clear();
                    } else {
                        doc.cursors.collapseToPrimary();
                    }
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x08 => {
                    doc.backspace(self.gpa, false, now) catch {};
                    self.updateWindowTitle();
                    if (leaf) |l| self.ensureCaretVisible(doc, l);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x2E => {
                    if (shift) {
                        if (doc.cutText(self.gpa, now)) |txt| {
                            defer self.gpa.free(txt);
                            platform.writeClipboard(txt);
                            self.updateWindowTitle();
                            platform.c.sweep_window_invalidate();
                        } else |_| {}
                        return true;
                    }
                    doc.deleteForward(self.gpa, false, now) catch {};
                    self.updateWindowTitle();
                    if (leaf) |l| self.ensureCaretVisible(doc, l);
                    self.resetCursorBlink();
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
                    doc.insertNewline(self.gpa, now) catch {};
                    self.updateWindowTitle();
                    if (leaf) |l| self.ensureCaretVisible(doc, l);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x09 => {
                    if (shift) doc.outdentLines(self.gpa, now) catch {} else doc.indentOrTab(self.gpa, now) catch {};
                    self.updateWindowTitle();
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x25 => {
                    doc.cursors.moveLeft(&doc.table, shift);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x27 => {
                    doc.cursors.moveRight(&doc.table, shift);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x26 => {
                    doc.cursors.moveVertical(&doc.table, -1, shift);
                    if (leaf) |l| self.ensureCaretVisible(doc, l);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x28 => {
                    doc.cursors.moveVertical(&doc.table, 1, shift);
                    if (leaf) |l| self.ensureCaretVisible(doc, l);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x24 => {
                    doc.cursors.moveHome(&doc.table, shift);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x23 => {
                    doc.cursors.moveEnd(&doc.table, shift);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x21 => {
                    doc.cursors.moveVertical(&doc.table, -20, shift);
                    if (leaf) |l| self.ensureCaretVisible(doc, l);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                0x22 => {
                    doc.cursors.moveVertical(&doc.table, 20, shift);
                    if (leaf) |l| self.ensureCaretVisible(doc, l);
                    self.resetCursorBlink();
                    platform.c.sweep_window_invalidate();
                    return true;
                },
                else => {},
            }
        }
        return false;
    }

    fn onText(ctx: ?*anyopaque, utf8: [*c]const u8, len: usize) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        if (utf8 == null or len == 0) return;
        const slice = utf8[0..len];

        if (self.sidebar_inline_kind != .none) {
            self.inlineInsertText(slice);
            return;
        }

        if (self.panes.focusedLeaf()) |leaf| {
            if (leaf.kind == .terminal) {
                if (leaf.terminal_id) |tid| {
                    if (self.findTerminal(tid)) |term| term.sendBytes(slice);
                }
                return;
            }
        }

        const doc = self.activeEditorDoc() orelse return;
        doc.insertText(self.gpa, slice, platform.tickMs()) catch return;
        self.updateWindowTitle();
        if (self.panes.focusedLeaf()) |l| self.ensureCaretVisible(doc, l);
        self.resetCursorBlink();
        platform.c.sweep_window_invalidate();
    }

    fn onPaste(ctx: ?*anyopaque, utf8: [*c]const u8, len: usize) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        if (utf8 == null or len == 0) return;
        const slice = utf8[0..len];

        if (self.sidebar_inline_kind != .none) {
            self.inlineInsertText(slice);
            return;
        }

        if (self.panes.focusedLeaf()) |leaf| {
            if (leaf.kind == .terminal) {
                if (leaf.terminal_id) |tid| {
                    if (self.findTerminal(tid)) |term| term.sendBytes(slice);
                }
                return;
            }
        }

        const doc = self.activeEditorDoc() orelse return;
        doc.pasteText(self.gpa, slice, platform.tickMs()) catch return;
        self.updateWindowTitle();
        if (self.panes.focusedLeaf()) |l| self.ensureCaretVisible(doc, l);
        self.resetCursorBlink();
        platform.c.sweep_window_invalidate();
    }

    fn onScroll(ctx: ?*anyopaque, delta_y: i32, _: i32, x: f32, y: f32, mods: u32) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        const notches = @as(f32, @floatFromInt(delta_y)) / 120.0;

        if (self.settings.show_sidebar and self.sidebarRect().contains(x, y)) {
            const extra: usize = if (self.sidebar_inline_kind == .new_file or self.sidebar_inline_kind == .new_folder) 1 else 0;
            const max_s = @max(0.0, @as(f32, @floatFromInt(self.tree.visible_indices.items.len + extra)) * 24.0 - self.sidebarRect().height + 40.0);
            self.sidebar_scroll = std.math.clamp(self.sidebar_scroll - notches * 48.0, 0.0, max_s);
            platform.c.sweep_window_invalidate();
            return;
        }

        if (self.panes.hitTestPane(x, y)) |pid| {
            if (self.panes.findLeaf(pid)) |leaf| {
                if (leaf.kind == .terminal) {
                    if (leaf.terminal_id) |tid| {
                        if (self.findTerminal(tid)) |term| {
                            const rows_delta: c_int = @intFromFloat(-notches * 3.0);
                            if (rows_delta != 0) term.scrollLines(rows_delta);
                            platform.c.sweep_window_invalidate();
                        }
                    }
                    return;
                }
                const doc = (if (leaf.active_doc_id) |id| self.findDoc(id) else null) orelse self.activeEditorDoc() orelse return;
                if ((mods & platform.c.SWEEP_MOD_SHIFT) != 0) {
                    doc.scroll_x = @max(0.0, doc.scroll_x - notches * self.ed_cell_w * 4.0);
                    platform.c.sweep_window_invalidate();
                    return;
                }
                const max_scroll = @max(0.0, @as(f32, @floatFromInt(doc.table.lineCount())) * self.ed_cell_h - self.ed_cell_h * 2.0);
                doc.target_scroll_y = std.math.clamp(doc.target_scroll_y - notches * self.ed_cell_h * 3.5, 0.0, max_scroll);
                platform.c.sweep_window_request_animation_frame();
            }
        }
    }

    fn editorOffsetAt(self: *const App, doc: *const Document, pane: *const PaneSlot, px: f32, py: f32) usize {
        const m = self.settings.metrics();
        const header_h: f32 = if (self.multiplePanesVisible()) m.pane_header_height else 0;
        const total_lines = doc.table.lineCount();
        const digits: f32 = @floatFromInt(digitCount(total_lines));
        const gutter_w: f32 = if (self.settings.show_line_numbers)
            @max(36.0, digits * self.ed_cell_w + m.gutter_padding * 1.5)
        else
            0.0;
        const code_x = pane.bounds.x + gutter_w + m.code_padding_left;
        const rel_y = @max(0.0, py - (pane.bounds.y + header_h + 4.0) + doc.scroll_y);
        const line_idx = @min(@as(usize, @intFromFloat(@floor(rel_y / self.ed_cell_h))), total_lines - 1);
        const rel_x = @max(0.0, px - code_x + doc.scroll_x);
        const col: usize = @intFromFloat(@round(rel_x / self.ed_cell_w));
        return doc.table.lineColToOffset(line_idx, col);
    }

    fn onMouseButton(ctx: ?*anyopaque, btn: u32, down: bool, clicks: u32, x: f32, y: f32, mods: u32) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        const m = self.settings.metrics();

        if (!down) {
            self.dragging_divider_id = null;
            self.dragging_sidebar_edge = false;
            self.selecting_editor = false;
            if (self.pressed_titlebar_btn != null) {
                self.pressed_titlebar_btn = null;
                platform.c.sweep_window_invalidate();
            }
            return;
        }

        // Sidebar right-click context menu
        if (btn == 1 and self.effectiveSidebarWidth() > 10.0 and self.sidebarRect().contains(x, y) and self.tree.root_path != null) {
            if (self.sidebar_inline_kind != .none) self.cancelSidebarInline();
            self.sidebar_focused = true;
            var target_node_opt: ?usize = null;
            var target_path_opt: ?[]const u8 = null;
            var target_is_dir = false;
            var has_target = false;
            const rel_y = y - (m.titlebar_height + 34.0) + self.sidebar_scroll;
            if (rel_y >= 0) {
                const vis_i: usize = @intFromFloat(@floor(rel_y / 24.0));
                if (vis_i < self.tree.visible_indices.items.len) {
                    const node_idx = self.tree.visible_indices.items[vis_i];
                    const node = self.tree.nodes.items[node_idx];
                    self.selected_sidebar_node = node_idx;
                    target_node_opt = node_idx;
                    target_path_opt = node.full_path;
                    target_is_dir = node.is_dir;
                    has_target = true;
                }
            }
            platform.c.sweep_window_invalidate();
            const is_dark = self.settings.activeTheme().is_dark;
            const cmd = platform.c.sweep_sidebar_context_menu(x, y, has_target, target_is_dir, is_dark);
            self.executeSidebarContextAction(cmd, target_node_opt, target_path_opt, target_is_dir);
            return;
        }

        if (btn != 0) return;

        // Clicking outside an active inline input box commits non-empty input or cancels empty input
        if (self.sidebar_inline_kind != .none) {
            var keep_inline = false;
            if (self.sidebarRect().contains(x, y) and y >= m.titlebar_height + 34.0) {
                const rel_y_check = y - (m.titlebar_height + 34.0) + self.sidebar_scroll;
                if (rel_y_check >= 0) {
                    const vis_row: usize = @intFromFloat(@floor(rel_y_check / 24.0));
                    if (self.sidebar_inline_kind == .rename) {
                        if (self.sidebar_inline_target_node) |tn| {
                            if (vis_row < self.tree.visible_indices.items.len and self.tree.visible_indices.items[vis_row] == tn) {
                                keep_inline = true;
                            }
                        }
                    } else if (vis_row == self.sidebar_inline_insert_vis_idx) {
                        keep_inline = true;
                    }
                }
            }
            if (keep_inline) return;
            self.commitSidebarInline();
        }

        // Titlebar hits
        if (y < m.titlebar_height) {
            self.sidebar_focused = false;
            if (x >= 8 and x < 36) {
                self.pressed_titlebar_btn = 0;
                self.executeCommand(.toggle_sidebar);
                return;
            }

            const right_reserved: f32 = 126;
            var tx: f32 = 44;
            const max_tabs_right = @max(self.client_w - right_reserved, tx + 80);
            const raw_w = (max_tabs_right - tx) / @as(f32, @floatFromInt(@max(self.docs.items.len, 1)));
            const tab_w = std.math.clamp(raw_w, 90.0, m.tab_max_width);
            for (self.docs.items) |doc| {
                if (tx + tab_w > max_tabs_right) break;
                if (x >= tx and x < tx + tab_w - 4) {
                    if (x >= tx + tab_w - 26) {
                        self.closeDocById(doc.id, false) catch {};
                    } else {
                        self.assignDocToFocusedEditorPane(doc.id);
                        self.updateWindowTitle();
                        platform.c.sweep_window_invalidate();
                    }
                    return;
                }
                tx += tab_w;
            }
            return;
        }

        // Sidebar edge drag
        const sb_w = self.effectiveSidebarWidth();
        if (self.settings.show_sidebar and sb_w > 10.0 and @abs(x - sb_w) <= 4.0) {
            self.dragging_sidebar_edge = true;
            return;
        }

        // Sidebar clicks (header actions, Open Folder CTA, inline row actions, tree selection)
        if (sb_w > 10.0 and self.sidebarRect().contains(x, y)) {
            self.sidebar_focused = true;
            if (self.tree.root_path == null) {
                if (y >= m.titlebar_height + 16.0 and y <= m.titlebar_height + 44.0) {
                    self.executeCommand(.open_folder);
                }
                return;
            }

            // Header action buttons (New File, New Folder, Collapse All)
            if (y < m.titlebar_height + 32.0) {
                const full_w = @max(m.sidebar_width, 140.0);
                const slide_x = sb_w - full_w;
                const hx0 = slide_x + full_w - 74.0;
                const hx1 = slide_x + full_w - 52.0;
                const hx2 = slide_x + full_w - 30.0;
                if (x >= hx0 and x < hx0 + 20.0) {
                    self.beginSidebarNewFile(null);
                } else if (x >= hx1 and x < hx1 + 20.0) {
                    self.beginSidebarNewFolder(null);
                } else if (x >= hx2 and x < hx2 + 20.0) {
                    self.collapseAllFolders();
                }
                return;
            }

            const rel_y = y - (m.titlebar_height + 34.0) + self.sidebar_scroll;
            if (rel_y >= 0) {
                const raw_row: usize = @intFromFloat(@floor(rel_y / 24.0));
                const inserting = (self.sidebar_inline_kind == .new_file or self.sidebar_inline_kind == .new_folder);
                const vis_i_opt: ?usize = if (inserting) blk: {
                    if (raw_row == self.sidebar_inline_insert_vis_idx) break :blk null;
                    break :blk if (raw_row > self.sidebar_inline_insert_vis_idx) raw_row - 1 else raw_row;
                } else raw_row;
                if (vis_i_opt) |vis_i| {
                    if (vis_i < self.tree.visible_indices.items.len) {
                        const node_idx = self.tree.visible_indices.items[vis_i];
                        const node = self.tree.nodes.items[node_idx];
                        self.selected_sidebar_node = node_idx;

                        // Check inline hover actions on row right edge
                        if (self.hovered_sidebar_row == vis_i) {
                            const full_w = @max(m.sidebar_width, 140.0);
                            const slide_x = sb_w - full_w;
                            const rx_del = slide_x + full_w - 26.0;
                            const rx_ren = rx_del - 20.0;
                            const rx_new = rx_ren - 20.0;
                            if (x >= rx_del and x < rx_del + 18.0) {
                                self.beginSidebarDelete(node.full_path, node.is_dir);
                                return;
                            }
                            if (x >= rx_ren and x < rx_ren + 18.0) {
                                self.beginSidebarInlineRename(node_idx);
                                return;
                            }
                            if (node.is_dir and x >= rx_new and x < rx_new + 18.0) {
                                self.beginSidebarNewFile(node_idx);
                                return;
                            }
                        }

                        if (node.is_dir) {
                            self.last_toggled_dir_idx = node_idx;
                            self.dir_expand_start_ms = platform.tickMs();
                            self.tree.toggleDir(self.gpa, node_idx) catch {};
                            if (platform.c.sweep_animations_enabled()) {
                                platform.c.sweep_window_request_animation_frame();
                            }
                            platform.c.sweep_window_invalidate();
                        } else {
                            self.openFile(node.full_path) catch {};
                        }
                    }
                }
            }
            return;
        }

        self.sidebar_focused = false;

        // Divider drag
        if (self.panes.hitTestDivider(x, y, 4.0)) |bid| {
            self.dragging_divider_id = bid;
            return;
        }

        // Pane click
        if (self.panes.hitTestPane(x, y)) |pid| {
            self.panes.focused_pane_id = pid;
            const leaf = self.panes.findLeaf(pid) orelse return;
            if (leaf.kind == .editor) {
                const doc = (if (leaf.active_doc_id) |id| self.findDoc(id) else null) orelse self.activeEditorDoc() orelse return;
                const off = self.editorOffsetAt(doc, leaf, x, y);
                if (clicks >= 3) {
                    const line_idx = doc.table.offsetToLineCol(off).line;
                    doc.cursors.selectLineAt(self.gpa, &doc.table, line_idx) catch {};
                } else if (clicks == 2) {
                    doc.cursors.selectWordAt(self.gpa, &doc.table, off) catch {};
                } else if ((mods & platform.c.SWEEP_MOD_ALT) != 0) {
                    doc.cursors.addCursor(self.gpa, Selection.caret(off)) catch {};
                } else if ((mods & platform.c.SWEEP_MOD_SHIFT) != 0) {
                    const anchor = doc.cursors.primarySelection().anchor;
                    doc.cursors.setSingle(self.gpa, .{ .anchor = anchor, .head = off }) catch {};
                } else {
                    doc.cursors.setSingle(self.gpa, Selection.caret(off)) catch {};
                    self.selecting_editor = true;
                }
                self.resetCursorBlink();
            }
            platform.c.sweep_window_invalidate();
        }
    }

    fn onMouseMove(ctx: ?*anyopaque, x: f32, y: f32, _: u32) callconv(.c) u32 {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        const m = self.settings.metrics();

        if (self.dragging_sidebar_edge) {
            self.settings.sidebar_width = std.math.clamp(x, 140.0, 480.0);
            self.sidebar_anim_width = self.settings.sidebar_width;
            self.sidebar_anim_active = false;
            self.syncPlatformThemeAndMetrics();
            self.layoutWorkspace();
            platform.c.sweep_window_invalidate();
            return platform.c.SWEEP_CURSOR_SIZE_WE;
        }

        if (self.dragging_divider_id) |bid| {
            if (self.panes.findBranch(bid)) |branch| {
                const wr = self.workspaceRect();
                switch (branch.kind.branch.axis) {
                    .horizontal => branch.kind.branch.ratio = std.math.clamp((x - wr.x) / @max(wr.width, 1.0), 0.15, 0.85),
                    .vertical => branch.kind.branch.ratio = std.math.clamp((y - wr.y) / @max(wr.height, 1.0), 0.15, 0.85),
                }
                self.layoutWorkspace();
                platform.c.sweep_window_invalidate();
                return if (branch.kind.branch.axis == .horizontal) platform.c.SWEEP_CURSOR_SIZE_WE else platform.c.SWEEP_CURSOR_SIZE_NS;
            }
        }

        if (self.selecting_editor) {
            if (self.panes.focusedLeaf()) |leaf| {
                if (leaf.kind == .editor) {
                    const doc = (if (leaf.active_doc_id) |id| self.findDoc(id) else null) orelse self.activeEditorDoc() orelse return platform.c.SWEEP_CURSOR_IBEAM;
                    const off = self.editorOffsetAt(doc, leaf, x, y);
                    const anchor = doc.cursors.primarySelection().anchor;
                    doc.cursors.setSingle(self.gpa, .{ .anchor = anchor, .head = off }) catch {};
                    platform.c.sweep_window_invalidate();
                }
            }
            return platform.c.SWEEP_CURSOR_IBEAM;
        }

        // Hover updates (titlebar buttons, tabs, sidebar header/rows & inline row actions)
        var new_tab: ?usize = null;
        var new_tb_btn: ?u8 = null;
        if (y < m.titlebar_height) {
            if (x >= 8 and x < 36) {
                new_tb_btn = 0;
            } else {
                const right_reserved: f32 = 126;
                var tx: f32 = 44;
                const max_tabs_right = @max(self.client_w - right_reserved, tx + 80);
                const raw_w = (max_tabs_right - tx) / @as(f32, @floatFromInt(@max(self.docs.items.len, 1)));
                const tab_w = std.math.clamp(raw_w, 90.0, m.tab_max_width);
                for (self.docs.items, 0..) |_, idx| {
                    if (tx + tab_w > max_tabs_right) break;
                    if (x >= tx and x < tx + tab_w - 4) {
                        new_tab = idx;
                        break;
                    }
                    tx += tab_w;
                }
            }
        }

        var new_sb_row: ?usize = null;
        var new_sb_action: ?u8 = null;
        const sb_w = self.effectiveSidebarWidth();
        if (sb_w > 10.0 and self.sidebarRect().contains(x, y)) {
            const full_w = @max(m.sidebar_width, 140.0);
            const slide_x = sb_w - full_w;
            if (self.tree.root_path == null) {
                if (y >= m.titlebar_height + 16.0 and y <= m.titlebar_height + 44.0) {
                    new_sb_action = 0;
                }
            } else if (y < m.titlebar_height + 32.0) {
                const hx0 = slide_x + full_w - 74.0;
                const hx1 = slide_x + full_w - 52.0;
                const hx2 = slide_x + full_w - 30.0;
                if (x >= hx0 and x < hx0 + 20.0) new_sb_action = 0 else if (x >= hx1 and x < hx1 + 20.0) new_sb_action = 1 else if (x >= hx2 and x < hx2 + 20.0) new_sb_action = 2;
            } else {
                const rel_y = y - (m.titlebar_height + 34.0) + self.sidebar_scroll;
                if (rel_y >= 0) {
                    const raw_row: usize = @intFromFloat(@floor(rel_y / 24.0));
                    const inserting = (self.sidebar_inline_kind == .new_file or self.sidebar_inline_kind == .new_folder);
                    const vis_i_opt: ?usize = if (inserting) blk: {
                        if (raw_row == self.sidebar_inline_insert_vis_idx) break :blk null;
                        break :blk if (raw_row > self.sidebar_inline_insert_vis_idx) raw_row - 1 else raw_row;
                    } else raw_row;
                    if (vis_i_opt) |vis_i| {
                        if (vis_i < self.tree.visible_indices.items.len) {
                            new_sb_row = vis_i;
                            const node = self.tree.nodes.items[self.tree.visible_indices.items[vis_i]];
                            const rx_del = slide_x + full_w - 26.0;
                            const rx_ren = rx_del - 20.0;
                            const rx_new = rx_ren - 20.0;
                            if (x >= rx_del and x < rx_del + 18.0) new_sb_action = 5 else if (x >= rx_ren and x < rx_ren + 18.0) new_sb_action = 4 else if (node.is_dir and x >= rx_new and x < rx_new + 18.0) new_sb_action = 3;
                        }
                    }
                }
            }
        }

        var hover_dirty = false;
        if (new_tb_btn != self.hovered_titlebar_btn) {
            self.hovered_titlebar_btn = new_tb_btn;
            hover_dirty = true;
        }
        if (new_tab != self.hovered_tab) {
            self.hovered_tab = new_tab;
            self.tab_hover_alpha = if (new_tab != null and platform.c.sweep_animations_enabled()) 0.25 else if (new_tab != null) 1.0 else 0.0;
            self.tab_hover_last_ms = platform.tickMs();
            if (new_tab != null and platform.c.sweep_animations_enabled()) {
                platform.c.sweep_window_request_animation_frame();
            }
            hover_dirty = true;
        }
        if (new_sb_row != self.hovered_sidebar_row) {
            self.hovered_sidebar_row = new_sb_row;
            self.sidebar_hover_alpha = if (new_sb_row != null and platform.c.sweep_animations_enabled()) 0.25 else if (new_sb_row != null) 1.0 else 0.0;
            self.sidebar_hover_last_ms = platform.tickMs();
            if (new_sb_row != null and platform.c.sweep_animations_enabled()) {
                platform.c.sweep_window_request_animation_frame();
            }
            hover_dirty = true;
        }
        if (new_sb_action != self.hovered_sidebar_action) {
            self.hovered_sidebar_action = new_sb_action;
            hover_dirty = true;
        }
        if (hover_dirty) platform.c.sweep_window_invalidate();

        if (self.settings.show_sidebar and sb_w > 10.0 and @abs(x - sb_w) <= 4.0 and y >= m.titlebar_height) {
            return platform.c.SWEEP_CURSOR_SIZE_WE;
        }

        if (self.panes.hitTestDivider(x, y, 4.0)) |bid| {
            if (self.panes.findBranch(bid)) |branch| {
                return if (branch.kind.branch.axis == .horizontal) platform.c.SWEEP_CURSOR_SIZE_WE else platform.c.SWEEP_CURSOR_SIZE_NS;
            }
        }

        if (self.panes.hitTestPane(x, y)) |pid| {
            if (self.panes.findLeaf(pid)) |leaf| {
                if (leaf.kind == .editor and y >= leaf.bounds.y + (if (self.multiplePanesVisible()) m.pane_header_height else 0)) {
                    return platform.c.SWEEP_CURSOR_IBEAM;
                }
            }
        }
        return platform.c.SWEEP_CURSOR_ARROW;
    }

    fn onDropFile(ctx: ?*anyopaque, path_utf8: [*c]const u8, len: usize) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        if (path_utf8 == null or len == 0) return;
        const p = path_utf8[0..len];
        if (platform.c.sweep_path_is_dir(p.ptr, p.len)) {
            self.openFolder(p) catch {};
        } else {
            self.openFile(p) catch {};
        }
    }

    fn onPtyOutput(ctx: ?*anyopaque, token: u32, bytes: [*c]const u8, len: usize) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        if (bytes == null or len == 0) return;
        for (self.terminals.items) |term| {
            if (term.token == token) {
                term.feedOutput(bytes[0..len]);
                platform.c.sweep_window_invalidate();
                return;
            }
        }
    }

    fn onPtyExited(ctx: ?*anyopaque, token: u32, exit_code: u32) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        for (self.terminals.items) |term| {
            if (term.token == token) {
                term.exited = true;
                term.exit_code = exit_code;
                platform.c.sweep_window_invalidate();
                return;
            }
        }
    }

    fn onTick(ctx: ?*anyopaque) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        const now = platform.tickMs();
        var any_anim = false;
        for (self.docs.items) |doc| {
            const diff = doc.target_scroll_y - doc.scroll_y;
            if (@abs(diff) > 0.35) {
                doc.scroll_y += diff * 0.35;
                any_anim = true;
            } else {
                doc.scroll_y = doc.target_scroll_y;
            }
        }
        if (self.sidebar_anim_active) {
            const t = @as(f32, @floatFromInt(now - self.sidebar_anim_start_ms)) / 170.0;
            if (t >= 1.0) {
                self.sidebar_anim_width = self.sidebar_anim_to;
                self.sidebar_anim_active = false;
                self.layoutWorkspaceImpl(true);
            } else {
                const e = easeOutCubic(t);
                self.sidebar_anim_width = self.sidebar_anim_from + (self.sidebar_anim_to - self.sidebar_anim_from) * e;
                self.layoutWorkspaceImpl(false);
                any_anim = true;
            }
        }
        if (self.hovered_tab != null and self.tab_hover_alpha < 1.0) {
            const dt = @as(f32, @floatFromInt(@max(1, now - self.tab_hover_last_ms))) / 120.0;
            self.tab_hover_last_ms = now;
            self.tab_hover_alpha = @min(1.0, self.tab_hover_alpha + dt);
            if (self.tab_hover_alpha < 1.0) any_anim = true;
        }
        if (self.hovered_sidebar_row != null and self.sidebar_hover_alpha < 1.0) {
            const dt = @as(f32, @floatFromInt(@max(1, now - self.sidebar_hover_last_ms))) / 120.0;
            self.sidebar_hover_last_ms = now;
            self.sidebar_hover_alpha = @min(1.0, self.sidebar_hover_alpha + dt);
            if (self.sidebar_hover_alpha < 1.0) any_anim = true;
        }
        if (self.last_toggled_dir_idx != null) {
            if (now - self.dir_expand_start_ms < 140) {
                any_anim = true;
            } else {
                self.last_toggled_dir_idx = null;
            }
        }
        if (any_anim) platform.c.sweep_window_request_animation_frame();
    }

    fn onCursorWake(ctx: ?*anyopaque) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        if (self.settings.cursor_blink) {
            self.cursor_visible = !self.cursor_visible;
            platform.c.sweep_window_schedule_cursor_wake(530);
            platform.c.sweep_window_invalidate();
        } else {
            self.cursor_visible = true;
        }
    }

    fn onCloseRequested(ctx: ?*anyopaque) callconv(.c) bool {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        for (self.docs.items) |doc| {
            if (doc.isDirty()) {
                self.pending_close_doc_id = doc.id;
                self.pending_quit_after_close = true;
                self.openConfirmCloseDialog(doc.display_name);
                return false;
            }
        }
        return true;
    }

    fn onDialogEvent(
        ctx: ?*anyopaque,
        ev: u32,
        value: u32,
        text_ptr: [*c]const u8,
        len: usize,
        text2_ptr: [*c]const u8,
        len2: usize,
        us: platform.UserSettings,
    ) callconv(.c) void {
        const self: *App = @ptrCast(@alignCast(ctx.?));
        const t1 = if (text_ptr != null and len > 0) text_ptr[0..len] else "";
        const t2 = if (text2_ptr != null and len2 > 0) text2_ptr[0..len2] else "";

        switch (ev) {
            platform.c.SWEEP_DIALOG_EV_CANCEL => {
                if (self.active_dialog == .theme_studio) {
                    self.settings.theme_index = self.theme_before_studio;
                    self.syncPlatformThemeAndMetrics();
                } else if (self.active_dialog == .find_replace) {
                    if (self.activeEditorDoc()) |d| d.search.clear();
                }
                self.pending_close_doc_id = null;
                self.pending_quit_after_close = false;
                self.active_dialog = .none;
                platform.c.sweep_window_invalidate();
            },
            platform.c.SWEEP_DIALOG_EV_QUERY => {
                if (self.active_dialog == .command_palette) {
                    self.filterCommandPaletteItems(t1) catch {};
                    platform.c.sweep_dialog_update_items(
                        if (self.dialog_items.items.len > 0) self.dialog_items.items.ptr else null,
                        self.dialog_items.items.len,
                        0,
                    );
                } else if (self.active_dialog == .quick_open) {
                    self.filterQuickOpenItems(t1) catch {};
                    platform.c.sweep_dialog_update_items(
                        if (self.dialog_items.items.len > 0) self.dialog_items.items.ptr else null,
                        self.dialog_items.items.len,
                        0,
                    );
                } else if (self.active_dialog == .find_replace) {
                    self.search_query.clearRetainingCapacity();
                    self.search_query.appendSlice(self.gpa, t1) catch {};
                    if (self.activeEditorDoc()) |doc| {
                        doc.search.setQuery(self.gpa, t1) catch {};
                        doc.search.findAll(self.gpa, &doc.table, doc.cursors.primarySelection().start()) catch {};
                        const cur: u32 = if (doc.search.active_match) |idx| @intCast(idx + 1) else 0;
                        platform.c.sweep_dialog_update_match_status(cur, @intCast(doc.search.matches.items.len));
                        platform.c.sweep_window_invalidate();
                    }
                }
            },
            platform.c.SWEEP_DIALOG_EV_PREVIEW => {
                if (self.active_dialog == .theme_studio) {
                    self.settings.theme_index = value;
                    self.syncPlatformThemeAndMetrics();
                    platform.c.sweep_window_invalidate();
                }
            },
            platform.c.SWEEP_DIALOG_EV_CHOOSE => {
                const dlg = self.active_dialog;
                self.active_dialog = .none;
                switch (dlg) {
                    .command_palette => {
                        const cmd: CommandId = @fromBackingInt(@intCast(value));
                        self.executeCommand(cmd);
                    },
                    .quick_open => {
                        if (value < self.tree.nodes.items.len) {
                            const node = self.tree.nodes.items[value];
                            self.openFile(node.full_path) catch {};
                            const parsed = fuzzy.splitPathAndLine(t1);
                            if (parsed.line) |ln| {
                                if (self.activeEditorDoc()) |doc| {
                                    const off = doc.table.lineColToOffset(ln -| 1, 0);
                                    doc.cursors.setSingle(self.gpa, Selection.caret(off)) catch {};
                                    if (self.panes.focusedLeaf()) |l| self.ensureCaretVisible(doc, l);
                                }
                            }
                        }
                    },
                    .goto_line => {
                        if (self.activeEditorDoc()) |doc| {
                            var it = std.mem.splitScalar(u8, std.mem.trim(u8, t1, " \t"), ':');
                            if (it.next()) |line_s| {
                                if (std.fmt.parseInt(usize, line_s, 10)) |ln| {
                                    const col: usize = if (it.next()) |cs| (std.fmt.parseInt(usize, cs, 10) catch 1) -| 1 else 0;
                                    const off = doc.table.lineColToOffset(ln -| 1, col);
                                    doc.cursors.setSingle(self.gpa, Selection.caret(off)) catch {};
                                    if (self.panes.focusedLeaf()) |l| self.ensureCaretVisible(doc, l);
                                    self.resetCursorBlink();
                                } else |_| {}
                            }
                        }
                    },
                    .theme_studio => {
                        self.settings.theme_index = value;
                        self.syncPlatformThemeAndMetrics();
                    },
                    .sidebar_new_file => {
                        const rel = std.mem.trim(u8, t1, " \t\r\n");
                        if (rel.len > 0 and self.sidebar_target_path.items.len > 0) {
                            if (std.fs.path.join(self.gpa, &.{ self.sidebar_target_path.items, rel })) |full| {
                                defer self.gpa.free(full);
                                if (std.fs.path.dirname(full)) |parent_dir| {
                                    _ = platform.c.sweep_create_dir(parent_dir.ptr, parent_dir.len);
                                }
                                platform.writeFile(full, "") catch |err| {
                                    self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Create Failed", @errorName(err));
                                    return;
                                };
                                var expand_rel: ?[]const u8 = null;
                                if (self.tree.root_path) |root| {
                                    if (full.len > root.len + 1) {
                                        expand_rel = std.fs.path.dirname(full[root.len + 1 ..]);
                                    }
                                }
                                self.refreshFileTree(expand_rel) catch {};
                                self.openFile(full) catch {};
                                self.showToast(platform.c.SWEEP_NOTICE_SUCCESS, "Created File", baseName(full));
                            } else |_| {}
                        }
                    },
                    .sidebar_new_folder => {
                        const rel = std.mem.trim(u8, t1, " \t\r\n");
                        if (rel.len > 0 and self.sidebar_target_path.items.len > 0) {
                            if (std.fs.path.join(self.gpa, &.{ self.sidebar_target_path.items, rel })) |full| {
                                defer self.gpa.free(full);
                                if (platform.c.sweep_create_dir(full.ptr, full.len)) {
                                    var expand_rel: ?[]const u8 = null;
                                    if (self.tree.root_path) |root| {
                                        if (full.len > root.len + 1) {
                                            expand_rel = full[root.len + 1 ..];
                                        }
                                    }
                                    self.refreshFileTree(expand_rel) catch {};
                                    self.showToast(platform.c.SWEEP_NOTICE_SUCCESS, "Created Folder", baseName(full));
                                } else {
                                    self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Create Folder Failed", rel);
                                }
                            } else |_| {}
                        }
                    },
                    .sidebar_rename => {
                        const new_name = std.mem.trim(u8, t1, " \t\r\n");
                        const old_path = self.sidebar_target_path.items;
                        if (new_name.len > 0 and old_path.len > 0 and !std.mem.eql(u8, new_name, baseName(old_path))) {
                            const parent = std.fs.path.dirname(old_path) orelse "";
                            const new_path_res = if (parent.len > 0)
                                std.fs.path.join(self.gpa, &.{ parent, new_name })
                            else
                                self.gpa.dupe(u8, new_name);
                            if (new_path_res) |new_path| {
                                defer self.gpa.free(new_path);
                                if (platform.c.sweep_rename_path(old_path.ptr, old_path.len, new_path.ptr, new_path.len)) {
                                    for (self.docs.items) |d| {
                                        if (d.path) |dp| {
                                            if (std.ascii.eqlIgnoreCase(dp, old_path)) {
                                                d.setFilePath(self.gpa, new_path) catch {};
                                            } else if (self.sidebar_target_is_dir and dp.len > old_path.len and (dp[old_path.len] == '\\' or dp[old_path.len] == '/') and std.ascii.eqlIgnoreCase(dp[0..old_path.len], old_path)) {
                                                if (std.fmt.allocPrint(self.gpa, "{s}{s}", .{ new_path, dp[old_path.len..] })) |updated| {
                                                    defer self.gpa.free(updated);
                                                    d.setFilePath(self.gpa, updated) catch {};
                                                } else |_| {}
                                            }
                                        }
                                    }
                                    self.updateWindowTitle();
                                    self.refreshFileTree(null) catch {};
                                    self.showToast(platform.c.SWEEP_NOTICE_SUCCESS, "Renamed", new_name);
                                } else {
                                    self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Rename Failed", new_name);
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
                const font_changed = !std.mem.eql(u8, new_fam, self.settings.fontFamilySlice()) or
                    us.editor_font_size != self.settings.editor_font_size or
                    us.terminal_font_size != self.settings.terminal_font_size;

                self.settings.theme_index = us.theme_index;
                self.settings.ui_density = @fromBackingInt(@intCast(us.ui_density));
                self.settings.editor_font_size = @intCast(std.math.clamp(us.editor_font_size, 9, 32));
                self.settings.terminal_font_size = @intCast(std.math.clamp(us.terminal_font_size, 9, 32));
                self.settings.tab_size = @intCast(std.math.clamp(us.tab_size, 2, 8));
                self.settings.insert_spaces = us.insert_spaces;
                self.settings.show_line_numbers = us.show_line_numbers;
                self.settings.highlight_active_line = us.highlight_active_line;
                const sidebar_changed = self.settings.show_sidebar != us.show_sidebar;
                self.settings.cursor_blink = us.cursor_blink;
                self.settings.show_sidebar = us.show_sidebar;
                self.settings.show_minimap = us.show_minimap;
                self.settings.setFontFamily(new_fam);

                if (sidebar_changed) {
                    self.sidebar_anim_width = if (us.show_sidebar) self.settings.sidebar_width else 0;
                    self.sidebar_anim_active = false;
                }

                for (self.docs.items) |d| {
                    d.tab_size = self.settings.tab_size;
                    d.insert_spaces = self.settings.insert_spaces;
                }
                self.syncPlatformThemeAndMetrics();
                if (font_changed) self.applyFontSettings() else self.layoutWorkspace();
                self.resetCursorBlink();
                platform.c.sweep_window_invalidate();
            },
            platform.c.SWEEP_DIALOG_EV_FIND_NEXT,
            platform.c.SWEEP_DIALOG_EV_FIND_PREV,
            platform.c.SWEEP_DIALOG_EV_FIND_OPTIONS,
            => {
                const doc = self.activeEditorDoc() orelse return;
                if (ev == platform.c.SWEEP_DIALOG_EV_FIND_OPTIONS) {
                    doc.search.options.case_sensitive = (value != 0);
                }
                doc.search.setQuery(self.gpa, t1) catch {};
                doc.search.findAll(self.gpa, &doc.table, doc.cursors.primarySelection().head) catch {};
                const match_opt = if (ev == platform.c.SWEEP_DIALOG_EV_FIND_PREV)
                    doc.search.prevMatch()
                else if (ev == platform.c.SWEEP_DIALOG_EV_FIND_NEXT)
                    doc.search.nextMatch()
                else if (doc.search.active_match) |idx|
                    doc.search.matches.items[idx]
                else
                    null;

                if (match_opt) |mr| {
                    doc.cursors.setSingle(self.gpa, .{ .anchor = mr.start, .head = mr.end }) catch {};
                    if (self.panes.focusedLeaf()) |l| self.ensureCaretVisible(doc, l);
                }
                const cur: u32 = if (doc.search.active_match) |idx| @intCast(idx + 1) else 0;
                platform.c.sweep_dialog_update_match_status(cur, @intCast(doc.search.matches.items.len));
                platform.c.sweep_window_invalidate();
            },
            platform.c.SWEEP_DIALOG_EV_REPLACE, platform.c.SWEEP_DIALOG_EV_REPLACE_ALL => {
                const doc = self.activeEditorDoc() orelse return;
                self.replace_query.clearRetainingCapacity();
                self.replace_query.appendSlice(self.gpa, t2) catch {};
                doc.search.setQuery(self.gpa, t1) catch {};
                if (doc.search.matches.items.len == 0) {
                    doc.search.findAll(self.gpa, &doc.table, 0) catch {};
                }
                const now = platform.tickMs();
                if (ev == platform.c.SWEEP_DIALOG_EV_REPLACE) {
                    _ = doc.replaceCurrent(self.gpa, t2, now) catch false;
                } else {
                    _ = doc.replaceAll(self.gpa, t2, now) catch 0;
                }
                const cur: u32 = if (doc.search.active_match) |idx| @intCast(idx + 1) else 0;
                platform.c.sweep_dialog_update_match_status(cur, @intCast(doc.search.matches.items.len));
                self.updateWindowTitle();
                platform.c.sweep_window_invalidate();
            },
            platform.c.SWEEP_DIALOG_EV_SAVE_CLOSE, platform.c.SWEEP_DIALOG_EV_DISCARD_CLOSE => {
                const was_delete = self.active_dialog == .sidebar_confirm_delete;
                self.active_dialog = .none;
                if (was_delete and ev == platform.c.SWEEP_DIALOG_EV_SAVE_CLOSE) {
                    const target = self.sidebar_target_path.items;
                    if (target.len > 0) {
                        if (platform.c.sweep_delete_path(target.ptr, target.len)) {
                            var i: usize = self.docs.items.len;
                            while (i > 0) {
                                i -= 1;
                                const d = self.docs.items[i];
                                if (d.path) |dp| {
                                    const match = std.ascii.eqlIgnoreCase(dp, target) or
                                        (self.sidebar_target_is_dir and dp.len > target.len and (dp[target.len] == '\\' or dp[target.len] == '/') and std.ascii.eqlIgnoreCase(dp[0..target.len], target));
                                    if (match) {
                                        self.closeDocById(d.id, true) catch {};
                                    }
                                }
                            }
                            self.refreshFileTree(null) catch {};
                            self.showToast(platform.c.SWEEP_NOTICE_SUCCESS, "Deleted", baseName(target));
                        } else {
                            self.showToast(platform.c.SWEEP_NOTICE_ERROR, "Delete Failed", baseName(target));
                        }
                    }
                    platform.c.sweep_window_invalidate();
                    return;
                }
                if (self.pending_close_doc_id) |did| {
                    self.pending_close_doc_id = null;
                    if (ev == platform.c.SWEEP_DIALOG_EV_SAVE_CLOSE) {
                        if (self.findDoc(did)) |doc| {
                            if (!(self.saveDocument(doc, false) catch false)) {
                                self.pending_quit_after_close = false;
                                return;
                            }
                        }
                    }
                    self.closeDocById(did, true) catch {};
                }
                if (self.pending_quit_after_close) {
                    self.pending_quit_after_close = false;
                    platform.c.sweep_window_close();
                }
            },
            else => {},
        }
    }
};

fn baseName(path: []const u8) []const u8 {
    var i = path.len;
    while (i > 0) : (i -= 1) {
        if (path[i - 1] == '/' or path[i - 1] == '\\') return path[i..];
    }
    return path;
}

fn digitCount(n_in: usize) usize {
    var n = n_in;
    var count: usize = 1;
    while (n >= 10) : (n /= 10) count += 1;
    return count;
}

fn utf8DisplayCols(slice: []const u8) usize {
    var cols: usize = 0;
    for (slice) |b| {
        if ((b & 0xC0) != 0x80) cols += 1;
    }
    return cols;
}
