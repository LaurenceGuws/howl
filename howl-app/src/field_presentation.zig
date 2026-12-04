//! One retained application field view. Editing and committed bytes stay
//! with the actual widget; Wattle owns shaping, mapping and glyph pixels.
const std = @import("std");
const render = @import("wattle_render");
const ui = @import("wattle_ui");
const text = @import("wattle_text");
const visual = @import("wattle_text_visual");
const shared = @import("wattle_ui_editor");
const compose = @import("wattle_ui_composition");
const grapheme = @import("wattle_ui_grapheme_editor");
const widgets = @import("widgets.zig");
const Color = @import("howl_vt_output_commands").Color;
const Palette = @import("app_palette.zig").ForColor(Color);

/// Maximum committed Settings value plus the existing 1024-byte preedit.
pub const max_field_bytes = 5120;

/// One copied provider composition, with exact UTF-8 byte cursor offsets.
pub const Preedit = struct {
    bytes: [1024]u8 = undefined,
    len: usize = 0,
    cursor: ?[2]u32 = null,

    /// Clear without mutating a committed editor.
    pub fn clear(self: *Preedit) void {
        self.len = 0;
        self.cursor = null;
    }

    /// Copy an already admitted complete provider value.
    pub fn set(self: *Preedit, bytes: []const u8, cursor: ?[2]u32) !void {
        if (bytes.len > self.bytes.len) return error.PreeditLimit;
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidPreedit;
        if (cursor) |range| {
            // zig-audit: acknowledge discard
            // reason: Only validate the scalar positions; no editor is adopted.
            _ = try shared.Editor.init(bytes, range[0], range[1]);
        }
        @memcpy(self.bytes[0..bytes.len], bytes);
        self.len = bytes.len;
        self.cursor = cursor;
    }
};

/// Explicit layout refusal may paint a diagnostic; infrastructure errors
/// are not hidden by switching to a different renderer or text engine.
// zig-audit: acknowledge anyerror
// reason: Classifies the complete presentation error union without swallowing infrastructure failures.
pub fn isPresentationRefusal(failure: anyerror) bool {
    return switch (failure) {
        error.LineLimit, error.DisplayLimit, error.MissingGlyph, error.UnsupportedFormatting, error.UnknownScript, error.ConflictingScripts, error.AmbiguousScript, error.UnattachedControl, error.SplitGraphemeLevel, error.NonContiguousItem, error.BracketLimit, error.SubstitutionBoundary, error.UnsupportedGeometry, error.UnavailableCaret, error.UnavailableBoundary, error.InsufficientGlyphs, error.InsufficientRuns, error.InsufficientCarets, error.InsufficientStops => true,
        else => false,
    };
}

/// Display offsets and one exact retained visual caret.
pub const Content = struct {
    line: visual.Line,
    caret: visual.Stop,
    selection: ?[2]u32 = null,
    underline: ?[2]u32 = null,
    show_caret: bool = true,
};

fn roundedBoundary(bytes: []const u8, offset: usize, direction: shared.Direction) !usize {
    return if (try grapheme.isBoundary(bytes, offset)) offset else try grapheme.adjacent(bytes, offset, direction);
}

fn rgb(c: Color) render.Rgb {
    return .{ .red = c.r, .green = c.g, .blue = c.b };
}

/// Stable caller-owned visual retention. One lazy workspace is reused
/// serially; all borrows retire before the selected painter changes.
pub const Workspace = struct {
    allocator: std.mem.Allocator,
    bytes: [max_field_bytes]u8 = undefined,
    glyphs: [visual.max_glyphs]text.Glyph = undefined,
    runs: [visual.max_runs]visual.Run = undefined,
    stops: [visual.max_stops]visual.Stop = undefined,
    boundaries: [visual.max_boundaries]visual.Boundary = undefined,
    storage: visual.Storage = undefined,
    scratch: visual.Scratch = .{},
    composed: [max_field_bytes]u8 = undefined,
    substituted: [max_field_bytes]u8 = undefined,
    edges: [visual.max_boundaries]ui.display.Edge = undefined,
    cache_source: [max_field_bytes]u8 = undefined,
    cache_len: usize = 0,
    projection: ?ui.display.Projection = null,
    value: ?visual.Line = null,

    /// Allocate only when a real field is needed; no font or renderer owner.
    pub fn create(allocator: std.mem.Allocator) !*Workspace {
        const self = try allocator.create(Workspace);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator };
        self.storage = try visual.Storage.init(&self.bytes, &self.glyphs, &self.runs, &self.stops, &self.boundaries);
        return self;
    }

    /// Retire caller retention before the borrowed painter is destroyed.
    pub fn destroy(self: *Workspace) void {
        self.allocator.destroy(self);
    }

    /// Prepare the exact display value, preserving a source/display map
    /// for missing graphemes. Unsupported controls remain explicit errors.
    // zig-audit: acknowledge anytype
    // reason: The compile-time selected painter owns its exact renderer and canvas.
    pub fn prepare(self: *Workspace, painter: anytype, source: []const u8) !visual.Line {
        const options: visual.Options = .{ .missing_carets = .interpolate };
        if (self.value) |prior| {
            if (std.mem.eql(u8, source, self.cache_source[0..self.cache_len])) {
                if (try painter.matchesVisual(prior, if (self.projection) |p| p.bytes else source, options)) return prior;
            }
        }
        self.value = null;
        self.projection = null;
        if (source.len > self.cache_source.len) return error.LineLimit;
        const value = painter.prepareVisual(&self.storage, &self.scratch, source, options) catch |failure| switch (failure) {
            error.MissingGlyph => blk: {
                const p = try painter.projectMissing(source, &self.substituted, &self.edges);
                self.projection = p;
                break :blk try painter.prepareVisual(&self.storage, &self.scratch, p.bytes, options);
            },
            else => return failure,
        };
        if (!try value.complete()) return error.UnavailableCaret;
        @memcpy(self.cache_source[0..source.len], source);
        self.cache_len = source.len;
        self.value = value;
        return value;
    }

    fn offset(self: *const Workspace, source: usize) !u32 {
        if (source > self.cache_len) return error.InvalidRange;
        if (self.projection) |p| return p.displayOffset(@intCast(source));
        return @intCast(source);
    }

    /// Compose at exact scalar offsets. Presentation-only grapheme rounding
    /// never changes source selection, even after provider byte deletion.
    // zig-audit: acknowledge anytype
    // reason: The compile-time selected painter owns its exact renderer and canvas.
    pub fn content(self: *Workspace, painter: anytype, source: []const u8, edit: widgets.Text, preedit: ?*const Preedit) !Content {
        const selected = try edit.editor.selected(source);
        if (preedit) |p| {
            if (p.len != 0) {
                const cursor: ?shared.Range = if (p.cursor) |range| .{ .start = @min(range[0], range[1]), .end = @max(range[0], range[1]) } else null;
                const projected = try compose.project(source, edit.editor, .{ .bytes = p.bytes[0..p.len], .cursor = cursor }, &self.composed);
                const line = try self.prepare(painter, projected.bytes);
                const at = if (projected.cursor) |range| if (p.cursor.?[1] < p.cursor.?[0]) range.start else range.end else projected.highlight.end;
                return .{
                    .line = line,
                    .caret = try line.caret(try self.offset(at), .downstream),
                    .selection = if (projected.cursor) |range| if (range.start != range.end) .{ try self.offset(range.start), try self.offset(range.end) } else null else null,
                    .underline = .{ try self.offset(projected.highlight.start), try self.offset(projected.highlight.end) },
                    .show_caret = projected.cursor != null,
                };
            }
        }
        const line = try self.prepare(painter, source);
        const at = if (selected) |range|
            try roundedBoundary(source, edit.editor.cursor, if (edit.editor.cursor == range.start) .previous else .next)
        else
            try roundedBoundary(source, edit.editor.cursor, .next);
        return .{
            .line = line,
            .caret = try line.caret(try self.offset(at), if (edit.affinity == .upstream) .upstream else .downstream),
            .selection = if (selected) |range| .{
                try self.offset(try roundedBoundary(source, range.start, .previous)),
                try self.offset(try roundedBoundary(source, range.end, .next)),
            } else null,
        };
    }

    /// Hit a visible committed caret, returning the original source byte.
    /// Caller must retire active preedit instead of reinterpreting its ink.
    // zig-audit: acknowledge anytype
    // reason: The compile-time selected painter owns its exact renderer and canvas.
    pub fn hit(self: *Workspace, painter: anytype, source: []const u8, physical_x: f32) !visual.Stop {
        if (!std.math.isFinite(physical_x)) return error.InvalidGeometry;
        const line = try self.prepare(painter, source);
        var point = try line.hitTest(@intFromFloat(std.math.clamp(@as(f64, physical_x) * 64, -2147483648, 2147483647)));
        if (self.projection) |p| point.byte = try p.sourceOffset(point.byte);
        return point;
    }

    /// Draw one clipped physical field using the selected painter's
    /// retained glyph cache. Scroll remains in the existing logical units.
    /// Returned candidate anchor is physical root geometry.
    // zig-audit: acknowledge anytype
    // reason: The compile-time selected painter owns its exact renderer and canvas.
    pub fn paint(self: *Workspace, painter: anytype, inner: @typeInfo(@TypeOf(painter)).pointer.child.Canvas, source: []const u8, edit: *widgets.Text, preedit: ?*const Preedit, placeholder: []const u8, colors: Palette.Palette, scale: f32, active: bool, focused: bool) !render.FractionalRect {
        if (!std.math.isFinite(scale) or scale <= 0 or !std.math.isFinite(edit.scroll)) return error.InvalidGeometry;
        const width: f32 = @floatFromInt(inner.bounds.width);
        const height: f32 = @floatFromInt(inner.bounds.height);
        if (width < 1 or height < 1) return error.InvalidGeometry;
        const value = try self.content(painter, source, edit.*, if (active) preedit else null);
        const advance = painter.logicalPosition(try value.line.width());
        const caret_x = painter.logicalPosition(value.caret.x);
        const caret_width = @min(width, @max(1, scale));
        const available = @max(0, width - caret_width);
        const maximum = @max(0, advance - available);
        var next = std.math.clamp(edit.scroll * scale, 0, maximum);
        if (caret_x < next) next = caret_x;
        if (caret_x > next + available) next = caret_x - available;
        next = std.math.clamp(next, 0, maximum);
        const origin = -next;
        const y = @min(height - 1, @round(3 * scale));
        const caret_height = @min(height - y, @max(1, @round(18 * scale)));
        const underline_y = @min(height - 1, y + caret_height);
        if (source.len == 0 and (preedit == null or preedit.?.len == 0 or !active))
            try painter.draw(inner, placeholder, rgb(colors.muted), origin, y)
        else
            try painter.drawVisual(inner, value.line, rgb(colors.text), origin, y);
        var intervals: [visual.max_runs]visual.Interval = undefined;
        if (active) if (value.selection) |range| {
            const selected = Palette.selection(colors);
            for (try value.line.selection(range[0], range[1], &intervals)) |span| {
                // The physical pixel rectangle is the exact shared fill
                // and recolor clip; no double-blended antialiasing.
                const left: i32 = @intFromFloat(@round(std.math.clamp(origin + painter.logicalPosition(span.left), 0, width)));
                const right: i32 = @intFromFloat(@round(std.math.clamp(origin + painter.logicalPosition(span.right), 0, width)));
                if (right <= left) continue;
                const clipped = try inner.child(.{ .x = left, .y = 0, .width = @intCast(right - left), .height = inner.bounds.height });
                try clipped.fill(rgb(selected.background));
                try painter.drawVisual(clipped, value.line, rgb(selected.foreground), origin - @as(f32, @floatFromInt(left)), y);
            }
        };
        if (value.underline) |range| for (try value.line.selection(range[0], range[1], &intervals)) |span| {
            const left = painter.logicalPosition(span.left);
            const right = painter.logicalPosition(span.right);
            try inner.fillFractionalRect(.{ .x = origin + left, .y = underline_y, .width = right - left, .height = @min(height - underline_y, caret_width) }, rgb(colors.accent));
        };
        const x = std.math.clamp(origin + caret_x, 0, available);
        if (active and focused and value.show_caret)
            try inner.fillFractionalRect(.{ .x = x, .y = y, .width = caret_width, .height = caret_height }, rgb(colors.accent));
        edit.scroll = next / scale;
        return .{
            .x = @as(f64, @floatFromInt(inner.bounds.x)) + x,
            .y = @as(f64, @floatFromInt(inner.bounds.y)) + y,
            .width = caret_width,
            .height = caret_height,
        };
    }
};

test "actual retained field handles joined composition, hidden caret and source mapping" {
    const a = std.testing.allocator;
    const renderer = try render.Renderer.init(a, .{ .limits = .{ .max_textures = 192, .max_texture_bytes = 65536, .max_total_texture_bytes = 2 * 1024 * 1024 } });
    defer renderer.deinit();
    const painter = try ui.Painter.init(a, renderer, .{ .font_size = 15 });
    defer painter.deinit();
    const w = try Workspace.create(a);
    defer w.destroy();
    var preedit: Preedit = .{};
    try preedit.set("\xcc\x81", .{ 0, 0 });
    var edit: widgets.Text = .{ .editor = try shared.Editor.init("e", 1, null) };
    const joined = try w.content(painter, "e", edit, &preedit);
    try std.testing.expectEqual(@as(u32, 3), joined.caret.byte);
    try std.testing.expectEqual(@as(?[2]u32, .{ 0, 3 }), joined.underline);
    try std.testing.expectEqual(@as(usize, 2), (try joined.line.logicalBoundaries()).len);
    const palette = try Palette.palette("howl_dark");
    var pixels: [320 * 32 * 4]u8 = undefined;
    var reference: [320 * 32 * 4]u8 = undefined;
    const target = try render.Target.init(&pixels, .{ .width_px = 320, .height_px = 32, .stride_bytes = 1280, .max_bytes = pixels.len });
    var anchor: render.FractionalRect = undefined;
    var usage: render.Usage = undefined;
    for (0..3) |i| {
        if (i == 2) try preedit.set("\xcc\x81", null);
        const frame = try renderer.begin(target, null);
        try frame.clear(rgb(palette.panel));
        const inner = try (try frame.canvas()).child(.{ .x = 7, .y = 3, .width = 306, .height = 26 });
        const actual = try w.paint(painter, inner, "e", &edit, &preedit, "", palette, 1, true, true);
        try frame.end();
        const ref_target = try render.Target.init(&reference, .{ .width_px = 320, .height_px = 32, .stride_bytes = 1280, .max_bytes = reference.len });
        const ref_frame = try renderer.begin(ref_target, null);
        try ref_frame.clear(rgb(palette.panel));
        const ref_inner = try (try ref_frame.canvas()).child(.{ .x = 7, .y = 3, .width = 306, .height = 26 });
        const width = try painter.width("e\xcc\x81");
        try painter.draw(ref_inner, "e\xcc\x81", rgb(palette.text), 0, 3);
        try ref_inner.fillFractionalRect(.{ .x = 0, .y = 21, .width = width, .height = 1 }, rgb(palette.accent));
        if (i != 2) try ref_inner.fillFractionalRect(.{ .x = width, .y = 3, .width = 1, .height = 18 }, rgb(palette.accent));
        try ref_frame.end();
        try std.testing.expectEqualSlices(u8, &reference, &pixels);
        if (i == 0) {
            anchor = actual;
            usage = renderer.usage();
        } else {
            try std.testing.expectEqual(anchor, actual);
            try std.testing.expectEqualDeep(usage, renderer.usage());
        }
    }
    try std.testing.expectEqual(@as(usize, 1), edit.editor.cursor);
    const mapped = try w.prepare(painter, "a漢e\xcc\x81");
    const pos = painter.logicalPosition((try mapped.caret(2, .downstream)).x);
    try std.testing.expectEqual(@as(u32, 4), (try w.hit(painter, "a漢e\xcc\x81", pos)).byte);
}

test "actual painter admits full 5119 byte composed settings field without truncation" {
    const a = std.testing.allocator;
    const renderer = try render.Renderer.init(a, .{ .limits = .{ .max_textures = 192, .max_texture_bytes = 65536, .max_total_texture_bytes = 2 * 1024 * 1024 } });
    defer renderer.deinit();
    const painter = try ui.Painter.init(a, renderer, .{ .font_size = 15 });
    defer painter.deinit();
    const w = try Workspace.create(a);
    defer w.destroy();
    const source: [4095]u8 = @splat('e');
    var preedit: Preedit = .{};
    const composing: [1024]u8 = @splat('f');
    try preedit.set(&composing, .{ 1024, 1024 });
    var edit: widgets.Text = .{ .editor = try shared.Editor.init(&source, source.len, null) };
    const value = try w.content(painter, &source, edit, &preedit);
    try std.testing.expectEqual(@as(u32, 5119), value.caret.byte);
    try std.testing.expectEqual(@as(usize, 5120), (try value.line.logicalBoundaries()).len);
    painter.releaseVisualScratch();
    try std.testing.expect(try painter.matchesVisual(value.line, w.composed[0..5119], .{ .missing_carets = .interpolate }));

    const palette = try Palette.palette("howl_dark");
    var pixels: [336 * 32 * 4]u8 = undefined;
    const target = try render.Target.init(&pixels, .{ .width_px = 336, .height_px = 32, .stride_bytes = 1344, .max_bytes = pixels.len });
    const frame = try renderer.begin(target, null);
    try frame.clear(rgb(palette.panel));
    const inner = try (try frame.canvas()).child(.{ .x = 7, .y = 3, .width = 322, .height = 26 });
    const anchor = try w.paint(painter, inner, &source, &edit, &preedit, "", palette, 1, true, true);
    try frame.end();
    try std.testing.expectEqual(@as(f64, 328), anchor.x);
    try std.testing.expect(edit.scroll > 1000);
    try std.testing.expectEqual(@as(usize, source.len), edit.editor.cursor);
    const changed = try w.prepare(painter, &source);
    try std.testing.expectEqual(@as(usize, 4096), (try changed.logicalBoundaries()).len);
}
