const std = @import("std");

pub const max_count = 10;
pub const max_name_bytes = 128;
pub const max_command_part_bytes = 4095;

pub const Profile = struct {
    name: []const u8,
    executable: []const u8,
    args: []const u8 = "",
};

pub const List = struct {
    arena: std.heap.ArenaAllocator.State = .{},
    profiles: []const Profile = &.{},

    pub fn deinit(self: List, gpa: std.mem.Allocator) void {
        self.arena.promote(gpa).deinit();
    }
};
