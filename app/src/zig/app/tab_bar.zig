const std = @import("std");
const platform = @import("../windows/platform.zig");
const theme = @import("../workspace/theme.zig");
const Document = @import("../editor/document.zig").Document;

const start_x: f32 = 44;
const caption_reserved: f32 = 120;
const button_w: f32 = 28;
const min_tab_w: f32 = 120;
const max_tab_w: f32 = 164;
const close_w: f32 = 26;

pub const Hit = union(enum) {
    none,
    tab: usize,
    close: usize,
    previous,
    next,
    new_tab,
};

pub const TabBarState = struct {
    first: usize = 0,
    count: usize = 0,
    total: usize = 0,
    active: ?usize = null,
    width: f32 = 0,
    height: f32 = 0,
    hovered: Hit = .none,
    pressed: Hit = .none,
    pressed_doc: ?u32 = null,
    drag_id: ?u32 = null,
    drag_start: f32 = 0,
    drag_grab: f32 = 0,
    drag_x: ?f32 = null,

    pub fn layout(self: *TabBarState, docs: []const *Document, active_id: ?u32, client_w: f32, height: f32) void {
        self.total = docs.len;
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

        const available = @max(0, client_w - caption_reserved - start_x - button_w - 8);
        const fit: usize = @intFromFloat(@floor(available / min_tab_w));
        const overflow = docs.len > fit and docs.len > 1;
        const room = @max(0, available - if (overflow) 2 * button_w else 0);
        self.count = @min(docs.len, @max(1, @as(usize, @intFromFloat(@floor(room / min_tab_w)))));
        self.width = if (self.count == 0) 0 else @min(max_tab_w, @floor(room / @as(f32, @floatFromInt(self.count))));
        self.first = @min(self.first, docs.len - self.count);
        if (self.active) |idx| {
            if (idx < self.first) self.first = idx;
            if (idx >= self.first + self.count) self.first = idx + 1 - self.count;
        }
    }

    fn isOverflow(self: *const TabBarState) bool {
        return self.count < self.total;
    }

    fn tabsEnd(self: *const TabBarState) f32 {
        return start_x + @as(f32, @floatFromInt(self.count)) * self.width;
    }

    fn newX(self: *const TabBarState) f32 {
        return self.tabsEnd() + if (self.isOverflow()) 2 * button_w else 0;
    }

    fn tabX(self: *const TabBarState, idx: usize) f32 {
        return start_x + @as(f32, @floatFromInt(idx - self.first)) * self.width;
    }

    pub fn captionStart(self: *const TabBarState) f32 {
        return self.newX() + button_w + 4;
    }

    pub fn hitTest(self: *const TabBarState, x: f32, y: f32) Hit {
        if (y < 5 or y >= self.height or x < start_x) return .none;
        const end = self.tabsEnd();
        if (x < end) {
            const idx = self.first + @as(usize, @intFromFloat(@floor((x - start_x) / self.width)));
            const tx = self.tabX(idx);
            if (x >= tx + self.width - close_w) return .{ .close = idx };
            return .{ .tab = idx };
        }
        if (y >= self.height - 6) return .none;
        if (self.isOverflow() and x < self.newX()) {
            if (x < end + button_w) return if (self.first > 0) .previous else .none;
            return if (self.first + self.count < self.total) .next else .none;
        }
        return if (x < self.newX() + button_w) .new_tab else .none;
    }

    pub fn setHover(self: *TabBarState, hit: Hit) bool {
        if (std.meta.eql(self.hovered, hit)) return false;
        self.hovered = hit;
        return true;
    }

    pub fn beginDrag(self: *TabBarState, doc_id: u32, idx: usize, x: f32) void {
        self.drag_id = doc_id;
        self.drag_start = x;
        self.drag_grab = x - self.tabX(idx);
    }

    pub fn dragMove(self: *TabBarState, docs: []*Document, x: f32) bool {
        const id = self.drag_id orelse return false;
        const idx = self.active orelse return false;
        if (idx >= docs.len or docs[idx].id != id) return false;
        if (self.drag_x == null and @abs(x - self.drag_start) < 6) return false;
        const left = std.math.clamp(x - self.drag_grab, start_x, self.tabsEnd() - self.width);
        const next = self.first + @as(usize, @intFromFloat(@round((left - start_x) / self.width)));
        const changed = self.drag_x != left or next != idx;
        self.drag_x = left;
        if (idx != next) {
            const doc = docs[idx];
            if (idx < next) {
                std.mem.copyForwards(*Document, docs[idx..next], docs[idx + 1 .. next + 1]);
            } else {
                std.mem.copyBackwards(*Document, docs[next + 1 .. idx + 1], docs[next..idx]);
            }
            docs[next] = doc;
            self.active = next;
        }
        return changed;
    }

    pub fn clearPress(self: *TabBarState) bool {
        const changed = self.pressed != .none or self.drag_x != null;
        self.pressed = .none;
        self.pressed_doc = null;
        self.drag_id = null;
        self.drag_x = null;
        return changed;
    }

    pub fn render(self: *const TabBarState, docs: []const *Document, cp: theme.ChromePalette) void {
        for (self.first..self.first + self.count) |idx| {
            if (self.drag_x != null and self.active == idx) continue;
            self.drawTab(docs[idx], idx, self.tabX(idx), cp);
        }
        if (self.drag_x) |x| {
            if (self.active) |idx| self.drawTab(docs[idx], idx, x, cp);
        }
        const cy = self.height * 0.5;
        if (self.isOverflow()) {
            const x = self.tabsEnd();
            self.drawButton(x, .previous, self.first > 0, cp);
            self.drawButton(x + button_w, .next, self.first + self.count < self.total, cp);
        }
        const x = self.newX();
        self.drawButton(x, .new_tab, true, cp);
        const cx = x + button_w * 0.5;
        platform.drawLine(cx - 4, cy, cx + 4, cy, 1.25, true, cp.text_muted, 255);
        platform.drawLine(cx, cy - 4, cx, cy + 4, 1.25, true, cp.text_muted, 255);
    }

    fn drawTab(self: *const TabBarState, doc: *const Document, idx: usize, x: f32, cp: theme.ChromePalette) void {
        const active = self.active == idx;
        const hover = switch (self.hovered) {
            .tab, .close => |i| i == idx,
            else => false,
        };
        const close_hover = self.hovered == .close and self.hovered.close == idx;
        const close_press = self.pressed == .close and self.pressed.close == idx;
        const cy = self.height * 0.5;
        const right = x + self.width;
        if (active) {
            platform.drawRoundedRect(x, 5, self.width - 1, self.height - 5, 7, 0, cp.pane_bg, 255);
            platform.drawRect(x, self.height - 7, self.width - 1, 7, cp.pane_bg, 255);
        } else if (hover) {
            platform.drawRoundedRect(x + 1, 5, self.width - 2, self.height - 9, 6, 0, cp.inactive_tab_hover_bg, 255);
        }

        const ink = if (active or hover) cp.text_primary else cp.text_muted;
        platform.drawTextUi(x + 12, cy - 9, @max(self.width - close_w - 15, 1), 18, doc.display_name, if (active) 1 else 0, ink, 255);
        const cx = right - 14;
        if (close_hover) {
            platform.drawRoundedRect(cx - 9, cy - 9, 18, 18, 4, 0, if (close_press) cp.active_tab_border else cp.active_tab_bg, 255);
        }
        if (doc.isDirty() and !close_hover) {
            platform.drawEllipse(cx, cy, 2.5, 2.5, 0, ink, 255);
        } else {
            const alpha: u8 = if (active or hover) 255 else 105;
            platform.drawLine(cx - 3, cy - 3, cx + 3, cy + 3, 1.15, true, ink, alpha);
            platform.drawLine(cx + 3, cy - 3, cx - 3, cy + 3, 1.15, true, ink, alpha);
        }
    }

    fn drawButton(self: *const TabBarState, x: f32, comptime hit: Hit, enabled: bool, cp: theme.ChromePalette) void {
        const cy = self.height * 0.5;
        if (enabled and std.meta.eql(self.hovered, hit)) {
            const fill = if (std.meta.eql(self.pressed, hit)) cp.active_tab_bg else cp.inactive_tab_hover_bg;
            platform.drawRoundedRect(x + 2, cy - 12, button_w - 4, 24, 6, 0, fill, 255);
        }
        if (hit == .new_tab) return;
        const cx = x + button_w * 0.5;
        const dir: f32 = if (hit == .previous) -1 else 1;
        const alpha: u8 = if (enabled) 255 else 70;
        platform.drawLine(cx - dir * 2, cy - 4, cx + dir * 2, cy, 1.25, true, cp.text_muted, alpha);
        platform.drawLine(cx + dir * 2, cy, cx - dir * 2, cy + 4, 1.25, true, cp.text_muted, alpha);
    }
};
