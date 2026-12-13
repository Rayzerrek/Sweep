const std = @import("std");
const platform = @import("../../windows/platform.zig");
const pane_tree = @import("../../workspace/pane_tree.zig");
const ghostty_api = @import("../../terminal/ghostty_api.zig");
const term_sess = @import("../../terminal/terminal_session.zig");
const shell_profiles = @import("../../terminal/shell_profile.zig");
const custom_shell = @import("../../terminal/custom_shell.zig");
const shell_settings = @import("../shell_settings.zig");
const app_mod = @import("../state.zig");
const lifecycle_startup = @import("startup.zig");
const lifecycle_workspace = @import("workspace.zig");
const ui_layout = @import("../ui/layout.zig");

const App = app_mod.App;
const PaneSlot = pane_tree.PaneSlot;
const TerminalSession = term_sess.TerminalSession;
const TerminalButton = app_mod.TerminalButton;
const TerminalButtonHit = app_mod.TerminalButtonHit;
const TerminalLinkHit = app_mod.TerminalLinkHit;

pub fn ensureGhostty(app: *App) ?*const ghostty_api.Api {
    if (!app.ghostty_attempted) {
        app.ghostty_attempted = true;
        app.ghostty = ghostty_api.Api.load() catch null;
    }
    return if (app.ghostty) |*api| api else null;
}

const TerminalSplitPlan = struct {
    target_id: u32,
    axis: pane_tree.SplitAxis,
    ratio: f32,
};

fn hasHiddenTerminals(app: *const App) bool {
    for (app.terminals.items) |term| {
        if (term.pane_id == null) return true;
    }
    return false;
}

fn showNoSpaceToast(app: *const App) void {
    ui_layout.showToast(app, platform.c.SWEEP_NOTICE_INFO, "Not enough space", "Resize the window or close a pane before splitting.");
}

fn terminalSplitPlan(app: *App) ?TerminalSplitPlan {
    const wr = ui_layout.workspaceRect(app);
    const gap = app.settings.metrics().pane_gap;
    const focused = app.panes.focusedLeaf() orelse return null;

    if (focused.kind == .terminal) {
        const bounds = app.panes.unzoomedLeafBounds(wr, gap, focused.id) orelse return null;
        const ratio = pane_tree.fitSplitRatio(bounds, .horizontal, 0.5, gap) orelse return null;
        return .{ .target_id = focused.id, .axis = .horizontal, .ratio = ratio };
    }

    app.render_leaves.clearRetainingCapacity();
    app.panes.collectLeaves(app.gpa, &app.render_leaves) catch return null;

    var last_term: ?u32 = null;
    var widest_term: ?u32 = null;
    var widest_width: f32 = -1.0;
    for (app.render_leaves.items) |leaf| {
        if (leaf.kind != .terminal) continue;
        last_term = leaf.id;
        if (app.panes.unzoomedLeafBounds(wr, gap, leaf.id)) |b| {
            if (b.width > widest_width) {
                widest_width = b.width;
                widest_term = leaf.id;
            }
        }
    }

    if (last_term) |tid| {
        if (app.panes.unzoomedLeafBounds(wr, gap, tid)) |bounds| {
            if (pane_tree.fitSplitRatio(bounds, .horizontal, 0.5, gap)) |ratio| {
                return .{ .target_id = tid, .axis = .horizontal, .ratio = ratio };
            }
        }
        if (widest_term) |wtid| {
            if (wtid != tid) {
                if (app.panes.unzoomedLeafBounds(wr, gap, wtid)) |bounds| {
                    if (pane_tree.fitSplitRatio(bounds, .horizontal, 0.5, gap)) |ratio| {
                        return .{ .target_id = wtid, .axis = .horizontal, .ratio = ratio };
                    }
                }
            }
        }
        return null;
    }

    const bounds = app.panes.unzoomedLeafBounds(wr, gap, focused.id) orelse return null;
    const ratio = pane_tree.fitSplitRatio(bounds, .vertical, 0.74, gap) orelse return null;
    return .{ .target_id = focused.id, .axis = .vertical, .ratio = ratio };
}

pub fn toggleTerminal(app: *App) !void {
    // If focused pane is terminal, hide it; if another terminal is visible, focus it;
    // otherwise restore any hidden terminal sessions or open a new split.
    if (!app.sidebar_focused) {
        if (app.panes.focusedLeaf()) |focused| {
            if (focused.kind == .terminal) {
                hideTerminalPane(app, focused.id);
                return;
            }
        }
    }

    app.render_leaves.clearRetainingCapacity();
    try app.panes.collectLeaves(app.gpa, &app.render_leaves);

    for (app.render_leaves.items) |leaf| {
        if (leaf.kind == .terminal) {
            app.sidebar_focused = false;
            app.panes.focused_pane_id = leaf.id;
            if (app.panes.zoomed_pane_id) |zid| {
                if (zid != leaf.id) {
                    app.panes.zoomed_pane_id = null;
                    ui_layout.layoutWorkspace(app);
                }
            }
            syncTerminalFocus(app);
            platform.c.sweep_window_invalidate();
            return;
        }
    }

    if (hasHiddenTerminals(app)) {
        if (!try restoreHiddenTerminals(app)) showNoSpaceToast(app);
        return;
    }

    openNewTerminalSplit(app, null);
}

fn restoreHiddenTerminals(app: *App) !bool {
    var restored = false;
    for (app.terminals.items) |term| {
        if (term.pane_id != null) continue;
        const plan = terminalSplitPlan(app) orelse break;
        const pane_id = try app.panes.splitPane(app.gpa, plan.target_id, plan.axis, plan.ratio, .terminal, null, term.id);
        term.pane_id = pane_id;
        term.force_full_snapshot = true;
        term.dirty = true;
        restored = true;
        ui_layout.layoutWorkspaceImpl(app, false);
    }
    if (restored) {
        app.sidebar_focused = false;
        ui_layout.layoutWorkspace(app);
        syncTerminalFocus(app);
        platform.c.sweep_window_invalidate();
    }
    return restored;
}

pub fn customProfiles(app: *const App) []const *const custom_shell.Profile {
    return app.visible_shells[0..app.visible_shells_len];
}

fn containsCustomProfile(app: *const App, name: []const u8) bool {
    for (customProfiles(app)) |profile| {
        if (std.ascii.eqlIgnoreCase(profile.name, name)) return true;
    }
    return false;
}

pub fn ensureShellProfilesLoaded(app: *App) void {
    if (app.shell_profiles_loaded) return;
    app.shell_profiles_loaded = true;
    app.ui_shells = shell_settings.Store.load(app.gpa) catch .{ .writable = false };
    rebuildShellProfiles(app);
    if (!app.ui_shells.writable) {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_WARNING, "Saved shell profiles could not be loaded", "Check %LOCALAPPDATA%\\Sweep\\shell-profiles.json.");
    } else if (app.shell_profiles_omitted) {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_WARNING, "Some Lua shell profiles were skipped", "Check for duplicate names or more than 10 custom profiles.");
    }
}

fn rebuildShellProfiles(app: *App) void {
    app.visible_shells_len = 0;
    app.shell_profiles_omitted = false;
    for (app.ui_shells.items[0..app.ui_shells.len]) |*profile| {
        app.visible_shells[app.visible_shells_len] = profile;
        app.visible_shells_len += 1;
    }
    for (app.custom_shells.profiles) |*profile| {
        if (app.visible_shells_len == app.visible_shells.len or containsCustomProfile(app, profile.name)) {
            app.shell_profiles_omitted = true;
            continue;
        }
        app.visible_shells[app.visible_shells_len] = profile;
        app.visible_shells_len += 1;
    }
    app.shell_catalog = null;
}

pub fn onSettingsAddShell(ctx: ?*anyopaque, name: platform.c.SweepText, executable: platform.c.SweepText, args: platform.c.SweepText) callconv(.c) [*c]const u8 {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    ensureShellProfilesLoaded(app);
    const profile: custom_shell.Profile = .{
        .name = if (name.length != 0) std.mem.trim(u8, name.bytes[0..name.length], " ") else "",
        .executable = if (executable.length != 0) std.mem.trim(u8, executable.bytes[0..executable.length], " ") else "",
        .args = if (args.length != 0) args.bytes[0..args.length] else "",
    };
    profile.validate() catch |err| return switch (err) {
        error.InvalidName => "Enter a name (up to 128 UTF-8 bytes).",
        error.InvalidExecutable => "Enter the full path to an .exe file.",
        error.InvalidArguments => "Arguments are too long or contain invalid text.",
    };
    if (containsCustomProfile(app, profile.name)) return "A custom profile already has that name.";
    if (app.visible_shells_len == app.visible_shells.len) return "The 10-profile limit has been reached.";
    const path = profile.executable;
    if (!platform.c.sweep_path_exists(path.ptr, path.len) or platform.c.sweep_path_is_dir(path.ptr, path.len)) {
        return "The executable was not found.";
    }
    app.ui_shells.append(app.gpa, profile) catch return "Could not save shell-profiles.json.";
    rebuildShellProfiles(app);
    return null;
}

pub fn shellCatalog(app: *App) *shell_profiles.Catalog {
    ensureShellProfilesLoaded(app);
    if (app.shell_catalog == null) app.shell_catalog = shell_profiles.Catalog.load(customProfiles(app));
    return &app.shell_catalog.?;
}

pub fn shellEnabled(app: *const App, profile: shell_profiles.Profile) bool {
    return switch (profile) {
        .builtin => |builtin| builtin == .auto or app.ui_shells.hidden_builtins & builtin.bit() == 0,
        .custom => |custom| !app.ui_shells.isHiddenCustom(custom.name),
    };
}

const ShellOptions = struct {
    items: [shell_profiles.builtins.len - 1 + custom_shell.max_count]shell_profiles.Profile = undefined,
    len: usize = 0,

    fn append(self: *ShellOptions, profile: shell_profiles.Profile) void {
        self.items[self.len] = profile;
        self.len += 1;
    }
};

fn shellOptions(app: *App) ShellOptions {
    const catalog = shellCatalog(app);
    var result: ShellOptions = .{};
    for (shell_profiles.builtins) |builtin| {
        if (builtin != .auto and catalog.has(builtin)) result.append(.{ .builtin = builtin });
    }
    for (customProfiles(app)) |profile| result.append(.{ .custom = profile });
    return result;
}

pub fn onSettingsShells(ctx: ?*anyopaque, out: [*c]platform.c.SweepShellOption, preferred: [*c]u32) callconv(.c) usize {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    const options = shellOptions(app);
    comptime std.debug.assert(options.items.len == platform.c.SWEEP_SETTINGS_SHELL_COUNT);
    const selected = shellCatalog(app).preferred;
    preferred[0] = 0;
    for (options.items[0..options.len], 0..) |profile, i| {
        const enabled = shellEnabled(app, profile);
        out[i] = .{ .label = platform.text(profile.label()), .enabled = enabled };
        if (enabled and std.meta.eql(profile, selected)) preferred[0] = @intCast(i + 1);
    }
    return options.len;
}

pub fn onSettingsSetDefaultShell(ctx: ?*anyopaque, choice: u32) callconv(.c) [*c]const u8 {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    const options = shellOptions(app);
    if (choice > options.len) return "That shell is no longer available.";
    const profile: shell_profiles.Profile = if (choice == 0) .{ .builtin = .auto } else options.items[choice - 1];
    if (!shellEnabled(app, profile)) return "Show this shell in the menu before making it the default.";
    if (!shellCatalog(app).setDefault(profile)) return "Could not save the default shell.";
    return null;
}

pub fn onSettingsToggleShell(ctx: ?*anyopaque, choice: u32) callconv(.c) [*c]const u8 {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    const options = shellOptions(app);
    if (choice == 0 or choice > options.len) return "That shell is no longer available.";
    const profile = options.items[choice - 1];
    const hide = shellEnabled(app, profile);
    if (hide) {
        if (std.meta.eql(profile, shellCatalog(app).preferred)) return "Choose another default shell before hiding this one.";
        var enabled: usize = 0;
        for (options.items[0..options.len]) |option| enabled += @intFromBool(shellEnabled(app, option));
        if (enabled <= 1) return "Keep at least one shell in the menu.";
    }
    const saved = switch (profile) {
        .builtin => |builtin| app.ui_shells.setHiddenBuiltin(app.gpa, builtin.bit(), hide),
        .custom => |custom| app.ui_shells.setHiddenCustom(app.gpa, custom.name, hide),
    };
    saved catch return "Could not save shell-profiles.json.";
    return null;
}

pub fn openNewTerminalSplit(app: *App, requested: ?shell_profiles.Profile) void {
    const profile = requested orelse defaultShell(app) orelse {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Terminal unavailable", "No installed shell profile was found.");
        return;
    };
    spawnTerminal(app, profile) catch |err| {
        if (err == error.NoSpaceToSplit) {
            showNoSpaceToast(app);
        } else {
            ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Could not open terminal", profile.label());
        }
    };
}

pub fn defaultShell(app: *App) ?shell_profiles.Profile {
    const options = shellOptions(app);
    const preferred = shellCatalog(app).preferred;
    var first: ?shell_profiles.Profile = null;
    for (options.items[0..options.len]) |profile| {
        if (!shellEnabled(app, profile)) continue;
        if (std.meta.eql(profile, preferred)) return profile;
        if (first == null) first = profile;
    }
    return first;
}

fn spawnTerminal(app: *App, profile: shell_profiles.Profile) !void {
    const plan = terminalSplitPlan(app) orelse return error.NoSpaceToSplit;
    const api_ptr = ensureGhostty(app) orelse {
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Terminal unavailable", "ghostty-vt.dll could not be loaded");
        return;
    };

    const tid = app.next_term_id;
    app.next_term_id += 1;
    const tok = app.next_pty_token;
    app.next_pty_token += 1;

    try app.terminals.ensureUnusedCapacity(app.gpa, 1);
    const sess = try app.gpa.create(TerminalSession);
    errdefer app.gpa.destroy(sess);
    const old_focus = app.panes.focused_pane_id;
    const old_zoom = app.panes.zoomed_pane_id;
    const pane_id = try app.panes.splitPane(app.gpa, plan.target_id, plan.axis, plan.ratio, .terminal, null, tid);
    errdefer {
        _ = app.panes.closePane(app.gpa, pane_id);
        app.panes.focused_pane_id = old_focus;
        app.panes.zoomed_pane_id = old_zoom;
        ui_layout.layoutWorkspaceImpl(app, false);
    }
    app.sidebar_focused = false;
    ui_layout.layoutWorkspaceImpl(app, false);
    const pane = app.panes.focusedLeaf() orelse unreachable;
    sess.* = try TerminalSession.init(tid, pane_id, tok, api_ptr, ui_layout.terminalGrid(app, pane.bounds), profile, app.tree.root_path, ui_layout.currentAppearance(app).terminal);
    ui_layout.resizeTerminalPanes(app);
    app.terminals.appendAssumeCapacity(sess);
    syncTerminalFocus(app);
    platform.c.sweep_window_invalidate();
}

pub fn restartTerminalPane(app: *App, pid: u32) void {
    const leaf = app.panes.findLeaf(pid) orelse return;
    if (leaf.kind != .terminal) return;
    const old_tid = leaf.terminal_id orelse return;
    var old_idx: ?usize = null;
    for (app.terminals.items, 0..) |t, i| {
        if (t.id == old_tid) {
            old_idx = i;
            break;
        }
    }
    const idx = old_idx orelse return;
    const old_term = app.terminals.items[idx];
    const api_ptr = ensureGhostty(app) orelse return;
    const new_tid = app.next_term_id;
    app.next_term_id += 1;
    const new_tok = app.next_pty_token;
    app.next_pty_token += 1;
    const sess = app.gpa.create(TerminalSession) catch return;
    sess.* = TerminalSession.init(new_tid, pid, new_tok, api_ptr, ui_layout.terminalGrid(app, leaf.bounds), old_term.profile, app.tree.root_path, ui_layout.currentAppearance(app).terminal) catch {
        app.gpa.destroy(sess);
        ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Could not restart terminal", old_term.profile.label());
        return;
    };
    clearTerminalPointerForPane(app, pid);
    app.terminals.items[idx] = sess;
    leaf.terminal_id = new_tid;
    old_term.deinit(app.gpa);
    app.gpa.destroy(old_term);
    syncTerminalFocus(app);
    platform.c.sweep_window_invalidate();
}

pub fn focusedTerminal(app: *const App) ?*TerminalSession {
    if (app.sidebar_focused) return null;
    const leaf = app.panes.focusedLeaf() orelse return null;
    if (leaf.kind != .terminal) return null;
    return app.findTerminal(leaf.terminal_id orelse return null);
}

pub fn copyFocusedTerminalSelection(app: *App) bool {
    const term = focusedTerminal(app) orelse return false;
    const txt = (term.copySelection(app.gpa) catch return false) orelse return false;
    defer app.gpa.free(txt);
    platform.writeClipboard(txt);
    return true;
}

pub fn selectAllFocusedTerminal(app: *App) void {
    const term = focusedTerminal(app) orelse return;
    term.selectAll();
    platform.c.sweep_window_invalidate();
}

pub fn clearFocusedTerminal(app: *App) void {
    const term = focusedTerminal(app) orelse return;
    term.clearTerminal();
    platform.c.sweep_window_invalidate();
}

pub fn syncTerminalFocus(app: *App) void {
    for (app.terminals.items) |term| {
        const is_focused = !app.sidebar_focused and term.pane_id != null and term.pane_id.? == app.panes.focused_pane_id;
        term.notifyFocus(is_focused);
    }
}

pub const TerminalCellPos = struct {
    col: u16,
    row: u16,
    local_x: f32,
    local_y: f32,
};

pub fn terminalCellAt(app: *const App, pane: *const PaneSlot, term: *const TerminalSession, x: f32, y: f32, clamp_to_grid: bool) ?TerminalCellPos {
    if (term.grid.cols == 0 or term.grid.rows == 0) return null;
    const scale = app.dpi / 96.0;
    const raw_local_x = x - pane.bounds.x;
    const raw_local_y = y - pane.bounds.y;
    const raw_col = @floor((raw_local_x - app_mod.terminal_pad_x) / @max(app.term_cell_w, 1.0));
    const raw_row = @floor((raw_local_y - app_mod.terminal_pad_y) / @max(app.term_cell_h, 1.0));
    if (!clamp_to_grid) {
        if (raw_col < 0 or raw_row < 0 or raw_col >= @as(f32, @floatFromInt(term.grid.cols)) or raw_row >= @as(f32, @floatFromInt(term.grid.rows))) {
            return null;
        }
    }
    const max_col: f32 = @floatFromInt(term.grid.cols - 1);
    const max_row: f32 = @floatFromInt(term.grid.rows - 1);
    return .{
        .col = @intFromFloat(std.math.clamp(raw_col, 0.0, max_col)),
        .row = @intFromFloat(std.math.clamp(raw_row, 0.0, max_row)),
        .local_x = raw_local_x * scale,
        .local_y = raw_local_y * scale,
    };
}

fn destroyTerminalById(app: *App, tid: u32) void {
    for (app.terminals.items, 0..) |t, idx| {
        if (t.id == tid) {
            _ = app.terminals.orderedRemove(idx);
            t.deinit(app.gpa);
            app.gpa.destroy(t);
            return;
        }
    }
}

fn clearTerminalPointerForPane(app: *App, pid: u32) void {
    if (app.terminal_hover) |h| {
        if (h.pane_id == pid) app.terminal_hover = null;
    }
    if (app.terminal_press) |p| {
        if (p.pane_id == pid) app.terminal_press = null;
    }
    if (app.terminal_hovered_pane == pid) app.terminal_hovered_pane = null;
    if (app.selecting_terminal_pane == pid) app.selecting_terminal_pane = null;
    if (app.terminal_mouse_captured_pane == pid) app.terminal_mouse_captured_pane = null;
    if (app.terminal_link_hover) |lh| {
        if (lh.pane_id == pid) app.terminal_link_hover = null;
    }
    if (app.terminal_link_press) |lp| {
        if (lp.pane_id == pid) app.terminal_link_press = null;
    }
}

fn detachOrReplaceTerminalLeaf(app: *App, pid: u32) void {
    if (!app.panes.closePane(app.gpa, pid)) {
        if (app.panes.findLeaf(pid)) |leaf| {
            const doc_id: ?u32 = if (lifecycle_startup.firstUsableDoc(app)) |d|
                d.id
            else if (lifecycle_workspace.newScratchDoc(app)) |d|
                d.id
            else |_|
                null;
            leaf.kind = .editor;
            leaf.active_doc_id = doc_id;
            leaf.terminal_id = null;
        }
    }
    lifecycle_startup.scheduleSession(app);
}

pub fn hideTerminalPane(app: *App, pid: u32) void {
    const leaf = app.panes.findLeaf(pid) orelse return;
    if (leaf.kind != .terminal) return;
    const tid = leaf.terminal_id;
    if (tid) |id| {
        if (app.findTerminal(id)) |term| term.pane_id = null;
    }
    clearTerminalPointerForPane(app, pid);
    detachOrReplaceTerminalLeaf(app, pid);
    ui_layout.layoutWorkspace(app);
    platform.c.sweep_window_invalidate();
}

pub fn killTerminalPane(app: *App, pid: u32) void {
    const leaf = app.panes.findLeaf(pid) orelse return;
    if (leaf.kind != .terminal) return;
    const tid = leaf.terminal_id;
    clearTerminalPointerForPane(app, pid);
    detachOrReplaceTerminalLeaf(app, pid);
    if (tid) |id| destroyTerminalById(app, id);
    ui_layout.layoutWorkspace(app);
    platform.c.sweep_window_invalidate();
}

pub fn killFocusedTerminal(app: *App) void {
    if (app.panes.focusedLeaf()) |leaf| {
        if (leaf.kind == .terminal) {
            killTerminalPane(app, leaf.id);
            return;
        }
    }
    app.render_leaves.clearRetainingCapacity();
    app.panes.collectLeaves(app.gpa, &app.render_leaves) catch {};
    for (app.render_leaves.items) |leaf| {
        if (leaf.kind == .terminal) {
            killTerminalPane(app, leaf.id);
            return;
        }
    }
    if (app.terminals.items.len > 0) {
        destroyTerminalById(app, app.terminals.items[app.terminals.items.len - 1].id);
        platform.c.sweep_window_invalidate();
    }
}

pub fn closeFocusedPane(app: *App) void {
    closePane(app, app.panes.focused_pane_id);
}

fn closePane(app: *App, pid: u32) void {
    const leaf = app.panes.findLeaf(pid) orelse return;
    if (leaf.kind == .terminal) {
        hideTerminalPane(app, pid);
        return;
    }
    if (app.panes.closePane(app.gpa, pid)) {
        lifecycle_startup.scheduleSession(app);
        ui_layout.layoutWorkspace(app);
        platform.c.sweep_window_invalidate();
    }
}

pub fn hitTerminalButton(app: *const App, x: f32, y: f32) ?TerminalButtonHit {
    if (app.terminals.items.len == 0) return null;
    const id = app.panes.hitTestPane(x, y) orelse return null;
    return terminalButtonAt(app.panes.findLeaf(id) orelse return null, x, y);
}

pub fn terminalButtonAt(pane: *const PaneSlot, x: f32, y: f32) ?TerminalButtonHit {
    if (pane.kind != .terminal) return null;
    const pill = TerminalButton.pillBounds(pane.bounds) orelse return null;
    if (!pill.contains(x, y)) return null;
    inline for (.{ TerminalButton.profiles, TerminalButton.kill, TerminalButton.close }) |button| {
        if (button.bounds(pane.bounds)) |r| {
            if (r.contains(x, y)) return .{ .pane_id = pane.id, .button = button };
        }
    }
    return null;
}

pub fn setTerminalHover(app: *App, hit: ?TerminalButtonHit) void {
    if (std.meta.eql(app.terminal_hover, hit)) return;
    app.terminal_hover = hit;
    platform.c.sweep_window_invalidate();
}

pub fn setTerminalPaneHover(app: *App, pane_id: ?u32) void {
    if (app.terminal_hovered_pane == pane_id) return;
    app.terminal_hovered_pane = pane_id;
    platform.c.sweep_window_invalidate();
}

pub fn clearTerminalLinkHover(app: *App) void {
    if (app.terminal_link_hover == null) return;
    app.terminal_link_hover = null;
    platform.c.sweep_window_invalidate();
}

fn terminalLinkAt(app: *App, pane: *const PaneSlot, x: f32, y: f32) ?TerminalLinkHit {
    if (pane.kind != .terminal or !pane.bounds.contains(x, y)) return null;
    const term = app.findTerminal(pane.terminal_id orelse return null) orelse return null;
    if (term.starting or term.dirty) return null;
    const col = @floor((x - pane.bounds.x - app_mod.terminal_pad_x) / app.term_cell_w);
    const row = @floor((y - pane.bounds.y - app_mod.terminal_pad_y) / app.term_cell_h);
    if (col < 0 or col >= @as(f32, @floatFromInt(term.snapshot_cols)) or
        row < 0 or row >= @as(f32, @floatFromInt(term.snapshot_rows))) return null;
    const index = @as(usize, @intFromFloat(row)) * term.snapshot_cols + @as(usize, @intFromFloat(col));
    if (app.terminal_link_hover) |hit| {
        if (hit.pane_id == pane.id and hit.terminal_id == term.id and hit.viewport_revision == term.viewport_revision and
            index >= hit.link.cells.start and index < hit.link.cells.end) return hit;
    }
    const link = term.linkAt(index, &app.terminal_link_uri) orelse return null;
    return .{ .pane_id = pane.id, .terminal_id = term.id, .viewport_revision = term.viewport_revision, .link = link };
}

pub fn updateTerminalLinkHover(app: *App, pane: ?*const PaneSlot, x: f32, y: f32) ?TerminalLinkHit {
    const hit = if (pane) |leaf| terminalLinkAt(app, leaf, x, y) else null;
    if (!std.meta.eql(hit, app.terminal_link_hover)) {
        app.terminal_link_hover = hit;
        platform.c.sweep_window_invalidate();
    }
    return hit;
}

pub fn onPtyOutput(ctx: ?*anyopaque, token: u32, bytes: [*c]const u8, len: usize) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    if (bytes == null or len == 0) return;
    for (app.terminals.items) |term| {
        if (term.token == token) {
            term.feedOutput(bytes[0..len]);
            platform.c.sweep_window_invalidate();
            return;
        }
    }
}

pub fn onPtyStarted(ctx: ?*anyopaque, token: u32, error_code: u32) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    for (app.terminals.items) |term| {
        if (term.token != token) continue;
        if (error_code == 0) {
            term.starting = false;
            platform.c.sweep_window_invalidate();
        } else {
            const label = term.profile.label();
            var buf: [192]u8 = undefined;
            const detail = std.fmt.bufPrint(&buf, "{s} (Windows error 0x{X})", .{ label, error_code }) catch label;
            if (term.pane_id) |pid| {
                killTerminalPane(app, pid);
            } else {
                destroyTerminalById(app, term.id);
            }
            ui_layout.showToast(app, platform.c.SWEEP_NOTICE_ERROR, "Could not open terminal", detail);
        }
        return;
    }
}

pub fn onPtyExited(ctx: ?*anyopaque, token: u32, exit_code: u32) callconv(.c) void {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    for (app.terminals.items) |term| {
        if (term.token == token) {
            term.exited = true;
            term.exit_code = exit_code;
            platform.c.sweep_window_invalidate();
            return;
        }
    }
}
