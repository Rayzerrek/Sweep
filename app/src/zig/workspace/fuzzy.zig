const std = @import("std");

/// Sublime-style subsequence fuzzy matcher.
/// Rewards consecutive matches, word boundaries (/, \, _, -, ., space), camelCase, and prefix matches.
pub fn matchScore(query: []const u8, candidate: []const u8) ?i32 {
    if (query.len == 0) return 0;
    if (query.len > candidate.len) return null;

    return matchScoreWithBasename(query, candidate, basenameStart(candidate));
}

fn basenameStart(candidate: []const u8) usize {
    var i = candidate.len;
    while (i > 0) : (i -= 1) {
        if (candidate[i - 1] == '/' or candidate[i - 1] == '\\') return i;
    }
    return 0;
}

pub fn matchScoreWithBasename(query: []const u8, candidate: []const u8, basename_start: usize) ?i32 {
    if (query.len == 0) return 0;
    if (query.len > candidate.len) return null;

    var qi: usize = 0;
    var ci: usize = 0;
    var score: i32 = 0;
    var consecutive: i32 = 0;

    while (qi < query.len and ci < candidate.len) : (ci += 1) {
        const q = std.ascii.toLower(query[qi]);
        const c = std.ascii.toLower(candidate[ci]);
        if (q == c) {
            score += 10;
            if (query[qi] == candidate[ci]) score += 2; // exact case bonus
            if (ci == 0) score += 16;
            if (ci >= basename_start) score += 6; // filename bonus
            if (ci == basename_start) score += 14;
            if (consecutive > 0) {
                score += 12 + @min(consecutive * 4, 20);
            } else if (ci > 0) {
                const prev = candidate[ci - 1];
                if (prev == '/' or prev == '\\' or prev == '_' or prev == '-' or prev == '.' or prev == ' ') {
                    score += 14;
                } else if (std.ascii.isLower(prev) and std.ascii.isUpper(candidate[ci])) {
                    score += 12; // camelCase boundary
                }
            }
            consecutive += 1;
            qi += 1;
        } else {
            consecutive = 0;
            score -= 1;
        }
    }

    if (qi < query.len) return null;
    // Slight preference for shorter candidates.
    score -= @divTrunc(@as(i32, @intCast(candidate.len - query.len)), 4);
    return score;
}

/// Parses Sublime-style Quick Open input like "src/main.zig:42" into path query + optional 1-based line.
pub fn splitPathAndLine(input: []const u8) struct { query: []const u8, line: ?usize } {
    if (std.mem.lastIndexOfScalar(u8, input, ':')) |colon| {
        const suffix = input[colon + 1 ..];
        if (suffix.len > 0) {
            if (std.fmt.parseInt(usize, suffix, 10)) |line_num| {
                return .{ .query = input[0..colon], .line = line_num };
            } else |_| {}
        }
    }
    return .{ .query = input, .line = null };
}

test "fuzzy matcher scoring and path:line parsing" {
    const s_pt = matchScore("pt", "src/zig/editor/piece_table.zig").?;
    const s_other = matchScore("pt", "src/windows/platform_test.zig").?;
    try std.testing.expect(s_pt > s_other);
    try std.testing.expect(matchScore("xyz", "abc") == null);

    const parsed = splitPathAndLine("document.zig:120");
    try std.testing.expectEqualStrings("document.zig", parsed.query);
    try std.testing.expectEqual(@as(?usize, 120), parsed.line);
}
