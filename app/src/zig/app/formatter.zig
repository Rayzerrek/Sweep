const std = @import("std");
const builtin = @import("builtin");
const workspace_trust = @import("workspace_trust.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const paths = std.fs.path;

pub const max_bytes = 8 * 1024 * 1024;

pub const Command = struct {
    argv: []const [:0]const u8,
    cwd: [:0]const u8,
    name: []const u8,
};

pub fn supports(path: []const u8) bool {
    return fileKind(path) != null;
}

/// Pass a short-lived arena: the command and all discovery allocations are
/// valid until it is reset. `path` and `ceiling` must be canonical absolute
/// Windows paths, and discovery never ascends above `ceiling`.
pub fn resolve(gpa: Allocator, io: std.Io, path: []const u8, ceiling: []const u8) !?Command {
    if (builtin.os.tag != .windows) return null;
    if (!absolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return null;
    if (!absolute(ceiling) or std.mem.indexOfScalar(u8, ceiling, 0) != null) return null;
    if (!workspace_trust.containsPath(ceiling, path)) return null;
    const kind = fileKind(path) orelse return null;
    const directory = paths.dirnameWindows(path) orelse return null;
    var search: Search = .{ .gpa = gpa, .io = io, .ceiling = ceiling };

    const exe = switch (kind) {
        .web => return resolveWeb(&search, directory, path),
        .python => return resolvePython(&search, directory, path),
        inline else => |native| (try nativeExecutable(&search, directory, native)) orelse return null,
    };
    return switch (kind) {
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
    };
}

fn nativeExecutable(search: *Search, directory: []const u8, comptime kind: FileKind) !?[:0]const u8 {
    if (kind == .zig or kind == .zon) {
        if (try zigOverride(search.gpa)) |exe| {
            if (search.regularFile(exe)) return exe;
            search.gpa.free(exe);
        }
    }
    const name = switch (kind) {
        .zig, .zon => "zig.exe",
        .go => "gofmt.exe",
        .rust => "rustfmt.exe",
        .c_family => "clang-format.exe",
        .lua => "stylua.exe",
        .shell => "shfmt.exe",
        .java => "google-java-format.exe",
        else => unreachable,
    };
    if (try search.projectPixi(directory, name)) |exe| return exe;
    if (try search.activePixi(name)) |exe| return exe;
    if (try search.pathExe(name, if (kind == .rust) directory else null)) |exe| return exe;
    if (kind == .java) return search.pathExe("google-java-format_windows-x86-64.exe", null);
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

    fn pathExe(self: *Search, name: []const u8, rust_directory: ?[]const u8) !?[:0]const u8 {
        const path = try self.env("PATH") orelse return null;
        var entries = std.mem.splitScalar(u8, path, ';');
        while (entries.next()) |entry| {
            var directory = std.mem.trim(u8, entry, " \t");
            if (directory.len >= 2 and directory[0] == '"' and directory[directory.len - 1] == '"') {
                directory = directory[1 .. directory.len - 1];
            }
            // No current directory, rooted paths, drive-relative paths, or shell wrappers.
            if (!absolute(directory)) continue;
            if (try self.executable(directory, name)) |exe| {
                if (rust_directory) |project| {
                    if (self.file(directory, "rustup.exe")) {
                        if (try installedRustfmt(self, project)) |installed| return installed;
                        continue;
                    }
                }
                return exe;
            }
        }
        return null;
    }

    fn projectPixi(self: *Search, start: []const u8, comptime name: []const u8) !?[:0]const u8 {
        var current: ?[]const u8 = start;
        while (current) |dir| : (current = self.withinRepo(dir)) {
            if (try self.pixi(dir, ".pixi\\envs\\default\\", name, true)) |exe| return exe;
        }
        return null;
    }

    fn activePixi(self: *Search, comptime name: []const u8) !?[:0]const u8 {
        const prefix = try self.env("PIXI_PROJECT_ROOT") orelse return null;
        const env_name = try self.env("PIXI_ENVIRONMENT_NAME") orelse return null;
        if (try self.env("CONDA_PREFIX")) |active| {
            if (absolute(active)) {
                if (try self.pixi(active, "", name, false)) |exe| return exe;
            }
        }
        if (absolute(prefix) and safeComponent(env_name)) {
            const parent = try paths.join(self.gpa, &.{ prefix, ".pixi", "envs", env_name });
            if (try self.pixi(parent, "", name, false)) |exe| return exe;
        }
        return null;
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

fn resolveWeb(search: *Search, directory: []const u8, path: []const u8) !?Command {
    const ext = paths.extension(paths.basenameWindows(path));
    var candidates: [web_tools.len]WebCandidate = @splat(.{});
    var project: ?[]const u8 = null;
    var prettier_ignore: ?[]const u8 = null;
    var git_ignore: ?[]const u8 = null;
    var settled: ?WebTool = null;
    var current: ?[]const u8 = directory;
    while (current) |dir| : (current = search.withinRepo(dir)) {
        if (settled != .biome and prettier_ignore == null and search.file(dir, ".prettierignore")) prettier_ignore = dir;
        if (settled != .biome and settled != .oxfmt and git_ignore == null and search.file(dir, ".gitignore")) git_ignore = dir;
        if (settled) |tool| {
            switch (tool) {
                .oxfmt => if (prettier_ignore != null) break,
                .prettier => if (prettier_ignore != null and git_ignore != null) break,
                .biome => unreachable,
            }
            continue;
        }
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
        // Ancestors cannot beat an unambiguous nearer declaration or config,
        // but may still contain its hoisted binary or the ignore files.
        var rank: usize = 0;
        var unique: ?WebTool = null;
        for (web_tools, candidates) |tool, candidate| {
            const evidence = candidate.evidence(null);
            if (evidence > rank) {
                rank = evidence;
                unique = tool;
            } else if (evidence == rank) unique = null;
        }
        if (unique) |tool| {
            if (candidates[@backingInt(tool)].script != null) {
                if (tool == .biome or (prettier_ignore != null and (tool == .oxfmt or git_ignore != null))) break;
                settled = tool;
            }
        }
    }

    var best: usize = 0;
    for (candidates) |candidate| best = @max(best, candidate.evidence(project));
    if (best == 0) return null;
    var node: ?[:0]const u8 = null;
    var looked_for_node = false;
    var selected: ?Command = null;
    for (web_tools, candidates) |tool, candidate| {
        if (candidate.evidence(project) != best) continue;
        var executable: ?[:0]const u8 = null;
        var script: ?[:0]const u8 = null;
        if (candidate.script) |bin| {
            if (!looked_for_node) {
                node = (try search.projectPixi(directory, "node.exe")) orelse
                    (try search.activePixi("node.exe")) orelse (try search.pathExe("node.exe", null));
                looked_for_node = true;
            }
            if (node) |exe| {
                executable = exe;
                script = bin;
            }
        }
        if (executable == null and candidate.configured != null) {
            executable = switch (tool) {
                .biome => try search.pathExe("biome.exe", null),
                .oxfmt => if (oneOf(ext, &(js ++ common_web))) try search.pathExe("oxfmt.exe", null) else null,
                .prettier => null,
            };
        }
        const exe = executable orelse continue;
        // Two equally explicit and runnable tools are ambiguous, not a priority list.
        if (selected != null) return null;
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
        selected = try search.command(cwd, @tagName(tool), argv_storage[0..count]);
    }
    return selected;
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
            if (try search.activePixi(@tagName(tool) ++ ".exe")) |exe| return try pythonCommand(search, directory, path, tool, exe);
        }
    }
    inline for (python_tools) |tool| {
        if (preferred == null or preferred == tool) {
            if (try search.pathExe(@tagName(tool) ++ ".exe", null)) |exe| return try pythonCommand(search, directory, path, tool, exe);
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
    try std.testing.expect((try resolveWeb(&bounded, nested, file_path)) == null);

    var parent_trusted: Search = .{ .gpa = gpa, .io = io, .ceiling = root };
    try std.testing.expectEqualStrings("2024", (try rustEdition(&parent_trusted, nested)).?);
}
