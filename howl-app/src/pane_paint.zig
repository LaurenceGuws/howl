//! Singular app presentation policy over an immutable VT output cut.
//! Backends own storage and submission, not row/selection/cursor order.
const std = @import("std");
const output_commands = @import("howl_vt_output_commands");
const output_limits = @import("howl_vt_output_limits");
const Snapshot = @import("howl_vt_output").Snapshot;
const cursor_effects = @import("cursor.zig");
const selection = @import("selection.zig");
const colors = @import("colors.zig");

/// Host focus/blink composition over one immutable cursor frame.
pub const CursorDisplay = enum { shown, hidden, outline };

/// Only a solid covering the entire surface can replace the black matte.
pub fn opaqueBackground(snapshot: *const Snapshot) bool {
    const base = switch (snapshot.background) {
        .solid => |solid| solid,
        else => return false,
    };
    return base.color.a == 255 and base.rect.x == 0 and base.rect.y == 0 and
        base.rect.width == snapshot.surface.width and base.rect.height == snapshot.surface.height;
}

/// Check the dense resource identities before any backend mutation.
pub fn validateResources(snapshot: *const Snapshot) !void {
    if (snapshot.graphics.images.len > output_limits.maximum_output_images) return error.ResourceLimit;
    if (@backingInt(snapshot.resource.resource) != 1) return error.InvalidResidency;
    if (snapshot.color_resource) |resource|
        if (@backingInt(resource.resource) != 2) return error.InvalidResidency;
    for (snapshot.graphics.images, 0..) |image, index|
        if (@backingInt(image.resource.resource) != output_limits.first_image_resource + index)
            return error.InvalidResidency;
}

/// Exact retained content revision and row validity. Only accepted
/// repairs advance it; partial failure forces a complete repaint.
pub const Damage = struct {
    content_revision: ?u64 = null,
    text_blink_visible: ?bool = null,
    visual_context: ?u64 = null,
    row_origin: u16 = 0,
    row_count: u16 = 0,
    row_generations: [output_limits.maximum_rows]u64 = @splat(0),

    /// Invalidate metadata without freeing a possibly bound target.
    pub fn invalidate(self: *Damage) void {
        self.content_revision = null;
        self.visual_context = null;
        self.text_blink_visible = null;
    }

    /// Cursor and selection-only changes need no content repair.
    pub fn needsRepair(self: *const Damage, snapshot: *const Snapshot) bool {
        return self.content_revision != snapshot.content_revision or self.text_blink_visible != snapshot.text_blink_visible;
    }

    /// Issue existing full/row/narrow/text-blink repair decisions.
    /// The sink clears the indicated region before painting when asked.
    // zig-audit: acknowledge anytype
    // reason: The concrete selected backend owns its checked target and synchronous repair submission.
    pub fn repair(self: *Damage, snapshot: *const Snapshot, sink: anytype) !void {
        errdefer self.invalidate();
        const opaque_background = opaqueBackground(snapshot);
        if (self.content_revision != snapshot.content_revision) {
            const full = self.content_revision == null or self.visual_context != snapshot.visual_context or self.row_origin != snapshot.row_origin or self.row_count != snapshot.rows or
                (self.text_blink_visible != null and self.text_blink_visible.? != snapshot.text_blink_visible);
            if (full) {
                try sink.repairRange(0, snapshot.rows, null, false, !opaque_background);
            } else {
                const consecutive = if (self.content_revision) |previous|
                    snapshot.content_revision > previous and snapshot.content_revision - previous == 1
                else
                    false;
                var row: u16 = 0;
                while (row < snapshot.rows) {
                    if (self.row_generations[row] == snapshot.row_generations[row]) {
                        row += 1;
                        continue;
                    }
                    if (consecutive) if (snapshot.row_damage[row]) |band| {
                        const first = row;
                        row += 1;
                        if (band.first != band.after) try sink.repairRange(first, row, .{
                            .x = band.first,
                            .y = @intCast(@as(u32, first) * snapshot.cell_height),
                            .width = band.after - band.first,
                            .height = snapshot.cell_height,
                        }, true, !opaque_background);
                        continue;
                    };
                    const first = row;
                    row += 1;
                    while (row < snapshot.rows and self.row_generations[row] != snapshot.row_generations[row] and (!consecutive or snapshot.row_damage[row] == null)) row += 1;
                    try sink.repairRange(first, row, .{
                        .x = 0,
                        .y = @intCast(@as(u32, first) * snapshot.cell_height),
                        .width = snapshot.surface.width,
                        .height = (row - first) * snapshot.cell_height,
                    }, false, !opaque_background);
                }
            }
            self.visual_context = snapshot.visual_context;
            self.row_origin = snapshot.row_origin;
            self.row_count = snapshot.rows;
            @memcpy(self.row_generations[0..snapshot.rows], snapshot.row_generations[0..snapshot.rows]);
            self.content_revision = snapshot.content_revision;
        } else if (self.text_blink_visible != null and self.text_blink_visible.? != snapshot.text_blink_visible) {
            var row: u16 = 0;
            while (row < snapshot.rows) {
                if (!snapshot.text_blink_rows[row]) {
                    row += 1;
                    continue;
                }
                const first = row;
                row += 1;
                while (row < snapshot.rows and snapshot.text_blink_rows[row]) row += 1;
                try sink.repairRange(first, row, .{
                    .x = 0,
                    .y = @intCast(@as(u32, first) * snapshot.cell_height),
                    .width = snapshot.surface.width,
                    .height = (row - first) * snapshot.cell_height,
                }, false, !opaque_background);
            }
        }
        self.text_blink_visible = snapshot.text_blink_visible;
    }
};

/// Walk the exact immutable content stacking order. Row-local commands
/// keep their physical row origin. A single narrow row can supply its
/// admitted glyph range. Cursor ink belongs to the later overlay pass.
// zig-audit: acknowledge anytype
// reason: The backend-specific sink accepts only immutable command facts.
pub fn content(sink: anytype, snapshot: *const Snapshot, first: u16, end: u16, band_glyphs: ?[]const output_commands.Command) !void {
    if (first > end or end > snapshot.rows) return error.InvalidRows;
    std.debug.assert(band_glyphs == null or end - first == 1);
    try sink.emit(0, snapshot.background);
    for (snapshot.graphics.deep) |command| try sink.emit(0, command);
    if (!try sink.drawGrid()) {
        for (first..end) |row| {
            const y: i32 = @intCast(row * snapshot.cell_height);
            for (snapshot.backgrounds[row]) |command| try sink.emit(y, command);
        }
    }
    for (snapshot.graphics.negative) |command| try sink.emit(0, command);
    for (first..end) |row| {
        const y: i32 = @intCast(row * snapshot.cell_height);
        for (snapshot.decorations[row]) |command| {
            if (!snapshot.text_blink_visible and output_commands.blinks(command)) continue;
            try sink.emit(y, command);
        }
    }
    for (first..end) |row| {
        const y: i32 = @intCast(row * snapshot.cell_height);
        try sink.glyphs(y, band_glyphs orelse snapshot.glyphs[row], snapshot.text_blink_visible);
    }
    for (snapshot.graphics.positive) |command| try sink.emit(0, command);
}

/// Paint the accepted selection above retained content, below cursor.
/// Exact selected spans and clipped ink keep intrinsic colour pixels.
// zig-audit: acknowledge anytype
// reason: The selected backend sink paints only admitted overlay commands.
pub fn selected(sink: anytype, snapshot: *const Snapshot, paint: *const selection.Paint) !void {
    if (paint.rows == 0) return;
    std.debug.assert(snapshot.cell_width != 0 and snapshot.cell_height != 0);
    const rows = @min(paint.rows, snapshot.rows);
    const columns = @min(snapshot.cols, output_limits.maximum_columns);
    const background = snapshot.selection_background;
    const foreground = snapshot.selection_foreground orelse if (background) |chosen| colors.contrastingInk(chosen) else null;
    const tint: output_commands.Color = if (background) |chosen|
        .{ .r = chosen.r, .g = chosen.g, .b = chosen.b, .a = 255 }
    else
        .{ .r = 180, .g = 180, .b = 180, .a = 100 };
    for (0..rows) |row| {
        var col: usize = 0;
        while (col < columns) {
            if (!paint.contains(row, col)) {
                col += 1;
                continue;
            }
            const first = col;
            while (col < columns and paint.contains(row, col)) : (col += 1) {}
            try sink.fill(.{
                .x = @intCast(first * snapshot.cell_width),
                .y = @intCast(row * snapshot.cell_height),
                .width = @intCast((col - first) * snapshot.cell_width),
                .height = snapshot.cell_height,
            }, tint);
        }
    }
    if (foreground) |selected_rgb| {
        const ink: output_commands.Color = .{ .r = selected_rgb.r, .g = selected_rgb.g, .b = selected_rgb.b, .a = 255 };
        for (0..rows) |row| {
            var col: usize = 0;
            while (col < columns) {
                if (!paint.contains(row, col)) {
                    col += 1;
                    continue;
                }
                const first = col;
                while (col < columns and paint.contains(row, col)) : (col += 1) {}
                const selected_rect: output_commands.Rect = .{
                    .x = @intCast(first * snapshot.cell_width),
                    .y = 0,
                    .width = @intCast((col - first) * snapshot.cell_width),
                    .height = snapshot.cell_height,
                };
                inline for (.{ "decorations", "glyphs" }) |phase| {
                    for (@field(snapshot, phase)[row]) |command| {
                        if (!snapshot.text_blink_visible and output_commands.blinks(command)) continue;
                        const replay = (try selectionInk(command, selected_rect, ink)) orelse continue;
                        try sink.emit(@intCast(row * snapshot.cell_height), replay);
                    }
                }
            }
        }
    }
}

fn selectionInk(command: output_commands.Command, selected_rect: output_commands.Rect, ink: output_commands.Color) !?output_commands.Command {
    var replay = command;
    switch (replay) {
        .alpha_mask => |*mask| {
            const intersection = (try output_commands.intersectRects(mask.clip, selected_rect)) orelse return null;
            if (try output_commands.intersectRects(mask.destination, intersection) == null) return null;
            mask.clip = intersection;
            mask.color.r = ink.r;
            mask.color.g = ink.g;
            mask.color.b = ink.b;
        },
        .rgba => |*image| {
            const intersection = (try output_commands.intersectRects(image.clip, selected_rect)) orelse return null;
            if (try output_commands.intersectRects(image.destination, intersection) == null) return null;
            image.clip = intersection;
        },
        .solid => |*solid| {
            solid.rect = (try output_commands.intersectRects(solid.rect, selected_rect)) orelse return null;
            solid.color.r = ink.r;
            solid.color.g = ink.g;
            solid.color.b = ink.b;
        },
    }
    return replay;
}

/// Compose the exact host cursor policy after selection. No content
/// revision, frame publication or canonical cursor mutation.
// zig-audit: acknowledge anytype
// reason: The backend sink consumes the same final cursor commands.
pub fn cursor(sink: anytype, snapshot: *const Snapshot, mode: CursorDisplay, outline_pixels: u8, motion: ?cursor_effects.Visual) !void {
    switch (mode) {
        .hidden => {},
        .shown => if (motion) |visual| {
            try movingCursor(sink, snapshot, visual);
        } else if (snapshot.cursor) |command| {
            try sink.emit(0, command);
            for (snapshot.cursor_ink) |ink| try sink.emit(0, ink);
        },
        .outline => if (snapshot.cursor_cell) |rect| if (snapshot.cursor) |command| {
            const color = command.solid.color;
            const width = @min(rect.width, outline_pixels);
            const height = @min(rect.height, outline_pixels);
            const commands = [_]output_commands.Command{
                .{ .solid = .{ .rect = .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = height }, .color = color } },
                .{ .solid = .{ .rect = .{ .x = rect.x, .y = rect.y + @as(i32, rect.height - height), .width = rect.width, .height = height }, .color = color } },
                .{ .solid = .{ .rect = .{ .x = rect.x, .y = rect.y, .width = width, .height = rect.height }, .color = color } },
                .{ .solid = .{ .rect = .{ .x = rect.x + @as(i32, rect.width - width), .y = rect.y, .width = width, .height = rect.height }, .color = color } },
            };
            for (commands) |outline| try sink.emit(0, outline);
        },
    }
}

// zig-audit: acknowledge anytype
// reason: Preserve the exact selected backend sink for cursor replay.
fn movingCursor(sink: anytype, snapshot: *const Snapshot, visual: cursor_effects.Visual) !void {
    const cell = snapshot.cursor_cell orelse return;
    const body = (snapshot.cursor orelse return).solid;
    const ink = snapshot.cursor_text_color orelse return;
    std.debug.assert(visual.ghost_count <= visual.ghosts.len);
    var ghosts: [4]output_commands.Command = undefined;
    for (0..visual.ghost_count) |index| {
        const ghost = visual.ghosts[visual.ghost_count - 1 - index];
        var color = body.color;
        color.a = @intCast((@as(u16, color.a) * ghost.alpha + 127) / 255);
        ghosts[index] = .{ .solid = .{ .rect = cursorBody(body.rect, cell, ghost.rect), .color = color } };
    }
    for (ghosts[0..visual.ghost_count]) |ghost| try sink.emit(0, ghost);
    const painted = stretchedBody(cursorBody(body.rect, cell, visual.rect), visual.stretch, snapshot.surface);
    try sink.emit(0, .{ .solid = .{ .rect = painted, .color = body.color } });
    if (snapshot.cursor_shape != .block and std.meta.eql(visual.stretch, [2]i32{ 0, 0 })) return;
    const color_id = if (snapshot.color_resource) |resource| resource.resource else null;
    // VT clips each row's ink to that row, so only intersected rows can contribute.
    const first: usize = @intCast(@divFloor(painted.y, snapshot.cell_height));
    const end = @min(@as(usize, snapshot.rows), (@as(usize, @intCast(painted.y)) + painted.height - 1) / snapshot.cell_height + 1);
    for (first..end) |row| for (snapshot.glyphs[row]) |source| {
        var command = source;
        const y: i32 = @intCast(row * snapshot.cell_height);
        switch (command) {
            .alpha_mask => |*mask| {
                mask.destination.y += y;
                mask.clip.y += y;
            },
            .rgba => |*image| {
                image.destination.y += y;
                image.clip.y += y;
            },
            .solid => continue,
        }
        const replay = (try cursorRecolor(command, painted, ink, color_id)) orelse continue;
        try sink.emit(0, replay);
    };
}

/// Repaint stationary ink through a moving host cursor without changing VT.
/// Alpha text uses cursor ink colour; intrinsic RGBA glyphs keep their pixels.
pub fn cursorRecolor(command: output_commands.Command, rect: output_commands.Rect, color: output_commands.Color, color_id: ?output_commands.ResourceId) output_commands.Error!?output_commands.Command {
    const Glyph = struct { destination: output_commands.Rect, clip: output_commands.Rect };
    const glyph: Glyph = switch (command) {
        .alpha_mask => |value| if (value.cursor_component) .{ .destination = value.destination, .clip = value.clip } else return null,
        .rgba => |value| if (color_id != null and value.resource.resource.resource == color_id.?) .{ .destination = value.destination, .clip = value.clip } else return null,
        .solid => return null,
    };
    const clip = (try output_commands.intersectRects(glyph.clip, rect)) orelse return null;
    if (try output_commands.intersectRects(glyph.destination, clip) == null) return null;
    var result = command;
    switch (result) {
        .alpha_mask => |*value| {
            value.clip = clip;
            value.color = color;
            value.cursor_component = false;
        },
        .rgba => |*value| value.clip = clip,
        .solid => return null,
    }
    return result;
}

fn cursorBody(body: output_commands.Rect, origin: output_commands.Rect, rect: output_commands.Rect) output_commands.Rect {
    return .{ .x = body.x + rect.x - origin.x, .y = body.y + rect.y - origin.y, .width = body.width, .height = body.height };
}

fn stretchedBody(body: output_commands.Rect, tail: [2]i32, surface: output_commands.Size) output_commands.Rect {
    const left = @max(0, @min(body.x, body.x + tail[0]));
    const top = @max(0, @min(body.y, body.y + tail[1]));
    const right = @min(@as(i32, surface.width), @max(body.x, body.x + tail[0]) + @as(i32, body.width));
    const bottom = @min(@as(i32, surface.height), @max(body.y, body.y + tail[1]) + @as(i32, body.height));
    std.debug.assert(right > left and bottom > top);
    return .{ .x = left, .y = top, .width = @intCast(right - left), .height = @intCast(bottom - top) };
}
