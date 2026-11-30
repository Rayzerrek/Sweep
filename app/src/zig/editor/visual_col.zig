const std = @import("std");

pub fn codepointWidth(cp: u21) usize {
    if (cp == 0) return 0;
    if ((cp >= 0x0300 and cp <= 0x036F) or
        (cp >= 0x1AB0 and cp <= 0x1AFF) or
        (cp >= 0x1DC0 and cp <= 0x1DFF) or
        (cp >= 0x200B and cp <= 0x200F) or
        (cp >= 0x20D0 and cp <= 0x20FF) or
        (cp >= 0xFE00 and cp <= 0xFE0F) or
        (cp >= 0xFE20 and cp <= 0xFE2F))
    {
        return 0;
    }
    if ((cp >= 0x1100 and cp <= 0x115F) or
        cp == 0x2329 or cp == 0x232A or
        (cp >= 0x2E80 and cp <= 0x303E) or
        (cp >= 0x3040 and cp <= 0xA4CF) or
        (cp >= 0xAC00 and cp <= 0xD7A3) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFE10 and cp <= 0xFE19) or
        (cp >= 0xFE30 and cp <= 0xFE6F) or
        (cp >= 0xFF00 and cp <= 0xFF60) or
        (cp >= 0xFFE0 and cp <= 0xFFE6) or
        (cp >= 0x1F300 and cp <= 0x1FAFF) or
        (cp >= 0x20000 and cp <= 0x3FFFD))
    {
        return 2;
    }
    return 1;
}

fn scanAsciiNonTab(bytes: []const u8) usize {
    const Vec = @Vector(16, u8);
    const tab_vec: Vec = @splat('\t');
    const hi_vec: Vec = @splat(0x80);
    var i: usize = 0;
    while (i + 16 <= bytes.len) : (i += 16) {
        const chunk: Vec = bytes[i..][0..16].*;
        const special = (chunk == tab_vec) | (chunk >= hi_vec);
        if (@reduce(.Or, special)) break;
    }
    while (i < bytes.len) : (i += 1) {
        const b = bytes[i];
        if (b == '\t' or b >= 0x80) break;
    }
    return i;
}

const Glyph = struct { len: usize, width: usize };

inline fn decodeGlyph(slice: []const u8) Glyph {
    const seq_len = std.unicode.utf8ByteSequenceLength(slice[0]) catch return .{ .len = 1, .width = 1 };
    if (seq_len > slice.len) return .{ .len = 1, .width = 1 };
    const cp = std.unicode.utf8Decode(slice[0..seq_len]) catch return .{ .len = 1, .width = 1 };
    return .{ .len = seq_len, .width = codepointWidth(cp) };
}

/// The longest prefix fitting in `columns`, without splitting a UTF-8 codepoint.
/// Always make progress if the first glyph is wider than the row.
pub fn fittingPrefix(bytes: []const u8, columns: usize, tab_size: u8) usize {
    const ts: usize = @max(tab_size, 1);
    var i: usize = 0;
    var col: usize = 0;
    while (i < bytes.len) {
        const ascii = scanAsciiNonTab(bytes[i..][0..@min(bytes.len - i, columns - col)]);
        i += ascii;
        col += ascii;
        if (i == bytes.len) break;
        const glyph: Glyph = switch (bytes[i]) {
            '\t' => .{ .len = 1, .width = ts - (col % ts) },
            0...8, 10...127 => .{ .len = 1, .width = 1 },
            else => decodeGlyph(bytes[i..]),
        };
        if (glyph.width > columns - col) return if (i == 0) glyph.len else i;
        col += glyph.width;
        i += glyph.len;
    }
    return i;
}

pub fn visualColAtByte(line: []const u8, byte_offset: usize, tab_size: u8) usize {
    const limit = @min(byte_offset, line.len);
    return visualSpanWidth(line[0..limit], 0, tab_size);
}

pub fn visualSpanWidth(slice: []const u8, start_vis_col: usize, tab_size: u8) usize {
    const ts: usize = @max(tab_size, 1);
    var col = start_vis_col;
    var i: usize = 0;
    while (i < slice.len) {
        const ascii_run = scanAsciiNonTab(slice[i..]);
        if (ascii_run != 0) {
            col += ascii_run;
            i += ascii_run;
            if (i >= slice.len) break;
        }
        if (slice[i] == '\t') {
            col += ts - (col % ts);
            i += 1;
        } else {
            const g = decodeGlyph(slice[i..]);
            col += g.width;
            i += g.len;
        }
    }
    return col - start_vis_col;
}

pub fn byteOffsetAtVisualCol(line: []const u8, target_vis_col: usize, tab_size: u8) usize {
    const ts: usize = @max(tab_size, 1);
    var col: usize = 0;
    var i: usize = 0;
    while (i < line.len) {
        const b = line[i];
        const step: Glyph = if (b == '\t')
            .{ .len = 1, .width = ts - (col % ts) }
        else if (b < 0x80)
            .{ .len = 1, .width = 1 }
        else
            decodeGlyph(line[i..]);
        if (step.width > 0 and target_vis_col < col + step.width) {
            return if (target_vis_col * 2 < col * 2 + step.width) i else i + step.len;
        }
        col += step.width;
        i += step.len;
    }
    return line.len;
}

pub fn expandTabs(
    gpa: std.mem.Allocator,
    slice: []const u8,
    start_vis_col: usize,
    tab_size: u8,
    scratch: *std.ArrayList(u8),
) ![]const u8 {
    if (std.mem.indexOfScalar(u8, slice, '\t') == null) return slice;
    scratch.clearRetainingCapacity();
    const ts: usize = @max(tab_size, 1);
    try scratch.ensureTotalCapacity(gpa, slice.len + ts);
    var col = start_vis_col;
    var i: usize = 0;
    while (i < slice.len) {
        const ascii_run = scanAsciiNonTab(slice[i..]);
        if (ascii_run != 0) {
            try scratch.appendSlice(gpa, slice[i .. i + ascii_run]);
            col += ascii_run;
            i += ascii_run;
            if (i >= slice.len) break;
        }
        if (slice[i] == '\t') {
            const spaces = ts - (col % ts);
            try scratch.appendNTimes(gpa, ' ', spaces);
            col += spaces;
            i += 1;
        } else {
            const g = decodeGlyph(slice[i..]);
            try scratch.appendSlice(gpa, slice[i .. i + g.len]);
            col += g.width;
            i += g.len;
        }
    }
    return scratch.items;
}

test "visual column SIMD fast path handles long ASCII lines and transitions" {
    const long_ascii = "const some_very_long_identifier_name = computeSomething(alpha, beta, gamma);";
    try std.testing.expectEqual(long_ascii.len, visualColAtByte(long_ascii, long_ascii.len, 4));
    try std.testing.expectEqual(@as(usize, 37), visualColAtByte(long_ascii, 37, 4));

    const mixed = "0123456789abcdef0123\tzażółć\t😀end";
    try std.testing.expectEqual(@as(usize, 24 + 6 + 2 + 2 + 3), visualColAtByte(mixed, mixed.len, 4));

    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(std.testing.allocator);
    const expanded = try expandTabs(std.testing.allocator, "0123456789abcdef\tX", 0, 4, &scratch);
    try std.testing.expectEqualStrings("0123456789abcdef    X", expanded);
}

test "visual column handles tabs, Polish UTF-8, and emoji" {
    try std.testing.expectEqual(@as(usize, 4), visualColAtByte("\t", 1, 4));
    try std.testing.expectEqual(@as(usize, 4), visualColAtByte("ab\tc", 3, 4));
    try std.testing.expectEqual(@as(usize, 5), visualColAtByte("ab\tc", 4, 4));

    const polish = "zażółć gęślą";
    try std.testing.expectEqual(@as(usize, 12), visualColAtByte(polish, polish.len, 4));
    try std.testing.expectEqual(@as(usize, 6), visualColAtByte(polish, "zażółć".len, 4));

    const emoji = "x😀y";
    try std.testing.expectEqual(@as(usize, 4), visualColAtByte(emoji, emoji.len, 4));
    try std.testing.expectEqual(@as(usize, 1), byteOffsetAtVisualCol(emoji, 1, 4));
    try std.testing.expectEqual(@as(usize, 5), byteOffsetAtVisualCol(emoji, 2, 4));
    try std.testing.expectEqual(@as(usize, 5), byteOffsetAtVisualCol(emoji, 3, 4));

    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(std.testing.allocator);
    const expanded = try expandTabs(std.testing.allocator, "a\tb", 1, 4, &scratch);
    try std.testing.expectEqualStrings("a  b", expanded);
}

test "fittingPrefix respects tabs, wide glyphs, combining marks, and makes progress" {
    try std.testing.expectEqual(@as(usize, 0), fittingPrefix("", 8, 4));
    try std.testing.expectEqual(@as(usize, 4), fittingPrefix("😀x", 1, 4));
    try std.testing.expectEqual(@as(usize, 1), fittingPrefix("a😀x", 2, 4));
    try std.testing.expectEqual(@as(usize, 1), fittingPrefix("\tx", 2, 4));
    // Combining mark stays with its base character at the column limit.
    const combining = "a\u{0301}b";
    try std.testing.expectEqual(@as(usize, 3), fittingPrefix(combining, 1, 4));
}
