const std = @import("std");

pub const max_count = 10;
pub const max_name_bytes = 128;
pub const max_command_part_bytes = 4095;

pub const Profile = struct {
    name: []const u8,
    executable: []const u8,
    args: []const u8 = "",

    pub fn validate(self: Profile) error{ InvalidName, InvalidExecutable, InvalidArguments }!void {
        const name = self.name;
        if (name.len == 0 or name.len > max_name_bytes or !std.unicode.utf8ValidateSlice(name) or
            std.mem.trim(u8, name, " ").len != name.len) return error.InvalidName;
        for (name) |byte| if (byte < 32 or byte == 127) return error.InvalidName;

        const path = self.executable;
        if (!validCommandPart(path) or std.mem.findScalar(u8, path, '"') != null or
            !std.ascii.endsWithIgnoreCase(path, ".exe")) return error.InvalidExecutable;
        switch (std.fs.path.getWin32PathType(u8, path)) {
            .drive_absolute, .unc_absolute => {},
            else => return error.InvalidExecutable,
        }
        if (!validCommandPart(self.args)) return error.InvalidArguments;
    }

    fn validCommandPart(text: []const u8) bool {
        return text.len <= max_command_part_bytes and
            std.unicode.utf8ValidateSlice(text) and std.mem.findScalar(u8, text, 0) == null;
    }
};

pub const List = struct {
    arena: std.heap.ArenaAllocator.State = .{},
    profiles: []const Profile = &.{},

    pub fn deinit(self: List, gpa: std.mem.Allocator) void {
        self.arena.promote(gpa).deinit();
    }
};
