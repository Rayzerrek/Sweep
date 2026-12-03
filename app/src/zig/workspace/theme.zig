const std = @import("std");
const syntax = @import("../editor/syntax.zig");

pub const Choice = enum(u8) {
    dark = 0,
    light = 1,
    auto = 2,

    pub fn resolvesDark(self: Choice, system_is_dark: bool) bool {
        return switch (self) {
            .auto => system_is_dark,
            .dark => true,
            .light => false,
        };
    }

    pub fn appearanceFor(self: Choice, system_is_dark: bool) *const Appearance {
        return if (self.resolvesDark(system_is_dark)) &graphite else &paper;
    }

    pub fn appearance(self: Choice) *const Appearance {
        return self.appearanceFor(true);
    }
};

pub const Appearance = struct {
    terminal: Theme,
    chrome: ChromePalette,
    syntax: SyntaxPalette,

    fn fromTheme(comptime preset: Theme) Appearance {
        return .{
            .terminal = preset,
            .chrome = preset.chromePalette(),
            .syntax = preset.syntaxPalette(),
        };
    }
};

pub const TokenKind = syntax.TokenKind;

pub const ChromePalette = struct {
    window_bg: u32,
    titlebar_bg: u32,
    sidebar_bg: u32,
    border: u32,
    pane_bg: u32,
    pane_header_bg: u32,
    active_tab_bg: u32,
    active_tab_border: u32,
    inactive_tab_hover_bg: u32,
    text_primary: u32,
    text_muted: u32,
    accent: u32,
    is_dark: bool,
};

pub const SyntaxPalette = struct {
    plain: u32,
    keyword: u32,
    type_name: u32,
    string: u32,
    number: u32,
    comment: u32,
    function: u32,
    operator: u32,
    punctuation: u32,
    constant: u32,
    attribute: u32,
    preprocessor: u32,
    gutter_fg: u32,
    gutter_active_fg: u32,
    active_line_bg: u32,
    selection_bg: u32,
    search_match_bg: u32,
    search_active_bg: u32,
    cursor: u32,

    pub fn colorForToken(self: SyntaxPalette, kind: TokenKind) u32 {
        return switch (kind) {
            .plain => self.plain,
            .keyword => self.keyword,
            .type_name => self.type_name,
            .string => self.string,
            .number => self.number,
            .comment => self.comment,
            .function => self.function,
            .operator => self.operator,
            .punctuation => self.punctuation,
            .constant => self.constant,
            .attribute => self.attribute,
            .preprocessor => self.preprocessor,
        };
    }
};

pub const Theme = struct {
    name: []const u8,
    subtitle: []const u8,
    is_dark: bool,
    background: u32,
    foreground: u32,
    cursor: u32,
    selection_background: u32,
    accent: u32,
    ansi: [16]u32,

    pub fn chromePalette(self: Theme) ChromePalette {
        // Keep the content canvas and syntax/terminal colors independent from the chrome.
        const dark = self.is_dark;
        const base: u32 = if (dark) 0x202020 else 0xF3F3F3;
        const ink: u32 = if (dark) 0xF5F5F5 else 0x1B1B1B;
        const accent: u32 = if (dark) 0xC4C4C4 else 0x525252;
        return .{
            .window_bg = base,
            .titlebar_bg = base,
            .sidebar_bg = mix(base, 0xFFFFFF, if (dark) 0.035 else 0.65),
            .border = mix(base, ink, 0.16),
            .pane_bg = self.background,
            .pane_header_bg = mix(base, ink, 0.04),
            .active_tab_bg = if (dark) 0x343434 else 0xFFFFFF,
            .active_tab_border = mix(base, accent, 0.38),
            .inactive_tab_hover_bg = mix(base, ink, 0.08),
            .text_primary = ink,
            .text_muted = if (dark) 0xB8B8B8 else 0x616161,
            .accent = accent,
            .is_dark = dark,
        };
    }

    pub fn syntaxPalette(self: Theme) SyntaxPalette {
        const bg = self.background;
        const fg = self.foreground;
        if (self.is_dark) {
            return .{
                .plain = fg,
                .keyword = self.ansi[5], // magenta/purple
                .type_name = self.ansi[3], // yellow
                .string = self.ansi[2], // green
                .number = self.ansi[9], // bright red/orange
                .comment = mix(fg, bg, 0.50),
                .function = self.ansi[4], // blue
                .operator = self.ansi[6], // cyan
                .punctuation = mix(fg, bg, 0.24),
                .constant = self.ansi[13], // bright magenta
                .attribute = self.ansi[14], // bright cyan
                .preprocessor = self.ansi[1], // red/coral
                .gutter_fg = mix(fg, bg, 0.55),
                .gutter_active_fg = fg,
                .active_line_bg = mix(bg, fg, 0.045),
                .selection_bg = self.selection_background,
                .search_match_bg = mix(bg, fg, 0.15),
                .search_active_bg = mix(bg, fg, 0.30),
                .cursor = self.cursor,
            };
        } else {
            return .{
                .plain = fg,
                .keyword = mix(self.ansi[5], 0x000000, 0.15),
                .type_name = mix(self.ansi[3], 0x000000, 0.25),
                .string = mix(self.ansi[2], 0x000000, 0.18),
                .number = mix(self.ansi[1], 0x000000, 0.15),
                .comment = mix(fg, bg, 0.45),
                .function = mix(self.ansi[4], 0x000000, 0.15),
                .operator = mix(self.ansi[6], 0x000000, 0.20),
                .punctuation = mix(fg, bg, 0.28),
                .constant = mix(self.ansi[5], 0x000000, 0.22),
                .attribute = mix(self.ansi[6], 0x000000, 0.25),
                .preprocessor = mix(self.ansi[1], 0x000000, 0.22),
                .gutter_fg = mix(fg, bg, 0.52),
                .gutter_active_fg = fg,
                .active_line_bg = mix(bg, fg, 0.04),
                .selection_bg = self.selection_background,
                .search_match_bg = mix(bg, fg, 0.14),
                .search_active_bg = mix(bg, fg, 0.26),
                .cursor = self.cursor,
            };
        }
    }
};

pub fn mix(a: u32, b: u32, t: f32) u32 {
    const clamped = std.math.clamp(t, 0.0, 1.0);
    const ar = @as(f32, @floatFromInt((a >> 16) & 0xFF));
    const ag = @as(f32, @floatFromInt((a >> 8) & 0xFF));
    const ab = @as(f32, @floatFromInt(a & 0xFF));
    const br = @as(f32, @floatFromInt((b >> 16) & 0xFF));
    const bg = @as(f32, @floatFromInt((b >> 8) & 0xFF));
    const bb = @as(f32, @floatFromInt(b & 0xFF));
    const r: u32 = @intFromFloat(@round(std.math.clamp(ar + (br - ar) * clamped, 0.0, 255.0)));
    const g: u32 = @intFromFloat(@round(std.math.clamp(ag + (bg - ag) * clamped, 0.0, 255.0)));
    const b_out: u32 = @intFromFloat(@round(std.math.clamp(ab + (bb - ab) * clamped, 0.0, 255.0)));
    return (r << 16) | (g << 8) | b_out;
}

const srgb_to_linear_lut: [256]f32 = blk: {
    @setEvalBranchQuota(50000);
    var lut: [256]f32 = undefined;
    for (&lut, 0..) |*entry, i| {
        const s = @as(f32, @floatFromInt(i)) / 255.0;
        entry.* = if (s <= 0.04045) s / 12.92 else std.math.pow(f32, (s + 0.055) / 1.055, 2.4);
    }
    break :blk lut;
};

pub fn relativeLuminance(rgb: u32) f32 {
    const r = srgb_to_linear_lut[(rgb >> 16) & 0xFF];
    const g = srgb_to_linear_lut[(rgb >> 8) & 0xFF];
    const b = srgb_to_linear_lut[rgb & 0xFF];
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

pub fn contrastRatio(a: u32, b: u32) f32 {
    const la = relativeLuminance(a);
    const lb = relativeLuminance(b);
    const hi = @max(la, lb);
    const lo = @min(la, lb);
    return (hi + 0.05) / (lo + 0.05);
}

/// Ensures terminal text remains legible when a program emits dark foreground colors
/// against a dark background (or very bright text on a light background).
pub fn ensureTerminalContrast(fg: u32, bg: u32) u32 {
    const min_contrast: f32 = 3.0;
    if (fg == bg or contrastRatio(fg, bg) >= min_contrast) return fg;

    const bg_lum = relativeLuminance(bg);
    const target: u32 = if (bg_lum < 0.18) 0xFFFFFF else 0x000000;
    if (contrastRatio(target, bg) < min_contrast) return target;

    var lo: f32 = 0.0;
    var hi: f32 = 1.0;
    for (0..7) |_| {
        const mid = (lo + hi) * 0.5;
        if (contrastRatio(mix(fg, target, mid), bg) >= min_contrast) {
            hi = mid;
        } else {
            lo = mid;
        }
    }
    return mix(fg, target, hi);
}

/// Neutral chrome and interaction states; syntax and terminal ANSI retain their colors.
pub const default_theme: Theme = .{
    .name = "Sweep Graphite",
    .subtitle = "Neutral chrome",
    .is_dark = true,
    .background = 0x181818,
    .foreground = 0xE5E5E5,
    .cursor = 0xD8D8D8,
    .selection_background = 0x383838,
    .accent = 0xB7B7B7,
    .ansi = .{
        0x22232C, 0xE695A5, 0x9FC7A4, 0xDDC18D, 0x98B5DB, 0xB9A4DB, 0x8EC9CC, 0xD9D7E2,
        0x858294, 0xF0ADBA, 0xB4D9B7, 0xEDD4A6, 0xB0C9EA, 0xCEBDEB, 0xA9DDDF, 0xF4F1F8,
    },
};

const graphite = Appearance.fromTheme(default_theme);
const paper = Appearance.fromTheme(.{
    .name = "Sweep Paper",
    .subtitle = "Light neutral chrome",
    .is_dark = false,
    .background = 0xFAF9F6,
    .foreground = 0x252830,
    .cursor = 0x252830,
    .selection_background = 0xDCE6F2,
    .accent = 0x325E94,
    .ansi = .{
        0x343740, 0xA13043, 0x28643D, 0x805609, 0x245AA2, 0x763B91, 0x17646B, 0x555B67,
        0x646975, 0xB7324C, 0x2B7546, 0x906307, 0x2968B6, 0x8945A7, 0x19737B, 0x292D36,
    },
});

test "default theme derives valid chrome and syntax palettes" {
    try std.testing.expect(default_theme.is_dark);
    try std.testing.expect(default_theme.chromePalette().is_dark);
    try std.testing.expectEqual(default_theme.ansi[5], default_theme.syntaxPalette().colorForToken(.keyword));
    try std.testing.expectEqual(default_theme.background, mix(default_theme.background, 0xFFFFFF, 0.0));
}

test "chrome stays neutral and readable without changing the content background" {
    for ([_]Choice{ .dark, .light }) |choice| {
        const appearance = choice.appearance();
        const chrome = appearance.chrome;
        try std.testing.expectEqual(appearance.terminal.background, chrome.pane_bg);
        const surfaces = [_]u32{ chrome.window_bg, chrome.titlebar_bg, chrome.sidebar_bg, chrome.pane_header_bg, chrome.active_tab_bg, chrome.inactive_tab_hover_bg };
        for (surfaces) |surface| {
            try std.testing.expectEqual(surface & 0xFF, (surface >> 8) & 0xFF);
            try std.testing.expectEqual(surface & 0xFF, surface >> 16);
            try std.testing.expect(contrastRatio(chrome.text_primary, surface) >= 7.0);
            try std.testing.expect(contrastRatio(chrome.text_muted, surface) >= 4.5);
            try std.testing.expect(contrastRatio(chrome.accent, surface) >= 3.0);
        }
        try std.testing.expectEqual(chrome.accent & 0xFF, (chrome.accent >> 8) & 0xFF);
        try std.testing.expectEqual(chrome.accent & 0xFF, chrome.accent >> 16);
    }
}

test "terminal contrast adjustment lifts dark text on dark background while preserving readable colors" {
    const lifted_black = ensureTerminalContrast(0x000000, default_theme.background);
    try std.testing.expect(contrastRatio(lifted_black, default_theme.background) >= 3.0);
    const lifted_ansi0 = ensureTerminalContrast(default_theme.ansi[0], default_theme.background);
    try std.testing.expect(contrastRatio(lifted_ansi0, default_theme.background) >= 3.0);
    try std.testing.expectEqual(default_theme.foreground, ensureTerminalContrast(default_theme.foreground, default_theme.background));
    try std.testing.expectEqual(default_theme.ansi[8], ensureTerminalContrast(default_theme.ansi[8], default_theme.background));
    try std.testing.expectEqual(@as(u32, 0x111111), ensureTerminalContrast(0x111111, 0x111111));
}

test "auto theme resolves against system dark preference" {
    try std.testing.expect(Choice.auto.appearanceFor(true).chrome.is_dark);
    try std.testing.expect(!Choice.auto.appearanceFor(false).chrome.is_dark);
}
