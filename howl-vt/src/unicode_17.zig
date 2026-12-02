//! Owns terminal width/presentation flags with exact Wattle Unicode 17
//! grapheme property IDs; segmentation is owned by the shared package.
//!
//! Kitty width source: d4106ef2db687579a69fefc949a6dc1b662f3ca8,
//! kitty/char-props-data.h SHA-256
//! b93c81a8c54e2cfaa7b62585f0dc93172bbe2a4e21cec6def23065720c4bfdb4.
//! Shared Unicode: wattle-unicode-v0.1.0-dev, Unicode17.0.0/UAX29 rev47.
//! Regenerate/check with tools/generate_unicode_17.py and exact
//! wattle-unicode/src/data inputs. No second transition table.

const std = @import("std");
const shared = @import("wattle_unicode");
const data = @embedFile("unicode_17.bin");
const char_page_count = 4352;
const char_value_count = 46592;
const char_property_count = 106;
const char_page_offset = 0;
const char_value_offset = char_page_offset + char_page_count;
const char_property_offset = char_value_offset + char_value_count;

comptime {
    if (data.len != 51368) @compileError("invalid terminal Unicode 17 table extent");
}

// These class values are encoded by tools/generate_unicode_17.py.
const GraphemeBreak = enum(u4) {
    none = 1,
    cr = 3,
    lf = 4,
    control = 5,
    extend = 6,
    spacing_mark = 8,
    l = 9,
    v = 10,
    t = 11,
    lv = 12,
    lvt = 13,
    _,
};

/// Borrows the generated Unicode 17 properties for one validated scalar.
pub const Properties = struct {
    value: u32,

    /// Returns Kitty's generated semantic terminal width.
    pub fn width(self: Properties) i4 {
        return @as(i4, @intCast((self.value >> 9) & 0x7)) - 4;
    }

    /// Reports a generated invalid/control scalar.
    pub fn isInvalid(self: Properties) bool {
        return self.value & (@as(u32, 1) << 19) != 0;
    }

    /// Reports a base whose width may be changed by VS15 or VS16.
    pub fn isEmojiPresentationBase(self: Properties) bool {
        return self.value & (@as(u32, 1) << 18) != 0;
    }

    /// Reports Kitty's generated broad emoji classification.
    pub fn isEmoji(self: Properties) bool {
        return self.value & (@as(u32, 1) << 12) != 0;
    }

    /// Reports the generated Extended_Pictographic property used by GB11.
    pub fn isExtendedPictographic(self: Properties) bool {
        return self.value & (@as(u32, 1) << 31) != 0;
    }

    /// Reports a Unicode symbol-category scalar.
    pub fn isSymbol(self: Properties) bool {
        return self.value & (@as(u32, 1) << 21) != 0;
    }

    /// Reports a Unicode private-use scalar.
    pub fn isPrivateUse(self: Properties) bool {
        return (self.value >> 13) & 0x1f == 29;
    }

    fn graphemeBreak(self: Properties) GraphemeBreak {
        return @fromBackingInt(@intCast(@as(u4, @truncate(self.value >> 25))));
    }

    /// Reports the generated nonzero-width SpacingMark class used for
    /// Thai/Lao SARA AM widening in the text-sizing algorithm.
    pub fn isSpacingMark(self: Properties) bool {
        return self.graphemeBreak() == .spacing_mark;
    }

    /// Reports the generated Grapheme_Cluster_Break Extend class.
    pub fn isGraphemeExtend(self: Properties) bool {
        return self.graphemeBreak() == .extend;
    }

    /// Two GCB None/Other scalars cannot join when the previous cluster has
    /// exactly one scalar. The generated transition proof below covers the
    /// encoded emoji and Indic flags, not just the public GCB class.
    pub fn separatesSingleOther(self: Properties, previous: Properties) bool {
        return self.graphemeBreak() == .none and previous.graphemeBreak() == .none;
    }

    /// Extend joins every retained grapheme except after CR, LF or Control.
    /// The generated transition table is exhaustively checked against this fact.
    pub fn extendJoinsAfter(self: Properties, previous: Properties) bool {
        const last = previous.graphemeBreak();
        return self.isGraphemeExtend() and last != .cr and last != .lf and last != .control;
    }

    /// Only Jamo vowel/tail inputs enter the narrow GB6-GB8 shortcut.
    /// Precomposed Hangul and leading Jamo retain their existing fast break.
    pub fn isHangulJamoContinuation(self: Properties) bool {
        return switch (self.graphemeBreak()) {
            .v, .t => true,
            else => false,
        };
    }

    /// Reports precisely the affirmative GB6-GB8 pairs proven by the state table.
    pub fn hangulJoinsAfter(self: Properties, previous: Properties) bool {
        const last = previous.graphemeBreak();
        return switch (self.graphemeBreak()) {
            .v => last == .l or last == .lv or last == .v,
            .t => last == .lv or last == .v or last == .lvt or last == .t,
            else => false,
        };
    }

    /// Reuse the exact shared classification without a second lookup.
    pub fn graphemeProperty(self: Properties) shared.Property {
        return @fromBackingInt(@as(u8, @truncate(self.value & 31)));
    }
};

/// One shared Unicode boundary state, with no terminal-owned machine.
pub const GraphemeState = shared.State;

/// Returns generated Unicode 17 properties for one scalar.
pub fn properties(codepoint: u21) Properties {
    const value: usize = codepoint;
    const page = data[char_page_offset + (value >> 8)];
    const index = (@as(usize, page) << 8) | (value & 0xff);
    const property_index: usize = data[char_value_offset + index];
    return .{ .value = readU32(char_property_offset + property_index * 4) };
}

fn readU32(offset: usize) u32 {
    return std.mem.readInt(u32, data[offset..][0..4], .little);
}

test "Unicode 17 generated properties preserve width and presentation values" {
    try std.testing.expectEqual(@as(i4, 1), properties('A').width());
    try std.testing.expectEqual(@as(i4, 0), properties(0x0301).width());
    try std.testing.expectEqual(@as(i4, 2), properties(0x754c).width());
    try std.testing.expect(properties(0x263a).isEmojiPresentationBase());
    try std.testing.expect(properties(0x263a).isEmoji());
    try std.testing.expect(properties(0x2605).isSymbol());
    try std.testing.expect(properties(0xe0c1).isPrivateUse());
    try std.testing.expect(properties(0xd800).isInvalid());
}

test "Unicode 17 terminal properties reuse exact Wattle grapheme classification" {
    for (0..0x110000) |cp| {
        if (cp >= 0xd800 and cp <= 0xdfff) continue;
        const scalar: u21 = @intCast(cp);
        try std.testing.expectEqual(try shared.property(scalar), properties(scalar).graphemeProperty());
    }
}

test "extend shortcut agrees with every generated grapheme state" {
    for (0..char_property_count) |next_index| {
        const next: Properties = .{ .value = readU32(char_property_offset + next_index * 4) };
        for (0..char_property_count) |previous_index| {
            const previous: Properties = .{ .value = readU32(char_property_offset + previous_index * 4) };
            if (!next.extendJoinsAfter(previous)) continue;
            for (std.enums.values(@TypeOf((GraphemeState{}).state))) |prior| {
                var state: GraphemeState = .{ .state = prior };
                // zig-audit: acknowledge discard
                // reason: Establish the preceding property before checking the exact shortcut.
                _ = state.pushProperty(previous.graphemeProperty());
                try std.testing.expect(!state.pushProperty(next.graphemeProperty()));
            }
        }
    }
}

test "hangul shortcut agrees with every generated grapheme state" {
    var checked: usize = 0;
    for (0..char_property_count) |next_index| {
        const next: Properties = .{ .value = readU32(char_property_offset + next_index * 4) };
        if (!next.isHangulJamoContinuation()) continue;
        for (0..char_property_count) |previous_index| {
            const previous: Properties = .{ .value = readU32(char_property_offset + previous_index * 4) };
            if (!next.hangulJoinsAfter(previous)) continue;
            for (std.enums.values(@TypeOf((GraphemeState{}).state))) |prior| {
                var state: GraphemeState = .{ .state = prior };
                // zig-audit: acknowledge discard
                // reason: Establish the preceding property before checking the exact shortcut.
                _ = state.pushProperty(previous.graphemeProperty());
                try std.testing.expect(!state.pushProperty(next.graphemeProperty()));
            }
            checked += 1;
        }
    }
    try std.testing.expect(checked > 0);
}

test "single-scalar GCB None pairs break across every generated property pair" {
    var checked: usize = 0;
    for (0..char_property_count) |next_index| {
        const next: Properties = .{ .value = readU32(char_property_offset + next_index * 4) };
        for (0..char_property_count) |previous_index| {
            const previous: Properties = .{ .value = readU32(char_property_offset + previous_index * 4) };
            if (!next.separatesSingleOther(previous)) continue;
            var state: GraphemeState = .{};
            try std.testing.expect(state.pushProperty(previous.graphemeProperty()));
            try std.testing.expect(state.pushProperty(next.graphemeProperty()));
            checked += 1;
        }
    }
    try std.testing.expect(checked > 0);
}
