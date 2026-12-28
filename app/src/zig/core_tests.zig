const std = @import("std");

test {
    _ = @import("editor/piece_table.zig");
    _ = @import("editor/visual_col.zig");
    _ = @import("editor/wrap.zig");
    _ = @import("editor/cursor.zig");
    _ = @import("editor/history.zig");
    _ = @import("editor/syntax.zig");
    _ = @import("editor/auto_edit.zig");
    _ = @import("editor/emmet.zig");
    _ = @import("editor/search.zig");
    _ = @import("editor/document.zig");
    _ = @import("app/snippet.zig");
    _ = @import("app/css_frameworks.zig");
    _ = @import("app/lsp.zig");
    _ = @import("app/lsp/diagnostics.zig");
    _ = @import("app/navigation_history.zig");
    _ = @import("app/formatter.zig");
    _ = @import("app/motion.zig");
    _ = @import("app/editor_view.zig");
    _ = @import("app/intellisense_ui.zig");
    _ = @import("app/tab_bar.zig");
    _ = @import("app/tooltip.zig");
    _ = @import("app/session.zig");
    _ = @import("workspace/fuzzy.zig");
    _ = @import("workspace/theme.zig");
    _ = @import("workspace/settings.zig");
    _ = @import("workspace/commands.zig");
    _ = @import("workspace/file_tree.zig");
    _ = @import("workspace/project_search.zig");
    _ = @import("workspace/pane_tree.zig");
    _ = @import("terminal/web_link.zig");
    _ = @import("terminal/wheel_rows.zig");
}
