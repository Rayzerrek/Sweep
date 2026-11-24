const std = @import("std");
pub const c = @import("ghostty_vt");
const platform = @import("../windows/platform.zig");

fn Function(comptime name: []const u8) type {
    return @TypeOf(&@field(c, "ghostty_" ++ name));
}

pub const Api = struct {
    terminal_new: Function("terminal_new"),
    terminal_free: Function("terminal_free"),
    terminal_set: Function("terminal_set"),
    terminal_get: Function("terminal_get"),
    terminal_vt_write: Function("terminal_vt_write"),
    terminal_resize: Function("terminal_resize"),
    terminal_scroll_viewport: Function("terminal_scroll_viewport"),
    terminal_grid_ref: Function("terminal_grid_ref"),
    grid_ref_hyperlink_uri: Function("grid_ref_hyperlink_uri"),
    render_state_new: Function("render_state_new"),
    render_state_free: Function("render_state_free"),
    render_state_update: Function("render_state_update"),
    render_state_clean: Function("render_state_clean"),
    render_state_get_multi: Function("render_state_get_multi"),
    render_state_set: Function("render_state_set"),
    render_state_row_iterator_new: Function("render_state_row_iterator_new"),
    render_state_row_iterator_free: Function("render_state_row_iterator_free"),
    render_state_row_iterator_next: Function("render_state_row_iterator_next"),
    render_state_row_iterator_next_dirty: Function("render_state_row_iterator_next_dirty"),
    render_state_row_get_multi: Function("render_state_row_get_multi"),
    render_state_row_cells_new: Function("render_state_row_cells_new"),
    render_state_row_cells_free: Function("render_state_row_cells_free"),
    render_state_row_cells_next: Function("render_state_row_cells_next"),
    render_state_row_cells_select: Function("render_state_row_cells_select"),
    render_state_row_cells_get: Function("render_state_row_cells_get"),
    render_state_row_cells_get_multi: Function("render_state_row_cells_get_multi"),
    row_get_multi: Function("row_get_multi"),
    cell_get_multi: Function("cell_get_multi"),
    key_encoder_new: Function("key_encoder_new"),
    key_encoder_free: Function("key_encoder_free"),
    key_encoder_set_from_terminal: Function("key_encoder_set_from_terminal"),
    key_encoder_encode: Function("key_encoder_encode"),
    key_event_new: Function("key_event_new"),
    key_event_free: Function("key_event_free"),
    key_event_set_action: Function("key_event_set_action"),
    key_event_set_key: Function("key_event_set_key"),
    key_event_set_mods: Function("key_event_set_mods"),
    key_event_set_utf8: Function("key_event_set_utf8"),
    key_event_set_unshifted_codepoint: Function("key_event_set_unshifted_codepoint"),
    color_palette_generate: Function("color_palette_generate"),

    pub fn load() !Api {
        var loaded: Api = undefined;
        inline for (@typeInfo(Api).@"struct".field_names) |field_name| {
            const ptr = platform.c.sweep_terminal_symbol("ghostty_" ++ field_name) orelse return error.MissingTerminalSymbol;
            @field(loaded, field_name) = @ptrCast(ptr);
        }
        return loaded;
    }
};

pub fn checkResult(result: c.GhosttyResult) !void {
    return switch (result) {
        c.GHOSTTY_SUCCESS => {},
        c.GHOSTTY_OUT_OF_MEMORY => error.TerminalOutOfMemory,
        c.GHOSTTY_INVALID_VALUE => error.TerminalInvalidValue,
        c.GHOSTTY_OUT_OF_SPACE => error.TerminalOutOfSpace,
        c.GHOSTTY_NO_VALUE => error.TerminalNoValue,
        else => error.TerminalError,
    };
}
