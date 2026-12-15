//! Terminal gestures, pane grabs and resize policy on the accepted grid.
const std = @import("std");
const settings_input = @import("settings_input.zig");
const workspace = @import("workspace.zig");
const picker = @import("picker.zig");
const fields = @import("field_policy.zig");
const font_chooser = @import("font_chooser.zig");
const vt = @import("howl_vt");
const terminal = @import("terminal.zig");
const commands = @import("howl_vt_output_commands");
const limits = @import("howl_vt_output_limits");
const FrameInfo = @import("frame_info.zig").Info;
const chrome = @import("chrome.zig");
const layout = @import("layout.zig");
const pointer = @import("pointer.zig");
const scrollbar = @import("scrollbar.zig");
const selection = @import("selection.zig");
const desktop = @import("desktop.zig");
const SelectionHit = workspace.SelectionHit;

/// Active logical chrome or divider gesture.
pub const Drag = union(enum) { none, divider: layout.Drag, tab: chrome.Drag };

/// A preview may transpose aligned splits. Paint its exact segments,
/// never interpret their node indices against the unmodified tree.
pub const Hover = struct {
    shape: enum { default, text, ew_resize, ns_resize, move } = .default,
    preview: ?layout.Drag = null,
};

/// Preserve the accepted final cut below an exited-pane banner.
pub fn terminalContent(rect: layout.Rect, closed: bool) layout.Rect {
    var content = rect;
    if (closed) {
        const banner = @min(28, @max(0, content.height - 1));
        content.y += banner;
        content.height -= banner;
    }
    return content;
}

/// Existing Find field geometry.
pub fn findField(rect: layout.Rect) layout.Rect {
    return .{ .x = rect.x, .y = rect.y + @max(0, rect.height - 28), .width = rect.width, .height = @min(28, rect.height) };
}

/// Bind the singular gesture implementation to the selected pane storage.
pub fn ForHost(comptime Host: type, comptime Pane: type) type {
    return struct {
        /// Exact captured pane and mouse-button lifetime.
        pub const PointerCapture = pointer.Capture(Pane);
        /// Scrollbar drag over the accepted frame geometry.
        pub const ScrollDrag = struct { pane: *Pane, bar: scrollbar.Bar, grab: f32, last: ?u32 = null };
        /// Selection endpoint and edge-scroll state for one pane.
        pub const SelectionDrag = struct { pane: *Pane, x: f32, y: f32, edge: i8 = 0, anchor: ?SelectionHit = null, whole_unit: bool = false };

        /// Resolve against current geometry even when only the layout moved.
        pub fn hover(self: *Host) !Hover {
            const point = self.hover_point orelse return .{};
            if (self.chooser != null) return .{ .shape = if (self.isHovered(font_chooser.chooserField(self))) .text else .default };
            if (self.settings_editor) |*editor| {
                const settings = @import("settings.zig");
                const editing = if (editor.editing) |target| !(settings.Row{ .page = editor.page, .label = "", .target = target }).choice() else false;
                const search = editor.search and settings_input.settingsFormView(self) == null;
                return .{ .shape = if ((editing or search) and self.isHovered(settings_input.settingsField(self))) .text else .default };
            }
            if (self.rename_editor != null) return .{ .shape = if (self.isHovered(try fields.renameField(self))) .text else .default };
            if (self.palette != null) return .{ .shape = if (self.isHovered(picker.paletteField(self))) .text else .default };

            const tree = &self.tab().tree;
            if (tree.count == 1 or tree.zoomed) return .{};
            const dragging = self.drag == .divider;
            const held = if (dragging) self.drag.divider else tree.hover(self.terminalBody(), point.x, point.y) orelse return .{};
            return .{
                .shape = if (held.corner()) .move else if (held.dividers[0].axis == .horizontal) .ew_resize else .ns_resize,
                .preview = if (dragging) null else held,
            };
        }

        fn scrollPoint(self: *Host, y: f32) !void {
            const dragging = if (self.scrolling) |*value| value else return;
            const offset = dragging.bar.seek(y, dragging.grab) orelse return;
            if (dragging.last == offset) return;
            try dragging.pane.submit(.{ .seek = offset });
            dragging.last = offset;
        }

        // A resize already in the worker FIFO precedes this gesture. Never
        // reinterpret the old frame's columns on the new grid. Vertical
        // resizes can retain canonical rows, which the worker validates.
        fn selectPoint(self: *Host, p: *Pane, x: f32, y: f32, kind: terminal.SelectKind) !bool {
            const frame = p.canvas.frame() orelse return false;
            const context = try selection.Context.fromFrame(frame);
            if (p.columns != 0 and context.columns != p.columns) return false;
            const location = self.pointerLocation(p, x, y, kind == .extend) orelse return false;
            const hit: SelectionHit = .{ .point = .{ .row = try context.row(@intCast(location.row)), .col = location.col }, .columns = context.columns, .alternate = context.alternate };
            if (kind == .extend) {
                const prior = p.selection_hit orelse return false;
                if (prior.columns != hit.columns or prior.alternate != hit.alternate) return false;
                if (std.meta.eql(prior, hit)) return true;
            }
            if (p.selection_serial == std.math.maxInt(u64)) return error.SelectionSerialLimit;
            const serial = p.selection_serial + 1;
            try p.submit(.{ .select = .{ .serial = serial, .kind = kind, .context = context, .point = hit.point } });
            p.selection_serial = serial;
            p.selection_hit = hit;
            return true;
        }

        /// Motion and edge scrolling must retire a drag that lost its anchor.
        pub fn extendSelection(self: *Host, p: *Pane, x: f32, y: f32) !void {
            if (!try selectPoint(self, p, x, y, .extend)) cancelPaneDrag(self);
        }

        /// Extract the actual clicked canonical OSC 8 cell, then hand off
        /// only a validated URI to the selected desktop effect.
        fn openHyperlink(self: *Host, p: *Pane, x: f32, y: f32) !void {
            const frame = p.canvas.frame() orelse return;
            const location = self.pointerLocation(p, x, y, false) orelse return;
            const context = try selection.Context.fromFrame(frame);
            const allocator = std.heap.smp_allocator;
            const bytes = try (try p.requireOwner()).copyHyperlinkAt(allocator, context, .{ .row = try context.row(@intCast(location.row)), .col = location.col }, frame.terminal_revision);
            defer allocator.free(bytes);
            if (!desktop.uriAllowed(bytes)) return error.InvalidHyperlink;
            try self.launchHyperlink(bytes);
        }

        fn selectionEdge(self: *Host) void {
            const dragging = if (self.selecting) |*value| value else return;
            dragging.edge = 0;
            const frame = dragging.pane.canvas.frame() orelse return;
            if (frame.alternate_screen) return;
            var places: [layout.pane_limit]layout.Placement = undefined;
            var dividers: [layout.pane_limit - 1]layout.Divider = undefined;
            const result = self.tab().tree.layout(self.terminalBody(), &places, &dividers);
            for (places[0..result.panes]) |place| if (self.tab().panes[place.pane] == dragging.pane) {
                const rect = pointer.placement(terminalContent(place.rect, dragging.pane.snapshot().closed), frame.surface, self.scale);
                const bottom = rect.y + @min(rect.height, @as(f32, @floatFromInt(frame.surface.height)) / self.scale);
                const band = @min(@as(f32, @floatFromInt(frame.cell_size.height)) / self.scale * 2, (bottom - rect.y) / 2);
                if (dragging.y < rect.y + band and frame.history_offset < frame.history_count) dragging.edge = 1 else if (dragging.y >= bottom - band and frame.history_offset != 0) dragging.edge = -1;
            };
        }

        /// Continue edge scrolling on its monotonic deadline.
        pub fn selectionTick(self: *Host) !void {
            selectionEdge(self);
            const dragging = self.selecting orelse return;
            if (dragging.edge == 0) return;
            const now = self.now;
            if (now - self.selection_tick < 50 * std.time.ns_per_ms) return;
            self.selection_tick = now;
            try dragging.pane.submit(.{ .scroll = dragging.edge });
        }

        /// Resolve the pane at a logical surface coordinate.
        pub fn pointerPane(self: *Host, x: f32, y: f32) ?u8 {
            var places: [layout.pane_limit]layout.Placement = undefined;
            var dividers: [layout.pane_limit - 1]layout.Divider = undefined;
            const result = self.tab().tree.layout(self.terminalBody(), &places, &dividers);
            for (places[0..result.panes]) |place| if (place.rect.contains(x, y)) return place.pane;
            return null;
        }

        /// Map a hit into the accepted frame, clamping captured motion.
        pub fn pointerLocation(self: *Host, p: *Pane, x: f32, y: f32, captured: bool) ?pointer.Location {
            const frame = p.canvas.frame() orelse return null;
            var places: [layout.pane_limit]layout.Placement = undefined;
            var dividers: [layout.pane_limit - 1]layout.Divider = undefined;
            const result = self.tab().tree.layout(self.terminalBody(), &places, &dividers);
            for (places[0..result.panes]) |place| if (self.tab().panes[place.pane] == p) {
                const rect = pointer.placement(terminalContent(place.rect, p.snapshot().closed), frame.surface, self.scale);
                return pointer.locate(rect, self.scale, frame.cell_size, frame.surface, x, y, captured);
            };
            return null;
        }

        fn pointerPress(self: *Host, p: *Pane, point: pointer.Location, button: vt.Terminal.MouseButton, mods: vt.Terminal.InputModifier) !void {
            try PointerCapture.press(&self.capture, p, point, button, mods);
        }

        fn pointerRelease(self: *Host, button: vt.Terminal.MouseButton, x: f32, y: f32, mods: vt.Terminal.InputModifier) !void {
            const held = self.capture orelse return;
            try PointerCapture.release(&self.capture, self.pointerLocation(held.target, x, y, true), button, mods);
        }

        /// Release held terminal buttons before changing focus.
        pub fn finishPointer(self: *Host) !void {
            try PointerCapture.finish(&self.capture);
        }

        /// Deliver a chord to the originally captured pane.
        pub fn continueCapture(self: *Host, x: f32, y: f32, button: vt.Terminal.MouseButton, mods: vt.Terminal.InputModifier) !bool {
            if (self.selecting != null or self.scrolling != null) return true;
            if (self.capture) |held| {
                const point = self.pointerLocation(held.target, x, y, true) orelse held.last;
                try pointerPress(self, held.target, point, button, mods);
                return true;
            }
            return false;
        }

        /// Dispatch a press against the current pane and modal state.
        pub fn pointerBodyDown(self: *Host, x: f32, y: f32, button: vt.Terminal.MouseButton, mods: vt.Terminal.InputModifier, clicks: u8) !void {
            if (y < self.headerHeight()) {
                if (button != .left) return;
                const tabs = workspace.headerTabs(self, self.width);
                switch (chrome.headerAt(tabs, x, y)) {
                    .tab_close => |index| {
                        // Keep the original selected-tab handoff before retirement.
                        try workspace.selectTab(self, index);
                        try workspace.closeTab(self);
                        self.consume_left_release = true;
                        return;
                    },
                    .tab => |index| {
                        try workspace.selectTab(self, index);
                        if (clicks >= 2) {
                            try fields.beginRename(self);
                            self.consume_left_release = true;
                        } else self.drag = .{ .tab = chrome.Drag.begin(tabs.tab(index), x) };
                        return;
                    },
                    .plus => try workspace.createTab(self, try workspace.startup(self), null, .saved),
                    .profiles => try self.openPalette(true),
                    .settings => try settings_input.toggleSettings(self),
                    // Native caption controls are handled earlier by chromeEvent.
                    else => {},
                }
                self.consume_left_release = true;
                return;
            }
            var places: [layout.pane_limit]layout.Placement = undefined;
            var dividers: [layout.pane_limit - 1]layout.Divider = undefined;
            const result = self.tab().tree.layout(self.terminalBody(), &places, &dividers);
            if (button == .left) if (self.tab().tree.grab(self.terminalBody(), x, y)) |held| {
                self.drag = .{ .divider = held };
                return;
            };
            for (places[0..result.panes]) |place| if (place.rect.contains(x, y)) {
                try workspace.focusPane(self, place.pane);
                const p = self.pane();
                if (p.finder != null and findField(terminalContent(place.rect, p.snapshot().closed)).contains(x, y)) {
                    if (button == .left) self.consume_left_release = true;
                    return;
                }
                const frame = p.canvas.frame() orelse return;
                const content = pointer.placement(terminalContent(place.rect, p.snapshot().closed), frame.surface, self.scale);
                if (scrollbar.Bar.fromFrame(content, frame, self.scale)) |bar| {
                    if (button == .left and bar.track.contains(x, y)) {
                        self.scrolling = .{ .pane = p, .bar = bar, .grab = if (bar.thumb.contains(x, y)) y - bar.thumb.y else bar.thumb.height / 2 };
                        try scrollPoint(self, y);
                        return;
                    }
                }
                if (button == .left and mods.control) {
                    self.consume_left_release = true;
                    try openHyperlink(self, p, x, y);
                    return;
                }
                const state = p.snapshot().interaction orelse return;
                if (!mods.shift and frame.history_offset == 0 and state.mouse_tracking != .off) {
                    const point = self.pointerLocation(p, x, y, false) orelse return;
                    try pointerPress(self, p, point, button, mods);
                } else if (button == .left) {
                    const kind: terminal.SelectKind = if (clicks >= 3) .row else if (clicks == 2) .word else .start;
                    if (!try selectPoint(self, p, x, y, kind)) return;
                    self.selecting = .{ .pane = p, .x = x, .y = y, .anchor = p.selection_hit, .whole_unit = kind != .start };
                    selectionEdge(self);
                    self.selection_tick = self.now;
                } else if (button == .middle and p.finder == null and self.pointerLocation(p, x, y, false) != null) {
                    self.pastePrimarySelection(p);
                }
                return;
            };
        }

        /// Release the original pointer target before ending its gesture.
        pub fn pointerBodyUp(self: *Host, x: f32, y: f32, button: vt.Terminal.MouseButton, mods: vt.Terminal.InputModifier) !void {
            if (button == .left and self.scrolling != null) {
                defer self.scrolling = null;
                try scrollPoint(self, y);
                return;
            }
            if (button == .left and self.consume_left_release) {
                self.consume_left_release = false;
                return;
            }
            if (button == .left and self.selecting != null) {
                const completed = self.selecting.?;
                const p = completed.pane;
                self.selecting = null;
                if (!try selectPoint(self, p, x, y, .extend)) return;
                // A simple click (or a drag returned to its anchor) does
                // not replace primary ownership with a single cell.
                if (completed.anchor != null and (completed.whole_unit or !std.meta.eql(completed.anchor, p.selection_hit)))
                    try self.publishPrimarySelection(p);
                return;
            }
            if (self.capture != null) try pointerRelease(self, button, x, y, mods);
            if (button == .left) self.drag = .none;
        }

        /// Update a held divider, tab, scrollbar or selection drag.
        pub fn moveGesture(self: *Host, x: f32, y: f32, mods: vt.Terminal.InputModifier) !bool {
            if (self.scrolling != null) {
                try scrollPoint(self, y);
            } else if (self.selecting) |*dragging| {
                dragging.x = x;
                dragging.y = y;
                try extendSelection(self, dragging.pane, dragging.x, dragging.y);
                selectionEdge(self);
            } else if (self.capture) |held| {
                try PointerCapture.motion(&self.capture, self.pointerLocation(held.target, x, y, true), mods);
            } else if (self.drag == .divider) {
                self.tab().tree.drag(self.drag.divider, x, y);
            } else if (self.drag == .tab) {
                workspace.moveTab(self, self.drag.tab.move(x, workspace.headerTabs(self, self.width)));
            } else return false;
            return true;
        }

        /// Forward motion according to the terminal mouse protocol.
        pub fn terminalMotion(self: *Host, x: f32, y: f32, mods: vt.Terminal.InputModifier) !void {
            if (pointerPane(self, x, y)) |slot| {
                const p = self.tab().panes[slot].?;
                const state = p.snapshot().interaction orelse return;
                if (state.mouse_tracking != .any_event) return;
                const frame = p.canvas.frame() orelse return;
                if (frame.history_offset != 0) return;
                const point = self.pointerLocation(p, x, y, false) orelse return;
                try p.submit(.{ .input = point.event(.move, .none, mods, 0) });
            }
        }

        /// Route a completed vertical axis frame to the terminal.
        pub fn wheelTerminal(self: *Host, wheel: pointer.Scroll) !void {
            if (self.pane().finder != null) {
                self.wheel.reset();
                return;
            }
            const slot = pointerPane(self, wheel.x, wheel.y) orelse {
                self.wheel.reset();
                return;
            };
            const p = self.tab().panes[slot].?;
            const frame = p.canvas.frame() orelse {
                self.wheel.reset();
                return;
            };
            const route = pointer.wheelRoute(frame.history_offset != 0, wheel.mods.shift, p.snapshot().interaction, frame.alternate_screen);
            const point = if (route == .terminal) self.pointerLocation(p, wheel.x, wheel.y, false) else null;
            try self.wheel.deliver(p, wheel.units, route, point, wheel.mods, if (self.capture) |held| if (held.target == p) held.buttons else 0 else 0);
        }

        /// Retire all active pane gesture state.
        pub fn cancelPaneDrag(self: *Host) void {
            if (self.scrolling != null) {
                self.scrolling = null;
                self.consume_left_release = true;
            }
            if (self.selecting != null) {
                self.selecting = null;
                self.consume_left_release = true;
            }
            if (self.drag == .none) return;
            self.drag = .none;
            self.consume_left_release = true;
        }

        /// Submit a size change only when the accepted lattice changes.
        pub fn resizePane(self: *Host, p: *Pane, rect: layout.Rect, frame: FrameInfo, status: terminal.Status) !void {
            // Temporary font preview must not irreversibly reshape canonical history.
            if (self.chooser) |chooser| if (chooser.previewed) return;
            // A completed font transaction supplies the new lattice before its frame arrives.
            // An older accepted lease must not resize canonical geometry back to its old font.
            const cell = p.cell_size orelse frame.cell_size;
            const rows: u16 = @intFromFloat(std.math.clamp(@floor(rect.height * self.scale / @as(f32, @floatFromInt(cell.height))), 1, @as(f32, @floatFromInt(limits.maximum_rows))));
            const columns: u16 = @intFromFloat(std.math.clamp(@floor(rect.width * self.scale / @as(f32, @floatFromInt(cell.width))), 1, @as(f32, @floatFromInt(limits.maximum_columns))));
            if (p.size_control and status.failure == null and !status.closed and (rows != p.rows or columns != p.columns)) {
                try p.submit(.{ .resize = .{ .rows = rows, .columns = columns } });
                p.rows = rows;
                p.columns = columns;
            }
        }
    };
}

test "selection waits for reflow and never extends an old anchor onto a new grid" {
    const Canvas = struct {
        info: FrameInfo = .{ .surface = .{ .width = 720, .height = 740 }, .cell_size = .{ .width = 9, .height = 20 } },
        fn frame(self: *const @This()) ?FrameInfo {
            return self.info;
        }
    };
    const Pane = struct {
        canvas: Canvas = .{},
        columns: u16 = 88,
        selection_serial: u64 = 0,
        selection_hit: ?SelectionHit = null,
        fn submit(self: *@This(), task: terminal.Task) !void {
            try std.testing.expectEqual(self.columns, task.select.context.columns);
            try std.testing.expectEqual(self.selection_serial + 1, task.select.serial);
        }
    };
    const Host = struct {
        fn pointerLocation(_: *@This(), _: *Pane, _: f32, _: f32, _: bool) ?pointer.Location {
            return .{ .row = 2, .col = 3, .pixel_x = 27, .pixel_y = 40 };
        }
    };
    const gesture = ForHost(Host, Pane);
    var host: Host = .{};
    var pane: Pane = .{};
    for ([_]terminal.SelectKind{ .start, .word, .row }) |kind|
        try std.testing.expect(!try gesture.selectPoint(&host, &pane, 27, 40, kind));
    try std.testing.expect(pane.selection_serial == 0 and pane.selection_hit == null);
    pane.canvas.info.surface.width = 792;
    try std.testing.expect(try gesture.selectPoint(&host, &pane, 27, 40, .start));
    pane.canvas.info.surface.height = 520;
    try std.testing.expect(try gesture.selectPoint(&host, &pane, 27, 40, .extend));
    try std.testing.expectEqual(1, pane.selection_serial);
    pane.columns = 80;
    try std.testing.expect(!try gesture.selectPoint(&host, &pane, 27, 40, .extend));
    pane.canvas.info.surface.width = 720;
    try std.testing.expect(!try gesture.selectPoint(&host, &pane, 27, 40, .extend));
    try std.testing.expect(try gesture.selectPoint(&host, &pane, 27, 40, .word));
    pane.canvas.info.alternate_screen = true;
    try std.testing.expect(!try gesture.selectPoint(&host, &pane, 27, 40, .extend));
    try std.testing.expectEqual(2, pane.selection_serial);
}
