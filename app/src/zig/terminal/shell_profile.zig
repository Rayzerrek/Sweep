const std = @import("std");
const c = @import("../windows/platform.zig").c;

pub const Profile = enum(u32) {
    auto = c.SWEEP_SHELL_AUTO,
    pwsh = c.SWEEP_SHELL_PWSH,
    windows_powershell = c.SWEEP_SHELL_WINDOWS_POWERSHELL,
    cmd = c.SWEEP_SHELL_CMD,
    git_bash = c.SWEEP_SHELL_GIT_BASH,
    wsl = c.SWEEP_SHELL_WSL,

    pub fn label(self: Profile) []const u8 {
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

pub const profiles = std.enums.values(Profile);

pub const Catalog = struct {
    installed: u32,
    preferred: Profile,

    pub fn load() Catalog {
        return .{
            .installed = c.sweep_shell_profiles(),
            .preferred = std.enums.fromInt(Profile, c.sweep_shell_default()) orelse .auto,
        };
    }

    pub fn has(self: Catalog, profile: Profile) bool {
        return self.installed & (@as(u32, 1) << @intCast(@backingInt(profile))) != 0;
    }

    pub fn default(self: Catalog) ?Profile {
        if (self.has(self.preferred)) return self.preferred;
        for (profiles) |profile| {
            if (self.has(profile)) return profile;
        }
        return null;
    }

    pub fn setDefault(self: *Catalog, profile: Profile) bool {
        if (profile == self.preferred) return true;
        if (!c.sweep_shell_set_default(@backingInt(profile))) return false;
        self.preferred = profile;
        return true;
    }
};
