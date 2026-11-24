const std = @import("std");
const platform = @import("../windows/platform.zig");
const c = platform.c;
const custom = @import("custom_shell.zig");

pub const Builtin = enum(u32) {
    auto = c.SWEEP_SHELL_AUTO,
    pwsh = c.SWEEP_SHELL_PWSH,
    windows_powershell = c.SWEEP_SHELL_WINDOWS_POWERSHELL,
    cmd = c.SWEEP_SHELL_CMD,
    git_bash = c.SWEEP_SHELL_GIT_BASH,
    wsl = c.SWEEP_SHELL_WSL,

    fn label(self: Builtin) []const u8 {
        return switch (self) {
            .auto => "Automatic",
            .pwsh => "PowerShell 7",
            .windows_powershell => "Windows PowerShell",
            .cmd => "Command Prompt",
            .git_bash => "Git Bash",
            .wsl => "WSL",
        };
    }
};

pub const builtins = std.enums.values(Builtin);

pub const Profile = union(enum) {
    builtin: Builtin,
    custom: *const custom.Profile,

    pub fn label(self: Profile) []const u8 {
        return switch (self) {
            .builtin => |builtin| builtin.label(),
            .custom => |profile| profile.name,
        };
    }
};

pub const Catalog = struct {
    installed: u32,
    preferred: Profile,

    pub fn load(custom_profiles: []const *const custom.Profile) Catalog {
        comptime std.debug.assert(custom.max_name_bytes == c.SWEEP_SHELL_NAME_BYTES);
        var name: [custom.max_name_bytes]u8 = undefined;
        var len: usize = 0;
        const builtin = std.enums.fromInt(Builtin, c.sweep_shell_default(&name, &len)) orelse .auto;
        var catalog: Catalog = .{ .installed = c.sweep_shell_profiles(), .preferred = .{ .builtin = .auto } };
        if (len != 0) {
            for (custom_profiles) |profile| {
                if (std.mem.eql(u8, profile.name, name[0..len])) {
                    catalog.preferred = .{ .custom = profile };
                    break;
                }
            }
        } else if (catalog.has(builtin)) {
            catalog.preferred = .{ .builtin = builtin };
        }
        return catalog;
    }

    pub fn has(self: Catalog, profile: Builtin) bool {
        return self.installed & (@as(u32, 1) << @intCast(@backingInt(profile))) != 0;
    }

    pub fn default(self: Catalog) ?Profile {
        switch (self.preferred) {
            .custom => return self.preferred,
            .builtin => |builtin| if (builtin != .auto) return self.preferred,
        }
        for (builtins) |builtin| {
            if (self.has(builtin)) return .{ .builtin = builtin };
        }
        return null;
    }

    pub fn resolveDefault(custom_profiles: []const *const custom.Profile) ?Profile {
        comptime std.debug.assert(custom.max_name_bytes == c.SWEEP_SHELL_NAME_BYTES);
        var name: [custom.max_name_bytes]u8 = undefined;
        var len: usize = 0;
        const preferred = std.enums.fromInt(Builtin, c.sweep_shell_default(&name, &len)) orelse .auto;
        if (len != 0) {
            for (custom_profiles) |profile| {
                if (std.mem.eql(u8, profile.name, name[0..len])) return .{ .custom = profile };
            }
        } else if (preferred != .auto and c.sweep_shell_available(@backingInt(preferred))) {
            return .{ .builtin = preferred };
        }
        for (builtins) |builtin| {
            if (builtin != .auto and c.sweep_shell_available(@backingInt(builtin))) return .{ .builtin = builtin };
        }
        return null;
    }

    pub fn setDefault(self: *Catalog, profile: Profile) bool {
        const saved = switch (profile) {
            .builtin => |builtin| c.sweep_shell_set_default(@backingInt(builtin), platform.text("")),
            .custom => |shell| c.sweep_shell_set_default(c.SWEEP_SHELL_AUTO, platform.text(shell.name)),
        };
        if (!saved) return false;
        self.preferred = profile;
        return true;
    }
};
