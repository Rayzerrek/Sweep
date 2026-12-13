const std = @import("std");
const builtin = @import("builtin");
const workspace_trust = @import("workspace_trust.zig");
const ServerKind = @import("lsp/types.zig").ServerKind;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const paths = std.fs.path;

pub const max_bytes = 8 * 1024 * 1024;

extern fn sweep_resolve_installed_exe(kind: u32, stem: [*:0]const u8, skip_rustup: bool, out: [*]u8, cap: usize) usize;

pub const Command = struct {
    argv: []const [:0]const u8,
    cwd: [:0]const u8,
    name: []const u8,
    script: ?[]const u8 = null,
};

pub const Resolution = union(enum) {
    selected: Command,
    missing,
    ambiguous,
};

pub fn supports(path: []const u8) bool {
    return fileKind(path) != null;
}

/// Pass a short-lived arena: the command and all discovery allocations are
/// valid until it is reset. `path` and `ceiling` must be canonical absolute
/// Windows paths, and discovery never ascends above `ceiling`.
pub fn resolve(gpa: Allocator, io: std.Io, path: []const u8, ceiling: []const u8) !?Command {
    return switch (try resolveDetailed(gpa, io, path, ceiling)) {
        .selected => |command| command,
        .missing, .ambiguous => null,
    };
}

extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;

const cache_ttl_ms: u64 = 10_000;

const ResolutionCache = struct {
    const capacity = 16;

    const Status = enum { missing, ambiguous, selected };

    const Entry = struct {
        occupied: bool = false,
        kind: FileKind = .web,
        directory: []u8 = &.{},
        ceiling: []u8 = &.{},
        ext: []u8 = &.{},
        timestamp_ms: u64 = 0,
        last_used: u64 = 0,
        status: Status = .missing,
        cwd: [:0]u8 = undefined,
        has_cwd: bool = false,
        name: []u8 = &.{},
        argv: [8][:0]u8 = undefined,
        argv_len: u8 = 0,
        path_arg_idx: ?u8 = null,
        script_arg_idx: ?u8 = null,

        fn freeOwned(self: *Entry, alloc: Allocator) void {
            if (!self.occupied) return;
            alloc.free(self.directory);
            alloc.free(self.ceiling);
            if (self.ext.len > 0) alloc.free(self.ext);
            if (self.has_cwd) alloc.free(self.cwd);
            if (self.name.len > 0) alloc.free(self.name);
            for (0..self.argv_len) |i| {
                if (self.path_arg_idx != @as(u8, @intCast(i))) alloc.free(self.argv[i]);
            }
            self.* = .{};
        }

        fn matches(self: *const Entry, directory: []const u8, ceiling: []const u8, kind: FileKind, ext: []const u8) bool {
            return self.occupied and self.kind == kind and
                std.ascii.eqlIgnoreCase(self.directory, directory) and
                std.ascii.eqlIgnoreCase(self.ceiling, ceiling) and
                std.ascii.eqlIgnoreCase(self.ext, ext);
        }
    };

    lock: std.atomic.Value(bool) = .init(false),
    entries: [capacity]Entry = @splat(.{}),
    clock: u64 = 0,

    fn acquire(self: *ResolutionCache) void {
        while (self.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn release(self: *ResolutionCache) void {
        self.lock.store(false, .release);
    }

    fn lookup(
        self: *ResolutionCache,
        gpa: Allocator,
        directory: []const u8,
        ceiling: []const u8,
        kind: FileKind,
        ext: []const u8,
        path: []const u8,
    ) ?Resolution {
        const now = GetTickCount64();
        self.acquire();
        defer self.release();

        for (&self.entries) |*entry| {
            if (!entry.matches(directory, ceiling, kind, ext)) continue;
            if (now -% entry.timestamp_ms >= cache_ttl_ms) {
                entry.freeOwned(std.heap.c_allocator);
                return null;
            }
            self.clock +%= 1;
            entry.last_used = self.clock;
            return switch (entry.status) {
                .missing => .missing,
                .ambiguous => .ambiguous,
                .selected => blk: {
                    const argv_out = gpa.alloc([:0]const u8, entry.argv_len) catch return null;
                    for (0..entry.argv_len) |i| {
                        const src: []const u8 = if (entry.path_arg_idx == @as(u8, @intCast(i))) path else entry.argv[i];
                        argv_out[i] = gpa.dupeSentinel(u8, src, 0) catch return null;
                    }
                    const cwd_out = gpa.dupeSentinel(u8, entry.cwd, 0) catch return null;
                    const name_out = gpa.dupe(u8, entry.name) catch return null;
                    const script_out = if (entry.script_arg_idx) |si| argv_out[si] else null;
                    break :blk .{ .selected = .{
                        .argv = argv_out,
                        .cwd = cwd_out,
                        .name = name_out,
                        .script = script_out,
                    } };
                },
            };
        }
        return null;
    }

    fn store(
        self: *ResolutionCache,
        directory: []const u8,
        ceiling: []const u8,
        kind: FileKind,
        ext: []const u8,
        path: []const u8,
        res: Resolution,
    ) void {
        const alloc = std.heap.c_allocator;
        var next: Entry = .{
            .occupied = true,
            .kind = kind,
            .timestamp_ms = GetTickCount64(),
        };
        next.directory = alloc.dupe(u8, directory) catch return;
        var committed = false;
        defer if (!committed) next.freeOwned(alloc);
        next.ceiling = alloc.dupe(u8, ceiling) catch return;
        if (ext.len > 0) next.ext = alloc.dupe(u8, ext) catch return;

        switch (res) {
            .missing => next.status = .missing,
            .ambiguous => next.status = .ambiguous,
            .selected => |cmd| {
                if (cmd.argv.len > next.argv.len) return;
                next.status = .selected;
                next.cwd = alloc.dupeSentinel(u8, cmd.cwd, 0) catch return;
                next.has_cwd = true;
                next.name = alloc.dupe(u8, cmd.name) catch return;
                next.argv_len = @intCast(cmd.argv.len);
                for (cmd.argv, 0..) |arg, i| {
                    if (cmd.script != null and arg.ptr == cmd.script.?.ptr) {
                        next.script_arg_idx = @intCast(i);
                    }
                    if (next.path_arg_idx == null and std.mem.eql(u8, arg, path)) {
                        next.path_arg_idx = @intCast(i);
                    } else {
                        next.argv[i] = alloc.dupeSentinel(u8, arg, 0) catch {
                            next.argv_len = @intCast(i);
                            return;
                        };
                    }
                }
            },
        }

        self.acquire();
        defer self.release();
        var target: ?*Entry = null;
        for (&self.entries) |*entry| {
            if (entry.matches(directory, ceiling, kind, ext)) {
                target = entry;
                break;
            }
            if (!entry.occupied and target == null) target = entry;
        }
        if (target == null) {
            target = &self.entries[0];
            for (self.entries[1..]) |*entry| {
                if (entry.last_used < target.?.last_used) target = entry;
            }
        }
        target.?.freeOwned(alloc);
        self.clock +%= 1;
        next.last_used = self.clock;
        target.?.* = next;
        committed = true;
    }
};

var resolution_cache: ResolutionCache = .{};

/// Same lifetime and trust boundary as `resolve`, reporting a runnable tie separately.
pub fn resolveDetailed(gpa: Allocator, io: std.Io, path: []const u8, ceiling: []const u8) !Resolution {
    if (builtin.os.tag != .windows) return .missing;
    if (!absolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return .missing;
    if (!absolute(ceiling) or std.mem.indexOfScalar(u8, ceiling, 0) != null) return .missing;
    if (!workspace_trust.containsPath(ceiling, path)) return .missing;
    const kind = fileKind(path) orelse return .missing;
    const directory = paths.dirnameWindows(path) orelse return .missing;
    const ext = if (kind == .web) paths.extension(paths.basenameWindows(path)) else "";

    if (!builtin.is_test) {
        if (resolution_cache.lookup(gpa, directory, ceiling, kind, ext, path)) |cached| return cached;
    }

    const res = try resolveDetailedUncached(gpa, io, path, ceiling, kind, directory);
    if (!builtin.is_test) {
        resolution_cache.store(directory, ceiling, kind, ext, path, res);
    }
    return res;
}

fn resolveDetailedUncached(gpa: Allocator, io: std.Io, path: []const u8, ceiling: []const u8, kind: FileKind, directory: []const u8) !Resolution {
    var search: Search = .{ .gpa = gpa, .io = io, .ceiling = ceiling };

    const exe = switch (kind) {
        .web => return resolveWeb(&search, directory, path),
        .python => return if (try resolvePython(&search, directory, path)) |command| .{ .selected = command } else .missing,
        inline else => |native| (try nativeExecutable(&search, directory, native)) orelse return .missing,
    };
    return .{ .selected = switch (kind) {
        .zig => try search.command(directory, "zig fmt", &.{ exe, "fmt", "--stdin" }),
        .zon => try search.command(directory, "zig fmt", &.{ exe, "fmt", "--stdin", "--zon" }),
        .go => try search.command(directory, "gofmt", &.{exe}),
        .rust => if (try rustEdition(&search, directory)) |edition|
            try search.command(directory, "rustfmt", &.{ exe, "--emit=stdout", "--edition", edition })
        else
            try search.command(directory, "rustfmt", &.{ exe, "--emit=stdout" }),
        .c_family => try search.command(directory, "clang-format", &.{ exe, "--assume-filename", try gpa.dupeSentinel(u8, path, 0) }),
        .lua => try search.command(directory, "StyLua", &.{ exe, "--search-parent-directories", "--respect-ignores", "--stdin-filepath", try gpa.dupeSentinel(u8, path, 0), "-" }),
        .shell => try search.command(directory, "shfmt", &.{ exe, "--apply-ignore", "-filename", try gpa.dupeSentinel(u8, path, 0) }),
        .java => try search.command(directory, "google-java-format", &.{ exe, "-" }),
        else => unreachable,
    } };
}

fn nativeExecutable(search: *Search, directory: []const u8, comptime kind: FileKind) !?[:0]const u8 {
    if (kind == .zig or kind == .zon) {
        if (try zigOverride(search.gpa)) |exe| {
            if (search.regularFile(exe)) return exe;
            search.gpa.free(exe);
        }
    }
    const name: [:0]const u8 = switch (kind) {
        .zig, .zon => "zig",
        .go => "gofmt",
        .rust => "rustfmt",
        .c_family => "clang-format",
        .lua => "stylua",
        .shell => "shfmt",
        .java => "google-java-format",
        else => unreachable,
    };
    const family: ?ServerKind = switch (kind) {
        .zig, .zon => .zig,
        .go => .go,
        // An arbitrary installed rustup toolchain might not be the project's.
        .rust => null,
        .c_family => .cpp,
        .lua => .lua,
        .java => .java,
        else => null,
    };
    if (try search.resolveExe(directory, name, family, if (kind == .rust) directory else null)) |exe| return exe;
    if (kind == .java) return search.installedExe(.java, "google-java-format_windows-x86-64", null);
    return null;
}

const FileKind = enum { zig, zon, go, rust, c_family, lua, shell, java, web, python };
const js = [_][]const u8{ ".js", ".mjs", ".cjs", ".jsx", ".ts", ".mts", ".cts", ".tsx" };
const common_web = [_][]const u8{ ".json", ".jsonc", ".css", ".graphql", ".gql" };
const broad_web = [_][]const u8{ ".json5", ".html", ".htm", ".vue", ".scss", ".less", ".md", ".markdown", ".mdx", ".yaml", ".yml", ".hbs", ".handlebars" };
const ox_only = [_][]const u8{ ".toml", ".svelte", ".astro" };

fn fileKind(path: []const u8) ?FileKind {
    const base = paths.basenameWindows(path);
    if (oneOf(base, &.{ "package-lock.json", "npm-shrinkwrap.json", "pnpm-lock.yaml" })) return null;
    const ext = paths.extension(base);
    if (oneOf(ext, &.{".zig"})) return .zig;
    if (oneOf(ext, &.{".zon"})) return .zon;
    if (oneOf(ext, &.{".go"})) return .go;
    if (oneOf(ext, &.{".rs"})) return .rust;
    if (oneOf(ext, &.{ ".c", ".h", ".cc", ".cpp", ".cxx", ".hh", ".hpp", ".hxx", ".ipp", ".inl", ".m", ".mm" })) return .c_family;
    if (oneOf(ext, &.{ ".lua", ".luau" })) return .lua;
    if (oneOf(ext, &.{ ".sh", ".bash", ".bats" }) or oneOf(base, &.{ ".bashrc", ".bash_profile" })) return .shell;
    if (oneOf(ext, &.{".java"})) return .java;
    if (oneOf(ext, &.{ ".py", ".pyi" })) return .python;
    if (oneOf(ext, &(js ++ common_web ++ broad_web ++ ox_only))) return .web;
    return null;
}

fn oneOf(value: []const u8, choices: []const []const u8) bool {
    for (choices) |choice| if (std.ascii.eqlIgnoreCase(value, choice)) return true;
    return false;
}

fn absolute(path: []const u8) bool {
    return switch (paths.getWin32PathType(u8, path)) {
        .drive_absolute, .unc_absolute => true,
        else => false,
    };
}

pub fn zigOverride(gpa: Allocator) !?[:0]const u8 {
    const path = try windowsEnv(gpa, "SWEEP_ZIG_EXE") orelse return null;
    defer gpa.free(path);
    if (!isZigOverridePath(path)) return null;
    return try gpa.dupeSentinel(u8, path, 0);
}

fn isZigOverridePath(path: []const u8) bool {
    return absolute(path) and std.mem.indexOfScalar(u8, path, 0) == null and
        std.ascii.eqlIgnoreCase(paths.extension(paths.basenameWindows(path)), ".exe");
}

fn windowsEnv(gpa: Allocator, comptime key: []const u8) !?[]const u8 {
    if (builtin.os.tag != .windows) return null;
    const environment: std.process.Environ = .{ .block = .global };
    const wide = environment.getWindows(std.unicode.utf8ToUtf16LeStringLiteral(key)) orelse return null;
    const bytes = try std.unicode.wtf16LeToWtf8Alloc(gpa, wide);
    if (!std.unicode.utf8ValidateSlice(bytes)) {
        gpa.free(bytes);
        return null;
    }
    return bytes;
}

const Search = struct {
    gpa: Allocator,
    io: std.Io,
    ceiling: []const u8,
    scratch: [Dir.max_path_bytes]u8 = undefined,

    fn join(self: *Search, root: []const u8, child: []const u8) ?[]const u8 {
        const separator = if (root.len != 0 and (root[root.len - 1] == '\\' or root[root.len - 1] == '/')) "" else "\\";
        return std.fmt.bufPrint(&self.scratch, "{s}{s}{s}", .{ root, separator, child }) catch null;
    }

    fn file(self: *Search, root: []const u8, child: []const u8) bool {
        const path = self.join(root, child) orelse return false;
        return self.regularFile(path);
    }

    fn regularFile(self: *Search, path: []const u8) bool {
        const stat = Dir.cwd().statFile(self.io, path, .{}) catch return false;
        return stat.kind == .file;
    }

    fn anyFile(self: *Search, root: []const u8, names: []const []const u8) bool {
        for (names) |name| if (self.file(root, name)) return true;
        return false;
    }

    fn parentWithinCeiling(self: *const Search, directory: []const u8) ?[]const u8 {
        if (workspace_trust.sameFolder(directory, self.ceiling)) return null;
        const parent = paths.dirnameWindows(directory) orelse return null;
        if (!workspace_trust.sameFolder(parent, self.ceiling) and !workspace_trust.containsPath(self.ceiling, parent)) {
            return null;
        }
        return parent;
    }

    fn withinRepo(self: *Search, directory: []const u8) ?[]const u8 {
        // Check the trust boundary before touching the filesystem for .git.
        const parent = self.parentWithinCeiling(directory) orelse return null;
        const marker = self.join(directory, ".git") orelse return null;
        Dir.accessAbsolute(self.io, marker, .{}) catch return parent;
        return null;
    }

    fn executable(self: *Search, root: []const u8, child: []const u8) !?[:0]const u8 {
        const path = self.join(root, child) orelse return null;
        if (!self.regularFile(path)) return null;
        return try self.gpa.dupeSentinel(u8, path, 0);
    }

    fn projectExecutable(self: *Search, root: []const u8, child: []const u8) !?[:0]const u8 {
        const path = self.join(root, child) orelse return null;
        if (!self.regularFile(path)) return null;
        if (!builtin.is_test and !workspace_trust.containsFile(self.ceiling, path)) return null;
        return try self.gpa.dupeSentinel(u8, path, 0);
    }

    fn resolveExe(self: *Search, directory: []const u8, comptime stem: [:0]const u8, family: ?ServerKind, rust_directory: ?[]const u8) !?[:0]const u8 {
        const name = stem ++ ".exe";
        if (try self.projectPixi(directory, name)) |exe| return exe;
        if (try self.activePixi(directory, name)) |exe| return exe;
        return self.installedExe(family, stem, rust_directory);
    }

    fn read(self: *Search, root: []const u8, child: []const u8) !?[]const u8 {
        const path = self.join(root, child) orelse return null;
        // Only project manifests are parsed by the detector, never source files.
        const bytes = Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(256 * 1024)) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
        return if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes;
    }

    fn json(self: *Search, root: []const u8, child: []const u8) !?std.json.Value {
        const bytes = try self.read(root, child) orelse return null;
        return std.json.parseFromSliceLeaky(std.json.Value, self.gpa, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return null,
        };
    }

    fn env(self: *Search, comptime key: []const u8) !?[]const u8 {
        return windowsEnv(self.gpa, key);
    }

    fn installedExe(self: *Search, family: ?ServerKind, stem: [:0]const u8, rust_directory: ?[]const u8) !?[:0]const u8 {
        if (builtin.is_test or builtin.os.tag != .windows) return null;
        const kind = if (family) |known| @backingInt(known) else std.math.maxInt(u32);
        const len = sweep_resolve_installed_exe(kind, stem.ptr, false, &self.scratch, self.scratch.len);
        if (len == 0) return null;
        const exe = try self.gpa.dupeSentinel(u8, self.scratch[0..len], 0);
        if (rust_directory) |project| {
            if (paths.dirnameWindows(exe)) |bin| if (self.file(bin, "rustup.exe")) {
                self.gpa.free(exe);
                if (try installedRustfmt(self, project)) |installed| return installed;
                const next_len = sweep_resolve_installed_exe(kind, stem.ptr, true, &self.scratch, self.scratch.len);
                if (next_len == 0) return null;
                return try self.gpa.dupeSentinel(u8, self.scratch[0..next_len], 0);
            };
        }
        return exe;
    }

    fn projectPixi(self: *Search, start: []const u8, comptime name: []const u8) !?[:0]const u8 {
        var current: ?[]const u8 = start;
        while (current) |dir| : (current = self.withinRepo(dir)) {
            if (try self.pixi(dir, ".pixi\\envs\\default\\", name, true)) |exe| return exe;
        }
        return null;
    }

    fn activePixi(self: *Search, directory: []const u8, comptime name: []const u8) !?[:0]const u8 {
        const root = try self.env("PIXI_PROJECT_ROOT") orelse return null;
        const env_name = try self.env("PIXI_ENVIRONMENT_NAME") orelse return null;
        if (!absolute(root) or !safeComponent(env_name)) return null;
        // Compare on-disk spellings without folding case-sensitive directory names.
        var buffer: workspace_trust.PathBuffer = undefined;
        const len = Dir.realPathFileAbsolute(self.io, root, &buffer) catch return null;
        const project = buffer[0..len];
        if (!workspace_trust.sameFolder(project, directory) and !workspace_trust.containsPath(project, directory)) return null;
        // CONDA_PREFIX may refer to a different activation in the same shell.
        const prefix = try paths.join(self.gpa, &.{ project, ".pixi", "envs", env_name });
        return self.pixi(prefix, "", name, false);
    }

    fn pixi(self: *Search, root: []const u8, comptime prefix: []const u8, comptime name: []const u8, comptime project_local: bool) !?[:0]const u8 {
        const locations: []const []const u8 = &.{ prefix ++ "Scripts\\" ++ name, prefix ++ "Library\\bin\\" ++ name, prefix ++ "bin\\" ++ name, prefix ++ name };
        for (locations) |location| {
            const found = if (project_local) try self.projectExecutable(root, location) else try self.executable(root, location);
            if (found) |exe| return exe;
        }
        if (comptime std.mem.eql(u8, name, "zig.exe")) {
            if (builtin.cpu.arch == .x86_64) {
                return if (project_local)
                    self.projectExecutable(root, prefix ++ "Library\\bin\\x86_64-w64-mingw32-zig.exe")
                else
                    self.executable(root, prefix ++ "Library\\bin\\x86_64-w64-mingw32-zig.exe");
            }
        }
        return null;
    }

    fn command(self: *Search, directory: []const u8, name: []const u8, argv: []const [:0]const u8) !Command {
        return .{ .cwd = try self.gpa.dupeSentinel(u8, directory, 0), .name = name, .argv = try self.gpa.dupe([:0]const u8, argv) };
    }
};

const WebTool = enum { oxfmt, biome, prettier };
const web_tools = [_]WebTool{ .oxfmt, .biome, .prettier };
const oxfmt_config = [_][]const u8{ ".oxfmtrc.json", ".oxfmtrc.jsonc", "oxfmt.config.ts", "oxfmt.config.mts" };
const prettier_config = [_][]const u8{
    ".prettierrc",        ".prettierrc.json",    ".prettierrc.json5",   ".prettierrc.yaml",   ".prettierrc.yml",     ".prettierrc.toml",
    ".prettierrc.js",     ".prettierrc.cjs",     ".prettierrc.mjs",     ".prettierrc.ts",     ".prettierrc.cts",     ".prettierrc.mts",
    "prettier.config.js", "prettier.config.cjs", "prettier.config.mjs", "prettier.config.ts", "prettier.config.cts", "prettier.config.mts",
};

const WebCandidate = struct {
    configured: ?[]const u8 = null,
    declared: ?[]const u8 = null,
    installed_at: ?[]const u8 = null,
    script: ?[:0]const u8 = null,

    fn evidence(self: WebCandidate, project: ?[]const u8) usize {
        const config_rank = if (self.configured) |dir| dir.len * 3 + 2 else 0;
        const declared_rank = if (self.declared) |dir| dir.len * 3 + 1 else 0;
        if (config_rank != 0 or declared_rank != 0) return @max(config_rank, declared_rank);
        // An undeclared transitive dependency at a hoist root is not project intent.
        if (project) |dir| {
            if (self.installed_at) |installed| if (std.mem.eql(u8, dir, installed)) return 1;
        }
        return 0;
    }
};

fn packageName(tool: WebTool) []const u8 {
    return switch (tool) {
        .oxfmt => "oxfmt",
        .biome => "@biomejs/biome",
        .prettier => "prettier",
    };
}

fn webSupports(tool: WebTool, ext: []const u8) bool {
    if (oneOf(ext, &(js ++ common_web))) return true;
    return switch (tool) {
        // Stick to formats supported across commonly-installed Biome releases;
        // HTML and framework formatters require opt-in in current releases.
        .biome => false,
        .prettier => oneOf(ext, &broad_web),
        .oxfmt => oneOf(ext, &(broad_web ++ ox_only)),
    };
}

fn resolveWeb(search: *Search, directory: []const u8, path: []const u8) !Resolution {
    const ext = paths.extension(paths.basenameWindows(path));
    var candidates: [web_tools.len]WebCandidate = @splat(.{});
    var project: ?[]const u8 = null;
    var prettier_ignore: ?[]const u8 = null;
    var git_ignore: ?[]const u8 = null;
    var current: ?[]const u8 = directory;
    while (current) |dir| : (current = search.withinRepo(dir)) {
        if (prettier_ignore == null and search.file(dir, ".prettierignore")) prettier_ignore = dir;
        if (git_ignore == null and search.file(dir, ".gitignore")) git_ignore = dir;
        const package = try search.json(dir, "package.json");
        if (package != null and project == null) project = dir;
        for (web_tools, &candidates) |tool, *candidate| {
            if (!webSupports(tool, ext)) continue;
            if (candidate.configured == null and switch (tool) {
                .oxfmt => search.anyFile(dir, &oxfmt_config),
                .biome => search.anyFile(dir, &.{ "biome.json", "biome.jsonc" }),
                .prettier => search.anyFile(dir, &prettier_config) or (if (package) |pkg| jsonField(pkg, "prettier") != null else false),
            }) candidate.configured = dir;
            if (package) |pkg| {
                if (candidate.declared == null and hasDependency(pkg, packageName(tool))) candidate.declared = dir;
            }
            if (candidate.script == null) {
                if (try npmScript(search, dir, tool)) |script| {
                    candidate.script = script;
                    candidate.installed_at = dir;
                }
            }
        }
    }

    var best: usize = 0;
    for (candidates) |candidate| best = @max(best, candidate.evidence(project));
    if (best == 0) return .missing;
    var node: ?[:0]const u8 = null;
    var looked_for_node = false;
    var selected: ?Command = null;
    for (web_tools, candidates) |tool, candidate| {
        if (candidate.evidence(project) != best) continue;
        var executable: ?[:0]const u8 = null;
        var script: ?[:0]const u8 = null;
        if (candidate.script) |bin| {
            if (!looked_for_node) {
                node = try search.resolveExe(directory, "node", null, null);
                looked_for_node = true;
            }
            if (node) |exe| {
                executable = exe;
                script = bin;
            }
        }
        if (executable == null and candidate.configured != null) {
            executable = switch (tool) {
                .biome => try search.installedExe(null, "biome", null),
                .oxfmt => if (oneOf(ext, &(js ++ common_web))) try search.installedExe(null, "oxfmt", null) else null,
                .prettier => null,
            };
        }
        const exe = executable orelse continue;
        // Two equally explicit and runnable tools are ambiguous, not a priority list.
        if (selected != null) return .ambiguous;
        const filename = try search.gpa.dupeSentinel(u8, path, 0);
        const args: []const [:0]const u8 = switch (tool) {
            .biome => &.{ "format", "--stdin-file-path", filename },
            .oxfmt, .prettier => &.{ "--stdin-filepath", filename },
        };
        var argv_storage: [8][:0]const u8 = undefined;
        argv_storage[0] = exe;
        var count: usize = 1;
        if (script) |bin| {
            argv_storage[count] = bin;
            count += 1;
        }
        @memcpy(argv_storage[count .. count + args.len], args);
        count += args.len;
        const anchor = candidate.configured orelse candidate.declared orelse candidate.installed_at.?;
        const cwd = switch (tool) {
            .oxfmt => prettier_ignore orelse anchor,
            .prettier => prettier_ignore orelse git_ignore orelse anchor,
            .biome => anchor,
        };
        if (tool == .prettier and prettier_ignore != null and git_ignore != null and !std.mem.eql(u8, prettier_ignore.?, git_ignore.?)) {
            // Custom ignore arguments replace both defaults. Supply both
            // explicitly when they were found in different directories.
            argv_storage[count..][0..4].* = .{
                "--ignore-path", try paths.joinZ(search.gpa, &.{ prettier_ignore.?, ".prettierignore" }),
                "--ignore-path", try paths.joinZ(search.gpa, &.{ git_ignore.?, ".gitignore" }),
            };
            count += 4;
        }
        var command = try search.command(cwd, @tagName(tool), argv_storage[0..count]);
        command.script = script;
        selected = command;
    }
    return if (selected) |command| .{ .selected = command } else .missing;
}

fn jsonField(value: std.json.Value, key: []const u8) ?std.json.Value {
    return if (value == .object) value.object.get(key) else null;
}

fn hasDependency(package: std.json.Value, name: []const u8) bool {
    for (&[_][]const u8{ "devDependencies", "dependencies", "optionalDependencies", "peerDependencies" }) |field| {
        if (jsonField(package, field)) |table| if (jsonField(table, name)) |version| {
            if (version == .string) return true;
        };
    }
    return false;
}

fn npmScript(search: *Search, dir: []const u8, tool: WebTool) !?[:0]const u8 {
    const manifest = switch (tool) {
        .oxfmt => "node_modules\\oxfmt\\package.json",
        .biome => "node_modules\\@biomejs\\biome\\package.json",
        .prettier => "node_modules\\prettier\\package.json",
    };
    const package = try search.json(dir, manifest) orelse return null;
    const name = jsonField(package, "name") orelse return null;
    if (name != .string or !std.mem.eql(u8, name.string, packageName(tool))) return null;
    const bin = jsonField(package, "bin") orelse return null;
    const entry = if (bin == .string) bin else jsonField(bin, @tagName(tool)) orelse return null;
    if (entry != .string or !safeBin(entry.string)) return null;
    const relative = strippedBin(entry.string);
    const prefix = search.join(dir, manifest[0 .. manifest.len - "\\package.json".len]) orelse return null;
    const tail = std.fmt.bufPrint(search.scratch[prefix.len..], "\\{s}", .{relative}) catch return null;
    const path = search.scratch[0 .. prefix.len + tail.len];
    if (!search.regularFile(path)) return null;
    if (!builtin.is_test and !workspace_trust.containsFile(search.ceiling, path)) return null;
    return try search.gpa.dupeSentinel(u8, path, 0);
}

fn safeComponent(component: []const u8) bool {
    if (component.len == 0 or component[component.len - 1] == '.' or component[component.len - 1] == ' ') return false;
    for (component) |byte| {
        if (byte < 32 or std.mem.indexOfScalar(u8, "\\/:*?\"<>|", byte) != null) return false;
    }
    return true;
}

fn strippedBin(bin: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, bin, "./") or std.mem.startsWith(u8, bin, ".\\")) bin[2..] else bin;
}

fn safeBin(bin: []const u8) bool {
    const relative = strippedBin(bin);
    if (relative.len == 0) return false;
    var components = std.mem.splitAny(u8, relative, "/\\");
    while (components.next()) |component| if (!safeComponent(component)) return false;
    return true;
}

const PythonTool = enum { ruff, black };
const python_tools = [_]PythonTool{ .ruff, .black };

fn resolvePython(search: *Search, directory: []const u8, path: []const u8) !?Command {
    const Installed = struct { exe: [:0]const u8, directory_len: usize };
    var local: [python_tools.len]?Installed = @splat(null);
    var preferred: ?PythonTool = null;
    var current: ?[]const u8 = directory;
    while (current) |dir| : (current = search.withinRepo(dir)) {
        if (preferred == null) {
            const pyproject = (try search.read(dir, "pyproject.toml")) orelse "";
            if (tomlHasSection(pyproject, "tool.ruff.format")) {
                preferred = .ruff;
            } else if (tomlHasSection(pyproject, "tool.black")) {
                preferred = .black;
            } else if (search.anyFile(dir, &.{ "ruff.toml", ".ruff.toml" }) or tomlHasSection(pyproject, "tool.ruff")) {
                preferred = .ruff;
            }
        }
        inline for (python_tools, 0..) |tool, index| {
            if (local[index] == null) {
                const exe = @tagName(tool) ++ ".exe";
                const installed = (try search.projectExecutable(dir, ".venv\\Scripts\\" ++ exe)) orelse
                    (try search.projectExecutable(dir, "venv\\Scripts\\" ++ exe)) orelse
                    (try search.pixi(dir, ".pixi\\envs\\default\\", exe, true));
                if (installed) |path_exe| local[index] = .{ .exe = path_exe, .directory_len = dir.len };
            }
        }
        if (preferred) |tool| if (local[@backingInt(tool)] != null) break;
    }

    var chosen: ?Installed = null;
    var chosen_tool: PythonTool = undefined;
    for (python_tools, local) |tool, maybe_installed| {
        if (preferred != null and preferred != tool) continue;
        const installed = maybe_installed orelse continue;
        if (chosen == null or installed.directory_len > chosen.?.directory_len) {
            chosen = installed;
            chosen_tool = tool;
        }
    }
    if (chosen) |installed| return try pythonCommand(search, directory, path, chosen_tool, installed.exe);
    inline for (python_tools) |tool| {
        if (preferred == null or preferred == tool) {
            if (try search.activePixi(directory, @tagName(tool) ++ ".exe")) |exe| return try pythonCommand(search, directory, path, tool, exe);
        }
    }
    inline for (python_tools) |tool| {
        if (preferred == null or preferred == tool) {
            if (try search.installedExe(.python, @tagName(tool), null)) |exe| return try pythonCommand(search, directory, path, tool, exe);
        }
    }
    return null;
}

fn pythonCommand(search: *Search, directory: []const u8, path: []const u8, tool: PythonTool, exe: [:0]const u8) !Command {
    const filename = try search.gpa.dupeSentinel(u8, path, 0);
    return switch (tool) {
        .ruff => search.command(directory, "Ruff", &.{ exe, "format", "--force-exclude", "--stdin-filename", filename, "-" }),
        .black => search.command(directory, "Black", &.{ exe, "--quiet", "--stdin-filename", filename, "-" }),
    };
}

fn uncommented(text: []const u8) []const u8 {
    return std.mem.trim(u8, text[0 .. std.mem.indexOfScalar(u8, text, '#') orelse text.len], " \t\r");
}

fn tomlSection(line: []const u8) ?[]const u8 {
    if (line.len < 2 or line[0] != '[' or line[line.len - 1] != ']') return null;
    return std.mem.trim(u8, line[1 .. line.len - 1], " \t");
}

fn tomlHasSection(text: []const u8, wanted: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        if (tomlSection(uncommented(raw))) |section| if (std.mem.eql(u8, section, wanted)) return true;
    }
    return false;
}

// These lookups only read the simple literal keys emitted by Cargo/rustup;
// the formatters still own parsing their actual configuration files.
fn tomlValue(text: []const u8, wanted_section: []const u8, wanted_key: []const u8) ?[]const u8 {
    var section: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = uncommented(raw);
        if (tomlSection(line)) |next| {
            section = next;
            continue;
        }
        if (!std.mem.eql(u8, section, wanted_section)) continue;
        const equal = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, line[0..equal], " \t"), wanted_key)) continue;
        return std.mem.trim(u8, line[equal + 1 ..], " \t");
    }
    return null;
}

fn tomlString(value: ?[]const u8) ?[]const u8 {
    const raw = value orelse return null;
    if (raw.len < 2 or (raw[0] != '"' and raw[0] != '\'') or raw[raw.len - 1] != raw[0]) return null;
    return raw[1 .. raw.len - 1];
}

fn editionFlag(edition: ?[]const u8) ?[:0]const u8 {
    const value = edition orelse return null;
    for (&[_][:0]const u8{ "2015", "2018", "2021", "2024" }) |known| {
        if (std.mem.eql(u8, value, known)) return known;
    }
    return null;
}

fn rustEdition(search: *Search, directory: []const u8) !?[:0]const u8 {
    var found_crate = false;
    var inherit = false;
    var current: ?[]const u8 = directory;
    while (current) |dir| : (current = search.withinRepo(dir)) {
        const cargo = try search.read(dir, "Cargo.toml") orelse continue;
        if (!found_crate and tomlHasSection(cargo, "package")) {
            found_crate = true;
            if (editionFlag(tomlString(tomlValue(cargo, "package", "edition")))) |edition| return edition;
            const workspace = tomlValue(cargo, "package", "edition.workspace");
            inherit = if (workspace) |value| std.mem.eql(u8, value, "true") else false;
            if (!inherit) return null;
        }
        if (inherit) {
            if (editionFlag(tomlString(tomlValue(cargo, "workspace.package", "edition")))) |edition| return edition;
        }
    }
    return null;
}

fn installedRustfmt(search: *Search, directory: []const u8) !?[:0]const u8 {
    // rustup proxies can download a missing active toolchain. Resolve an already
    // installed toolchain directly rather than invoking rustup or its proxy.
    const home = (try search.env("RUSTUP_HOME")) orelse blk: {
        const profile = try search.env("USERPROFILE") orelse return null;
        if (!absolute(profile)) return null;
        break :blk try paths.join(search.gpa, &.{ profile, ".rustup" });
    };
    if (!absolute(home)) return null;
    const settings = (try search.read(home, "settings.toml")) orelse "";
    var channel = try search.env("RUSTUP_TOOLCHAIN");
    var current: ?[]const u8 = directory;
    while (channel == null) {
        const dir = current orelse break;
        if (try search.read(dir, "rust-toolchain.toml")) |toolchain| {
            channel = tomlString(tomlValue(toolchain, "toolchain", "channel"));
            if (channel == null) return null;
        } else if (try search.read(dir, "rust-toolchain")) |toolchain| {
            channel = uncommented(std.mem.trim(u8, toolchain, " \t\r\n"));
        }
        current = search.withinRepo(dir);
    }
    const name = channel orelse tomlString(tomlValue(settings, "", "default_toolchain")) orelse return null;
    if (!safeComponent(name)) return null;
    const toolchains = try paths.join(search.gpa, &.{ home, "toolchains" });
    const named = try paths.join(search.gpa, &.{ toolchains, name });
    if (try search.executable(named, "bin\\rustfmt.exe")) |exe| return exe;
    const host = tomlString(tomlValue(settings, "", "default_host_triple")) orelse switch (builtin.cpu.arch) {
        .x86_64 => "x86_64-pc-windows-msvc",
        .aarch64 => "aarch64-pc-windows-msvc",
        else => return null,
    };
    if (!safeComponent(host)) return null;
    const full = try std.fmt.allocPrint(search.gpa, "{s}-{s}\\bin\\rustfmt.exe", .{ name, host });
    return search.executable(toolchains, full);
}

test "Zig executable override requires an absolute native launcher" {
    try std.testing.expect(isZigOverridePath("C:\\Zig Toolchain\\zig.EXE"));
    try std.testing.expect(!isZigOverridePath("C:\\tools\\zig.cmd"));
    try std.testing.expect(!isZigOverridePath("C:\\tools\\zig.exe --help"));
    try std.testing.expect(!isZigOverridePath("C:zig.exe"));
    try std.testing.expect(!isZigOverridePath("zig.exe"));
}

test "formatter eligibility follows file names rather than syntax groups" {
    try std.testing.expect(supports("C:\\project\\build.zig.zon"));
    try std.testing.expect(supports("C:\\project\\src\\main.CPP"));
    try std.testing.expect(supports("C:\\project\\.bashrc"));
    try std.testing.expect(!supports("C:\\project\\package-lock.json"));
    try std.testing.expect(!supports("C:\\project\\data.txt"));
    try std.testing.expect(webSupports(.biome, ".ts"));
    try std.testing.expect(!webSupports(.biome, ".html"));
    try std.testing.expect(!webSupports(.prettier, ".toml"));
}

test "nearest explicit formatter evidence outranks unrelated hoists" {
    const root = "C:\\repo";
    const child = root ++ "\\packages\\child";
    const hoisted = WebCandidate{ .installed_at = root };
    const configured = WebCandidate{ .configured = child, .installed_at = root };
    const declared = WebCandidate{ .declared = child, .installed_at = root };
    const parent_configured = WebCandidate{ .configured = root, .installed_at = root };
    try std.testing.expectEqual(@as(usize, 0), hoisted.evidence(child));
    try std.testing.expect(hoisted.evidence(root) > 0);
    try std.testing.expect(configured.evidence(child) > declared.evidence(child));
    try std.testing.expect(declared.evidence(child) > parent_configured.evidence(child));
}

test "project bins cannot point outside their package root" {
    try std.testing.expect(safeBin("./bin/biome"));
    try std.testing.expect(safeBin("bin/prettier.cjs"));
    try std.testing.expect(!safeBin("bin/../escape.js"));
    try std.testing.expect(!safeBin("bin/.. /escape.js"));
    try std.testing.expect(!safeBin("C:escape.js"));
    try std.testing.expect(!safeBin("\\escape.js"));
    try std.testing.expect(!absolute("\\unqualified\\bin"));
    try std.testing.expect(!absolute("C:relative\\bin"));
    try std.testing.expect(absolute("C:\\qualified\\bin"));
}

test "formatter discovery stops at the trusted folder ceiling" {
    const search: Search = .{ .gpa = std.testing.allocator, .io = std.testing.io, .ceiling = "C:\\repo\\subdir" };
    try std.testing.expectEqualStrings("C:\\repo\\subdir", search.parentWithinCeiling("C:\\repo\\subdir\\nested").?);
    try std.testing.expectEqualStrings("C:\\repo\\subdir\\a", search.parentWithinCeiling("C:\\repo\\subdir\\a\\b").?);
    try std.testing.expect(search.parentWithinCeiling("C:\\repo\\subdir") == null);
    try std.testing.expect(search.parentWithinCeiling("C:\\repo\\subdir\\") == null);
    try std.testing.expect(search.parentWithinCeiling("C:\\repo") == null);
    try std.testing.expect(search.parentWithinCeiling("C:\\repo\\subdir-other\\nested") == null);
    try std.testing.expect((try resolve(std.testing.allocator, std.testing.io, "C:\\repo\\index.ts", "C:\\repo\\subdir")) == null);
}

test "parent formatter config outside the trusted subfolder is ignored" {
    if (builtin.os.tag != .windows) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = ".prettierrc", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Cargo.toml", .data = "[package]\nedition = \"2024\"\n" });
    try tmp.dir.createDirPath(io, "subdir\\nested");
    try tmp.dir.writeFile(io, .{ .sub_path = "subdir\\nested\\index.ts", .data = "const x=1;\n" });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    const subdir = try paths.join(gpa, &.{ root, "subdir" });
    const nested = try paths.join(gpa, &.{ subdir, "nested" });
    const file_path = try paths.join(gpa, &.{ nested, "index.ts" });

    var bounded: Search = .{ .gpa = gpa, .io = io, .ceiling = subdir };
    try std.testing.expect((try rustEdition(&bounded, nested)) == null);
    try std.testing.expect((try resolveWeb(&bounded, nested, file_path)) == .missing);

    var parent_trusted: Search = .{ .gpa = gpa, .io = io, .ceiling = root };
    try std.testing.expectEqualStrings("2024", (try rustEdition(&parent_trusted, nested)).?);
}

test "detailed formatter resolution distinguishes tied runnable tools" {
    if (builtin.os.tag != .windows) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, ".pixi\\envs\\default");
    try tmp.dir.createDirPath(io, "node_modules\\oxfmt");
    try tmp.dir.createDirPath(io, "node_modules\\@biomejs\\biome");
    try tmp.dir.writeFile(io, .{ .sub_path = ".pixi\\envs\\default\\node.exe", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "package.json", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".oxfmtrc.json", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "biome.json", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules\\oxfmt\\package.json", .data = "{\"name\":\"oxfmt\",\"bin\":\"cli.js\"}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules\\@biomejs\\biome\\package.json", .data = "{\"name\":\"@biomejs/biome\",\"bin\":\"cli.js\"}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules\\oxfmt\\cli.js", .data = "" });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    const path = try paths.join(gpa, &.{ root, "index.ts" });
    const unsupported = try paths.join(gpa, &.{ root, "notes.txt" });
    try std.testing.expect((try resolveDetailed(gpa, io, unsupported, root)) == .missing);
    const command = (try resolveDetailed(gpa, io, path, root)).selected;
    try std.testing.expectEqualStrings("oxfmt", command.name);
    try std.testing.expectEqualStrings(command.argv[1], command.script.?);
    try tmp.dir.writeFile(io, .{ .sub_path = "node_modules\\@biomejs\\biome\\cli.js", .data = "" });
    try std.testing.expect((try resolveDetailed(gpa, io, path, root)) == .ambiguous);
    try std.testing.expect((try resolve(gpa, io, path, root)) == null);
}

test "the formatter can select the project Pixi Zig launcher" {
    if (builtin.os.tag != .windows or builtin.cpu.arch != .x86_64) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const local_bin = ".pixi\\envs\\default\\Library\\bin";
    const image = local_bin ++ "\\x86_64-w64-mingw32-zig.exe";
    try tmp.dir.createDirPath(io, local_bin);
    try tmp.dir.writeFile(io, .{ .sub_path = image, .data = "" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    const expected = try paths.join(gpa, &.{ root, image });
    var search: Search = .{ .gpa = gpa, .io = io, .ceiling = root };
    try std.testing.expectEqualStrings(expected, (try search.projectPixi(root, "zig.exe")).?);
}

extern "kernel32" fn SetEnvironmentVariableW([*:0]const u16, ?[*:0]const u16) callconv(.winapi) i32;

test "the active Pixi formatter belongs to the project despite casing differences" {
    @setEvalBranchQuota(3000);
    if (builtin.os.tag != .windows) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "Project\\.pixi\\envs\\dev");
    try tmp.dir.createDirPath(io, "Unrelated");
    try tmp.dir.writeFile(io, .{ .sub_path = "Project\\.pixi\\envs\\dev\\gofmt.exe", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Unrelated\\gofmt.exe", .data = "" });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    const project = try paths.join(gpa, &.{ root, "Project" });
    const env_project = try paths.join(gpa, &.{ root, "project" });
    const unrelated = try paths.join(gpa, &.{ root, "Unrelated" });
    const keys = .{ "PIXI_PROJECT_ROOT", "PIXI_ENVIRONMENT_NAME", "CONDA_PREFIX" };
    const values = .{ env_project, "dev", unrelated };
    var previous: [keys.len]?[:0]const u16 = undefined;
    inline for (keys, 0..) |key, i| {
        previous[i] = if (try windowsEnv(gpa, key)) |value| try std.unicode.utf8ToUtf16LeAllocZ(gpa, value) else null;
    }
    defer inline for (keys, 0..) |key, i| {
        _ = SetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral(key), if (previous[i]) |value| value.ptr else null);
    };
    inline for (keys, values) |key, value| {
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(gpa, value);
        try std.testing.expect(SetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral(key), wide.ptr) != 0);
    }
    var search: Search = .{ .gpa = gpa, .io = io, .ceiling = project };
    const exe = try search.activePixi(project, "gofmt.exe");
    try std.testing.expect(exe != null);
    try std.testing.expectEqualStrings(try paths.join(gpa, &.{ project, ".pixi\\envs\\dev\\gofmt.exe" }), exe.?);
    try std.testing.expect((try search.activePixi(unrelated, "gofmt.exe")) == null);
}
