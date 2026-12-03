//! Shared chrome command order and retained-picture identity.
const std = @import("std");
const chrome = @import("chrome.zig");
const layout = @import("layout.zig");
const terminal = @import("terminal.zig");
const tab_limit = @import("workspace.zig").tab_limit;

/// Bounded copied header label.
pub const HeaderLabel = struct {
    bytes: [1024]u8 = @splat(0),
    len: usize = 0,

    /// Copy a complete accepted title.
    pub fn set(self: *HeaderLabel, title: []const u8) void {
        std.debug.assert(title.len <= self.bytes.len);
        self.len = title.len;
        @memcpy(self.bytes[0..title.len], title);
    }
    /// Borrow the copied label.
    pub fn text(self: *const HeaderLabel) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// Exact common header icon vocabulary.
pub const Icon = enum { x, minus, plus, chevron_right, ellipsis, search, chevron_up, chevron_down, pencil };

/// Specialize only the backend colour representation.
pub fn ForColor(comptime Color: type) type {
    const Palette = @import("app_palette.zig").ForColor(Color);
    return struct {
        /// Exact current chrome paint inputs; terminal content changes are deliberately
        /// absent. The host can reuse this image even while panes publish new frames.
        pub const Picture = struct {
            width: f32,
            scale: f32,
            count: u8,
            active: u8,
            fitted: bool,
            hovered: chrome.HeaderTarget,
            /// Action hover remains visible during tab drags, unlike tab-body hover.
            action_hover: chrome.HeaderTarget = .none,
            dragging_tab: bool,
            drag_x: f32,
            maximized: bool,
            colors: Palette.Palette,
            labels: [tab_limit]HeaderLabel = @splat(.{}),

            /// Check exact chrome paint input identity.
            pub fn eql(a: *const @This(), b: *const @This()) bool {
                if (a.width != b.width or a.scale != b.scale or a.count != b.count or a.active != b.active or
                    a.fitted != b.fitted or !std.meta.eql(a.hovered, b.hovered) or !std.meta.eql(a.action_hover, b.action_hover) or a.dragging_tab != b.dragging_tab or
                    a.drag_x != b.drag_x or a.maximized != b.maximized or !std.meta.eql(a.colors, b.colors)) return false;
                for (a.labels[0..a.count], b.labels[0..b.count]) |left, right| {
                    if (!std.mem.eql(u8, left.text(), right.text())) return false;
                }
                return true;
            }
        };

        // zig-audit: acknowledge anytype
        // reason: Exact selected backend consumes shared logical chrome commands.
        fn drawTab(sink: anytype, picture: *const Picture, tabs: chrome.Tabs, index: u8, rect: layout.Rect) !void {
            const colors = picture.colors;
            const target = picture.hovered;
            const base = if (index == picture.active) colors.active else colors.idle;
            const body_hovered = target == .tab and target.tab == index;
            try sink.rounded(rect, if (body_hovered) Palette.hover(base) else base, chrome.Geometry.chip_radius);
            const close_width: f32 = if (tabs.close(index) != null) chrome.Geometry.close_width else 0;
            if (target == .tab_close and target.tab_close == index) {
                const close_rect: layout.Rect = .{ .x = rect.x + rect.width - close_width, .y = rect.y, .width = close_width, .height = rect.height };
                try sink.rounded(chrome.closeSurface(close_rect), Palette.closeHover(base), chrome.Geometry.hover_radius);
            }
            if (index == picture.active) try sink.fill(.{ .x = rect.x + chrome.Geometry.chip_radius, .y = rect.y + rect.height - chrome.Geometry.accent_bottom, .width = @max(0, rect.width - chrome.Geometry.chip_radius * 2), .height = chrome.Geometry.accent_height }, colors.accent);
            const title = chrome.titleArea(rect, close_width != 0);
            if (title.width > 0) try sink.label(picture.labels[index].text(), title, title.x, colors.text, picture.scale);
            if (close_width != 0) try sink.icon(.x, .{ .x = rect.x + rect.width - close_width + 7, .y = rect.y + 7, .width = 16, .height = 16 }, colors.text);
        }

        // zig-audit: acknowledge anytype
        // reason: Exact selected backend consumes shared logical chrome commands.
        fn drawWindowControls(sink: anytype, picture: *const Picture) !void {
            const colors = picture.colors;
            for ([_]chrome.Button{ .minimize, .maximize, .close }) |button| {
                const rect = chrome.control(button, picture.width);
                const target = picture.hovered;
                const hovered = target == .window and target.window == button;
                if (hovered) try sink.rounded(rect, if (button == .close) Palette.closeHover(colors.title) else Palette.hover(colors.title), chrome.Geometry.chip_radius);
                const color = if (hovered) colors.text else colors.muted;
                const icon_rect: layout.Rect = .{ .x = rect.x + (rect.width - 20) / 2, .y = rect.y + (rect.height - 20) / 2, .width = 20, .height = 20 };
                // Retain the native maximize/restore geometry until an equivalent
                // rounded Lucide pair is present in our small icon vocabulary.
                const y = rect.y + (rect.height - 26) / 2;
                switch (button) {
                    .minimize => try sink.icon(.minus, icon_rect, color),
                    .maximize => {
                        const glyph = if (picture.maximized) chrome.restore_icon else chrome.maximize_icon;
                        for (glyph) |part| try sink.fill(.{ .x = rect.x + part.x, .y = y + part.y, .width = part.width, .height = part.height }, color);
                    },
                    .close => try sink.icon(.x, icon_rect, color),
                    .none => {},
                }
            }
        }

        /// Copy the exact current shared chrome inputs.
        // zig-audit: acknowledge anytype
        // reason: Selected host supplies observed window state and the singular workspace.
        pub fn capture(self: anytype) !Picture {
            const hit: chrome.HeaderTarget = if (self.hover_point) |point| chrome.headerAt(self.headerTabs(self.width), point.x, point.y) else .none;
            var result: Picture = .{
                .width = self.width,
                .scale = self.scale,
                .count = self.workspace.tab_count,
                .active = self.workspace.active,
                .fitted = self.configuration.value.tab_width == .fit,
                .hovered = if (self.drag == .none) hit else .none,
                .action_hover = switch (hit) {
                    .plus, .profiles, .settings => hit,
                    else => .none,
                },
                .dragging_tab = self.drag == .tab,
                .drag_x = if (self.drag == .tab) self.drag.tab.x else 0,
                .maximized = self.windowMaximized(),
                .colors = try self.uiPalette(),
            };
            for (0..self.workspace.tab_count) |index| {
                const value = self.workspace.tabs[index].?;
                // A tab with a manually supplied display name need not yet
                // have an attached pane (e.g. during initial UI construction).
                const status = if (value.panes[value.tree.active]) |owned_pane| owned_pane.snapshot() else terminal.Status{};
                // Tab labels retain their original semantics; OSC 7501 and
                // OSC 9;4 now render only in the independent top-edge toast.
                result.labels[index].set(value.title.resolve(status.title[0..status.title_len]));
            }
            return result;
        }

        /// Paint the shared header in existing stacking order.
        // zig-audit: acknowledge anytype
        // reason: Exact selected backend consumes shared logical chrome commands.
        pub fn draw(sink: anytype, picture: *const Picture) !void {
            const colors = picture.colors;
            const tabs = chrome.Tabs.init(picture.count, picture.width, picture.fitted);
            try sink.fill(.{ .x = 0, .y = 0, .width = picture.width, .height = chrome.height }, colors.title);
            for (0..picture.count) |number| {
                const index: u8 = @intCast(number);
                const rect = tabs.tab(index);
                if (picture.dragging_tab and index == picture.active) {
                    try sink.rounded(rect, colors.border, chrome.Geometry.chip_radius);
                    try sink.rounded(chrome.dragInterior(rect), colors.title, chrome.Geometry.hover_radius);
                } else try drawTab(sink, picture, tabs, index, rect);
            }
            if (picture.dragging_tab) {
                var rect = tabs.tab(picture.active);
                rect.x = picture.drag_x;
                try sink.rounded(rect, colors.accent, chrome.Geometry.chip_radius);
                try drawTab(sink, picture, tabs, picture.active, chrome.dragInterior(rect));
            }
            for ([_]layout.Rect{ tabs.plus(), tabs.profiles(), chrome.settings(picture.width) }, [_]Icon{ .plus, .chevron_right, .ellipsis }, [_]chrome.HeaderTarget{ .plus, .profiles, .settings }) |rect, glyph, hit| {
                if (std.meta.eql(picture.action_hover, hit)) try sink.rounded(rect, Palette.hover(colors.idle), chrome.Geometry.chip_radius);
                try sink.icon(glyph, .{ .x = rect.x + 6, .y = rect.y + 5, .width = 20, .height = 20 }, colors.text);
            }
            try drawWindowControls(sink, picture);
        }
    };
}
