const std = @import("std");
const platform = @import("../windows/platform.zig");
const theme = @import("../workspace/theme.zig");
const pane_tree = @import("../workspace/pane_tree.zig");
const motion = @import("motion.zig");

const Rect = pane_tree.Rect;

pub const default_dwell_ms: i64 = 380;
pub const link_dwell_ms: i64 = 180;
pub const warmup_grace_ms: i64 = 450;
pub const enter_ms: f32 = 125.0;
pub const exit_ms: f32 = 90.0;

pub const Spec = struct {
    key: u64,
    anchor: Rect,
    label: []const u8,
    shortcut: []const u8 = "",
    width_limit: f32 = 520.0,
    dwell_ms: i64 = default_dwell_ms,
    prefer_above: bool = true,
};

pub const Snapshot = struct {
    label_buf: [256]u8 = undefined,
    label_len: usize = 0,
    shortcut_buf: [32]u8 = undefined,
    shortcut_len: usize = 0,
    anchor: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    width_limit: f32 = 520.0,
    prefer_above: bool = true,

    pub fn fromSpec(spec: Spec) Snapshot {
        var snap: Snapshot = .{
            .anchor = spec.anchor,
            .width_limit = spec.width_limit,
            .prefer_above = spec.prefer_above,
        };
        const l_len = clampUtf8Len(spec.label, snap.label_buf.len);
        @memcpy(snap.label_buf[0..l_len], spec.label[0..l_len]);
        snap.label_len = l_len;

        const s_len = clampUtf8Len(spec.shortcut, snap.shortcut_buf.len);
        @memcpy(snap.shortcut_buf[0..s_len], spec.shortcut[0..s_len]);
        snap.shortcut_len = s_len;
        return snap;
    }

    pub fn label(self: *const Snapshot) []const u8 {
        return self.label_buf[0..self.label_len];
    }

    pub fn shortcut(self: *const Snapshot) []const u8 {
        return self.shortcut_buf[0..self.shortcut_len];
    }
};

fn clampUtf8Len(s: []const u8, max_len: usize) usize {
    if (s.len <= max_len) return s.len;
    var n = max_len;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return n;
}

/// Manages pointer tooltip dwell, skip-delay warmup between adjacent targets,
/// and interruptible fade/slide transitions with zero heap allocations.
pub const TooltipState = struct {
    pending_key: u64 = 0,
    active_key: u64 = 0,
    dwell_deadline: ?i64 = null,
    warm_until_ms: ?i64 = null,
    progress: f32 = 0.0,
    showing: bool = false,
    snapshot: Snapshot = .{},

    pub fn setTarget(self: *TooltipState, spec_opt: ?Spec, now_ms: i64, anim_enabled: bool) bool {
        const spec = spec_opt orelse {
            self.pending_key = 0;
            self.dwell_deadline = null;
            if (self.showing) {
                self.showing = false;
                self.warm_until_ms = now_ms + warmup_grace_ms;
                if (!anim_enabled) {
                    self.progress = 0.0;
                    self.active_key = 0;
                }
                return true;
            }
            if (!anim_enabled and self.progress > 0.0) {
                self.progress = 0.0;
                self.active_key = 0;
                return true;
            }
            return false;
        };

        if (spec.key == 0 or spec.label.len == 0) {
            return self.setTarget(null, now_ms, anim_enabled);
        }

        if ((spec.key == self.active_key and self.showing) or (spec.key == self.pending_key and self.dwell_deadline != null)) {
            if (std.mem.eql(u8, self.snapshot.label(), spec.label) and std.mem.eql(u8, self.snapshot.shortcut(), spec.shortcut)) {
                self.snapshot.anchor = spec.anchor;
                self.snapshot.prefer_above = spec.prefer_above;
                self.snapshot.width_limit = spec.width_limit;
            } else {
                self.snapshot = Snapshot.fromSpec(spec);
            }
            if (spec.key == self.active_key and self.showing) {
                self.pending_key = spec.key;
                self.dwell_deadline = null;
            }
            return false;
        }

        const was_showing = self.showing;
        const in_warmup = if (self.warm_until_ms) |until| now_ms <= until else false;
        const was_warm = (was_showing and self.progress > 0.0) or in_warmup;
        self.snapshot = Snapshot.fromSpec(spec);
        self.pending_key = spec.key;

        if (spec.dwell_ms <= 0 or was_warm) {
            self.active_key = spec.key;
            self.dwell_deadline = null;
            self.showing = true;
            self.progress = if (was_warm or !anim_enabled) 1.0 else 0.0;
            return true;
        }

        self.dwell_deadline = now_ms + spec.dwell_ms;
        if (was_showing) {
            self.showing = false;
            self.warm_until_ms = now_ms + warmup_grace_ms;
        } else if (self.progress > 0.0) {
            // Avoid flashing the new label while a previous tooltip is fading out.
            self.progress = 0.0;
            self.active_key = 0;
        }
        return self.progress > 0.0;
    }

    pub fn wake(self: *TooltipState, now_ms: i64, anim_enabled: bool) bool {
        const deadline = self.dwell_deadline orelse return false;
        if (now_ms < deadline) return false;
        self.dwell_deadline = null;
        if (self.pending_key == 0 or self.snapshot.label_len == 0) return false;
        self.active_key = self.pending_key;
        self.showing = true;
        self.progress = if (anim_enabled) 0.0 else 1.0;
        return true;
    }

    pub fn tick(self: *TooltipState, dt_ms: f32, anim_enabled: bool) bool {
        if (self.showing) {
            if (self.progress >= 1.0) return false;
            self.progress = if (anim_enabled) @min(1.0, self.progress + dt_ms / enter_ms) else 1.0;
            return self.progress < 1.0;
        }
        if (self.progress > 0.0) {
            self.progress = if (anim_enabled) @max(0.0, self.progress - dt_ms / exit_ms) else 0.0;
            if (self.progress == 0.0) self.active_key = 0;
            return self.progress > 0.0;
        }
        return false;
    }

    pub fn dismiss(self: *TooltipState) bool {
        const was_visible = self.showing or self.progress > 0.0;
        self.pending_key = 0;
        self.active_key = 0;
        self.dwell_deadline = null;
        self.showing = false;
        self.progress = 0.0;
        self.warm_until_ms = null;
        return was_visible;
    }

    pub fn nextWakeMs(self: *const TooltipState) ?i64 {
        return self.dwell_deadline;
    }

    pub fn render(self: *const TooltipState, client_w: f32, client_h: f32, titlebar_h: f32, cp: theme.ChromePalette) void {
        if (self.progress <= 0.001 or self.snapshot.label_len == 0) return;
        const e = motion.easeOut(self.progress);
        const label = self.snapshot.label();
        const shortcut = self.snapshot.shortcut();
        const anchor = self.snapshot.anchor;

        const sc_w: f32 = if (shortcut.len > 0) platform.measureTextUi(shortcut, 4) + 12.0 else 0.0;
        const gap: f32 = if (sc_w > 0) 8.0 else 0.0;
        const pad_x: f32 = 9.0;
        const max_label_w = @max(0.0, @min(self.snapshot.width_limit, client_w - 24.0 - sc_w - gap - pad_x * 2.0));
        const label_w = @min(max_label_w, platform.measureTextUi(label, 4));
        const w = label_w + gap + sc_w + pad_x * 2.0;
        const h: f32 = 26.0;

        const x = std.math.clamp(anchor.x + anchor.width * 0.5 - w * 0.5, 6.0, @max(6.0, client_w - w - 6.0));
        const above_y = anchor.y - h - 6.0;
        const below_y = anchor.y + anchor.height + 6.0;
        const raw_y = if (self.snapshot.prefer_above)
            (if (above_y >= titlebar_h + 2.0) above_y else below_y)
        else
            (if (below_y + h <= client_h - 6.0) below_y else above_y);
        const y = std.math.clamp(raw_y, 6.0, @max(6.0, client_h - h - 6.0));

        const placed_above = y < anchor.y;
        const slide = (1.0 - e) * (if (placed_above) @as(f32, 3.0) else -3.0);
        const draw_y = y + slide;

        const bg = theme.mix(cp.pane_bg, cp.text_primary, if (cp.is_dark) 0.07 else 0.03);
        const border = theme.mix(bg, cp.text_primary, if (cp.is_dark) 0.22 else 0.16);
        const panel_a: u8 = @intFromFloat(@round(255.0 * e));
        const text_a: u8 = @intFromFloat(@round(248.0 * e));
        const muted_a: u8 = @intFromFloat(@round(235.0 * e));

        platform.drawRoundedRect(x, draw_y, w, h, 6.0, 0, bg, panel_a);
        platform.drawRoundedRect(x + 0.5, draw_y + 0.5, w - 1.0, h - 1.0, 5.5, 1.0, border, panel_a);

        platform.drawTextUi(x + pad_x, draw_y + 5.0, label_w + 2.0, 16.0, label, 4, cp.text_primary, text_a);
        if (sc_w > 0) {
            const sx = x + pad_x + label_w + gap;
            platform.drawRoundedRect(sx, draw_y + 4.5, sc_w, 17.0, 4.0, 0, theme.mix(bg, cp.text_primary, 0.09), panel_a);
            platform.drawRoundedRect(sx + 0.5, draw_y + 5.0, sc_w - 1.0, 16.0, 3.5, 1.0, theme.mix(bg, cp.text_primary, 0.16), panel_a);
            platform.drawTextUi(sx + 6.0, draw_y + 5.0, @max(sc_w - 10.0, 4.0), 16.0, shortcut, 4, cp.text_muted, muted_a);
        }
    }
};

test "tooltip waits for dwell before showing and enters smoothly" {
    var tip: TooltipState = .{};
    const spec: Spec = .{
        .key = 1,
        .anchor = .{ .x = 10, .y = 10, .width = 20, .height = 20 },
        .label = "New File",
        .dwell_ms = default_dwell_ms,
    };

    try std.testing.expect(!tip.setTarget(spec, 1000, true));
    try std.testing.expect(!tip.showing);
    try std.testing.expectEqual(@as(?i64, 1000 + default_dwell_ms), tip.nextWakeMs());
    try std.testing.expect(!tip.wake(1000 + default_dwell_ms - 1, true));
    try std.testing.expect(tip.wake(1000 + default_dwell_ms, true));
    try std.testing.expect(tip.showing);
    try std.testing.expectEqual(@as(f32, 0.0), tip.progress);
    try std.testing.expect(tip.tick(enter_ms * 0.5, true));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), tip.progress, 0.001);
    try std.testing.expect(!tip.tick(enter_ms * 0.5, true));
    try std.testing.expectEqual(@as(f32, 1.0), tip.progress);
}

test "tooltip skips delay and animation on adjacent targets during warmup" {
    var tip: TooltipState = .{};
    const first: Spec = .{ .key = 1, .anchor = .{ .x = 0, .y = 0, .width = 20, .height = 20 }, .label = "New File" };
    const second: Spec = .{ .key = 2, .anchor = .{ .x = 24, .y = 0, .width = 20, .height = 20 }, .label = "New Folder" };

    _ = tip.setTarget(first, 0, true);
    try std.testing.expect(tip.wake(default_dwell_ms, true));
    _ = tip.tick(enter_ms, true);

    // Moving directly to neighbor while visible skips delay and animation.
    try std.testing.expect(tip.setTarget(second, default_dwell_ms + 200, true));
    try std.testing.expect(tip.showing);
    try std.testing.expectEqual(@as(f32, 1.0), tip.progress);
    try std.testing.expectEqualStrings("New Folder", tip.snapshot.label());
    try std.testing.expectEqual(@as(?i64, null), tip.nextWakeMs());

    // Leaving and quickly moving to another target inside warmup grace also skips.
    try std.testing.expect(tip.setTarget(null, 1000, true));
    try std.testing.expect(!tip.showing);
    try std.testing.expect(tip.setTarget(first, 1000 + warmup_grace_ms - 50, true));
    try std.testing.expect(tip.showing);
    try std.testing.expectEqual(@as(f32, 1.0), tip.progress);
}

test "tooltip exit ramps faster, respects reduced motion, and dismisses immediately" {
    var tip: TooltipState = .{};
    const spec: Spec = .{ .key = 7, .anchor = .{ .x = 0, .y = 0, .width = 20, .height = 20 }, .label = "Close Tab", .shortcut = "Ctrl+W" };

    _ = tip.setTarget(spec, 0, true);
    _ = tip.wake(default_dwell_ms, true);
    _ = tip.tick(enter_ms, true);

    // Exit animation runs over exit_ms.
    try std.testing.expect(tip.setTarget(null, 500, true));
    try std.testing.expect(tip.tick(exit_ms * 0.5, true));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), tip.progress, 0.001);
    try std.testing.expect(!tip.tick(exit_ms * 0.5, true));
    try std.testing.expectEqual(@as(f32, 0.0), tip.progress);
    try std.testing.expectEqual(@as(u64, 0), tip.active_key);

    // Reduced motion snaps immediately on wake and leave.
    _ = tip.setTarget(spec, 2000, false);
    try std.testing.expect(tip.wake(2000 + default_dwell_ms, false));
    try std.testing.expectEqual(@as(f32, 1.0), tip.progress);
    try std.testing.expect(tip.setTarget(null, 2500, false));
    try std.testing.expectEqual(@as(f32, 0.0), tip.progress);

    // Dismiss clears immediately including warmup.
    _ = tip.setTarget(spec, 2700, true);
    try std.testing.expect(tip.showing); // still inside warmup from 2500 (2500 + 450 = 2950)
    try std.testing.expect(tip.dismiss());
    try std.testing.expect(!tip.showing);
    try std.testing.expectEqual(@as(f32, 0.0), tip.progress);
    try std.testing.expectEqual(@as(?i64, null), tip.warm_until_ms);
    try std.testing.expect(!tip.dismiss());
}
