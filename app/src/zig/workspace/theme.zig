const std = @import("std");
const syntax = @import("../editor/syntax.zig");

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
    statusbar_bg: u32,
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
        const bg = self.background;
        const fg = self.foreground;
        const acc = self.accent;
        if (self.is_dark) {
            const titlebar_bg = mix(bg, 0x000000, 0.14);
            return .{
                .window_bg = titlebar_bg,
                .titlebar_bg = titlebar_bg,
                .sidebar_bg = mix(bg, 0x000000, 0.10),
                .border = mix(bg, fg, 0.11),
                .pane_bg = bg,
                .pane_header_bg = mix(bg, fg, 0.035),
                .active_tab_bg = mix(bg, fg, 0.10),
                .active_tab_border = mix(bg, fg, 0.16),
                .inactive_tab_hover_bg = mix(bg, fg, 0.06),
                .statusbar_bg = mix(bg, 0x000000, 0.12),
                .text_primary = fg,
                .text_muted = mix(fg, bg, 0.36),
                .accent = acc,
                .is_dark = true,
            };
        } else {
            const titlebar_bg = mix(bg, 0x000000, 0.045);
            return .{
                .window_bg = titlebar_bg,
                .titlebar_bg = titlebar_bg,
                .sidebar_bg = mix(bg, 0x000000, 0.03),
                .border = mix(bg, fg, 0.13),
                .pane_bg = bg,
                .pane_header_bg = mix(bg, 0x000000, 0.025),
                .active_tab_bg = mix(bg, 0xFFFFFF, 0.75),
                .active_tab_border = mix(bg, fg, 0.16),
                .inactive_tab_hover_bg = mix(bg, 0x000000, 0.055),
                .statusbar_bg = mix(bg, 0x000000, 0.04),
                .text_primary = mix(fg, 0x000000, 0.08),
                .text_muted = mix(fg, bg, 0.28),
                .accent = acc,
                .is_dark = false,
            };
        }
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
                .search_match_bg = mix(bg, self.ansi[3], 0.24),
                .search_active_bg = mix(bg, self.accent, 0.45),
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
                .search_match_bg = mix(bg, self.ansi[3], 0.28),
                .search_active_bg = mix(bg, self.accent, 0.36),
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

pub const default_dark_index: usize = 0;
pub const default_light_index: usize = 6;

pub const themes = [_]Theme{
    // 6 Dark Vex themes
    .{
        .name = "Vex Obsidian",
        .subtitle = "Smoked quartz / iris",
        .is_dark = true,
        .background = 0x17181F,
        .foreground = 0xE3E1EB,
        .cursor = 0xB1A4E3,
        .selection_background = 0x343044,
        .accent = 0xB1A4E3,
        .ansi = .{
            0x22232C, 0xE695A5, 0x9FC7A4, 0xDDC18D, 0x98B5DB, 0xB9A4DB, 0x8EC9CC, 0xD9D7E2,
            0x858294, 0xF0ADBA, 0xB4D9B7, 0xEDD4A6, 0xB0C9EA, 0xCEBDEB, 0xA9DDDF, 0xF4F1F8,
        },
    },
    .{
        .name = "Vex Tidal",
        .subtitle = "Deep petrol / sea glass",
        .is_dark = true,
        .background = 0x142126,
        .foreground = 0xDCE9E7,
        .cursor = 0x8ACCC4,
        .selection_background = 0x2B464B,
        .accent = 0x8ACCC4,
        .ansi = .{
            0x1F3238, 0xE89D99, 0x8FCDB3, 0xDFC38D, 0x8BBCE0, 0xB7A9DA, 0x83CFD1, 0xD0DFDD,
            0x7D9396, 0xF2B4B1, 0xA6DDC6, 0xEDD6A6, 0xA4CEEB, 0xCABFE7, 0x9DE0E1, 0xEEF5F4,
        },
    },
    .{
        .name = "Vex Grove",
        .subtitle = "Evergreen / soft jade",
        .is_dark = true,
        .background = 0x151E19,
        .foreground = 0xDDE7DF,
        .cursor = 0x8ECAA0,
        .selection_background = 0x293D31,
        .accent = 0x8ECAA0,
        .ansi = .{
            0x1E2B23, 0xE29995, 0x94CF9E, 0xDDC48C, 0x8EBAD9, 0xB8A5D8, 0x85CBBF, 0xD1DDD4,
            0x7F9085, 0xEEB0AC, 0xAADFA8, 0xECD6A6, 0xA7CCE8, 0xCBBCE5, 0x9EDBD0, 0xEEF4EF,
        },
    },
    .{
        .name = "Vex Dusk",
        .subtitle = "Aubergine / rose quartz",
        .is_dark = true,
        .background = 0x1D1722,
        .foreground = 0xEAE0EC,
        .cursor = 0xDE9FC2,
        .selection_background = 0x3D2D44,
        .accent = 0xDE9FC2,
        .ansi = .{
            0x292130, 0xE997A8, 0x9FC9AC, 0xE3C192, 0x9CB7E0, 0xC6A2DE, 0x93CBCF, 0xDFD4E2,
            0x8E8095, 0xF3AEBC, 0xB5D9C0, 0xF0D4AC, 0xB4CAEC, 0xD7BBE9, 0xAADCE0, 0xF6EFF8,
        },
    },
    .{
        .name = "Vex Ember",
        .subtitle = "Warm charcoal / burnished copper",
        .is_dark = true,
        .background = 0x1E1916,
        .foreground = 0xEAE1DA,
        .cursor = 0xE0A87E,
        .selection_background = 0x41322B,
        .accent = 0xE0A87E,
        .ansi = .{
            0x2B2420, 0xE8968D, 0xA4C89D, 0xE6BF87, 0x98B8D9, 0xC2A3CF, 0x8EC7BF, 0xDFD5CD,
            0x8F837C, 0xF2AEA6, 0xB9D8B3, 0xF2D2A3, 0xB0CBE7, 0xD4BBE0, 0xA6D8D1, 0xF6F0EB,
        },
    },
    .{
        .name = "Vex Glacier",
        .subtitle = "Blue graphite / glacial silver",
        .is_dark = true,
        .background = 0x161B23,
        .foreground = 0xE0E5EE,
        .cursor = 0x98BBE6,
        .selection_background = 0x2B384A,
        .accent = 0x98BBE6,
        .ansi = .{
            0x202733, 0xE598A0, 0x9AC8AC, 0xDEC38E, 0x94B9E3, 0xB5A6DB, 0x8BCBD1, 0xD4DBE6,
            0x7E899B, 0xF0B0B7, 0xB0D9C0, 0xECD5A7, 0xADCCEE, 0xC9BDE8, 0xA3DCE1, 0xEFF3FA,
        },
    },
    // 6 Light Vex themes
    .{
        .name = "Vex Alabaster",
        .subtitle = "Warm porcelain / ink blue",
        .is_dark = false,
        .background = 0xF6F4EF,
        .foreground = 0x282932,
        .cursor = 0x4E68A6,
        .selection_background = 0xD8E0F0,
        .accent = 0x4E68A6,
        .ansi = .{
            0xE6E3DC, 0xB44B57, 0x3D7A56, 0x946A28, 0x3F67A3, 0x77529E, 0x327B82, 0x464854,
            0x7D7F8C, 0xC75B68, 0x4A8C65, 0xA67832, 0x4E77B5, 0x8761AE, 0x3E8D94, 0x1F2028,
        },
    },
    .{
        .name = "Vex Linen",
        .subtitle = "Natural linen / toasted amber",
        .is_dark = false,
        .background = 0xF4EFE6,
        .foreground = 0x2E2924,
        .cursor = 0xA66B38,
        .selection_background = 0xE8D8C6,
        .accent = 0xA66B38,
        .ansi = .{
            0xE6DDD1, 0xB34E47, 0x497A4E, 0x9D6926, 0x446B96, 0x7D548E, 0x377B78, 0x4C453E,
            0x847B72, 0xC55E57, 0x578B5C, 0xAE7732, 0x537BA7, 0x8E649F, 0x458C89, 0x221E1A,
        },
    },
    .{
        .name = "Vex Mist",
        .subtitle = "Pearl grey / coastal blue",
        .is_dark = false,
        .background = 0xEFF2F6,
        .foreground = 0x232A35,
        .cursor = 0x3E6EA8,
        .selection_background = 0xD2DFEE,
        .accent = 0x3E6EA8,
        .ansi = .{
            0xDFE5ED, 0xB24B5B, 0x3C7B5C, 0x916B2B, 0x3C68A3, 0x71549E, 0x2F7C86, 0x414B59,
            0x7A8494, 0xC45B6B, 0x4A8D6C, 0xA37936, 0x4C78B4, 0x8264AF, 0x3D8D97, 0x1B212A,
        },
    },
    .{
        .name = "Vex Petal",
        .subtitle = "Blush porcelain / wild rose",
        .is_dark = false,
        .background = 0xF7F1F3,
        .foreground = 0x2F242B,
        .cursor = 0xA84E77,
        .selection_background = 0xECD6E0,
        .accent = 0xA84E77,
        .ansi = .{
            0xE8DCE1, 0xB54861, 0x437A5A, 0x96682D, 0x4669A0, 0x844F99, 0x367B82, 0x4E4149,
            0x877781, 0xC85872, 0x518B69, 0xA87638, 0x5579B1, 0x965FAB, 0x448C93, 0x241B20,
        },
    },
    .{
        .name = "Vex Apricot",
        .subtitle = "Warm clay / terracotta ink",
        .is_dark = false,
        .background = 0xF7F0E9,
        .foreground = 0x302620,
        .cursor = 0xB55B3D,
        .selection_background = 0xEDD6C8,
        .accent = 0xB55B3D,
        .ansi = .{
            0xE8DDD4, 0xB74942, 0x487A50, 0x9B6824, 0x436A9B, 0x7E5293, 0x357B7B, 0x4F433B,
            0x887A70, 0xC95952, 0x568B5E, 0xAC7730, 0x527AAD, 0x8F62A4, 0x438C8C, 0x241C17,
        },
    },
    .{
        .name = "Vex Sage",
        .subtitle = "Celadon / eucalyptus ink",
        .is_dark = false,
        .background = 0xEFF4F0,
        .foreground = 0x232D26,
        .cursor = 0x3E7B5B,
        .selection_background = 0xD2E4D9,
        .accent = 0x3E7B5B,
        .ansi = .{
            0xDFE8E1, 0xB34C54, 0x3A7B52, 0x926B2A, 0x3E699C, 0x735398, 0x2F7C7A, 0x414E45,
            0x78877D, 0xC55C64, 0x488C61, 0xA47A35, 0x4E79AD, 0x8463A9, 0x3D8D8B, 0x1B231E,
        },
    },
};

pub fn getTheme(index: usize) Theme {
    if (index < themes.len) return themes[index];
    return themes[default_dark_index];
}

test "themes derive valid dark and light chrome and syntax palettes" {
    const dark = getTheme(default_dark_index);
    try std.testing.expect(dark.is_dark);
    try std.testing.expect(dark.chromePalette().is_dark);
    try std.testing.expectEqual(dark.ansi[5], dark.syntaxPalette().colorForToken(.keyword));

    const light = getTheme(default_light_index);
    try std.testing.expect(!light.is_dark);
    try std.testing.expect(!light.chromePalette().is_dark);
}
