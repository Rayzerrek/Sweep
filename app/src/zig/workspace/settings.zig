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

pub const min_print_width = 40;
pub const max_print_width = 240;

/// Mirrors VS Code's `editor.wordWrap`; the backing values cross the C ABI.
pub const WordWrap = enum(u8) {
    off = 0,
    /// Wrap at the viewport width.
    on = 1,
    /// Wrap at the print width, even past the viewport.
    word_wrap_column = 2,
    /// Wrap at whichever of the viewport and print width is narrower.
    bounded = 3,

    /// Accepts exactly VS Code's values so settings can be copied across.
    pub fn parse(name: []const u8) ?WordWrap {
        return names.get(name);
    }

    const names = std.StaticStringMap(WordWrap).initComptime(.{
        .{ "off", .off },
        .{ "on", .on },
        .{ "wordWrapColumn", .word_wrap_column },
        .{ "bounded", .bounded },
    });

    /// Returns the wrap column, or null when lines should not wrap. A missing
    /// print width (`max_line_length = off`) falls back to the viewport.
    pub fn column(self: WordWrap, print_width: ?u16, viewport_cols: u16) ?u16 {
        return switch (self) {
            .off => null,
            .on => viewport_cols,
            .word_wrap_column => print_width orelse viewport_cols,
            .bounded => @min(print_width orelse viewport_cols, viewport_cols),
        };
    }
};

pub const Settings = struct {
    theme: theme.Choice = .auto,
    transparent_background: bool = true,
    inactive_pane_dim: bool = true,
    mouse_hide_while_typing: bool = true,
    syntax_highlighting: bool = true,
    font_family: [128]u8 = initFontFamily("Cascadia Code"),
    editor_font_size: u8 = 14,
    terminal_font_size: u8 = 13,
    tab_size: u8 = 2,
    insert_spaces: bool = true,
    print_width: u16 = 80,
    show_print_width_guide: bool = true,
    format_on_save: bool = true,
    show_line_numbers: bool = true,
    word_wrap: WordWrap = .on,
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
    try std.testing.expectEqual(@as(u16, 80), s.print_width);
    try std.testing.expect(s.show_print_width_guide);
    try std.testing.expectEqual(WordWrap.on, s.word_wrap);
    try std.testing.expectEqual(@as(f32, 232), s.metrics().sidebar_width);
    s.show_sidebar = false;
    try std.testing.expectEqual(@as(f32, 0), s.metrics().sidebar_width);
}

test "word wrap modes pick the VS Code wrap column" {
    try std.testing.expectEqual(@as(?u16, null), WordWrap.off.column(80, 120));
    try std.testing.expectEqual(@as(?u16, 120), WordWrap.on.column(80, 120));
    try std.testing.expectEqual(@as(?u16, 80), WordWrap.word_wrap_column.column(80, 120));
    try std.testing.expectEqual(@as(?u16, 80), WordWrap.word_wrap_column.column(80, 50));
    try std.testing.expectEqual(@as(?u16, 50), WordWrap.word_wrap_column.column(null, 50));
    try std.testing.expectEqual(@as(?u16, 80), WordWrap.bounded.column(80, 120));
    try std.testing.expectEqual(@as(?u16, 50), WordWrap.bounded.column(80, 50));
    try std.testing.expectEqual(@as(?u16, 50), WordWrap.bounded.column(null, 50));
    try std.testing.expectEqual(WordWrap.word_wrap_column, WordWrap.parse("wordWrapColumn").?);
    try std.testing.expectEqual(WordWrap.bounded, WordWrap.parse("bounded").?);
    try std.testing.expectEqual(@as(?WordWrap, null), WordWrap.parse("word_wrap_column"));
    try std.testing.expectEqual(@as(?WordWrap, null), WordWrap.parse("Bounded"));
}
