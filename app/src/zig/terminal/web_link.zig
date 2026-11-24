const std = @import("std");

pub const max_bytes = 4096;

pub const Range = struct { start: usize, end: usize };

pub fn isWebUrl(url: []const u8) bool {
    const scheme_len: usize = if (startsWithIgnoreCase(url, "https://")) 8 else if (startsWithIgnoreCase(url, "http://")) 7 else return false;
    if (url.len <= scheme_len or std.mem.indexOfScalar(u8, "/?#", url[scheme_len]) != null) return false;
    for (url[scheme_len..]) |byte| {
        if (byte <= ' ' or byte == 0x7f or byte == '\\') return false;
    }
    return std.unicode.utf8ValidateSlice(url);
}

fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

// Wrapping punctuation is common in diagnostics and Markdown. Keep balanced
// delimiters inside the address (including IPv6 hosts and parenthesized paths).
pub fn inToken(token: []const u8) ?Range {
    const colon = std.mem.indexOf(u8, token, "://") orelse return null;
    if (colon < 4) return null;
    const start = colon - if (std.ascii.toLower(token[colon - 1]) == 's' and colon >= 5) @as(usize, 5) else 4;
    if (start != 0 and std.mem.indexOfScalar(u8, "([{=:", token[start - 1]) == null) return null;

    var balance: [3]i32 = @splat(0);
    for (token[start..]) |byte| {
        switch (byte) {
            '(' => balance[0] += 1,
            '[' => balance[1] += 1,
            '{' => balance[2] += 1,
            ')' => balance[0] -= 1,
            ']' => balance[1] -= 1,
            '}' => balance[2] -= 1,
            else => {},
        }
    }
    var end = token.len;
    while (end > start) : (end -= 1) {
        switch (token[end - 1]) {
            '.', ',', ';', ':', '!', '?' => {},
            ')', ']', '}' => |byte| {
                const i: usize = if (byte == ')') 0 else if (byte == ']') 1 else 2;
                if (balance[i] >= 0) break;
                balance[i] += 1;
            },
            else => break,
        }
    }
    if (!isWebUrl(token[start..end])) return null;
    return .{ .start = start, .end = end };
}

test "web URLs exclude surrounding punctuation but keep balanced delimiters" {
    for ([_]struct { []const u8, []const u8 }{
        .{ "url=(https://example.org/path(foo)).", "https://example.org/path(foo)" },
        .{ "[HTTP://[::1]:8080/żółć]", "HTTP://[::1]:8080/żółć" },
        .{ "https://example.org/?q=hello%20world", "https://example.org/?q=hello%20world" },
    }) |case| {
        const range = inToken(case[0]) orelse return error.MissingUrl;
        try std.testing.expectEqualStrings(case[1], case[0][range.start..range.end]);
    }
}

test "only explicit web URLs can be opened" {
    for ([_][]const u8{ "file:///C:/foo", "https:///foo", "https://", "http://a\\b", "http://a\x00b", "http://a b" }) |url| {
        try std.testing.expect(!isWebUrl(url));
    }
    try std.testing.expect(inToken("xhttps://example.org") == null);
}
