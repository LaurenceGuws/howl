//! Application chrome uses the same colour type as terminal drawing commands.
const std = @import("std");
const colors = @import("colors.zig");
const themes = @import("themes.zig");

const Color = @import("howl_vt_output_commands").Color;
/// Existing application palettes; terminal colours remain canonical VT presentation policy.
pub const Palette = struct {
    window: Color,
    title: Color,
    active: Color,
    idle: Color,
    panel: Color,
    border: Color,
    text: Color,
    muted: Color,
    accent: Color,
};
/// Resolves exact legacy or family ids; unknown ids fail rather than falling back.
pub fn palette(id: []const u8) error{InvalidTheme}!Palette {
    if (std.mem.eql(u8, id, "howl_dark")) return .{
        // Ayu-like charcoal surfaces, with the Howl logo's orange accent.
        .window = rgb(0, 0, 0),
        .title = rgb(11, 14, 20),
        .active = rgb(58, 39, 20),
        .idle = rgb(22, 21, 20),
        .panel = rgb(11, 14, 20),
        .border = rgb(60, 48, 34),
        .text = rgb(191, 189, 182),
        .muted = rgb(138, 145, 155),
        .accent = rgb(254, 140, 1),
    };
    if (std.mem.eql(u8, id, "slate")) return .{
        .window = rgb(21, 23, 28),
        .title = rgb(34, 37, 44),
        .active = rgb(52, 57, 68),
        .idle = rgb(39, 43, 51),
        .panel = rgb(18, 21, 26),
        .border = rgb(76, 84, 98),
        .text = rgb(229, 232, 238),
        .muted = rgb(156, 165, 178),
        .accent = rgb(254, 140, 1),
    };
    if (std.mem.eql(u8, id, "high_contrast")) return .{
        .window = rgb(0, 0, 0),
        .title = rgb(0, 0, 0),
        .active = rgb(32, 32, 32),
        .idle = rgb(8, 8, 8),
        .panel = rgb(0, 0, 0),
        .border = rgb(200, 200, 200),
        .text = rgb(255, 255, 255),
        .muted = rgb(200, 200, 200),
        .accent = rgb(255, 210, 64),
    };
    if (themes.find(id)) |preset| {
        var result: Palette = undefined;
        inline for (@typeInfo(themes.Chrome).@"struct".field_names) |field| {
            const value = @field(preset.app, field);
            @field(result, field) = rgb(@truncate(value >> 16), @truncate(value >> 8), @truncate(value));
        }
        return result;
    }
    return error.InvalidTheme;
}
/// Construct the selected opaque RGB palette colour.
pub fn rgb(r: u8, g: u8, b: u8) Color {
    return .{ .r = r, .g = g, .b = b, .a = 255 };
}

/// Resolves chrome overrides independently of every terminal palette and program color.
pub fn resolve(id: []const u8, overrides: colors.Application) error{ InvalidTheme, InvalidColor }!Palette {
    var result = try palette(id);
    inline for (@typeInfo(colors.Application).@"struct".field_names) |field| {
        const value = @field(overrides, field);
        if (value.len != 0) {
            const parsed = try colors.parse(value);
            @field(result, field) = .{ .r = parsed.r, .g = parsed.g, .b = parsed.b, .a = 255 };
        }
    }
    return result;
}

/// Small neutral light tint shared by pointer-hover surfaces.
pub fn hover(base: Color) Color {
    return .{ .r = @intCast((@as(u16, base.r) * 9 + 255) / 10), .g = @intCast((@as(u16, base.g) * 9 + 255) / 10), .b = @intCast((@as(u16, base.b) * 9 + 255) / 10), .a = 255 };
}
/// A restrained rose cast for the window-close hover, blended from the same
/// neutral hover so it stays legible across different application palettes.
pub fn closeHover(base: Color) Color {
    const neutral = hover(base);
    return .{ .r = @intCast((@as(u16, neutral.r) * 7 + 216) / 8), .g = @intCast((@as(u16, neutral.g) * 7 + 64) / 8), .b = @intCast((@as(u16, neutral.b) * 7 + 120) / 8), .a = 255 };
}
/// Host-owned black/white fallback meets WCAG contrast for any opaque RGB,
/// shared by application selected items and terminal selected text pixels.
pub fn contrastingInk(background: Color) Color {
    const ink = colors.contrastingInk(.{ .r = background.r, .g = background.g, .b = background.b });
    return rgb(ink.r, ink.g, ink.b);
}
/// Text selection has its own contrasting ink; list-active colors are not text-selection roles.
pub fn selection(value: Palette) struct { background: Color, foreground: Color } {
    const background = value.accent;
    return .{ .background = background, .foreground = contrastingInk(background) };
}
/// Compute the palette colour's relative luminance.
pub fn luminance(color: Color) f64 {
    return colors.luminance(.{ .r = color.r, .g = color.g, .b = color.b });
}

test "every application preset resolves independently and preserves role overrides" {
    for (themes.app_ids) |id| {
        const base = try palette(id);
        const edited = try resolve(id, .{ .accent = "#123456" });
        try std.testing.expectEqual(base.window, edited.window);
        try std.testing.expectEqual(rgb(0x12, 0x34, 0x56), edited.accent);
    }
    try std.testing.expectError(error.InvalidTheme, palette("howl_light"));
    try std.testing.expectError(error.InvalidTheme, palette("unknown"));
}

test "every theme has contrasting selected text and a neutral brighter hover tint" {
    for (themes.app_ids) |id| {
        const value = try palette(id);
        const selected = selection(value);
        const a = luminance(selected.background);
        const b = luminance(selected.foreground);
        try std.testing.expect((@max(a, b) + 0.05) / (@min(a, b) + 0.05) >= 4.5);
        const tint = hover(value.idle);
        try std.testing.expect(tint.r >= value.idle.r and tint.g >= value.idle.g and tint.b >= value.idle.b);
        try std.testing.expect(luminance(tint) > luminance(value.idle));
    }
}
test "shared selected-text fallback keeps perceptual contrast for theme and RGB extremes" {
    for ([_]Color{
        rgb(0, 0, 0),     rgb(255, 255, 255), rgb(119, 119, 119),
        rgb(255, 190, 0), rgb(40, 60, 100),   rgb(160, 60, 160),
    }) |background| {
        const ink = contrastingInk(background);
        const a = luminance(background);
        const b = luminance(ink);
        try std.testing.expect((@max(a, b) + 0.05) / (@min(a, b) + 0.05) >= 4.5);
    }
}

test "window close hover adds a subtle rose cast without changing neutral hover" {
    const base = (try palette("howl_dark")).title;
    try std.testing.expectEqual(rgb(35, 38, 43), hover(base));
    try std.testing.expectEqual(rgb(57, 41, 52), closeHover(base));
    try std.testing.expectEqual(rgb(35, 38, 43), hover(base));
}
