const std = @import("std");
const Rect = @import("../workspace/pane_tree.zig").Rect;

/// Evaluates a cubic-bezier easing curve `(x1, y1, x2, y2)` at normalized time `t`.
pub fn cubicBezier(x1: f32, y1: f32, x2: f32, y2: f32, t_in: f32) f32 {
    if (t_in <= 0.0) return 0.0;
    if (t_in >= 1.0) return 1.0;
    const t = t_in;
    const cx = 3.0 * x1;
    const bx = 3.0 * (x2 - x1) - cx;
    const ax = 1.0 - cx - bx;
    const cy = 3.0 * y1;
    const by = 3.0 * (y2 - y1) - cy;
    const ay = 1.0 - cy - by;

    var lo: f32 = 0.0;
    var hi: f32 = 1.0;
    var u: f32 = t;
    for (0..6) |_| {
        const x = ((ax * u + bx) * u + cx) * u - t;
        if (@abs(x) < 1e-5) break;
        if (x < 0.0) lo = u else hi = u;
        const dx = (3.0 * ax * u + 2.0 * bx) * u + cx;
        if (@abs(dx) > 1e-5) {
            const next = u - x / dx;
            u = if (next > lo and next < hi) next else 0.5 * (lo + hi);
        } else {
            u = 0.5 * (lo + hi);
        }
    }
    return std.math.clamp(((ay * u + by) * u + cy) * u, 0.0, 1.0);
}

/// Strong ease-out curve for entrances, exits, popovers, and button feedback.
pub fn easeOut(t: f32) f32 {
    return cubicBezier(0.23, 1.0, 0.32, 1.0, t);
}

/// Strong ease-in-out curve for on-screen morphs and transitions.
pub fn easeInOut(t: f32) f32 {
    return cubicBezier(0.77, 0.0, 0.175, 1.0, t);
}

/// Drawer / sheet curve matching Apple/Ionic responsive deceleration.
pub fn easeDrawer(t: f32) f32 {
    return cubicBezier(0.32, 0.72, 0.0, 1.0, t);
}

/// Critically damped (damping = 1.0) 1D spring that preserves velocity across mid-flight retargets.
pub const Spring1D = struct {
    pos: f32 = 0,
    vel: f32 = 0,

    pub fn snap(self: *Spring1D, value: f32) void {
        self.pos = value;
        self.vel = 0;
    }

    pub fn step(self: *Spring1D, target: f32, response_s: f32, dt_s: f32, eps: f32) bool {
        const clamped_dt = std.math.clamp(dt_s, 0.0005, 0.05);
        const omega = 4.0 / @max(response_s, 0.02);
        const exp_t = @exp(-omega * clamped_dt);
        const disp = self.pos - target;
        const c1 = disp;
        const c2 = self.vel + omega * disp;
        const new_pos = target + (c1 + c2 * clamped_dt) * exp_t;
        const new_vel = (self.vel - omega * c2 * clamped_dt) * exp_t;
        if (@abs(target - new_pos) <= eps and @abs(new_vel) <= eps * 8.0) {
            self.pos = target;
            self.vel = 0;
            return false;
        }
        self.pos = new_pos;
        self.vel = new_vel;
        return true;
    }
};

/// Frame-rate independent exponential smoothing toward `target`.
pub fn expSmooth(current: *f32, target: f32, dt_ms: f32, tau_ms: f32, eps: f32) bool {
    const diff = target - current.*;
    if (@abs(diff) <= eps) {
        current.* = target;
        return false;
    }
    const alpha = 1.0 - @exp(-@min(@max(dt_ms, 0.1), 50.0) / @max(tau_ms, 1.0));
    current.* += diff * alpha;
    if (@abs(target - current.*) <= eps) {
        current.* = target;
        return false;
    }
    return true;
}

/// Scales `bounds` uniformly around `(origin_x, origin_y)` for origin-aware popovers and menus.
pub fn originScaleRect(bounds: Rect, origin_x: f32, origin_y: f32, scale: f32) Rect {
    return .{
        .x = origin_x + (bounds.x - origin_x) * scale,
        .y = origin_y + (bounds.y - origin_y) * scale,
        .width = bounds.width * scale,
        .height = bounds.height * scale,
    };
}

test "motion curves hit endpoints and remain monotonic" {
    try std.testing.expectEqual(@as(f32, 0.0), easeOut(0.0));
    try std.testing.expectEqual(@as(f32, 1.0), easeOut(1.0));
    try std.testing.expectEqual(@as(f32, 0.0), easeInOut(0.0));
    try std.testing.expectEqual(@as(f32, 1.0), easeInOut(1.0));
    try std.testing.expect(easeOut(0.25) > 0.5);
    try std.testing.expect(easeOut(0.5) > easeOut(0.25));
}

test "critically damped spring converges and preserves velocity on retarget" {
    var s: Spring1D = .{};
    var steps: usize = 0;
    while (s.step(100.0, 0.16, 0.016, 0.25)) : (steps += 1) {
        try std.testing.expect(steps < 120);
        try std.testing.expect(s.pos <= 100.25);
    }
    try std.testing.expectEqual(@as(f32, 100.0), s.pos);
    try std.testing.expectEqual(@as(f32, 0.0), s.vel);

    // Mid-flight reversal should carry positive momentum briefly before reversing cleanly.
    var s2: Spring1D = .{};
    _ = s2.step(200.0, 0.17, 0.016, 0.25);
    _ = s2.step(200.0, 0.17, 0.016, 0.25);
    const v_before = s2.vel;
    try std.testing.expect(v_before > 0);
    _ = s2.step(0.0, 0.17, 0.016, 0.25);
    try std.testing.expect(s2.vel < v_before);
}
