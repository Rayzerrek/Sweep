const std = @import("std");
const theme = @import("theme.zig");

pub const UiDensity = enum(u32) {
    compact = 0,
    comfortable = 1,
    spacious = 2,

    pub fn label(self: UiDensity) []const u8 {
        return switch (self) {
            .compact => "Compact",
            .comfortable => "Comfortable",
            .spacious => "Spacious",
        };
    }
};

pub const UiMetrics = struct {
    titlebar_height: f32,
    sidebar_width: f32,
    statusbar_height: f32,
    pane_header_height: f32,
    pane_gap: f32,
    workspace_padding: f32,
    tab_height: f32,
    tab_max_width: f32,
    gutter_padding: f32,
    code_padding_left: f32,

    pub fn fromDensity(density: UiDensity, sidebar_w: f32) UiMetrics {
        return switch (density) {
            .compact => .{
                .titlebar_height = 36,
                .sidebar_width = sidebar_w,
                .statusbar_height = 22,
                .pane_header_height = 24,
                .pane_gap = 1,
                .workspace_padding = 0,
                .tab_height = 28,
                .tab_max_width = 200,
                .gutter_padding = 10,
                .code_padding_left = 10,
            },
            .comfortable => .{
                .titlebar_height = 40,
                .sidebar_width = sidebar_w,
                .statusbar_height = 24,
                .pane_header_height = 28,
                .pane_gap = 4,
                .workspace_padding = 4,
                .tab_height = 30,
                .tab_max_width = 216,
                .gutter_padding = 14,
                .code_padding_left = 12,
            },
            .spacious => .{
                .titlebar_height = 44,
                .sidebar_width = sidebar_w,
                .statusbar_height = 26,
                .pane_header_height = 32,
                .pane_gap = 6,
                .workspace_padding = 8,
                .tab_height = 32,
                .tab_max_width = 230,
                .gutter_padding = 16,
                .code_padding_left = 14,
            },
        };
    }
};

pub const Settings = struct {
    theme_index: usize = theme.default_dark_index,
    ui_density: UiDensity = .comfortable,
    font_family: [128]u8 = initFontFamily("Cascadia Code"),
    editor_font_size: u8 = 14,
    terminal_font_size: u8 = 13,
    tab_size: u8 = 4,
    insert_spaces: bool = true,
    show_line_numbers: bool = true,
    highlight_active_line: bool = true,
    cursor_blink: bool = true,
    show_sidebar: bool = true,
    show_minimap: bool = false,
    sidebar_width: f32 = 232,
    default_shell: [64]u8 = initShell("pwsh"),

    pub fn fontFamilySlice(self: *const Settings) []const u8 {
        const end = std.mem.indexOfScalar(u8, &self.font_family, 0) orelse self.font_family.len;
        return self.font_family[0..end];
    }

    pub fn setFontFamily(self: *Settings, name: []const u8) void {
        @memset(&self.font_family, 0);
        const len = @min(name.len, self.font_family.len - 1);
        @memcpy(self.font_family[0..len], name[0..len]);
    }

    pub fn defaultShellSlice(self: *const Settings) []const u8 {
        const end = std.mem.indexOfScalar(u8, &self.default_shell, 0) orelse self.default_shell.len;
        return self.default_shell[0..end];
    }

    pub fn setDefaultShell(self: *Settings, name: []const u8) void {
        @memset(&self.default_shell, 0);
        const len = @min(name.len, self.default_shell.len - 1);
        @memcpy(self.default_shell[0..len], name[0..len]);
    }

    pub fn metrics(self: *const Settings) UiMetrics {
        return UiMetrics.fromDensity(self.ui_density, if (self.show_sidebar) self.sidebar_width else 0);
    }

    pub fn activeTheme(self: *const Settings) theme.Theme {
        return theme.getTheme(self.theme_index);
    }

    fn initFontFamily(comptime name: []const u8) [128]u8 {
        var buf: [128]u8 = @splat(0);
        @memcpy(buf[0..name.len], name);
        return buf;
    }

    fn initShell(comptime name: []const u8) [64]u8 {
        var buf: [64]u8 = @splat(0);
        @memcpy(buf[0..name.len], name);
        return buf;
    }
};

test "settings defaults and metrics" {
    var s = Settings{};
    try std.testing.expectEqualStrings("Cascadia Code", s.fontFamilySlice());
    try std.testing.expectEqual(@as(u8, 14), s.editor_font_size);
    try std.testing.expectEqual(@as(f32, 232), s.metrics().sidebar_width);
    s.show_sidebar = false;
    try std.testing.expectEqual(@as(f32, 0), s.metrics().sidebar_width);
}
