//! Shell palettes; terminal colours remain owned by canonical presentation.
const c = @import("desktop");
const std = @import("std");
const themes = @import("themes.zig");

const Shared = @import("app_palette.zig").ForColor(c.SDL_Color);
/// The shared application palette in the SDL colour representation.
pub const Palette = Shared.Palette;
/// Resolve the named application palette.
pub const palette = Shared.palette;
/// Apply saved colour overrides to the named palette.
pub const resolve = Shared.resolve;
/// Compute a hover colour from the shared palette.
pub const hover = Shared.hover;
/// Compute the shared close-button hover colour.
pub const closeHover = Shared.closeHover;
/// Choose the shared contrasting label ink.
pub const contrastingInk = Shared.contrastingInk;
/// Resolve the selection colours from the palette.
pub const selection = Shared.selection;
const rgb = Shared.rgb;
const luminance = Shared.luminance;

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
    for ([_]c.SDL_Color{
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
