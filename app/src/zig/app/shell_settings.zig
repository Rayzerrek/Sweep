const std = @import("std");
const c = @import("../windows/platform.zig").c;
const custom = @import("../terminal/custom_shell.zig");

const File = struct {
    version: u32 = 1,
    profiles: []const custom.Profile,
};

pub const Store = struct {
    items: [custom.max_count]custom.Profile = undefined,
    len: usize = 0,
    loaded: ?std.json.Parsed(File) = null,
    writable: bool = true,

    pub fn load(gpa: std.mem.Allocator) !Store {
        var ptr: [*c]u8 = null;
        var len: usize = 0;
        switch (c.sweep_read_shell_profiles(&ptr, &len)) {
            0 => return .{},
            1 => {},
            else => return error.ProfileReadFailed,
        }
        defer c.sweep_free_buffer(ptr);
        const file = try std.json.parseFromSlice(File, gpa, ptr[0..len], .{
            .allocate = .alloc_always,
            .max_value_len = custom.max_command_part_bytes,
        });
        errdefer file.deinit();
        const profiles = file.value.profiles;
        if (file.value.version != 1 or profiles.len > custom.max_count) return error.InvalidProfiles;
        for (profiles, 0..) |profile, i| {
            try profile.validate();
            for (profiles[0..i]) |previous| {
                if (std.ascii.eqlIgnoreCase(previous.name, profile.name)) return error.InvalidProfiles;
            }
        }
        var result: Store = .{ .loaded = file, .len = profiles.len };
        @memcpy(result.items[0..profiles.len], profiles);
        return result;
    }

    pub fn deinit(self: *Store, gpa: std.mem.Allocator) void {
        const initial_len = if (self.loaded) |file| file.value.profiles.len else 0;
        for (self.items[initial_len..self.len]) |profile| {
            gpa.free(profile.name.ptr[0 .. profile.name.len + profile.executable.len + profile.args.len]);
        }
        if (self.loaded) |file| file.deinit();
    }

    pub fn append(self: *Store, gpa: std.mem.Allocator, profile: custom.Profile) !void {
        if (!self.writable or self.len == self.items.len) return error.ProfileWriteFailed;
        const bytes = try std.mem.concat(gpa, u8, &.{ profile.name, profile.executable, profile.args });
        errdefer gpa.free(bytes);
        const name_end = profile.name.len;
        const executable_end = name_end + profile.executable.len;
        self.items[self.len] = .{
            .name = bytes[0..name_end],
            .executable = bytes[name_end..executable_end],
            .args = bytes[executable_end..],
        };
        const json = try std.json.Stringify.valueAlloc(gpa, File{ .profiles = self.items[0 .. self.len + 1] }, .{});
        defer gpa.free(json);
        if (!c.sweep_write_shell_profiles(json.ptr, json.len)) return error.ProfileWriteFailed;
        self.len += 1;
    }
};
