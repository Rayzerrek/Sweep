const std = @import("std");
comptime {
    _ = @import("setup_core.zig");
}

extern fn sweep_setup_run() callconv(.c) c_int;

pub fn main() void {
    const code = sweep_setup_run();
    if (code != 0) std.process.exit(@intCast(@as(u32, @bitCast(code)) & 0xFF));
}
