const std = @import("std");
const ghostty = @import("ghostty_api.zig");
const platform = @import("../windows/platform.zig");
const theme = @import("../workspace/theme.zig");
const Profile = @import("shell_profile.zig").Profile;

const c = ghostty.c;
const check = ghostty.checkResult;

pub const Cell = struct {
    fg: u32,
    bg: u32,
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    wide: u8 = 0, // 0=narrow, 1=wide, 2=tail
    text_start: u32 = 0,
    text_len: u32 = 0,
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
    pane_id: u32,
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
    utf8: std.ArrayList(u8),
    cursor: CursorInfo,
    default_fg: u32,
    default_bg: u32,
    dirty: bool,
    profile: Profile,

    pub fn init(
        id: u32,
        pane_id: u32,
        token: u32,
        api: *const ghostty.Api,
        grid: Grid,
        profile: Profile,
        cwd: ?[]const u8,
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
        try check(api.terminal_set(handle, c.GHOSTTY_TERMINAL_OPT_USERDATA, pty_ptr));
        const write_pty: c.GhosttyTerminalWritePtyFn = &onWritePty;
        try check(api.terminal_set(handle, c.GHOSTTY_TERMINAL_OPT_WRITE_PTY, @ptrCast(write_pty.?)));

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
            .pty = pty_ptr,
            .grid = grid,
            .starting = true,
            .exited = false,
            .exit_code = 0,
            .cells = .empty,
            .utf8 = .empty,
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
        self.api.key_event_free(self.key_event);
        self.api.key_encoder_free(self.key_encoder);
        self.api.render_state_row_cells_free(self.row_cells);
        self.api.render_state_row_iterator_free(self.row_iterator);
        self.api.render_state_free(self.render_state);
        self.api.terminal_free(self.handle);
        self.cells.deinit(gpa);
        self.utf8.deinit(gpa);
        self.* = undefined;
    }

    pub fn applyTheme(self: *TerminalSession, t: theme.Theme) void {
        self.default_fg = t.foreground;
        self.default_bg = t.background;
        const fg = toRgb(t.foreground);
        const bg = toRgb(t.background);
        const cur = toRgb(t.cursor);
        var palette: [16]c.GhosttyColorRgb = undefined;
        for (t.ansi, 0..) |col, i| palette[i] = toRgb(col);
        _ = self.api.terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &fg);
        _ = self.api.terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &bg);
        _ = self.api.terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &cur);
        _ = self.api.terminal_set(self.handle, c.GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, &palette);
        self.dirty = true;
    }

    pub fn resize(self: *TerminalSession, grid: Grid) void {
        if (std.meta.eql(self.grid, grid)) return;
        const size_changed = self.grid.cols != grid.cols or self.grid.rows != grid.rows;
        if (self.api.terminal_resize(self.handle, grid.cols, grid.rows, grid.cell_w_px, grid.cell_h_px) != c.GHOSTTY_SUCCESS) return;
        self.grid = grid;
        if (size_changed) {
            if (self.pty) |pty| _ = platform.c.sweep_pty_resize(pty, grid.cols, grid.rows);
        }
        self.dirty = true;
    }

    pub fn feedOutput(self: *TerminalSession, bytes: []const u8) void {
        if (bytes.len == 0) return;
        self.api.terminal_vt_write(self.handle, bytes.ptr, bytes.len);
        self.dirty = true;
    }

    pub fn sendBytes(self: *TerminalSession, bytes: []const u8) void {
        if (self.exited or bytes.len == 0) return;
        if (self.pty) |p| {
            _ = platform.c.sweep_pty_write(p, bytes.ptr, bytes.len);
        }
    }

    pub fn scrollLines(self: *TerminalSession, delta_rows: c_int) void {
        const behav: c.GhosttyTerminalScrollViewport = .{
            .tag = c.GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA,
            .value = .{ .delta = delta_rows },
        };
        _ = self.api.terminal_scroll_viewport(self.handle, behav);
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

        var raw_cursor: c.GhosttyRenderStateCursor = .{ .size = @sizeOf(c.GhosttyRenderStateCursor) };
        const cursor_fields = [_]c.GhosttyRenderStateData{c.GHOSTTY_RENDER_STATE_DATA_CURSOR};
        var cursor_vals = [_]?*anyopaque{&raw_cursor};
        if (self.api.render_state_get_multi(
            self.render_state,
            1,
            &cursor_fields,
            &cursor_vals,
            null,
        ) == c.GHOSTTY_SUCCESS) {
            self.cursor = .{
                .col = raw_cursor.viewport_x,
                .row = raw_cursor.viewport_y,
                .visible = raw_cursor.visible and raw_cursor.viewport_has_value,
                .style = @intCast(raw_cursor.visual_style),
            };
        }

        var cols: u16 = 0;
        var rows: u16 = 0;
        var fg: c.GhosttyColorRgb = toRgb(self.default_fg);
        var bg: c.GhosttyColorRgb = toRgb(self.default_bg);
        var iter: c.GhosttyRenderStateRowIterator = self.row_iterator;
        const state_fields = [_]c.GhosttyRenderStateData{
            c.GHOSTTY_RENDER_STATE_DATA_COLS,
            c.GHOSTTY_RENDER_STATE_DATA_ROWS,
            c.GHOSTTY_RENDER_STATE_DATA_COLOR_FOREGROUND,
            c.GHOSTTY_RENDER_STATE_DATA_COLOR_BACKGROUND,
            c.GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR,
        };
        var state_vals = [_]?*anyopaque{ &cols, &rows, &fg, &bg, @ptrCast(&iter) };
        try check(self.api.render_state_get_multi(self.render_state, state_fields.len, &state_fields, &state_vals, null));
        if (cols == 0 or rows == 0) return;

        self.cells.clearRetainingCapacity();
        self.utf8.clearRetainingCapacity();
        try self.cells.ensureTotalCapacity(gpa, @as(usize, cols) * rows);

        var row_idx: usize = 0;
        while (self.api.render_state_row_iterator_next(self.row_iterator)) : (row_idx += 1) {
            var raw_cells: c.GhosttyCellsView = .{ .ptr = null, .len = 0 };
            var cells_handle = self.row_cells;
            const rfields = [_]c.GhosttyRenderStateRowData{
                c.GHOSTTY_RENDER_STATE_ROW_DATA_CELLS_RAW,
                c.GHOSTTY_RENDER_STATE_ROW_DATA_CELLS,
            };
            var rvals = [_]?*anyopaque{ &raw_cells, @ptrCast(&cells_handle) };
            try check(self.api.render_state_row_get_multi(self.row_iterator, rfields.len, &rfields, &rvals, null));
            if (raw_cells.ptr == null or raw_cells.len < cols) continue;

            for (0..cols) |col_idx| {
                const raw = raw_cells.ptr[col_idx];
                var wide: c.GhosttyCellWide = 0;
                var tag: c.GhosttyCellContentTag = 0;
                var cp: u32 = 0;
                var style_id: u16 = 0;
                const cfields = [_]c.GhosttyCellData{
                    c.GHOSTTY_CELL_DATA_WIDE,
                    c.GHOSTTY_CELL_DATA_CONTENT_TAG,
                    c.GHOSTTY_CELL_DATA_CODEPOINT,
                    c.GHOSTTY_CELL_DATA_STYLE_ID,
                };
                var cvals = [_]?*anyopaque{ &wide, &tag, &cp, &style_id };
                _ = self.api.cell_get_multi(raw, cfields.len, &cfields, &cvals, null);

                var cell_fg = fg;
                var cell_bg = bg;
                var bold = false;
                var italic = false;
                var underline = false;

                if (style_id != 0 or tag == c.GHOSTTY_CELL_CONTENT_BG_COLOR_RGB or tag == c.GHOSTTY_CELL_CONTENT_BG_COLOR_PALETTE) {
                    if (self.api.render_state_row_cells_select(self.row_cells, @intCast(col_idx)) == c.GHOSTTY_SUCCESS) {
                        var st = std.mem.zeroes(c.GhosttyStyle);
                        _ = self.api.render_state_row_cells_get(self.row_cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &cell_fg);
                        _ = self.api.render_state_row_cells_get(self.row_cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &cell_bg);
                        if (self.api.render_state_row_cells_get(self.row_cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &st) == c.GHOSTTY_SUCCESS) {
                            bold = (st.flags & c.GHOSTTY_STYLE_FLAG_BOLD) != 0;
                            italic = (st.flags & c.GHOSTTY_STYLE_FLAG_ITALIC) != 0;
                            underline = (st.flags & c.GHOSTTY_STYLE_UNDERLINE_MASK) != 0;
                            if ((st.flags & c.GHOSTTY_STYLE_FLAG_INVERSE) != 0) {
                                std.mem.swap(c.GhosttyColorRgb, &cell_fg, &cell_bg);
                            }
                        }
                    }
                }

                var t_start: u32 = 0;
                var t_len: u32 = 0;
                if (tag == c.GHOSTTY_CELL_CONTENT_CODEPOINT and cp != 0) {
                    if (std.math.cast(u21, cp)) |scalar| {
                        var ubuf: [4]u8 = undefined;
                        if (std.unicode.utf8Encode(scalar, &ubuf)) |ulen| {
                            t_start = @intCast(self.utf8.items.len);
                            t_len = @intCast(ulen);
                            try self.utf8.appendSlice(gpa, ubuf[0..ulen]);
                        } else |_| {}
                    }
                } else if (tag == c.GHOSTTY_CELL_CONTENT_CODEPOINT_GRAPHEME) {
                    if (self.api.render_state_row_cells_select(self.row_cells, @intCast(col_idx)) == c.GHOSTTY_SUCCESS) {
                        var scratch: [64]u8 = undefined;
                        var gbuf: c.GhosttyBuffer = .{ .ptr = &scratch, .cap = scratch.len, .len = 0 };
                        if (self.api.render_state_row_cells_get(self.row_cells, c.GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_UTF8, &gbuf) == c.GHOSTTY_SUCCESS and gbuf.len > 0) {
                            t_start = @intCast(self.utf8.items.len);
                            t_len = @intCast(gbuf.len);
                            try self.utf8.appendSlice(gpa, scratch[0..gbuf.len]);
                        }
                    }
                }

                self.cells.appendAssumeCapacity(.{
                    .fg = packRgb(cell_fg),
                    .bg = packRgb(cell_bg),
                    .bold = bold,
                    .italic = italic,
                    .underline = underline,
                    .wide = @intCast(wide),
                    .text_start = t_start,
                    .text_len = t_len,
                });
            }
        }

        _ = self.api.render_state_clean(self.render_state);
        self.dirty = false;
    }

    pub fn cellText(self: *const TerminalSession, cell: Cell) []const u8 {
        if (cell.text_len == 0) return "";
        return self.utf8.items[cell.text_start .. cell.text_start + cell.text_len];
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
