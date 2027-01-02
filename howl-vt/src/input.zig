//! Typed terminal input events and mode-directed byte encoders.

const std = @import("std");

// Caller-to-child input encoding.

/// Caller-owned fixed storage for nonallocating input encodings.
pub const Scratch = struct {
    buf: [512]u8 = undefined,
};

/// Immutable framing for one paste, captured before its first byte is admitted.
/// Payload validation and clipboard policy remain the embedder's responsibility.
pub const PasteFraming = struct {
    bracketed: bool,

    /// Prefix before the first payload byte (also used for an empty paste).
    pub fn prefix(self: PasteFraming) []const u8 {
        return if (self.bracketed) "\x1b[200~" else "";
    }

    /// Suffix after the final admitted byte, including cancellation after a prefix.
    pub fn suffix(self: PasteFraming) []const u8 {
        return if (self.bracketed) "\x1b[201~" else "";
    }
};

/// Reports paste length overflow or allocation failure.
pub const PasteError = error{ LengthOverflow, OutOfMemory };

/// Encode borrowed paste text for the active bracketed-paste mode.
///
/// Plain paste returns a borrowed view of `text` without allocating. Bracketed
/// paste allocates one caller-owned result containing the fixed CSI 200/201
/// pair. Encoded-length overflow is distinct from allocator exhaustion. The
/// caller must call `Encoded.deinit` once for either successful result.
pub fn encodePaste(bracketed_paste: bool, allocator: std.mem.Allocator, text: []const u8) PasteError!Encoded {
    const framing: PasteFraming = .{ .bracketed = bracketed_paste };
    const start = framing.prefix();
    const end = framing.suffix();
    if (start.len == 0 and end.len == 0) return .{ .bytes = text };

    const encoded_len = try bracketedPasteLength(text.len);
    const out = try allocator.alloc(u8, encoded_len);
    std.debug.assert(out.len == encoded_len);
    @memcpy(out[0..start.len], start);
    @memcpy(out[start.len .. start.len + text.len], text);
    @memcpy(out[start.len + text.len ..], end);
    return .{ .allocator = allocator, .bytes = out };
}

fn bracketedPasteLength(text_len: usize) error{LengthOverflow}!usize {
    const framing: PasteFraming = .{ .bracketed = true };
    const with_start = std.math.add(usize, framing.prefix().len, text_len) catch return error.LengthOverflow;
    return std.math.add(usize, with_start, framing.suffix().len) catch return error.LengthOverflow;
}

/// Copy fixed protocol bytes into caller scratch storage.
///
/// The returned slice borrows `scratch` until its next use.
pub fn writeScratch(scratch: *Scratch, bytes: []const u8) []const u8 {
    std.debug.assert(bytes.len <= scratch.buf.len);
    @memcpy(scratch.buf[0..bytes.len], bytes);
    return scratch.buf[0..bytes.len];
}

test "bracketed paste length reports arithmetic overflow" {
    try std.testing.expectEqual(@as(usize, 15), try bracketedPasteLength(3));
    try std.testing.expectError(error.LengthOverflow, bracketedPasteLength(std.math.maxInt(usize)));
}

/// Holds encoded bytes that either borrow caller scratch or own one allocation.
pub const Encoded = struct {
    allocator: ?std.mem.Allocator = null,
    bytes: []const u8 = "",

    /// Release owned bytes, or only clear a borrowed result.
    ///
    /// Every successful input encoding result accepts one call. The value is
    /// reset afterward so it retains neither ownership nor a borrowed slice.
    pub fn deinit(self: *Encoded) void {
        if (self.allocator) |allocator| allocator.free(self.bytes);
        self.* = .{};
    }
};

test "encoded owner deinit releases owned buffer" {
    const allocator = std.testing.allocator;
    const bytes = try allocator.dupe(u8, "payload");
    var encoded: Encoded = .{ .allocator = allocator, .bytes = bytes };

    encoded.deinit();

    try std.testing.expectEqual(@as(?std.mem.Allocator, null), encoded.allocator);
    try std.testing.expectEqualStrings("", encoded.bytes);
}

test "paste encoding distinguishes borrowed and owned results" {
    const text = "paste";
    var no_storage: [0]u8 = .{};
    var fixed = std.heap.FixedBufferAllocator.init(&no_storage);

    var plain = try encodePaste(false, fixed.allocator(), text);
    try std.testing.expectEqualStrings(text, plain.bytes);
    try std.testing.expectEqual(text.ptr, plain.bytes.ptr);
    try std.testing.expectEqual(@as(?std.mem.Allocator, null), plain.allocator);
    plain.deinit();
    try std.testing.expectEqualStrings("", plain.bytes);

    try std.testing.expectError(error.OutOfMemory, encodePaste(true, fixed.allocator(), text));

    var bracketed = try encodePaste(true, std.testing.allocator, text);
    try std.testing.expectEqualStrings("\x1b[200~paste\x1b[201~", bracketed.bytes);
    try std.testing.expect(bracketed.allocator != null);
    bracketed.deinit();
    try std.testing.expectEqualStrings("", bracketed.bytes);
    try std.testing.expectEqual(@as(?std.mem.Allocator, null), bracketed.allocator);
}

/// Physical key event with typed identity, modifiers and borrowed text.
pub const KeyEvent = struct {
    key: InputKey,
    mods: Modifier = .{},
    action: Action = .press,
    shifted: ?u21 = null,
    alternate: ?u21 = null,
    /// Borrows the exact bytes used only by legacy terminal encoding.
    legacy_text: []const u8 = "",
    /// Borrows committed text for this press/repeat until encoding returns.
    text: []const u8 = "",
    /// The platform, not the key identity, supplies legacy text. A missing
    /// commit never fabricates a character; report-all still reports the key.
    platform_text: bool = false,
};

/// Identifies caller focus gained or lost for terminal focus reporting.
pub const FocusEvent = enum {
    in,
    out,
};

/// Caller input borrowed by one terminal encoding call.
///
/// Raw bytes bypass keyboard encoding; committed text has no known physical
/// key identity and follows negotiated keyboard modes. All borrowed slices
/// must remain valid until Terminal.encodeInput returns.
pub const Event = union(enum) {
    bytes: []const u8,
    committed_text: []const u8,
    key: KeyEvent,
    mouse: MouseEvent,
    focus: FocusEvent,
    paste: []const u8,
};

test "event owner exposes input union tags" {
    const key_event: Event = .{ .key = .{ .key = .{ .named = .enter } } };
    const focus_event: Event = .{ .focus = .in };

    try std.testing.expectEqual(@as(std.meta.Tag(Event), .key), std.meta.activeTag(key_event));
    try std.testing.expectEqual(@as(std.meta.Tag(Event), .focus), std.meta.activeTag(focus_event));
}

/// Named physical key whose terminal identity is distinct from Unicode text.
pub const KeyName = enum {
    enter,
    tab,
    backspace,
    escape,
    up,
    down,
    left,
    right,
    insert,
    delete,
    home,
    end,
    page_up,
    page_down,
    left_shift,
    right_shift,
    left_control,
    right_control,
    left_alt,
    right_alt,
    left_super,
    right_super,
    left_hyper,
    right_hyper,
    left_meta,
    right_meta,
    caps_lock,
    num_lock,
    f1,
    f2,
    f3,
    f4,
    f5,
    f6,
    f7,
    f8,
    f9,
    f10,
    f11,
    f12,
    keypad_0,
    keypad_1,
    keypad_2,
    keypad_3,
    keypad_4,
    keypad_5,
    keypad_6,
    keypad_7,
    keypad_8,
    keypad_9,
    keypad_decimal,
    keypad_add,
    keypad_subtract,
    keypad_multiply,
    keypad_divide,
    keypad_separator,
    keypad_equal,
    keypad_enter,
    scroll_lock,
    print_screen,
    pause,
    menu,
    f13,
    f14,
    f15,
    f16,
    f17,
    f18,
    f19,
    f20,
    f21,
    f22,
    f23,
    f24,
    f25,
    f26,
    f27,
    f28,
    f29,
    f30,
    f31,
    f32,
    f33,
    f34,
    f35,
    keypad_left,
    keypad_right,
    keypad_up,
    keypad_down,
    keypad_page_up,
    keypad_page_down,
    keypad_home,
    keypad_end,
    keypad_insert,
    keypad_delete,
    keypad_begin,
    media_play,
    media_pause,
    media_play_pause,
    media_reverse,
    media_stop,
    media_fast_forward,
    media_rewind,
    media_track_next,
    media_track_previous,
    media_record,
    lower_volume,
    raise_volume,
    mute_volume,
    iso_level3_shift,
    iso_level5_shift,
};

/// Valid Unicode scalar produced by one physical key event.
const UnicodeScalar = struct {
    value: u21,

    /// Validate one scalar before it enters terminal keyboard encoding.
    ///
    /// Surrogate halves and values outside Unicode's scalar range are rejected.
    fn init(value: u21) error{InvalidUnicodeScalar}!UnicodeScalar {
        if (!std.unicode.utf8ValidCodepoint(value)) return error.InvalidUnicodeScalar;
        return .{ .value = value };
    }
};

/// Physical key identity consumed by terminal keyboard protocols.
pub const InputKey = union(enum) {
    named: KeyName,
    unicode: UnicodeScalar,

    /// Construct a Unicode key, rejecting non-scalar values.
    pub fn initUnicode(value: u21) error{InvalidUnicodeScalar}!InputKey {
        return .{ .unicode = try UnicodeScalar.init(value) };
    }
};

/// Identifies one physical key transition for Kitty event reporting.
pub const Action = enum(u2) { press = 1, repeat = 2, release = 3 };

/// Bounds committed key text accepted by one physical key event.
pub const max_text_bytes: u8 = 64;

/// Bounds one committed text event independently of physical key metadata.
pub const max_committed_text_bytes = 64 * 1024;

/// Complete modifier state accepted by terminal keyboard and mouse protocols.
///
/// The packed representation has no spare bits, so every value is valid.
pub const Modifier = packed struct(u8) {
    shift: bool = false,
    alt: bool = false,
    control: bool = false,
    super: bool = false,
    hyper: bool = false,
    meta: bool = false,
    caps_lock: bool = false,
    num_lock: bool = false,

    fn protocolBits(self: Modifier) u8 {
        return @bitCast(self);
    }

    fn protocolParameter(self: Modifier) u16 {
        return 1 + @as(u16, self.protocolBits());
    }

    fn none(self: Modifier) bool {
        return self.protocolBits() == 0;
    }

    fn legacy(self: Modifier) Modifier {
        return .{ .shift = self.shift, .alt = self.alt, .control = self.control };
    }
};

const max_encoded_len: usize = 32;
// One-byte UTF-8 scalars maximize decimal text bytes: three digits plus one
// separator per source byte. The remaining fields use their exact maxima.
const max_associated_encoded_bytes: usize = @as(usize, max_text_bytes) * 4;
/// Bounds one complete Kitty key encoding under the 64-byte text limit.
pub const max_kitty_encoded_bytes: usize = 2 + 7 + 1 + 7 + 1 + 7 +
    1 + 3 + 1 + 1 + max_associated_encoded_bytes + 1;

/// Encode one caller key for the active terminal keyboard modes.
pub fn encodeKey(
    buf: []u8,
    key: InputKey,
    mod: Modifier,
    application_cursor_keys: bool,
    application_keypad: bool,
    modify_other_keys: i8,
    format_other_keys: u16,
    kitty_keyboard_flags: u8,
) []const u8 {
    const report_all = kitty_keyboard_flags & 8 != 0;
    const disambiguate = kitty_keyboard_flags & 1 != 0;
    if (report_all) return encodeKittyKey(buf, key, mod);
    if (disambiguate and !(key == .named and isPrintableKeypad(key.named) and !application_keypad and !shortcutModifiers(mod))) {
        if (encodeDisambiguatedKey(buf, key, mod)) |encoded| return encoded;
    }
    const legacy_mod = mod.legacy();
    return switch (key) {
        .named => |named| if (!application_keypad and isPrintableKeypad(named))
            encodeTextKey(buf, keypadCharacter(named).?, legacy_mod, modify_other_keys, format_other_keys)
        else
            encodeNamedKey(buf, named, legacy_mod, application_cursor_keys, application_keypad),
        .unicode => |scalar| encodeTextKey(buf, scalar.value, legacy_mod, modify_other_keys, format_other_keys),
    };
}

test "legacy Alt unicode key prefixes Escape" {
    var buf: [max_encoded_len]u8 = undefined;
    const key = try InputKey.initUnicode('1');
    const encoded = encodeKey(&buf, key, .{ .alt = true }, false, false, 0, 0, 0);
    try std.testing.expectEqualStrings("\x1b1", encoded);
}

/// Encodes one complete physical key event under current terminal modes.
pub fn encodeEvent(
    buf: []u8,
    key: InputKey,
    mod: Modifier,
    action: Action,
    shifted: ?u21,
    alternate: ?u21,
    legacy_text: []const u8,
    text: []const u8,
    application_cursor_keys: bool,
    application_keypad: bool,
    modify_other_keys: i8,
    format_other_keys: u16,
    kitty_flags: u8,
) error{ InvalidUtf8, InvalidText, KeyTextLimit, EncodingLimit }![]const u8 {
    if (text.len > max_text_bytes) return error.KeyTextLimit;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    const text_has_control = controls: {
        var text_view = std.unicode.Utf8View.initUnchecked(text);
        var text_iterator = text_view.iterator();
        while (text_iterator.nextCodepoint()) |codepoint|
            if (codepoint < 32 or (codepoint >= 127 and codepoint <= 159))
                break :controls true;
        break :controls false;
    };
    if (kitty_flags & 16 != 0 and kitty_flags & 8 != 0 and text_has_control)
        return error.InvalidText;
    const report_all = kitty_flags & 8 != 0;
    if (key == .named and isModifier(key.named) and !report_all)
        return buf[0..0];
    var unlocked = mod;
    unlocked.caps_lock = false;
    unlocked.num_lock = false;
    if (key == .named and isLegacyControl(key.named) and !report_all and unlocked.none()) {
        if (action == .release) return buf[0..0];
        return encodeKey(
            buf,
            key,
            unlocked,
            application_cursor_keys,
            application_keypad,
            modify_other_keys,
            format_other_keys,
            0,
        );
    }
    const report_events = kitty_flags & 2 != 0;
    if (action == .release and !report_events) return buf[0..0];
    // Shift/lock-only text remains text until report-all is requested. Alternate
    // identities and associated text decorate an existing encoding; they do not
    // independently change which keys are represented as escape sequences.
    const keypad_text = key == .named and isPrintableKeypad(key.named);
    const produces_text = !shortcutModifiers(mod) and
        (legacy_text.len != 0 or (keypad_text and !application_keypad) or
            (text.len != 0 and !keypad_text) or (key == .unicode and
            key.unicode.value >= 32 and !(key.unicode.value >= 127 and key.unicode.value <= 159)));
    if (report_all)
        return try encodeKittyEvent(buf, key, mod, action, shifted, alternate, text, kitty_flags);
    if (produces_text) {
        if (action == .release) return buf[0..0];
        // The entire committed text belongs to this key, not just its
        // first scalar or the physical key identity. Explicit legacy
        // bytes still take precedence; control text never uses this lane.
        if (legacy_text.len != 0) return legacy_text;
        if (text.len != 0 and !text_has_control) return text;
    } else if (kitty_flags & (1 | 2) != 0) {
        // Preserve the unshifted identity before the legacy fallback transforms it.
        return try encodeKittyEvent(buf, key, mod, action, shifted, alternate, text, kitty_flags);
    }
    if (legacy_text.len != 0 and action != .release) return legacy_text;
    if (mod.alt and !mod.control and !mod.super and !mod.hyper and !mod.meta and
        action != .release and text.len != 0 and !text_has_control and (key == .unicode or (keypad_text and !application_keypad)) and
        modify_other_keys < 2 and !(modify_other_keys == 1 and format_other_keys == 1))
    {
        if (buf.len < text.len + 1) return error.EncodingLimit;
        buf[0] = 0x1b;
        @memcpy(buf[1..][0..text.len], text);
        return buf[0 .. text.len + 1];
    }
    const legacy_identity = if (keypad_text and !application_keypad)
        InputKey.initUnicode(keypadCharacter(key.named).?) catch return error.InvalidText
    else
        key;
    return encodeKey(
        buf,
        legacyKey(legacy_identity, mod, shifted, text),
        mod,
        application_cursor_keys,
        application_keypad,
        modify_other_keys,
        format_other_keys,
        0,
    );
}

fn shortcutModifiers(mod: Modifier) bool {
    return mod.control or mod.alt or mod.super or mod.hyper or mod.meta;
}

// Legacy terminals consume the produced Shift identity, while extended key
// protocols retain physical, shifted, and alternate identities separately.
fn legacyKey(key: InputKey, mod: Modifier, shifted: ?u21, text: []const u8) InputKey {
    // The caller may retain an unshifted physical identity while Caps Lock or a
    // layout transform produces different text. Preserve that scalar for legacy
    // encoding, including its Alt prefix; Control continues to use key identity.
    if (key == .unicode and !mod.control and !mod.super and !mod.hyper and !mod.meta and text.len != 0) {
        var view = std.unicode.Utf8View.initUnchecked(text); // encodeEvent validated it.
        var iterator = view.iterator();
        if (iterator.nextCodepoint()) |scalar| {
            if (iterator.nextCodepoint() == null and scalar >= 32 and !(scalar >= 127 and scalar <= 159))
                return InputKey.initUnicode(scalar) catch key;
        }
    }
    if (!mod.shift) return key;
    return switch (key) {
        .named => key,
        .unicode => if (shifted) |value| InputKey.initUnicode(value) catch key else key,
    };
}

fn isLegacyControl(key: KeyName) bool {
    return key == .enter or key == .tab or key == .backspace;
}

/// Reports modifier-only identities; these do not represent typing activity.
pub fn isModifier(key: KeyName) bool {
    return switch (key) {
        .left_shift,
        .right_shift,
        .left_control,
        .right_control,
        .left_alt,
        .right_alt,
        .left_super,
        .right_super,
        .left_hyper,
        .right_hyper,
        .left_meta,
        .right_meta,
        .caps_lock,
        .num_lock,
        .scroll_lock,
        .iso_level3_shift,
        .iso_level5_shift,
        => true,
        else => false,
    };
}

fn encodeKittyEvent(
    buf: []u8,
    key: InputKey,
    mod: Modifier,
    action: Action,
    shifted: ?u21,
    alternate: ?u21,
    text: []const u8,
    flags: u8,
) error{ EncodingLimit, InvalidText }![]const u8 {
    if (buf.len < max_kitty_encoded_bytes) return error.EncodingLimit;
    var builder = Builder.init(buf);
    try builder.append("\x1b[");
    const identity = kittyIdentityForKey(key);
    const report_alternates = flags & 4 != 0 and key == .unicode;
    const shifted_key = if (report_alternates and mod.shift and (shifted orelse 0) != 0) shifted else null;
    const base_key = if (report_alternates and (alternate orelse 0) != 0) alternate else null;
    if (shifted_key) |value| if (!std.unicode.utf8ValidCodepoint(value)) return error.InvalidText;
    if (base_key) |value| if (!std.unicode.utf8ValidCodepoint(value)) return error.InvalidText;
    const add_alternates = shifted_key != null or base_key != null;
    const add_action = flags & 2 != 0 and action != .press;
    const add_text = flags & 16 != 0 and flags & 8 != 0 and text.len != 0;
    // Functional letter keys omit the default first parameter only when
    // there are no modifiers or other fields (Kitty keyboard protocol).
    if (identity.code != 1 or identity.trailer == 'u' or identity.trailer == '~' or
        !mod.none() or add_alternates or add_action or add_text)
        try builder.decimal(identity.code);
    if (add_alternates) {
        try builder.append(":");
        if (shifted_key) |value| try builder.decimal(value);
        if (base_key) |value| {
            try builder.append(":");
            try builder.decimal(value);
        }
    }
    if (!mod.none() or add_action or add_text) {
        try builder.append(";");
        if (!mod.none() or add_action) try builder.decimal(mod.protocolParameter());
        if (add_action) {
            try builder.append(":");
            try builder.decimal(@backingInt(action));
        }
    }
    if (add_text) try appendAssociatedText(&builder, text);
    try builder.append(&.{identity.trailer});
    return builder.written();
}

// One shared associated-text field writer for physical and text-only events.
fn appendAssociatedText(builder: *Builder, text: []const u8) error{EncodingLimit}!void {
    var view = std.unicode.Utf8View.initUnchecked(text);
    var iterator = view.iterator();
    var first = true;
    while (iterator.nextCodepoint()) |codepoint| {
        try builder.append(if (first) ";" else ":");
        first = false;
        try builder.decimal(codepoint);
    }
}

/// Validates a text-only event and returns its largest possible encoded extent.
/// C0/C1/DEL belong to explicit key or raw-byte input, not committed text.
pub fn committedTextCapacity(text: []const u8) error{ KeyTextLimit, InvalidUtf8, InvalidText }!usize {
    if (text.len > max_committed_text_bytes) return error.KeyTextLimit;
    const view = std.unicode.Utf8View.init(text) catch return error.InvalidUtf8;
    if (text.len == 0) return 0;
    var iterator = view.iterator();
    // Four-byte prefix, one separator per codepoint, and final u.
    var extent: usize = 5;
    while (iterator.nextCodepoint()) |scalar| {
        if (scalar < 32 or (scalar >= 127 and scalar <= 159)) return error.InvalidText;
        extent += 2 + @as(usize, std.math.log10_int(scalar));
    }
    std.debug.assert(extent <= 4 * text.len + 5);
    return extent;
}

/// Exact admission and allocation failures for a committed text event.
pub const CommittedTextError = PasteError || error{ KeyTextLimit, InvalidUtf8, InvalidText };

/// Encodes one complete committed text event, without fabricating modifiers
/// or physical key identity. The allocated wire length is exact.
pub fn encodeCommittedText(allocator: std.mem.Allocator, text: []const u8, flags: u8) CommittedTextError!Encoded {
    const capacity = try committedTextCapacity(text);
    if (capacity == 0 or flags & 8 == 0) return .{ .bytes = text };
    if (flags & 16 == 0) return .{ .bytes = "\x1b[0u" };
    const bytes = try allocator.alloc(u8, capacity);
    errdefer allocator.free(bytes);
    var builder = Builder.init(bytes);
    builder.append("\x1b[0;") catch return error.LengthOverflow;
    appendAssociatedText(&builder, text) catch return error.LengthOverflow;
    builder.append("u") catch return error.LengthOverflow;
    std.debug.assert(builder.written().len == capacity);
    return .{ .allocator = allocator, .bytes = bytes };
}

const KittyIdentity = struct { code: u32, trailer: u8 = 'u' };

fn kittyIdentityForKey(key: InputKey) KittyIdentity {
    return switch (key) {
        .unicode => |scalar| .{ .code = scalar.value },
        .named => |named| switch (named) {
            .escape => .{ .code = 27 },
            .enter => .{ .code = 13 },
            .tab => .{ .code = 9 },
            .backspace => .{ .code = 127 },
            .insert => .{ .code = 2, .trailer = '~' },
            .delete => .{ .code = 3, .trailer = '~' },
            .up => .{ .code = 1, .trailer = 'A' },
            .down => .{ .code = 1, .trailer = 'B' },
            .right => .{ .code = 1, .trailer = 'C' },
            .left => .{ .code = 1, .trailer = 'D' },
            .home => .{ .code = 1, .trailer = 'H' },
            .end => .{ .code = 1, .trailer = 'F' },
            .page_up => .{ .code = 5, .trailer = '~' },
            .page_down => .{ .code = 6, .trailer = '~' },
            .f1 => .{ .code = 1, .trailer = 'P' },
            .f2 => .{ .code = 1, .trailer = 'Q' },
            .f3 => .{ .code = 13, .trailer = '~' },
            .f4 => .{ .code = 1, .trailer = 'S' },
            .f5 => .{ .code = 15, .trailer = '~' },
            .f6 => .{ .code = 17, .trailer = '~' },
            .f7 => .{ .code = 18, .trailer = '~' },
            .f8 => .{ .code = 19, .trailer = '~' },
            .f9 => .{ .code = 20, .trailer = '~' },
            .f10 => .{ .code = 21, .trailer = '~' },
            .f11 => .{ .code = 23, .trailer = '~' },
            .f12 => .{ .code = 24, .trailer = '~' },
            .keypad_0 => .{ .code = 57399 },
            .keypad_1 => .{ .code = 57400 },
            .keypad_2 => .{ .code = 57401 },
            .keypad_3 => .{ .code = 57402 },
            .keypad_4 => .{ .code = 57403 },
            .keypad_5 => .{ .code = 57404 },
            .keypad_6 => .{ .code = 57405 },
            .keypad_7 => .{ .code = 57406 },
            .keypad_8 => .{ .code = 57407 },
            .keypad_9 => .{ .code = 57408 },
            .keypad_decimal => .{ .code = 57409 },
            .keypad_divide => .{ .code = 57410 },
            .keypad_multiply => .{ .code = 57411 },
            .keypad_subtract => .{ .code = 57412 },
            .keypad_add => .{ .code = 57413 },
            .keypad_enter => .{ .code = 57414 },
            .keypad_equal => .{ .code = 57415 },
            .keypad_separator => .{ .code = 57416 },
            .left_shift => .{ .code = 57441 },
            .left_control => .{ .code = 57442 },
            .left_alt => .{ .code = 57443 },
            .left_super => .{ .code = 57444 },
            .right_shift => .{ .code = 57447 },
            .right_control => .{ .code = 57448 },
            .right_alt => .{ .code = 57449 },
            .right_super => .{ .code = 57450 },
            .left_hyper => .{ .code = 57445 },
            .left_meta => .{ .code = 57446 },
            .right_hyper => .{ .code = 57451 },
            .right_meta => .{ .code = 57452 },
            .caps_lock => .{ .code = 57358 },
            .num_lock => .{ .code = 57360 },
            .scroll_lock => .{ .code = 57359 },
            .print_screen => .{ .code = 57361 },
            .pause => .{ .code = 57362 },
            .menu => .{ .code = 57363 },
            .f13 => .{ .code = 57376 },
            .f14 => .{ .code = 57377 },
            .f15 => .{ .code = 57378 },
            .f16 => .{ .code = 57379 },
            .f17 => .{ .code = 57380 },
            .f18 => .{ .code = 57381 },
            .f19 => .{ .code = 57382 },
            .f20 => .{ .code = 57383 },
            .f21 => .{ .code = 57384 },
            .f22 => .{ .code = 57385 },
            .f23 => .{ .code = 57386 },
            .f24 => .{ .code = 57387 },
            .f25 => .{ .code = 57388 },
            .f26 => .{ .code = 57389 },
            .f27 => .{ .code = 57390 },
            .f28 => .{ .code = 57391 },
            .f29 => .{ .code = 57392 },
            .f30 => .{ .code = 57393 },
            .f31 => .{ .code = 57394 },
            .f32 => .{ .code = 57395 },
            .f33 => .{ .code = 57396 },
            .f34 => .{ .code = 57397 },
            .f35 => .{ .code = 57398 },
            .keypad_left => .{ .code = 57417 },
            .keypad_right => .{ .code = 57418 },
            .keypad_up => .{ .code = 57419 },
            .keypad_down => .{ .code = 57420 },
            .keypad_page_up => .{ .code = 57421 },
            .keypad_page_down => .{ .code = 57422 },
            .keypad_home => .{ .code = 57423 },
            .keypad_end => .{ .code = 57424 },
            .keypad_insert => .{ .code = 57425 },
            .keypad_delete => .{ .code = 57426 },
            .keypad_begin => .{ .code = 1, .trailer = 'E' },
            .media_play => .{ .code = 57428 },
            .media_pause => .{ .code = 57429 },
            .media_play_pause => .{ .code = 57430 },
            .media_reverse => .{ .code = 57431 },
            .media_stop => .{ .code = 57432 },
            .media_fast_forward => .{ .code = 57433 },
            .media_rewind => .{ .code = 57434 },
            .media_track_next => .{ .code = 57435 },
            .media_track_previous => .{ .code = 57436 },
            .media_record => .{ .code = 57437 },
            .lower_volume => .{ .code = 57438 },
            .raise_volume => .{ .code = 57439 },
            .mute_volume => .{ .code = 57440 },
            .iso_level3_shift => .{ .code = 57453 },
            .iso_level5_shift => .{ .code = 57454 },
        },
    };
}

const Builder = struct {
    bytes: []u8,
    len: usize = 0,

    fn init(bytes: []u8) Builder {
        return .{ .bytes = bytes };
    }

    fn append(self: *Builder, bytes: []const u8) error{EncodingLimit}!void {
        if (self.len > self.bytes.len or bytes.len > self.bytes.len - self.len)
            return error.EncodingLimit;
        @memcpy(self.bytes[self.len .. self.len + bytes.len], bytes);
        self.len += bytes.len;
    }

    fn decimal(self: *Builder, value: u32) error{EncodingLimit}!void {
        const digits = std.fmt.bufPrint(self.bytes[self.len..], "{d}", .{value}) catch
            return error.EncodingLimit;
        self.len += digits.len;
    }

    fn written(self: *const Builder) []const u8 {
        return self.bytes[0..self.len];
    }
};

fn encodeDisambiguatedKey(buf: []u8, key: InputKey, mod: Modifier) ?[]const u8 {
    return switch (key) {
        .unicode => if (shortcutModifiers(mod)) encodeKittyKey(buf, key, mod) else null,
        .named => |named| switch (named) {
            .escape => csiU(buf, 27, mod.protocolParameter()),
            .enter, .tab, .backspace => if (mod.none()) null else encodeKittyKey(buf, key, mod),
            else => encodeKittyKey(buf, key, mod),
        },
    };
}

fn encodeNamedKey(
    buf: []u8,
    supplied: KeyName,
    mod: Modifier,
    application_cursor_keys: bool,
    application_keypad: bool,
) []const u8 {
    if (isModifier(supplied)) return buf[0..0];
    // Legacy keypad navigation collapses to the corresponding ordinary key.
    const key = switch (supplied) {
        .keypad_left => .left,
        .keypad_right => .right,
        .keypad_up => .up,
        .keypad_down => .down,
        .keypad_page_up => .page_up,
        .keypad_page_down => .page_down,
        .keypad_home => .home,
        .keypad_end => .end,
        .keypad_insert => .insert,
        .keypad_delete => .delete,
        else => supplied,
    };
    if (key == .keypad_begin)
        return if (mod.none() and application_cursor_keys)
            fixed3(buf, 0x1b, 'O', 'E')
        else
            csiFinal(buf, 'E', mod.protocolParameter());
    if (key == .menu) return csiTilde(buf, 29, mod.protocolParameter());
    if (encodeKeypadKey(buf, key, application_keypad)) |encoded| return encoded;
    if (encodeControlKey(buf, key, mod)) |encoded| return encoded;
    if (encodeCursorKey(buf, key, mod, application_cursor_keys)) |encoded| return encoded;
    if (encodeHomeEndKey(buf, key, mod, application_cursor_keys)) |encoded| return encoded;
    if (encodeTildeKey(buf, key, mod)) |encoded| return encoded;
    if (encodeFunctionKey(buf, key, mod)) |encoded| return encoded;
    // The author uses CSI-u for functional keys without a legacy sequence.
    return encodeKittyKey(buf, .{ .named = key }, mod);
}

/// Printable keypad identities can carry local text without losing their
/// application-keypad and enhanced protocol identity.
pub fn isPrintableKeypad(key: KeyName) bool {
    return key != .keypad_enter and keypadCharacter(key) != null;
}

fn keypadCharacter(key: KeyName) ?u8 {
    return switch (key) {
        .keypad_0 => '0',
        .keypad_1 => '1',
        .keypad_2 => '2',
        .keypad_3 => '3',
        .keypad_4 => '4',
        .keypad_5 => '5',
        .keypad_6 => '6',
        .keypad_7 => '7',
        .keypad_8 => '8',
        .keypad_9 => '9',
        .keypad_decimal => '.',
        .keypad_add => '+',
        .keypad_subtract => '-',
        .keypad_multiply => '*',
        .keypad_divide => '/',
        .keypad_separator => ',',
        .keypad_equal => '=',
        .keypad_enter => '\r',
        else => null,
    };
}

fn encodeKeypadKey(buf: []u8, key: KeyName, application_keypad: bool) ?[]const u8 {
    const ch = keypadCharacter(key) orelse return null;
    if (!application_keypad) {
        std.debug.assert(buf.len >= 1);
        buf[0] = ch;
        return buf[0..1];
    }
    const final: u8 = switch (key) {
        .keypad_0 => 'p',
        .keypad_1 => 'q',
        .keypad_2 => 'r',
        .keypad_3 => 's',
        .keypad_4 => 't',
        .keypad_5 => 'u',
        .keypad_6 => 'v',
        .keypad_7 => 'w',
        .keypad_8 => 'x',
        .keypad_9 => 'y',
        .keypad_decimal => 'n',
        .keypad_add => 'k',
        .keypad_subtract => 'm',
        .keypad_multiply => 'j',
        .keypad_divide => 'o',
        .keypad_separator => 'l',
        .keypad_equal => 'X',
        .keypad_enter => 'M',
        else => return null,
    };
    std.debug.assert(buf.len >= 3);
    buf[0] = '\x1b';
    buf[1] = 'O';
    buf[2] = final;
    return buf[0..3];
}

fn encodeModifyOtherKey(
    buf: []u8,
    codepoint: u21,
    mod: Modifier,
    modify_other_keys: i8,
    format_other_keys: u16,
) ?[]const u8 {
    if (modify_other_keys < 2 and !(modify_other_keys == 1 and format_other_keys == 1)) return null;
    if (mod.none() and modify_other_keys < 3) return null;
    if (format_other_keys == 1) {
        return std.fmt.bufPrint(
            buf,
            "\x1b[{d};{d}u",
            .{ codepoint, mod.protocolParameter() },
        ) catch null;
    }
    return std.fmt.bufPrint(buf, "\x1b[27;{d};{d}~", .{ mod.protocolParameter(), codepoint }) catch null;
}

fn encodeKittyKey(buf: []u8, key: InputKey, mod: Modifier) []const u8 {
    const identity = kittyIdentityForKey(key);
    const modifier = mod.protocolParameter();
    return switch (identity.trailer) {
        'u' => csiU(buf, identity.code, modifier),
        '~' => csiTilde(buf, identity.code, modifier),
        else => csiFinal(buf, identity.trailer, modifier),
    };
}

fn encodeControlKey(buf: []u8, key: KeyName, mod: Modifier) ?[]const u8 {
    const bytes = switch (key) {
        .enter => "\r",
        .tab => if (mod.shift) "\x1b[Z" else "\t",
        .backspace => "\x7f",
        .escape => "\x1b",
        else => null,
    } orelse return null;
    if (!mod.alt) return writeBytes(buf, bytes);
    buf[0] = '\x1b';
    @memcpy(buf[1 .. bytes.len + 1], bytes);
    return buf[0 .. bytes.len + 1];
}

fn encodeCursorKey(buf: []u8, key: KeyName, mod: Modifier, application_cursor_keys: bool) ?[]const u8 {
    const final: u8 = switch (key) {
        .up => 'A',
        .down => 'B',
        .right => 'C',
        .left => 'D',
        else => return null,
    };
    return if (!mod.none())
        csi1ModifiedFinal(buf, final, mod)
    else if (application_cursor_keys)
        fixed3(buf, '\x1b', 'O', final)
    else
        fixed3(buf, '\x1b', '[', final);
}

fn encodeHomeEndKey(buf: []u8, key: KeyName, mod: Modifier, application_cursor_keys: bool) ?[]const u8 {
    const final: u8 = switch (key) {
        .home => 'H',
        .end => 'F',
        else => return null,
    };
    return if (!mod.none())
        csi1ModifiedFinal(buf, final, mod)
    else if (application_cursor_keys)
        fixed3(buf, '\x1b', 'O', final)
    else
        fixed3(buf, '\x1b', '[', final);
}

fn encodeTildeKey(buf: []u8, key: KeyName, mod: Modifier) ?[]const u8 {
    const code: u8 = switch (key) {
        .insert => 2,
        .delete => 3,
        .page_up => 5,
        .page_down => 6,
        .f5 => 15,
        .f6 => 17,
        .f7 => 18,
        .f8 => 19,
        .f9 => 20,
        .f10 => 21,
        .f11 => 23,
        .f12 => 24,
        else => return null,
    };
    return if (!mod.none())
        csiTildeModified(buf, code, mod)
    else
        csiTildePlain(buf, code);
}

fn encodeFunctionKey(buf: []u8, key: KeyName, mod: Modifier) ?[]const u8 {
    const final: u8 = switch (key) {
        .f1 => 'P',
        .f2 => 'Q',
        .f3 => 'R',
        .f4 => 'S',
        else => return null,
    };
    return if (!mod.none())
        csi1ModifiedFinal(buf, final, mod)
    else
        fixed3(buf, '\x1b', 'O', final);
}

fn encodeTextKey(buf: []u8, codepoint: u21, mod: Modifier, modify_other_keys: i8, format_other_keys: u16) []const u8 {
    if (codepoint > 31 and codepoint < 127) {
        if (encodeModifyOtherKey(buf, codepoint, mod, modify_other_keys, format_other_keys)) |encoded| return encoded;
    }
    if (mod.control) if (legacyControlByte(codepoint)) |byte| {
        if (!mod.alt) return writeBytes(buf, &.{byte});
        buf[0] = '\x1b';
        buf[1] = byte;
        return buf[0..2];
    };
    const prefix_len: usize = @intFromBool(mod.alt);
    if (mod.alt) buf[0] = '\x1b';
    if (codepoint > 31 and codepoint < 127) {
        buf[prefix_len] = @intCast(codepoint);
        return buf[0 .. prefix_len + 1];
    }
    if (codepoint > 127) {
        // zig-audit: acknowledge catch_unreachable
        // reason: The destination and encoded value are already bounded to fit; failure would contradict the established capacity/value invariant.
        const len = std.unicode.utf8Encode(codepoint, buf[prefix_len..]) catch unreachable;
        std.debug.assert(prefix_len + len <= buf.len);
        return buf[0 .. prefix_len + len];
    }
    return buf[0..0];
}

fn writeBytes(buf: []u8, bytes: []const u8) []const u8 {
    std.debug.assert(bytes.len <= buf.len);
    @memcpy(buf[0..bytes.len], bytes);
    return buf[0..bytes.len];
}

// ASCII control chords are legacy byte semantics; lock state has already been
// removed by Modifier.legacy and remains available only to extended protocols.
fn legacyControlByte(codepoint: u21) ?u8 {
    return switch (codepoint) {
        ' ', '2' => 0,
        '3'...'7' => @intCast(codepoint - '3' + 0x1b),
        '8', '?' => 0x7f,
        '/' => 0x1f,
        '~' => 0x1e,
        '@'...'_' => @intCast(codepoint - '@'),
        'a'...'z' => @intCast(codepoint - 'a' + 1),
        else => null,
    };
}

fn fixed3(buf: []u8, a: u8, b: u8, c: u8) []const u8 {
    std.debug.assert(buf.len >= 3);
    buf[0] = a;
    buf[1] = b;
    buf[2] = c;
    return buf[0..3];
}

fn csi1ModifiedFinal(buf: []u8, final: u8, mod: Modifier) []const u8 {
    std.debug.assert(buf.len >= 6);
    buf[0] = '\x1b';
    buf[1] = '[';
    buf[2] = '1';
    buf[3] = ';';
    buf[4] = modifierParamDigit(mod);
    buf[5] = final;
    return buf[0..6];
}

fn csiTildePlain(buf: []u8, code: u8) []const u8 {
    std.debug.assert(buf.len >= 5);
    const tens = if (code >= 10) '0' + @divTrunc(code, 10) else null;
    buf[0] = '\x1b';
    buf[1] = '[';
    if (tens) |digit| {
        buf[2] = digit;
        buf[3] = '0' + @mod(code, 10);
        buf[4] = '~';
        return buf[0..5];
    }
    buf[2] = '0' + code;
    buf[3] = '~';
    return buf[0..4];
}

fn csiTildeModified(buf: []u8, code: u8, mod: Modifier) []const u8 {
    std.debug.assert(buf.len >= 7);
    const tens = if (code >= 10) '0' + @divTrunc(code, 10) else null;
    buf[0] = '\x1b';
    buf[1] = '[';
    if (tens) |digit| {
        buf[2] = digit;
        buf[3] = '0' + @mod(code, 10);
        buf[4] = ';';
        buf[5] = modifierParamDigit(mod);
        buf[6] = '~';
        return buf[0..7];
    }
    buf[2] = '0' + code;
    buf[3] = ';';
    buf[4] = modifierParamDigit(mod);
    buf[5] = '~';
    return buf[0..6];
}

fn modifierParamDigit(mod: Modifier) u8 {
    return '0' + @as(u8, @intCast(mod.legacy().protocolParameter()));
}

fn csiU(buf: []u8, code: u32, modifier: u16) []const u8 {
    return if (modifier == 1)
        std.fmt.bufPrint(buf, "\x1b[{d}u", .{code}) catch ""
    else
        std.fmt.bufPrint(buf, "\x1b[{d};{d}u", .{ code, modifier }) catch "";
}

fn csiFinal(buf: []u8, final: u8, modifier: u16) []const u8 {
    return if (modifier == 1)
        std.fmt.bufPrint(buf, "\x1b[{c}", .{final}) catch ""
    else
        std.fmt.bufPrint(buf, "\x1b[1;{d}{c}", .{ modifier, final }) catch "";
}

fn csiTilde(buf: []u8, code: u32, modifier: u16) []const u8 {
    return if (modifier == 1)
        std.fmt.bufPrint(buf, "\x1b[{d}~", .{code}) catch ""
    else
        std.fmt.bufPrint(buf, "\x1b[{d};{d}~", .{ code, modifier }) catch "";
}

test "typed key identity separates old integer collisions" {
    var buf: [max_encoded_len]u8 = undefined;
    const none = Modifier{};
    const unicode_soh = try InputKey.initUnicode(1);

    try std.testing.expectEqualStrings("\r", encodeKey(&buf, .{ .named = .enter }, none, false, false, 0, 0, 0));
    try std.testing.expectEqualStrings("", encodeKey(&buf, unicode_soh, none, false, false, 0, 0, 0));
    try std.testing.expectEqualStrings("\x1b[1u", encodeKey(&buf, unicode_soh, none, false, false, 0, 0, 8));
    try std.testing.expectError(error.InvalidUnicodeScalar, InputKey.initUnicode(0xD800));
}

test "named key classes retain exact legacy encodings" {
    var buf: [max_encoded_len]u8 = undefined;
    const none = Modifier{};

    try std.testing.expectEqualStrings("\t", encodeKey(&buf, .{ .named = .tab }, none, false, false, 0, 0, 0));
    try std.testing.expectEqualStrings("\x1b[H", encodeKey(&buf, .{ .named = .home }, none, false, false, 0, 0, 0));
    try std.testing.expectEqualStrings("\x1b[3~", encodeKey(&buf, .{ .named = .delete }, none, false, false, 0, 0, 0));
    try std.testing.expectEqualStrings("\x1bOP", encodeKey(&buf, .{ .named = .f1 }, none, false, false, 0, 0, 0));
    try std.testing.expectEqualStrings("\x1b[24~", encodeKey(&buf, .{ .named = .f12 }, none, false, false, 0, 0, 0));
    try std.testing.expectEqualStrings("+", encodeKey(&buf, .{ .named = .keypad_add }, none, false, false, 0, 0, 0));
    try std.testing.expectEqualStrings(
        "\x1bOk",
        encodeKey(&buf, .{ .named = .keypad_add }, none, false, true, 0, 0, 0),
    );
    try std.testing.expectEqualStrings(
        ",",
        encodeKey(&buf, .{ .named = .keypad_separator }, none, false, false, 0, 0, 0),
    );
    try std.testing.expectEqualStrings(
        "\x1bOl",
        encodeKey(&buf, .{ .named = .keypad_separator }, none, false, true, 0, 0, 0),
    );
    try std.testing.expectEqualStrings(
        "=",
        encodeKey(&buf, .{ .named = .keypad_equal }, none, false, false, 0, 0, 0),
    );
    try std.testing.expectEqualStrings(
        "\x1bOX",
        encodeKey(&buf, .{ .named = .keypad_equal }, none, false, true, 0, 0, 0),
    );
    try std.testing.expectEqualStrings("", encodeKey(&buf, .{ .named = .left_shift }, none, false, false, 0, 0, 0));
}

test "legacy keys preserve application modes modifiers and text boundaries" {
    var buf: [max_encoded_len]u8 = undefined;
    const none = Modifier{};

    try std.testing.expectEqualStrings("\x1bOA", encodeKey(&buf, .{ .named = .up }, none, true, false, 0, 0, 0));
    try std.testing.expectEqualStrings("\x1bOH", encodeKey(&buf, .{ .named = .home }, none, true, false, 0, 0, 0));
    try std.testing.expectEqualStrings("\x1bOF", encodeKey(&buf, .{ .named = .end }, none, true, false, 0, 0, 0));
    try std.testing.expectEqualStrings("\x1bOQ", encodeKey(&buf, .{ .named = .f2 }, none, false, false, 0, 0, 0));
    try std.testing.expectEqualStrings(
        "\x1b\x03",
        encodeKey(&buf, try InputKey.initUnicode('c'), .{ .alt = true, .control = true }, false, false, 0, 0, 0),
    );
    try std.testing.expectEqualStrings(
        "\x1b\u{e9}",
        encodeKey(&buf, try InputKey.initUnicode('é'), .{ .alt = true }, false, false, 0, 0, 0),
    );
    try std.testing.expectEqualStrings(
        "\x1b\x1b[Z",
        encodeKey(&buf, .{ .named = .tab }, .{ .shift = true, .alt = true }, false, false, 0, 0, 0),
    );
    try std.testing.expectEqualStrings(
        "\x1b\x1b",
        encodeKey(&buf, .{ .named = .escape }, .{ .alt = true }, false, false, 0, 0, 0),
    );
}

test "legacy number-row and punctuation control aliases retain exact C0 bytes" {
    var buf: [max_encoded_len]u8 = undefined;
    const cases = [_]struct { key: u21, byte: u8 }{
        .{ .key = '2', .byte = 0 },
        .{ .key = '3', .byte = 0x1b },
        .{ .key = '4', .byte = 0x1c },
        .{ .key = '5', .byte = 0x1d },
        .{ .key = '6', .byte = 0x1e },
        .{ .key = '7', .byte = 0x1f },
        .{ .key = '8', .byte = 0x7f },
        .{ .key = '/', .byte = 0x1f },
        .{ .key = '~', .byte = 0x1e },
    };
    for (cases) |case| {
        const key = try InputKey.initUnicode(case.key);
        try std.testing.expectEqualStrings(&.{case.byte}, encodeKey(&buf, key, .{ .control = true }, false, false, 0, 0, 0));
        try std.testing.expectEqualStrings(&.{ 0x1b, case.byte }, encodeKey(&buf, key, .{ .control = true, .alt = true }, false, false, 0, 0, 0));
    }
    for ([_]u21{ '0', '1', '9' }) |value| {
        try std.testing.expectEqualStrings(&.{@intCast(value)}, encodeKey(&buf, try InputKey.initUnicode(value), .{ .control = true }, false, false, 0, 0, 0));
    }
}

test "every modifier combination has one Kitty parameter" {
    var buf: [max_encoded_len]u8 = undefined;
    const scalar = try InputKey.initUnicode('a');
    const cases = [_]struct { modifier: Modifier, expected: []const u8 }{
        .{ .modifier = .{}, .expected = "\x1b[97u" },
        .{ .modifier = .{ .shift = true }, .expected = "\x1b[97;2u" },
        .{ .modifier = .{ .alt = true }, .expected = "\x1b[97;3u" },
        .{ .modifier = .{ .shift = true, .alt = true }, .expected = "\x1b[97;4u" },
        .{ .modifier = .{ .control = true }, .expected = "\x1b[97;5u" },
        .{ .modifier = .{ .shift = true, .control = true }, .expected = "\x1b[97;6u" },
        .{ .modifier = .{ .alt = true, .control = true }, .expected = "\x1b[97;7u" },
        .{ .modifier = .{ .shift = true, .alt = true, .control = true }, .expected = "\x1b[97;8u" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(
            case.expected,
            encodeKey(&buf, scalar, case.modifier, false, false, 0, 0, 8),
        );
    }
}

test "legacy control encoding ignores num lock" {
    var buf: [max_encoded_len]u8 = undefined;
    const cases = [_]struct { key: u21, modifier: Modifier, expected: []const u8 }{
        .{ .key = 'b', .modifier = .{ .control = true, .num_lock = true }, .expected = "\x02" },
        .{ .key = 'c', .modifier = .{ .control = true, .num_lock = true }, .expected = "\x03" },
        .{ .key = 'r', .modifier = .{ .control = true, .num_lock = true }, .expected = "\x12" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(
            case.expected,
            try encodeEvent(
                &buf,
                try InputKey.initUnicode(case.key),
                case.modifier,
                .press,
                if (case.modifier.shift) '?' else null,
                case.key,
                "",
                "",
                false,
                false,
                0,
                0,
                0,
            ),
        );
    }
}

test "legacy shift identity ignores num lock" {
    var buf: [max_encoded_len]u8 = undefined;
    try std.testing.expectEqualStrings(
        "?",
        try encodeEvent(
            &buf,
            try InputKey.initUnicode('/'),
            .{ .shift = true, .num_lock = true },
            .press,
            '?',
            '/',
            "",
            "",
            false,
            false,
            0,
            0,
            0,
        ),
    );
}

test "Kitty encoder honors its exact scratch bound" {
    var exact: [max_kitty_encoded_bytes]u8 = undefined;
    const direct = try encodeEvent(
        &exact,
        try InputKey.initUnicode('a'),
        .{},
        .press,
        null,
        null,
        "a",
        "a",
        false,
        false,
        0,
        0,
        31,
    );
    try std.testing.expect(direct.len <= exact.len);
    try std.testing.expectError(error.EncodingLimit, encodeEvent(
        exact[0 .. max_kitty_encoded_bytes - 1],
        try InputKey.initUnicode('a'),
        .{},
        .press,
        null,
        null,
        "a",
        "a",
        false,
        false,
        0,
        0,
        31,
    ));
}

/// Mouse button values.
pub const MouseButton = enum(u8) {
    none = 0,
    left = 1,
    middle = 2,
    right = 3,
    wheel_up = 4,
    wheel_down = 5,
};

/// Mouse event kinds.
pub const MouseEventKind = enum(u8) {
    press,
    release,
    move,
    wheel,
};

/// Caller mouse event payload.
pub const MouseEvent = struct {
    kind: MouseEventKind,
    button: MouseButton,
    row: i32,
    col: u16,
    pixel_x: ?u32 = null,
    pixel_y: ?u32 = null,
    mod: Modifier,
    buttons_down: u8,
};

/// Selects which caller mouse events the terminal has requested.
pub const MouseTrackingMode = enum(u8) {
    off,
    x10,
    normal,
    button_event,
    any_event,
};

/// Selects the negotiated byte encoding for mouse reports.
pub const MouseProtocol = enum(u8) {
    none,
    utf8,
    sgr,
    sgr_pixel,
    urxvt,
};

fn wouldEncodeMouse(event: MouseEvent, tracking: MouseTrackingMode, protocol: MouseProtocol) bool {
    if (tracking == .off) return false;

    const emit = switch (event.kind) {
        .press, .wheel => true,
        .release => tracking != .x10 and event.button != .wheel_up and event.button != .wheel_down,
        .move => switch (tracking) {
            .button_event => event.buttons_down != 0,
            .any_event => true,
            else => false,
        },
    };
    if (!emit) return false;

    const row1 = mouseRow1(event.row);
    const col1 = @as(u32, event.col) + 1;
    const cb = mouseCode(event, tracking, protocol);
    if (protocol == .sgr_pixel) {
        const pixel_x = event.pixel_x orelse return false;
        const pixel_y = event.pixel_y orelse return false;
        return pixel_x < std.math.maxInt(u32) and pixel_y < std.math.maxInt(u32);
    }
    if (protocol == .sgr or protocol == .urxvt) return true;
    if (protocol == .utf8) {
        return validMouseCodepoint(cb + 32) and
            validMouseCodepoint(col1 + 32) and
            validMouseCodepoint(row1 + 32);
    }
    return cb <= 223 and col1 <= 223 and row1 <= 223;
}

// Caller rows are signed so callers can report positions above the visible grid.
// Normalizing in u32 preserves that policy and makes maxInt(i32) + 1 exact.
fn mouseRow1(row: i32) u32 {
    return if (row < 0) 1 else @as(u32, @intCast(row)) + 1;
}

fn validMouseCodepoint(value: u32) bool {
    return value <= 0x10FFFF and std.unicode.utf8ValidCodepoint(@intCast(value));
}

/// Encode one caller mouse event for the active terminal mouse protocol.
pub fn encodeMouse(buf: []u8, event: MouseEvent, tracking: MouseTrackingMode, protocol: MouseProtocol) []const u8 {
    if (!wouldEncodeMouse(event, tracking, protocol)) return buf[0..0];

    const row1 = mouseRow1(event.row);
    const col1 = @as(u32, event.col) + 1;
    const cb = mouseCode(event, tracking, protocol);
    return switch (protocol) {
        .sgr => encodeSgrMouse(buf, cb, col1, row1, event.kind == .release),
        .sgr_pixel => encodeSgrMouse(
            buf,
            cb,
            event.pixel_x.? + 1,
            event.pixel_y.? + 1,
            event.kind == .release,
        ),
        .urxvt => encodeUrxvtMouse(buf, cb, col1, row1),
        .utf8 => encodeCsiMMouse(buf, cb, col1, row1, true),
        .none => encodeCsiMMouse(buf, cb, col1, row1, false),
    };
}

fn mouseCode(event: MouseEvent, tracking: MouseTrackingMode, protocol: MouseProtocol) u16 {
    var code: u16 = switch (event.kind) {
        .press => pressButtonCode(event.button),
        // SGR uses the final byte to distinguish press (M) from release (m),
        // so Cb must continue naming the released button. Legacy CSI-M/UTF-8
        // and urxvt reporting use button code 3 for release.
        .release => if (protocol == .sgr or protocol == .sgr_pixel)
            pressButtonCode(event.button)
        else
            3,
        .wheel => wheelButtonCode(event.button),
        .move => moveBaseCode(event),
    };
    if (tracking != .x10) {
        if (event.mod.shift) code += 4;
        if (event.mod.alt) code += 8;
        if (event.mod.control) code += 16;
    }
    if (event.kind == .move) code += 32;
    return code;
}

fn encodeSgrMouse(buf: []u8, cb: u16, col1: u32, row1: u32, release: bool) []const u8 {
    const final: u8 = if (release) 'm' else 'M';
    return std.fmt.bufPrint(buf, "\x1b[<{d};{d};{d}{c}", .{ cb, col1, row1, final }) catch buf[0..0];
}

fn encodeUrxvtMouse(buf: []u8, cb: u16, col1: u32, row1: u32) []const u8 {
    return std.fmt.bufPrint(buf, "\x1b[{d};{d};{d}M", .{ cb + 32, col1, row1 }) catch buf[0..0];
}

fn encodeCsiMMouse(buf: []u8, cb: u16, col1: u32, row1: u32, utf8: bool) []const u8 {
    if (!utf8 and (cb > 223 or col1 > 223 or row1 > 223)) return buf[0..0];
    var idx: u8 = 0;
    buf[idx] = '\x1b';
    idx += 1;
    buf[idx] = '[';
    idx += 1;
    buf[idx] = 'M';
    idx += 1;
    idx += encodeMouseNumber(buf[idx..], cb + 32, utf8);
    idx += encodeMouseNumber(buf[idx..], col1 + 32, utf8);
    idx += encodeMouseNumber(buf[idx..], row1 + 32, utf8);
    return buf[0..idx];
}

fn encodeMouseNumber(out: []u8, value: u32, utf8: bool) u8 {
    if (!utf8 or value < 128) {
        out[0] = @intCast(value);
        return 1;
    }
    return @intCast(std.unicode.utf8Encode(@intCast(value), out) catch 0);
}

fn pressButtonCode(button: MouseButton) u16 {
    return switch (button) {
        .left => 0,
        .middle => 1,
        .right => 2,
        .wheel_up => 64,
        .wheel_down => 65,
        .none => 3,
    };
}

fn wheelButtonCode(button: MouseButton) u16 {
    return switch (button) {
        .wheel_up => 64,
        .wheel_down => 65,
        else => pressButtonCode(button),
    };
}

fn moveBaseCode(event: MouseEvent) u16 {
    if ((event.buttons_down & 0x01) != 0) return 0;
    if ((event.buttons_down & 0x02) != 0) return 1;
    if ((event.buttons_down & 0x04) != 0) return 2;
    return 3;
}

test "mouse protocols encode boundaries without partial sequences" {
    var buf: [max_encoded_len]u8 = undefined;
    const base: MouseEvent = .{
        .kind = .press,
        .button = .left,
        .row = 4,
        .col = 6,
        .mod = .{ .shift = true, .alt = true, .control = true },
        .buttons_down = 1,
    };

    try std.testing.expectEqualStrings("\x1b[<28;7;5M", encodeMouse(&buf, base, .normal, .sgr));
    try std.testing.expectEqualStrings("\x1b[<0;7;5m", encodeMouse(&buf, .{
        .kind = .release,
        .button = .left,
        .row = 4,
        .col = 6,
        .mod = .{},
        .buttons_down = 0,
    }, .normal, .sgr));
    try std.testing.expectEqualStrings("", encodeMouse(&buf, base, .normal, .sgr_pixel));
    try std.testing.expectEqualStrings("\x1b[<28;320;240M", encodeMouse(
        &buf,
        .{
            .kind = .press,
            .button = .left,
            .row = 4,
            .col = 6,
            .pixel_x = 319,
            .pixel_y = 239,
            .mod = .{ .shift = true, .alt = true, .control = true },
            .buttons_down = 1,
        },
        .normal,
        .sgr_pixel,
    ));
    try std.testing.expectEqualStrings("\x1b[60;7;5M", encodeMouse(&buf, base, .normal, .urxvt));
    try std.testing.expectEqualStrings("\x1b[M#\"!", encodeMouse(
        &buf,
        .{ .kind = .release, .button = .left, .row = 0, .col = 1, .mod = .{}, .buttons_down = 0 },
        .normal,
        .none,
    ));
    try std.testing.expectEqualStrings("", encodeMouse(
        &buf,
        .{ .kind = .press, .button = .left, .row = 223, .col = 0, .mod = .{}, .buttons_down = 1 },
        .normal,
        .none,
    ));

    // A UTF-8 mouse field must be a Unicode scalar; rejecting the whole event
    // prevents an ESC [ M prefix from escaping without all three fields.
    try std.testing.expectEqualStrings("", encodeMouse(
        &buf,
        .{ .kind = .press, .button = .left, .row = 0xD800 - 33, .col = 0, .mod = .{}, .buttons_down = 1 },
        .normal,
        .utf8,
    ));

    const last_row: MouseEvent = .{
        .kind = .press,
        .button = .left,
        .row = std.math.maxInt(i32),
        .col = 0,
        .mod = .{},
        .buttons_down = 1,
    };
    try std.testing.expectEqualStrings("\x1b[<0;1;2147483648M", encodeMouse(&buf, last_row, .normal, .sgr));
    try std.testing.expectEqualStrings("\x1b[32;1;2147483648M", encodeMouse(&buf, last_row, .normal, .urxvt));
    try std.testing.expectEqualStrings("", encodeMouse(&buf, last_row, .normal, .utf8));
    try std.testing.expectEqualStrings("", encodeMouse(&buf, last_row, .normal, .none));
    try std.testing.expectEqualStrings("", encodeMouse(
        &buf,
        .{
            .kind = .press,
            .button = .left,
            .row = 0,
            .col = 0,
            .pixel_x = std.math.maxInt(u32),
            .pixel_y = 0,
            .mod = .{},
            .buttons_down = 1,
        },
        .normal,
        .sgr_pixel,
    ));
    try std.testing.expectEqual(@as(u32, 1), mouseRow1(std.math.minInt(i32)));
}

test "legacy produced text preserves caps and layout transforms with Alt" {
    var buf: [max_kitty_encoded_bytes]u8 = undefined;
    const physical = try InputKey.initUnicode('i');
    try std.testing.expectEqualStrings("\x1bI", try encodeEvent(&buf, physical, .{ .alt = true, .caps_lock = true }, .press, null, null, "", "I", false, false, 0, 0, 0));
    try std.testing.expectEqualStrings("\x1b\xc4\xb0", try encodeEvent(&buf, physical, .{ .alt = true }, .press, null, null, "", "\xc4\xb0", false, false, 0, 0, 0));
    // Control identity stays independent of produced text.
    try std.testing.expectEqualStrings("\x09", try encodeEvent(&buf, physical, .{ .control = true }, .press, null, null, "", "I", false, false, 0, 0, 0));
    // Report-all retains the physical identity and associates produced text.
    try std.testing.expectEqualStrings("\x1b[105;67;73u", try encodeEvent(&buf, physical, .{ .alt = true, .caps_lock = true }, .press, null, null, "", "I", false, false, 0, 0, 31));
}

test "basic Kitty disambiguates modified Unicode without changing printable text" {
    var buf: [max_kitty_encoded_bytes]u8 = undefined;
    const key = try InputKey.initUnicode('i');
    for ([_]u8{ 1, 3, 5, 7 }) |flags| {
        try std.testing.expectEqualStrings("\x1b[105;5u", try encodeEvent(&buf, key, .{ .control = true }, .press, null, null, "", "", false, false, 0, 0, flags));
        try std.testing.expectEqualStrings("\x1b[105;3u", try encodeEvent(&buf, key, .{ .alt = true }, .press, null, null, "", "i", false, false, 0, 0, flags));
        try std.testing.expectEqualStrings("I", try encodeEvent(&buf, key, .{ .shift = true }, .press, 'I', null, "I", "I", false, false, 0, 0, flags));
    }
    try std.testing.expectEqualStrings("\x1b[105;5u", encodeKey(&buf, key, .{ .control = true }, false, false, 0, 0, 1));
    try std.testing.expectEqualStrings("\x1b[105;6u", try encodeEvent(&buf, key, .{ .shift = true, .control = true }, .press, 'I', null, "", "", false, false, 0, 0, 1));
}

test "alternate-key and associated-text flags do not enable reporting by themselves" {
    var buf: [max_kitty_encoded_bytes]u8 = undefined;
    const key = try InputKey.initUnicode('i');
    for ([_]u8{ 0, 4, 16, 20 }) |flags| {
        try std.testing.expectEqualStrings("\x09", try encodeEvent(&buf, key, .{ .control = true }, .press, 'I', 'j', "", "", false, false, 0, 0, flags));
        try std.testing.expectEqualStrings("\x1bi", try encodeEvent(&buf, key, .{ .alt = true }, .press, null, 'j', "", "i", false, false, 0, 0, flags));
    }
}

test "event reporting leaves text keys and recovery controls usable without report-all" {
    var buf: [max_kitty_encoded_bytes]u8 = undefined;
    const key = try InputKey.initUnicode('i');
    for ([_]u8{ 2, 3, 6, 7 }) |flags| {
        try std.testing.expectEqualStrings("i", try encodeEvent(&buf, key, .{}, .repeat, null, null, "i", "i", false, false, 0, 0, flags));
        try std.testing.expectEqualStrings("", try encodeEvent(&buf, key, .{}, .release, null, null, "", "", false, false, 0, 0, flags));
        try std.testing.expectEqualStrings("\r", try encodeEvent(&buf, .{ .named = .enter }, .{}, .press, null, null, "", "", false, false, 0, 0, flags));
        try std.testing.expectEqualStrings("", try encodeEvent(&buf, .{ .named = .enter }, .{}, .release, null, null, "", "", false, false, 0, 0, flags));
        try std.testing.expectEqualStrings("\x1b[1;1:3A", try encodeEvent(&buf, .{ .named = .up }, .{}, .release, null, null, "", "", false, false, 0, 0, flags));
    }
}

test "Kitty alternate identity rejects non-Unicode scalars only in emitted fields" {
    var buf: [max_kitty_encoded_bytes]u8 = undefined;
    const key = try InputKey.initUnicode('a');
    for ([_]u21{ 0xd800, 0xdfff, 0x110000, 0x1fffff }) |invalid| {
        try std.testing.expectError(error.InvalidText, encodeEvent(&buf, key, .{ .shift = true, .control = true }, .press, invalid, null, "", "", false, false, 0, 0, 31));
        try std.testing.expectError(error.InvalidText, encodeEvent(&buf, key, .{ .control = true }, .press, null, invalid, "", "", false, false, 0, 0, 31));
        try std.testing.expectEqualStrings("\x1b[97;5u", try encodeEvent(&buf, key, .{ .control = true }, .press, invalid, null, "", "", false, false, 0, 0, 31));
        try std.testing.expectEqualStrings("\x1b[97;5u", try encodeEvent(&buf, key, .{ .control = true }, .press, null, invalid, "", "", false, false, 0, 0, 1));
        try std.testing.expectEqualStrings("\x1b[A", try encodeEvent(&buf, .{ .named = .up }, .{}, .press, invalid, invalid, "", "", false, false, 0, 0, 31));
    }
    try std.testing.expectEqualStrings("\x1b[97:1114111:55295;6u", try encodeEvent(&buf, key, .{ .shift = true, .control = true }, .press, 0x10ffff, 0xd7ff, "", "", false, false, 0, 0, 31));
}

test "Kitty event parameter covers every factual modifier combination" {
    var buf: [max_kitty_encoded_bytes]u8 = undefined;
    const key = try InputKey.initUnicode('a');
    for (0..256) |mask| {
        const mod: Modifier = @bitCast(@as(u8, @intCast(mask)));
        var expected: [48]u8 = undefined;
        for ([_]Action{ .press, .repeat, .release }) |action| {
            const bytes = if (mask == 0 and action == .press)
                "\x1b[97u"
            else if (action == .press)
                try std.fmt.bufPrint(&expected, "\x1b[97;{d}u", .{mask + 1})
            else
                try std.fmt.bufPrint(&expected, "\x1b[97;{d}:{d}u", .{ mask + 1, @backingInt(action) });
            try std.testing.expectEqualStrings(bytes, try encodeEvent(&buf, key, mod, action, null, null, "", "", false, false, 0, 0, 31));
        }
    }
}

test "printable keypad text preserves application keypad and negotiated identity" {
    var buf: [max_kitty_encoded_bytes]u8 = undefined;
    const decimal: InputKey = .{ .named = .keypad_decimal };
    const mods: Modifier = .{ .num_lock = true };
    try std.testing.expectEqualStrings(",", try encodeEvent(&buf, decimal, mods, .press, null, null, "", ",", false, false, 0, 0, 0));
    try std.testing.expectEqualStrings("\x1bOn", try encodeEvent(&buf, decimal, mods, .press, null, null, "", ",", false, true, 0, 0, 0));
    try std.testing.expectEqualStrings(",", try encodeEvent(&buf, decimal, mods, .press, null, null, "", ",", false, false, 0, 0, 3));
    try std.testing.expectEqualStrings("", try encodeEvent(&buf, decimal, mods, .release, null, null, "", "", false, false, 0, 0, 0));
    try std.testing.expectEqualStrings("", try encodeEvent(&buf, decimal, mods, .release, null, null, "", "", false, false, 0, 0, 3));
    try std.testing.expectEqualStrings("\x1b[57409;129;44u", try encodeEvent(&buf, decimal, mods, .press, null, null, "", ",", false, true, 0, 0, 31));
    try std.testing.expectEqualStrings("\x1b[57409;129:2;44u", try encodeEvent(&buf, decimal, mods, .repeat, null, null, "", ",", false, true, 0, 0, 31));
    try std.testing.expectEqualStrings("\x1b[57409;129:3u", try encodeEvent(&buf, decimal, mods, .release, null, null, "", "", false, true, 0, 0, 31));
    try std.testing.expectEqualStrings("\x1b,", try encodeEvent(&buf, decimal, .{ .alt = true }, .press, null, null, "", ",", false, false, 0, 0, 0));
}

test "legacy Alt prefixes an entire locally produced text sequence" {
    var buf: [max_kitty_encoded_bytes]u8 = undefined;
    const key = try InputKey.initUnicode('a');
    try std.testing.expectEqualStrings("\x1béa", try encodeEvent(&buf, key, .{ .alt = true }, .press, null, null, "", "éa", false, false, 0, 0, 0));
    try std.testing.expectEqualStrings("\x1b[97;3;233:97u", try encodeEvent(&buf, key, .{ .alt = true }, .press, null, null, "", "éa", false, false, 0, 0, 31));
}
