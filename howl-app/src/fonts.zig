//! Owns the desktop font recipe and shared native text owners per physical size.

const std = @import("std");
const win32 = @import("builtin").os.tag == .windows;
const c = if (win32) void else @import("fontconfig");
const desktop = if (win32) @import("win32_fonts.zig") else void;
const app_presentation = @import("presentation.zig");
const output = @import("howl_vt_output");
const canonical_vt = @import("howl_vt");
const fallback = @import("font_fallback.zig");

/// Owns the exact desktop regular/style/fallback recipe and supplies bounded presentation policy.
pub const Fonts = struct {
    allocator: std.mem.Allocator,
    // 0..3 styles; 4 Arabic; 5 CJK; 6 emoji; 7 Devanagari; 8 Bengali.
    paths: [9][]const u8 = @splat(""),
    // At most 8 tabs × 8 panes, plus one staged replacement size.
    stores: [65]?struct { pixels: u16, owner: *output.PresentationStore } = @splat(null),

    /// Resolves saved paths, then environment paths, then exact installed family/style matches; required faces fail explicitly.
    pub fn discover(allocator: std.mem.Allocator, env: *const std.process.Environ.Map, saved: [6][]const u8) !Fonts {
        var self: Fonts = .{ .allocator = allocator };
        errdefer self.deinit();
        const variables = [_][]const u8{ "HOWL_FONT", "HOWL_ITALIC_FONT", "HOWL_BOLD_FONT", "HOWL_BOLD_ITALIC_FONT", "HOWL_FALLBACK_FONT", "HOWL_SECONDARY_FALLBACK_FONT" };
        for (variables, 0..) |variable, index| {
            const explicit = if (saved[index].len != 0) saved[index] else env.get(variable);
            if (explicit) |path| {
                if (path.len == 0 or path.len >= 4096 or !std.fs.path.isAbsolute(path)) return error.InvalidFontPath;
                self.paths[index] = try allocator.dupe(u8, path);
            }
        }
        if (win32) try self.discoverWindows() else try self.discoverFontconfig();
        return self;
    }

    fn discoverFontconfig(self: *Fonts) !void {
        const patterns = [_][:0]const u8{
            "JetBrainsMono Nerd Font:style=Regular",
            "JetBrainsMono Nerd Font:style=Italic",
            "JetBrainsMono Nerd Font:style=Bold",
            "JetBrainsMono Nerd Font:style=Bold Italic",
            "Noto Sans Arabic",
            "Noto Sans CJK JP",
        };
        if (c.FcInit() == 0) return error.Fontconfig;
        const explicit_primary = self.paths[0].len != 0;
        for (patterns, 0..) |pattern, index| {
            if (self.paths[index].len != 0) continue;
            if (index >= 1 and index <= 3 and explicit_primary) continue;
            self.paths[index] = match(self.allocator, pattern) catch |failure| {
                if (index >= 1 and index <= 3) continue;
                return failure;
            };
        }
        const optional = [_][:0]const u8{
            "Noto Color Emoji",
            "Noto Sans Devanagari",
            "Noto Sans Bengali",
        };
        for (optional, 6..) |pattern, index| {
            self.paths[index] = match(self.allocator, pattern) catch |failure| switch (failure) {
                error.FontMissing => "",
                else => return failure,
            };
        }
    }

    fn useWindowsFamily(self: *Fonts, family: desktop.Family) !bool {
        var path: [desktop.path_limit]u8 = undefined;
        const regular = (try family.exact(.regular, &path)) orelse return false;
        self.paths[0] = try self.allocator.dupe(u8, regular.path);
        for ([_]desktop.Style{ .italic, .bold, .bold_italic }, 1..) |style, index| {
            if (self.paths[index].len != 0) continue;
            const file = (try family.exact(style, &path)) orelse continue;
            // The persisted recipe identifies a path, so a named variation
            // sharing the default face file cannot supply a distinct style.
            if (std.ascii.eqlIgnoreCase(file.path, self.paths[0])) continue;
            self.paths[index] = try self.allocator.dupe(u8, file.path);
        }
        return true;
    }

    fn discoverWindows(self: *Fonts) !void {
        var catalogue = try desktop.Catalogue.open();
        defer catalogue.close();
        if (self.paths[0].len == 0) {
            for ([_][]const u8{ "JetBrainsMono Nerd Font", "JetBrains Mono", "Consolas", "Cascadia Mono", "Courier New" }) |name| {
                var family = (try catalogue.named(name)) orelse continue;
                defer family.close();
                if (try self.useWindowsFamily(family)) break;
            }
            if (self.paths[0].len == 0) for (0..catalogue.count) |index| {
                var family = try catalogue.family(@intCast(index));
                defer family.close();
                if (try self.useWindowsFamily(family)) break;
            };
            if (self.paths[0].len == 0) return error.FontMissing;
        }
        const preferred = [_]struct { names: []const []const u8, scalar: u32, color: bool = false }{
            .{ .names = &.{ "Segoe UI", "Tahoma", "Arial" }, .scalar = 0x0627 },
            .{ .names = &.{ "MS Gothic", "Yu Gothic", "Meiryo", "Microsoft YaHei", "Malgun Gothic" }, .scalar = 0x65e5 },
            .{ .names = &.{"Segoe UI Emoji"}, .scalar = 0x1f600, .color = true },
            .{ .names = &.{ "Nirmala UI", "Mangal" }, .scalar = 0x0915 },
            .{ .names = &.{ "Nirmala UI", "Vrinda" }, .scalar = 0x0995 },
        };
        var path: [desktop.path_limit]u8 = undefined;
        for (preferred, 4..) |entry, index| {
            if (self.paths[index].len != 0) continue;
            var selected: ?desktop.File = null;
            for (entry.names) |name| {
                var family = (try catalogue.named(name)) orelse continue;
                defer family.close();
                selected = try family.covering(.regular, &.{entry.scalar}, entry.color, true, &path);
                if (selected != null) break;
            }
            const file = selected orelse (try catalogue.covering(.regular, &.{entry.scalar}, entry.color, true, &path)) orelse continue;
            // The dynamic resolver can admit nonzero collection indices on
            // demand; the static path recipe only represents face zero.
            for (self.paths[0..index]) |existing| {
                if (std.ascii.eqlIgnoreCase(file.path, existing)) break;
            } else self.paths[index] = try self.allocator.dupe(u8, file.path);
        }
    }

    /// Frees the owned path strings after all borrowers have retired.
    pub fn deinit(self: *Fonts) void {
        for (self.stores) |slot| if (slot) |store| output.releasePresentationStore(store.owner);
        for (self.paths) |path| if (path.len != 0) self.allocator.free(path);
        self.* = undefined;
    }

    /// Releases idle native owners. Live direct projections retain references.
    pub fn collect(self: *Fonts) void {
        for (&self.stores) |*slot| if (slot.*) |store| {
            if (output.presentationStoreReferences(store.owner) != 1) continue;
            output.releasePresentationStore(store.owner);
            slot.* = null;
        };
    }

    /// Borrows a matching text owner for the immediate construction/reconfigure
    /// call. Io must outlive all direct projections; do not retain this config across collect.
    pub fn config(self: *Fonts, io: std.Io, pixels: u16) (output.PresentationStoreInitError || error{PresentationStoreLimit})!app_presentation.Config {
        const shape_cache: @FieldType(output.StoreConfig, "shape_cache") = .{
            .entry_capacity = 256,
            .scalar_capacity = 512,
            .glyph_capacity = 512,
            .max_sequence_scalars = canonical_vt.scalar.maximum_scalars,
            .growth = .{ .entry_limit = 8192, .scalar_limit = 32768, .glyph_limit = 16384 },
        };
        for (self.stores) |slot| if (slot) |store| {
            if (store.pixels == pixels) return presentation(store.owner, shape_cache);
        };
        self.collect();
        var ordered_fallbacks: [5][]const u8 = undefined;
        var fallback_count: usize = 0;
        for (self.paths[4..]) |path| {
            if (path.len == 0) continue;
            ordered_fallbacks[fallback_count] = path;
            fallback_count += 1;
        }
        const fallbacks = ordered_fallbacks[0..fallback_count];
        for (&self.stores) |*slot| if (slot.* == null) {
            const owner = try output.initPresentationStore(self.allocator, io, .{
                .regular = .{ .path = .{ .primary = self.paths[0], .fallbacks = fallbacks, .size = .{ .pixels = pixels } } },
                .italic = if (self.paths[1].len == 0) null else .{ .path = .{ .primary = self.paths[1], .fallbacks = fallbacks, .size = .{ .pixels = pixels } } },
                .bold = if (self.paths[2].len == 0) null else .{ .path = .{ .primary = self.paths[2], .fallbacks = fallbacks, .size = .{ .pixels = pixels } } },
                .bold_italic = if (self.paths[3].len == 0) null else .{ .path = .{ .primary = self.paths[3], .fallbacks = fallbacks, .size = .{ .pixels = pixels } } },
                .fallback_factory = fallback.factory,
            }, .{ .shape_cache = shape_cache, .shaped_capacity = 32, .raster_bytes = 512 * 512 });
            slot.* = .{ .pixels = pixels, .owner = owner };
            return presentation(owner, shape_cache);
        };
        return error.PresentationStoreLimit;
    }

    fn presentation(owner: *output.PresentationStore, shape_cache: @FieldType(output.StoreConfig, "shape_cache")) app_presentation.Config {
        return .{
            .text = .{ .shared = owner },
            .box_drawing = .{ .dpi_x = .{ .numerator = 96, .denominator = 1 }, .dpi_y = .{ .numerator = 96, .denominator = 1 } },
            .shape_cache = shape_cache,
            .atlas = .{
                .width = 512,
                .height = 512,
                .color_height = 128,
                .entry_capacity = 256,
                .growth = .{ .entry_limit = 8192, .alpha_height_limit = 4096, .color_height_limit = 1024 },
            },
            .shaped_capacity = 32,
            .raster_bytes = 512 * 512,
        };
    }
};

fn match(allocator: std.mem.Allocator, pattern: [:0]const u8) ![]const u8 {
    const query = c.FcNameParse(pattern.ptr) orelse return error.FontPattern;
    defer c.FcPatternDestroy(query);
    if (c.FcConfigSubstitute(null, query, c.FcMatchPattern) == 0) return error.FontPattern;
    c.FcDefaultSubstitute(query);
    var result: c.FcResult = undefined;
    const found = c.FcFontMatch(null, query, &result) orelse return error.FontMissing;
    defer c.FcPatternDestroy(found);
    const colon = std.mem.indexOfScalar(u8, pattern, ':') orelse pattern.len;
    var family: [*c]u8 = null;
    if (c.FcPatternGetString(found, c.FC_FAMILY, 0, &family) != c.FcResultMatch or family == null or
        std.mem.indexOf(u8, std.mem.span(family), pattern[0..colon]) == null) return error.FontMissing;
    if (colon < pattern.len and std.mem.startsWith(u8, pattern[colon..], ":style=")) {
        var style: [*c]u8 = null;
        if (c.FcPatternGetString(found, c.FC_STYLE, 0, &style) != c.FcResultMatch or style == null or
            !std.mem.eql(u8, std.mem.span(style), pattern[colon + ":style=".len ..])) return error.FontStyleMissing;
    }
    var path: [*c]u8 = null;
    if (c.FcPatternGetString(found, c.FC_FILE, 0, &path) != c.FcResultMatch or path == null) return error.FontMissing;
    const text = std.mem.span(path);
    if (text.len == 0 or text.len >= 4096 or text[0] != '/') return error.InvalidFontPath;
    return allocator.dupe(u8, text);
}

test "saved font paths take precedence and remain owned after their input retires" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOWL_FONT", "/environment/regular");
    const original = "/saved/selection-proof.ttf";
    const paths: [6][]const u8 = @splat(original);
    var fonts = try Fonts.discover(a, &env, paths);
    defer fonts.deinit();
    for (fonts.paths[0..6]) |path| {
        try std.testing.expectEqualStrings(original, path);
        try std.testing.expect(path.ptr != original.ptr);
    }
}

test "Win32 desktop discovers real styled faces, shapes fallback glyphs and supplies the chooser" {
    if (!win32) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var fonts = try Fonts.discover(a, &env, @splat(""));
    defer fonts.deinit();
    try std.testing.expect(std.fs.path.isAbsolute(fonts.paths[0]));
    for (fonts.paths[0..4]) |path| {
        if (path.len == 0) continue;
        const face = try @import("wattle_text").FontSet.init(a, .{ .primary = path, .size = .{ .pixels = 15 } });
        defer face.deinit();
        std.debug.print("{s}: {any}\n", .{ path, face.metrics() });
    }
    for ([_]u16{ 8, 23, 30, 48 }) |pixels| {
        const sized = try fonts.config(io, pixels);
        const cell = output.presentationStoreCellSize(sized.text.shared);
        try std.testing.expect(cell.width != 0 and cell.height != 0);
    }
    const cfg = try fonts.config(io, 15);
    const store = cfg.text.shared;
    const owner = try output.Terminal.initShared(a, store, .{
        .cursor_stroke_pixels = cfg.cursor_stroke_pixels,
        .box_drawing = cfg.box_drawing,
        .atlas = cfg.atlas,
    });
    // zig-audit: acknowledge catch_unreachable
    // reason: The exact borrowed output lease is released before destroying the presentation owner.
    defer owner.deinit() catch unreachable;
    try owner.feed("Howl λ 日本 العربية 😀");
    try owner.flush();
    const held = try owner.hold();
    // zig-audit: acknowledge catch_unreachable
    // reason: Retire the exact live output lease before its owner.
    defer owner.release(held) catch unreachable;
    try std.testing.expect(held.snapshot.glyphs[0].len > 5);

    const context = fallback.factory.create(a) orelse return error.OutOfMemory;
    defer fallback.factory.destroy(context);
    const face_set = try @import("wattle_text").FontSet.init(a, .{ .primary = fonts.paths[0], .size = .{ .pixels = 15 } });
    defer face_set.deinit();
    const japanese = fallback.factory.find(context, .regular, &.{0x65e5}) orelse return error.FontMissing;
    try std.testing.expect(std.fs.path.isAbsolute(japanese.path));
    try std.testing.expect(try face_set.appendFallback(japanese, &.{0x65e5}));
    const emoji = fallback.factory.find(context, .regular, &.{0x1f600}) orelse return error.FontMissing;
    try std.testing.expect(std.fs.path.isAbsolute(emoji.path));
    try std.testing.expect(try face_set.appendFallback(emoji, &.{0x1f600}));

    var config = @import("config.zig").Config.defaults(a);
    defer config.deinit();
    const chooser = try @import("font_chooser.zig").Chooser.create(a, io, &config, .family, fonts.paths[0]);
    defer chooser.destroy(a);
    const selected = try chooser.selectedPath();
    try std.testing.expect(std.ascii.eqlIgnoreCase(selected, fonts.paths[0]));
    var chosen = try chooser.candidate(a, io);
    defer chosen.deinit();
    try std.testing.expect(std.ascii.eqlIgnoreCase(chosen.value.font.paths()[0], selected));
    std.debug.print("Win32 desktop regular={s}, chooser families={d}, glyphs={d}\n", .{ fonts.paths[0], chooser.count, held.snapshot.glyphs[0].len });
}

test "desktop presentation renders the full canonical cell scalar bound" {
    const a = std.testing.allocator;
    const vt = @import("howl_vt");
    const output_owner = @import("howl_vt_output");
    var fonts: Fonts = .{ .allocator = a };
    defer fonts.deinit();
    // The absent optional emoji face between existing and new optional faces
    // must not be passed as an empty path to the text engine.
    for ([_]usize{ 0, 4, 5, 7, 8 }) |index| fonts.paths[index] = try a.dupe(u8, @import("test_fonts").primary_font);
    const config = try fonts.config(std.testing.io, 15);
    var bytes: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    for ([_]usize{ 16, 17, vt.scalar.maximum_scalars }, 1..) |count, row| {
        try writer.print("\x1b[{d};1Ha", .{row});
        for (1..count) |_| try writer.writeAll("\xcc\x81");
    }
    const store = switch (config.text) {
        .shared => |value| value,
        .private => return error.ExpectedSharedStore,
    };
    const owner = try output_owner.Terminal.initShared(a, store, .{
        .cursor_stroke_pixels = config.cursor_stroke_pixels,
        .box_drawing = config.box_drawing,
        .atlas = config.atlas,
    });
    // zig-audit: acknowledge catch_unreachable
    // reason: This test releases its only output lease before owner cleanup.
    defer owner.deinit() catch unreachable;
    try owner.feed(writer.buffered());
    try owner.flush();
    const held = try owner.hold();
    // zig-audit: acknowledge catch_unreachable
    // reason: The test releases the exact live lease returned by this owner.
    defer owner.release(held) catch unreachable;
    for ([_]usize{ 16, 17, vt.scalar.maximum_scalars }, 0..) |count, row| {
        var scalars: [vt.scalar.maximum_scalars]u21 = undefined;
        const actual = owner.observation().semanticView(0).cellScalarsAt(@intCast(row), 0, &scalars);
        try std.testing.expectEqual(count, actual.len);
        try std.testing.expectEqual(@as(u21, 'a'), actual[0]);
        for (actual[1..]) |value| try std.testing.expectEqual(@as(u21, 0x0301), value);
        try std.testing.expect(held.snapshot.glyphs[row].len != 0);
    }
}
