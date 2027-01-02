//! App-owned keyboard lifecycle. The host supplies physical facts;
//! canonical VT alone encodes terminal protocol bytes.
const std = @import("std");
const VT = @import("howl_vt").Terminal;
const terminal = @import("terminal.zig");
const mappings = @import("keybindings.zig");

/// Routing ownership of one held physical key; consumed holds retain no terminal pointer.
pub const Kind = enum { none, consumed, overlay, terminal, text };
/// Press-time terminal identity and admitted alternative scalars.
pub const Identity = struct {
    key: VT.Key,
    shifted: ?u21 = null,
    alternate: ?u21 = null,

    /// An admitted printable layout scalar with optional shifted and
    /// PC-101 alternate facts. Equal alternatives are redundant.
    pub fn printable(primary: u21, shifted: ?u21, alternate: ?u21) ?Identity {
        if (!isPrintable(primary)) return null;
        return .{
            .key = VT.Key.initUnicode(primary) catch return null,
            .shifted = if (shifted) |value| if (value != primary and isPrintable(value)) value else null else null,
            .alternate = if (alternate) |value| if (value != primary and isPrintable(value)) value else null else null,
        };
    }

    fn isPrintable(value: u21) bool {
        return value >= 32 and !(value >= 127 and value <= 159) and std.unicode.utf8ValidCodepoint(value);
    }

    fn associatesText(self: Identity, mods: VT.InputModifier) bool {
        return switch (self.key) {
            .unicode => !shortcutModifiers(mods) or altText(mods),
            .named => |named| VT.isPrintableKeypadKey(named),
        };
    }

    /// Construct the borrowed semantic event for canonical VT encoding.
    pub fn event(self: Identity, mods: VT.InputModifier, action: VT.KeyAction, text: []const u8) VT.InputEvent {
        return .{ .key = .{
            .key = self.key,
            .mods = mods,
            .action = action,
            .shifted = self.shifted,
            .alternate = self.alternate,
            .text = text,
        } };
    }
};

/// Standard PC-101 printable positions, shared by Linux evdev and the
/// corresponding nonextended Win32 make scan codes.
/// No keypad, ISO-only, international, or unknown-position alternate.
pub fn pc101(code: u32) ?u21 {
    return switch (code) {
        2...10 => @intCast('1' + code - 2),
        11 => '0',
        12 => '-',
        13 => '=',
        16...25 => "qwertyuiop"[code - 16],
        26 => '[',
        27 => ']',
        30...38 => "asdfghjkl"[code - 30],
        39 => ';',
        40 => 0x27,
        41 => 0x60,
        43 => 0x5c,
        44...50 => "zxcvbnm"[code - 44],
        51 => ',',
        52 => '.',
        53 => '/',
        57 => ' ',
        else => null,
    };
}

/// Resolve the existing normalized ASCII shortcut convention.
pub fn normalizedAscii(primary_value: ?u21, shifted: ?u21, base: ?u21) ?u7 {
    const primary = primary_value orelse return null;
    // Preserve the documented number-row inversion when
    // the actual shifted level supplies that position's digit.
    if (base) |b| {
        if (b >= '0' and b <= '9' and shifted == b and primary != b) return @intCast(b);
        // Non-ASCII on a standard letter position uses the existing
        // PC-101 shortcut convention, never the terminal identity.
        if (b >= 'a' and b <= 'z' and primary >= 128) return @intCast(b);
    }
    if (primary < 32 or primary >= 127) return null;
    return @intCast(std.ascii.toLower(@intCast(primary)));
}

const Held = struct {
    kind: Kind = .none,
    target: ?*terminal.Terminal = null,
    identity: ?Identity = null,
    mods: VT.InputModifier = .{},
    platform_text: bool = false,

    fn releaseEvent(self: Held, mods: VT.InputModifier) VT.InputEvent {
        var result = self.identity.?.event(mods, .release, "");
        result.key.platform_text = self.platform_text;
        return result;
    }
};

/// Counts of known reported physical modifier identities per side.
/// Group/lock and unattributed aggregate facts remain distinct.
pub const Sides = struct {
    left_shift: u16 = 0,
    right_shift: u16 = 0,
    left_control: u16 = 0,
    right_control: u16 = 0,
    left_alt: u16 = 0,
    right_alt: u16 = 0,
    left_super: u16 = 0,
    right_super: u16 = 0,
};

/// Factual modifiers supplied by the host adapter. During synthetic
/// terminal retirement, clear only the retiring side, preserving the
/// other reported side and lock bits. Never mutate the host snapshot.
pub const ModifierState = struct {
    effective: VT.InputModifier = .{},
    sides: Sides = .{},
    // Effective contributions not attributable to a known retiring side.
    // E.g. inherited/latched aggregate facts in a Wayland focus occurrence.
    unattributed: VT.InputModifier = .{},

    fn retire(self: *ModifierState, named: VT.NamedKey) void {
        switch (named) {
            .left_shift => {
                self.sides.left_shift -|= 1;
                self.effective.shift = self.effective.shift and (self.sides.left_shift != 0 or self.sides.right_shift != 0 or self.unattributed.shift);
            },
            .right_shift => {
                self.sides.right_shift -|= 1;
                self.effective.shift = self.effective.shift and (self.sides.right_shift != 0 or self.sides.left_shift != 0 or self.unattributed.shift);
            },
            .left_control => {
                self.sides.left_control -|= 1;
                self.effective.control = self.effective.control and (self.sides.left_control != 0 or self.sides.right_control != 0 or self.unattributed.control);
            },
            .right_control => {
                self.sides.right_control -|= 1;
                self.effective.control = self.effective.control and (self.sides.right_control != 0 or self.sides.left_control != 0 or self.unattributed.control);
            },
            .left_alt => {
                self.sides.left_alt -|= 1;
                self.effective.alt = self.effective.alt and (self.sides.left_alt != 0 or self.sides.right_alt != 0 or self.unattributed.alt);
            },
            .right_alt => {
                self.sides.right_alt -|= 1;
                self.effective.alt = self.effective.alt and (self.sides.right_alt != 0 or self.sides.left_alt != 0 or self.unattributed.alt);
            },
            .left_super => {
                self.sides.left_super -|= 1;
                self.effective.super = self.effective.super and (self.sides.left_super != 0 or self.sides.right_super != 0 or self.unattributed.super);
            },
            .right_super => {
                self.sides.right_super -|= 1;
                self.effective.super = self.effective.super and (self.sides.right_super != 0 or self.sides.left_super != 0 or self.unattributed.super);
            },
            else => {},
        }
    }
};

/// Backend-neutral physical transition. Layout/legacy ASCII are
/// distinct facts; the host must not fabricate text or repeat events.
pub const Transition = struct {
    physical: u32,
    action: VT.KeyAction,
    mods: ModifierState = .{},
    named: ?VT.NamedKey = null,
    layout: ?Identity = null,
    legacy_ascii: ?u7 = null,
};

/// Keyboard routing result; terminal delivery happens synchronously through bounded admission.
pub const Route = union(enum) { handled, overlay, command: mappings.Target };

/// Shared physical key inventory covers Linux evdev and Win32 scan/extended identities.
pub const physical_key_capacity = 768;
/// One application keyboard route over the admitted physical domain.
pub const AppKeyboard = Keyboard(physical_key_capacity);

/// Complete copied physical fact; associated text borrows only this value.
/// IME field occurrence is informational, not evidence of a provider grab.
pub const Fact = struct {
    transition: Transition,
    shortcut: ?mappings.Key = null,
    text_bytes: [64]u8 = undefined,
    text_len: u8 = 0,
    compose_consumed: bool = false,
    ime_field: u64 = 0,
    repeatable: bool = false,

    /// Exact local text, distinct from provider IME transactions.
    pub fn text(self: *const Fact) []const u8 {
        return self.text_bytes[0..self.text_len];
    }
};

/// Shared-owner routing result with any unassociated local text still
/// belonging to the caller-selected application field or terminal.
pub const Delivery = struct { route: Route, text: ?[]const u8 = null };

/// Route one complete physical fact through the singular keyboard owner.
/// Immediate Wattle text never waits for an unrelated provider commit.
/// The caller applies any unassociated text through its existing policy.
pub fn routeFact(router: *AppKeyboard, fact: *const Fact, owner: ?*terminal.Terminal, command: ?mappings.Target, overlay: bool) !Delivery {
    if (fact.compose_consumed and command != null) return error.ComposeShortcut;
    const routed = try router.route(fact.transition, owner, command, overlay);
    const text = fact.text();
    const unassociated = if (text.len != 0 and !try router.commitText(text)) text else null;
    try router.flushPending();
    return .{ .route = routed, .text = unassociated };
}

/// Owns each physical key's press/repeat/release route and prevents half app chords.
pub fn Keyboard(comptime slots: usize) type {
    return struct {
        const Self = @This();
        held: [slots]Held = @splat(.{}),
        suppress_text: bool = false,
        pending_text: ?u32 = null,
        pending_repeat: bool = false,
        last_mods: ModifierState = .{},

        /// Routes one key lifecycle to its original owner, regardless of later modifier state.
        pub fn route(
            self: *Self,
            event: Transition,
            target: ?*terminal.Terminal,
            command: ?mappings.Target,
            overlay: bool,
        ) !Route {
            if (event.physical >= self.held.len) return .handled;
            // Another physical transition ends the preceding text association,
            // even if it is a modifier or the original key's release.
            try self.flushPending();
            self.last_mods = event.mods;
            const entry = &self.held[event.physical];
            if (event.action == .release) {
                const previous = entry.*;
                entry.* = .{};
                if (previous.kind == .terminal) {
                    const owner = previous.target.?;
                    const status = owner.snapshot();
                    if (status.failure == null and !status.closed)
                        try owner.submit(.{ .input = previous.releaseEvent(event.mods.effective) });
                }
                return .handled;
            }
            const named = event.named;
            const modifier = if (named) |key| VT.isModifierKey(key) else false;
            if (!modifier) self.suppress_text = false;
            if (event.action == .repeat) {
                switch (entry.kind) {
                    .consumed => {
                        self.suppress_text = true;
                        return .handled;
                    },
                    .overlay => {
                        // A held editor key must not commit text into the terminal
                        // after that editor has closed.
                        self.suppress_text = !overlay;
                        return if (overlay) .overlay else .handled;
                    },
                    .terminal => {
                        const owner = entry.target.?;
                        const status = owner.snapshot();
                        if (status.failure != null or status.closed) return .handled;
                        const mods = event.mods.effective;
                        if (entry.identity.?.associatesText(mods)) {
                            self.pending_text = event.physical;
                            entry.mods = mods;
                            self.pending_repeat = true;
                            return .handled;
                        }
                        if (!modifier) self.suppress_text = true;
                        try owner.submit(.{ .input = entry.identity.?.event(mods, .repeat, "") });
                        entry.platform_text = false;
                        return .handled;
                    },
                    .none, .text => return .handled,
                }
            }
            if (command) |owned_command| {
                entry.* = .{ .kind = .consumed };
                self.suppress_text = true;
                return .{ .command = owned_command };
            }
            if (overlay) {
                entry.* = .{ .kind = .overlay };
                return .overlay;
            }
            const owner = target orelse return .handled;
            const status = owner.snapshot();
            if (status.failure != null or status.closed) return .handled;
            const mods = event.mods.effective;
            const flags = if (status.interaction) |interaction| interaction.kitty_keyboard_flags else 0;
            const report_all = flags & 8 != 0;
            if (modifier and !report_all) return .handled;
            const identity: Identity = if (named) |key| .{ .key = .{ .named = key } } else blk: {
                const shortcut = shortcutModifiers(mods);
                const negotiated = flags & (1 | 2 | 8) != 0;
                // Local Alt text and ordinary printable keys retain the layout
                // identity even in legacy mode. Control shortcut normalization
                // remains independent of the negotiated physical identity.
                if (negotiated or !shortcut or altText(mods)) {
                    if (event.layout) |key| break :blk key;
                }
                if (shortcut and !negotiated) {
                    if (event.legacy_ascii) |scalar| {
                        if (scalar >= 0x20 and scalar < 0x7f) break :blk .{ .key = try VT.Key.initUnicode(scalar) };
                    }
                }
                entry.* = .{ .kind = .text };
                return .handled;
            };
            if (identity.associatesText(mods)) {
                entry.* = .{ .kind = .text, .target = owner, .identity = identity, .mods = mods };
                self.pending_text = event.physical;
                self.pending_repeat = false;
                return .handled;
            }
            try owner.submit(.{ .input = identity.event(mods, .press, "") });
            entry.* = .{ .kind = .terminal, .target = owner, .identity = identity, .mods = mods };
            if (!modifier) self.suppress_text = true;
            return .handled;
        }

        /// Observe an ordered host modifier update without pretending it
        /// was a new key transition. The host owns text-association fences.
        pub fn observeModifiers(self: *Self, mods: ModifierState) void {
            self.last_mods = mods;
        }

        /// Retire held terminal keys on ownership change. Keep each
        /// retired press consumed until release, so a later repeat and
        /// its text cannot cross into a newly focused terminal.
        pub fn releaseTerminal(self: *Self) !void {
            try self.flushPending();
            // Retire logical terminal holds in order without altering the host's
            // factual physical state. Preserve the other side and locked bits.
            var mods = self.last_mods;
            for (&self.held) |*entry| {
                if (entry.kind == .text) {
                    entry.* = .{ .kind = .consumed };
                    continue;
                }
                if (entry.kind != .terminal) continue;
                const previous = entry.*;
                entry.* = .{ .kind = .consumed };
                const owner = previous.target.?;
                const status = owner.snapshot();
                const identity = previous.identity.?;
                if (identity.key == .named) mods.retire(identity.key.named);
                if (status.failure == null and !status.closed)
                    try owner.submit(.{ .input = previous.releaseEvent(mods.effective) });
            }
        }

        /// A retiring editor's held keys stay consumed until release, even if another editor opens.
        pub fn retireOverlay(self: *Self) void {
            for (&self.held) |*entry| if (entry.kind == .overlay) {
                entry.* = .{ .kind = .consumed };
                self.suppress_text = true;
            };
        }

        /// Remove every pointer to a retiring pane, retaining only the
        /// consumed hold until its real release.
        pub fn forget(self: *Self, target: *terminal.Terminal) void {
            if (self.pending_text) |scan| {
                if (self.held[scan].target == target) self.beginComposition();
            }
            for (&self.held) |*entry| if (entry.target == target) {
                entry.* = .{ .kind = .consumed };
            };
        }

        /// A composition no longer identifies one physical key. Only nonempty
        /// preedit starts this fence; empty caret acknowledgments do not.
        pub fn beginComposition(self: *Self) void {
            self.pending_text = null;
            self.pending_repeat = false;
        }

        /// Close a text association at the exact host input boundary.
        /// No timer or inferred character: VT decides whether the bare key has
        /// a wire representation under its current negotiated mode.
        pub fn flushPending(self: *Self) !void {
            try self.finishPending("");
        }

        /// Attach text to its pending physical event. The worker owns the
        /// bytes before the host can retire the input fact.
        pub fn commitText(self: *Self, text: []const u8) !bool {
            if (self.consumeText()) return true;
            if (self.pending_text == null) return false;
            try self.finishPending(text);
            return true;
        }

        fn finishPending(self: *Self, text: []const u8) !void {
            const scan = self.pending_text orelse return;
            const action: VT.KeyAction = if (self.pending_repeat) .repeat else .press;
            self.beginComposition();
            const entry = &self.held[scan];
            const owner = entry.target orelse return;
            const status = owner.snapshot();
            if (status.failure != null or status.closed) return;
            if (text.len > VT.maximum_key_text_bytes) {
                // A commit beyond the physical-key text bound is still complete
                // text input. Do not truncate it or invent additional key events.
                try owner.submit(.{ .input = .{ .committed_text = text } });
                return;
            }
            var event = entry.identity.?.event(entry.mods, action, text);
            event.key.platform_text = event.key.key == .unicode and !shortcutModifiers(entry.mods);
            try owner.submit(.{ .input = event });
            entry.kind = .terminal;
            entry.platform_text = event.key.platform_text;
        }

        /// Consumes committed text belonging to an application-owned or semantic key event.
        pub fn consumeText(self: *Self) bool {
            const consumed = self.suppress_text;
            self.suppress_text = false;
            return consumed;
        }
    };
}

fn shortcutModifiers(mods: VT.InputModifier) bool {
    return mods.control or mods.alt or mods.super or mods.hyper or mods.meta;
}

fn altText(mods: VT.InputModifier) bool {
    return mods.alt and !mods.control and !mods.super and !mods.hyper and !mods.meta;
}

test "an app paste chord owns repeat and release after its modifiers change" {
    var keyboard: Keyboard(768) = .{};
    const bindings = try mappings.Bindings.init();
    const index = bindings.find(.{ .ascii = 'v' }, .{ .control = true, .shift = true }) orelse return error.BindingMissing;
    try std.testing.expectEqual(mappings.Target.paste_clipboard, mappings.definitions[index].target);
    var event: Transition = .{ .physical = 47, .action = .press, .mods = .{ .effective = .{ .control = true, .shift = true } } };
    try std.testing.expect((try keyboard.route(event, null, mappings.definitions[index].target, false)) == .command);
    try std.testing.expect(keyboard.consumeText());
    event.action = .repeat;
    try std.testing.expect((try keyboard.route(event, null, null, false)) == .handled);
    try std.testing.expect(keyboard.consumeText());
    event.action = .release;
    event.mods = .{};
    try std.testing.expect((try keyboard.route(event, null, null, false)) == .handled);
    try std.testing.expectEqual(Kind.none, keyboard.held[event.physical].kind);
    try std.testing.expect((try keyboard.route(event, null, null, false)) == .handled);
}

test "overlay and unclaimed releases cannot become terminal keys" {
    var keyboard: Keyboard(768) = .{};
    var event: Transition = .{ .physical = 63, .action = .press, .named = .f5 };
    try std.testing.expect((try keyboard.route(event, null, null, true)) == .overlay);
    event.action = .release;
    try std.testing.expect((try keyboard.route(event, null, null, false)) == .handled);
    try std.testing.expectEqual(Kind.none, keyboard.held[event.physical].kind);
    event.physical = 768;
    event.action = .press;
    try std.testing.expect((try keyboard.route(event, null, .paste_clipboard, false)) == .handled);
}

test "held overlay repeats cannot commit into a newly focused terminal" {
    var keyboard: Keyboard(768) = .{};
    var event: Transition = .{ .physical = 30, .action = .press, .layout = Identity.printable('a', 'A', 'a') };
    try std.testing.expect((try keyboard.route(event, null, null, true)) == .overlay);
    event.action = .repeat;
    for (0..3) |_| {
        try std.testing.expect((try keyboard.route(event, null, null, false)) == .handled);
        try std.testing.expect(try keyboard.commitText("a"));
    }
    event.action = .release;
    try std.testing.expect((try keyboard.route(event, null, null, false)) == .handled);
    event.action = .press;
    try std.testing.expect((try keyboard.route(event, null, null, false)) == .handled);
    try std.testing.expect(!try keyboard.commitText("new owner"));
}

test "changing overlay owners fences held Enter before the new editor opens" {
    var keyboard: Keyboard(768) = .{};
    var event: Transition = .{ .physical = 28, .action = .press, .named = .enter };
    try std.testing.expect((try keyboard.route(event, null, null, true)) == .overlay);
    keyboard.retireOverlay();
    event.action = .repeat;
    try std.testing.expect((try keyboard.route(event, null, null, true)) == .handled);
    try std.testing.expect(try keyboard.commitText("\n"));
    event.action = .release;
    try std.testing.expect((try keyboard.route(event, null, null, true)) == .handled);
    event.action = .press;
    try std.testing.expect((try keyboard.route(event, null, null, true)) == .overlay);
}

test "shared keyboard owner preserves original target, layout identity and consumed retirement across two PTYs" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const host_wake = @import("host_wake.zig");
    const fd = try host_wake.open();
    defer host_wake.close(fd);
    const Check = struct {
        fn start(io: std.Io, notify_fd: i32) !*terminal.Terminal {
            return terminal.Terminal.create(std.testing.allocator, io, std.testing.environ, .{
                .shell = "/bin/sh",
                .command = "stty raw -echo; printf '\\033[=31u\\033]0;READY\\007'; IFS= read -r value; value=$(printf '%s' \"$value\" | od -v -An -tx1 | tr -d ' \\n'); printf '\\033]0;%s\\007' \"$value\"; sleep 30",
                .rows = 4,
                .columns = 80,
                .history_rows = 8,
            }, .{
                .text = .{ .private = .{ .regular = .{ .path = .{ .primary = @import("test_fonts").primary_font, .size = .{ .pixels = 15 } } } } },
                .box_drawing = .{ .dpi_x = .{ .numerator = 96, .denominator = 1 }, .dpi_y = .{ .numerator = 96, .denominator = 1 } },
                .shape_cache = .{ .entry_capacity = 32, .scalar_capacity = 128, .glyph_capacity = 128, .max_sequence_scalars = 16 },
                .atlas = .{ .width = 256, .height = 256, .entry_capacity = 128 },
                .shaped_capacity = 128,
                .raster_bytes = 256 * 256,
            }, notify_fd, false);
        }

        fn wait(t: *terminal.Terminal, io: std.Io, expected: []const u8) !void {
            for (0..5000) |_| {
                const status = t.snapshot();
                if (status.failure) |failure| return failure;
                if (std.mem.eql(u8, status.title[0..status.title_len], expected)) return;
                try std.Io.sleep(io, .fromMilliseconds(1), .awake);
            }
            const status = t.snapshot();
            std.debug.print("shared keyboard expected {s}, received {s}\n", .{ expected, status.title[0..status.title_len] });
            return error.Timeout;
        }

        fn route(k: *Keyboard(768), t: *terminal.Terminal, e: Transition) !void {
            try std.testing.expect((try k.route(e, t, null, false)) == .handled);
        }
    };
    const a = try Check.start(threaded.io(), fd);
    defer a.destroy();
    const b = try Check.start(threaded.io(), fd);
    defer b.destroy();
    try Check.wait(a, threaded.io(), "READY");
    try Check.wait(b, threaded.io(), "READY");
    var k: Keyboard(768) = .{};
    var e: Transition = .{ .physical = 30, .action = .press, .layout = Identity.printable('a', 'A', 'a') };
    try Check.route(&k, a, e);
    try std.testing.expect(try k.commitText("a"));
    // A changed keymap and selected pane do not change the held key.
    e.action = .repeat;
    e.mods.effective.shift = true;
    e.layout = Identity.printable(0x444, 0x424, 'a');
    try Check.route(&k, b, e);
    try std.testing.expect(try k.commitText("A"));
    e.action = .release;
    e.mods = .{};
    try Check.route(&k, b, e);
    // Composition owns text without inventing a physical key identity.
    e = .{ .physical = 48, .action = .press, .layout = Identity.printable('b', 'B', 'b') };
    try Check.route(&k, a, e);
    k.beginComposition();
    try std.testing.expect(!try k.commitText("é"));
    try a.submit(.{ .input = .{ .committed_text = "é" } });
    e.action = .release;
    try Check.route(&k, a, e);
    // Hold a terminal key and both Shift sides. Latest ordered modifier
    // facts, including lock state, are used for synthetic releases.
    e = .{ .physical = 46, .action = .press, .layout = Identity.printable('c', 'C', 'c') };
    try Check.route(&k, a, e);
    try std.testing.expect(try k.commitText("c"));
    try Check.route(&k, a, .{ .physical = 42, .action = .press, .named = .left_shift, .mods = .{ .effective = .{ .shift = true }, .sides = .{ .left_shift = 1 } } });
    try Check.route(&k, a, .{ .physical = 54, .action = .press, .named = .right_shift, .mods = .{ .effective = .{ .shift = true }, .sides = .{ .left_shift = 1, .right_shift = 1 } } });
    k.observeModifiers(.{ .effective = .{ .shift = true, .caps_lock = true }, .sides = .{ .left_shift = 1, .right_shift = 1 } });
    try k.releaseTerminal();
    try std.testing.expect(k.last_mods.effective.shift and k.last_mods.effective.caps_lock);
    try std.testing.expectEqual(Kind.consumed, k.held[46].kind);
    try std.testing.expect(k.held[46].target == null);
    e.action = .repeat;
    try Check.route(&k, b, e);
    try std.testing.expect(try k.commitText("c")); // must not reach B
    e.action = .release;
    try Check.route(&k, b, e);
    try Check.route(&k, b, .{ .physical = 42, .action = .release, .named = .left_shift });
    try Check.route(&k, b, .{ .physical = 54, .action = .release, .named = .right_shift });
    // A genuinely fresh press belongs to the new terminal.
    e = .{ .physical = 46, .action = .press, .layout = Identity.printable('c', 'C', 'c') };
    try Check.route(&k, b, e);
    try std.testing.expect(try k.commitText("c"));
    e.action = .release;
    try Check.route(&k, b, e);
    // Forget a retiring owner while its text association is pending.
    e = .{ .physical = 32, .action = .press, .layout = Identity.printable('d', 'D', 'd') };
    try Check.route(&k, a, e);
    k.forget(a);
    try std.testing.expect(k.pending_text == null and k.held[32].target == null);
    e.action = .repeat;
    try Check.route(&k, b, e);
    try std.testing.expect(try k.commitText("d"));
    e.action = .release;
    try Check.route(&k, b, e);
    // A printable named keypad hold keeps its identity even if text and
    // selected target change between repeats.
    e = .{ .physical = 79, .action = .press, .named = .keypad_1, .mods = .{ .effective = .{ .num_lock = true } } };
    try Check.route(&k, b, e);
    try std.testing.expect(try k.commitText("1"));
    e.action = .repeat;
    try Check.route(&k, a, e);
    try std.testing.expect(try k.commitText("1"));
    e.action = .release;
    try Check.route(&k, a, e);
    // Alt-produced layout text retains the actual non-ASCII identity.
    e = .{ .physical = 30, .action = .press, .layout = Identity.printable(0x444, 0x424, 'a'), .legacy_ascii = 'a', .mods = .{ .effective = .{ .alt = true } } };
    try Check.route(&k, b, e);
    try std.testing.expect(try k.commitText("ф"));
    e.action = .release;
    try Check.route(&k, a, e);
    const expected_a = "\x1b[97;;97u\x1b[97:65;2:2;65u\x1b[97;1:3u\x1b[0;;233u\x1b[99;;99u" ++
        "\x1b[57441;2u\x1b[57447;2u\x1b[57441;66:3u\x1b[99:67;66:3u\x1b[57447;65:3u";
    const expected_b = "\x1b[99;;99u\x1b[99;1:3u\x1b[57400;129;49u\x1b[57400;129:2;49u\x1b[57400;129:3u" ++
        "\x1b[1092::97;3;1092u\x1b[1092::97;3:3u";
    try a.submit(.{ .input = .{ .bytes = "\n" } });
    try b.submit(.{ .input = .{ .bytes = "\n" } });
    try Check.wait(a, threaded.io(), &std.fmt.bytesToHex(expected_a, .lower));
    try Check.wait(b, threaded.io(), &std.fmt.bytesToHex(expected_b, .lower));
    try std.testing.expectEqual(Kind.none, k.held[46].kind);
}

test "synthetic modifier retirement preserves independent component and remaining physical side counts" {
    var state: ModifierState = .{
        .effective = .{ .shift = true, .control = true, .caps_lock = true },
        .sides = .{ .left_shift = 2, .right_control = 1 },
        .unattributed = .{ .control = true },
    };
    state.retire(.left_shift);
    try std.testing.expect(state.effective.shift and state.sides.left_shift == 1);
    state.retire(.left_shift);
    try std.testing.expect(!state.effective.shift);
    state.retire(.right_control);
    try std.testing.expect(state.effective.control and state.effective.caps_lock and state.sides.right_control == 0);
}

test "pending text follows live negotiation and flushes once at the input boundary" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const long_commit: [VT.maximum_key_text_bytes + 1]u8 = @splat('z');
    const long_frame = comptime blk: {
        var frame: []const u8 = "\x1b[0;;122";
        for (0..VT.maximum_key_text_bytes) |_| frame = frame ++ ":122";
        break :blk frame ++ "u";
    };
    const enhanced_bytes = "\x1b[98;;98u\x1b[98;1:3u\x1b[99u\x1b[0;;233u\x1b[99;1:3u" ++ long_frame ++ "DOWN";
    const command = try std.fmt.allocPrint(std.testing.allocator, "stty raw -echo; printf '\\033[=0u\\033]0;LEGACY\\007'; " ++
        "read_hex() {{ dd bs=1 count=\"$1\" 2>/dev/null | od -v -An -tx1 | tr -d ' \\n'; }}; " ++
        "value=$(read_hex 2); printf '\\033[=31u\\033]0;UP-%s\\007' \"$value\"; " ++
        "value=$(read_hex {d}); printf '\\033[=0u\\033]0;DOWN-%s\\007' \"$value\"; " ++
        "value=$(read_hex 5); printf '\\033[=31u\\033]0;UP2-%s\\007' \"$value\"; " ++
        "value=$(read_hex 5); printf '\\033[=0u\\033]0;DOWN2-%s\\007' \"$value\"; " ++
        "value=$(read_hex 6); printf '\\033]0;DONE-%s\\007' \"$value\"; sleep 30", .{enhanced_bytes.len});
    defer std.testing.allocator.free(command);
    const owner = try terminal.Terminal.create(std.testing.allocator, threaded.io(), std.testing.environ, .{
        .shell = "/bin/sh",
        .command = command,
        .rows = 4,
        .columns = 80,
        .history_rows = 8,
    }, .{
        .text = .{ .private = .{ .regular = .{ .path = .{ .primary = @import("test_fonts").primary_font, .size = .{ .pixels = 15 } } } } },
        .box_drawing = .{ .dpi_x = .{ .numerator = 96, .denominator = 1 }, .dpi_y = .{ .numerator = 96, .denominator = 1 } },
        .shape_cache = .{ .entry_capacity = 32, .scalar_capacity = 128, .glyph_capacity = 128, .max_sequence_scalars = 16 },
        .atlas = .{ .width = 256, .height = 256, .entry_capacity = 128 },
        .shaped_capacity = 128,
        .raster_bytes = 256 * 256,
    }, null, false);
    defer owner.destroy();
    const Check = struct {
        fn wait(t: *terminal.Terminal, io: std.Io, title: []const u8, flags: u8) !void {
            for (0..5000) |_| {
                const status = t.snapshot();
                if (status.failure) |failure| return failure;
                if (status.interaction != null and status.interaction.?.kitty_keyboard_flags == flags and
                    std.mem.eql(u8, status.title[0..status.title_len], title)) return;
                try std.Io.sleep(io, .fromMilliseconds(1), .awake);
            }
            const observed = t.snapshot();
            std.debug.print("platform text proof expected title={s} flags={d}; actual title={s} flags={?d}\n", .{
                title,
                flags,
                observed.title[0..observed.title_len],
                if (observed.interaction) |interaction| interaction.kitty_keyboard_flags else null,
            });
            return error.Timeout;
        }
        fn key(k: *Keyboard(768), t: *terminal.Terminal, code: u16, letter: u7, press: bool) !void {
            const event: Transition = .{
                .physical = code,
                .action = if (press) .press else .release,
                .layout = Identity.printable(letter, std.ascii.toUpper(letter), letter),
            };
            try std.testing.expect((try k.route(event, t, null, false)) == .handled);
        }
    };
    var keyboard: Keyboard(768) = .{};
    try Check.wait(owner, threaded.io(), "LEGACY", 0);
    try Check.key(&keyboard, owner, 30, 'a', true);
    try keyboard.flushPending();
    try keyboard.flushPending();
    try Check.key(&keyboard, owner, 30, 'a', false);
    try std.testing.expect(!owner.takeInputActivity());

    // Explicit raw markers let the child change modes while a physical
    // event is still waiting for text on the UI side.
    try Check.key(&keyboard, owner, 48, 'b', true);
    try std.testing.expect(keyboard.pending_text != null);
    try owner.submit(.{ .input = .{ .bytes = "UP" } });
    try Check.wait(owner, threaded.io(), "UP-" ++ std.fmt.bytesToHex("UP", .lower), 31);
    try std.testing.expect(try keyboard.commitText("b"));
    try Check.key(&keyboard, owner, 48, 'b', false);

    // A drained batch with no text sends exactly one bare key. A later
    // text-only event has no longer a known originating physical event.
    try Check.key(&keyboard, owner, 46, 'c', true);
    try keyboard.flushPending();
    try keyboard.flushPending();
    try std.testing.expect(!try keyboard.commitText("é"));
    try owner.submit(.{ .input = .{ .committed_text = "é" } });
    try Check.key(&keyboard, owner, 46, 'c', false);
    try Check.key(&keyboard, owner, 35, 'h', true);
    try std.testing.expect(try keyboard.commitText(&long_commit));
    try Check.key(&keyboard, owner, 35, 'h', false);

    try Check.key(&keyboard, owner, 18, 'e', true);
    try owner.submit(.{ .input = .{ .bytes = "DOWN" } });
    try Check.wait(owner, threaded.io(), "DOWN-" ++ std.fmt.bytesToHex(enhanced_bytes, .lower), 0);
    try keyboard.flushPending();
    try Check.key(&keyboard, owner, 18, 'e', false);
    try Check.key(&keyboard, owner, 33, 'f', true);
    try std.testing.expect(try keyboard.commitText("é"));
    try Check.key(&keyboard, owner, 33, 'f', false);
    try owner.submit(.{ .input = .{ .bytes = "UP2" } });
    try Check.wait(owner, threaded.io(), "UP2-" ++ std.fmt.bytesToHex("éUP2", .lower), 31);

    try Check.key(&keyboard, owner, 34, 'g', true);
    try owner.submit(.{ .input = .{ .bytes = "DOWN2" } });
    try Check.wait(owner, threaded.io(), "DOWN2-" ++ std.fmt.bytesToHex("DOWN2", .lower), 0);
    try std.testing.expect(try keyboard.commitText("界"));
    try Check.key(&keyboard, owner, 34, 'g', false);
    try owner.submit(.{ .input = .{ .bytes = "END" } });
    try Check.wait(owner, threaded.io(), "DONE-" ++ std.fmt.bytesToHex("界END", .lower), 0);
    try std.testing.expect(keyboard.pending_text == null);
    try std.testing.expectEqual(Kind.none, keyboard.held[34].kind);
}
