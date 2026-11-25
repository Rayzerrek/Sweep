const std = @import("std");
const Rect = @import("../workspace/pane_tree.zig").Rect;

/// Strong ease-out curve for entrances, exits, popovers, and button feedback.
pub fn easeOut(t: f32) f32 {
    const x = std.math.clamp(t, 0.0, 1.0);
    const inv = 1.0 - x;
    return 1.0 - inv * inv * inv * inv;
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

/// Queue same-direction wheel input, but reverse from the displayed position,
/// not from a destination the user hasn't reached yet.
pub fn wheelTarget(current: f32, target: f32, delta: f32) f32 {
    const pending = target - current;
    const reverses = (delta < 0 and pending > 0) or (delta > 0 and pending < 0);
    return (if (reverses) current else target) + delta;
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

test "wheel input queues in the same direction and reverses from what's visible" {
    try std.testing.expectEqual(@as(f32, 180), wheelTarget(100, 140, 40));
    try std.testing.expectEqual(@as(f32, 60), wheelTarget(100, 140, -40));
    try std.testing.expectEqual(@as(f32, 20), wheelTarget(100, 60, -40));
    try std.testing.expectEqual(@as(f32, 140), wheelTarget(100, 60, 40));
    try std.testing.expectEqual(@as(f32, 140), wheelTarget(100, 140, 0));
}

test "scroll smoothing advances equally at different frame rates" {
    var slow: f32 = 0;
    var fast: f32 = 0;
    _ = expSmooth(&slow, 120, 16, 28, 0.35);
    _ = expSmooth(&fast, 120, 8, 28, 0.35);
    _ = expSmooth(&fast, 120, 8, 28, 0.35);
    try std.testing.expectApproxEqAbs(slow, fast, 0.001);
    for (0..20) |_| _ = expSmooth(&slow, 120, 16, 28, 0.35);
    try std.testing.expectEqual(@as(f32, 120), slow);
    try std.testing.expect(!expSmooth(&slow, 120, 16, 28, 0.35));
}

test "motion curves hit endpoints and remain monotonic" {
    try std.testing.expectEqual(@as(f32, 0.0), easeOut(0.0));
    try std.testing.expectEqual(@as(f32, 1.0), easeOut(1.0));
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
