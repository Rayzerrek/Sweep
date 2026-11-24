const std = @import("std");
const builtin = @import("builtin");
const lua = @import("lua");
const Settings = @import("../workspace/settings.zig").Settings;

pub const lsp_search_paths_capacity = 4096;

pub const Config = struct {
    editor: Settings = .{},
    tab_size_set: bool = false,
    restore_session: bool = true,
    lsp_enabled: bool = true,
    workspace_tools: bool = true,
    lsp_search_paths: [lsp_search_paths_capacity]u8 = undefined,
    lsp_search_paths_len: usize = 0,

    pub fn lspSearchPaths(self: *const Config) []const u8 {
        return self.lsp_search_paths[0..self.lsp_search_paths_len];
    }
};

const max_source = 64 * 1024;
const State = lua.lua_State;
extern fn sweep_lua_new(used: *usize) ?*State;
extern fn sweep_lua_eval(state: *State, source: [*]const u8, size: usize) c_int;

pub fn load(gpa: std.mem.Allocator) !Config {
    if (builtin.os.tag != .windows) return .{};

    const environ: std.process.Environ = .{ .block = .global };
    const local_app_data = environ.getWindows(std.unicode.utf8ToUtf16LeStringLiteral("LOCALAPPDATA")) orelse return .{};
    if (local_app_data.len == 0) return .{};
    if (!std.fs.path.isAbsoluteWindowsW(local_app_data)) return error.InvalidLocalAppDataPath;
    const directory = try std.unicode.wtf16LeToWtf8Alloc(gpa, local_app_data);
    defer gpa.free(directory);
    const path = try std.fs.path.join(gpa, &.{ directory, "Sweep", "config.lua" });
    defer gpa.free(path);

    const io = std.Io.Threaded.global_single_threaded.io();
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_source + 1)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        error.StreamTooLong => return error.ConfigTooLarge,
        else => return err,
    };
    defer gpa.free(bytes);
    return evaluate(if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes);
}

fn evaluate(source: []const u8) !Config {
    var used: usize = undefined;
    const state = sweep_lua_new(&used) orelse return error.ConfigMemoryLimit;
    defer lua.lua_close(state);
    switch (sweep_lua_eval(state, source.ptr, source.len)) {
        lua.LUA_OK => {},
        lua.LUA_ERRMEM => return error.ConfigMemoryLimit,
        lua.LUA_ERRSYNTAX => return error.ConfigSyntaxError,
        -1 => return error.ConfigInstructionLimit,
        else => return error.ConfigRuntimeError,
    }
    if (lua.lua_type(state, -1) != lua.LUA_TTABLE) return error.ConfigMustReturnTable;

    var config: Config = .{};
    var fields = FieldIterator.init(state);
    while (fields.next()) |key| {
        switch (std.meta.stringToEnum(enum { restore_session, lsp, editor }, key) orelse continue) {
            .restore_session => config.restore_session = try readBool(state),
            .lsp => try readLsp(state, &config),
            .editor => try readEditor(state, &config.editor, &config.tab_size_set),
        }
    }
    return config;
}

// Iterate raw table entries to avoid arbitrary Lua calls or key allocations.
const FieldIterator = struct {
    state: *State,
    table: c_int,
    started: bool = false,

    fn init(state: *State) FieldIterator {
        return .{ .state = state, .table = lua.lua_gettop(state) };
    }

    fn next(self: *FieldIterator) ?[]const u8 {
        const state = self.state;
        if (self.started) lua.lua_settop(state, -2) else lua.lua_pushnil(state);
        self.started = true;
        while (lua.lua_next(state, self.table) != 0) {
            if (lua.lua_type(state, -2) == lua.LUA_TSTRING) return readString(state, -2);
            lua.lua_settop(state, -2);
        }
        return null;
    }
};

fn readLsp(state: *State, config: *Config) !void {
    if (lua.lua_type(state, -1) != lua.LUA_TTABLE) return error.InvalidConfigValue;
    var fields = FieldIterator.init(state);
    while (fields.next()) |key| {
        switch (std.meta.stringToEnum(enum { enabled, workspace_tools, search_paths }, key) orelse continue) {
            .enabled => config.lsp_enabled = try readBool(state),
            .workspace_tools => config.workspace_tools = try readBool(state),
            .search_paths => try readSearchPaths(state, config),
        }
    }
}

fn readSearchPaths(state: *State, config: *Config) !void {
    if (lua.lua_type(state, -1) != lua.LUA_TTABLE) return error.InvalidConfigValue;
    const table = lua.lua_gettop(state);
    const count = lua.lua_rawlen(state, table);
    if (count > lsp_search_paths_capacity) return error.InvalidConfigValue;

    // Reject non-array keys and holes, including keys outside Lua's raw length.
    lua.lua_pushnil(state);
    var seen: usize = 0;
    while (lua.lua_next(state, table) != 0) : (seen += 1) {
        if (lua.lua_isinteger(state, -2) == 0) return error.InvalidConfigValue;
        const index = lua.lua_tointegerx(state, -2, null);
        if (index < 1 or index > @as(lua.lua_Integer, @intCast(count))) return error.InvalidConfigValue;
        lua.lua_settop(state, -2);
    }
    if (seen != count) return error.InvalidConfigValue;

    for (0..count) |i| {
        if (lua.lua_rawgeti(state, table, @intCast(i + 1)) != lua.LUA_TSTRING) return error.InvalidConfigValue;
        const path = readString(state, -1);
        if (path.len == 0 or !std.unicode.utf8ValidateSlice(path)) return error.InvalidConfigValue;
        for (path) |byte| {
            if (byte < 32 or byte == ';' or byte == '"') return error.InvalidConfigValue;
        }
        const start = config.lsp_search_paths_len + @intFromBool(i != 0);
        if (start > lsp_search_paths_capacity or path.len > lsp_search_paths_capacity - start) {
            return error.InvalidConfigValue;
        }
        if (i != 0) config.lsp_search_paths[start - 1] = ';';
        @memcpy(config.lsp_search_paths[start..][0..path.len], path);
        config.lsp_search_paths_len = start + path.len;
        lua.lua_settop(state, -2);
    }
}

fn readEditor(state: *State, editor: *Settings, tab_size_set: *bool) !void {
    if (lua.lua_type(state, -1) != lua.LUA_TTABLE) return error.InvalidConfigValue;
    var fields = FieldIterator.init(state);
    while (fields.next()) |key| {
        switch (std.meta.stringToEnum(std.meta.FieldEnum(Settings), key) orelse continue) {
            .font_family => {
                if (lua.lua_type(state, -1) != lua.LUA_TSTRING) return error.InvalidConfigValue;
                const font = readString(state, -1);
                if (font.len == 0 or font.len >= editor.font_family.len or
                    !std.unicode.utf8ValidateSlice(font) or std.mem.findScalar(u8, font, 0) != null)
                {
                    return error.InvalidConfigValue;
                }
                editor.setFontFamily(font);
            },
            .editor_font_size => editor.editor_font_size = try readInteger(state, 9, 32),
            .terminal_font_size => editor.terminal_font_size = try readInteger(state, 9, 32),
            .tab_size => {
                editor.tab_size = try readInteger(state, 2, 8);
                tab_size_set.* = true;
            },
            .sidebar_width => {
                if (lua.lua_type(state, -1) != lua.LUA_TNUMBER) return error.InvalidConfigValue;
                const width = lua.lua_tonumberx(state, -1, null);
                if (!(width >= 140 and width <= 480)) return error.InvalidConfigValue;
                editor.sidebar_width = @floatCast(width);
            },
            inline else => |field| @field(editor, @tagName(field)) = try readBool(state),
        }
    }
}

fn readString(state: *State, index: c_int) []const u8 {
    var len: usize = undefined;
    const ptr = lua.lua_tolstring(state, index, &len);
    return ptr[0..len];
}

fn readBool(state: *State) !bool {
    if (lua.lua_type(state, -1) != lua.LUA_TBOOLEAN) return error.InvalidConfigValue;
    return lua.lua_toboolean(state, -1) != 0;
}

fn readInteger(state: *State, min: u8, max: u8) !u8 {
    if (lua.lua_type(state, -1) != lua.LUA_TNUMBER) return error.InvalidConfigValue;
    var is_integer: c_int = undefined;
    const value = lua.lua_tointegerx(state, -1, &is_integer);
    if (is_integer == 0 or value < min or value > max) return error.InvalidConfigValue;
    return @intCast(value);
}

test "Lua overrides application settings and preserves omitted defaults" {
    const config = try evaluate(
        \\local base_size = 15
        \\return {
        \\  restore_session = false,
        \\  lsp = { enabled = false, workspace_tools = false },
        \\  editor = {
        \\    font_family = 'JetBrains Mono', editor_font_size = base_size + 1,
        \\    terminal_font_size = 12, tab_size = 4, sidebar_width = 240.5,
        \\    show_line_numbers = false, cursor_blink = false,
        \\    format_on_save = false,
        \\  },
        \\  ignored = true, [1] = false,
        \\}
    );
    try std.testing.expectEqual(false, config.restore_session);
    try std.testing.expectEqual(false, config.lsp_enabled);
    try std.testing.expectEqual(false, config.workspace_tools);
    try std.testing.expectEqualStrings("JetBrains Mono", config.editor.fontFamilySlice());
    try std.testing.expectEqual(@as(u8, 16), config.editor.editor_font_size);
    try std.testing.expectEqual(@as(u8, 12), config.editor.terminal_font_size);
    try std.testing.expectEqual(@as(u8, 4), config.editor.tab_size);
    try std.testing.expect(config.tab_size_set);
    try std.testing.expectEqual(@as(f32, 240.5), config.editor.sidebar_width);
    try std.testing.expect(!config.editor.show_line_numbers and !config.editor.cursor_blink);
    try std.testing.expect(!config.editor.format_on_save);
    try std.testing.expect(config.editor.insert_spaces and config.editor.highlight_active_line and config.editor.show_sidebar);
}

test "Lua reads LSP search paths in array order" {
    const config = try evaluate(
        \\return { lsp = { search_paths = { [2] = [[C:\tools for Sweep]], [1] = 'tools/bin', [3] = 'é/bin' } } }
    );
    try std.testing.expectEqualStrings("tools/bin;C:\\tools for Sweep;é/bin", config.lspSearchPaths());
    try std.testing.expect(config.workspace_tools);
    const defaults = try evaluate("return {}");
    try std.testing.expectEqual(@as(u8, 2), defaults.editor.tab_size);
    try std.testing.expect(!defaults.tab_size_set);
    try std.testing.expectEqualStrings("", defaults.lspSearchPaths());
    try std.testing.expectError(error.InvalidConfigValue, evaluate("return { lsp = { search_paths = { [2] = 'bin' } } }"));
    try std.testing.expectError(error.InvalidConfigValue, evaluate("return { lsp = { search_paths = { 'one;two' } } }"));
    try std.testing.expectError(error.InvalidConfigValue, evaluate("return { lsp = { search_paths = { 'one\\0two' } } }"));
}

test "Lua rejects malformed configuration and cannot access standard libraries" {
    try std.testing.expectError(error.ConfigSyntaxError, evaluate("return {"));
    try std.testing.expectError(error.ConfigMustReturnTable, evaluate("return true"));
    try std.testing.expectError(error.InvalidConfigValue, evaluate("return { lsp = false }"));
    try std.testing.expectError(error.InvalidConfigValue, evaluate("return { editor = { tab_size = '2' } }"));
    try std.testing.expectError(error.InvalidConfigValue, evaluate("return { editor = { tab_size = 0 } }"));
    try std.testing.expectError(error.ConfigRuntimeError, evaluate("return io.open('other.lua')"));
    try std.testing.expectError(error.ConfigSyntaxError, evaluate("\x1bLua"));
}

test "Lua evaluation is bounded" {
    try std.testing.expectError(error.ConfigInstructionLimit, evaluate("while true do end"));
    try std.testing.expectError(error.ConfigMemoryLimit, evaluate("local x = 'x'; while true do x = x .. x end"));
}
