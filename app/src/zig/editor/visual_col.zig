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

pub fn visualColAtByte(line: []const u8, byte_offset: usize, tab_size: u8) usize {
    const limit = @min(byte_offset, line.len);
    const ts: usize = @max(tab_size, 1);
    var col: usize = 0;
    var i: usize = 0;
    while (i < limit) {
        const b = line[i];
        if (b == '\t') {
            col += ts - (col % ts);
            i += 1;
        } else if (b < 0x80) {
            col += 1;
            i += 1;
        } else {
            const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
                col += 1;
                i += 1;
                continue;
            };
            if (i + seq_len > limit) {
                col += 1;
                i += 1;
                continue;
            }
            const cp = std.unicode.utf8Decode(line[i .. i + seq_len]) catch {
                col += 1;
                i += 1;
                continue;
            };
            col += codepointWidth(cp);
            i += seq_len;
        }
    }
    return col;
}

pub fn visualSpanWidth(slice: []const u8, start_vis_col: usize, tab_size: u8) usize {
    const ts: usize = @max(tab_size, 1);
    var col = start_vis_col;
    var i: usize = 0;
    while (i < slice.len) {
        const b = slice[i];
        if (b == '\t') {
            col += ts - (col % ts);
            i += 1;
        } else if (b < 0x80) {
            col += 1;
            i += 1;
        } else {
            const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
                col += 1;
                i += 1;
                continue;
            };
            if (i + seq_len > slice.len) {
                col += 1;
                i += 1;
                continue;
            }
            const cp = std.unicode.utf8Decode(slice[i .. i + seq_len]) catch {
                col += 1;
                i += 1;
                continue;
            };
            col += codepointWidth(cp);
            i += seq_len;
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
        var next_i: usize = i + 1;
        var w: usize = 1;
        if (b == '\t') {
            w = ts - (col % ts);
        } else if (b >= 0x80) {
            if (std.unicode.utf8ByteSequenceLength(b)) |seq_len| {
                if (i + seq_len <= line.len) {
                    if (std.unicode.utf8Decode(line[i .. i + seq_len])) |cp| {
                        w = codepointWidth(cp);
                        next_i = i + seq_len;
                    } else |_| {}
                }
            } else |_| {}
        }
        if (w > 0 and target_vis_col < col + w) {
            return if (target_vis_col * 2 < col * 2 + w) i else next_i;
        }
        col += w;
        i = next_i;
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
    var col = start_vis_col;
    var i: usize = 0;
    while (i < slice.len) {
        const b = slice[i];
        if (b == '\t') {
            const spaces = ts - (col % ts);
            try scratch.appendNTimes(gpa, ' ', spaces);
            col += spaces;
            i += 1;
        } else if (b < 0x80) {
            try scratch.append(gpa, b);
            col += 1;
            i += 1;
        } else {
            const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
                try scratch.append(gpa, b);
                col += 1;
                i += 1;
                continue;
            };
            if (i + seq_len > slice.len) {
                try scratch.append(gpa, b);
                col += 1;
                i += 1;
                continue;
            }
            const cp = std.unicode.utf8Decode(slice[i .. i + seq_len]) catch {
                try scratch.append(gpa, b);
                col += 1;
                i += 1;
                continue;
            };
            try scratch.appendSlice(gpa, slice[i .. i + seq_len]);
            col += codepointWidth(cp);
            i += seq_len;
        }
    }
    return scratch.items;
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
