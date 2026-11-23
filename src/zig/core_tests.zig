const std = @import("std");

test {
    _ = @import("editor/piece_table.zig");
    _ = @import("editor/cursor.zig");
    _ = @import("editor/history.zig");
    _ = @import("editor/syntax.zig");
    _ = @import("editor/search.zig");
    _ = @import("editor/document.zig");
}
