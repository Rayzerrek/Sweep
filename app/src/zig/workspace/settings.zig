const std = @import("std");
const theme = @import("theme.zig");

pub const UiMetrics = struct {
    titlebar_height: f32,
    sidebar_width: f32,
    pane_header_height: f32,
    pane_gap: f32,
    workspace_padding: f32,
    gutter_padding: f32,
    code_padding_left: f32,

    pub fn forSidebar(sidebar_w: f32) UiMetrics {
        return .{
            .titlebar_height = 42,
            .sidebar_width = sidebar_w,
            .pane_header_height = 28,
            .pane_gap = 6,
            .workspace_padding = 6,
            .gutter_padding = 14,
            .code_padding_left = 12,
        };
    }
};

/// Windows 11 backdrop material; backing values match `SweepBackdropMode`.
pub const Backdrop = enum(u8) {
    off = 0,
    mica = 1,
    mica_alt = 2,
    acrylic = 3,

    pub fn parse(name: []const u8) ?Backdrop {
        return names.get(name);
    }

    const names = std.StaticStringMap(Backdrop).initComptime(.{
        .{ "off", .off },
        .{ "none", .off },
        .{ "mica", .mica },
        .{ "mica_alt", .mica_alt },
        .{ "micaAlt", .mica_alt },
        .{ "acrylic", .acrylic },
    });
};

pub const Settings = struct {
    theme: theme.Choice = .auto,
    backdrop: Backdrop = .mica_alt,
    inactive_pane_dim: bool = true,
    mouse_hide_while_typing: bool = true,
    syntax_highlighting: bool = true,
    font_family: [128]u8 = initFontFamily("Cascadia Code"),
    editor_font_size: u8 = 14,
    terminal_font_size: u8 = 13,
    tab_size: u8 = 2,
    insert_spaces: bool = true,
    format_on_save: bool = true,
    show_line_numbers: bool = true,
    word_wrap: bool = true,
    highlight_active_line: bool = true,
    cursor_blink: bool = true,
    auto_closing_brackets: bool = true,
    auto_indent: bool = true,
    show_sidebar: bool = true,
    sidebar_width: f32 = 232,

    pub fn fontFamilySlice(self: *const Settings) []const u8 {
        const end = std.mem.indexOfScalar(u8, &self.font_family, 0) orelse self.font_family.len;
        return self.font_family[0..end];
    }

    pub fn setFontFamily(self: *Settings, name: []const u8) void {
        @memset(&self.font_family, 0);
        const len = @min(name.len, self.font_family.len - 1);
        @memcpy(self.font_family[0..len], name[0..len]);
    }

    pub fn metrics(self: *const Settings) UiMetrics {
        return UiMetrics.forSidebar(if (self.show_sidebar) self.sidebar_width else 0);
    }

    fn initFontFamily(comptime name: []const u8) [128]u8 {
        var buf: [128]u8 = @splat(0);
        @memcpy(buf[0..name.len], name);
        return buf;
    }
};

test "settings defaults and metrics" {
    var s = Settings{};
    try std.testing.expectEqualStrings("Cascadia Code", s.fontFamilySlice());
    try std.testing.expectEqual(@as(u8, 14), s.editor_font_size);
    try std.testing.expectEqual(@as(u8, 2), s.tab_size);
    try std.testing.expect(s.word_wrap);
    try std.testing.expectEqual(@as(f32, 232), s.metrics().sidebar_width);
    s.show_sidebar = false;
    try std.testing.expectEqual(@as(f32, 0), s.metrics().sidebar_width);
    try std.testing.expectEqual(Backdrop.mica_alt, s.backdrop);
}

test "backdrop names parse into SweepBackdropMode values" {
    try std.testing.expectEqual(Backdrop.off, Backdrop.parse("off").?);
    try std.testing.expectEqual(Backdrop.off, Backdrop.parse("none").?);
    try std.testing.expectEqual(Backdrop.mica, Backdrop.parse("mica").?);
    try std.testing.expectEqual(Backdrop.mica_alt, Backdrop.parse("mica_alt").?);
    try std.testing.expectEqual(Backdrop.mica_alt, Backdrop.parse("micaAlt").?);
    try std.testing.expectEqual(Backdrop.acrylic, Backdrop.parse("acrylic").?);
    try std.testing.expectEqual(@as(?Backdrop, null), Backdrop.parse("glass"));
}
