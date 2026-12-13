const std = @import("std");
const editor = @import("../../editor/document.zig");

const Allocator = std.mem.Allocator;

pub const Edit = editor.TextEdit;

pub const max_frame = 8 * 1024 * 1024; // Matches the native transport.
pub const max_sessions = 24;
pub const max_doc_servers = 4;
pub const max_changes = 256;
pub const max_change_text = 256 * 1024;
pub const max_items = 64;
pub const max_examined_items = 4096;
pub const max_prefix = 512;
pub const max_extra_edits = 32;
pub const max_edit_text = 32 * 1024;
pub const max_retained_text = 512 * 1024;
pub const max_diagnostics = 256;
pub const initialize_id = 1;
pub const shutdown_id = 2;

pub const ServerKind = enum(u32) {
    typescript = 0,
    python = 1,
    java = 2,
    zig = 3,
    cpp = 4,
    rust = 5,
    go = 6,
    lua = 7,
    json = 8,
    html = 9,
    css = 10,
    svelte = 11,
    oxlint = 12,
    biome = 13,
    eslint = 14,
    stylelint = 15,
    ruff = 16,
    golangci_lint = 17,

    pub fn label(self: ServerKind) []const u8 {
        return switch (self) {
            .typescript => "TypeScript / JavaScript",
            .python => "Python",
            .java => "Java",
            .zig => "Zig",
            .cpp => "C / C++",
            .rust => "Rust",
            .go => "Go",
            .lua => "Lua",
            .json => "JSON",
            .html => "HTML",
            .css => "CSS",
            .svelte => "Svelte",
            .oxlint => "Oxlint",
            .biome => "Biome",
            .eslint => "ESLint",
            .stylelint => "Stylelint",
            .ruff => "Ruff",
            .golangci_lint => "golangci-lint",
        };
    }

    pub fn shortLabel(self: ServerKind) []const u8 {
        return switch (self) {
            .typescript => "ts-ls",
            .python => "python",
            .java => "jdtls",
            .zig => "zls",
            .cpp => "clangd",
            .rust => "rust-analyzer",
            .go => "gopls",
            .lua => "lua-ls",
            .json => "json-ls",
            .html => "html-ls",
            .css => "css-ls",
            .svelte => "svelte-ls",
            .oxlint => "oxlint",
            .biome => "biome",
            .eslint => "eslint",
            .stylelint => "stylelint",
            .ruff => "ruff",
            .golangci_lint => "golangci-lint",
        };
    }

    pub fn isLinter(self: ServerKind) bool {
        return switch (self) {
            .oxlint, .biome, .eslint, .stylelint, .ruff, .golangci_lint => true,
            else => false,
        };
    }
};

pub const kind_count = @typeInfo(ServerKind).@"enum".field_names.len;

pub const Language = struct { kind: ServerKind, id: []const u8 };

const ext_languages = std.StaticStringMap(Language).initComptime(.{
    .{ ".ts", Language{ .kind = .typescript, .id = "typescript" } },
    .{ ".mts", Language{ .kind = .typescript, .id = "typescript" } },
    .{ ".cts", Language{ .kind = .typescript, .id = "typescript" } },
    .{ ".tsx", Language{ .kind = .typescript, .id = "typescriptreact" } },
    .{ ".js", Language{ .kind = .typescript, .id = "javascript" } },
    .{ ".mjs", Language{ .kind = .typescript, .id = "javascript" } },
    .{ ".cjs", Language{ .kind = .typescript, .id = "javascript" } },
    .{ ".jsx", Language{ .kind = .typescript, .id = "javascriptreact" } },
    .{ ".py", Language{ .kind = .python, .id = "python" } },
    .{ ".pyi", Language{ .kind = .python, .id = "python" } },
    .{ ".pyw", Language{ .kind = .python, .id = "python" } },
    .{ ".java", Language{ .kind = .java, .id = "java" } },
    .{ ".zig", Language{ .kind = .zig, .id = "zig" } },
    .{ ".zon", Language{ .kind = .zig, .id = "zig" } },
    .{ ".c", Language{ .kind = .cpp, .id = "c" } },
    .{ ".h", Language{ .kind = .cpp, .id = "cpp" } },
    .{ ".cpp", Language{ .kind = .cpp, .id = "cpp" } },
    .{ ".hpp", Language{ .kind = .cpp, .id = "cpp" } },
    .{ ".cc", Language{ .kind = .cpp, .id = "cpp" } },
    .{ ".cxx", Language{ .kind = .cpp, .id = "cpp" } },
    .{ ".hh", Language{ .kind = .cpp, .id = "cpp" } },
    .{ ".ipp", Language{ .kind = .cpp, .id = "cpp" } },
    .{ ".ixx", Language{ .kind = .cpp, .id = "cpp" } },
    .{ ".cppm", Language{ .kind = .cpp, .id = "cpp" } },
    .{ ".inl", Language{ .kind = .cpp, .id = "cpp" } },
    .{ ".rs", Language{ .kind = .rust, .id = "rust" } },
    .{ ".go", Language{ .kind = .go, .id = "go" } },
    .{ ".lua", Language{ .kind = .lua, .id = "lua" } },
    .{ ".json", Language{ .kind = .json, .id = "json" } },
    .{ ".jsonc", Language{ .kind = .json, .id = "jsonc" } },
    .{ ".html", Language{ .kind = .html, .id = "html" } },
    .{ ".htm", Language{ .kind = .html, .id = "html" } },
    .{ ".css", Language{ .kind = .css, .id = "css" } },
    .{ ".scss", Language{ .kind = .css, .id = "scss" } },
    .{ ".less", Language{ .kind = .css, .id = "less" } },
    .{ ".svelte", Language{ .kind = .svelte, .id = "svelte" } },
});

pub fn language(path: []const u8) ?Language {
    const ext = std.fs.path.extension(std.fs.path.basenameWindows(path));
    if (ext.len == 0 or ext.len > 16) return null;
    var lower: [16]u8 = undefined;
    for (ext, 0..) |c, i| lower[i] = std.ascii.toLower(c);
    return ext_languages.get(lower[0..ext.len]);
}

pub fn supports(path: []const u8) bool {
    return language(path) != null;
}

pub fn wordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c >= 0x80;
}

pub const Item = struct {
    kind: u8,
    insert_format: u8 = 1,
    selection: ?editor.Selection = null,
    deprecated: bool = false,
    resolved: bool = false,
    label: []const u8,
    label_detail: []const u8 = "",
    detail: []const u8 = "",
    documentation: []const u8 = "",
    filter_text: []const u8 = "",
    raw_item: []const u8 = "",
    edits: []Edit,
    primary: usize,
};

pub const Diagnostic = struct {
    start: usize,
    end: usize,
    line: u32,
    severity: u8,
    source: []const u8 = "",
    code: []const u8 = "",
    from_linter: bool = false,
    message: []const u8,
};

pub const ParamSpan = struct {
    start: u32,
    end: u32,
};

pub const SignatureItem = struct {
    label: []const u8,
    documentation: []const u8,
    params: []ParamSpan,
    active_param: ?u32 = null,
};

pub const SignatureHelp = struct {
    signatures: []SignatureItem,
    active_signature: usize,
    active_parameter: usize,
};

pub const HoverInfo = struct {
    text: []const u8,
    range: ByteRange,
    offset: usize,
};

pub const DefinitionTarget = struct {
    path: []u8,
    line: usize,
    character: usize,
    empty_explicit: bool = false,

    pub fn deinit(self: *DefinitionTarget, gpa: Allocator) void {
        if (self.path.len > 0) gpa.free(self.path);
        self.* = .{ .path = &.{}, .line = 0, .character = 0, .empty_explicit = false };
    }
};

pub const Position = struct { line: usize, character: usize };
pub const Range = struct { start: Position, end: Position };
pub const ByteRange = struct { start: usize, end: usize };
pub const zero_position: Position = .{ .line = 0, .character = 0 };
pub const SyncKind = enum { none, full, incremental };

pub const Capabilities = struct {
    sync: SyncKind = .none,
    open_close: bool = false,
    save: bool = false,
    include_text: bool = false,
    completion: bool = false,
    completion_resolve: bool = false,
    triggers: std.ArrayList([]u8) = .empty,
    signature_help: bool = false,
    sig_triggers: std.ArrayList([]u8) = .empty,
    sig_retriggers: std.ArrayList([]u8) = .empty,
    hover: bool = false,
    definition: bool = false,
    diagnostic_provider: bool = false,

    pub fn deinit(self: *Capabilities, gpa: Allocator) void {
        for (self.triggers.items) |text| gpa.free(text);
        self.triggers.deinit(gpa);
        for (self.sig_triggers.items) |text| gpa.free(text);
        self.sig_triggers.deinit(gpa);
        for (self.sig_retriggers.items) |text| gpa.free(text);
        self.sig_retriggers.deinit(gpa);
    }

    pub fn hasTrigger(self: *const Capabilities, text: []const u8) bool {
        for (self.triggers.items) |trigger| {
            if (std.mem.eql(u8, trigger, text)) return true;
        }
        return false;
    }

    pub fn hasSigTrigger(self: *const Capabilities, text: []const u8) bool {
        for (self.sig_triggers.items) |trigger| {
            if (std.mem.eql(u8, trigger, text)) return true;
        }
        for (self.sig_retriggers.items) |trigger| {
            if (std.mem.eql(u8, trigger, text)) return true;
        }
        return false;
    }
};

pub const Status = struct {
    phase: enum { starting, ready },
    name_buf: [24]u8 = undefined,
    name_len: usize = 0,

    pub fn name(self: *const Status) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};
