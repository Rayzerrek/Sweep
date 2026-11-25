const std = @import("std");

// Win32 reports 120 units per notch; keep fractional rows between events.
remainder: i32 = 0,

pub fn consume(self: *@This(), delta: i32) c_int {
    const scaled = @as(i64, self.remainder) - @as(i64, delta) * 3;
    self.remainder = @intCast(@rem(scaled, 120));
    return @intCast(@divTrunc(scaled, 120));
}

test "terminal wheel keeps fractional rows across events" {
    var wheel: @This() = .{};
    try std.testing.expectEqual(@as(c_int, 0), wheel.consume(15));
    try std.testing.expectEqual(@as(c_int, 0), wheel.consume(15));
    try std.testing.expectEqual(@as(c_int, -1), wheel.consume(10));
    try std.testing.expectEqual(@as(c_int, 3), wheel.consume(-120));
    try std.testing.expectEqual(@as(c_int, 0), wheel.consume(-20));
    try std.testing.expectEqual(@as(c_int, 0), wheel.consume(20));
    try std.testing.expectEqual(@as(i32, 0), wheel.remainder);
}
