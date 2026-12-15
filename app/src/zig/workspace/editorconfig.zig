const std = @import("std");

pub const Ending = enum { lf, crlf };
const Style = enum { space, tab };
const Size = union(enum) { tab, columns: u8 };
const LineLength = union(enum) { off, columns: u16 };
pub const max_line_length_limit = 4096;

// Keep `unset` distinct from a missing property while merging ancestors.
fn Property(comptime T: type) type {
    return union(enum) { missing, unset, value: T };
}

pub const Options = struct {
    style: Property(Style) = .missing,
    size: Property(Size) = .missing,
    tab_width: Property(u8) = .missing,
    eol: Property(Ending) = .missing,
    final_newline: Property(bool) = .missing,
    trim_trailing: Property(bool) = .missing,
    max_line: Property(LineLength) = .missing,

    pub fn insertSpaces(self: Options, fallback: bool) bool {
        return if (self.style == .value) self.style.value == .space else fallback;
    }

    pub fn width(self: Options, fallback: u8, spaces: bool) u8 {
        if ((!spaces or (self.size == .value and self.size.value == .tab)) and self.tab_width == .value)
            return self.tab_width.value;
        if (self.size == .value and self.size.value == .columns) return self.size.value.columns;
        return if (self.tab_width == .value) self.tab_width.value else fallback;
    }

    pub fn lineEnding(self: Options) ?Ending {
        return if (self.eol == .value) self.eol.value else null;
    }

    pub fn addFinalNewline(self: Options) bool {
        return self.final_newline == .value and self.final_newline.value;
    }

    pub fn trimTrailingWhitespace(self: Options) bool {
        return self.trim_trailing == .value and self.trim_trailing.value;
    }

    /// Returns null when the file opts out of a line length with `off`.
    pub fn printWidth(self: Options, fallback: u16) ?u16 {
        if (self.max_line != .value) return fallback;
        return switch (self.max_line.value) {
            .off => null,
            .columns => |n| n,
        };
    }

    fn overlay(self: *Options, higher: Options) void {
        inline for (.{ "style", "size", "tab_width", "eol", "final_newline", "trim_trailing", "max_line" }) |name| {
            if (@field(higher, name) != .missing) @field(self, name) = @field(higher, name);
        }
    }
};

const Parsed = struct { root: bool = false, options: Options = .{} };
const max_pattern_bytes = 256;
const max_path_bytes = 4096;
const max_config_bytes = 64 * 1024;
const max_match_work = 4 * 1024 * 1024;

pub fn resolve(gpa: std.mem.Allocator, io: std.Io, absolute_path: []const u8) Options {
    const path = std.fs.path;
    if (!path.isAbsolute(absolute_path) or absolute_path.len > max_path_bytes) return .{};
    var relative_buffer: [max_path_bytes]u8 = undefined;
    for (absolute_path, relative_buffer[0..absolute_path.len]) |byte, *out| {
        out.* = if (byte == '\\' and @import("builtin").os.tag == .windows) '/' else byte;
    }
    var dir = path.dirname(absolute_path);
    var effective: Options = .{};
    while (dir) |parent| : (dir = path.dirname(parent)) {
        const config_path = path.join(gpa, &.{ parent, ".editorconfig" }) catch break;
        defer gpa.free(config_path);
        const bytes = readConfig(gpa, io, config_path) catch continue;
        defer gpa.free(bytes);
        const relative = std.mem.trimStart(u8, relative_buffer[parent.len..absolute_path.len], "/");
        var parsed = parse(bytes, relative);
        parsed.options.overlay(effective);
        effective = parsed.options;
        if (parsed.root) break;
    }
    return effective;
}

fn readConfig(gpa: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    const dir = std.Io.Dir.cwd();
    const stat = try dir.statFile(io, path, .{ .follow_symlinks = false });
    if (stat.kind != .file or stat.size > max_config_bytes) return error.UnsupportedConfigFile;
    const file = try dir.openFile(io, path, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io);
    var reader = file.reader(io, &.{});
    return reader.interface.allocRemaining(gpa, .limited(max_config_bytes));
}

pub fn forFile(input: []const u8, relative_path: []const u8) Options {
    return parse(input, relative_path).options;
}

fn parse(input: []const u8, relative_path: []const u8) Parsed {
    var result: Parsed = .{};
    const bytes = if (std.mem.startsWith(u8, input, "\xef\xbb\xbf")) input[3..] else input;
    if (!std.unicode.utf8ValidateSlice(bytes) or std.mem.findScalar(u8, bytes, 0) != null) return result;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var preamble = true;
    var matched = false;
    var match_work: usize = max_match_work;
    while (lines.next()) |raw| {
        const line = trim(raw);
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[') {
            preamble = false;
            matched = line.len > 2 and line[line.len - 1] == ']' and matches(line[1 .. line.len - 1], relative_path, &match_work);
            continue;
        }
        if (!preamble and !matched) continue;
        const sep = std.mem.findScalar(u8, line, '=') orelse continue;
        const key = trim(line[0..sep]);
        const value = trim(line[sep + 1 ..]);
        const eq = std.ascii.eqlIgnoreCase;
        if (preamble) {
            if (eq(key, "root")) {
                if (boolean(value)) |root| result.root = root;
            }
        } else if (eq(key, "indent_style")) {
            assign(Style, &result.options.style, value, if (eq(value, "space")) .space else if (eq(value, "tab")) .tab else null);
        } else if (eq(key, "indent_size")) {
            const size: ?Size = if (eq(value, "tab")) .tab else if (columns(value)) |n| .{ .columns = n } else null;
            assign(Size, &result.options.size, value, size);
        } else if (eq(key, "tab_width")) {
            assign(u8, &result.options.tab_width, value, columns(value));
        } else if (eq(key, "end_of_line")) {
            assign(Ending, &result.options.eol, value, if (eq(value, "lf")) .lf else if (eq(value, "crlf")) .crlf else null);
        } else if (eq(key, "insert_final_newline")) {
            assign(bool, &result.options.final_newline, value, boolean(value));
        } else if (eq(key, "trim_trailing_whitespace")) {
            assign(bool, &result.options.trim_trailing, value, boolean(value));
        } else if (eq(key, "max_line_length")) {
            const length: ?LineLength = if (eq(value, "off")) .off else if (lineLength(value)) |n| .{ .columns = n } else null;
            assign(LineLength, &result.options.max_line, value, length);
        }
    }
    return result;
}

fn trim(bytes: []const u8) []const u8 {
    return std.mem.trim(u8, bytes, " \t\r");
}

fn boolean(value: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(value, "true")) return true;
    if (std.ascii.eqlIgnoreCase(value, "false")) return false;
    return null;
}

fn columns(value: []const u8) ?u8 {
    for (value) |c| if (!std.ascii.isDigit(c)) return null;
    const n = std.fmt.parseInt(u8, value, 10) catch return null;
    return if (n >= 1 and n <= 16) n else null;
}

fn lineLength(value: []const u8) ?u16 {
    for (value) |c| if (!std.ascii.isDigit(c)) return null;
    const n = std.fmt.parseInt(u16, value, 10) catch return null;
    return if (n >= 1 and n <= max_line_length_limit) n else null;
}

fn assign(comptime T: type, dest: *Property(T), raw: []const u8, value: ?T) void {
    if (std.ascii.eqlIgnoreCase(raw, "unset")) {
        dest.* = .unset;
    } else if (value) |v| {
        dest.* = .{ .value = v };
    }
}

fn matches(raw_pattern: []const u8, relative_path: []const u8, work: *usize) bool {
    return matchesBraces(raw_pattern, relative_path, work, 0);
}

fn matchesBraces(raw_pattern: []const u8, relative_path: []const u8, work: *usize, depth: u8) bool {
    if (raw_pattern.len > max_pattern_bytes or relative_path.len > max_path_bytes or
        std.mem.indexOfAny(u8, raw_pattern, "[]\\") != null) return false;
    if (std.mem.findScalar(u8, raw_pattern, '{')) |open| {
        if (depth >= 2) return false;
        const close = std.mem.findScalarPos(u8, raw_pattern, open + 1, '}') orelse return false;
        const body = raw_pattern[open + 1 .. close];
        if (std.mem.findScalar(u8, body, '{') != null or std.mem.findScalar(u8, body, ',') == null) return false;
        const prefix = raw_pattern[0..open];
        const suffix = raw_pattern[close + 1 ..];
        var buf: [max_pattern_bytes]u8 = undefined;
        var it = std.mem.splitScalar(u8, body, ',');
        while (it.next()) |alt| {
            const expanded = std.fmt.bufPrint(&buf, "{s}{s}{s}", .{ prefix, alt, suffix }) catch continue;
            if (matchesBraces(expanded, relative_path, work, depth + 1)) return true;
        }
        return false;
    }
    if (std.mem.findScalar(u8, raw_pattern, '}') != null) return false;
    return matchesWildcard(raw_pattern, relative_path, work);
}

fn matchesWildcard(raw_pattern: []const u8, relative_path: []const u8, work: *usize) bool {
    if (raw_pattern.len == 0) return false;
    const anchored = std.mem.findScalar(u8, raw_pattern, '/') != null;
    const pattern = if (raw_pattern[0] == '/') raw_pattern[1..] else raw_pattern;
    const path = if (anchored) relative_path else if (std.mem.findScalarLast(u8, relative_path, '/')) |i| relative_path[i + 1 ..] else relative_path;
    if (std.mem.indexOfAny(u8, pattern, "*?") == null) return std.mem.eql(u8, pattern, path);
    if (std.mem.eql(u8, pattern, "*")) return true;

    // Bound the total cost of wildcard matching on the open path.
    const cost = pattern.len * (path.len + 1);
    if (cost > work.*) return false;
    work.* -= cost;
    var rows: [2][max_path_bytes + 1]bool = undefined;
    var prev: usize = 0;
    @memset(rows[prev][0 .. path.len + 1], false);
    rows[prev][0] = true;
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        const before = &rows[prev];
        prev ^= 1;
        const next = &rows[prev];
        const c = pattern[i];
        if (c == '*') {
            const recursive = i + 1 < pattern.len and pattern[i + 1] == '*';
            if (recursive) i += 1;
            if (recursive and i + 1 < pattern.len and pattern[i + 1] == '/') {
                i += 1;
                next[0] = before[0];
                var started = false;
                for (path, 0..) |byte, j| {
                    started = started or before[j];
                    next[j + 1] = before[j + 1] or (started and byte == '/');
                }
            } else {
                next[0] = before[0];
                for (path, 0..) |byte, j| next[j + 1] = before[j + 1] or (next[j] and (recursive or byte != '/'));
            }
        } else {
            next[0] = false;
            for (path, 0..) |byte, j| next[j + 1] = before[j] and (byte == c or (c == '?' and byte != '/'));
        }
    }
    return rows[prev][path.len];
}

test "matching EditorConfig sections override in file order and unset clears a property" {
    const parsed = parse(
        "\xef\xbb\xbfROOT = true\r\n" ++
            "[*.zig]\r\nINDENT_STYLE = TAB\r\nindent_size = tab\r\ntab_width = 4\r\nend_of_line = crlf\r\n" ++
            "[src/**/main.zig]\r\nend_of_line = unset\r\ninsert_final_newline = true\r\n" ++
            "[src/*.zig]\r\ntab_width = 250\r\nend_of_line = cr\r\n",
        "src/main.zig",
    );
    try std.testing.expect(parsed.root);
    try std.testing.expectEqual(false, parsed.options.insertSpaces(true));
    try std.testing.expectEqual(@as(u8, 4), parsed.options.width(2, false));
    try std.testing.expectEqual(null, parsed.options.lineEnding());
    try std.testing.expect(parsed.options.addFinalNewline());
}

test "nested EditorConfig discovery merges up to root and never requires the target to exist" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const path = std.fs.path;
    try tmp.dir.createDirPath(io, "project/src/generated");
    try tmp.dir.writeFile(io, .{ .sub_path = ".editorconfig", .data = "[*]\nend_of_line = lf\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "project/.editorconfig", .data = "root = true\n[*]\nindent_style = tab\nindent_size = 8\ninsert_final_newline = true\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "project/src/.editorconfig", .data = "[/generated/*.zig]\nindent_style = space\nindent_size = 3\ninsert_final_newline = unset\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const file = try path.join(gpa, &.{ root, "project", "src", "generated", "new.zig" });
    defer gpa.free(file);
    const opts = resolve(gpa, io, file);
    try std.testing.expect(opts.insertSpaces(false));
    try std.testing.expectEqual(@as(u8, 3), opts.width(2, true));
    try std.testing.expect(!opts.addFinalNewline());
    try std.testing.expectEqual(null, opts.lineEnding());
}

test "EditorConfig matches brace alternation patterns" {
    const cfg =
        "[*.{js,ts,tsx}]\nindent_size = 2\n" ++
        "[src/{a,b}/*.{c,h}]\nindent_style = tab\nindent_size = 8\n";

    const tsx = forFile(cfg, "app/View.tsx");
    try std.testing.expectEqual(@as(u8, 2), tsx.width(4, true));

    const js = forFile(cfg, "index.js");
    try std.testing.expectEqual(@as(u8, 2), js.width(4, true));

    const py = forFile(cfg, "main.py");
    try std.testing.expectEqual(@as(u8, 4), py.width(4, true));

    const src_a = forFile(cfg, "src/a/mod.h");
    try std.testing.expect(!src_a.insertSpaces(true));
    try std.testing.expectEqual(@as(u8, 8), src_a.width(4, false));

    const src_c = forFile(cfg, "src/c/mod.h");
    try std.testing.expect(src_c.insertSpaces(true));
    try std.testing.expectEqual(@as(u8, 4), src_c.width(4, true));
}

test "EditorConfig reads max_line_length and trim_trailing_whitespace" {
    const cfg =
        "[*]\nmax_line_length = 100\ntrim_trailing_whitespace = true\n" ++
        "[*.md]\nmax_line_length = off\ntrim_trailing_whitespace = false\n" ++
        "[*.txt]\nmax_line_length = unset\n" ++
        "[*.c]\nmax_line_length = 0\n";
    const zig = forFile(cfg, "main.zig");
    try std.testing.expectEqual(@as(?u16, 100), zig.printWidth(80));
    try std.testing.expect(zig.trimTrailingWhitespace());
    const md = forFile(cfg, "README.md");
    try std.testing.expectEqual(@as(?u16, null), md.printWidth(80));
    try std.testing.expect(!md.trimTrailingWhitespace());
    try std.testing.expectEqual(@as(?u16, 80), forFile(cfg, "a.txt").printWidth(80));
    // Invalid values are ignored, so the earlier section still applies.
    try std.testing.expectEqual(@as(?u16, 100), forFile(cfg, "a.c").printWidth(80));
    try std.testing.expectEqual(@as(?u16, 80), forFile("", "a.c").printWidth(80));
}
