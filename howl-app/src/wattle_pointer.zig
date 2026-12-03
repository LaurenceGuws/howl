//! Wattle pointer facts to the shared app scroll/capture owner.
//! No terminal byte encoding, raw serials or compositor capture requests.
const std = @import("std");
const window = @import("wattle_window");
const pointer = @import("pointer.zig");
const keyboard = @import("wattle_input.zig");
const VT = @import("howl_vt").Terminal;
const wl = window.protocols.wl;

/// Translate admitted Linux buttons. Horizontal wheel and extra
/// buttons have no existing Howl semantic mouse identity.
pub fn button(code: u32) ?VT.MouseButton {
    return switch (code) {
        272 => .left,
        273 => .right,
        274 => .middle,
        else => null,
    };
}

/// Convert a real surface-local fixed-point coordinate.
pub fn logical(value: window.wire.Fixed) f32 {
    return @as(f32, @floatFromInt(@backingInt(value))) / 256;
}

/// An admitted completed frame's borrowed scroll samples. The caller
/// applies resets around these samples, before observing another fact.
pub const Batch = struct {
    samples: []const pointer.Scroll,
    reset_before: bool,
    reset_after: bool,
};

const Precision = enum(u8) { continuous, discrete, value120 };

/// Per-surface axis-frame admission. Ordinary enter/motion/button/leave
/// facts remain available to the app in their original order, including
/// real Window authority on buttons. Scroll is dispatched at frame end
/// with reception coordinates and modifiers, never a later state query.
pub const AxisFrame = struct {
    surface: ?wl.Surface = null,
    point: ?window.input.Point = null,
    samples: [32]pointer.Scroll = undefined, // Window's bounded pointer frame
    count: usize = 0,
    precision: Precision = .continuous,
    source: ?wl.Pointer.AxisSource = null,
    last_source: ?wl.Pointer.AxisSource = null,
    stopped: bool = false,

    /// Retire an occurrence, discarding any unfinished scroll frame.
    pub fn reset(self: *AxisFrame) void {
        self.* = .{};
    }

    fn add(self: *AxisFrame, units: f64, precision: Precision, mods: window.input.Modifiers) !void {
        const position = self.point orelse return;
        if (@backingInt(precision) < @backingInt(self.precision)) return;
        if (precision != self.precision) {
            self.count = 0;
            self.precision = precision;
        }
        const sample: pointer.Scroll = .{ .x = logical(position.x), .y = logical(position.y), .units = units, .mods = keyboard.modifiers(mods) };
        if (self.count != 0) {
            const last = &self.samples[self.count - 1];
            if (last.x == sample.x and last.y == sample.y and std.meta.eql(last.mods, sample.mods)) {
                last.units += units;
                return;
            }
        }
        if (self.count == self.samples.len) return error.PointerFrameLimit;
        self.samples[self.count] = sample;
        self.count += 1;
    }

    /// Observe one delivered fact. Higher precision supersedes duplicate
    /// lower precision data for the vertical axis in this frame.
    /// Value120 may occur multiple times. Continuous fallback matches
    /// the incumbent's 10 logical units per detent. Horizontal is ignored.
    /// A pointer leave (including unframed capability loss) retires the
    /// frame immediately. The app retires capture and wheel on leave.
    pub fn observe(self: *AxisFrame, fact: window.input.Event) !?Batch {
        if (fact.value == .pointer_enter) {
            self.reset();
            self.surface = fact.surface;
            self.point = fact.value.pointer_enter.at;
            return null;
        }
        if (self.surface == null or !std.meta.eql(self.surface.?, fact.surface)) return null;
        switch (fact.value) {
            .pointer_leave => self.reset(),
            .motion => |e| self.point = e.at,
            .button => |e| self.point = e.at,
            .axis_source => |source| self.source = source,
            .axis => |e| if (e.axis == .vertical_scroll) try self.add(-@as(f64, @floatFromInt(@backingInt(e.value))) * (12.0 / 256.0), .continuous, fact.pointer_modifiers),
            .axis_discrete => |e| if (e.axis == .vertical_scroll) try self.add(-@as(f64, @floatFromInt(e.steps)) * 120, .discrete, fact.pointer_modifiers),
            .axis_value120 => |e| if (e.axis == .vertical_scroll) {
                if (e.units == 0) return error.InvalidWheelUnits;
                try self.add(-@as(f64, @floatFromInt(e.units)), .value120, fact.pointer_modifiers);
            },
            .axis_stop => |e| if (e.axis == .vertical_scroll) {
                self.stopped = true;
            },
            .pointer_frame => {
                const changed = self.source != null and self.last_source != null and self.source.? != self.last_source.?;
                const result: Batch = .{ .samples = self.samples[0..self.count], .reset_before = changed, .reset_after = self.stopped };
                if (self.stopped) self.last_source = null else if (self.source) |source| self.last_source = source;
                self.count = 0;
                self.precision = .continuous;
                self.source = null;
                self.stopped = false;
                return result;
            },
            else => {},
        }
        return null;
    }
};

const surface: wl.Surface = .{ .id = @fromBackingInt(10), .stamp = 3 };
const at: window.input.Point = .{ .x = .fromInt(84), .y = .fromInt(88) };

fn event(value: @FieldType(window.input.Event, "value")) window.input.Event {
    return .{ .surface = surface, .value = value };
}

test "high resolution scroll supersedes duplicate continuous data but retains distinct reception facts" {
    var frame: AxisFrame = .{};
    const testing = std.testing;
    try testing.expect((try frame.observe(event(.{ .pointer_enter = .{ .serial = 1, .at = at } }))) == null);
    try testing.expect((try frame.observe(event(.{ .axis = .{ .time = 1, .axis = .vertical_scroll, .value = .fromInt(-10) } }))) == null);
    var precise = event(.{ .axis_value120 = .{ .axis = .vertical_scroll, .units = -30 } });
    precise.pointer_modifiers.shift = true;
    try testing.expect((try frame.observe(precise)) == null);
    try testing.expect((try frame.observe(precise)) == null);
    const moved: window.input.Point = .{ .x = .fromInt(96), .y = .fromInt(100) };
    try testing.expect((try frame.observe(event(.{ .motion = .{ .time = 2, .at = moved } }))) == null);
    precise.pointer_modifiers = .{ .control = true };
    try testing.expect((try frame.observe(precise)) == null);
    try testing.expect((try frame.observe(event(.{ .axis = .{ .time = 2, .axis = .vertical_scroll, .value = .fromInt(-5) } }))) == null);
    try testing.expect((try frame.observe(event(.{ .axis_source = .wheel }))) == null);
    const batch = (try frame.observe(event(.pointer_frame))).?;
    try testing.expectEqual(@as(usize, 2), batch.samples.len);
    try testing.expectEqual(pointer.Scroll{ .x = 84, .y = 88, .units = 60, .mods = .{ .shift = true } }, batch.samples[0]);
    try testing.expectEqual(pointer.Scroll{ .x = 96, .y = 100, .units = 30, .mods = .{ .control = true } }, batch.samples[1]);
    try testing.expect(!batch.reset_before and !batch.reset_after);
}

test "discrete fallback, continuous stop and wrong surface retirement are explicit" {
    var frame: AxisFrame = .{};
    const testing = std.testing;
    try testing.expect((try frame.observe(event(.{ .pointer_enter = .{ .serial = 1, .at = at } }))) == null);
    try testing.expect((try frame.observe(event(.{ .axis_discrete = .{ .axis = .vertical_scroll, .steps = 2 } }))) == null);
    try testing.expect((try frame.observe(event(.{ .axis = .{ .time = 1, .axis = .vertical_scroll, .value = .fromInt(5) } }))) == null);
    try testing.expect((try frame.observe(event(.{ .axis_source = .wheel }))) == null);
    const a = (try frame.observe(event(.pointer_frame))).?;
    try testing.expectEqual(@as(f64, -240), a.samples[0].units);
    try testing.expect((try frame.observe(event(.{ .axis_source = .finger }))) == null);
    try testing.expect((try frame.observe(event(.{ .axis = .{ .time = 2, .axis = .vertical_scroll, .value = .fromInt(-5) } }))) == null);
    try testing.expect((try frame.observe(event(.{ .axis_stop = .{ .time = 3, .axis = .vertical_scroll } }))) == null);
    try testing.expect((try frame.observe(event(.{ .axis_value120 = .{ .axis = .horizontal_scroll, .units = 120 } }))) == null);
    const b = (try frame.observe(event(.pointer_frame))).?;
    try testing.expect(b.reset_before and b.reset_after);
    try testing.expectEqual(@as(usize, 1), b.samples.len);
    try testing.expectEqual(@as(f64, 60), b.samples[0].units);
    try testing.expectError(error.InvalidWheelUnits, frame.observe(event(.{ .axis_value120 = .{ .axis = .vertical_scroll, .units = 0 } })));
    var other = event(.{ .axis_value120 = .{ .axis = .vertical_scroll, .units = -120 } });
    other.surface.stamp += 1;
    try testing.expect((try frame.observe(other)) == null);
    try testing.expectEqual(@as(usize, 0), frame.count);
    try testing.expect((try frame.observe(event(.{ .axis_value120 = .{ .axis = .vertical_scroll, .units = -30 } }))) == null);
    try testing.expect((try frame.observe(event(.pointer_leave))) == null);
    try testing.expect((try frame.observe(event(.pointer_frame))) == null);
    try testing.expectEqual(@as(usize, 0), frame.count);
    try testing.expect(button(272).? == .left and button(273).? == .right and button(274).? == .middle and button(275) == null);
}
