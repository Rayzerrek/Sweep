const std = @import("std");
const c = @import("../windows/platform.zig").c;
const custom = @import("../terminal/custom_shell.zig");

const File = struct {
    version: u32 = 1,
    profiles: []const custom.Profile,
    hidden_builtins: u32 = 0,
    hidden_custom: []const []const u8 = &.{},
};

pub const Store = struct {
    items: [custom.max_count]custom.Profile = undefined,
    len: usize = 0,
    loaded: ?std.json.Parsed(File) = null,
    writable: bool = true,
    hidden_builtins: u32 = 0,
    hidden_custom: []const []const u8 = &.{},
    edited_hidden_custom: ?[][]const u8 = null,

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
        var result: Store = .{
            .loaded = file,
            .len = profiles.len,
            .hidden_builtins = file.value.hidden_builtins,
            .hidden_custom = file.value.hidden_custom,
        };
        @memcpy(result.items[0..profiles.len], profiles);
        return result;
    }

    pub fn deinit(self: *Store, gpa: std.mem.Allocator) void {
        const initial_len = if (self.loaded) |file| file.value.profiles.len else 0;
        for (self.items[initial_len..self.len]) |profile| {
            gpa.free(profile.name.ptr[0 .. profile.name.len + profile.executable.len + profile.args.len]);
        }
        if (self.edited_hidden_custom) |names| gpa.free(names);
        if (self.loaded) |file| file.deinit();
    }

    fn write(self: *const Store, gpa: std.mem.Allocator, len: usize, hidden_builtins: u32, hidden_custom: []const []const u8) !void {
        if (!self.writable) return error.ProfileWriteFailed;
        const json = try std.json.Stringify.valueAlloc(gpa, File{
            .profiles = self.items[0..len],
            .hidden_builtins = hidden_builtins,
            .hidden_custom = hidden_custom,
        }, .{});
        defer gpa.free(json);
        if (!c.sweep_write_shell_profiles(json.ptr, json.len)) return error.ProfileWriteFailed;
    }

    pub fn setHiddenBuiltin(self: *Store, gpa: std.mem.Allocator, bit: u32, hidden: bool) !void {
        const mask = if (hidden) self.hidden_builtins | bit else self.hidden_builtins & ~bit;
        try self.write(gpa, self.len, mask, self.hidden_custom);
        self.hidden_builtins = mask;
    }

    fn hiddenIndex(self: *const Store, name: []const u8) ?usize {
        for (self.hidden_custom, 0..) |saved, i| {
            if (std.ascii.eqlIgnoreCase(saved, name)) return i;
        }
        return null;
    }

    pub fn isHiddenCustom(self: *const Store, name: []const u8) bool {
        return self.hiddenIndex(name) != null;
    }

    // name belongs to an app profile and outlives the edited list.
    pub fn setHiddenCustom(self: *Store, gpa: std.mem.Allocator, name: []const u8, hidden: bool) !void {
        const index = self.hiddenIndex(name);
        if ((index != null) == hidden) return;
        const count = self.hidden_custom.len;
        const names = try gpa.alloc([]const u8, if (hidden) count + 1 else count - 1);
        errdefer gpa.free(names);
        if (index) |i| {
            @memcpy(names[0..i], self.hidden_custom[0..i]);
            @memcpy(names[i..], self.hidden_custom[i + 1 ..]);
        } else {
            @memcpy(names[0..count], self.hidden_custom);
            names[count] = name;
        }
        try self.write(gpa, self.len, self.hidden_builtins, names);
        if (self.edited_hidden_custom) |old| gpa.free(old);
        self.edited_hidden_custom = names;
        self.hidden_custom = names;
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
        try self.write(gpa, self.len + 1, self.hidden_builtins, self.hidden_custom);
        self.len += 1;
    }
};
