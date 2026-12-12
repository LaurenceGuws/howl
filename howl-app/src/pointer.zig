const std = @import("std");
const VT = @import("howl_vt").Terminal;
const commands = @import("howl_vt_output_commands");
const limits = @import("howl_vt_output_limits");
const layout = @import("layout.zig");

/// Desktop wheel policy; terminal encoding remains exclusively VT-owned.
pub const WheelRoute = enum { wait, history, terminal, alternate, ignore };

/// UI routing uses copied interaction facts and the accepted immutable frame.
pub fn wheelRoute(history: bool, shift: bool, state: ?VT.InteractionState, alternate: bool) WheelRoute {
    if (history) return .history;
    const known = state orelse return if (shift) .history else .wait;
    if (known.mouse_tracking != .off) return .terminal;
    if (shift or !alternate) return .history;
    return if (known.alternate_scroll) .alternate else .ignore;
}

/// Fractional deltas remain local and bounded; changing ownership/policy drops the remainder.
pub const Wheel = struct {
    remainder: f64 = 0, // units of 1/120 detent
    route: WheelRoute = .ignore,

    /// Produces at most sixteen whole steps, retaining fractional units.
    /// Integral value120 inputs never accumulate floating-point error.
    pub fn consumeUnits(self: *Wheel, units: f64, route: WheelRoute) i32 {
        if (route != self.route) self.remainder = 0;
        self.route = route;
        if (!std.math.isFinite(units) or route == .ignore or route == .wait) return 0;
        const sum = std.math.clamp(self.remainder + units * @as(f64, if (route == .history) 3 else 1), -1920, 1920);
        const whole: i32 = @intFromFloat(@trunc(sum / 120));
        self.remainder = sum - @as(f64, @floatFromInt(whole)) * 120;
        return whole;
    }
};

/// Surface-local scroll fact in detent/120 units, positive is up.
pub const Scroll = struct {
    x: f32 = 0,
    y: f32 = 0,
    units: f64 = 0,
    mods: VT.InputModifier = .{},

    /// UI list/form scrolling uses the existing normalized convention.
    pub fn detents(self: Scroll) f32 {
        return @floatCast(std.math.clamp(self.units / 120, -1.0e9, 1.0e9));
    }
};

/// Physical pixels and zero-based canonical cell coordinates derived from an accepted frame.
pub const Location = struct {
    row: i32,
    col: u16,
    pixel_x: u32,
    pixel_y: u32,

    /// Supplies semantic facts without assembling protocol bytes.
    pub fn event(self: Location, kind: VT.MouseEventKind, button: VT.MouseButton, mods: VT.InputModifier, buttons: u8) VT.InputEvent {
        return .{ .mouse = .{
            .kind = kind,
            .button = button,
            .mod = mods,
            .buttons_down = buttons,
            .row = self.row,
            .col = self.col,
            .pixel_x = self.pixel_x,
            .pixel_y = self.pixel_y,
        } };
    }
};

/// Center the accepted lattice in its available pane, with absolute
/// origins aligned to physical pixels and oversized cuts clipped.
pub fn placement(available: layout.Rect, surface: commands.Size, scale: f32) layout.Rect {
    const width = @min(available.width, @as(f32, @floatFromInt(surface.width)) / scale);
    const height = @min(available.height, @as(f32, @floatFromInt(surface.height)) / scale);
    // Subtract extents before adding the origin. An oversized stale frame
    // has zero slack; (origin + extent) - extent can round below origin.
    const slack_x = available.width - width;
    const slack_y = available.height - height;
    return .{
        .x = std.math.clamp(@round((available.x + slack_x / 2) * scale) / scale, available.x, available.x + slack_x),
        .y = std.math.clamp(@round((available.y + slack_y / 2) * scale) / scale, available.y, available.y + slack_y),
        .width = width,
        .height = height,
    };
}
/// Maps only the visible accepted lattice; captured drags clamp to its clipped surface.
pub fn locate(rect: layout.Rect, scale: f32, cell: commands.Size, surface: commands.Size, x: f32, y: f32, captured: bool) ?Location {
    if (!std.math.isFinite(x) or !std.math.isFinite(y) or !std.math.isFinite(scale) or scale <= 0 or
        !std.math.isFinite(rect.x) or !std.math.isFinite(rect.y) or !std.math.isFinite(rect.width) or !std.math.isFinite(rect.height) or
        cell.width == 0 or cell.height == 0 or surface.width == 0 or surface.height == 0) return null;
    const width = @min(@as(f64, @floatFromInt(surface.width)), @floor(@as(f64, rect.width) * scale));
    const height = @min(@as(f64, @floatFromInt(surface.height)), @floor(@as(f64, rect.height) * scale));
    if (width < 1 or height < 1) return null;
    var px = @floor((@as(f64, x) - rect.x) * scale);
    var py = @floor((@as(f64, y) - rect.y) * scale);
    if (captured) {
        px = std.math.clamp(px, 0, width - 1);
        py = std.math.clamp(py, 0, height - 1);
    } else if (px < 0 or py < 0 or px >= width or py >= height) return null;
    const column = @floor(px / @as(f64, @floatFromInt(cell.width)));
    const row = @floor(py / @as(f64, @floatFromInt(cell.height)));
    if (column >= limits.maximum_columns or row >= limits.maximum_rows) return null;
    return .{ .row = @intFromFloat(row), .col = @intFromFloat(column), .pixel_x = @intFromFloat(px), .pixel_y = @intFromFloat(py) };
}

/// Maps only the three capturable physical buttons to their held-state bits.
pub fn buttonBit(button: VT.MouseButton) u8 {
    return switch (button) {
        .left => 1,
        .middle => 2,
        .right => 4,
        else => 0,
    };
}

/// Logical pointer capture owns one exact target until all admitted
/// buttons release. The target supplies submit(Task); the host owns
/// its lifetime and maps surface coordinates through the accepted frame.
pub fn Capture(comptime Target: type) type {
    return struct {
        const Self = @This();
        target: *Target,
        buttons: u8,
        last: Location,

        /// A chord never changes target. Unsupported and duplicate
        /// buttons have no effect; submit failure leaves state intact.
        pub fn press(state: *?Self, target: *Target, point: Location, button: VT.MouseButton, mods: VT.InputModifier) !void {
            const bit = buttonBit(button);
            if (bit == 0) return;
            const prior = state.* orelse Self{ .target = target, .buttons = 0, .last = point };
            if (prior.target != target) return error.CaptureTarget;
            if (prior.buttons & bit != 0) return;
            const after = prior.buttons | bit;
            try target.submit(.{ .input = point.event(.press, button, mods, after) });
            state.* = .{ .target = target, .buttons = after, .last = point };
        }

        /// Route motion to the held owner, including a last-point fallback
        /// when the visible lattice is no longer available.
        pub fn motion(state: *?Self, point: ?Location, mods: VT.InputModifier) !void {
            const held = if (state.*) |*value| value else return;
            const at = point orelse held.last;
            try held.target.submit(.{ .input = at.event(.move, .none, mods, held.buttons) });
            held.last = at;
        }

        /// Unclaimed releases are ignored. A stopped worker no longer
        /// owns any protocol effects, so its button may retire locally.
        pub fn release(state: *?Self, point: ?Location, button: VT.MouseButton, mods: VT.InputModifier) !void {
            const held = state.* orelse return;
            const bit = buttonBit(button);
            if (held.buttons & bit == 0) return;
            const at = point orelse held.last;
            const after = held.buttons & ~bit;
            held.target.submit(.{ .input = at.event(.release, button, mods, after) }) catch |failure| {
                if (failure != error.TerminalStopped) return failure;
            };
            state.* = if (after == 0) null else .{ .target = held.target, .buttons = after, .last = at };
        }

        /// Retire in stable left/middle/right order using the last
        /// accepted point. No new press or target is fabricated.
        pub fn finish(state: *?Self) !void {
            for ([_]VT.MouseButton{ .left, .middle, .right }) |button| try release(state, null, button, .{});
        }
    };
}

/// One shared wheel owner; target/policy change retires fractional
/// residue. Submit follows the existing bounded queue contract.
pub fn WheelOwner(comptime Target: type) type {
    return struct {
        const Self = @This();
        target: ?*Target = null,
        wheel: Wheel = .{},

        /// Retire the logical scroll sequence before leaving its owner.
        pub fn reset(self: *Self) void {
            self.* = .{};
        }

        /// Route normalized units through the canonical terminal encoder
        /// or worker history operation. No backend-specific key bytes.
        pub fn deliver(self: *Self, target: *Target, units: f64, route: WheelRoute, point: ?Location, mods: VT.InputModifier, buttons: u8) !void {
            if (self.target != target) self.reset();
            self.target = target;
            if (route == .terminal and point == null) {
                self.reset();
                return;
            }
            const steps = self.wheel.consumeUnits(units, route);
            if (steps == 0) return;
            switch (route) {
                .history => try target.submit(.{ .scroll = steps }),
                .terminal => {
                    const at = point orelse return error.PointerLocation;
                    const button: VT.MouseButton = if (steps > 0) .wheel_up else .wheel_down;
                    for (0..@abs(steps)) |_| try target.submit(.{ .input = at.event(.wheel, button, mods, buttons) });
                },
                .alternate => {
                    const key: VT.Key = .{ .named = if (steps > 0) .up else .down };
                    for (0..@abs(steps)) |_| {
                        try target.submit(.{ .input = .{ .key = .{ .key = key, .action = .press } } });
                        try target.submit(.{ .input = .{ .key = .{ .key = key, .action = .release } } });
                    }
                },
                .wait, .ignore => {},
            }
        }
    };
}

test "wheel routing preserves history while negotiated mouse receives modifiers" {
    var state = std.mem.zeroes(VT.InteractionState);
    try std.testing.expectEqual(WheelRoute.wait, wheelRoute(false, false, null, false));
    try std.testing.expectEqual(WheelRoute.history, wheelRoute(false, true, null, true));
    try std.testing.expectEqual(WheelRoute.history, wheelRoute(true, false, null, true));
    try std.testing.expectEqual(WheelRoute.history, wheelRoute(false, false, state, false));
    state.alternate_scroll = false;
    try std.testing.expectEqual(WheelRoute.ignore, wheelRoute(false, false, state, true));
    state.alternate_scroll = true;
    try std.testing.expectEqual(WheelRoute.alternate, wheelRoute(false, false, state, true));
    state.mouse_tracking = .normal;
    try std.testing.expectEqual(WheelRoute.terminal, wheelRoute(false, false, state, true));
    try std.testing.expectEqual(WheelRoute.terminal, wheelRoute(false, true, state, true));
    try std.testing.expectEqual(WheelRoute.terminal, wheelRoute(false, true, state, false));
    try std.testing.expectEqual(WheelRoute.history, wheelRoute(true, true, state, true));
    try std.testing.expectEqual(WheelRoute.history, wheelRoute(true, false, state, true));
}

test "fractional wheel input accumulates without crossing policy ownership or flooding the queue" {
    var wheel: Wheel = .{};
    try std.testing.expectEqual(@as(i32, 0), wheel.consumeUnits(30, .terminal));
    try std.testing.expectEqual(@as(i32, 1), wheel.consumeUnits(90, .terminal));
    try std.testing.expectEqual(@as(i32, 0), wheel.consumeUnits(60, .terminal));
    try std.testing.expectEqual(@as(i32, -1), wheel.consumeUnits(-60, .history));
    try std.testing.expectEqual(@as(i32, 0), wheel.consumeUnits(std.math.nan(f64), .history));
    try std.testing.expectEqual(@as(i32, 16), wheel.consumeUnits(12000000, .alternate));
    try std.testing.expectEqual(@as(i32, 0), wheel.consumeUnits(1200, .ignore));
}

test "pointer coordinates honor fractional scale, clipping, capture and hostile bounds" {
    const rect: layout.Rect = .{ .x = 10, .y = 20, .width = 30, .height = 40 };
    const cell: commands.Size = .{ .width = 10, .height = 20 };
    const surface: commands.Size = .{ .width = 100, .height = 100 };
    const point = locate(rect, 1.7, cell, surface, 22, 33, false).?;
    try std.testing.expectEqual(@as(i32, 1), point.row);
    try std.testing.expectEqual(@as(u16, 2), point.col);
    try std.testing.expectEqual(@as(u32, 20), point.pixel_x);
    try std.testing.expectEqual(@as(u32, 22), point.pixel_y);
    try std.testing.expect(locate(rect, 1.7, cell, surface, 40, 33, false) == null);
    const captured = locate(rect, 1.7, cell, surface, 1000, -100, true).?;
    try std.testing.expectEqual(@as(u32, 50), captured.pixel_x);
    try std.testing.expectEqual(@as(u32, 0), captured.pixel_y);
    try std.testing.expect(locate(rect, 1, cell, surface, std.math.nan(f32), 20, true) == null);
    try std.testing.expect(locate(.{ .x = 0, .y = 0, .width = 0.1, .height = 0.1 }, 1, cell, surface, 0, 0, true) == null);
}

test "Shift wheel routed to application preserves canonical SGR modifier bytes" {
    const allocator = std.testing.allocator;
    var vt: VT = undefined;
    try VT.initWithHistoryInto(&vt, allocator, 24, 80, 0);
    defer vt.deinit();
    // zig-audit: acknowledge discard
    // reason: The resulting application wheel route and exact encoded reports are asserted below.
    _ = try vt.feed("\x1b[?1049h\x1b[?1002h\x1b[?1006h");
    const state = vt.interactionState();
    try std.testing.expectEqual(WheelRoute.terminal, wheelRoute(false, true, state, true));
    const point: Location = .{ .row = 4, .col = 6, .pixel_x = 63, .pixel_y = 95 };
    var scratch: VT.InputScratch = undefined;
    for ([_]VT.MouseButton{ .wheel_up, .wheel_down }, [_][]const u8{ "\x1b[<68;7;5M", "\x1b[<69;7;5M" }) |button, expected| {
        const event = point.event(.wheel, button, .{ .shift = true }, 0);
        var encoded = try vt.encodeInput(allocator, &scratch, event);
        defer encoded.deinit();
        try std.testing.expectEqualStrings(expected, encoded.bytes);
    }
}

test "capture target and failed submission preserve exact owned button state" {
    const Task = @import("terminal.zig").Task;
    const Target = struct {
        count: usize = 0,
        last: ?Task = null,
        failure: ?error{ InputQueueFull, TerminalStopped } = null,
        /// Record the admitted task or refuse without changing the receipt.
        pub fn submit(self: *@This(), task: Task) !void {
            if (self.failure) |err| return err;
            self.count += 1;
            self.last = task;
        }
    };
    const C = Capture(Target);
    var a: Target = .{};
    var b: Target = .{};
    var captured: ?C = null;
    const p: Location = .{ .row = 1, .col = 2, .pixel_x = 20, .pixel_y = 20 };
    const q: Location = .{ .row = 2, .col = 3, .pixel_x = 30, .pixel_y = 40 };
    try C.press(&captured, &a, p, .wheel_up, .{});
    try std.testing.expect(captured == null);
    try C.press(&captured, &a, p, .left, .{});
    try C.press(&captured, &a, p, .left, .{});
    try std.testing.expectError(error.CaptureTarget, C.press(&captured, &b, p, .right, .{}));
    try std.testing.expectEqual(@as(usize, 1), a.count);
    try std.testing.expectEqual(@as(usize, 0), b.count);
    a.failure = error.InputQueueFull;
    try std.testing.expectError(error.InputQueueFull, C.press(&captured, &a, q, .right, .{}));
    try std.testing.expectEqual(@as(u8, 1), captured.?.buttons);
    try std.testing.expectEqual(p, captured.?.last);
    a.failure = null;
    try C.press(&captured, &a, q, .right, .{});
    try C.motion(&captured, null, .{ .shift = true });
    try std.testing.expectEqual(@as(u8, 5), a.last.?.input.mouse.buttons_down);
    try std.testing.expectEqual(q.row, a.last.?.input.mouse.row);
    try C.release(&captured, p, .middle, .{});
    try std.testing.expectEqual(@as(u8, 5), captured.?.buttons);
    try C.release(&captured, p, .left, .{});
    try std.testing.expectEqual(@as(u8, 4), captured.?.buttons);
    a.failure = error.InputQueueFull;
    try std.testing.expectError(error.InputQueueFull, C.finish(&captured));
    try std.testing.expectEqual(@as(u8, 4), captured.?.buttons);
    a.failure = error.TerminalStopped;
    try C.finish(&captured);
    try std.testing.expect(captured == null);
}

test "integer value120 accumulation and target, policy and gesture retirement do not leak wheel residue" {
    const Task = @import("terminal.zig").Task;
    const Target = struct {
        count: usize = 0,
        last: ?Task = null,
        /// Record the admitted task or refuse without changing the receipt.
        pub fn submit(self: *@This(), task: Task) !void {
            self.count += 1;
            self.last = task;
        }
    };
    var a: Target = .{};
    var b: Target = .{};
    var owner: WheelOwner(Target) = .{};
    const p: Location = .{ .row = 1, .col = 2, .pixel_x = 20, .pixel_y = 20 };
    for (0..119) |_| try owner.deliver(&a, 1, .terminal, p, .{}, 0);
    try std.testing.expectEqual(@as(usize, 0), a.count);
    try owner.deliver(&a, 1, .terminal, p, .{ .shift = true }, 1);
    try std.testing.expectEqual(@as(usize, 1), a.count);
    try std.testing.expectEqual(VT.MouseButton.wheel_up, a.last.?.input.mouse.button);
    try std.testing.expect(a.last.?.input.mouse.mod.shift);
    try owner.deliver(&a, 60, .terminal, p, .{}, 0);
    try owner.deliver(&b, 60, .terminal, p, .{}, 0);
    try owner.deliver(&a, 60, .terminal, p, .{}, 0);
    try std.testing.expectEqual(@as(usize, 1), a.count);
    try std.testing.expectEqual(@as(usize, 0), b.count);
    try owner.deliver(&a, 40, .history, null, .{}, 0);
    try std.testing.expectEqual(@as(i32, 1), a.last.?.scroll);
    owner.reset();
    try owner.deliver(&a, 60, .alternate, null, .{}, 0);
    owner.reset();
    try owner.deliver(&a, 60, .alternate, null, .{}, 0);
    try std.testing.expectEqual(@as(usize, 2), a.count);
    try owner.deliver(&a, 60, .alternate, null, .{}, 0);
    try std.testing.expectEqual(@as(usize, 4), a.count);
    try std.testing.expectEqual(VT.KeyAction.release, a.last.?.input.key.action);
    try owner.deliver(&a, 120, .terminal, null, .{}, 0);
    try std.testing.expect(owner.target == null);
}

test "centred terminal lattice shares slack, clips stale frames and maps input at fractional scale" {
    const available: layout.Rect = .{ .x = 9, .y = 55, .width = 983, .height = 527 };
    const cell: commands.Size = .{ .width = 17, .height = 41 };
    for ([_]f32{ 1, 1.7, 2 }) |scale| {
        const surface: commands.Size = .{ .width = 850, .height = 492 };
        const placed = placement(available, surface, scale);
        try std.testing.expect(placed.x >= available.x and placed.y >= available.y);
        try std.testing.expect(placed.x + placed.width <= available.x + available.width);
        try std.testing.expect(placed.y + placed.height <= available.y + available.height);
        try std.testing.expectApproxEqAbs(@round(placed.x * scale), placed.x * scale, 0.001);
        try std.testing.expectApproxEqAbs(@round(placed.y * scale), placed.y * scale, 0.001);
        const left = placed.x - available.x;
        const right = available.x + available.width - placed.x - placed.width;
        const top = placed.y - available.y;
        const bottom = available.y + available.height - placed.y - placed.height;
        try std.testing.expect(@abs(left - right) <= 1 / scale + 0.001);
        try std.testing.expect(@abs(top - bottom) <= 1 / scale + 0.001);
        const hit = locate(placed, scale, cell, surface, placed.x + 18 / scale, placed.y + 42 / scale, false).?;
        try std.testing.expectEqual(@as(u16, 1), hit.col);
        try std.testing.expectEqual(@as(i32, 1), hit.row);
        try std.testing.expect(locate(placed, scale, cell, surface, available.x, available.y, false) == null);
    }
    const oversized = placement(available, .{ .width = 2000, .height = 2000 }, 1);
    try std.testing.expectEqualDeep(available, oversized);
    const tiny: layout.Rect = .{ .x = 10, .y = 20, .width = 0.125, .height = 0.25 };
    try std.testing.expectEqualDeep(tiny, placement(tiny, .{ .width = 1, .height = 1 }, 1.7));
}
