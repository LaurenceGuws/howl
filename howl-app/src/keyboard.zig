//! Wattle's actual delivered XKB facts to Howl's singular keyboard owner.
//! No raw Wayland serial, terminal encoding or timer.
const std = @import("std");
const window = @import("wattle_window");
const xkb = window.keysyms;
const common = @import("input.zig");
const bindings = @import("keybindings.zig");
const terminal = @import("terminal.zig");
const VT = @import("howl_vt").Terminal;

/// App-selected bounded Linux physical key domain.
pub const capacity = 768;
/// The application owns held keys across window events.
pub const Keyboard = common.Keyboard(capacity);

/// Convert only the factual conventional modifiers exposed by Window.
/// Meta/Hyper keysyms have named identities, not invented aggregate bits.
pub fn modifiers(m: window.input.Modifiers) VT.InputModifier {
    return .{ .shift = m.shift, .control = m.control, .alt = m.alt, .super = m.logo, .caps_lock = m.caps_lock, .num_lock = m.num_lock };
}

/// Explicit XKB named-key counterparts, retaining keypad provenance.
/// Unsupported symbols and unavailable distinct media identities are null.
pub fn namedKey(symbol: u32) ?VT.NamedKey {
    return switch (symbol) {
        xkb.XKB_KEY_Return, xkb.XKB_KEY_ISO_Enter => .enter,
        xkb.XKB_KEY_Tab, xkb.XKB_KEY_ISO_Left_Tab => .tab,
        xkb.XKB_KEY_BackSpace => .backspace,
        xkb.XKB_KEY_Escape => .escape,
        xkb.XKB_KEY_Up => .up,
        xkb.XKB_KEY_Down => .down,
        xkb.XKB_KEY_Left => .left,
        xkb.XKB_KEY_Right => .right,
        xkb.XKB_KEY_Insert => .insert,
        xkb.XKB_KEY_Delete => .delete,
        xkb.XKB_KEY_Home => .home,
        xkb.XKB_KEY_End => .end,
        xkb.XKB_KEY_Page_Up => .page_up,
        xkb.XKB_KEY_Page_Down => .page_down,
        xkb.XKB_KEY_Shift_L => .left_shift,
        xkb.XKB_KEY_Shift_R => .right_shift,
        xkb.XKB_KEY_Control_L => .left_control,
        xkb.XKB_KEY_Control_R => .right_control,
        xkb.XKB_KEY_Alt_L => .left_alt,
        xkb.XKB_KEY_Alt_R => .right_alt,
        xkb.XKB_KEY_Super_L => .left_super,
        xkb.XKB_KEY_Super_R => .right_super,
        xkb.XKB_KEY_Hyper_L => .left_hyper,
        xkb.XKB_KEY_Hyper_R => .right_hyper,
        xkb.XKB_KEY_Meta_L => .left_meta,
        xkb.XKB_KEY_Meta_R => .right_meta,
        xkb.XKB_KEY_Caps_Lock => .caps_lock,
        xkb.XKB_KEY_Num_Lock => .num_lock,
        xkb.XKB_KEY_Scroll_Lock => .scroll_lock,
        xkb.XKB_KEY_Print => .print_screen,
        xkb.XKB_KEY_Pause, xkb.XKB_KEY_Break => .pause,
        xkb.XKB_KEY_Menu => .menu,
        xkb.XKB_KEY_F1...xkb.XKB_KEY_F12 => @fromBackingInt(@intCast(@backingInt(VT.NamedKey.f1) + symbol - xkb.XKB_KEY_F1)),
        xkb.XKB_KEY_F13...xkb.XKB_KEY_F35 => @fromBackingInt(@intCast(@backingInt(VT.NamedKey.f13) + symbol - xkb.XKB_KEY_F13)),
        xkb.XKB_KEY_KP_0...xkb.XKB_KEY_KP_9 => @fromBackingInt(@intCast(@backingInt(VT.NamedKey.keypad_0) + symbol - xkb.XKB_KEY_KP_0)),
        xkb.XKB_KEY_KP_Decimal => .keypad_decimal,
        xkb.XKB_KEY_KP_Add => .keypad_add,
        xkb.XKB_KEY_KP_Subtract => .keypad_subtract,
        xkb.XKB_KEY_KP_Multiply => .keypad_multiply,
        xkb.XKB_KEY_KP_Divide => .keypad_divide,
        xkb.XKB_KEY_KP_Separator => .keypad_separator,
        xkb.XKB_KEY_KP_Equal => .keypad_equal,
        xkb.XKB_KEY_KP_Enter => .keypad_enter,
        xkb.XKB_KEY_KP_Left => .keypad_left,
        xkb.XKB_KEY_KP_Right => .keypad_right,
        xkb.XKB_KEY_KP_Up => .keypad_up,
        xkb.XKB_KEY_KP_Down => .keypad_down,
        xkb.XKB_KEY_KP_Page_Up => .keypad_page_up,
        xkb.XKB_KEY_KP_Page_Down => .keypad_page_down,
        xkb.XKB_KEY_KP_Home => .keypad_home,
        xkb.XKB_KEY_KP_End => .keypad_end,
        xkb.XKB_KEY_KP_Insert => .keypad_insert,
        xkb.XKB_KEY_KP_Delete => .keypad_delete,
        xkb.XKB_KEY_KP_Begin => .keypad_begin,
        xkb.XKB_KEY_XF86AudioPlay => .media_play,
        xkb.XKB_KEY_XF86AudioPause => .media_pause,
        xkb.XKB_KEY_XF86AudioStop => .media_stop,
        xkb.XKB_KEY_XF86AudioForward => .media_fast_forward,
        xkb.XKB_KEY_XF86AudioRewind => .media_rewind,
        xkb.XKB_KEY_XF86AudioNext => .media_track_next,
        xkb.XKB_KEY_XF86AudioPrev => .media_track_previous,
        xkb.XKB_KEY_XF86AudioRecord => .media_record,
        xkb.XKB_KEY_XF86AudioLowerVolume => .lower_volume,
        xkb.XKB_KEY_XF86AudioRaiseVolume => .raise_volume,
        xkb.XKB_KEY_XF86AudioMute => .mute_volume,
        xkb.XKB_KEY_ISO_Level3_Shift => .iso_level3_shift,
        xkb.XKB_KEY_ISO_Level5_Shift => .iso_level5_shift,
        else => null,
    };
}

// Linux evdev printable positions of the standard PC-101 layout.
// No keypad, ISO-only, international, or unknown-position alternate.
fn pc101(code: u32) ?u21 {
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

fn normalizedAscii(code: u32, layout: window.input.LayoutIdentity) ?u7 {
    const primary = layout.primary orelse return null;
    const base = pc101(code);
    // Preserve the documented number-row inversion when
    // the actual shifted level supplies that position's digit.
    if (base) |b| {
        if (b >= '0' and b <= '9' and layout.shifted == b and primary != b) return @intCast(b);
        // Non-ASCII on a standard letter position uses the existing
        // PC-101 shortcut convention, never the terminal identity.
        if (b >= 'a' and b <= 'z' and primary >= 128) return @intCast(b);
    }
    if (primary < 32 or primary >= 127) return null;
    return @intCast(std.ascii.toLower(@intCast(primary)));
}

/// Complete copied physical fact; associated text borrows only this value.
/// IME field occurrence is informational, not evidence of a provider grab.
pub const Fact = struct {
    transition: common.Transition,
    shortcut: ?bindings.Key = null,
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

const Side = enum(u4) { left_shift, right_shift, left_control, right_control, left_alt, right_alt, left_super, right_super };

fn sideOf(key: VT.NamedKey) ?Side {
    return switch (key) {
        .left_shift => .left_shift,
        .right_shift => .right_shift,
        .left_control => .left_control,
        .right_control => .right_control,
        .left_alt => .left_alt,
        .right_alt => .right_alt,
        .left_super => .left_super,
        .right_super => .right_super,
        else => null,
    };
}

/// Ordered modifier reconciliation for a single keyboard focus occurrence.
/// The caller drains an unresolved modifier before the next keyboard
/// transition or app ownership change, using an actual display sync
/// fence when the queue ends. Never infer a post-key lock toggle.
pub const Adapter = struct {
    held_sides: [capacity]?Side = @splat(null),
    counts: [8]u16 = @splat(0),
    state: common.ModifierState = .{},
    pending: ?Fact = null,
    sources: window.input.ModifierSources = .{},
    // Observed depression without a known side or inherited key.
    // The protocol cannot attribute arbitrary external/custom actions.
    unknown_depressed: window.input.CoreModifiers = .{},

    /// True until the ordered mask or an explicit no-change fence arrives.
    pub fn needsFence(self: *const Adapter) bool {
        return self.pending != null;
    }

    fn sides(self: *const Adapter) common.Sides {
        return .{
            .left_shift = self.counts[0],
            .right_shift = self.counts[1],
            .left_control = self.counts[2],
            .right_control = self.counts[3],
            .left_alt = self.counts[4],
            .right_alt = self.counts[5],
            .left_super = self.counts[6],
            .right_super = self.counts[7],
        };
    }

    fn admitSources(value: window.input.Modifiers) !window.input.ModifierSources {
        const sources = value.sources orelse return error.ExtendedKeyboardRequired;
        if (sources.inherited_down > capacity) return error.PhysicalKeyLimit;
        return sources;
    }

    fn updateMasks(self: *Adapter, value: window.input.Modifiers) !void {
        self.sources = try admitSources(value);
        self.state.effective = modifiers(value);
        self.reconcileSides();
    }

    // Non-depressed components are exact independent contributions.
    // Inherited key count is exact, but its causal mask bits are not:
    // conservatively preserve depression while any inherited hold exists.
    // Only genuinely unaccounted depression remains sticky until cleared.
    fn unattributed(depressed: bool, latched: bool, locked: bool, inherited: bool, known: bool, previous: bool) struct { external: bool, preserve: bool } {
        const external = depressed and (previous or (!inherited and !known));
        return .{ .external = external, .preserve = latched or locked or (depressed and (inherited or external)) };
    }

    fn reconcileSides(self: *Adapter) void {
        self.state.sides = self.sides();
        const s = self.state.sides;
        const m = self.state.effective;
        const d = self.sources.depressed;
        const l = self.sources.latched;
        const k = self.sources.locked;
        const inherited = self.sources.inherited_down != 0;
        const shift = unattributed(d.shift, l.shift, k.shift, inherited, s.left_shift != 0 or s.right_shift != 0, self.unknown_depressed.shift);
        const control = unattributed(d.control, l.control, k.control, inherited, s.left_control != 0 or s.right_control != 0, self.unknown_depressed.control);
        const alt = unattributed(d.alt, l.alt, k.alt, inherited, s.left_alt != 0 or s.right_alt != 0, self.unknown_depressed.alt);
        const logo = unattributed(d.logo, l.logo, k.logo, inherited, s.left_super != 0 or s.right_super != 0, self.unknown_depressed.logo);
        self.unknown_depressed = .{ .shift = shift.external, .control = control.external, .alt = alt.external, .logo = logo.external };
        self.state.unattributed = .{ .shift = shift.preserve and m.shift, .control = control.preserve and m.control, .alt = alt.preserve and m.alt, .super = logo.preserve and m.super };
    }

    /// Latest aggregate and known delivered sides for logical retirement.
    pub fn modifierState(self: *const Adapter) common.ModifierState {
        return self.state;
    }

    /// Retire an ordered keyboard leave/capability/map boundary.
    /// Resolve any older pending modifier against its old masks first.
    /// Window suppresses ordinary releases/repeats of inherited keys, so
    /// no old route or text-suppression state survives the new occurrence.
    pub fn retireOccurrence(self: *Adapter, router: *Keyboard) !void {
        if (self.pending != null) return error.PendingModifier;
        router.observeModifiers(self.state);
        try router.releaseTerminal();
        router.* = .{};
        self.* = .{};
    }

    /// Adopt a new map's snapshot only after retiring old routes. The
    /// old logically down keys are now inherited, never synthesized.
    pub fn replaceMap(self: *Adapter, router: *Keyboard, value: window.input.Modifiers) !void {
        const sources = try admitSources(value);
        try self.retireOccurrence(router);
        self.sources = sources;
        self.state.effective = modifiers(value);
        self.reconcileSides();
        router.observeModifiers(self.state);
    }

    /// An inherited release changes provenance, not the physical route
    /// owner. It is not a compositor mask update and cannot resolve an
    /// older staged modifier. The caller drains the older fact first.
    pub fn inheritedRelease(self: *Adapter, value: window.input.Modifiers) !void {
        if (self.pending != null) return error.PendingModifier;
        try self.updateMasks(value);
    }

    /// Resolve an ordered actual mask update. A pending key receives the
    /// new post-transition facts, otherwise this is a mask-only update.
    pub fn observe(self: *Adapter, value: window.input.Modifiers) !?Fact {
        try self.updateMasks(value);
        return self.finishFence();
    }

    /// Consume one pending modifier at a proven no-update boundary.
    /// A mere currently empty receive queue is not such a boundary.
    pub fn finishFence(self: *Adapter) ?Fact {
        var fact = self.pending orelse return null;
        self.pending = null;
        self.reconcileSides();
        fact.transition.mods = self.state;
        return fact;
    }

    /// Translate one delivered key. A modifier transition is staged
    /// until the following mask or explicit fence. Other keys return
    /// immediately. No request, allocation, or hidden timer.
    pub fn key(self: *Adapter, k: *const window.input.Key) !?Fact {
        if (self.pending != null) return error.PendingModifier;
        if (k.code >= capacity) return error.PhysicalKeyLimit;
        if (k.repeated and !k.pressed) return error.InvalidRepeat;
        const layout = k.layout orelse return error.ExtendedKeyboardRequired;
        if (k.text_len > k.text.len or !std.unicode.utf8ValidateSlice(k.utf8()) or (!k.pressed and k.text_len != 0)) return error.InvalidKeyText;
        const action: VT.KeyAction = if (!k.pressed) .release else if (k.repeated) .repeat else .press;
        const named = if (k.compose_consumed) null else namedKey(k.symbol);
        const previous_side = self.held_sides[k.code];
        if (action == .press and previous_side != null) return error.DuplicateModifierPress;
        // The reported key snapshot precedes its modifier transition.
        try self.updateMasks(k.modifiers);
        if (action == .press) {
            if (named) |n| if (sideOf(n)) |side| {
                self.held_sides[k.code] = side;
                self.counts[@backingInt(side)] += 1;
            };
        } else if (action == .release) {
            if (previous_side) |side| {
                self.held_sides[k.code] = null;
                self.counts[@backingInt(side)] -= 1;
            }
        }
        self.state.sides = self.sides();
        const ascii = if (named == null and !k.compose_consumed) normalizedAscii(k.code, layout) else null;
        const fact: Fact = .{
            .transition = .{
                .physical = k.code,
                .action = action,
                .mods = self.state,
                .named = named,
                .layout = if (named == null and !k.compose_consumed) if (layout.primary) |cp| common.Identity.printable(cp, layout.shifted, pc101(k.code)) else null else null,
                .legacy_ascii = ascii,
            },
            .shortcut = if (named) |n| .{ .named = n } else if (ascii) |cp| .{ .ascii = cp } else null,
            .text_bytes = k.text,
            .text_len = k.text_len,
            .compose_consumed = k.compose_consumed,
            .ime_field = k.ime_field,
            .repeatable = k.repeatable and !k.compose_consumed,
        };
        if (action != .repeat and (previous_side != null or (named != null and VT.isModifierKey(named.?)))) {
            self.pending = fact;
            return null;
        }
        return fact;
    }
};

/// Shared-owner routing result with any unassociated local text still
/// belonging to the caller-selected application field or terminal.
pub const Delivery = struct { route: common.Route, text: ?[]const u8 = null };

/// Route one complete physical fact through the singular keyboard owner.
/// Immediate Wattle text never waits for an unrelated provider commit.
/// The caller applies any unassociated text through its existing policy.
pub fn route(router: *Keyboard, fact: *const Fact, owner: ?*terminal.Terminal, command: ?bindings.Target, overlay: bool) !Delivery {
    if (fact.compose_consumed and command != null) return error.ComposeShortcut;
    const routed = try router.route(fact.transition, owner, command, overlay);
    const text = fact.text();
    const unassociated = if (text.len != 0 and !try router.commitText(text)) text else null;
    try router.flushPending();
    return .{ .route = routed, .text = unassociated };
}

fn fixtureMasks(value: window.input.Modifiers) window.input.Modifiers {
    var result = value;
    if (result.sources == null) result.sources = .{ .depressed = .{
        .shift = value.shift,
        .control = value.control,
        .alt = value.alt,
        .logo = value.logo,
    } };
    return result;
}

fn keyFact(code: u32, symbol: u32, pressed: bool, m: window.input.Modifiers, identity: window.input.LayoutIdentity, bytes: []const u8) window.input.Key {
    var result: window.input.Key = .{ .code = code, .symbol = symbol, .serial = 1, .time = 1, .pressed = pressed, .repeatable = true, .modifiers = fixtureMasks(m), .layout = identity };
    @memcpy(result.text[0..bytes.len], bytes);
    result.text_len = @intCast(bytes.len);
    return result;
}

const no_layout: window.input.LayoutIdentity = .{ .current = null, .primary = null, .shifted = null };

test "explicit XKB functional repertoire includes extended keys and preserves keypad distinction" {
    for (0..35) |i| {
        const expected: VT.NamedKey = if (i < 12) @fromBackingInt(@intCast(@backingInt(VT.NamedKey.f1) + i)) else @fromBackingInt(@intCast(@backingInt(VT.NamedKey.f13) + i - 12));
        try std.testing.expectEqual(@as(?VT.NamedKey, expected), namedKey(@intCast(xkb.XKB_KEY_F1 + i)));
    }
    for (0..10) |i| {
        const expected: VT.NamedKey = @fromBackingInt(@intCast(@backingInt(VT.NamedKey.keypad_0) + i));
        try std.testing.expectEqual(@as(?VT.NamedKey, expected), namedKey(@intCast(xkb.XKB_KEY_KP_0 + i)));
    }
    const cases = [_]struct { symbol: u32, named: VT.NamedKey }{
        .{ .symbol = xkb.XKB_KEY_KP_End, .named = .keypad_end },
        .{ .symbol = xkb.XKB_KEY_End, .named = .end },
        .{ .symbol = xkb.XKB_KEY_KP_Begin, .named = .keypad_begin },
        .{ .symbol = xkb.XKB_KEY_ISO_Left_Tab, .named = .tab },
        .{ .symbol = xkb.XKB_KEY_Meta_R, .named = .right_meta },
        .{ .symbol = xkb.XKB_KEY_Hyper_L, .named = .left_hyper },
        .{ .symbol = xkb.XKB_KEY_ISO_Level5_Shift, .named = .iso_level5_shift },
        .{ .symbol = xkb.XKB_KEY_XF86AudioPlay, .named = .media_play },
        .{ .symbol = xkb.XKB_KEY_XF86AudioRewind, .named = .media_rewind },
        .{ .symbol = xkb.XKB_KEY_XF86AudioPause, .named = .media_pause },
        .{ .symbol = xkb.XKB_KEY_XF86AudioMute, .named = .mute_volume },
    };
    for (cases) |c| try std.testing.expectEqual(@as(?VT.NamedKey, c.named), namedKey(c.symbol));
    try std.testing.expect(namedKey('1') == null and namedKey(xkb.XKB_KEY_dead_acute) == null and namedKey(0xffffffff) == null);
}

test "layout identity, normalized shortcuts and exact text remain distinct" {
    var adapter: Adapter = .{};
    const rus = (try adapter.key(&keyFact(30, xkb.XKB_KEY_Cyrillic_EF, true, .{ .shift = true }, .{ .current = 0x424, .primary = 0x444, .shifted = 0x424 }, "Ф"))).?;
    try std.testing.expectEqual(@as(u21, 0x444), rus.transition.layout.?.key.unicode.value);
    try std.testing.expectEqual(@as(?u21, 0x424), rus.transition.layout.?.shifted);
    try std.testing.expectEqual(@as(?u21, 'a'), rus.transition.layout.?.alternate);
    try std.testing.expectEqual(bindings.Key{ .ascii = 'a' }, rus.shortcut.?);
    try std.testing.expectEqualStrings("Ф", rus.text());
    const french = (try adapter.key(&keyFact(2, xkb.XKB_KEY_ampersand, true, .{}, .{ .current = '&', .primary = '&', .shifted = '1' }, "&"))).?;
    try std.testing.expectEqual(@as(u21, '&'), french.transition.layout.?.key.unicode.value);
    try std.testing.expectEqual(@as(?u21, '1'), french.transition.layout.?.alternate);
    try std.testing.expectEqual(@as(?u7, '1'), french.transition.legacy_ascii);
    const iso = (try adapter.key(&keyFact(86, '<', true, .{}, .{ .current = '<', .primary = '<', .shifted = '>' }, "<"))).?;
    try std.testing.expect(iso.transition.layout.?.alternate == null);
    const keypad = (try adapter.key(&keyFact(79, xkb.XKB_KEY_KP_1, true, .{ .num_lock = true }, .{ .current = '1', .primary = null, .shifted = null }, "1"))).?;
    try std.testing.expectEqual(@as(?VT.NamedKey, .keypad_1), keypad.transition.named);
    try std.testing.expect(keypad.transition.layout == null);
    try std.testing.expectEqual(bindings.Key{ .named = .keypad_1 }, keypad.shortcut.?);
}

test "physical modifier updates resolve in wire order without fabricating toggles or another side" {
    var a: Adapter = .{};
    try std.testing.expect((try a.key(&keyFact(42, xkb.XKB_KEY_Shift_L, true, .{}, no_layout, ""))) == null);
    try std.testing.expect(a.needsFence());
    try std.testing.expectError(error.PendingModifier, a.key(&keyFact(30, 'a', true, .{}, no_layout, "")));
    var router: Keyboard = .{};
    try std.testing.expectError(error.PendingModifier, a.retireOccurrence(&router));
    const left = (try a.observe(fixtureMasks(.{ .shift = true }))).?;
    try std.testing.expect(left.transition.mods.effective.shift and left.transition.mods.sides.left_shift != 0);
    try std.testing.expect(left.transition.mods.sides.right_shift == 0);
    try std.testing.expect((try a.key(&keyFact(54, xkb.XKB_KEY_Shift_R, true, .{ .shift = true }, no_layout, ""))) == null);
    const right = a.finishFence().?;
    try std.testing.expect(right.transition.mods.effective.shift and right.transition.mods.sides.left_shift != 0 and right.transition.mods.sides.right_shift != 0);
    try std.testing.expect((try a.key(&keyFact(42, xkb.XKB_KEY_Shift_L, false, .{ .shift = true }, no_layout, ""))) == null);
    const release = a.finishFence().?;
    try std.testing.expect(release.transition.mods.sides.left_shift == 0 and release.transition.mods.sides.right_shift != 0 and release.transition.mods.effective.shift);
    try std.testing.expect((try a.key(&keyFact(54, xkb.XKB_KEY_Shift_R, false, .{ .shift = true }, no_layout, ""))) == null);
    const last = (try a.observe(fixtureMasks(.{}))).?;
    try std.testing.expect(!last.transition.mods.effective.shift and last.transition.mods.sides.right_shift == 0);
    try std.testing.expect((try a.key(&keyFact(58, xkb.XKB_KEY_Caps_Lock, true, .{}, no_layout, ""))) == null);
    const lock = (try a.observe(fixtureMasks(.{ .caps_lock = true }))).?;
    try std.testing.expect(lock.transition.mods.effective.caps_lock);
    try std.testing.expect((try a.key(&keyFact(58, xkb.XKB_KEY_Caps_Lock, false, .{ .caps_lock = true }, no_layout, ""))) == null);
    try std.testing.expect(a.finishFence().?.transition.mods.effective.caps_lock);
    try a.retireOccurrence(&router);
    try std.testing.expect((try a.observe(fixtureMasks(.{ .control = true }))) == null);
    try std.testing.expect(a.modifierState().unattributed.control);
    try std.testing.expect((try a.key(&keyFact(97, xkb.XKB_KEY_Control_R, true, .{ .control = true }, no_layout, ""))) == null);
    const inherited = a.finishFence().?;
    try std.testing.expect(inherited.transition.mods.unattributed.control and inherited.transition.mods.sides.right_control != 0);
}

test "local compose results have no invented physical identity and stale modifier facts refuse" {
    var a: Adapter = .{};
    var key = keyFact(30, 'a', true, .{}, .{ .current = 'a', .primary = 'a', .shifted = 'A' }, "á");
    key.compose_consumed = true;
    key.ime_field = 19;
    const fact = (try a.key(&key)).?;
    try std.testing.expect(fact.compose_consumed and !fact.repeatable and fact.ime_field == 19);
    try std.testing.expect(fact.shortcut == null and fact.transition.layout == null and fact.transition.named == null);
    var router: Keyboard = .{};
    const output = try route(&router, &fact, null, null, true);
    try std.testing.expect(output.route == .overlay);
    try std.testing.expectEqualStrings("á", output.text.?);
    try std.testing.expectError(error.ComposeShortcut, route(&router, &fact, null, .paste_clipboard, true));
    key.layout = null;
    try std.testing.expectError(error.ExtendedKeyboardRequired, a.key(&key));
    key.layout = no_layout;
    key.code = capacity;
    try std.testing.expectError(error.PhysicalKeyLimit, a.key(&key));
}

test {
    std.testing.refAllDecls(@import("ime.zig"));
}

test "exact latch and lock components cease preserving a retired side once independently cleared" {
    var a: Adapter = .{};
    var router: Keyboard = .{};
    try std.testing.expect((try a.key(&keyFact(42, xkb.XKB_KEY_Shift_L, true, .{}, no_layout, ""))) == null);
    const physical = (try a.observe(.{ .shift = true, .sources = .{ .depressed = .{ .shift = true } } })).?;
    try std.testing.expect(!physical.transition.mods.unattributed.shift);
    // A separately latched bit overlaps a known delivered physical side.
    try std.testing.expect((try a.observe(.{ .shift = true, .sources = .{ .depressed = .{ .shift = true }, .latched = .{ .shift = true } } })) == null);
    try std.testing.expect(a.modifierState().unattributed.shift);
    // It can clear without changing the effective bit.
    try std.testing.expect((try a.observe(.{ .shift = true, .sources = .{ .depressed = .{ .shift = true } } })) == null);
    try std.testing.expect(!a.modifierState().unattributed.shift);
    try std.testing.expect((try a.observe(.{ .shift = true, .sources = .{ .depressed = .{ .shift = true }, .locked = .{ .shift = true } } })) == null);
    try std.testing.expect(a.modifierState().unattributed.shift);
    try std.testing.expect((try a.observe(.{ .shift = true, .sources = .{ .depressed = .{ .shift = true } } })) == null);
    try std.testing.expect(!a.modifierState().unattributed.shift);
    try a.retireOccurrence(&router);
    try std.testing.expectEqual(common.ModifierState{}, a.modifierState());
}

test "inherited release clears conservative attribution even if effective mask stays active" {
    var a: Adapter = .{};
    const inherited: window.input.Modifiers = .{ .control = true, .sources = .{ .depressed = .{ .control = true }, .inherited_down = 1 } };
    try std.testing.expect((try a.observe(inherited)) == null);
    try std.testing.expect(a.modifierState().unattributed.control);
    try std.testing.expect((try a.key(&keyFact(97, xkb.XKB_KEY_Control_R, true, inherited, no_layout, ""))) == null);
    const press = a.finishFence().?;
    try std.testing.expect(press.transition.mods.sides.right_control == 1 and press.transition.mods.unattributed.control);
    var after = inherited;
    after.sources.?.inherited_down = 0;
    try a.inheritedRelease(after);
    try std.testing.expect(!a.modifierState().unattributed.control);
    try std.testing.expect(a.modifierState().effective.control);
    // An external depression with no inherited or known side is still
    // genuinely unaccounted. Do not pretend an observed component alone
    // identifies its source.
    var b: Adapter = .{};
    try std.testing.expect((try b.observe(after)) == null);
    try std.testing.expect((try b.key(&keyFact(97, xkb.XKB_KEY_Control_R, true, after, no_layout, ""))) == null);
    try std.testing.expect(b.finishFence().?.transition.mods.unattributed.control);
    try std.testing.expect((try b.observe(.{ .control = true, .sources = .{ .latched = .{ .control = true } } })) == null);
    try std.testing.expect((try b.observe(after)) == null);
    try std.testing.expect(!b.modifierState().unattributed.control);
}

test "ordered lifecycle boundary removes every old common route without manufacturing inherited presses" {
    var a: Adapter = .{};
    var router: Keyboard = .{};
    const key = (try a.key(&keyFact(30, 'a', true, .{}, .{ .current = 'a', .primary = 'a', .shifted = 'A' }, "a"))).?;
    try std.testing.expect((try route(&router, &key, null, null, true)).route == .overlay);
    const mapped: window.input.Modifiers = .{ .shift = true, .sources = .{ .depressed = .{ .shift = true }, .inherited_down = 2 } };
    try a.replaceMap(&router, mapped);
    try std.testing.expectEqual(common.Kind.none, router.held[30].kind);
    try std.testing.expect(router.pending_text == null and !router.suppress_text);
    try std.testing.expect(a.modifierState().effective.shift and a.modifierState().unattributed.shift);
    try std.testing.expectEqual(common.Sides{}, a.modifierState().sides);
    try std.testing.expectError(error.ExtendedKeyboardRequired, a.observe(.{}));
    try std.testing.expectError(error.ExtendedKeyboardRequired, a.replaceMap(&router, .{}));
    try std.testing.expect(a.modifierState().effective.shift);
    try a.retireOccurrence(&router);
    try std.testing.expectEqual(common.ModifierState{}, a.modifierState());
    try std.testing.expectEqual(common.ModifierState{}, router.last_mods);
}

test {
    std.testing.refAllDecls(@import("axis.zig"));
}

test "PC101 base identity is confined to standard printable positions" {
    const rows = .{ .{ 2, "1234567890-=" }, .{ 16, "qwertyuiop[]" }, .{ 30, "asdfghjkl;'" }, .{ 41, "\x60" }, .{ 43, "\\zxcvbnm,./" }, .{ 57, " " } };
    var expected: [capacity]?u21 = @splat(null);
    inline for (rows) |row| {
        for (row[1], row[0]..) |cp, code| expected[code] = cp;
    }
    for (expected, 0..) |cp, code| try std.testing.expectEqual(cp, pc101(@intCast(code)));
}
