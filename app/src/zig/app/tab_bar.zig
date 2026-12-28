const std = @import("std");
const platform = @import("../windows/platform.zig");
const theme = @import("../workspace/theme.zig");
const motion = @import("motion.zig");
const Document = @import("../editor/document.zig").Document;
const pane_tree = @import("../workspace/pane_tree.zig");

pub const fillet_radius: f32 = 6.0;
const min_tab_w: f32 = 84;
const max_tab_w: f32 = 196;
const new_tab_gap: f32 = 4;
const new_tab_w: f32 = 28;
const close_w: f32 = 26;
const path_dwell_ms = 400;
const path_tooltip_dwell_ms = 650;
const path_fade_ms: f32 = 125.0;

pub const Hit = union(enum) {
    none,
    tab: usize,
    close: usize,
    new_tab,
};

const PathTarget = struct { index: usize, doc_id: u32 };

pub const PaneSeam = struct {
    has_left_fillet: bool,
    has_right_fillet: bool,
    border_col: u32,
    border_alpha: u8,
};

pub const TabBarState = struct {
    first: usize = 0,
    count: usize = 0,
    total: usize = 0,
    active: ?usize = null,
    ensured_active: ?u32 = null,
    start_x: f32 = 6,
    right_limit: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,
    hovered: Hit = .none,
    pressed: Hit = .none,
    pressed_doc: ?u32 = null,
    drag_id: ?u32 = null,
    drag_start: f32 = 0,
    drag_grab: f32 = 0,
    drag_x: ?f32 = null,
    slot_offsets: [32]motion.Spring1D = @splat(.{}),
    path_target: ?PathTarget = null,
    path_visible: ?PathTarget = null,
    path_deadline: ?i64 = null,
    path_progress: f32 = 0,
    path_tooltip_ready: bool = false,
    path_overflows: ?bool = null,
    path_overflow_width: f32 = 0,

    pub fn layout(self: *TabBarState, docs: []const *Document, active_id: ?u32, start_x: f32, client_w: f32, height: f32, right_reserved: f32) void {
        self.total = docs.len;
        self.start_x = start_x;
        self.right_limit = client_w - right_reserved;
        self.height = height;
        if (active_id) |id| {
            if (self.active == null or self.active.? >= docs.len or docs[self.active.?].id != id) {
                self.active = null;
                for (docs, 0..) |doc, i| {
                    if (doc.id == id) {
                        self.active = i;
                        break;
                    }
                }
            }
        } else {
            self.active = null;
        }

        const available = @max(0, client_w - right_reserved - start_x - new_tab_gap - new_tab_w - 8);
        self.count = @min(docs.len, @max(1, @as(usize, @intFromFloat(@floor(available / min_tab_w)))));
        self.width = if (self.count == 0) 0 else @min(max_tab_w, @floor(available / @as(f32, @floatFromInt(self.count))));
        self.first = if (docs.len > self.count) @min(self.first, docs.len - self.count) else 0;
        if (active_id != self.ensured_active) {
            self.ensured_active = active_id;
            if (self.active) |idx| {
                if (idx < self.first) self.first = idx;
                if (idx >= self.first + self.count) self.first = idx + 1 - self.count;
            }
        }
    }

    pub fn scrollBy(self: *TabBarState, delta: isize) bool {
        if (self.total <= self.count) return false;
        const max_first: isize = @intCast(self.total - self.count);
        const next_signed = std.math.clamp(@as(isize, @intCast(self.first)) + delta, 0, max_first);
        const next: usize = @intCast(next_signed);
        if (next == self.first) return false;
        self.first = next;
        return true;
    }

    fn tabsEnd(self: *const TabBarState) f32 {
        return self.start_x + @as(f32, @floatFromInt(self.count)) * self.width;
    }

    fn tabX(self: *const TabBarState, idx: usize) f32 {
        return self.start_x + @as(f32, @floatFromInt(idx - self.first)) * self.width;
    }

    pub fn newTabX(self: *const TabBarState) f32 {
        return self.tabsEnd() + new_tab_gap;
    }

    pub fn newTabRect(self: *const TabBarState) pane_tree.Rect {
        return .{
            .x = self.newTabX(),
            .y = self.height * 0.5 - 13.0,
            .width = new_tab_w,
            .height = 26.0,
        };
    }

    fn newTabFits(self: *const TabBarState) bool {
        return self.height > 0 and self.newTabX() + new_tab_w <= self.right_limit;
    }

    fn showCloseButton(self: *const TabBarState) bool {
        return self.width >= close_w + 12;
    }

    pub fn captionStart(self: *const TabBarState) f32 {
        return self.newTabX() + new_tab_w + 4;
    }

    pub fn activeSpan(self: *const TabBarState) ?struct { left: f32, right: f32 } {
        if (self.width < 4) return null;
        const idx = self.active orelse return null;
        const left = if (self.drag_x) |dx|
            dx
        else if (idx >= self.first and idx < self.first + self.count) blk: {
            const slot = idx - self.first;
            const offset = if (slot < self.slot_offsets.len) self.slot_offsets[slot].pos else 0;
            break :blk self.tabX(idx) + offset;
        } else return null;
        return .{ .left = left, .right = left + self.width };
    }

    pub fn hitTest(self: *const TabBarState, x: f32, y: f32) Hit {
        if (self.height <= 0 or y < 0 or y >= self.height) return .none;
        if (self.newTabFits() and self.newTabRect().contains(x, y)) return .new_tab;
        if (self.count == 0 or self.width <= 0 or y < 6) return .none;
        if (x < self.start_x or x >= self.tabsEnd()) return .none;
        const slot: usize = @intFromFloat(@floor((x - self.start_x) / self.width));
        if (slot >= self.count) return .none;
        const idx = self.first + slot;
        const tx = self.tabX(idx);
        if (self.showCloseButton() and x >= tx + self.width - close_w) return .{ .close = idx };
        return .{ .tab = idx };
    }

    pub fn setHover(self: *TabBarState, hit: Hit) bool {
        if (std.meta.eql(self.hovered, hit)) return false;
        self.hovered = hit;
        return true;
    }

    pub fn updatePathHover(self: *TabBarState, docs: []const *Document, hit: Hit, now: i64) bool {
        const next: ?PathTarget = if (hit == .tab and hit.tab < docs.len and docs[hit.tab].path != null)
            .{ .index = hit.tab, .doc_id = docs[hit.tab].id }
        else
            null;
        if (std.meta.eql(next, self.path_target)) return false;
        self.path_target = next;
        self.path_tooltip_ready = false;
        self.path_overflows = null;
        const delay: i64 = if (std.meta.eql(next, self.path_visible)) path_tooltip_dwell_ms else path_dwell_ms;
        self.path_deadline = if (next != null) now + delay else null;
        return true;
    }

    pub fn showPathIfDue(self: *TabBarState, now: i64) bool {
        if (now < (self.path_deadline orelse return false)) return false;
        self.path_deadline = null;
        const target = self.path_target orelse return false;
        if (std.meta.eql(self.path_target, self.path_visible)) {
            self.path_tooltip_ready = true;
        } else {
            self.path_visible = target;
            self.path_progress = 0;
            self.path_deadline = now + path_tooltip_dwell_ms;
        }
        return true;
    }

    pub fn dismissPath(self: *TabBarState) bool {
        const visible = self.path_visible != null;
        self.path_target = null;
        self.path_visible = null;
        self.path_deadline = null;
        self.path_progress = 0;
        self.path_tooltip_ready = false;
        self.path_overflows = null;
        return visible;
    }

    pub fn tickPath(self: *TabBarState, dt_ms: f32, anim_enabled: bool) bool {
        if (self.path_visible == null) return false;
        if (std.meta.eql(self.path_target, self.path_visible)) {
            self.path_progress = if (anim_enabled) @min(1.0, self.path_progress + dt_ms / path_fade_ms) else 1.0;
            return self.path_progress < 1.0;
        }
        self.path_progress = if (anim_enabled) @max(0.0, self.path_progress - dt_ms / path_fade_ms) else 0.0;
        if (self.path_progress == 0) self.path_visible = null;
        return self.path_visible != null;
    }

    fn pathLabel(self: *const TabBarState, doc: *const Document, idx: usize) ?[]const u8 {
        const target = self.path_visible orelse return null;
        return if (target.index == idx and target.doc_id == doc.id) doc.path else null;
    }

    fn labelWidth(self: *const TabBarState) f32 {
        return @max(self.width - 3 - close_w - 13, 1);
    }

    pub fn closeButtonRect(self: *const TabBarState, idx: usize) ?pane_tree.Rect {
        if (self.width < 4 or idx < self.first or idx >= self.first + self.count) return null;
        const tab_y: f32 = 6;
        const tab_h = @max(self.height - 6, 18);
        const cy = tab_y + tab_h * 0.5;
        const cx = self.tabX(idx) + self.width - 13;
        return .{ .x = cx - 9, .y = cy - 9, .width = 18, .height = 18 };
    }

    pub fn pathTooltip(self: *TabBarState, docs: []const *Document) ?struct { x: f32, path: []const u8 } {
        if (!self.path_tooltip_ready) return null;
        const target = self.path_visible orelse return null;
        const i = target.index;
        if (i < self.first or i >= self.first + self.count or i >= docs.len) return null;
        const path = self.pathLabel(docs[i], i) orelse return null;
        if (self.path_overflows == null or self.path_overflow_width != self.width) {
            self.path_overflow_width = self.width;
            self.path_overflows = platform.measureTextUi(path, 4) > self.labelWidth();
        }
        if (!self.path_overflows.?) return null;
        return .{ .x = self.tabX(i), .path = path };
    }

    pub fn beginDrag(self: *TabBarState, doc_id: u32, idx: usize, x: f32) void {
        self.drag_id = doc_id;
        self.drag_start = x;
        self.drag_grab = x - self.tabX(idx);
    }

    pub fn dragMove(self: *TabBarState, docs: []*Document, x: f32, anim_enabled: bool) bool {
        const result = self.dragMoveStep(docs, x, anim_enabled);
        if (result.animate) platform.c.sweep_window_request_animation_frame();
        return result.changed;
    }

    fn dragMoveStep(self: *TabBarState, docs: []*Document, x: f32, anim_enabled: bool) struct { changed: bool, animate: bool } {
        if (self.count == 0 or self.width <= 0 or docs.len == 0) return .{ .changed = false, .animate = false };
        const id = self.drag_id orelse return .{ .changed = false, .animate = false };
        const idx = self.active orelse return .{ .changed = false, .animate = false };
        if (idx >= docs.len or docs[idx].id != id) return .{ .changed = false, .animate = false };
        if (self.drag_x == null and @abs(x - self.drag_start) < 6) return .{ .changed = false, .animate = false };
        const left = std.math.clamp(x - self.drag_grab, self.start_x, self.tabsEnd() - self.width);
        const max_idx = @min(self.first + self.count - 1, docs.len - 1);
        const next = @min(self.first + @as(usize, @intFromFloat(@round((left - self.start_x) / self.width))), max_idx);
        const changed = self.drag_x != left or next != idx;
        var animate = false;
        self.drag_x = left;
        if (idx != next) {
            const doc = docs[idx];
            if (idx < next) {
                std.mem.copyForwards(*Document, docs[idx..next], docs[idx + 1 .. next + 1]);
                if (anim_enabled) {
                    for (idx..next) |k| {
                        const slot = k - self.first;
                        if (slot < self.slot_offsets.len) self.slot_offsets[slot].pos += self.width;
                    }
                    animate = true;
                }
            } else {
                std.mem.copyBackwards(*Document, docs[next + 1 .. idx + 1], docs[next..idx]);
                if (anim_enabled) {
                    for (next + 1..idx + 1) |k| {
                        const slot = k - self.first;
                        if (slot < self.slot_offsets.len) self.slot_offsets[slot].pos -= self.width;
                    }
                    animate = true;
                }
            }
            docs[next] = doc;
            self.active = next;
        }
        return .{ .changed = changed, .animate = animate };
    }

    pub fn clearPress(self: *TabBarState) bool {
        const changed = self.pressed != .none or self.drag_x != null;
        if (self.drag_x) |dx| {
            if (self.active) |idx| {
                const slot = idx -| self.first;
                if (idx >= self.first and slot < self.slot_offsets.len and platform.c.sweep_animations_enabled()) {
                    self.slot_offsets[slot].pos = dx - self.tabX(idx);
                    self.slot_offsets[slot].vel = 0;
                    platform.c.sweep_window_request_animation_frame();
                }
            }
        }
        self.pressed = .none;
        self.pressed_doc = null;
        self.drag_id = null;
        self.drag_x = null;
        return changed;
    }

    pub fn tick(self: *TabBarState, dt_s: f32, anim_enabled: bool) bool {
        var any = false;
        for (&self.slot_offsets) |*spring| {
            if (!anim_enabled) {
                spring.snap(0);
            } else if (spring.step(0.0, 0.14, dt_s, 0.25)) {
                any = true;
            }
        }
        return any;
    }

    pub fn render(
        self: *const TabBarState,
        docs: []const *Document,
        cp: theme.ChromePalette,
        backdrop_mode: u32,
        window_active: bool,
        pane_alpha: u8,
        pane_seam: ?PaneSeam,
    ) void {
        if (self.height <= 0) return;
        const has_backdrop = backdrop_mode != platform.c.SWEEP_BACKDROP_OFF;
        const is_acrylic = backdrop_mode == platform.c.SWEEP_BACKDROP_ACRYLIC;
        const cy = self.height * 0.5;
        if (self.count > 0 and self.width >= 4) {
            const visible_end = @min(self.first + self.count, docs.len);
            for (self.first..visible_end) |idx| {
                if (self.drag_x != null and self.active == idx) continue;
                const slot = idx - self.first;
                const offset = if (slot < self.slot_offsets.len) self.slot_offsets[slot].pos else 0;
                const tx = self.tabX(idx) + offset;
                // Draw subtle separator hairline between adjacent inactive, non-hovered tabs.
                if (idx > self.first) {
                    const cur_active = self.active == idx;
                    const prev_active = self.active == idx - 1;
                    const cur_hover = switch (self.hovered) {
                        .tab, .close => |i| i == idx,
                        else => false,
                    };
                    const prev_hover = switch (self.hovered) {
                        .tab, .close => |i| i == idx - 1,
                        else => false,
                    };
                    if (!cur_active and !prev_active and !cur_hover and !prev_hover) {
                        const sep_col: u32 = if (has_backdrop) (if (cp.is_dark) 0xFFFFFF else 0x000000) else cp.border;
                        const sep_alpha: u8 = if (has_backdrop) 28 else 95;
                        platform.drawLine(tx, cy - 6.0, tx, cy + 6.0, 1.0, false, sep_col, sep_alpha);
                    }
                }
                self.drawTab(docs[idx], idx, tx, cp, backdrop_mode, window_active, pane_alpha, pane_seam);
            }
            if (self.drag_x) |x| {
                if (self.active) |idx| {
                    if (idx < docs.len) self.drawTab(docs[idx], idx, x, cp, backdrop_mode, window_active, pane_alpha, pane_seam);
                }
            }
        }

        if (!self.newTabFits()) return;

        // New-tab button sits immediately to the right of the last visible tab.
        const nr = self.newTabRect();
        const add_hover = self.hovered == .new_tab;
        const add_press = self.pressed == .new_tab;
        if (add_hover or add_press) {
            if (has_backdrop) {
                const veil: u32 = if (cp.is_dark) 0xFFFFFF else 0x000000;
                const veil_a: u8 = if (add_press)
                    (if (cp.is_dark) 34 else 24)
                else if (is_acrylic)
                    (if (cp.is_dark) 22 else 16)
                else
                    (if (cp.is_dark) 18 else 14);
                platform.drawRoundedRect(nr.x, nr.y, nr.width, nr.height, 5, 0, veil, veil_a);
            } else {
                const fill = if (add_press) cp.active_tab_bg else cp.inactive_tab_hover_bg;
                platform.drawRoundedRect(nr.x, nr.y, nr.width, nr.height, 5, 0, fill, 255);
            }
        }
        const add_col = if (add_hover or add_press) cp.text_primary else cp.text_muted;
        const add_alpha: u8 = if (window_active) 235 else 145;
        const acx = nr.x + nr.width * 0.5;
        const arm: f32 = if (add_press) 4.0 else 4.5;
        platform.drawLine(acx - arm, cy, acx + arm, cy, 1.2, true, add_col, add_alpha);
        platform.drawLine(acx, cy - arm, acx, cy + arm, 1.2, true, add_col, add_alpha);
    }

    fn drawTab(
        self: *const TabBarState,
        doc: *const Document,
        idx: usize,
        x: f32,
        cp: theme.ChromePalette,
        backdrop_mode: u32,
        window_active: bool,
        pane_alpha: u8,
        pane_seam: ?PaneSeam,
    ) void {
        if (self.width < 4) return;
        const has_backdrop = backdrop_mode != platform.c.SWEEP_BACKDROP_OFF;
        const is_acrylic = backdrop_mode == platform.c.SWEEP_BACKDROP_ACRYLIC;
        const active = self.active == idx;
        const hover = switch (self.hovered) {
            .tab, .close => |i| i == idx,
            else => false,
        };
        const close_hover = self.hovered == .close and self.hovered.close == idx;
        const close_press = self.pressed == .close and self.pressed.close == idx;
        const tab_y: f32 = 6;
        const tab_h = @max(self.height - 6, 18);
        const tab_x = x;
        const tab_w = self.width;
        const cy = tab_y + tab_h * 0.5;
        const right = tab_x + tab_w;
        if (active) {
            const has_left_fillet = if (pane_seam) |s| s.has_left_fillet else false;
            const has_right_fillet = if (pane_seam) |s| s.has_right_fillet else false;
            const border_col: u32 = if (pane_seam) |s|
                s.border_col
            else if (is_acrylic)
                (if (cp.is_dark) 0xFFFFFF else 0x000000)
            else
                cp.border;
            const border_a: u8 = if (pane_seam) |s|
                s.border_alpha
            else if (is_acrylic)
                (if (window_active) (if (cp.is_dark) 36 else 28) else 18)
            else
                (if (window_active) 115 else 75);

            // Clip the bottom corners off so the active tab grounds directly onto the pane edge.
            platform.pushClip(tab_x, tab_y, tab_w, tab_h);
            platform.drawRoundedRect(tab_x, tab_y, tab_w, tab_h + 6, 6, 0, cp.pane_bg, pane_alpha);
            const border_h = tab_h - (if (has_left_fillet or has_right_fillet) fillet_radius else 0);
            platform.pushClip(tab_x, tab_y, tab_w, border_h);
            platform.drawRoundedRect(tab_x + 0.5, tab_y + 0.5, tab_w - 1, tab_h + 6, 6, 1.0, border_col, border_a);
            platform.popClip();
            if (has_left_fillet != has_right_fillet) {
                const vx = if (!has_left_fillet) tab_x + 0.5 else right - 0.5;
                platform.drawLine(vx, self.height - fillet_radius, vx, self.height, 1.0, false, border_col, border_a);
            }
            platform.popClip();

            // Concave bottom fillets transition tangentially into the pane edge without double-blending.
            if (has_left_fillet) {
                platform.pushClip(tab_x - fillet_radius, self.height - fillet_radius, fillet_radius, fillet_radius);
                platform.drawEllipse(tab_x - fillet_radius, self.height - fillet_radius, fillet_radius * 2.0, fillet_radius * 2.0, fillet_radius * 2.0, cp.pane_bg, pane_alpha);
                platform.popClip();
                platform.pushClip(tab_x - fillet_radius, self.height - fillet_radius, fillet_radius + 1.0, fillet_radius + 1.0);
                platform.drawEllipse(tab_x - fillet_radius, self.height - fillet_radius, fillet_radius + 0.5, fillet_radius + 0.5, 1.0, border_col, border_a);
                platform.popClip();
            }
            if (has_right_fillet) {
                platform.pushClip(right, self.height - fillet_radius, fillet_radius, fillet_radius);
                platform.drawEllipse(right + fillet_radius, self.height - fillet_radius, fillet_radius * 2.0, fillet_radius * 2.0, fillet_radius * 2.0, cp.pane_bg, pane_alpha);
                platform.popClip();
                platform.pushClip(right - 1.0, self.height - fillet_radius, fillet_radius + 1.0, fillet_radius + 1.0);
                platform.drawEllipse(right + fillet_radius, self.height - fillet_radius, fillet_radius + 0.5, fillet_radius + 0.5, 1.0, border_col, border_a);
                platform.popClip();
            }
        } else if (hover) {
            const pill_h = @max(tab_h - 6, 16);
            const pill_x = x + 2;
            const pill_w = @max(self.width - 4, 1);
            if (has_backdrop) {
                const veil: u32 = if (cp.is_dark) 0xFFFFFF else 0x000000;
                const veil_a: u8 = if (is_acrylic) (if (cp.is_dark) 22 else 16) else (if (cp.is_dark) 18 else 14);
                platform.drawRoundedRect(pill_x, tab_y + 2, pill_w, pill_h, 5, 0, veil, veil_a);
            } else {
                platform.drawRoundedRect(pill_x, tab_y + 2, pill_w, pill_h, 5, 0, cp.inactive_tab_hover_bg, 255);
            }
        }

        const ink = if (active or hover) cp.text_primary else cp.text_muted;
        const text_alpha: u8 = if (window_active) 255 else (if (active) 175 else 140);
        const path = if (window_active) self.pathLabel(doc, idx) else null;
        const path_opacity = if (path != null) motion.easeOut(self.path_progress) else 0;
        const label_alpha: f32 = @floatFromInt(text_alpha);
        if (path_opacity < 1) {
            platform.drawTextUi(tab_x + 11, cy - 9, self.labelWidth(), 18, doc.display_name, if (active) 1 else 0, ink, @intFromFloat(label_alpha * (1 - path_opacity)));
        }
        if (path) |label| {
            if (path_opacity > 0) platform.drawTextUi(tab_x + 11, cy - 9, self.labelWidth(), 18, label, 4, ink, @intFromFloat(label_alpha * path_opacity));
        }
        if (!self.showCloseButton()) return;
        const cx = right - 13;
        if (close_hover) {
            const inset: f32 = if (close_press) 0.75 else 0.0;
            if (has_backdrop and !active) {
                const veil: u32 = if (cp.is_dark) 0xFFFFFF else 0x000000;
                platform.drawRoundedRect(cx - 9 + inset, cy - 9 + inset, 18 - inset * 2, 18 - inset * 2, 4, 0, veil, if (close_press) 34 else 22);
            } else {
                platform.drawRoundedRect(cx - 9 + inset, cy - 9 + inset, 18 - inset * 2, 18 - inset * 2, 4, 0, if (close_press) cp.active_tab_border else cp.active_tab_bg, 255);
            }
        }
        if (doc.isDirty() and !close_hover) {
            platform.drawEllipse(cx, cy, 2.5, 2.5, 0, ink, text_alpha);
        } else if (active or hover) {
            const alpha: u8 = if (window_active) 235 else 145;
            const arm: f32 = if (close_press) 2.6 else 3.0;
            platform.drawLine(cx - arm, cy - arm, cx + arm, cy + arm, 1.15, true, ink, alpha);
            platform.drawLine(cx + arm, cy - arm, cx - arm, cy + arm, 1.15, true, ink, alpha);
        }
    }
};

test "tab bar offsets from sidebar edge and hit-tests new tab button" {
    const gpa = std.testing.allocator;
    var doc = try Document.initFromFileBytes(gpa, 1, "C:\\proj\\main.zig", "");
    defer doc.deinit(gpa);
    const docs = &.{&doc};
    var tabs: TabBarState = .{};
    tabs.layout(docs, 1, 238, 1280, 42, 138);

    try std.testing.expectEqual(@as(f32, 238), tabs.start_x);
    try std.testing.expectEqual(Hit.none, tabs.hitTest(200, 20));
    try std.testing.expectEqual(Hit{ .tab = 0 }, tabs.hitTest(250, 20));
    const nx = tabs.newTabX();
    try std.testing.expectEqual(Hit.new_tab, tabs.hitTest(nx + 4, 20));
    try std.testing.expect(tabs.captionStart() > nx + new_tab_w);
    try std.testing.expectEqual(Hit.none, tabs.hitTest(tabs.captionStart() + 10, 20));
}

test "tab bar guards fractional boundary rounding and zero-width layouts" {
    const gpa = std.testing.allocator;
    var doc = try Document.initFromFileBytes(gpa, 1, "C:\\proj\\main.zig", "");
    defer doc.deinit(gpa);
    const docs = &.{&doc};
    var tabs: TabBarState = .{};
    tabs.layout(docs, 1, 238.33333, 1280, 42, 138);
    const end = tabs.tabsEnd();
    try std.testing.expectEqual(Hit.none, tabs.hitTest(end, 20));
    const just_below = std.math.nextAfter(f32, end, -std.math.inf(f32));
    switch (tabs.hitTest(just_below, 20)) {
        .tab, .close => |idx| try std.testing.expect(idx < docs.len),
        .none, .new_tab => {},
    }

    tabs.layout(docs, 1, 238, 200, 42, 138);
    try std.testing.expectEqual(@as(f32, 0), tabs.width);
    try std.testing.expectEqual(Hit.none, tabs.hitTest(250, 20));
    tabs.beginDrag(1, 0, 250);
    var mutable_docs = [_]*Document{&doc};
    try std.testing.expect(!tabs.dragMoveStep(&mutable_docs, 280, false).changed);
}

test "tab path fades in after dwell and reverses without restarting" {
    const gpa = std.testing.allocator;
    const path = "C:\\proj\\src\\main.zig";
    var doc = try Document.initFromFileBytes(gpa, 1, path, "");
    defer doc.deinit(gpa);
    const docs = &.{&doc};
    var tabs: TabBarState = .{};

    try std.testing.expect(tabs.updatePathHover(docs, .{ .tab = 0 }, 0));
    try std.testing.expect(!tabs.showPathIfDue(path_dwell_ms - 1));
    try std.testing.expect(tabs.showPathIfDue(path_dwell_ms));
    try std.testing.expectEqualStrings(path, tabs.pathLabel(&doc, 0).?);
    try std.testing.expect(tabs.tickPath(path_fade_ms / 2, true));
    try std.testing.expectEqual(@as(f32, 0.5), tabs.path_progress);
    try std.testing.expect(!tabs.path_tooltip_ready);

    try std.testing.expect(tabs.updatePathHover(docs, .none, 500));
    try std.testing.expect(tabs.tickPath(path_fade_ms / 4, true));
    try std.testing.expectEqual(@as(f32, 0.25), tabs.path_progress);
    try std.testing.expect(tabs.updatePathHover(docs, .{ .tab = 0 }, 550));
    try std.testing.expect(tabs.tickPath(path_fade_ms / 4, true));
    try std.testing.expectEqual(@as(f32, 0.5), tabs.path_progress);
    try std.testing.expect(!tabs.tickPath(0, false));
    try std.testing.expectEqual(@as(f32, 1), tabs.path_progress);

    try std.testing.expect(!tabs.showPathIfDue(550 + path_tooltip_dwell_ms - 1));
    try std.testing.expect(tabs.showPathIfDue(550 + path_tooltip_dwell_ms));
    try std.testing.expect(tabs.path_tooltip_ready);
    try std.testing.expect(tabs.updatePathHover(docs, .{ .close = 0 }, 1250));
    try std.testing.expect(!tabs.path_tooltip_ready);
    try std.testing.expect(!tabs.tickPath(path_fade_ms, true));
    try std.testing.expect(tabs.pathLabel(&doc, 0) == null);
}
