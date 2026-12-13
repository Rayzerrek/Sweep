const std = @import("std");
const builtin = @import("builtin");
const editor = @import("../../editor/document.zig");
const trust_mod = @import("../workspace_trust.zig");
const types = @import("types.zig");
const platform_mod = if (builtin.is_test) struct {} else @import("../../windows/platform.zig");

const Allocator = std.mem.Allocator;
const PieceTable = editor.PieceTable;
const ServerKind = types.ServerKind;
const Position = types.Position;
const Range = types.Range;
const ByteRange = types.ByteRange;

fn lspPathExists(path: []const u8) bool {
    if (builtin.is_test) return false;
    return platform_mod.c.sweep_path_exists(path.ptr, path.len);
}

pub const RangeIterator = struct {
    table: *const PieceTable,
    piece: usize,
    skip: usize,
    remaining: usize,

    pub fn init(table: *const PieceTable, start: usize, end: usize) RangeIterator {
        const remaining = end - start;
        if (remaining == 0) return .{ .table = table, .piece = 0, .skip = 0, .remaining = 0 };
        const pieces = table.pieces.items;
        var lo: usize = 0;
        var hi: usize = pieces.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (pieces[mid].doc_offset + pieces[mid].len <= start) lo = mid + 1 else hi = mid;
        }
        const skip = if (lo < pieces.len) start - pieces[lo].doc_offset else 0;
        return .{ .table = table, .piece = lo, .skip = skip, .remaining = remaining };
    }

    pub fn next(self: *RangeIterator) ?[]const u8 {
        if (self.remaining == 0) return null;
        const pieces = self.table.pieces.items;
        while (self.piece < pieces.len) {
            const piece = pieces[self.piece];
            self.piece += 1;
            const size = @min(self.remaining, piece.len - self.skip);
            const span = self.table.pieceSlice(piece)[self.skip..][0..size];
            self.remaining -= size;
            self.skip = 0;
            return span;
        }
        unreachable;
    }
};

pub fn countNewlinesInRange(table: *const PieceTable, start: usize, end: usize) usize {
    if (start >= end) return 0;
    var iter = RangeIterator.init(table, start, end);
    var count: usize = 0;
    while (iter.next()) |part| {
        count += std.mem.count(u8, part, "\n");
    }
    return count;
}

pub fn isContinuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

pub fn positionAt(table: *const PieceTable, offset: usize) ?Position {
    if (offset > table.totalBytes()) return null;
    if (table.byteAt(offset)) |byte| {
        if (isContinuation(byte)) return null;
        if (byte == '\n' and offset != 0 and table.byteAt(offset - 1) == '\r') return null;
    }
    const loc = table.offsetToLineCol(offset);
    var iter = RangeIterator.init(table, offset - loc.col, offset);
    var units: usize = 0;
    while (iter.next()) |part| {
        for (part) |byte| {
            if (!isContinuation(byte)) units += if (byte >= 0xf0) @as(usize, 2) else 1;
        }
    }
    return .{ .line = loc.line, .character = units };
}

pub fn positionToOffset(table: *const PieceTable, pos: Position) ?usize {
    if (pos.line >= table.lineCount()) return null;
    const line = table.lineRange(pos.line);
    var remain = pos.character;
    var at = line.start;
    var iter = RangeIterator.init(table, line.start, line.end);
    while (iter.next()) |part| {
        for (part) |byte| {
            defer at += 1;
            if (isContinuation(byte)) continue;
            if (remain == 0) return at;
            const units: usize = if (byte >= 0xf0) 2 else 1;
            if (remain < units) return null; // Inside a UTF-16 surrogate pair.
            remain -= units;
        }
    }
    return line.end; // LSP clamps columns past the end of the line.
}

pub fn rangeToByteRange(table: *const PieceTable, from: Range) ?ByteRange {
    const start = positionToOffset(table, from.start) orelse return null;
    const end = positionToOffset(table, from.end) orelse return null;
    if (start > end) return null;
    return .{ .start = start, .end = end };
}

pub fn utf16ToOffset(table: *const PieceTable, line: usize, character: usize) ?usize {
    return positionToOffset(table, .{ .line = line, .character = character });
}

pub fn utf16UnitToByte(utf8: []const u8, target_units: usize) usize {
    var units: usize = 0;
    var i: usize = 0;
    while (i < utf8.len) {
        if (units >= target_units) return i;
        const b = utf8[i];
        if (!isContinuation(b)) {
            units += if (b >= 0xF0) @as(usize, 2) else 1;
        }
        i += 1;
    }
    return utf8.len;
}

pub const PositionCache = struct {
    table: *const PieceTable,
    entries: [16]struct { pos: Position, offset: usize } = undefined,
    count: usize = 0,
    next_slot: usize = 0,

    pub fn offset(self: *PositionCache, pos: Position) ?usize {
        if (pos.line >= self.table.lineCount()) return null;
        for (self.entries[0..self.count]) |entry| {
            if (entry.pos.line == pos.line and entry.pos.character == pos.character) return entry.offset;
        }
        const found = positionToOffset(self.table, pos) orelse return null;
        self.entries[self.next_slot] = .{ .pos = pos, .offset = found };
        self.next_slot = (self.next_slot + 1) % self.entries.len;
        self.count = @min(self.count + 1, self.entries.len);
        return found;
    }

    pub fn range(self: *PositionCache, from: Range) ?ByteRange {
        const start = self.offset(from.start) orelse return null;
        const end = self.offset(from.end) orelse return null;
        if (start > end) return null;
        return .{ .start = start, .end = end };
    }
};

pub fn sameWorkspace(a: ?[]const u8, b: []const u8) bool {
    return trust_mod.sameFolder(a orelse return false, b);
}

pub fn sameRoot(a: []const u8, b: []const u8) bool {
    return trust_mod.sameFolder(a, b);
}

fn hasMarker(dir: []const u8, marker: []const u8) bool {
    var buf: [4096]u8 = undefined;
    const trimmed = std.mem.trimEnd(u8, dir, "\\");
    if (trimmed.len + 1 + marker.len > buf.len) return false;
    @memcpy(buf[0..trimmed.len], trimmed);
    buf[trimmed.len] = '\\';
    @memcpy(buf[trimmed.len + 1 ..][0..marker.len], marker);
    const total = trimmed.len + 1 + marker.len;
    return lspPathExists(buf[0..total]);
}

fn hasLanguageMarker(dir: []const u8, kind: ServerKind) bool {
    const markers: []const []const u8 = switch (kind) {
        .typescript => &.{ "tsconfig.json", "jsconfig.json", "package.json" },
        .python => &.{ "pyrightconfig.json", "pyproject.toml", "setup.py" },
        .zig => &.{ "build.zig", "build.zig.zon" },
        .cpp => &.{ "compile_commands.json", ".clangd", "compile_flags.txt", "CMakeLists.txt" },
        .java => &.{ "pom.xml", "build.gradle", "build.gradle.kts" },
        .rust => &.{ "Cargo.toml", "rust-project.json" },
        .go => &.{ "go.work", "go.mod" },
        .lua => &.{ ".luarc.json", ".luarc.jsonc", "stylua.toml" },
        .json => &.{ "package.json", "tsconfig.json" },
        .html, .css => &.{"package.json"},
        .svelte => &.{ "svelte.config.js", "svelte.config.mjs", "svelte.config.cjs", "svelte.config.ts", "package.json" },
        .oxlint => &.{ ".oxlintrc.json", ".oxlintrc.jsonc", "oxlint.config.ts", "oxlint.config.mts", "oxlint.config.js", "oxlint.config.mjs", "oxlint.config.cjs", "package.json" },
        .biome => &.{ "biome.json", "biome.jsonc", "package.json" },
        .eslint => &.{ "eslint.config.js", "eslint.config.mjs", "eslint.config.cjs", "eslint.config.ts", "eslint.config.mts", "eslint.config.cts", ".eslintrc", ".eslintrc.js", ".eslintrc.cjs", ".eslintrc.json", ".eslintrc.yaml", ".eslintrc.yml", "package.json" },
        .stylelint => &.{ ".stylelintrc", ".stylelintrc.json", ".stylelintrc.js", ".stylelintrc.cjs", ".stylelintrc.mjs", ".stylelintrc.yml", ".stylelintrc.yaml", "stylelint.config.js", "stylelint.config.mjs", "stylelint.config.cjs", "package.json" },
        .ruff => &.{ "ruff.toml", ".ruff.toml", "pyproject.toml" },
        .golangci_lint => &.{ ".golangci.yml", ".golangci.yaml", ".golangci.toml", ".golangci.json", "go.work", "go.mod" },
    };
    for (markers) |marker| {
        if (hasMarker(dir, marker)) return true;
    }
    return false;
}

pub fn companionLinters(lang: types.Language) []const ServerKind {
    return switch (lang.kind) {
        .typescript => &.{ .oxlint, .biome, .eslint },
        .svelte => &.{ .oxlint, .biome, .eslint, .stylelint },
        .json => &.{.biome},
        .css => &.{ .stylelint, .biome },
        .html => &.{ .biome, .eslint },
        .python => &.{.ruff},
        .go => &.{.golangci_lint},
        else => &.{},
    };
}

fn pyprojectHasRuff(dir: []const u8) bool {
    if (builtin.is_test) return false;
    var path_buf: [4096]u8 = undefined;
    const trimmed = std.mem.trimEnd(u8, dir, "\\");
    const marker = "pyproject.toml";
    if (trimmed.len + 1 + marker.len > path_buf.len) return false;
    @memcpy(path_buf[0..trimmed.len], trimmed);
    path_buf[trimmed.len] = '\\';
    @memcpy(path_buf[trimmed.len + 1 ..][0..marker.len], marker);
    const path = path_buf[0 .. trimmed.len + 1 + marker.len];

    var io_impl: std.Io.Threaded = .init_single_threaded;
    defer io_impl.deinit();
    const io = io_impl.io();
    const file = std.Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false, .allow_directory = false }) catch return false;
    defer file.close(io);
    var buf: [64 * 1024]u8 = undefined;
    var reader = file.reader(io, &.{});
    const n = reader.interface.readSliceShort(&buf) catch return false;
    return std.mem.indexOf(u8, buf[0..n], "[tool.ruff") != null;
}

fn hasLinterEvidence(dir: []const u8, kind: ServerKind) bool {
    const markers: []const []const u8 = switch (kind) {
        .oxlint => &.{
            ".oxlintrc.json",
            ".oxlintrc.jsonc",
            "oxlint.config.ts",
            "oxlint.config.mts",
            "oxlint.config.js",
            "oxlint.config.mjs",
            "oxlint.config.cjs",
            "node_modules\\.bin\\oxlint.cmd",
            "node_modules\\.bin\\oxlint.exe",
            "node_modules\\oxlint\\package.json",
        },
        .biome => &.{
            "biome.json",
            "biome.jsonc",
            "node_modules\\.bin\\biome.cmd",
            "node_modules\\.bin\\biome.exe",
            "node_modules\\@biomejs\\biome\\package.json",
        },
        .eslint => &.{
            "eslint.config.js",
            "eslint.config.mjs",
            "eslint.config.cjs",
            "eslint.config.ts",
            "eslint.config.mts",
            "eslint.config.cts",
            ".eslintrc",
            ".eslintrc.js",
            ".eslintrc.cjs",
            ".eslintrc.json",
            ".eslintrc.yaml",
            ".eslintrc.yml",
            "node_modules\\.bin\\eslint.cmd",
            "node_modules\\.bin\\eslint.exe",
        },
        .stylelint => &.{
            ".stylelintrc",
            ".stylelintrc.json",
            ".stylelintrc.js",
            ".stylelintrc.cjs",
            ".stylelintrc.mjs",
            ".stylelintrc.yml",
            ".stylelintrc.yaml",
            "stylelint.config.js",
            "stylelint.config.mjs",
            "stylelint.config.cjs",
            "node_modules\\.bin\\stylelint.cmd",
            "node_modules\\.bin\\stylelint.exe",
        },
        .ruff => &.{
            "ruff.toml",
            ".ruff.toml",
            ".venv\\Scripts\\ruff.exe",
            "venv\\Scripts\\ruff.exe",
            ".pixi\\envs\\default\\Scripts\\ruff.exe",
        },
        .golangci_lint => &.{
            ".golangci.yml",
            ".golangci.yaml",
            ".golangci.toml",
            ".golangci.json",
        },
        else => return false,
    };
    for (markers) |marker| {
        if (hasMarker(dir, marker)) return true;
    }
    if (kind == .ruff and hasMarker(dir, "pyproject.toml")) {
        return pyprojectHasRuff(dir);
    }
    return false;
}

pub fn findLinterRoot(base_dir: []const u8, ceiling: []const u8, kind: ServerKind) ?[]const u8 {
    var cur = base_dir;
    for (0..16) |_| {
        const at_ceiling = sameRoot(cur, ceiling);
        if (!at_ceiling and !trust_mod.containsPath(ceiling, cur)) break;
        if (hasLinterEvidence(cur, kind)) return cur;
        if (at_ceiling) break;
        cur = std.fs.path.dirnameWindows(cur) orelse break;
    }
    return null;
}

pub fn findProjectRoot(base_dir: []const u8, ceiling: []const u8, kind: ServerKind) []const u8 {
    var cur = base_dir;
    for (0..16) |_| {
        if (sameRoot(cur, ceiling)) return ceiling;
        if (!trust_mod.containsPath(ceiling, cur)) break;
        if (hasLanguageMarker(cur, kind)) return cur;
        cur = std.fs.path.dirnameWindows(cur) orelse break;
    }
    return ceiling;
}

pub fn fileUri(gpa: Allocator, path: []const u8) ![]u8 {
    const unc = std.mem.startsWith(u8, path, "\\\\");
    if (std.mem.startsWith(u8, path, "\\\\.\\") or std.mem.startsWith(u8, path, "\\\\?\\")) return error.InvalidPath;
    if (!unc and (path.len < 3 or !std.ascii.isAlphabetic(path[0]) or path[1] != ':' or path[2] != '\\')) return error.InvalidPath;
    const prefix = if (unc) "file://" else "file:///";
    const bytes = if (unc) path[2..] else path;
    var len: usize = prefix.len;
    for (bytes, 0..) |c, i| len += if (uriByte(c, !unc and i == 1)) @as(usize, 1) else 3;
    const out = try gpa.alloc(u8, len);
    var index: usize = prefix.len;
    @memcpy(out[0..index], prefix);
    const hex = "0123456789ABCDEF";
    for (bytes, 0..) |c, i| {
        if (uriByte(c, !unc and i == 1)) {
            out[index] = if (c == '\\') '/' else c;
            index += 1;
        } else {
            out[index..][0..3].* = .{ '%', hex[c >> 4], hex[c & 0xf] };
            index += 3;
        }
    }
    return out;
}

pub fn uriToWindowsPath(gpa: Allocator, uri: []const u8) ![]u8 {
    if (!std.ascii.startsWithIgnoreCase(uri, "file://")) return error.InvalidUri;
    var rest = uri[7..];
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);

    if (rest.len > 0 and rest[0] == '/') {
        rest = rest[1..];
    } else if (rest.len > 0) {
        try buf.appendSlice(gpa, "\\\\");
    }

    var i: usize = 0;
    while (i < rest.len) {
        if (rest[i] == '%') {
            if (i + 2 >= rest.len) return error.InvalidUri;
            const hi = hexVal(rest[i + 1]) orelse return error.InvalidUri;
            const lo = hexVal(rest[i + 2]) orelse return error.InvalidUri;
            const byte = (hi << 4) | lo;
            if (byte == 0) return error.InvalidUri;
            try buf.append(gpa, if (byte == '/') '\\' else byte);
            i += 3;
        } else {
            const byte = rest[i];
            if (byte == 0) return error.InvalidUri;
            try buf.append(gpa, if (byte == '/') '\\' else byte);
            i += 1;
        }
    }
    if (!std.unicode.utf8ValidateSlice(buf.items)) return error.InvalidUri;
    if (std.mem.startsWith(u8, buf.items, "\\\\.\\") or std.mem.startsWith(u8, buf.items, "\\\\?\\")) {
        return error.InvalidUri;
    }
    const items = buf.items;
    const is_drive = items.len >= 3 and std.ascii.isAlphabetic(items[0]) and items[1] == ':' and items[2] == '\\';
    const is_unc = items.len >= 5 and std.mem.startsWith(u8, items, "\\\\");
    if (!is_drive and !is_unc) return error.InvalidUri;
    return buf.toOwnedSlice(gpa);
}

fn hexVal(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'A'...'F' => c - 'A' + 10,
        'a'...'f' => c - 'a' + 10,
        else => null,
    };
}

fn uriByte(c: u8, drive_colon: bool) bool {
    return std.ascii.isAlphanumeric(c) or switch (c) {
        '-', '.', '_', '~', '\\' => true,
        ':' => drive_colon,
        else => false,
    };
}

pub fn folderName(path: []const u8) []const u8 {
    const name = std.fs.path.basenameWindows(path);
    return if (name.len == 0) path else name;
}
