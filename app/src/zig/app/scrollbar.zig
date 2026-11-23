const std = @import("std");
const platform = @import("../windows/platform.zig");
const theme = @import("../workspace/theme.zig");
const pane_tree = @import("../workspace/pane_tree.zig");

pub const Rect = pane_tree.Rect;

const hit_thickness: f32 = 12.0;
const track_thickness: f32 = 9.0;
const min_thumb: f32 = 28.0;

pub const Orientation = enum { vertical, horizontal };

pub const Target = union(enum) {
    none,
    sidebar_v,
    editor_v: u32,
    editor_h: u32,

    pub fn eql(a: Target, b: Target) bool {
        return std.meta.eql(a, b);
    }
};

pub const HitPart = enum { none, thumb, track_before, track_after };

pub const HitResult = struct {
    part: HitPart = .none,
    grab_offset: f32 = 0,
};

pub const Metrics = struct {
    hit_rect: Rect,
    track_rect: Rect,
    thumb_rect: Rect,
    max_scroll: f32,
    viewport_len: f32,
    scrollable: bool,
};

fn lerp(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

fn clamp01(v: f32) f32 {
    return @min(@max(v, 0.0), 1.0);
}

fn alpha8(v: f32) u8 {
    return @intFromFloat(@round(@min(@max(v, 0.0), 255.0)));
}

pub fn computeVertical(viewport: Rect, content_len: f32, scroll: f32, hover_t: f32, has_h_bar: bool) Metrics {
    const max_scroll = @max(content_len - viewport.height, 0.0);
    const scrollable = content_len > viewport.height + 1.0 and viewport.height > 48.0;
    const top_pad: f32 = 4.0;
    const bottom_pad: f32 = if (has_h_bar) 12.0 else 4.0;
    const right = viewport.x + viewport.width;
    const track = Rect{
        .x = right - track_thickness - 1.0,
        .y = viewport.y + top_pad,
        .width = track_thickness,
        .height = @max(viewport.height - top_pad - bottom_pad, 1.0),
    };
    const thickness = 4.0 + 3.0 * clamp01(hover_t);
    const thumb_len = @min(@max(track.height * (viewport.height / @max(content_len, 1.0)), min_thumb), track.height);
    const ratio = if (max_scroll > 0) clamp01(scroll / max_scroll) else 0.0;
    return .{
        .hit_rect = .{ .x = right - hit_thickness, .y = viewport.y, .width = hit_thickness, .height = viewport.height },
        .track_rect = track,
        .thumb_rect = .{
            .x = track.x + track.width - thickness - 1.0,
            .y = track.y + (track.height - thumb_len) * ratio,
            .width = thickness,
            .height = thumb_len,
        },
        .max_scroll = max_scroll,
        .viewport_len = viewport.height,
        .scrollable = scrollable,
    };
}

pub fn computeHorizontal(viewport: Rect, content_len: f32, scroll: f32, hover_t: f32, has_v_bar: bool) Metrics {
    const max_scroll = @max(content_len - viewport.width, 0.0);
    const scrollable = content_len > viewport.width + 1.0 and viewport.width > 48.0;
    const left_pad: f32 = 4.0;
    const right_pad: f32 = if (has_v_bar) 12.0 else 4.0;
    const bottom = viewport.y + viewport.height;
    const track = Rect{
        .x = viewport.x + left_pad,
        .y = bottom - track_thickness - 1.0,
        .width = @max(viewport.width - left_pad - right_pad, 1.0),
        .height = track_thickness,
    };
    const thickness = 4.0 + 3.0 * clamp01(hover_t);
    const thumb_len = @min(@max(track.width * (viewport.width / @max(content_len, 1.0)), min_thumb), track.width);
    const ratio = if (max_scroll > 0) clamp01(scroll / max_scroll) else 0.0;
    return .{
        .hit_rect = .{
            .x = viewport.x,
            .y = bottom - hit_thickness,
            .width = viewport.width - (if (has_v_bar) @as(f32, 10.0) else 0.0),
            .height = hit_thickness,
        },
        .track_rect = track,
        .thumb_rect = .{
            .x = track.x + (track.width - thumb_len) * ratio,
            .y = track.y + track.height - thickness - 1.0,
            .width = thumb_len,
            .height = thickness,
        },
        .max_scroll = max_scroll,
        .viewport_len = viewport.width,
        .scrollable = scrollable,
    };
}

pub fn hitTest(m: Metrics, o: Orientation, px: f32, py: f32) HitResult {
    if (!m.scrollable or !m.hit_rect.contains(px, py)) return .{};
    const pos = if (o == .vertical) py else px;
    const start = if (o == .vertical) m.thumb_rect.y else m.thumb_rect.x;
    const len = if (o == .vertical) m.thumb_rect.height else m.thumb_rect.width;
    if (pos >= start and pos <= start + len) return .{ .part = .thumb, .grab_offset = pos - start };
    return .{ .part = if (pos < start) .track_before else .track_after };
}

pub fn pointerToScroll(m: Metrics, o: Orientation, pointer_pos: f32, grab_offset: f32) f32 {
    const track_start = if (o == .vertical) m.track_rect.y else m.track_rect.x;
    const track_len = if (o == .vertical) m.track_rect.height else m.track_rect.width;
    const thumb_len = if (o == .vertical) m.thumb_rect.height else m.thumb_rect.width;
    const free = @max(track_len - thumb_len, 1.0);
    return clamp01((pointer_pos - grab_offset - track_start) / free) * m.max_scroll;
}

pub fn render(m: Metrics, o: Orientation, cp: theme.ChromePalette, hover_t: f32, dragging: bool, activity_t: f32) void {
    if (!m.scrollable) return;
    const h = clamp01(hover_t);

    if (h > 0.02) {
        const tr = m.track_rect;
        platform.drawRoundedRect(tr.x, tr.y, tr.width, tr.height, 4.5, 0, theme.mix(cp.pane_bg, cp.text_primary, 0.045), alpha8(125.0 * h));
        platform.drawRoundedRect(tr.x, tr.y, tr.width, tr.height, 4.5, 1.0, cp.border, alpha8(70.0 * h));
    }

    const rest_alpha = 58.0 + 52.0 * clamp01(activity_t);
    var alpha = lerp(rest_alpha, 168.0, h);
    var color = theme.mix(cp.text_muted, cp.text_primary, 0.45 * h);
    if (dragging) {
        alpha = 220.0;
        color = cp.text_primary;
    }

    const th = m.thumb_rect;
    const thickness = if (o == .vertical) th.width else th.height;
    platform.drawRoundedRect(th.x, th.y, th.width, th.height, thickness * 0.5, 0, color, alpha8(alpha));
}

pub const ScrollbarManager = struct {
    hovered: Target = .none,
    dragging: Target = .none,
    drag_grab_offset: f32 = 0,
    hover_t: f32 = 0,
    activity_t: f32 = 0,
    last_tick_ms: i64 = 0,
    last_activity_ms: i64 = 0,

    pub fn notifyScroll(self: *ScrollbarManager, now: i64) void {
        self.activity_t = 1.0;
        self.last_activity_ms = now;
        self.last_tick_ms = now;
    }

    pub fn hoverFor(self: *const ScrollbarManager, t: Target) f32 {
        if (t.eql(self.dragging) or t.eql(self.hovered)) return self.hover_t;
        return 0.0;
    }

    pub fn isDragging(self: *const ScrollbarManager, t: Target) bool {
        return t.eql(self.dragging) and self.dragging != .none;
    }

    pub fn setHovered(self: *ScrollbarManager, t: Target, now: i64) bool {
        if (t.eql(self.hovered)) return false;
        self.hovered = t;
        self.last_tick_ms = now;
        return true;
    }

    /// Advances animations. Returns true while another frame is required.
    pub fn tick(self: *ScrollbarManager, now: i64) bool {
        var dt: f32 = @floatFromInt(now - self.last_tick_ms);
        if (self.last_tick_ms == 0 or dt < 1.0) dt = 16.0;
        dt = @min(dt, 48.0);
        self.last_tick_ms = now;

        const active = self.hovered != .none or self.dragging != .none;
        const target: f32 = if (active) 1.0 else 0.0;
        if (self.hover_t < target) {
            self.hover_t = @min(target, self.hover_t + dt / 110.0);
        } else if (self.hover_t > target) {
            self.hover_t = @max(target, self.hover_t - dt / 110.0);
        }

        if (self.dragging != .none) {
            self.activity_t = 1.0;
            self.last_activity_ms = now;
        } else if (now - self.last_activity_ms > 500) {
            self.activity_t = @max(0.0, self.activity_t - dt / 900.0);
        }

        return self.hover_t != target or self.activity_t > 0.001 or self.dragging != .none;
    }
};

test "vertical scrollbar geometry maps scroll to thumb and back" {
    const vp = Rect{ .x = 0, .y = 0, .width = 400, .height = 300 };
    const m0 = computeVertical(vp, 1200, 0, 0, false);
    try std.testing.expect(m0.scrollable);
    try std.testing.expectEqual(@as(f32, 900), m0.max_scroll);
    const m1 = computeVertical(vp, 1200, 900, 0, false);
    try std.testing.expect(m1.thumb_rect.y > m0.thumb_rect.y);
    const back = pointerToScroll(m1, .vertical, m1.thumb_rect.y + 3.0, 3.0);
    try std.testing.expectApproxEqAbs(@as(f32, 900), back, 1.0);
    const fit = computeVertical(vp, 200, 0, 0, false);
    try std.testing.expect(!fit.scrollable);
}
