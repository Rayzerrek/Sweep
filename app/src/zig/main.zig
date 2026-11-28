const std = @import("std");
const platform = @import("windows/platform.zig");
const app_mod = @import("app/application.zig");

pub fn main() void {
    var smoke_test = false;
    const argc = platform.c.sweep_get_args_count();
    var arg_buf: [256]u8 = undefined;
    var i: usize = 1;
    while (i < argc) : (i += 1) {
        var len: usize = 0;
        if (platform.c.sweep_get_arg(i, &arg_buf, arg_buf.len, &len)) {
            if (std.mem.eql(u8, arg_buf[0..len], "--smoke-test")) {
                smoke_test = true;
                break;
            }
        }
    }

    const gpa = std.heap.c_allocator;
    const app = app_mod.init(gpa) catch std.process.exit(1);
    defer app_mod.deinit(app);

    const exit_code = app_mod.run(app, smoke_test) catch 1;
    if (exit_code != 0) std.process.exit(@intCast(@as(u32, @bitCast(exit_code)) & 0xFF));
}
