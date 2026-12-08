const std = @import("std");
const platform = @import("../windows/platform.zig");
const theme = @import("../workspace/theme.zig");
const motion = @import("motion.zig");
const ShellProfile = @import("../terminal/shell_profile.zig").Profile;

const base_row_h: f32 = 24.0;
const base_sep_h: f32 = 7.0;
const base_pad_y: f32 = 4.0;
const panel_radius: f32 = 5.0;
const row_radius: f32 = 3.0;
const row_inset: f32 = 4.0;
const label_inset: f32 = 31.0;
const right_inset: f32 = 12.0;
const shortcut_gap: f32 = 16.0;

pub const max_items = 16;

pub const Action = union(enum) {
    sb_new_file,
    sb_new_folder,
    sb_rename,
    sb_delete,
    sb_copy_path,
    sb_reveal,
    sb_collapse_all,
    sb_close_folder,
    ed_cut,
    ed_copy,
    ed_paste,
    ed_select_all,
    ed_goto_definition,
    ed_toggle_comment,
    ed_find,
    ed_split_right,
    ed_split_down,
    ed_command_palette,
    tab_close,
    tab_close_others,
    tab_close_right,
    tab_split_right,
    tab_split_down,
    tab_copy_path,
    tab_reveal,
    term_copy,
    term_paste,
    term_select_all,
    term_clear,
    term_restart,
    term_split,
    term_hide,
    term_kill,
    term_profiles,
    term_choose_default,
    term_open_profile: ShellProfile,
    term_set_default: ShellProfile,
};

pub const Icon = enum {
    none,
    plus,
    folder,
    rename,
    trash,
    copy,
    cut,
    paste,
    search,
    split_h,
    split_v,
    close,
    collapse,
    reveal,
    comment,
    select_all,
    definition,
    command,
    terminal,
};

pub const Item = struct {
    action: Action,
    label: []const u8,
    shortcut: []const u8 = "",
    icon: Icon = .none,
    separator_before: bool = false,
    enabled: bool = true,
};

pub const KeyResult = union(enum) {
    not_open,
    consumed,
    trigger: Action,
};

const Row = struct {
    top: f32,
    shortcut_width: f32,
};

fn containsRounded(x: f32, y: f32, w: f32, h: f32, radius: f32) bool {
    if (x < 0 or x >= w or y < 0 or y >= h) return false;
    const r = @min(radius, w * 0.5, h * 0.5);
    const dx = @max(r - x, x - (w - r), 0.0);
    const dy = @max(r - y, y - (h - r), 0.0);
    return dx * dx + dy * dy <= r * r;
}

/// Opaque context menu with shared layout for hit testing and painting.
pub const ContextMenu = struct {
    is_open: bool = false,
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 216,
    height: f32 = 0,
    items: [max_items]Item = undefined,
    rows: [max_items]Row = undefined,
    count: usize = 0,
    row_h: f32 = base_row_h,
    sep_h: f32 = base_sep_h,
    hovered_idx: ?usize = null,
    pressed_idx: ?usize = null,
    anchor_x: f32 = 0,
    anchor_y: f32 = 0,
    opened_at_ms: f64 = 0,

    target_doc_id: ?u32 = null,
    target_node_idx: ?usize = null,

    pub fn open(self: *ContextMenu, x: f32, y: f32, client_w: f32, client_h: f32, titlebar_h: f32, items: []const Item) void {
        const n = @min(items.len, self.items.len);
        if (n == 0) return;
        const edge: f32 = 6.0;
        const left = @min(edge, client_w * 0.5);
        const right = client_w - left;
        const bottom = @max(client_h - edge, 0.0);
        const top = std.math.clamp(titlebar_h + 4.0, 0.0, bottom);

        var separators: usize = 0;
        for (items[1..n]) |it| {
            if (it.separator_before) separators += 1;
        }
        const natural_h = base_pad_y * 2.0 +
            base_sep_h * @as(f32, @floatFromInt(separators)) +
            base_row_h * @as(f32, @floatFromInt(n));
        const spacing = @min((bottom - top) / natural_h, 1.0);
        self.row_h = base_row_h * spacing;
        self.sep_h = base_sep_h * spacing;
        const pad_y = base_pad_y * spacing;
        var local_y = pad_y;
        var content_w: f32 = 0;
        for (items[0..n], 0..) |it, i| {
            self.items[i] = it;
            if (it.separator_before and i > 0) local_y += self.sep_h;
            const sw = if (it.shortcut.len > 0) @ceil(platform.measureTextUi(it.shortcut, 4)) else 0.0;
            self.rows[i] = .{ .top = local_y, .shortcut_width = sw };
            local_y += self.row_h;
            const extra_w = if (it.shortcut.len > 0) shortcut_gap + sw else 0.0;
            content_w = @max(content_w, @ceil(platform.measureTextUi(it.label, 0)) + extra_w);
        }
        self.count = n;
        self.width = @min(@max(content_w + label_inset + right_inset, 192.0), right - left);
        self.height = @min(local_y + pad_y, bottom - top);

        const px = if (x + self.width <= right) x else x - self.width;
        const py = if (y + self.height <= bottom) y else y - self.height;
        self.x = std.math.clamp(px, left, @max(left, right - self.width));
        self.y = std.math.clamp(py, top, @max(top, bottom - self.height));
        self.anchor_x = if (self.x < x) self.x + self.width else self.x;
        self.anchor_y = if (self.y < y) self.y + self.height else self.y;
        self.opened_at_ms = platform.timeMs();

        self.hovered_idx = null;
        self.pressed_idx = null;
        self.is_open = true;
        if (platform.c.sweep_animations_enabled()) {
            platform.c.sweep_window_request_animation_frame();
        }
        platform.c.sweep_window_invalidate();
    }

    pub fn isAnimating(self: *const ContextMenu, now_ms: f64, anim_enabled: bool) bool {
        return self.is_open and anim_enabled and (now_ms - self.opened_at_ms) < 145.0;
    }

    pub fn close(self: *ContextMenu) void {
        if (!self.is_open) return;
        self.is_open = false;
        self.hovered_idx = null;
        self.pressed_idx = null;
        platform.c.sweep_window_invalidate();
    }

    pub fn contains(self: *const ContextMenu, px: f32, py: f32) bool {
        return self.is_open and containsRounded(px - self.x, py - self.y, self.width, self.height, panel_radius);
    }

    fn indexAt(self: *const ContextMenu, px: f32, py: f32) ?usize {
        if (!self.contains(px, py)) return null;
        const local_x = px - self.x - row_inset;
        const local_y = py - self.y;
        const row_w = self.width - 2.0 * row_inset;
        for (self.rows[0..self.count], 0..) |row, i| {
            if (local_y < row.top) break;
            if (containsRounded(local_x, local_y - row.top, row_w, self.row_h, row_radius)) {
                return if (self.items[i].enabled) i else null;
            }
        }
        return null;
    }

    fn setHighlight(self: *ContextMenu, hovered: ?usize, pressed: ?usize) void {
        const was_pressed = self.hovered_idx != null and self.hovered_idx == self.pressed_idx;
        const is_pressed = hovered != null and hovered == pressed;
        const changed = self.hovered_idx != hovered or was_pressed != is_pressed;
        self.hovered_idx = hovered;
        self.pressed_idx = pressed;
        if (changed) platform.c.sweep_window_invalidate();
    }

    pub fn handleMouseMove(self: *ContextMenu, px: f32, py: f32) bool {
        if (!self.is_open) return false;
        self.setHighlight(self.indexAt(px, py), self.pressed_idx);
        return true;
    }

    pub fn handleMouseDown(self: *ContextMenu, btn: u32, px: f32, py: f32) void {
        if (!self.is_open or btn != 0) return;
        const idx = self.indexAt(px, py);
        self.setHighlight(idx, idx);
    }

    pub fn handleMouseUp(self: *ContextMenu, btn: u32, px: f32, py: f32) ?Action {
        if (!self.is_open or btn != 0) return null;
        const idx = self.indexAt(px, py);
        if (idx) |i| {
            if (self.pressed_idx == i) {
                const action = self.items[i].action;
                self.close();
                return action;
            }
        }
        self.setHighlight(idx, null);
        return null;
    }

    fn step(self: *ContextMenu, dir: i32, from_edge: bool) void {
        const count: i32 = @intCast(self.count);
        var idx: i32 = if (dir > 0) -1 else count;
        if (!from_edge) {
            if (self.hovered_idx) |i| idx = @intCast(i);
        }
        for (0..self.count) |_| {
            idx = @mod(idx + dir, count);
            const i: usize = @intCast(idx);
            if (self.items[i].enabled) {
                self.setHighlight(i, null);
                return;
            }
        }
    }

    pub fn handleKey(self: *ContextMenu, vk: u32) KeyResult {
        if (!self.is_open) return .not_open;
        switch (vk) {
            0x1B => self.close(),
            0x26 => self.step(-1, false), // Up
            0x28 => self.step(1, false), // Down
            0x24 => self.step(1, true), // Home
            0x23 => self.step(-1, true), // End
            0x0D => {
                if (self.hovered_idx) |i| {
                    if (self.items[i].enabled) {
                        const act = self.items[i].action;
                        self.close();
                        return .{ .trigger = act };
                    }
                }
            },
            else => {},
        }
        return .consumed;
    }

    pub fn render(self: *const ContextMenu, cp: theme.ChromePalette, now_ms: f64, anim_enabled: bool) void {
        if (!self.is_open) return;
        const raw_t: f32 = if (!anim_enabled) 1.0 else std.math.clamp(@as(f32, @floatCast((now_ms - self.opened_at_ms) / 145.0)), 0.0, 1.0);
        const e = motion.easeOut(raw_t);
        const scale = 0.95 + 0.05 * e;
        const r = motion.originScaleRect(.{ .x = self.x, .y = self.y, .width = self.width, .height = self.height }, self.anchor_x, self.anchor_y, scale);
        const x = r.x;
        const y = r.y;
        const w = r.width;
        const h = r.height;
        const bg = theme.mix(cp.pane_bg, cp.text_primary, 0.045);
        const panel_a: u8 = @intFromFloat(@round(255.0 * e));

        platform.drawRoundedRect(x - 3.0, y - 2.0, w + 6.0, h + 6.0, panel_radius + 3.0, 0, 0x000000, @intFromFloat(@round(34.0 * e)));
        platform.drawRoundedRect(x - 1.0, y - 0.5, w + 2.0, h + 2.5, panel_radius + 1.0, 0, 0x000000, @intFromFloat(@round(56.0 * e)));
        platform.drawRoundedRect(x, y, w, h, panel_radius, 0, theme.mix(bg, cp.text_primary, 0.17), panel_a);
        platform.drawRoundedRect(x + 1.0, y + 1.0, w - 2.0, h - 2.0, panel_radius - 1.0, 0, bg, panel_a);

        for (self.items[0..self.count], self.rows[0..self.count], 0..) |it, row, i| {
            const top = y + row.top * scale;
            const row_h = self.row_h * scale;
            if (it.separator_before and i > 0) {
                const sy = top - self.sep_h * scale * 0.5;
                platform.drawLine(x + right_inset, sy, x + w - right_inset, sy, 1.0, false, cp.border, panel_a);
            }
            const hovered = self.hovered_idx == i;
            if (hovered) {
                const pressed = self.pressed_idx == i;
                const amount: f32 = if (pressed) 0.19 else 0.12;
                const press_inset: f32 = if (pressed) 1.0 else 0.0;
                platform.drawRoundedRect(x + row_inset + press_inset, top, w - (row_inset + press_inset) * 2.0, row_h, row_radius, 0, theme.mix(bg, cp.text_primary, amount), panel_a);
            }
            const base_alpha: f32 = if (it.enabled) 255.0 else 112.0;
            const alpha: u8 = @intFromFloat(@round(base_alpha * e));
            const cy = top + row_h * 0.5;
            drawIcon(it.icon, x + 16.0 * scale, cy, if (hovered) cp.text_primary else cp.text_muted, alpha);
            const shortcut_x = x + w - right_inset - row.shortcut_width;
            const label_x = x + label_inset * scale;
            const gap = if (it.shortcut.len > 0) shortcut_gap else 0.0;
            // Use steady-state text layout bounds so scaling animations do not re-rasterize glyph atlas entries per frame.
            const steady_label_w = self.width - right_inset - row.shortcut_width - label_inset - gap;
            if (shortcut_x - label_x - gap > 0 and steady_label_w > 0) {
                platform.drawTextUi(label_x, cy - 9.0, steady_label_w, 18.0, it.label, 0, cp.text_primary, alpha);
            }
            if (row.shortcut_width > 0) {
                platform.drawTextUi(shortcut_x, cy - 8.0, row.shortcut_width + 1.0, 16.0, it.shortcut, 4, cp.text_muted, alpha);
            }
        }
    }
};

fn drawIcon(icon: Icon, cx: f32, cy: f32, col: u32, a: u8) void {
    switch (icon) {
        .none => {},
        .plus => {
            platform.drawLine(cx - 4.5, cy, cx + 4.5, cy, 1.2, true, col, a);
            platform.drawLine(cx, cy - 4.5, cx, cy + 4.5, 1.2, true, col, a);
        },
        .folder => {
            platform.drawRoundedRect(cx - 6.0, cy - 3.5, 12.0, 9.0, 1.8, 1.1, col, a);
            platform.drawLine(cx - 5.5, cy - 5.5, cx - 1.5, cy - 5.5, 1.2, true, col, a);
        },
        .rename => {
            platform.drawLine(cx - 5.0, cy + 5.0, cx + 4.5, cy - 4.5, 1.3, true, col, a);
            platform.drawLine(cx - 5.0, cy + 5.0, cx - 2.0, cy + 5.0, 1.1, true, col, a);
        },
        .trash => {
            platform.drawLine(cx - 5.0, cy - 3.5, cx + 5.0, cy - 3.5, 1.2, true, col, a);
            platform.drawRoundedRect(cx - 4.0, cy - 2.0, 8.0, 8.0, 1.6, 1.1, col, a);
            platform.drawLine(cx - 1.5, cy - 5.5, cx + 1.5, cy - 5.5, 1.1, true, col, a);
        },
        .copy => {
            platform.drawRoundedRect(cx - 2.5, cy - 6.0, 8.5, 8.5, 1.8, 1.1, col, a);
            platform.drawRoundedRect(cx - 6.0, cy - 2.5, 8.5, 8.5, 1.8, 1.1, col, a);
        },
        .cut => {
            platform.drawEllipse(cx - 3.0, cy + 3.5, 2.2, 2.2, 1.1, col, a);
            platform.drawEllipse(cx + 3.0, cy + 3.5, 2.2, 2.2, 1.1, col, a);
            platform.drawLine(cx - 2.2, cy + 1.6, cx + 3.5, cy - 5.5, 1.1, true, col, a);
            platform.drawLine(cx + 2.2, cy + 1.6, cx - 3.5, cy - 5.5, 1.1, true, col, a);
        },
        .paste => {
            platform.drawRoundedRect(cx - 5.0, cy - 4.5, 10.0, 11.0, 1.8, 1.1, col, a);
            platform.drawLine(cx - 2.0, cy - 5.5, cx + 2.0, cy - 5.5, 1.6, true, col, a);
        },
        .search => {
            platform.drawEllipse(cx - 1.0, cy - 1.0, 4.2, 4.2, 1.2, col, a);
            platform.drawLine(cx + 2.2, cy + 2.2, cx + 5.5, cy + 5.5, 1.3, true, col, a);
        },
        .split_h => {
            platform.drawRoundedRect(cx - 6.0, cy - 5.0, 12.0, 10.0, 2.0, 1.1, col, a);
            platform.drawLine(cx, cy - 5.0, cx, cy + 5.0, 1.1, false, col, a);
        },
        .split_v => {
            platform.drawRoundedRect(cx - 6.0, cy - 5.0, 12.0, 10.0, 2.0, 1.1, col, a);
            platform.drawLine(cx - 6.0, cy, cx + 6.0, cy, 1.1, false, col, a);
        },
        .close => {
            platform.drawLine(cx - 4.0, cy - 4.0, cx + 4.0, cy + 4.0, 1.2, true, col, a);
            platform.drawLine(cx + 4.0, cy - 4.0, cx - 4.0, cy + 4.0, 1.2, true, col, a);
        },
        .collapse => {
            platform.drawLine(cx - 5.0, cy - 2.5, cx + 5.0, cy - 2.5, 1.2, true, col, a);
            platform.drawLine(cx - 5.0, cy + 2.5, cx + 5.0, cy + 2.5, 1.2, true, col, a);
        },
        .reveal => {
            platform.drawRoundedRect(cx - 6.0, cy - 4.0, 9.0, 10.0, 1.8, 1.1, col, a);
            platform.drawLine(cx - 1.0, cy + 1.0, cx + 5.5, cy - 5.5, 1.2, true, col, a);
            platform.drawLine(cx + 1.5, cy - 5.5, cx + 5.5, cy - 5.5, 1.2, true, col, a);
            platform.drawLine(cx + 5.5, cy - 5.5, cx + 5.5, cy - 1.5, 1.2, true, col, a);
        },
        .comment => {
            platform.drawLine(cx - 1.0, cy - 5.0, cx - 4.0, cy + 5.0, 1.2, true, col, a);
            platform.drawLine(cx + 3.5, cy - 5.0, cx + 0.5, cy + 5.0, 1.2, true, col, a);
        },
        .select_all => {
            platform.drawRoundedRect(cx - 6.0, cy - 6.0, 12.0, 12.0, 2.0, 1.1, col, a);
            platform.drawRoundedRect(cx - 3.0, cy - 3.0, 6.0, 6.0, 1.0, 0, col, @intCast(@as(u32, a) * 6 / 10));
        },
        .definition => {
            platform.drawLine(cx - 5.0, cy, cx + 4.5, cy, 1.2, true, col, a);
            platform.drawLine(cx + 1.0, cy - 3.5, cx + 5.0, cy, 1.2, true, col, a);
            platform.drawLine(cx + 1.0, cy + 3.5, cx + 5.0, cy, 1.2, true, col, a);
        },
        .command => {
            platform.drawLine(cx - 5.0, cy - 3.5, cx - 1.5, cy, 1.2, true, col, a);
            platform.drawLine(cx - 1.5, cy, cx - 5.0, cy + 3.5, 1.2, true, col, a);
            platform.drawLine(cx + 0.5, cy + 4.0, cx + 5.5, cy + 4.0, 1.2, true, col, a);
        },
        .terminal => {
            platform.drawRoundedRect(cx - 6.0, cy - 5.0, 12.0, 10.0, 2.0, 1.1, col, a);
            platform.drawLine(cx - 3.5, cy - 2.0, cx - 1.0, cy, 1.1, true, col, a);
            platform.drawLine(cx - 1.0, cy, cx - 3.5, cy + 2.0, 1.1, true, col, a);
        },
    }
}
