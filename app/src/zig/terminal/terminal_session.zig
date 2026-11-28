const std = @import("std");
const ghostty = @import("ghostty_api.zig");
const platform = @import("../windows/platform.zig");
const theme = @import("../workspace/theme.zig");
const Profile = @import("shell_profile.zig").Profile;
const web_link = @import("web_link.zig");

const c = ghostty.c;
const check = ghostty.checkResult;

pub const Cell = struct {
    fg: u32,
    bg: u32,
    utf8_inline: [4]u8 = .{ 0, 0, 0, 0 },
    grapheme_offset: u32 = 0,
    text_len: u8 = 0,
    wide: u8 = 0, // 0=narrow, 1=wide, 2=tail
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    hyperlink: bool = false,
};

pub const Link = struct {
    cells: web_link.Range, // Half-open, in viewport row-major order.
    uri_len: usize,
};

pub const CursorInfo = struct {
    col: u16 = 0,
    row: u16 = 0,
    visible: bool = false,
    style: u32 = 0, // 0=bar, 1=block, 2=underline, 3=hollow
};

pub const Grid = struct {
    cols: u16,
    rows: u16,
    cell_w_px: u32,
    cell_h_px: u32,
};

pub const TerminalSession = struct {
    id: u32,
    pane_id: ?u32,
    token: u32,
    api: *const ghostty.Api,
    handle: std.meta.Child(c.GhosttyTerminal),
    render_state: std.meta.Child(c.GhosttyRenderState),
    row_iterator: std.meta.Child(c.GhosttyRenderStateRowIterator),
    row_cells: std.meta.Child(c.GhosttyRenderStateRowCells),
    key_encoder: std.meta.Child(c.GhosttyKeyEncoder),
    key_event: std.meta.Child(c.GhosttyKeyEvent),
    pty: ?*platform.Pty,
    grid: Grid,
    starting: bool,
    exited: bool,
    exit_code: u32,
    cells: std.ArrayList(Cell),
    row_wraps: std.ArrayList(bool) = .empty,
    viewport_revision: u64 = 0,
    wheel_rows: @import("wheel_rows.zig") = .{},
    graphemes: std.ArrayList(u8),
    snapshot_cols: u16 = 0,
    snapshot_rows: u16 = 0,
    force_full_snapshot: bool = true,
    cursor: CursorInfo,
    default_fg: u32,
    default_bg: u32,
    dirty: bool,
    profile: Profile,

    pub fn init(
        id: u32,
        pane_id: ?u32,
        token: u32,
        api: *const ghostty.Api,
        grid: Grid,
        profile: Profile,
        cwd: ?[]const u8,
        active_theme: theme.Theme,
    ) !TerminalSession {
        var sess = try initEmulator(id, pane_id, token, api, grid, profile, active_theme);
        errdefer sess.deinitEmulator();

        var pty_ptr: ?*platform.Pty = null;
        const cwd_bytes: [*c]const u8 = if (cwd) |d| (if (d.len > 0) d.ptr else null) else null;
        const cwd_len: usize = if (cwd) |d| d.len else 0;
        const open_err = switch (profile) {
            .builtin => |builtin| platform.c.sweep_pty_open(token, grid.cols, grid.rows, @backingInt(builtin), platform.text(""), platform.text(""), cwd_bytes, cwd_len, &pty_ptr),
            .custom => |shell| platform.c.sweep_pty_open(token, grid.cols, grid.rows, platform.c.SWEEP_SHELL_AUTO, platform.text(shell.executable), platform.text(shell.args), cwd_bytes, cwd_len, &pty_ptr),
        };
        if (open_err != 0) return error.PtyOpenFailed;
        errdefer if (pty_ptr) |p| platform.c.sweep_pty_close(p);
        // ConPTY asks for device attributes during startup. Route all VT replies
        // back to the input pipe, not just keystrokes.
        try check(api.terminal_set(sess.handle, c.GHOSTTY_TERMINAL_OPT_USERDATA, pty_ptr));
        const write_pty: c.GhosttyTerminalWritePtyFn = &onWritePty;
        try check(api.terminal_set(sess.handle, c.GHOSTTY_TERMINAL_OPT_WRITE_PTY, @ptrCast(write_pty.?)));
        sess.pty = pty_ptr;
        sess.starting = true;
        return sess;
    }

    fn initEmulator(
        id: u32,
        pane_id: ?u32,
        token: u32,
        api: *const ghostty.Api,
        grid: Grid,
        profile: Profile,
        active_theme: theme.Theme,
    ) !TerminalSession {
        var term_handle: c.GhosttyTerminal = null;
        try check(api.terminal_new(null, &term_handle, grid.cols, grid.rows));
        const handle = term_handle orelse return error.TerminalNullHandle;
        errdefer api.terminal_free(handle);
        // Equal dimensions do not reflow cells; this initializes pixel size reports.
        try check(api.terminal_resize(handle, grid.cols, grid.rows, grid.cell_w_px, grid.cell_h_px));

        var rs: c.GhosttyRenderState = null;
        try check(api.render_state_new(null, &rs));
        const render_state = rs orelse return error.TerminalNullHandle;
        errdefer api.render_state_free(render_state);

        var ri: c.GhosttyRenderStateRowIterator = null;
        try check(api.render_state_row_iterator_new(null, &ri));
        const row_iterator = ri orelse return error.TerminalNullHandle;
        errdefer api.render_state_row_iterator_free(row_iterator);

        var rc: c.GhosttyRenderStateRowCells = null;
        try check(api.render_state_row_cells_new(null, &rc));
        const row_cells = rc orelse return error.TerminalNullHandle;
        errdefer api.render_state_row_cells_free(row_cells);

        var ke: c.GhosttyKeyEncoder = null;
        try check(api.key_encoder_new(null, &ke));
        const key_encoder = ke orelse return error.TerminalNullHandle;
        errdefer api.key_encoder_free(key_encoder);

        var kev: c.GhosttyKeyEvent = null;
        try check(api.key_event_new(null, &kev));
        const key_event = kev orelse return error.TerminalNullHandle;
        errdefer api.key_event_free(key_event);

        var sess = TerminalSession{
            .id = id,
            .pane_id = pane_id,
            .token = token,
            .api = api,
            .handle = handle,
            .render_state = render_state,
            .row_iterator = row_iterator,
            .row_cells = row_cells,
            .key_encoder = key_encoder,
            .key_event = key_event,
            .pty = null,
            .grid = grid,
            .starting = false,
            .exited = false,
            .exit_code = 0,
            .cells = .empty,
            .graphemes = .empty,
            .cursor = .{},
            .default_fg = active_theme.foreground,
            .default_bg = active_theme.background,
            .dirty = true,
            .profile = profile,
        };
        sess.applyTheme(active_theme);
        return sess;
    }

    fn onWritePty(_: c.GhosttyTerminal, userdata: ?*anyopaque, bytes: [*c]const u8, len: usize) callconv(.c) void {
        const pty: *platform.Pty = @ptrCast(userdata orelse return);
        _ = platform.c.sweep_pty_write(pty, bytes, len);
    }

    pub fn deinit(self: *TerminalSession, gpa: std.mem.Allocator) void {
        if (self.pty) |p| {
            platform.c.sweep_pty_close(p);
            self.pty = null;
        }
        self.deinitEmulator();
        self.cells.deinit(gpa);
        self.row_wraps.deinit(gpa);
        self.graphemes.deinit(gpa);
        self.* = undefined;
    }

    fn deinitEmulator(self: *TerminalSession) void {
        self.api.key_event_free(self.key_event);
        self.api.key_encoder_free(self.key_encoder);
        self.api.render_state_row_cells_free(self.row_cells);
        self.api.render_state_row_iterator_free(self.row_iterator);
        self.api.render_state_free(self.render_state);
        self.api.terminal_free(self.handle);
    }

    pub fn applyTheme(self: *TerminalSession, t: theme.Theme) void {
        self.default_fg = t.foreground;
        self.default_bg = t.background;
        const fg = toRgb(t.foreground);
        const bg = toRgb(t.background);
        const cur = toRgb(t.cursor);
        var palette: [256]c.GhosttyColorRgb = @splat(.{ .r = 0, .g = 0, .b = 0 });
        for (t.ansi, 0..) |col, i| palette[i] = toRgb(col);
        self.api.color_palette_generate(&palette, null, &bg, &fg, false, &palette);
        _ = self.api.terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &fg);
        _ = self.api.terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &bg);
        _ = self.api.terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &cur);
        _ = self.api.terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, &palette);
        self.force_full_snapshot = true;
        self.dirty = true;
    }

    pub fn resize(self: *TerminalSession, grid: Grid) void {
        if (std.meta.eql(self.grid, grid)) return;
        const size_changed = self.grid.cols != grid.cols or self.grid.rows != grid.rows;
        if (self.api.terminal_resize(self.handle, grid.cols, grid.rows, grid.cell_w_px, grid.cell_h_px) != c.GHOSTTY_SUCCESS) return;
        self.grid = grid;
        self.viewport_revision +%= 1;
        if (size_changed) {
            if (self.pty) |pty| _ = platform.c.sweep_pty_resize(pty, grid.cols, grid.rows);
            self.force_full_snapshot = true;
        }
        self.dirty = true;
    }

    pub fn feedOutput(self: *TerminalSession, bytes: []const u8) void {
        if (bytes.len == 0) return;
        self.api.terminal_vt_write(self.handle, bytes.ptr, bytes.len);
        self.viewport_revision +%= 1;
        self.dirty = true;
    }

    pub fn sendBytes(self: *TerminalSession, bytes: []const u8) void {
        if (self.exited or bytes.len == 0) return;
        if (self.pty) |p| {
            _ = platform.c.sweep_pty_write(p, bytes.ptr, bytes.len);
        }
    }

    pub fn scrollWheel(self: *TerminalSession, delta: i32) bool {
        const rows = self.wheel_rows.consume(delta);
        if (rows == 0) return false;
        self.scrollLines(rows);
        return true;
    }

    fn scrollLines(self: *TerminalSession, delta_rows: c_int) void {
        const behav: c.GhosttyTerminalScrollViewport = .{
            .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA,
            .value = .{ .delta = delta_rows },
        };
        _ = self.api.terminal_scroll_viewport(self.handle, behav);
        self.viewport_revision +%= 1;
        self.dirty = true;
    }

    pub fn sendKey(self: *TerminalSession, vk: u32, mods: u32, down: bool) bool {
        if (!down or self.exited) return false;
        const is_ctrl = (mods & platform.c.SWEEP_MOD_CTRL) != 0;
        const is_alt = (mods & platform.c.SWEEP_MOD_ALT) != 0;
        const is_shift = (mods & platform.c.SWEEP_MOD_SHIFT) != 0;

        // Direct Ctrl+A..Z control byte handling for instant responsiveness.
        if (is_ctrl and !is_alt and !is_shift and vk >= 'A' and vk <= 'Z') {
            const ctrl_byte = [1]u8{@intCast(vk - 'A' + 1)};
            self.sendBytes(&ctrl_byte);
            return true;
        }
        if (vk == 0x1B) { // Escape
            self.sendBytes("\x1b");
            return true;
        }

        const gkey = mapVirtualKey(vk) orelse return false;
        // Let WM_CHAR handle ordinary printable typing without Ctrl/Alt.
        if (isPrintableVk(vk) and !is_ctrl and !is_alt) return false;

        _ = self.api.key_encoder_set_from_terminal(self.key_encoder, self.handle);
        _ = self.api.key_event_set_action(self.key_event, c.GHOSTTY_KEY_ACTION_PRESS);
        _ = self.api.key_event_set_key(self.key_event, gkey);
        var gmods: c.GhosttyMods = 0;
        if (is_shift) gmods |= c.GHOSTTY_MODS_SHIFT;
        if (is_ctrl) gmods |= c.GHOSTTY_MODS_CTRL;
        if (is_alt) gmods |= c.GHOSTTY_MODS_ALT;
        _ = self.api.key_event_set_mods(self.key_event, gmods);
        _ = self.api.key_event_set_unshifted_codepoint(self.key_event, 0);
        _ = self.api.key_event_set_utf8(self.key_event, .{ .ptr = null, .len = 0 });

        var out: [64]u8 = undefined;
        var len: usize = 0;
        if (self.api.key_encoder_encode(self.key_encoder, self.key_event, &out, out.len, &len) == c.GHOSTTY_SUCCESS and len > 0) {
            self.sendBytes(out[0..len]);
            return true;
        }
        return false;
    }

    pub fn updateSnapshot(self: *TerminalSession, gpa: std.mem.Allocator) !void {
        if (!self.dirty) return;
        try check(self.api.render_state_update(self.render_state, self.handle));

        var cols: u16 = 0;
        var rows: u16 = 0;
        var dirty_state: c.GhosttyRenderStateDirty = c.GHOSTTY_RENDER_STATE_DIRTY_FULL;
        var fg: c.GhosttyColorRgb = toRgb(self.default_fg);
        var bg: c.GhosttyColorRgb = toRgb(self.default_bg);
        var raw_cursor: c.GhosttyRenderStateCursor = .{ .size = @sizeOf(c.GhosttyRenderStateCursor) };
        const state_fields = [_]c.GhosttyRenderStateData{
            c.GHOSTTY_RENDER_STATE_DATA_COLS,
            c.GHOSTTY_RENDER_STATE_DATA_ROWS,
            c.GHOSTTY_RENDER_STATE_DATA_DIRTY,
            c.GHOSTTY_RENDER_STATE_DATA_COLOR_FOREGROUND,
            c.GHOSTTY_RENDER_STATE_DATA_COLOR_BACKGROUND,
            c.GHOSTTY_RENDER_STATE_DATA_CURSOR,
        };
        var state_vals = [_]?*anyopaque{ &cols, &rows, &dirty_state, &fg, &bg, &raw_cursor };
        try check(self.api.render_state_get_multi(self.render_state, state_fields.len, &state_fields, &state_vals, null));

        self.cursor = .{
            .col = raw_cursor.viewport_x,
            .row = raw_cursor.viewport_y,
            .visible = raw_cursor.visible and raw_cursor.viewport_has_value,
            .style = @intCast(raw_cursor.visual_style),
        };
        if (cols == 0 or rows == 0) {
            _ = self.api.render_state_clean(self.render_state);
            self.dirty = false;
            return;
        }

        const total_cells = @as(usize, cols) * rows;
        const full_rebuild = self.force_full_snapshot or
            self.snapshot_cols != cols or
            self.snapshot_rows != rows or
            self.cells.items.len != total_cells or
            dirty_state == c.GHOSTTY_RENDER_STATE_DIRTY_FULL or
            self.graphemes.items.len > 16384;

        if (!full_rebuild and dirty_state == c.GHOSTTY_RENDER_STATE_DIRTY_FALSE) {
            _ = self.api.render_state_clean(self.render_state);
            self.dirty = false;
            return;
        }

        if (full_rebuild) {
            self.cells.clearRetainingCapacity();
            try self.cells.resize(gpa, total_cells);
            try self.row_wraps.resize(gpa, rows);
            @memset(self.row_wraps.items, false);
            self.graphemes.clearRetainingCapacity();
            self.snapshot_cols = cols;
            self.snapshot_rows = rows;
            self.force_full_snapshot = false;
        }

        var iter: c.GhosttyRenderStateRowIterator = self.row_iterator;
        const iter_fields = [_]c.GhosttyRenderStateData{c.GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR};
        var iter_vals = [_]?*anyopaque{@ptrCast(&iter)};
        try check(self.api.render_state_get_multi(self.render_state, 1, &iter_fields, &iter_vals, null));

        const default_fg_packed = packRgb(fg);
        const default_bg_packed = packRgb(bg);
        const incremental_dirty = !full_rebuild and dirty_state == c.GHOSTTY_RENDER_STATE_DIRTY_PARTIAL;

        var seq_row_idx: u16 = 0;
        var dirty_row_y: u16 = 0;
        while (if (incremental_dirty)
            self.api.render_state_row_iterator_next_dirty(self.row_iterator, &dirty_row_y)
        else
            self.api.render_state_row_iterator_next(self.row_iterator))
        {
            const row_idx: usize = if (incremental_dirty) dirty_row_y else blk: {
                const idx = seq_row_idx;
                seq_row_idx += 1;
                break :blk idx;
            };
            if (row_idx >= rows) continue;

            var raw_row: c.GhosttyRow = 0;
            var raw_cells: c.GhosttyCellsView = .{ .ptr = null, .len = 0 };
            var cells_handle = self.row_cells;
            const rfields = [_]c.GhosttyRenderStateRowData{
                c.GHOSTTY_RENDER_STATE_ROW_DATA_RAW,
                c.GHOSTTY_RENDER_STATE_ROW_DATA_CELLS_RAW,
                c.GHOSTTY_RENDER_STATE_ROW_DATA_CELLS,
            };
            var rvals = [_]?*anyopaque{ &raw_row, &raw_cells, @ptrCast(&cells_handle) };
            try check(self.api.render_state_row_get_multi(self.row_iterator, rfields.len, &rfields, &rvals, null));
            if (raw_cells.ptr == null or raw_cells.len < cols) continue;

            var row_styled = true;
            var row_grapheme = true;
            var row_linked = false;
            var wraps = false;
            if (raw_row != 0) {
                const fields = [_]c.GhosttyRowData{
                    c.GHOSTTY_ROW_DATA_STYLED,
                    c.GHOSTTY_ROW_DATA_GRAPHEME,
                    c.GHOSTTY_ROW_DATA_HYPERLINK,
                    c.GHOSTTY_ROW_DATA_WRAP,
                };
                var values = [_]?*anyopaque{ &row_styled, &row_grapheme, &row_linked, &wraps };
                _ = self.api.row_get_multi(raw_row, fields.len, &fields, &values, null);
            }
            self.row_wraps.items[row_idx] = wraps;

            var cached_style_id: u16 = 0;
            var cached_fg: u32 = default_fg_packed;
            var cached_bg: u32 = default_bg_packed;
            var cached_bold = false;
            var cached_italic = false;
            var cached_underline = false;
            var cached_invisible = false;
            const dst_row = self.cells.items[row_idx * cols .. (row_idx + 1) * cols];

            for (0..cols) |col_idx| {
                const raw = raw_cells.ptr[col_idx];
                var wide: c.GhosttyCellWide = 0;
                var tag: c.GhosttyCellContentTag = 0;
                var cp: u32 = 0;
                var style_id: u16 = 0;
                var hyperlink = false;
                const cfields = [_]c.GhosttyCellData{
                    c.GHOSTTY_CELL_DATA_WIDE,
                    c.GHOSTTY_CELL_DATA_CONTENT_TAG,
                    c.GHOSTTY_CELL_DATA_CODEPOINT,
                    c.GHOSTTY_CELL_DATA_STYLE_ID,
                    c.GHOSTTY_CELL_DATA_HAS_HYPERLINK,
                };
                var cvals = [_]?*anyopaque{ &wide, &tag, &cp, &style_id, &hyperlink };
                _ = self.api.cell_get_multi(raw, cfields.len - @as(usize, @intFromBool(!row_linked)), &cfields, &cvals, null);

                var out_fg: u32 = default_fg_packed;
                var out_bg: u32 = default_bg_packed;
                var bold = false;
                var italic = false;
                var underline = false;
                var invisible = false;

                const is_bg_tag = tag == c.GHOSTTY_CELL_CONTENT_BG_COLOR_RGB or tag == c.GHOSTTY_CELL_CONTENT_BG_COLOR_PALETTE;
                if (row_styled and !is_bg_tag and style_id != 0) {
                    if (style_id == cached_style_id) {
                        out_fg = cached_fg;
                        out_bg = cached_bg;
                        bold = cached_bold;
                        italic = cached_italic;
                        underline = cached_underline;
                        invisible = cached_invisible;
                    } else if (self.resolveCellStyle(col_idx, fg, bg)) |resolved| {
                        out_fg = resolved.fg;
                        out_bg = resolved.bg;
                        bold = resolved.bold;
                        italic = resolved.italic;
                        underline = resolved.underline;
                        invisible = resolved.invisible;
                        cached_style_id = style_id;
                        cached_fg = out_fg;
                        cached_bg = out_bg;
                        cached_bold = bold;
                        cached_italic = italic;
                        cached_underline = underline;
                        cached_invisible = invisible;
                    }
                } else if (is_bg_tag) {
                    if (self.resolveCellStyle(col_idx, fg, bg)) |resolved| {
                        out_fg = resolved.fg;
                        out_bg = resolved.bg;
                        bold = resolved.bold;
                        italic = resolved.italic;
                        underline = resolved.underline;
                        invisible = resolved.invisible;
                    }
                }

                var inline_buf: [4]u8 = .{ 0, 0, 0, 0 };
                var g_off: u32 = 0;
                var t_len: u8 = 0;
                if (invisible) {
                    // Preserve background while hiding SGR 8 invisible text.
                } else if (tag == c.GHOSTTY_CELL_CONTENT_CODEPOINT and cp != 0) {
                    if (cp < 0x80) {
                        inline_buf[0] = @intCast(cp);
                        t_len = 1;
                    } else if (std.math.cast(u21, cp)) |scalar| {
                        if (std.unicode.utf8Encode(scalar, &inline_buf)) |ulen| {
                            t_len = @intCast(ulen);
                        } else |_| {}
                    }
                } else if (row_grapheme and tag == c.GHOSTTY_CELL_CONTENT_CODEPOINT_GRAPHEME) {
                    if (self.api.render_state_row_cells_select(self.row_cells, @intCast(col_idx)) == c.GHOSTTY_SUCCESS) {
                        var scratch: [64]u8 = undefined;
                        var gbuf: c.GhosttyBuffer = .{ .ptr = &scratch, .cap = scratch.len, .len = 0 };
                        if (self.api.render_state_row_cells_get(self.row_cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &gbuf) == c.GHOSTTY_SUCCESS and gbuf.len > 0) {
                            if (gbuf.len <= 4) {
                                @memcpy(inline_buf[0..gbuf.len], scratch[0..gbuf.len]);
                                t_len = @intCast(gbuf.len);
                            } else {
                                const capped = @min(gbuf.len, 255);
                                g_off = @intCast(self.graphemes.items.len);
                                t_len = @intCast(capped);
                                try self.graphemes.appendSlice(gpa, scratch[0..capped]);
                            }
                        }
                    }
                }

                dst_row[col_idx] = .{
                    .fg = out_fg,
                    .bg = out_bg,
                    .utf8_inline = inline_buf,
                    .grapheme_offset = g_off,
                    .text_len = t_len,
                    .wide = @intCast(wide),
                    .bold = bold,
                    .italic = italic,
                    .underline = underline,
                    .hyperlink = hyperlink and !invisible,
                };
            }
        }

        _ = self.api.render_state_clean(self.render_state);
        self.dirty = false;
    }

    const ResolvedCellStyle = struct {
        fg: u32,
        bg: u32,
        bold: bool,
        italic: bool,
        underline: bool,
        invisible: bool,
    };

    fn resolveCellStyle(self: *TerminalSession, col_idx: usize, fg: c.GhosttyColorRgb, bg: c.GhosttyColorRgb) ?ResolvedCellStyle {
        if (self.api.render_state_row_cells_select(self.row_cells, @intCast(col_idx)) != c.GHOSTTY_SUCCESS) return null;
        var cell_fg = fg;
        var cell_bg = bg;
        var st = std.mem.zeroes(c.GhosttyStyle);
        _ = self.api.render_state_row_cells_get(self.row_cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &cell_fg);
        _ = self.api.render_state_row_cells_get(self.row_cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &cell_bg);
        var bold = false;
        var italic = false;
        var underline = false;
        var invisible = false;
        if (self.api.render_state_row_cells_get(self.row_cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &st) == c.GHOSTTY_SUCCESS) {
            bold = (st.flags & c.GHOSTTY_STYLE_FLAG_BOLD) != 0;
            italic = (st.flags & c.GHOSTTY_STYLE_FLAG_ITALIC) != 0;
            underline = (st.flags & c.GHOSTTY_STYLE_UNDERLINE_MASK) != 0;
            invisible = (st.flags & c.GHOSTTY_STYLE_FLAG_INVISIBLE) != 0;
            if ((st.flags & c.GHOSTTY_STYLE_FLAG_INVERSE) != 0) {
                std.mem.swap(c.GhosttyColorRgb, &cell_fg, &cell_bg);
            }
        }
        const out_bg = packRgb(cell_bg);
        const raw_fg = packRgb(cell_fg);
        const out_fg = if (invisible) out_bg else theme.ensureTerminalContrast(raw_fg, out_bg);
        return .{
            .fg = out_fg,
            .bg = out_bg,
            .bold = bold,
            .italic = italic,
            .underline = underline,
            .invisible = invisible,
        };
    }

    pub fn cellText(self: *const TerminalSession, cell: *const Cell) []const u8 {
        if (cell.text_len == 0) return "";
        if (cell.text_len <= 4) return cell.utf8_inline[0..cell.text_len];
        return self.graphemes.items[cell.grapheme_offset .. cell.grapheme_offset + cell.text_len];
    }

    pub fn linkAt(self: *const TerminalSession, index: usize, uri: *[web_link.max_bytes]u8) ?Link {
        if (self.starting or self.dirty or index >= self.cells.items.len) return null;
        const cell = self.cells.items[index];
        const head = if (cell.wide == c.GHOSTTY_CELL_WIDE_SPACER_TAIL and index != 0) index - 1 else index;
        if (self.cells.items[head].hyperlink) {
            const len = self.hyperlinkUri(head, uri) orelse return null;
            if (!web_link.isWebUrl(uri[0..len])) return null;
            var scratch: [web_link.max_bytes]u8 = undefined;
            var start = head;
            while (self.linkNeighbor(start, false)) |prev| {
                if (!self.hasSameHyperlink(prev, uri[0..len], &scratch)) break;
                start = prev;
            }
            var last = head;
            while (self.linkNeighbor(last, true)) |next| {
                if (!self.hasSameHyperlink(next, uri[0..len], &scratch)) break;
                last = next;
            }
            return .{ .cells = .{ .start = start, .end = last + 1 }, .uri_len = len };
        }
        if (self.urlCellText(index) == null) return null;

        var start = index;
        while (self.linkNeighbor(start, false)) |prev| {
            if (self.urlCellText(prev) == null) break;
            if (index - prev >= 2 * uri.len) return null;
            start = prev;
        }
        var len: usize = 0;
        var end = start;
        while (self.urlCellText(end)) |text| {
            if (text.len > uri.len - len) return null;
            @memcpy(uri[len..][0..text.len], text);
            len += text.len;
            end = self.linkNeighbor(end, true) orelse {
                end += 1;
                break;
            };
        }
        if (index >= end) return null;
        const bytes = web_link.inToken(uri[0..len]) orelse return null;
        var cell_start = start;
        var cell_end = end;
        var offset: usize = 0;
        for (start..end) |i| {
            const text = self.urlCellText(i).?;
            if (text.len == 0) continue;
            if (offset == bytes.start) cell_start = i;
            if (offset == bytes.end) {
                cell_end = i;
                break;
            }
            offset += text.len;
        }
        if (index < cell_start or index >= cell_end) return null;
        const size = bytes.end - bytes.start;
        if (bytes.start != 0) std.mem.copyForwards(u8, uri[0..size], uri[bytes.start..bytes.end]);
        return .{ .cells = .{ .start = cell_start, .end = cell_end }, .uri_len = size };
    }

    fn linkNeighbor(self: *const TerminalSession, index: usize, forward: bool) ?usize {
        const cols: usize = self.snapshot_cols;
        const row = index / cols;
        const col = index % cols;
        if (forward) {
            if (index + 1 == self.cells.items.len or (col + 1 == cols and !self.row_wraps.items[row])) return null;
            return index + 1;
        }
        if (index == 0 or (col == 0 and !self.row_wraps.items[row - 1])) return null;
        return index - 1;
    }

    fn urlCellText(self: *const TerminalSession, index: usize) ?[]const u8 {
        if (index >= self.cells.items.len) return null;
        const cell = &self.cells.items[index];
        if (cell.hyperlink) return null;
        if (cell.wide == c.GHOSTTY_CELL_WIDE_SPACER_TAIL or cell.wide == c.GHOSTTY_CELL_WIDE_SPACER_HEAD) return "";
        const text = self.cellText(cell);
        if (text.len == 0 or text[0] <= ' ' or std.mem.indexOfScalar(u8, "<>\"'`", text[0]) != null) return null;
        return text;
    }

    fn hyperlinkUri(self: *const TerminalSession, index: usize, uri: *[web_link.max_bytes]u8) ?usize {
        const cols: usize = self.snapshot_cols;
        const point: c.GhosttyPoint = .{
            .tag = c.GHOSTTY_POINT_TAG_VIEWPORT,
            .value = .{ .coordinate = .{ .x = @intCast(index % cols), .y = @intCast(index / cols) } },
        };
        var ref: c.GhosttyGridRef = std.mem.zeroes(c.GhosttyGridRef);
        if (self.api.terminal_grid_ref(self.handle, point, &ref) != c.GHOSTTY_SUCCESS) return null;
        var len: usize = 0;
        if (self.api.grid_ref_hyperlink_uri(&ref, uri, uri.len, &len) != c.GHOSTTY_SUCCESS) return null;
        return len;
    }

    fn hasSameHyperlink(self: *const TerminalSession, index: usize, uri: []const u8, scratch: *[web_link.max_bytes]u8) bool {
        const cell = self.cells.items[index];
        const head = if (cell.wide == c.GHOSTTY_CELL_WIDE_SPACER_TAIL and index != 0) index - 1 else index;
        if (!self.cells.items[head].hyperlink) return false;
        const len = self.hyperlinkUri(head, scratch) orelse return false;
        return std.mem.eql(u8, uri, scratch[0..len]);
    }

    fn toRgb(rgb: u32) c.GhosttyColorRgb {
        return .{ .r = @truncate(rgb >> 16), .g = @truncate(rgb >> 8), .b = @truncate(rgb) };
    }

    fn packRgb(rgb: c.GhosttyColorRgb) u32 {
        return (@as(u32, rgb.r) << 16) | (@as(u32, rgb.g) << 8) | rgb.b;
    }

    fn isPrintableVk(vk: u32) bool {
        return switch (vk) {
            0x20, '0'...'9', 'A'...'Z', 0x60...0x6f, 0xba...0xc0, 0xdb...0xde, 0xe2 => true,
            else => false,
        };
    }

    fn mapVirtualKey(vk: u32) ?c.GhosttyKey {
        return switch (vk) {
            0x08 => c.GHOSTTY_KEY_BACKSPACE,
            0x09 => c.GHOSTTY_KEY_TAB,
            0x0d => c.GHOSTTY_KEY_ENTER,
            0x1b => c.GHOSTTY_KEY_ESCAPE,
            0x20 => c.GHOSTTY_KEY_SPACE,
            0x21 => c.GHOSTTY_KEY_PAGE_UP,
            0x22 => c.GHOSTTY_KEY_PAGE_DOWN,
            0x23 => c.GHOSTTY_KEY_END,
            0x24 => c.GHOSTTY_KEY_HOME,
            0x25 => c.GHOSTTY_KEY_ARROW_LEFT,
            0x26 => c.GHOSTTY_KEY_ARROW_UP,
            0x27 => c.GHOSTTY_KEY_ARROW_RIGHT,
            0x28 => c.GHOSTTY_KEY_ARROW_DOWN,
            0x2d => c.GHOSTTY_KEY_INSERT,
            0x2e => c.GHOSTTY_KEY_DELETE,
            '0'...'9' => @as(c.GhosttyKey, c.GHOSTTY_KEY_DIGIT_0) + (vk - '0'),
            'A'...'Z' => @as(c.GhosttyKey, c.GHOSTTY_KEY_A) + (vk - 'A'),
            0x70...0x87 => @as(c.GhosttyKey, c.GHOSTTY_KEY_F1) + (vk - 0x70),
            else => null,
        };
    }
};

pub fn smokeTestLinks(gpa: std.mem.Allocator, api: *const ghostty.Api, active_theme: theme.Theme) !void {
    const cols = 24;
    var term = try TerminalSession.initEmulator(0, null, 0, api, .{
        .cols = cols,
        .rows = 6,
        .cell_w_px = 8,
        .cell_h_px = 16,
    }, .{ .builtin = .auto }, active_theme);
    defer term.deinit(gpa);

    term.feedOutput(" (https://example.org/path).\r\n" ++
        "\x1b]8;;https://example.org/osc\x1b\\Open dashboard\x1b]8;;\x1b\\\r\n" ++
        "\x1b]8;;file:///blocked\x1b\\https://example.org\x1b]8;;\x1b\\");
    try term.updateSnapshot(gpa);

    var uri: [web_link.max_bytes]u8 = undefined;
    const plain = term.linkAt(cols + 1, &uri) orelse return error.WrappedTerminalLinkNotFound;
    if (!std.mem.eql(u8, uri[0..plain.uri_len], "https://example.org/path") or
        plain.cells.start != 2 or plain.cells.end != cols + 2 or term.linkAt(cols + 2, &uri) != null)
        return error.WrappedTerminalLinkInvalid;

    const osc = term.linkAt(2 * cols + 5, &uri) orelse return error.OscTerminalLinkNotFound;
    if (!std.mem.eql(u8, uri[0..osc.uri_len], "https://example.org/osc") or
        osc.cells.start != 2 * cols or osc.cells.end != 2 * cols + "Open dashboard".len or
        term.linkAt(3 * cols + 3, &uri) != null)
        return error.OscTerminalLinkInvalid;
}
