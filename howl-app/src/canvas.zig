//! Wattle pane backend: exact immutable worker cut, retained resource
//! residency and selected content execution. App paint decisions
//! live in pane_paint; no terminal semantics or window lifetime here.
const std = @import("std");
const render = @import("wattle_render");
const output = @import("howl_vt_output");
const commands = @import("howl_vt_output_commands");
const limits = @import("howl_vt_output_limits");
const terminal = @import("terminal.zig");
const selection = @import("selection.zig");
const policy = @import("pane_paint.zig");
const cursor_effects = @import("cursor.zig");

const Snapshot = output.Snapshot;
/// At most one visible pane stages a whole grid in a window submission.
pub const background_upload_bytes = limits.maximum_cells * @sizeOf(Texel);
const Texel = [4]u8;

const BackgroundGrid = struct {
    size: commands.Size,
    pixels: []Texel,
    texture: render.Texture,
    refresh: bool,

    fn view(self: BackgroundGrid) !render.PixelView {
        return pixelView(std.mem.sliceAsBytes(self.pixels), self.size, .rgba8);
    }
};

/// Keep cheap runs as rectangles. On the 384 by 83 density sweep, bands
/// of four cells paid for a new grid. Eight-cell bands were near parity.
/// Reuse to that lower boundary to avoid repeated allocation at the edge.
fn denseBackground(snapshot: *const Snapshot, resident: bool) bool {
    const count = @as(usize, snapshot.cols) * snapshot.rows;
    const divisor: usize = if (resident) 8 else 4;
    const minimum = @max(@as(usize, if (resident) 2048 else 4096), (count + divisor - 1) / divisor);
    if (count < minimum) return false;
    var runs: usize = 0;
    for (snapshot.backgrounds[0..snapshot.rows]) |row| {
        runs += row.len;
        if (runs >= minimum) return true;
    }
    return false;
}

/// Only ordered, disjoint, whole-cell solids can replace the background
/// phase. Leave holes transparent so deep images remain visible.
fn packBackground(snapshot: *const Snapshot, pixels: []Texel) bool {
    const width = snapshot.cell_width;
    std.debug.assert(width > 0 and pixels.len == @as(usize, snapshot.cols) * snapshot.rows);
    @memset(pixels, @splat(0));
    for (snapshot.backgrounds[0..snapshot.rows], 0..) |row, y| {
        const cells = pixels[y * snapshot.cols ..][0..snapshot.cols];
        var edge: usize = 0;
        var col: usize = 0;
        for (row) |*cmd| {
            if (cmd.* != .solid) return false;
            const r = cmd.solid.rect;
            if (r.y != 0 or r.height != snapshot.cell_height or r.x < edge or r.width == 0) return false;
            const left: usize = @intCast(r.x);
            if (left != edge) {
                if (left % width != 0) return false;
                col = left / width;
            }
            edge = left + r.width;
            if (edge > snapshot.surface.width) return false;
            const c = cmd.solid.color;
            const rgba: Texel = .{ c.r, c.g, c.b, c.a };
            if (r.width == width) {
                cells[col] = rgba;
                col += 1;
            } else {
                if (r.width % width != 0) return false;
                const after = edge / width;
                @memset(cells[col..after], rgba);
                col = after;
            }
        }
    }
    return true;
}

const Slot = struct { residency: commands.Residency, texture: render.Texture };

fn rgb(color: commands.Color) render.Rgb {
    return .{ .red = color.r, .green = color.g, .blue = color.b };
}

fn pixelView(bytes: []const u8, size: commands.Size, format: render.PixelFormat) !render.PixelView {
    return render.PixelView.init(bytes, .{
        .extent = .{ .width = size.width, .height = size.height },
        .stride_bytes = @as(usize, size.width) * format.bytesPerPixel(),
        .max_bytes = bytes.len,
        .format = format,
    });
}

fn outsideBand(command: commands.Command, offset: i32, width: u16) bool {
    const ink = switch (command) {
        .solid => |solid| solid.rect,
        .alpha_mask => |mask| mask.destination,
        .rgba => |image| image.destination,
    };
    const left = @as(i64, ink.x) + offset;
    return left >= width or left + ink.width <= 0;
}

const RetentionAdmission = enum {
    replay,
    compare,
    favorable,
    denied,

    // The diff counts commands in both cuts. Once narrow repairs have
    // proved useful, allow one command per cell in each cut. Keep cold
    // comparisons at one grid so dense replay does not pay twice.
    fn damageBudget(self: RetentionAdmission, cells: usize) usize {
        return switch (self) {
            .replay, .denied => 0,
            .compare => cells,
            .favorable => 2 * cells,
        };
    }
};

const RepairWork = struct {
    snapshot: *const Snapshot,
    visits: u64 = 0,
    // One range per narrow repair in this immutable snapshot. The
    // painter still checks interior gaps and preserves command order.
    glyphs: [limits.maximum_rows][]const commands.Command = @splat(&.{}),

    fn range(snapshot: *const Snapshot, first: u16, end: u16) u64 {
        var result: u64 = 1 + snapshot.graphics.deep.len + snapshot.graphics.negative.len + snapshot.graphics.positive.len;
        for (first..end) |row| result += snapshot.backgrounds[row].len + snapshot.decorations[row].len + snapshot.glyphs[row].len;
        return result;
    }

    /// Bound repair submissions conservatively, discounting only glyphs
    /// outside the same proven horizontal band used during replay.
    pub fn repairRange(self: *RepairWork, first: u16, end: u16, region: ?commands.Rect, narrow: bool, clear: bool) error{}!void {
        self.visits += range(self.snapshot, first, end) + @intFromBool(clear);
        if (narrow) {
            std.debug.assert(end == first + 1);
            const band = region.?;
            const items = self.snapshot.glyphs[first];
            var start = items.len;
            var stop: usize = 0;
            for (items, 0..) |glyph, i| {
                if (outsideBand(glyph, -band.x, band.width)) {
                    self.visits -= 1;
                } else {
                    start = @min(start, i);
                    stop = i + 1;
                }
            }
            self.glyphs[first] = if (stop == 0) &.{} else items[start..stop];
        }
    }

    fn fullReplay(snapshot: *const Snapshot) u64 {
        return range(snapshot, 0, snapshot.rows) + @intFromBool(!policy.opaqueBackground(snapshot));
    }

    fn assess(self: *const RepairWork, resident: bool) RetentionAdmission {
        const full = fullReplay(self.snapshot);
        const pixels = @as(u64, self.snapshot.surface.width) * self.snapshot.surface.height;
        // R54/R56: require one saved visit per 256 pixels to seed a
        // target. Below that many total visits even perfect damage
        // cannot qualify, so skip the extra VT comparison.
        if (full * 256 < pixels) return .replay;
        const avoided = full -| self.visits;
        // R86: applying the seed cost again on every repair repeatedly
        // discarded useful targets near the boundary. Keep the quarter
        // saving requirement for both admission and reuse.
        if (avoided * 4 < full or (!resident and avoided * 256 < pixels)) return .compare;
        return .favorable;
    }
};

/// Keep frame, canvas, texture owner and target identities together.
pub const Backend = @TypeOf(@import("app_options").renderer);

/// Select the exact Wattle module for this pane and its host.
pub fn drawingModule(comptime backend: Backend) type {
    return switch (backend) {
        .cpu => render,
        .compute, .compute_direct => @import("wattle_render_vulkan_frame"),
        .gles => @import("wattle_render_gles"),
        .d3d12 => @import("wattle_render_d3d12"),
    };
}

/// Default CPU retained pane owner.
pub const Canvas = CanvasFor(.cpu);

/// One pane owns its exact cut, backend residency and retained content.
/// The caller owns the selected renderer, which outlives all panes.
pub fn CanvasFor(comptime backend: Backend) type {
    const api = drawingModule(backend);
    const Owner = api.Renderer;
    const DrawingCanvas = api.Canvas;
    const cpu = backend == .cpu;
    const gles = backend == .gles;
    // Optional sampled-target repair belongs to renderers that expose it.
    // D3D12 uses the same ordered direct scene without an intermediate target.
    const retention_supported = !cpu and backend != .d3d12;
    return struct {
        const Self = @This();
        const TargetId = if (retention_supported) api.TargetId else void;
        const Retention = struct {
            target: ?TargetId = null,
            // Last observed cut when replaying, actual completed repair
            // witness when a target is retained.
            witness: policy.Damage = .{},
            admission: RetentionAdmission = .replay,
            drawable: bool = false,
        };
        allocator: std.mem.Allocator,
        renderer: *Owner,
        max_content_bytes: usize,
        lease: ?terminal.Frame = null,
        owner: ?*terminal.Terminal = null,
        selection_paint: selection.Paint = .{},
        atlas: [2]?Slot = @splat(null),
        images: []?Slot = &.{},
        generation: u64 = 0,
        pixels: []u8 = &.{},
        size: commands.Size = .{ .width = 0, .height = 0 },
        damage: policy.Damage = .{},
        grid: if (retention_supported) ?BackgroundGrid else void = if (retention_supported) null else {},
        retention: if (retention_supported) Retention else void = if (retention_supported) .{} else {},

        /// No allocation until the first admitted cut.
        pub fn init(allocator: std.mem.Allocator, renderer: *Owner, max_content_bytes: usize) Self {
            return .{ .allocator = allocator, .renderer = renderer, .max_content_bytes = max_content_bytes };
        }

        /// Retire the live cut before its worker, then all owned render resources.
        pub fn deinit(self: *Self) void {
            if (self.lease) |lease| {
                // zig-audit: acknowledge catch_unreachable
                // reason: This owner holds the exact live immutable worker cut.
                self.owner.?.releaseFrame(lease) catch unreachable;
            }
            if (comptime retention_supported) self.releaseRetention() catch |failure| switch (failure) {
                // A fatal submission failure can still own the execution
                // lane. Renderer teardown owns all remaining target storage.
                error.GpuBusy, error.BackendFailed => {},
                else => std.debug.panic("retained pane retirement: {t}", .{failure}),
            };
            self.clearResources();
            self.allocator.free(self.pixels);
            self.* = undefined;
        }

        /// Copy input and presentation facts from the accepted prepared cut.
        pub fn frame(self: *const Self) ?@import("frame_info.zig").Info {
            if (self.lease) |*lease| return @import("frame_info.zig").Info.fromSnapshot(&lease.snapshot, lease.presentation_generation, lease.serial);
            return null;
        }

        /// Adopt a new immutable cut before the window frame begins.
        /// A backend failure never leaves a candidate cut pinned or accepted.
        pub fn update(self: *Self, owner: *terminal.Terminal) !void {
            if (self.owner != null and self.owner != owner) return error.WrongTerminal;
            const previous = if (self.lease) |*held| held else null;
            const budget = if (!retention_supported) 0 else if (previous) |held|
                self.retention.admission.damageBudget(@as(usize, held.snapshot.cols) * held.snapshot.rows)
            else
                0;
            const cut = (if (budget != 0)
                try owner.replaceFrameWithDamage(previous.?, &self.selection_paint, budget)
            else
                try owner.replaceFrame(previous, &self.selection_paint)) orelse return;
            self.lease = null;
            // zig-audit: acknowledge catch_unreachable
            // reason: Candidate ownership transfers from this worker exactly once.
            errdefer owner.releaseFrame(cut) catch unreachable;
            try self.prepareCut(cut.presentation_generation, &cut.snapshot);
            self.owner = owner;
            self.lease = cut;
        }

        /// Paint a previously prepared cut in physical pixels. The caller
        /// supplies the clipped physical pane and a live frame of this renderer.
        /// All resource preparation must finish before that frame begins.
        pub fn draw(self: *const Self, root: DrawingCanvas, pane: render.Rect, cursor: policy.CursorDisplay, outline_pixels: u8, motion: ?cursor_effects.Visual) !void {
            const cut = if (self.lease) |*lease| &lease.snapshot else return;
            try self.drawCut(root, pane, cut, cursor, outline_pixels, motion);
        }

        /// Rebuild invalidated backend pixels from the exact held cut,
        /// without asking the worker for another publication.
        pub fn prepare(self: *Self) !void {
            const cut = if (self.lease) |*lease| lease else return;
            try self.prepareCut(cut.presentation_generation, &cut.snapshot);
        }

        /// Force the next accepted cut to reconstruct its retained content.
        pub fn invalidateContent(self: *Self) void {
            self.damage.invalidate();
            if (comptime retention_supported) {
                self.retention.witness.invalidate();
                self.retention.drawable = false;
                self.retention.admission = .replay;
            }
        }

        /// Hidden panes keep their exact cut, but not the CPU raster.
        /// GPU target retirement remains fenced by the existing host path.
        pub fn hide(self: *Self) void {
            self.invalidateContent();
            if (comptime cpu) {
                self.allocator.free(self.pixels);
                self.pixels = &.{};
                self.size = .{ .width = 0, .height = 0 };
            }
        }

        /// Return the optional cache; the selected window target is not
        /// owned by a pane. Called outside all recording leases.
        pub fn releaseRetention(self: *Self) !void {
            if (comptime retention_supported) {
                self.releaseGrid();
                if (self.retention.target) |id| {
                    try self.renderer.destroyTarget(id);
                } else if (self.retention.witness.content_revision == null and self.retention.admission == .replay) return;
                self.retention = .{};
            }
        }

        /// Give required allocations priority without revoking the held cut.
        /// The caller drains deferred texture retirement before retrying.
        pub fn evictOptional(self: *Self) !bool {
            if (comptime !retention_supported) return false;
            if (self.retention.target == null and self.grid == null) return false;
            try self.releaseRetention();
            self.retention.admission = .denied;
            return true;
        }

        /// Return GPU residency while retaining the exact immutable cut.
        /// A reveal can prepare that cut again even without new VT output.
        pub fn releaseResidency(self: *Self) !bool {
            if (comptime cpu) return false;
            const had_target = if (retention_supported) self.retention.target != null else false;
            try self.releaseRetention();
            if (self.atlas[0] == null and self.atlas[1] == null and self.images.len == 0) return had_target;
            self.clearResources();
            return true;
        }

        const AdmissionFailure = error{ TextureBudget, TextureLimit, ContentBudget } || (if (retention_supported) error{MemoryBudget} else error{});
        const Prepared = union(enum) { waiting, ready, refused: AdmissionFailure };

        /// Prepare one visible GPU pane outside a window recording.
        /// Deterministic resource admission failures retire the refused
        /// cut, not its canonical worker. A future publication can recover.
        pub fn prepareVisible(self: *Self, owner: *terminal.Terminal) !Prepared {
            self.update(owner) catch |failure| return self.refuseAdmission(failure);
            if (self.lease == null) return .waiting;
            self.prepare() catch |failure| return self.refuseAdmission(failure);
            return .ready;
        }

        // zig-audit: acknowledge anytype
        // reason: Preserve the exact inferred error set of update/prepare.
        fn refuseAdmission(self: *Self, failure: anytype) !Prepared {
            if (comptime cpu) return failure;
            const refused: AdmissionFailure = if (retention_supported and @as(@TypeOf(failure) || error{MemoryBudget}, failure) == error.MemoryBudget) error.MemoryBudget else switch (failure) {
                error.TextureBudget => error.TextureBudget,
                error.TextureLimit => error.TextureLimit,
                error.ContentBudget => error.ContentBudget,
                else => return failure,
            };
            try self.refuseCut();
            return .{ .refused = refused };
        }

        /// Retire an admitted cut after a deterministic pre-submission
        /// refusal. The caller must have aborted its recording first.
        pub fn refuseCut(self: *Self) !void {
            if (comptime cpu) return error.BackendUnavailable;
            if (self.lease) |held| {
                try self.owner.?.releaseFrame(held);
                self.lease = null;
            }
            // Both exact logical and physical resources must retire before
            // another pane's admission. Never consume an unknown GPU job.
            // zig-audit: acknowledge discard
            // reason: The returned bool is useful for hidden-pane scans only.
            _ = try self.releaseResidency();
            if (comptime retention_supported and !gles) try self.renderer.flushUploads();
            self.invalidateContent();
        }

        /// The host admits retention only for its chosen visible pane.
        /// All other panes keep the ordinary checked direct replay.
        pub fn prepareRetention(self: *Self, output_size: render.Extent, modifier: if (gles) u64 else void) !void {
            if (comptime retention_supported) {
                const lease = if (self.lease) |*value| value else {
                    try self.releaseRetention();
                    return;
                };
                try self.prepareRetainedCut(&lease.snapshot, output_size, modifier);
                try self.prepareGrid(&lease.snapshot);
            }
        }

        fn releaseGrid(self: *Self) void {
            const grid = self.grid orelse return;
            // zig-audit: acknowledge catch_unreachable
            // reason: The pane owns this exact texture until its single retirement.
            self.renderer.destroyTexture(grid.texture) catch unreachable;
            self.allocator.free(grid.pixels);
            self.grid = null;
        }

        /// Cold creation uploads once. Later cuts refresh the complete
        /// lattice before or during the next frame, according to execution.
        fn prepareGrid(self: *Self, snapshot: *const Snapshot) !void {
            const size: commands.Size = .{ .width = snapshot.cols, .height = snapshot.rows };
            if (self.grid) |grid| {
                if (!std.meta.eql(grid.size, size)) self.releaseGrid();
            }
            if (self.retention.drawable or !denseBackground(snapshot, self.grid != null)) return self.releaseGrid();
            if (self.grid) |*grid| {
                if (!packBackground(snapshot, grid.pixels)) return self.releaseGrid();
                if (comptime gles) {
                    try self.renderer.updateTexture(grid.texture, .{ .x = 0, .y = 0 }, try grid.view());
                } else {
                    grid.refresh = true;
                }
                return;
            }
            const pixels = self.allocator.alloc(Texel, @as(usize, size.width) * size.height) catch return;
            defer if (self.grid == null) self.allocator.free(pixels);
            if (!packBackground(snapshot, pixels)) return;
            const view = try pixelView(std.mem.sliceAsBytes(pixels), size, .rgba8);
            const texture = self.renderer.createTexture(view) catch |failure| switch (@as(@TypeOf(failure) || error{ HostMemoryExhausted, DeviceMemoryExhausted, FormatUnavailable }, failure)) {
                error.MemoryBudget, error.TextureLimit, error.TextureBudget, error.OutOfMemory, error.HostMemoryExhausted, error.DeviceMemoryExhausted, error.FormatUnavailable => return,
                else => return failure,
            };
            self.grid = .{ .texture = texture, .pixels = pixels, .size = size, .refresh = false };
        }

        /// Only the sole direct pane can use Wattle's single staged upload.
        pub fn stagesBackground(self: *const Self) bool {
            if (comptime !retention_supported or gles) return false;
            return if (self.grid) |grid| grid.refresh else false;
        }

        fn prepareRetainedCut(self: *Self, snapshot: *const Snapshot, output_size: render.Extent, modifier: if (gles) u64 else void) !void {
            if (comptime !retention_supported) return;
            self.repairRetainedCut(snapshot, output_size, modifier) catch |failure| switch (failure) {
                // Capacity refusal precedes target mutation. The exact
                // repair lease has aborted and selected output again;
                // discard optional residency and replay once.
                error.CommandBudget, error.MappingBudget => {
                    try self.releaseRetention();
                    self.retention.admission = .denied;
                },
                else => return failure,
            };
        }

        fn repairRetainedCut(self: *Self, snapshot: *const Snapshot, output_size: render.Extent, modifier: if (gles) u64 else void) !void {
            if (comptime !retention_supported) return;
            const state = &self.retention;
            state.drawable = false;
            const size: render.Extent = .{ .width = snapshot.surface.width, .height = snapshot.surface.height };
            // A pending worker resize may temporarily exceed the window.
            // Direct replay clips this old cut without creating a new target.
            if (size.width > output_size.width or size.height > output_size.height) {
                try self.releaseRetention();
                return;
            }
            if (state.target) |id| {
                const info = try self.renderer.targetInfo(id);
                if (!std.meta.eql(size, info.extent) or !info.ready) {
                    try self.releaseRetention();
                }
            }
            if (!state.witness.needsRepair(snapshot)) {
                state.drawable = state.target != null;
                return;
            }
            var next = state.witness;
            var work: RepairWork = .{ .snapshot = snapshot };
            try next.repair(snapshot, &work);
            const prior = state.admission;
            if (prior != .denied) state.admission = work.assess(state.target != null);
            if (state.admission != .favorable) {
                if (state.target) |id| try self.renderer.destroyTarget(id);
                state.target = null;
                state.witness = next;
                return;
            }
            if (state.target == null) {
                // One favorable cut is not enough to justify allocation
                // and a full initial repair. Avoid admission churn.
                if (prior != .favorable) {
                    state.witness = next;
                    return;
                }
                self.releaseGrid();
                const allocation = if (gles) self.renderer.createTarget(size, modifier) else self.renderer.createTarget(size);
                state.target = allocation catch |failure| switch (@as(@TypeOf(failure) || error{ AllocationRefused, HostMemoryExhausted, DeviceMemoryExhausted, FormatUnavailable }, failure)) {
                    error.MemoryBudget, error.MappingBudget, error.TargetLimit, error.AllocationRefused, error.OutOfMemory, error.DeviceMemoryExhausted, error.HostMemoryExhausted, error.FormatUnavailable => {
                        state.admission = .denied;
                        state.witness = next;
                        return;
                    },
                    else => return failure,
                };
                state.witness.invalidate();
            }
            const window_target = if (gles) {} else self.renderer.currentTarget();
            if (comptime !gles) try self.renderer.selectTarget(state.target.?);
            errdefer if (comptime !gles) self.renderer.selectTarget(window_target) catch |failure| switch (failure) {
                error.GpuBusy, error.BackendFailed => {},
                else => std.debug.panic("restore window target: {t}", .{failure}),
            };
            // Only a completed repair may advance the witness. Uncertain
            // execution failures are terminal, not an implicit replay.
            errdefer state.witness.invalidate();
            var repaired = state.witness;
            {
                const drawing = if (gles) try self.renderer.begin(state.target.?, null) else try self.renderer.begin(null);
                // zig-audit: acknowledge catch_unreachable
                // reason: This scope owns the exact repair recording until end.
                errdefer drawing.abort() catch unreachable;
                if (repaired.content_revision == null) try drawing.clear(.{ .red = 0, .green = 0, .blue = 0 }) else try drawing.preserve();
                try repaired.repair(snapshot, Repair{ .work = &work, .owner = self, .canvas = try drawing.canvas(), .snapshot = snapshot });
                try drawing.end();
            }
            if (comptime !gles) try self.renderer.selectTarget(window_target);
            state.witness = repaired;
            state.drawable = true;
        }

        fn retire(self: *Self, slot: *?Slot) void {
            if (slot.*) |prior| {
                // zig-audit: acknowledge catch_unreachable
                // reason: The renderer outlives all pane resources; this exact slot owns its texture.
                self.renderer.destroyTexture(prior.texture) catch unreachable;
                slot.* = null;
            }
        }

        fn clearResources(self: *Self) void {
            if (comptime retention_supported) self.releaseGrid();
            for (&self.atlas) |*slot| self.retire(slot);
            for (self.images) |*slot| self.retire(slot);
            self.allocator.free(self.images);
            self.images = &.{};
            self.invalidateContent();
        }

        fn upload(self: *Self, slot: *?Slot, residency: commands.Residency, bytes: []const u8) !void {
            try residency.resource.validate();
            if (slot.*) |old| if (std.meta.eql(old.residency.resource, residency.resource)) {
                if (!std.meta.eql(old.residency, residency)) return error.InvalidResidency;
                return;
            };
            const format: render.PixelFormat = if (residency.format == .alpha8) .alpha8 else .rgba8;
            const view = try pixelView(bytes, residency.size, format);
            // An optional grid cannot take the last slot or memory needed
            // by a new canonical resource. Creation drains retired storage.
            if (comptime retention_supported) self.releaseGrid();
            const texture = self.renderer.createTexture(view) catch |failure| blk: {
                if (comptime retention_supported) {
                    // The optional cache never takes priority over an
                    // admitted canonical resource. MemoryBudget is the
                    // pre-submission allocation refusal; retry once
                    // after returning our exact optional target.
                    if (failure == error.MemoryBudget and try self.evictOptional())
                        break :blk try self.renderer.createTexture(view);
                }
                return failure;
            };
            self.retire(slot);
            slot.* = .{ .residency = residency, .texture = texture };
        }

        fn syncResources(self: *Self, generation: u64, snapshot: *const Snapshot) !void {
            try policy.validateResources(snapshot);
            if (self.generation != generation) {
                self.clearResources();
                self.generation = generation;
            }
            const needed = snapshot.graphics.images.len;
            if (needed > self.images.len) {
                const previous = self.images.len;
                self.images = try self.allocator.realloc(self.images, needed);
                @memset(self.images[previous..], null);
            }
            if (self.atlas[1]) |old| {
                if (snapshot.color_resource == null or !std.meta.eql(old.residency.resource, snapshot.color_resource.?)) self.retire(&self.atlas[1]);
            }
            for (self.images, 0..) |*slot, index| {
                const existing = slot.* orelse continue;
                if (index >= needed or !std.meta.eql(existing.residency.resource, snapshot.graphics.images[index].resource)) self.retire(slot);
            }
            if (needed == 0) {
                self.allocator.free(self.images);
                self.images = &.{};
            }
            try self.upload(&self.atlas[0], .{ .resource = snapshot.resource, .format = .alpha8, .size = .{ .width = snapshot.atlas_width, .height = snapshot.atlas_height } }, snapshot.atlas_pixels);
            if (snapshot.color_resource) |ref| try self.upload(&self.atlas[1], .{ .resource = ref, .format = .rgba8, .size = .{ .width = snapshot.color_atlas_width, .height = snapshot.color_atlas_height } }, snapshot.color_atlas_pixels);
            for (snapshot.graphics.images, 0..) |image, i| try self.upload(&self.images[i], .{ .resource = image.resource, .format = .rgba8, .size = image.size }, image.pixels);
        }

        fn lookup(self: *const Self, view: commands.ResourceView) !render.Texture {
            try commands.validateResourceView(view);
            const id = try view.resource.resource.identity();
            const slot = if (id < limits.first_image_resource) self.atlas[@intCast(id - 1)] else blk: {
                const index = id - limits.first_image_resource;
                if (index >= self.images.len) return error.MissingTexture;
                break :blk self.images[@intCast(index)];
            };
            const live = slot orelse return error.MissingTexture;
            if (!std.meta.eql(live.residency, commands.Residency{ .resource = view.resource, .format = view.format, .size = view.size })) return error.StaleTexture;
            return live.texture;
        }

        fn prepareCut(self: *Self, generation: u64, snapshot: *const Snapshot) !void {
            errdefer self.invalidateContent();
            if (snapshot.rows == 0 or snapshot.rows > limits.maximum_rows or snapshot.cols == 0 or snapshot.cols > limits.maximum_columns or
                snapshot.cell_width == 0 or snapshot.cell_height == 0 or snapshot.surface.width != @as(u32, snapshot.cols) * snapshot.cell_width or
                snapshot.surface.height != @as(u32, snapshot.rows) * snapshot.cell_height) return error.InvalidLattice;
            const bytes = try std.math.mul(usize, @as(usize, snapshot.surface.width) * 4, snapshot.surface.height);
            if (bytes > self.max_content_bytes) return error.ContentBudget;
            if (comptime retention_supported) {
                if (self.generation != generation or !std.meta.eql(self.size, snapshot.surface)) try self.releaseRetention();
            }
            try self.syncResources(generation, snapshot);
            if (comptime !cpu) {
                // Only successful resource admission makes this cut
                // drawable. Optional target repair is admitted by the host
                // after output geometry and the active pane are selected.
                self.size = snapshot.surface;
                self.damage.content_revision = snapshot.content_revision;
                self.damage.text_blink_visible = snapshot.text_blink_visible;
                return;
            }
            if (!std.meta.eql(self.size, snapshot.surface)) {
                self.pixels = try self.allocator.realloc(self.pixels, bytes);
                self.size = snapshot.surface;
                self.damage.invalidate();
            }
            if (!self.damage.needsRepair(snapshot)) return;
            const target = try render.Target.init(self.pixels, .{
                .width_px = self.size.width,
                .height_px = self.size.height,
                .stride_bytes = @as(usize, self.size.width) * 4,
                .max_bytes = self.max_content_bytes,
            });
            const drawing = try self.renderer.begin(target, null);
            // zig-audit: acknowledge catch_unreachable
            // reason: This scope owns the exclusive frame until successful end.
            errdefer drawing.abort() catch unreachable;
            try self.damage.repair(snapshot, Repair{ .owner = self, .canvas = try drawing.canvas(), .snapshot = snapshot });
            try drawing.end();
        }

        fn drawCut(self: *const Self, root: DrawingCanvas, pane: render.Rect, snapshot: *const Snapshot, mode: policy.CursorDisplay, outline_pixels: u8, motion: ?cursor_effects.Visual) !void {
            if (outline_pixels == 0 or outline_pixels > 16) return error.InvalidOutline;
            if (self.damage.needsRepair(snapshot) or !std.meta.eql(self.size, snapshot.surface)) return error.UnpreparedContent;
            try root.validateOwner(self.renderer);
            const canvas = try root.child(pane);
            const sink: Sink = .{ .owner = self, .canvas = canvas };
            if (comptime cpu) {
                try canvas.drawImage(try pixelView(self.pixels, self.size, .xrgb8888), .{ .destination = .{
                    .x = 0,
                    .y = 0,
                    .width = @floatFromInt(self.size.width),
                    .height = @floatFromInt(self.size.height),
                }, .filter = .nearest });
            } else if (retention_supported and self.retention.drawable) {
                if (self.retention.witness.needsRepair(snapshot)) return error.UnpreparedContent;
                try canvas.drawTarget(self.retention.target orelse return error.UnpreparedContent, .{
                    .destination = .{ .x = 0, .y = 0, .width = @floatFromInt(self.size.width), .height = @floatFromInt(self.size.height) },
                    .filter = .nearest,
                });
            } else {
                // Keep the same matte policy as CPU and retained repair.
                const content = try canvas.child(.{ .x = 0, .y = 0, .width = snapshot.surface.width, .height = snapshot.surface.height });
                if (!policy.opaqueBackground(snapshot)) try content.fill(.{ .red = 0, .green = 0, .blue = 0 });
                try policy.content(Sink{ .owner = self, .canvas = content, .grid = if (retention_supported) if (self.grid) |*grid| grid else null else null }, snapshot, 0, snapshot.rows, null);
            }
            try policy.selected(sink, snapshot, &self.selection_paint);
            try policy.cursor(sink, snapshot, mode, outline_pixels, motion);
        }

        const Sink = struct {
            owner: *const Self,
            canvas: DrawingCanvas,
            // Requested pane origin relative to a possibly narrower repair clip.
            x: i32 = 0,
            y: i32 = 0,
            narrow_width: ?u16 = null,
            grid: ?*const BackgroundGrid = null,

            /// Sample the entire lattice in pane coordinates. The canvas
            /// retains its original clip and the window uses physical pixels.
            pub fn drawGrid(self: Sink) !bool {
                if (comptime !retention_supported) return false;
                const grid = self.grid orelse return false;
                if (comptime !gles) if (grid.refresh) try self.canvas.frame.stageTexture(grid.texture, try grid.view());
                try self.canvas.drawTexture(grid.texture, .{
                    .destination = .{ .x = 0, .y = 0, .width = @floatFromInt(self.owner.size.width), .height = @floatFromInt(self.owner.size.height) },
                    .filter = .nearest,
                });
                return true;
            }

            fn rect(self: Sink, value: commands.Rect, row: i32) !render.Rect {
                return .{
                    .x = try std.math.add(i32, value.x, self.x),
                    .y = std.math.cast(i32, @as(i64, value.y) + self.y + row) orelse return error.ArithmeticOverflow,
                    .width = value.width,
                    .height = value.height,
                };
            }

            /// Solid coverage, including translucent selection/ghosts, uses
            /// Wattle's single encoded-domain source-over implementation.
            pub fn fill(self: Sink, value: commands.Rect, color: commands.Color) !void {
                const bounds = try self.rect(value, 0);
                if (color.a == 255) try self.canvas.fillRect(bounds, rgb(color)) else try self.canvas.roundedRect(render.FractionalRect.fromRect(bounds), .{
                    .radius = 0,
                    .color = rgb(color),
                    .opacity = color.a,
                });
            }

            /// Translate the original destination and clip without resampling a
            /// clipped subrectangle. Atlas alpha stays alpha8, intrinsic RGB stays RGBA.
            pub fn emit(self: Sink, row: i32, command: commands.Command) !void {
                if (self.narrow_width) |width| {
                    if (outsideBand(command, self.x, width)) return;
                }
                switch (command) {
                    .solid => |solid| {
                        var shifted = solid.rect;
                        shifted.y = try std.math.add(i32, shifted.y, row);
                        try self.fill(shifted, solid.color);
                    },
                    .alpha_mask => |mask| try self.sample(row, mask.destination, mask.clip, mask.resource, mask.color),
                    .rgba => |image| try self.sample(row, image.destination, image.clip, image.resource, null),
                }
            }

            /// Accumulate only adjacent, uncropped one-to-one mask commands.
            pub fn glyphs(self: Sink, row: i32, items: []const commands.Command, blink_visible: bool) !void {
                if (comptime cpu) {
                    for (items) |item| {
                        if (!blink_visible and commands.blinks(item)) continue;
                        try self.emit(row, item);
                    }
                    return;
                }
                var batch: [64]DrawingCanvas.Mask = undefined;
                var count: usize = 0;
                var atlas: render.Texture = undefined;
                for (items) |item| {
                    if (!blink_visible and commands.blinks(item)) continue;
                    if (self.narrow_width) |width| {
                        if (outsideBand(item, self.x, width)) continue;
                    }
                    if (item == .alpha_mask) {
                        const mask = item.alpha_mask;
                        if (mask.resource.source) |src| {
                            if (src.width == mask.destination.width and src.height == mask.destination.height and std.meta.eql(mask.destination, mask.clip)) {
                                const texture = try self.owner.lookup(mask.resource);
                                if (count != 0 and (count == batch.len or !std.meta.eql(texture, atlas))) {
                                    try self.canvas.drawTextureMasks(atlas, batch[0..count]);
                                    count = 0;
                                }
                                atlas = texture;
                                const dst = try self.rect(mask.destination, row);
                                batch[count] = .{
                                    .x = dst.x,
                                    .y = dst.y,
                                    .source = .{ .x = src.x, .y = src.y, .width = src.width, .height = src.height },
                                    .opacity = mask.color.a,
                                    .tint = rgb(mask.color),
                                };
                                count += 1;
                                continue;
                            }
                        }
                    }
                    if (count != 0) {
                        try self.canvas.drawTextureMasks(atlas, batch[0..count]);
                        count = 0;
                    }
                    try self.emit(row, item);
                }
                if (count != 0) try self.canvas.drawTextureMasks(atlas, batch[0..count]);
            }

            fn sample(self: Sink, row: i32, destination: commands.Rect, clip: commands.Rect, view: commands.ResourceView, tint: ?commands.Color) !void {
                const texture = try self.owner.lookup(view);
                // A sample already covers only its destination. Keep the pane
                // clip unless the command needs a separate cropping rectangle.
                const bounds = try self.rect(clip, row);
                const direct = std.meta.eql(destination, clip);
                const visible = if (direct) self.canvas else try self.canvas.child(bounds);
                const local: render.Rect = if (direct) bounds else .{
                    .x = try std.math.sub(i32, destination.x, clip.x),
                    .y = try std.math.sub(i32, destination.y, clip.y),
                    .width = destination.width,
                    .height = destination.height,
                };
                const options: render.Sample = .{
                    .destination = render.FractionalRect.fromRect(local),
                    .source = if (view.source) |src| .{ .x = src.x, .y = src.y, .width = src.width, .height = src.height } else null,
                    .filter = .nearest,
                    .opacity = if (tint) |color| color.a else 255,
                };
                if (tint) |color| try visible.drawTextureMask(texture, options, rgb(color)) else try visible.drawTexture(texture, options);
            }
        };

        const Repair = struct {
            work: ?*const RepairWork = null,
            owner: *const Self,
            canvas: DrawingCanvas,
            snapshot: *const Snapshot,

            /// Rebuild an admitted complete or damaged region. XRGB uses an
            /// explicit black matte for translucent source backgrounds.
            pub fn repairRange(self: Repair, first: u16, end: u16, region: ?commands.Rect, narrow: bool, clear: bool) !void {
                var sink: Sink = .{ .owner = self.owner, .canvas = self.canvas };
                var band_glyphs: ?[]const commands.Command = null;
                if (region) |clip| {
                    sink.canvas = try self.canvas.child(.{ .x = clip.x, .y = clip.y, .width = clip.width, .height = clip.height });
                    sink.x = -clip.x;
                    sink.y = -clip.y;
                    if (narrow) {
                        sink.narrow_width = clip.width;
                        if (self.work) |work| {
                            std.debug.assert(work.snapshot == self.snapshot and end == first + 1);
                            band_glyphs = work.glyphs[first];
                        }
                    }
                }
                if (clear) try sink.canvas.fill(.{ .red = 0, .green = 0, .blue = 0 });
                try policy.content(sink, self.snapshot, first, end, band_glyphs);
            }
        };
    };
}

fn testRenderer(allocator: std.mem.Allocator, budget: usize) !*render.Renderer {
    return render.Renderer.init(allocator, .{ .backend = .cpu, .limits = .{
        .max_textures = 2 * (limits.maximum_output_resources + 1),
        .max_texture_bytes = budget,
        .max_total_texture_bytes = budget,
    } });
}

fn testTarget(bytes: []u8, size: commands.Size) !render.Target {
    return render.Target.init(bytes, .{ .width_px = size.width, .height_px = size.height, .stride_bytes = @as(usize, size.width) * 4, .max_bytes = bytes.len });
}

fn testDraw(canvas: *Canvas, bytes: []u8, snapshot: *const Snapshot, mode: policy.CursorDisplay, motion: ?cursor_effects.Visual) !void {
    const frame = try canvas.renderer.begin(try testTarget(bytes, snapshot.surface), null);
    // zig-audit: acknowledge catch_unreachable
    // reason: This test owns exactly this frame until end.
    errdefer frame.abort() catch unreachable;
    try canvas.drawCut(try frame.canvas(), .{ .x = 0, .y = 0, .width = snapshot.surface.width, .height = snapshot.surface.height }, snapshot, mode, 1, motion);
    try frame.end();
}

// Seven written spaces isolate decoration ink from glyph coverage.
// Single, double, dim double, default-colour double, reset, concealed,
// and blinking double; the final pen reset does not change stored cells.
const sgr21_pixels = "\x1b[0m\x1b[2J\x1b[H\x1b[?25l\x1b]11;#000000\x07" ++
    "\x1b[38;2;0;255;0;58;2;255;0;0;4m \x1b[21m \x1b[2m \x1b[22;59m \x1b[24m \x1b[21;8m \x1b[28;5m \x1b[0m";

const proof_cuts = [_][]const u8{
    "alpha\r\nbeta\r\ngamma",
    "\x1b[2;2H\x1b[31;44mZ",
    "\x1b[4;1H\x1b[0mrow4",
    "\x1b[2;1H\x1b[2Knew",
    "\x1b[4;1H\nscroll",
    "",
    "\x1b[?1049h\x1b[H\x1b[32mALT",
    "\x1b[?1049l",
    "\x1b[2J\x1b[Hfinal",
    "\x1b[1;3Ha",
    "\x1b[1;4Hn",
    "\x1b[2;1H界🙂e\u{0301}X",
    "\x1b[2;9H界",
    "\x1b[2;9He\u{0301}",
    "\x1b[2;3H\x1b_Ga=T,i=3,C=1,q=2,s=1,v=1;/wAA/w==\x1b\\",
    "\x1b_Ga=d,d=I,i=3,q=2;\x1b\\",
    sgr21_pixels,
    "",
    "",
    "\x1b[0m\x1b[2J\x1b[H\x1b[2*x\x1b[48;2;17;29;41m    \r\n    \r\n    \x1b[0m",
    "\x1b[1;2;2;3;$r",
    "\x1b[1;2;2;3;0$r",
    "\x1b[$r",
    "\x1b[0m\x1b[2J\x1b[H\x1b[?25l\x1b_Ga=T,i=7,C=1,q=2,s=1,v=1;/wAA/w==\x1b\\",
    "\x1b[?47h\x1b[0m\x1b[2J\x1b[H\x1b_Ga=T,i=7,C=1,q=2,s=1,v=1;AAD//w==\x1b\\",
    "\x1bc",
    "\x1b[?25l\x1b_Ga=T,i=7,C=1,q=2,s=1,v=1;AP8A/w==\x1b\\",
    "\x1b[2J\x1b[H\x1b[48;2;17;29;41m \x1b[0m\x1b[H\x1b_Ga=T,i=20,C=1,q=2,s=1,v=1;//8A/w==\x1b\\" ++
        "\x1b[2;1H\x1b_Ga=T,i=21,C=1,q=2,s=1,v=1;AP8A/w==\x1b\\" ++
        "\x1b[3;3H\x1b_Ga=T,i=22,C=1,q=2,s=1,v=1,r=2,c=1;/wAA/w==\x1b\\" ++
        "\x1b[5;5H\x1b_Ga=T,i=23,C=1,q=2,s=1,v=1;AAD//w==\x1b\\\x1b[1;3r\x1b[H",
    "\x1b[2K",
    "\x1b[S",
    "\x1b[2J",
    "\x1bc\x1b[?25l\x1b]10;#ff0000\x07\x1b]11;#000000\x07\x1b_Ga=T,i=30,C=1,q=2,f=8,s=3,v=1;+P7/\x1b\\" ++
        "\x1b[2;1H\x1b_Ga=T,i=31,C=1,q=2,f=16,s=3,v=1;/gD+gP7/\x1b\\",
    "\x1b]10;#00ff00\x07\x1b]11;#0000ff\x07",
    "\x1b]4;254;#ffffff\x07",
};

test "Wattle retained content repairs match full repaint for actual VT cuts and selection cursor overlays" {
    const a = std.testing.allocator;
    const font = try @import("wattle_text").FontSet.init(a, .{ .primary = @import("test_fonts").primary_font, .size = .{ .pixels = 12 } });
    defer font.deinit();
    const owner = try output.Terminal.initConfig(a, font, .{ .history_capacity = 8 });
    // zig-audit: acknowledge catch_unreachable
    // reason: Every loop scope releases its exact immutable cut.
    defer owner.deinit() catch unreachable;
    try owner.resize(4, 10);
    const renderer = try testRenderer(a, 32 * 1024 * 1024);
    defer renderer.deinit();
    var retained = Canvas.init(a, renderer, 4 * 1024 * 1024);
    defer retained.deinit();
    var reference = Canvas.init(a, renderer, 4 * 1024 * 1024);
    defer reference.deinit();

    for (proof_cuts, 0..) |bytes, index| {
        if (index == 5) owner.selectHistoryOffset(1);
        if (index == 6) {
            owner.selectHistoryOffset(0);
            try owner.resize(5, 12);
        }
        if (index == 10) {
            try owner.feed("\x1b[1;5Ha");
            try owner.flush();
        }
        try owner.feed(bytes);
        if (index >= 16 and index < 19) {
            const phase = owner.serviceAnimations(@as(u64, @intCast(index - 16)) * 500 * std.time.ns_per_ms);
            try std.testing.expectEqual(@as(?u32, 500), phase.next_ms);
            try std.testing.expectEqual(index != 16, phase.changed);
        }
        try owner.flush();
        const cut = try owner.hold();
        // zig-audit: acknowledge catch_unreachable
        // reason: This iteration exclusively owns this exact lease.
        defer owner.release(cut) catch unreachable;
        const snap = &cut.snapshot;
        if (index == 10) try std.testing.expect(snap.content_revision > retained.damage.content_revision.? + 1);
        if (index == 14) try std.testing.expectEqual(@as(usize, 1), snap.graphics.images.len);
        if (index == 15) try std.testing.expectEqual(@as(usize, 0), snap.graphics.images.len);
        if (index == 3) retained.clearResources();
        if (index == 20) try std.testing.expectEqual(retained.damage.content_revision.?, snap.content_revision);
        try retained.prepareCut(1, snap);
        reference.invalidateContent();
        try reference.prepareCut(1, snap);
        try std.testing.expectEqualSlices(u8, reference.pixels, retained.pixels);
        if (index >= 16 and index < 19) {
            try std.testing.expectEqual(index != 17, snap.text_blink_visible);
            try expectSgr21Pixels(retained.pixels, snap, font.metrics());
        }
        if (index >= 19 and index < 23) try expectDeccaraPixels(retained.pixels, snap, index);
        if (index >= 23 and index < 27) try expectRisPixels(retained.pixels, snap, index);
        if (index >= 27 and index < 31) try expectKittyMarginPixels(retained.pixels, snap, index);
        if (index >= 31) try expectIndexedUrlPixels(retained.pixels, snap, index);
        const pixels = try a.alloc(u8, retained.pixels.len);
        defer a.free(pixels);
        const other = try a.alloc(u8, retained.pixels.len);
        defer a.free(other);
        retained.selection_paint = .{ .rows = snap.rows };
        retained.selection_paint.add(0, 0, 1);
        reference.selection_paint = retained.selection_paint;
        const usage = renderer.usage();
        const revision = retained.damage.content_revision;
        for ([_]policy.CursorDisplay{ .hidden, .shown, .outline }) |mode| {
            try testDraw(&retained, pixels, snap, mode, null);
            try testDraw(&reference, other, snap, mode, null);
            try std.testing.expectEqualSlices(u8, other, pixels);
            try std.testing.expectEqual(usage, renderer.usage());
            try std.testing.expectEqual(revision, retained.damage.content_revision);
        }
    }
}

fn fixtureSolid(x: i32, y: i32, w: u16, h: u16, color: commands.Color) commands.Command {
    return .{ .solid = .{ .rect = .{ .x = x, .y = y, .width = w, .height = h }, .color = color } };
}

fn fixtureImage(x: i32, y: i32, w: u16, h: u16, resource: commands.ResourceRef) commands.Command {
    const bounds: commands.Rect = .{ .x = x, .y = y, .width = w, .height = h };
    return .{ .rgba = .{ .destination = bounds, .clip = bounds, .resource = .{ .resource = resource, .format = .rgba8, .size = .{ .width = 1, .height = 1 } } } };
}

fn fixtureSnapshot() Snapshot {
    return .{
        .rows = 2,
        .cols = 4,
        .cell_width = 10,
        .cell_height = 10,
        .surface = .{ .width = 40, .height = 20 },
        .glyphs = @splat(&.{}),
        .backgrounds = @splat(&.{}),
        .decorations = @splat(&.{}),
        .background = fixtureSolid(0, 0, 40, 20, .{ .r = 10, .g = 20, .b = 30, .a = 255 }),
        .cursor = null,
        .cursor_shape = null,
        .cursor_text_color = null,
        .cursor_ink = &.{},
        .atlas_pixels = &.{255},
        .atlas_width = 1,
        .atlas_height = 1,
        .resource = .{ .resource = @fromBackingInt(1), .generation = @fromBackingInt(1) },
        .content_revision = 1,
        .visual_context = 1,
    };
}

fn expectPixel(bytes: []const u8, size: commands.Size, x: usize, y: usize, value: u32) !void {
    const at = (y * size.width + x) * 4;
    try std.testing.expectEqual(value, std.mem.readInt(u32, bytes[at..][0..4], @import("builtin").target.cpu.arch.endian()));
}

fn expectSgr21Pixels(pixels: []const u8, snap: *const Snapshot, metrics: @import("wattle_text").Metrics) !void {
    const w: usize = snap.cell_width;
    const h: usize = snap.cell_height;
    const thickness: usize = @max(1, metrics.underline_height);
    try std.testing.expect(h >= 2 * thickness + 1);
    const nominal = @divFloor(@as(i32, snap.cell_height) - metrics.line_height, 2) + metrics.underline_y;
    const single_y: usize = @intCast(std.math.clamp(nominal, 0, @as(i32, @intCast(h - thickness))));
    const double_y: usize = @intCast(std.math.clamp(nominal, 0, @as(i32, @intCast(h - 2 * thickness - 1))));
    try std.testing.expectEqual(@as(usize, 0), snap.glyphs[0].len);
    try std.testing.expectEqual(@as(usize, 9), snap.decorations[0].len);
    for (0..h) |y| {
        const single = y >= single_y and y < single_y + thickness;
        const pair = (y >= double_y and y < double_y + thickness) or
            (y >= double_y + thickness + 1 and y < double_y + 2 * thickness + 1);
        const red = if (pair) @as(u8, 255) else 0;
        const green = if (pair) @as(u8, 255) else 0;
        const colors = [_][4]u8{
            .{ if (single) 255 else 0, 0, 0, 255 },
            .{ red, 0, 0, 255 },
            .{ if (pair) 140 else 0, 0, 0, 255 },
            .{ 0, green, 0, 255 },
            .{ 0, 0, 0, 255 },
            .{ 0, 0, 0, 255 },
            .{ 0, if (snap.text_blink_visible) green else 0, 0, 255 },
        };
        for (colors, 0..) |expected, col| for (0..w) |x| {
            const actual = sampleInk(pixels, snap.surface, col * w + x, y);
            try std.testing.expectEqualDeep(expected, actual);
        };
    }
}

// Three rows of four spaces have a known background independent of font
// rasterization. Omission changes no pixel; explicit zero resets only the
// selected rectangle, and bare DECCARA resets the entire rendition.
fn expectDeccaraPixels(pixels: []const u8, snap: *const Snapshot, stage: usize) !void {
    const w: usize = snap.cell_width;
    const h: usize = snap.cell_height;
    for (0..snap.surface.height) |y| for (0..snap.surface.width) |x| {
        const row = y / h;
        const col = x / w;
        const painted = row < 3 and col < 4 and stage != 22 and
            !(stage == 21 and row < 2 and col >= 1 and col <= 2);
        try std.testing.expectEqualDeep(if (painted) [4]u8{ 17, 29, 41, 255 } else [4]u8{ 0, 0, 0, 255 }, sampleInk(pixels, snap.surface, x, y));
    };
}

// Named images use the same client ID on opposite banks and after RIS.
// The one-pixel source at the origin is independent of font rasterization.
fn expectRisPixels(pixels: []const u8, snap: *const Snapshot, stage: usize) !void {
    const ink: [4]u8 = switch (stage) {
        23 => .{ 255, 0, 0, 255 },
        24 => .{ 0, 0, 255, 255 },
        25 => .{ 0, 0, 0, 255 },
        26 => .{ 0, 255, 0, 255 },
        else => return error.UnexpectedResetStage,
    };
    try std.testing.expectEqual(stage == 24, snap.alternate);
    try std.testing.expectEqual(@as(usize, if (stage == 25) 0 else 1), snap.graphics.images.len);
    if (stage != 25) try std.testing.expectEqualSlices(u8, &ink, snap.graphics.images[0].pixels);
    for (0..snap.surface.height) |y| for (0..snap.surface.width) |x| {
        const expected = if (x == 0 and y == 0) ink else [4]u8{ 0, 0, 0, 255 };
        const actual = sampleInk(pixels, snap.surface, x, y);
        if (!std.mem.eql(u8, &expected, &actual)) {
            std.debug.print("RIS pixel mismatch stage={d} x={d} y={d} expected={any} actual={any}\n", .{ stage, x, y, expected, actual });
            return error.TestUnexpectedResult;
        }
    };
}

// Exact ink: one-pixel contained and fixed roots, one centred square
// whose two-row box crosses the lower scrolling margin. Partial EL
// erases only the background; top-region scrolling moves history anchors
// and leaves the crossing/fixed pixels stationary; ED2 clears the live plane.
fn expectKittyMarginPixels(pixels: []const u8, snap: *const Snapshot, stage: usize) !void {
    const w: usize = snap.cell_width;
    const h: usize = snap.cell_height;
    const side = @min(w, 2 * h);
    const x0 = 2 * w + (w - side) / 2;
    const y0 = 2 * h + (2 * h - side) / 2;
    try std.testing.expect(!snap.alternate);
    try std.testing.expectEqual(@as(usize, if (stage < 29) 4 else if (stage == 29) 3 else 0), snap.graphics.positive.len);
    for (0..snap.surface.height) |y| for (0..snap.surface.width) |x| {
        const expected: [4]u8 = if (stage == 30)
            .{ 0, 0, 0, 255 }
        else if (stage < 29 and x == 0 and y == 0)
            .{ 255, 255, 0, 255 }
        else if (x == 0 and y == (if (stage == 29) @as(usize, 0) else h))
            .{ 0, 255, 0, 255 }
        else if (x >= x0 and x < x0 + side and y >= y0 and y < y0 + side)
            .{ 255, 0, 0, 255 }
        else if (x == 4 * w and y == 4 * h)
            .{ 0, 0, 255, 255 }
        else if (stage == 27 and x < w and y < h)
            .{ 17, 29, 41, 255 }
        else
            .{ 0, 0, 0, 255 };
        const actual = sampleInk(pixels, snap.surface, x, y);
        if (!std.mem.eql(u8, &expected, &actual)) {
            std.debug.print("Kitty margin pixel mismatch stage={d} x={d} y={d} expected={any} actual={any}\n", .{ stage, x, y, expected, actual });
            return error.TestUnexpectedResult;
        }
    };
}

// The raw vectors have natural three-pixel extents. Check independent
// palette-slot and source-over expectations, including zero alpha.
fn expectIndexedUrlPixels(pixels: []const u8, snap: *const Snapshot, stage: usize) !void {
    const changed = stage > 31;
    const bg: [4]u8 = if (changed) .{ 0, 0, 255, 255 } else .{ 0, 0, 0, 255 };
    const fg: [4]u8 = if (changed) .{ 0, 255, 0, 255 } else .{ 255, 0, 0, 255 };
    const url: [4]u8 = .{ 0, 135, 189, 255 };
    const half: [4]u8 = if (changed) .{ 0, 68, 222, 255 } else .{ 0, 68, 95, 255 };
    const solid_pixels = [_][4]u8{ bg, url, fg };
    const alpha = [_][4]u8{ bg, half, url };
    try std.testing.expectEqual(@as(usize, 2), snap.graphics.images.len);
    for (0..snap.surface.height) |y| for (0..snap.surface.width) |x| {
        const expected = if (x < 3 and y == 0) solid_pixels[x] else if (x < 3 and y == snap.cell_height) alpha[x] else bg;
        const actual = sampleInk(pixels, snap.surface, x, y);
        if (!std.mem.eql(u8, &expected, &actual)) {
            std.debug.print("Indexed URL pixel mismatch stage={d} x={d} y={d} expected={any} actual={any}\n", .{ stage, x, y, expected, actual });
            return error.TestUnexpectedResult;
        }
    };
}

test "Wattle independent pixels prove depth order selection ink cursor and clipped pane" {
    const a = std.testing.allocator;
    const renderer = try testRenderer(a, 4 * 1024 * 1024);
    defer renderer.deinit();
    var pane = Canvas.init(a, renderer, 4096);
    defer pane.deinit();
    var snap = fixtureSnapshot();
    const blue: commands.Color = .{ .r = 0, .g = 0, .b = 255, .a = 255 };
    const cyan: commands.Color = .{ .r = 0, .g = 255, .b = 255, .a = 255 };
    const yellow: commands.Color = .{ .r = 255, .g = 255, .b = 0, .a = 255 };
    snap.backgrounds[0] = &.{ fixtureSolid(0, 0, 8, 10, blue), fixtureSolid(10, 0, 10, 10, blue) };
    snap.decorations[0] = &.{fixtureSolid(12, 0, 2, 10, cyan)};
    const color_ref: commands.ResourceRef = .{ .resource = @fromBackingInt(2), .generation = @fromBackingInt(1) };
    snap.color_resource = color_ref;
    snap.color_atlas_width = 1;
    snap.color_atlas_height = 1;
    snap.color_atlas_pixels = &.{ 220, 30, 100, 255 };
    const alpha: commands.Command = .{ .alpha_mask = .{
        .destination = .{ .x = 11, .y = 1, .width = 2, .height = 4 },
        .clip = .{ .x = 10, .y = 0, .width = 10, .height = 10 },
        .resource = .{ .resource = snap.resource, .format = .alpha8, .size = .{ .width = 1, .height = 1 } },
        .color = yellow,
        .cursor_component = true,
    } };
    snap.glyphs[0] = &.{ alpha, fixtureSolid(20, 0, 10, 10, yellow), fixtureImage(15, 1, 3, 4, color_ref) };
    // Equal and narrower clips on the second row exercise both origins.
    var direct = alpha;
    direct.alpha_mask.clip = direct.alpha_mask.destination;
    var cropped = alpha;
    cropped.alpha_mask.destination.x = 21;
    cropped.alpha_mask.clip = .{ .x = 22, .y = 1, .width = 1, .height = 4 };
    snap.glyphs[1] = &.{ direct, cropped };
    const refs = [_]commands.ResourceRef{
        .{ .resource = @fromBackingInt(3), .generation = @fromBackingInt(1) },
        .{ .resource = @fromBackingInt(4), .generation = @fromBackingInt(1) },
        .{ .resource = @fromBackingInt(5), .generation = @fromBackingInt(1) },
    };
    const image_type = @TypeOf(snap.graphics.images[0]);
    const images = [_]image_type{
        .{ .resource = refs[0], .size = .{ .width = 1, .height = 1 }, .pixels = &.{ 255, 0, 0, 255 } },
        .{ .resource = refs[1], .size = .{ .width = 1, .height = 1 }, .pixels = &.{ 0, 255, 0, 255 } },
        .{ .resource = refs[2], .size = .{ .width = 1, .height = 1 }, .pixels = &.{ 255, 255, 255, 255 } },
    };
    snap.graphics = .{
        .images = &images,
        .deep = &.{fixtureImage(0, 0, 10, 10, refs[0])},
        .negative = &.{fixtureImage(10, 0, 10, 10, refs[1])},
        .positive = &.{fixtureImage(20, 0, 10, 10, refs[2])},
    };
    snap.cursor_cell = .{ .x = 10, .y = 0, .width = 10, .height = 10 };
    snap.cursor_shape = .block;
    snap.cursor_text_color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
    snap.cursor = fixtureSolid(10, 0, 10, 10, .{ .r = 230, .g = 40, .b = 70, .a = 255 });
    try pane.prepareCut(1, &snap);
    var pixels: [40 * 20 * 4]u8 = undefined;
    try testDraw(&pane, &pixels, &snap, .hidden, null);
    try expectPixel(&pixels, snap.surface, 5, 5, 0x000000ff);
    try expectPixel(&pixels, snap.surface, 9, 5, 0x00ff0000);
    try expectPixel(&pixels, snap.surface, 11, 2, 0x00ffff00);
    try expectPixel(&pixels, snap.surface, 13, 2, 0x0000ffff);
    try expectPixel(&pixels, snap.surface, 15, 2, 0x00dc1e64);
    try expectPixel(&pixels, snap.surface, 18, 5, 0x0000ff00);
    try expectPixel(&pixels, snap.surface, 25, 5, 0x00ffffff);
    try expectPixel(&pixels, snap.surface, 35, 5, 0x000a141e);
    try expectPixel(&pixels, snap.surface, 11, 12, 0x00ffff00);
    try expectPixel(&pixels, snap.surface, 12, 12, 0x00ffff00);
    try expectPixel(&pixels, snap.surface, 21, 12, 0x000a141e);
    try expectPixel(&pixels, snap.surface, 22, 12, 0x00ffff00);
    pane.selection_paint = .{ .rows = 2 };
    pane.selection_paint.add(0, 1, 1);
    snap.selection_background = .{ .r = 80, .g = 100, .b = 140 };
    snap.selection_foreground = .{ .r = 240, .g = 241, .b = 242 };
    try testDraw(&pane, &pixels, &snap, .hidden, null);
    try expectPixel(&pixels, snap.surface, 11, 2, 0x00f0f1f2);
    try expectPixel(&pixels, snap.surface, 15, 2, 0x00dc1e64);
    try expectPixel(&pixels, snap.surface, 19, 8, 0x0050648c);
    try testDraw(&pane, &pixels, &snap, .outline, null);
    try expectPixel(&pixels, snap.surface, 10, 5, 0x00e62846);
    try expectPixel(&pixels, snap.surface, 19, 8, 0x00e62846);
    try expectPixel(&pixels, snap.surface, 18, 8, 0x0050648c);
    var visual: cursor_effects.Visual = .{ .rect = .{ .x = 10, .y = 0, .width = 10, .height = 10 }, .ghost_count = 1, .stretch = .{ 0, 0 } };
    visual.ghosts[0] = .{ .rect = .{ .x = 0, .y = 0, .width = 10, .height = 10 }, .alpha = 128 };
    try testDraw(&pane, &pixels, &snap, .shown, visual);
    try expectPixel(&pixels, snap.surface, 11, 2, 0x00ffffff);
    try expectPixel(&pixels, snap.surface, 15, 2, 0x00dc1e64);
    try expectPixel(&pixels, snap.surface, 18, 8, 0x00e62846);
    // Independent alpha arithmetic: ghost over opaque blue.
    try expectPixel(&pixels, snap.surface, 5, 5, 0x007314a2);
    try std.testing.expectEqual(@as(u32, 5), renderer.usage().textures);
    snap.graphics = .{};
    snap.content_revision = 2;
    snap.visual_context = 2;
    try pane.prepareCut(1, &snap);
    try testDraw(&pane, &pixels, &snap, .hidden, null);
    try expectPixel(&pixels, snap.surface, 25, 5, 0x00ffff00);
    try std.testing.expectEqual(@as(u32, 2), renderer.usage().textures);
    try std.testing.expectEqual(@as(usize, 0), pane.images.len);
    // Explicit clip and foreign renderer admission; no writes outside.
    @memset(&pixels, 0x55);
    const foreign = try testRenderer(a, 4096);
    defer foreign.deinit();
    const wrong = try foreign.begin(try testTarget(&pixels, snap.surface), null);
    try std.testing.expectError(error.WrongOwner, pane.drawCut(try wrong.canvas(), .{ .x = 5, .y = 5, .width = 20, .height = 10 }, &snap, .hidden, 1, null));
    try wrong.end();
    for (pixels) |value| try std.testing.expectEqual(@as(u8, 0x55), value);
    const drawing = try renderer.begin(try testTarget(&pixels, snap.surface), null);
    try pane.drawCut(try drawing.canvas(), .{ .x = 5, .y = 5, .width = 20, .height = 10 }, &snap, .hidden, 1, null);
    try drawing.end();
    try expectPixel(&pixels, snap.surface, 4, 5, 0x55555555);
    try expectPixel(&pixels, snap.surface, 25, 5, 0x55555555);
    try expectPixel(&pixels, snap.surface, 10, 10, 0x000000ff);
}

test "narrow repair bounds preserve painter order and exclude edge contact" {
    var snap = fixtureSnapshot();
    const ink = snap.background.solid.color;
    const row = [_]commands.Command{
        fixtureSolid(5, 0, 5, 10, ink), // ends at the left edge
        fixtureImage(19, 0, 3, 10, snap.resource),
        fixtureSolid(20, 0, 10, 10, ink), // begins at the right edge
        .{ .alpha_mask = .{
            .destination = .{ .x = 8, .y = 0, .width = 3, .height = 10 },
            .clip = .{ .x = 8, .y = 0, .width = 3, .height = 10 },
            .resource = .{ .resource = snap.resource, .format = .alpha8, .size = .{ .width = 1, .height = 1 } },
            .color = ink,
            .blink = true,
        } },
        fixtureSolid(std.math.maxInt(i32), 0, 1, 10, ink),
    };
    snap.glyphs[0] = &row;
    snap.glyphs[1] = row[0..1];
    var work: RepairWork = .{ .snapshot = &snap };
    try work.repairRange(0, 1, .{ .x = 10, .y = 0, .width = 10, .height = 10 }, true, false);
    try std.testing.expectEqual(@as(u64, 3), work.visits);
    try work.repairRange(1, 2, .{ .x = 10, .y = 10, .width = 10, .height = 10 }, true, false);
    try std.testing.expectEqual(@as(u64, 4), work.visits);
    try std.testing.expectEqual(@as(usize, 3), work.glyphs[0].len);
    try std.testing.expectEqual(&row[1], &work.glyphs[0][0]);
    try std.testing.expectEqual(@as(usize, 0), work.glyphs[1].len);
}

test "only an opaque background covering the pane replaces its matte" {
    var snap = fixtureSnapshot();
    try std.testing.expect(policy.opaqueBackground(&snap));
    try std.testing.expectEqual(@as(u64, 1), RepairWork.fullReplay(&snap));
    snap.background.solid.rect.width -= 1;
    try std.testing.expect(!policy.opaqueBackground(&snap));
    snap.background.solid.rect.width += 1;
    snap.background.solid.rect.x = 1;
    try std.testing.expect(!policy.opaqueBackground(&snap));
    snap.background.solid.rect.x = 0;
    snap.background.solid.color.a = 254;
    try std.testing.expectEqual(@as(u64, 2), RepairWork.fullReplay(&snap));
}

test "Wattle translucent repair and text blink phase reconstruct without accumulated ink" {
    const a = std.testing.allocator;
    const renderer = try testRenderer(a, 4096);
    defer renderer.deinit();
    var pane = Canvas.init(a, renderer, 4096);
    defer pane.deinit();
    var snap = fixtureSnapshot();
    snap.background = fixtureSolid(0, 0, 40, 20, .{ .r = 100, .g = 80, .b = 60, .a = 128 });
    const bright: commands.Color = .{ .r = 240, .g = 120, .b = 20, .a = 255 };
    snap.glyphs[0] = &.{fixtureSolid(0, 0, 5, 10, bright)};
    try pane.prepareCut(1, &snap);
    try expectPixel(pane.pixels, snap.surface, 2, 2, 0x00f07814);
    try expectPixel(pane.pixels, snap.surface, 8, 2, 0x0032281e);
    snap.glyphs[0] = &.{};
    snap.content_revision += 1;
    snap.row_generations[0] += 1;
    snap.row_damage[0] = .{ .first = 0, .after = 5 };
    try pane.prepareCut(1, &snap);
    try expectPixel(pane.pixels, snap.surface, 2, 2, 0x0032281e);
    try expectPixel(pane.pixels, snap.surface, 8, 2, 0x0032281e);
    var blink = fixtureSolid(0, 0, 5, 10, bright);
    blink.solid.blink = true;
    snap.glyphs[0] = &.{blink};
    snap.content_revision += 1;
    snap.row_generations[0] += 1;
    snap.text_blink_rows[0] = true;
    try pane.prepareCut(1, &snap);
    try expectPixel(pane.pixels, snap.surface, 2, 2, 0x00f07814);
    const revision = pane.damage.content_revision;
    const textures = renderer.usage();
    for ([_]bool{ false, true, false, true }) |phase| {
        snap.text_blink_visible = phase;
        try pane.prepareCut(1, &snap);
        try expectPixel(pane.pixels, snap.surface, 2, 2, if (phase) 0x00f07814 else 0x0032281e);
        try std.testing.expectEqual(revision, pane.damage.content_revision);
        try std.testing.expectEqual(textures, renderer.usage());
    }
}

test "Wattle rejected resources and content budgets invalidate repairs and recover without stale draws" {
    const a = std.testing.allocator;
    const renderer = try testRenderer(a, 4096);
    defer renderer.deinit();
    var pane = Canvas.init(a, renderer, 1);
    defer pane.deinit();
    var snap = fixtureSnapshot();
    try std.testing.expectError(error.ContentBudget, pane.prepareCut(1, &snap));
    try std.testing.expectEqual(@as(u32, 0), renderer.usage().textures);
    try std.testing.expectEqual(@as(usize, 0), pane.pixels.len);
    pane.max_content_bytes = 4096;
    try pane.prepareCut(1, &snap);
    const old = pane.atlas[0].?.texture;
    snap.resource.generation = @fromBackingInt(2);
    snap.atlas_width = 2048;
    snap.atlas_height = 2048;
    try std.testing.expectError(error.SourceTooLarge, pane.prepareCut(1, &snap));
    try std.testing.expectEqual(old, pane.atlas[0].?.texture);
    try std.testing.expect(pane.damage.content_revision == null);
    const too_large: [65 * 65]u8 = @splat(255);
    snap.atlas_width = 65;
    snap.atlas_height = 65;
    snap.atlas_pixels = &too_large;
    try std.testing.expectError(error.TextureBudget, pane.prepareCut(1, &snap));
    try std.testing.expectEqual(old, pane.atlas[0].?.texture);
    snap.atlas_width = 1;
    snap.atlas_height = 1;
    snap.atlas_pixels = &.{255};
    var pixels: [40 * 20 * 4]u8 = @splat(0x55);
    try std.testing.expectError(error.UnpreparedContent, testDraw(&pane, &pixels, &snap, .hidden, null));
    for (pixels) |byte| try std.testing.expectEqual(@as(u8, 0x55), byte);
    try pane.prepareCut(2, &snap);
    try std.testing.expectEqual(@as(u64, 2), pane.generation);
    try testDraw(&pane, &pixels, &snap, .hidden, null);
    try expectPixel(&pixels, snap.surface, 2, 2, 0x000a141e);
    try std.testing.expectEqual(@as(u32, 1), renderer.usage().textures);
}

test "Wattle actual worker survives backend budget refusal and retries a new accepted cut" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const owner = try terminal.Terminal.create(a, threaded.io(), std.testing.environ, .{
        .shell = "/bin/sh",
        .command = "stty -echo; printf 'HELLO\\033]0;READY\\007'; read line; printf 'WORLD\\033]0;CONTINUED\\007'; sleep 30",
        .rows = 4,
        .columns = 20,
    }, .{
        .text = .{ .private = .{ .regular = .{ .path = .{ .primary = @import("test_fonts").primary_font, .size = .{ .pixels = 15 } } } } },
        .box_drawing = .{ .dpi_x = .{ .numerator = 96, .denominator = 1 }, .dpi_y = .{ .numerator = 96, .denominator = 1 } },
        .shape_cache = .{ .entry_capacity = 32, .scalar_capacity = 128, .glyph_capacity = 128, .max_sequence_scalars = 16 },
        .atlas = .{ .width = 256, .height = 256, .entry_capacity = 128 },
        .shaped_capacity = 128,
        .raster_bytes = 256 * 256,
    }, null, true);
    defer owner.destroy();
    const renderer = try testRenderer(a, 4 * 1024 * 1024);
    defer renderer.deinit();
    var pane = Canvas.init(a, renderer, 1);
    defer pane.deinit();
    const Wait = struct {
        fn title(t: *terminal.Terminal, io: std.Io, expected: []const u8) !u64 {
            for (0..5000) |_| {
                const status = t.snapshot();
                if (status.failure) |failure| return failure;
                if (status.presentation_failure) |failure| return failure;
                if (std.mem.eql(u8, status.title[0..status.title_len], expected)) return status.revision;
                try std.Io.sleep(io, .fromMilliseconds(1), .awake);
            }
            return error.Timeout;
        }
    };
    const ready = try Wait.title(owner, threaded.io(), "READY");
    try std.testing.expect(ready != 0);
    owner.requestFrame();
    var refused = false;
    for (0..5000) |_| {
        pane.update(owner) catch |failure| {
            try std.testing.expectEqual(error.ContentBudget, failure);
            refused = true;
            break;
        };
        try std.Io.sleep(threaded.io(), .fromMilliseconds(1), .awake);
    }
    try std.testing.expect(refused and pane.frame() == null and pane.lease == null);
    try owner.submit(.{ .input = .{ .bytes = "GO\n" } });
    const continued = try Wait.title(owner, threaded.io(), "CONTINUED");
    try std.testing.expect(continued > ready);
    pane.max_content_bytes = 4 * 1024 * 1024;
    owner.requestFrame();
    for (0..5000) |_| {
        try pane.update(owner);
        if (pane.frame()) |info| {
            if (info.terminal_revision >= continued) break;
            owner.requestFrame();
        }
        try std.Io.sleep(threaded.io(), .fromMilliseconds(1), .awake);
    }
    const info = pane.frame() orelse return error.MissingFrame;
    try std.testing.expect(info.terminal_revision >= continued);
    const bytes = try a.alloc(u8, pane.pixels.len);
    defer a.free(bytes);
    const original = try a.dupe(u8, pane.pixels);
    defer a.free(original);
    const usage = renderer.usage();
    const target = try renderer.begin(try testTarget(bytes, info.surface), null);
    try pane.draw(try target.canvas(), .{ .x = 0, .y = 0, .width = info.surface.width, .height = info.surface.height }, .hidden, 1, null);
    try target.end();
    try std.testing.expectEqualSlices(u8, original, bytes);
    pane.invalidateContent();
    try pane.prepare();
    try std.testing.expectEqual(info, pane.frame().?);
    try std.testing.expectEqualSlices(u8, original, pane.pixels);
    try std.testing.expectEqual(usage, renderer.usage());
    pane.hide();
    pane.hide();
    try std.testing.expectEqual(@as(usize, 0), pane.pixels.len);
    try std.testing.expectEqual(info, pane.frame().?);
    try std.testing.expectEqual(usage, renderer.usage());
    @memset(bytes, 0x55);
    const hidden = try renderer.begin(try testTarget(bytes, info.surface), null);
    try std.testing.expectError(error.UnpreparedContent, pane.draw(try hidden.canvas(), .{ .x = 0, .y = 0, .width = info.surface.width, .height = info.surface.height }, .hidden, 1, null));
    try hidden.end();
    for (bytes) |byte| try std.testing.expectEqual(@as(u8, 0x55), byte);
    try pane.prepare();
    try std.testing.expectEqual(info, pane.frame().?);
    try std.testing.expectEqualSlices(u8, original, pane.pixels);
    try std.testing.expectEqual(usage, renderer.usage());
    try std.testing.expect(owner.snapshot().failure == null);
}

test "Wattle full canonical image inventory retires stale high identities without disturbing atlas" {
    const a = std.testing.allocator;
    const renderer = try testRenderer(a, 4096);
    defer renderer.deinit();
    var pane = Canvas.init(a, renderer, 4096);
    defer pane.deinit();
    var snap = fixtureSnapshot();
    try pane.prepareCut(1, &snap);
    const atlas = pane.atlas[0].?.texture;
    const count = limits.maximum_output_images;
    const image_type = @TypeOf(snap.graphics.images[0]);
    var images: [count]image_type = undefined;
    var pixels: [count][4]u8 = undefined;
    for (&images, &pixels, 0..) |*image, *bytes, i| {
        bytes.* = .{ @intCast(i), 30, 80, 255 };
        image.* = .{
            .resource = .{ .resource = try commands.ResourceId.init(limits.first_image_resource + i), .generation = @fromBackingInt(1) },
            .size = .{ .width = 1, .height = 1 },
            .pixels = bytes,
        };
    }
    const last: commands.ResourceView = .{ .resource = images[count - 1].resource, .size = .{ .width = 1, .height = 1 }, .format = .rgba8 };
    snap.graphics.images = &images;
    snap.graphics.positive = &.{fixtureImage(20, 0, 10, 10, last.resource)};
    snap.content_revision += 1;
    snap.visual_context += 1;
    try pane.prepareCut(1, &snap);
    try std.testing.expectEqual(@as(u32, count + 1), renderer.usage().textures);
    try std.testing.expectEqual(@as(usize, count), pane.images.len);
    try std.testing.expectEqual(atlas, pane.atlas[0].?.texture);
    const old_high = try pane.lookup(last);
    try expectPixel(pane.pixels, snap.surface, 25, 5, 0x00ff1e50);
    snap.graphics.images = images[0..2];
    snap.graphics.positive = &.{};
    snap.content_revision += 1;
    snap.visual_context += 1;
    try pane.prepareCut(1, &snap);
    try std.testing.expectError(error.MissingTexture, pane.lookup(last));
    try std.testing.expectEqual(@as(u32, 3), renderer.usage().textures);
    try std.testing.expectEqual(atlas, pane.atlas[0].?.texture);
    try expectPixel(pane.pixels, snap.surface, 25, 5, 0x000a141e);
    images[count - 1].resource.generation = @fromBackingInt(2);
    snap.graphics.images = &images;
    snap.content_revision += 1;
    snap.visual_context += 1;
    try pane.prepareCut(1, &snap);
    try std.testing.expectError(error.StaleTexture, pane.lookup(last));
    var current = last;
    current.resource = images[count - 1].resource;
    try std.testing.expect(!std.meta.eql(old_high, try pane.lookup(current)));
    snap.graphics = .{};
    snap.content_revision += 1;
    snap.visual_context += 1;
    try pane.prepareCut(1, &snap);
    try std.testing.expectEqual(@as(usize, 0), pane.images.len);
    try std.testing.expectEqual(@as(u32, 1), renderer.usage().textures);
    try std.testing.expectEqual(atlas, pane.atlas[0].?.texture);
}

fn glesProofRenderer(max_commands: u32, max_textures: u32) !struct { renderer: *drawingModule(.gles).Renderer, modifier: u64 } {
    const gpu = drawingModule(.gles);
    const linux = std.os.linux;
    const node = std.testing.environ.getPosix("WATTLE_GLES_RENDER_NODE") orelse return error.RenderNodeUnavailable;
    const read = std.testing.environ.getPosix("WATTLE_GLES_READ") orelse return error.GlesReadRequired;
    const value = std.testing.environ.getPosix("WATTLE_GLES_MODIFIER") orelse return error.ModifierUnavailable;
    const modifier = try std.fmt.parseInt(u64, value, 0);
    const destination_read = std.meta.stringToEnum(gpu.DestinationRead, read) orelse return error.InvalidGlesRead;
    const opened = linux.openat(linux.AT.FDCWD, node, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return error.RenderNodeUnavailable;
    const fd: i32 = @intCast(opened);
    defer @import("host_wake.zig").close(fd);
    return .{
        .modifier = modifier,
        .renderer = try gpu.Renderer.init(std.testing.allocator, .{
            .device = .{ .render_fd = fd, .destination_read = destination_read },
            .max_extent = .{ .width = 4096, .height = 4096 },
            .max_targets = 2,
            .max_target_bytes = 128 * 1024 * 1024,
            .limits = .{ .max_textures = max_textures, .max_texture_bytes = 16 * 1024 * 1024, .max_total_texture_bytes = 64 * 1024 * 1024 },
            .max_commands = max_commands,
            .max_coordinates = 2 * 1024 * 1024,
        }),
    };
}

test "opt-in GPU pane replays canonical cuts with exact CPU pixels" {
    const gles = @import("app_options").gles_proof;
    if (comptime !@import("app_options").vulkan_proof and !gles) return error.SkipZigTest;
    const backend: Backend = if (gles) .gles else .compute;
    const gpu = drawingModule(backend);
    const a = std.testing.allocator;
    const font = try @import("wattle_text").FontSet.init(a, .{ .primary = @import("test_fonts").primary_font, .size = .{ .pixels = 15 } });
    defer font.deinit();
    const owner = try output.Terminal.initConfig(a, font, .{ .history_capacity = 8 });
    // zig-audit: acknowledge catch_unreachable
    // reason: Each held cut retires inside its exact loop scope.
    defer owner.deinit() catch unreachable;
    try owner.resize(4, 10);
    const cpu_renderer = try testRenderer(a, 32 * 1024 * 1024);
    defer cpu_renderer.deinit();
    const proof = if (gles) try glesProofRenderer(65536, 512) else {};
    const modifier = if (gles) proof.modifier else {};
    const renderer = if (gles) proof.renderer else try gpu.Renderer.init(a, .{
        .extent = .{ .width = 320, .height = 200 },
        .max_commands = 65536,
        .max_textures = 512,
        .max_texture_bytes = 8 * 1024 * 1024,
        .mapping_coordinates = 2 * 1024 * 1024,
        .composite = true,
        .rounded_geometry = true,
        .compute_tiles = true,
        .max_allocation_bytes = 256 * 1024 * 1024,
    });
    defer renderer.deinit() catch |failure| std.debug.panic("GPU proof retirement: {t}", .{failure});
    const target = if (gles) try renderer.createTarget(.{ .width = 320, .height = 200 }, modifier) else {};
    defer if (gles) renderer.destroyTarget(target) catch |failure| std.debug.panic("GPU proof target retirement: {t}", .{failure});
    const Direct = CanvasFor(backend);
    var cpu = Canvas.init(a, cpu_renderer, 4 * 1024 * 1024);
    defer cpu.deinit();
    var direct = Direct.init(a, renderer, 4 * 1024 * 1024);
    defer direct.deinit();
    const black: render.Rgb = .{ .red = 0, .green = 0, .blue = 0 };
    var checks: usize = 0;
    for (proof_cuts, 0..) |bytes, index| {
        if (index == 5) owner.selectHistoryOffset(1);
        if (index == 6) {
            owner.selectHistoryOffset(0);
            try owner.resize(5, 12);
        }
        if (index == 10) {
            try owner.feed("\x1b[1;5Ha");
            try owner.flush();
        }
        try owner.feed(bytes);
        if (index >= 16 and index < 19) {
            const phase = owner.serviceAnimations(@as(u64, @intCast(index - 16)) * 500 * std.time.ns_per_ms);
            try std.testing.expectEqual(@as(?u32, 500), phase.next_ms);
            try std.testing.expectEqual(index != 16, phase.changed);
        }
        try owner.flush();
        const cut = try owner.hold();
        // zig-audit: acknowledge catch_unreachable
        // reason: This iteration holds exactly one immutable output lease.
        defer owner.release(cut) catch unreachable;
        const snap = &cut.snapshot;
        const generation: u64 = if (index < 6) 1 else 2;
        if (index == 20) try std.testing.expectEqual(cpu.damage.content_revision.?, snap.content_revision);
        try cpu.prepareCut(generation, snap);
        try direct.prepareCut(generation, snap);
        try std.testing.expectEqual(@as(usize, 0), direct.pixels.len);
        if (index >= 16 and index < 19) {
            try std.testing.expectEqual(index != 17, snap.text_blink_visible);
            try expectSgr21Pixels(cpu.pixels, snap, font.metrics());
        }
        if (index >= 19 and index < 23) try expectDeccaraPixels(cpu.pixels, snap, index);
        if (index >= 23 and index < 27) try expectRisPixels(cpu.pixels, snap, index);
        if (index >= 27 and index < 31) try expectKittyMarginPixels(cpu.pixels, snap, index);
        if (index >= 31) try expectIndexedUrlPixels(cpu.pixels, snap, index);
        cpu.selection_paint = .{ .rows = snap.rows };
        cpu.selection_paint.add(0, 0, 1);
        direct.selection_paint = cpu.selection_paint;
        const extent: render.Extent = .{ .width = snap.surface.width + 16, .height = snap.surface.height + 12 };
        if (gles) try renderer.resizeTarget(target, extent) else try renderer.resize(extent);
        const byte_count = @as(usize, extent.width) * extent.height * 4;
        const expected = try a.alloc(u8, byte_count);
        defer a.free(expected);
        const actual = try a.alloc(u8, byte_count);
        defer a.free(actual);
        const options: render.Target.Options = .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = @as(usize, extent.width) * 4, .max_bytes = byte_count };
        // Complete, clipped, oversized and offscreen placements preserve
        // original sampling geometry. A non-black surround detects
        // overpaint beyond the exact retained content extent.
        const surround: render.Rgb = .{ .red = 17, .green = 29, .blue = 41 };
        for ([_]render.Rect{
            .{ .x = 7, .y = 5, .width = snap.surface.width, .height = snap.surface.height },
            .{ .x = 7, .y = 5, .width = snap.surface.width - 3, .height = snap.surface.height - 2 },
            .{ .x = 7, .y = 5, .width = snap.surface.width + 3, .height = snap.surface.height + 2 },
            .{ .x = -3, .y = -2, .width = snap.surface.width, .height = snap.surface.height },
        }) |rect| {
            for ([_]policy.CursorDisplay{ .hidden, .shown, .outline }) |mode| {
                const c = try cpu_renderer.begin(try render.Target.init(expected, options), null);
                // zig-audit: acknowledge catch_unreachable
                // reason: Exact CPU frame lease until successful end.
                errdefer c.abort() catch unreachable;
                try c.clear(surround);
                try cpu.drawCut(try c.canvas(), rect, snap, mode, 1, null);
                try c.end();
                const g = if (gles) try renderer.begin(target, null) else try renderer.begin(null);
                // zig-audit: acknowledge catch_unreachable
                // reason: Exact GPU recording lease until successful end.
                errdefer g.abort() catch unreachable;
                try g.clear(surround);
                try direct.drawCut(try g.canvas(), rect, snap, mode, 1, null);
                try g.end();
                if (gles) try renderer.capture(target, try render.Target.init(actual, options)) else try renderer.capture(try render.Target.init(actual, options));
                try std.testing.expectEqualSlices(u8, expected, actual);
                checks += 1;
            }
        }
        if (index == 14) try std.testing.expectEqual(@as(usize, 1), direct.images.len);
        if (index == 15) try std.testing.expectEqual(@as(usize, 0), direct.images.len);
    }
    // The first compute path is deliberately full replay. Compare it
    // against the existing damage-retained CPU path on the same real
    // immutable cuts at realistic extents.
    const geometry = try owner.hold();
    const cell_width = geometry.snapshot.cell_width;
    const cell_height = geometry.snapshot.cell_height;
    try owner.release(geometry);
    cpu.max_content_bytes = 64 * 1024 * 1024;
    direct.max_content_bytes = cpu.max_content_bytes;
    for ([_]render.Extent{ .{ .width = 800, .height = 540 }, .{ .width = 3840, .height = 2160 } }, 0..) |extent, lane| {
        const cols: u16 = @intCast(@min(limits.maximum_columns, extent.width / cell_width));
        const rows: u16 = @intCast(@min(limits.maximum_rows, extent.height / cell_height));
        try owner.resize(rows, cols);
        try owner.feed("\x1b[2J\x1b[H\x1b[0m");
        const text_width = @min(cols - 1, 120);
        var row_bytes: [512]u8 = undefined;
        for (row_bytes[0..text_width], 0..) |*value, n| value.* = @as(u8, 'a') + @as(u8, @intCast(n % 26));
        for (0..rows) |row| {
            var escape: [32]u8 = undefined;
            try owner.feed(try std.fmt.bufPrint(&escape, "\x1b[{d};1H", .{row + 1}));
            // Keep the wide run and exercise the last partial, exact and
            // overflowing batch sizes against the scalar CPU reference.
            const width = if (row < 3 and text_width >= 65) 63 + row else text_width;
            try owner.feed(row_bytes[0..width]);
        }
        try owner.flush();
        if (gles) try renderer.resizeTarget(target, extent) else try renderer.resize(extent);
        const byte_count = @as(usize, extent.width) * extent.height * 4;
        const expected = try a.alloc(u8, byte_count);
        defer a.free(expected);
        const actual = try a.alloc(u8, byte_count);
        defer a.free(actual);
        const options: render.Target.Options = .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = @as(usize, extent.width) * 4, .max_bytes = byte_count };
        for (0..11) |step| {
            var escape: [48]u8 = undefined;
            try owner.feed(try std.fmt.bufPrint(&escape, "\x1b[{d};1H{s}", .{ step % rows + 1, if (step % 2 == 0) "changed" else "UPDATED" }));
            try owner.flush();
            const cut = try owner.hold();
            // zig-audit: acknowledge catch_unreachable
            // reason: The same immutable cut remains held across both completed renderings.
            defer owner.release(cut) catch unreachable;
            const snap = &cut.snapshot;
            const rect: render.Rect = .{ .x = 0, .y = 0, .width = snap.surface.width, .height = snap.surface.height };
            cpu.selection_paint = .{};
            direct.selection_paint = .{};
            try cpu.prepareCut(4 + lane, snap);
            const c = try cpu_renderer.begin(try render.Target.init(expected, options), null);
            // zig-audit: acknowledge catch_unreachable
            // reason: Exact CPU frame lease.
            errdefer c.abort() catch unreachable;
            try c.clear(black);
            try cpu.drawCut(try c.canvas(), rect, snap, .shown, 1, null);
            try c.end();
            try direct.prepareCut(4 + lane, snap);
            const g = if (gles) try renderer.begin(target, null) else try renderer.begin(null);
            // zig-audit: acknowledge catch_unreachable
            // reason: Exact GPU recording lease.
            errdefer g.abort() catch unreachable;
            try g.clear(black);
            try direct.drawCut(try g.canvas(), rect, snap, .shown, 1, null);
            try g.end();
            if (gles) try renderer.capture(target, try render.Target.init(actual, options)) else try renderer.capture(try render.Target.init(actual, options));
            try std.testing.expectEqualSlices(u8, expected, actual);
            checks += 1;
        }
        const usage = renderer.info();
        if (gles) {
            std.debug.print("GLES_PANE_EXTENT {d}x{d} rows={d} cols={d} target_bytes={d} texture_bytes={d}\n", .{ extent.width, extent.height, rows, cols, usage.target_bytes, usage.textures.texture_bytes });
        } else std.debug.print("GPU_PANE_EXTENT {d}x{d} rows={d} cols={d} text_cols={d} cpu_pane_bytes={d} gpu_target_bytes={d} gpu_transfer_bytes={d} gpu_texture_bytes={d}\n", .{
            extent.width, extent.height, rows, cols, text_width, cpu.pixels.len, usage.image_bytes, usage.transfer_bytes, usage.texture_bytes,
        });
    }
    // A resource or logical admission refusal must leave no drawable
    // stale cut; the same owner can subsequently repair it.
    const bad = fixtureSnapshot();
    direct.max_content_bytes = 1;
    try std.testing.expectError(error.ContentBudget, direct.prepareCut(3, &bad));
    try std.testing.expect(direct.damage.content_revision == null);
    direct.max_content_bytes = 4096;
    try direct.prepareCut(3, &bad);
    try std.testing.expectEqual(@as(usize, 0), direct.pixels.len);
    const info = renderer.info();
    if (gles) {
        std.debug.print("GLES_PANE checks={d} target_bytes={d} texture_bytes={d}\n", .{ checks, info.target_bytes, info.textures.texture_bytes });
    } else std.debug.print("GPU_PANE checks={d} device={s} textures={d} target_bytes={d} transfer_bytes={d} texture_bytes={d} cpu_pane_bytes={d}\n", .{
        checks, std.mem.sliceTo(&info.name, 0), info.texture_count, info.image_bytes, info.transfer_bytes, info.texture_bytes, direct.pixels.len,
    });
}

test "active pane retention follows damage admits one target and returns to replay" {
    const gles = @import("app_options").gles_proof;
    if (comptime !@import("app_options").vulkan_proof and !gles) return error.SkipZigTest;
    const backend: Backend = if (gles) .gles else .compute;
    const gpu = drawingModule(backend);
    const a = std.testing.allocator;
    const font = try @import("wattle_text").FontSet.init(a, .{ .primary = @import("test_fonts").primary_font, .size = .{ .pixels = 10 } });
    defer font.deinit();
    const state = @import("output_state");
    const owner = try state.State(false).initConfig(a, font, .{ .history_capacity = 8 });
    defer owner.deinit();
    defer if (owner.leased) owner.release();
    try owner.resize(24, 80);
    const extent: render.Extent = .{ .width = 1000, .height = 650 };
    const proof = if (gles) try glesProofRenderer(65536, 512) else {};
    const modifier = if (gles) proof.modifier else {};
    const renderer = if (gles) proof.renderer else try gpu.Renderer.init(a, .{
        .extent = extent,
        .max_targets = 2,
        .sample_targets = true,
        .max_commands = 65536,
        .max_textures = 510,
        .max_texture_bytes = 16 * 1024 * 1024,
        .mapping_coordinates = 2 * 1024 * 1024,
        .max_allocation_bytes = 128 * 1024 * 1024,
        .composite = true,
        .compute_tiles = true,
        .rounded_geometry = true,
    });
    defer renderer.deinit() catch |failure| std.debug.panic("adaptive proof retirement: {t}", .{failure});
    const window_target = if (gles) try renderer.createTarget(extent, modifier) else renderer.currentTarget();
    defer if (gles) renderer.destroyTarget(window_target) catch |failure| std.debug.panic("retained proof target retirement: {t}", .{failure});
    const Direct = CanvasFor(backend);
    var candidate = Direct.init(a, renderer, 64 * 1024 * 1024);
    defer candidate.deinit();
    const reference_renderer = try testRenderer(a, 64 * 1024 * 1024);
    defer reference_renderer.deinit();
    var reference = Canvas.init(a, reference_renderer, 64 * 1024 * 1024);
    defer reference.deinit();
    const bytes = @as(usize, extent.width) * extent.height * 4;
    const expected = try a.alloc(u8, bytes);
    defer a.free(expected);
    const actual = try a.alloc(u8, bytes);
    defer a.free(actual);
    const opts: render.Target.Options = .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = extent.width * 4, .max_bytes = bytes };
    const surround: render.Rgb = .{ .red = 11, .green = 23, .blue = 37 };
    var row_a: [42]u8 = @splat('a');
    row_a[0] = 'D';
    const row_b: [79]u8 = @splat('b');
    var escaped: [64]u8 = undefined;
    var blocker: ?gpu.TargetId = null;
    var checks: usize = 0;
    for (0..15) |step| {
        if (step == 0 or step == 5 or step == 11) {
            try owner.feed("\x1b[2J\x1b[H");
            for (0..24) |row| {
                try owner.feed(try std.fmt.bufPrint(&escaped, "\x1b[{d};1H", .{row + 1}));
                try owner.feed(if (step == 5) &row_b else &row_a);
            }
        } else if (step <= 3) {
            // Touch most rows before and after admission, changing only
            // one resident glyph per row. Whole rows cannot qualify.
            const after: usize = if (step == 3) 25 else 22;
            for (1..after) |row| try owner.feed(try std.fmt.bufPrint(&escaped, "\x1b[{d};9H{s}", .{ row, if (step == 2) "a" else "D" }));
        } else if (step == 4) {
            // Cursor-only changes may retain the same content target.
            try owner.feed("\x1b[12;12H");
        } else {
            try owner.feed(try std.fmt.bufPrint(&escaped, "\x1b[{d};1H{s}", .{ step + 1, if (step % 2 == 0) "UPDATED" else "changed" }));
        }
        if (step == 6) blocker = if (gles) try renderer.createTarget(.{ .width = 1, .height = 1 }, modifier) else try renderer.createTarget(.{ .width = 1, .height = 1 });
        if (step == 9) {
            try renderer.destroyTarget(blocker.?);
            blocker = null;
        }
        if (step == 11) candidate.invalidateContent();
        try owner.flush();
        // Keep the previous cut pinned for the same comparison as the worker.
        var hint: state.HeldDamage = .{};
        if (step >= 1 and step <= 3) {
            const cells = 24 * 80;
            try std.testing.expectEqual(.budget, owner.damageFromHeld(0).status);
            if (step == 3) try std.testing.expectEqual(.budget, owner.damageFromHeld(cells).status);
            hint = owner.damageFromHeld(candidate.retention.admission.damageBudget(cells));
            try std.testing.expectEqual(.ready, hint.status);
            try std.testing.expectEqual(@as(usize, if (step == 3) 24 else 21), hint.compared_rows);
        }
        if (owner.leased) owner.release();
        const cut = try owner.hold();
        const snap = &cut;
        try std.testing.expect(snap.surface.width <= extent.width and snap.surface.height <= extent.height);
        // The CPU oracle repairs whole rows from the unmodified cut.
        var supplied = cut;
        if (hint.status == .ready) supplied.row_damage = hint.bands;
        try candidate.prepareCut(1, &supplied);
        try candidate.prepareRetainedCut(&supplied, extent, modifier);
        if (step == 0) {
            // One visit short of cold admission still repays a resident target.
            const full = RepairWork.fullReplay(snap);
            const pixels = @as(u64, snap.surface.width) * snap.surface.height;
            const work: RepairWork = .{ .snapshot = snap, .visits = full - (pixels - 1) / 256 };
            try std.testing.expectEqual(.compare, work.assess(false));
            try std.testing.expectEqual(.favorable, work.assess(true));
        }
        try reference.prepareCut(1, snap);
        if (!gles) try std.testing.expectEqual(window_target, renderer.currentTarget());
        // At least two favorable cuts are required for cold admission.
        if (step == 0 or step == 1 or step == 5 or step == 6 or step == 7 or step == 8 or step == 9 or step == 10 or step == 11 or step == 12) {
            try std.testing.expect(candidate.retention.target == null);
        } else {
            try std.testing.expect(candidate.retention.drawable);
            try std.testing.expect(candidate.retention.target != null);
        }
        if (step >= 7 and step <= 10) try std.testing.expect(candidate.retention.admission == .denied);
        if (step == 14) {
            // Replay this same held cut against the CPU oracle after eviction.
            try std.testing.expect(try candidate.evictOptional());
            try std.testing.expect(!try candidate.evictOptional());
            try std.testing.expectEqual(@as(u32, 1), if (gles) renderer.info().targets else renderer.info().target_count);
            try std.testing.expectEqual(.denied, candidate.retention.admission);
        }
        candidate.selection_paint = .{ .rows = snap.rows };
        candidate.selection_paint.add(0, 0, 2);
        reference.selection_paint = candidate.selection_paint;
        const pane: render.Rect = .{ .x = -3, .y = 5, .width = snap.surface.width, .height = snap.surface.height };
        const mode: policy.CursorDisplay = if (step % 3 == 0) .shown else if (step % 3 == 1) .outline else .hidden;
        const cpu_frame = try reference_renderer.begin(try render.Target.init(expected, opts), null);
        // zig-audit: acknowledge catch_unreachable
        // reason: The exact comparison frame is live until end.
        errdefer cpu_frame.abort() catch unreachable;
        try cpu_frame.clear(surround);
        try reference.drawCut(try cpu_frame.canvas(), pane, snap, mode, 1, null);
        try cpu_frame.end();
        const gpu_frame = if (gles) try renderer.begin(window_target, null) else try renderer.begin(null);
        // zig-audit: acknowledge catch_unreachable
        // reason: Exact recording is owned until successful end.
        errdefer gpu_frame.abort() catch unreachable;
        try gpu_frame.clear(surround);
        try candidate.drawCut(try gpu_frame.canvas(), pane, snap, mode, 1, null);
        try gpu_frame.end();
        if (gles) try renderer.capture(window_target, try render.Target.init(actual, opts)) else try renderer.capture(try render.Target.init(actual, opts));
        try std.testing.expectEqualSlices(u8, expected, actual);
        try std.testing.expectEqual(@as(usize, 0), candidate.pixels.len);
        checks += 1;
    }
    owner.release();
    try candidate.releaseRetention();
    try std.testing.expectEqual(@as(u32, 1), if (gles) renderer.info().targets else renderer.info().target_count);
    if (gles) try renderer.resizeTarget(window_target, .{ .width = 1920, .height = 1080 }) else try renderer.resizeWithExecution(.{ .width = 1920, .height = 1080 });
    if (!gles) try std.testing.expectEqual(window_target, renderer.currentTarget());
    if (gles) try renderer.resizeTarget(window_target, extent) else try renderer.resizeWithExecution(extent);
    std.debug.print("ADAPTIVE_PANE checks={d} targets={d} cpu_pane_bytes={d}\n", .{ checks, if (gles) renderer.info().targets else renderer.info().target_count, candidate.pixels.len });

    // A favorable cut can still be too expensive to seed the optional
    // full target. Qualify real command admission with a small limit,
    // then replay a clipped portion of the exact same accepted cut.
    const small_proof = if (gles) try glesProofRenderer(64, 512) else {};
    const small_renderer = if (gles) small_proof.renderer else try gpu.Renderer.init(a, .{
        .extent = extent,
        .max_targets = 2,
        .sample_targets = true,
        .max_commands = 64,
        .max_textures = 510,
        .max_texture_bytes = 16 * 1024 * 1024,
        .mapping_coordinates = 2 * 1024 * 1024,
        .max_allocation_bytes = 128 * 1024 * 1024,
        .composite = true,
        .compute_tiles = true,
        .rounded_geometry = true,
    });
    defer small_renderer.deinit() catch |failure| std.debug.panic("capacity proof retirement: {t}", .{failure});
    const small_output = if (gles) try small_renderer.createTarget(extent, small_proof.modifier) else small_renderer.currentTarget();
    defer if (gles) small_renderer.destroyTarget(small_output) catch |failure| std.debug.panic("capacity proof target retirement: {t}", .{failure});
    var small = Direct.init(a, small_renderer, 64 * 1024 * 1024);
    defer small.deinit();
    for (0..4) |step| {
        if (step == 0) {
            try owner.feed("\x1b[2J\x1b[H");
            for (0..24) |row| {
                try owner.feed(try std.fmt.bufPrint(&escaped, "\x1b[{d};1H", .{row + 1}));
                try owner.feed(&row_a);
            }
        } else {
            try owner.feed(try std.fmt.bufPrint(&escaped, "\x1b[{d};1Hb", .{step + 1}));
        }
        try owner.flush();
        const cut = try owner.hold();
        defer owner.release();
        const snap = &cut;
        try small.prepareCut(2, snap);
        try small.prepareRetainedCut(snap, extent, if (gles) small_proof.modifier else {});
        if (!gles) try std.testing.expectEqual(small_output, small_renderer.currentTarget());
        try std.testing.expectEqual(@as(u32, 1), if (gles) small_renderer.info().targets else small_renderer.info().target_count);
        try std.testing.expect(!small.retention.drawable and small.retention.target == null);
        try std.testing.expectEqual(step >= 2, small.retention.admission == .denied);
        if (step == 1) try std.testing.expectEqual(.favorable, small.retention.admission);
        try reference.prepareCut(2, snap);
        reference.selection_paint = .{};
        const pane: render.Rect = .{ .x = 7, .y = 5, .width = 2 * @as(u32, snap.cell_width), .height = 2 * @as(u32, snap.cell_height) };
        const c = try reference_renderer.begin(try render.Target.init(expected, opts), null);
        // zig-audit: acknowledge catch_unreachable
        // reason: Exact comparison frame.
        errdefer c.abort() catch unreachable;
        try c.clear(surround);
        try reference.drawCut(try c.canvas(), pane, snap, .hidden, 1, null);
        try c.end();
        const g = if (gles) try small_renderer.begin(small_output, null) else try small_renderer.begin(null);
        // zig-audit: acknowledge catch_unreachable
        // reason: Exact comparison recording.
        errdefer g.abort() catch unreachable;
        try g.clear(surround);
        try small.drawCut(try g.canvas(), pane, snap, .hidden, 1, null);
        try g.end();
        if (gles) try small_renderer.capture(small_output, try render.Target.init(actual, opts)) else try small_renderer.capture(try render.Target.init(actual, opts));
        try std.testing.expectEqualSlices(u8, expected, actual);
    }
    std.debug.print("ADAPTIVE_CAPACITY checks=4 denied=true output_restored=true targets={d}\n", .{if (gles) small_renderer.info().targets else small_renderer.info().target_count});
}

test "GPU visible pane retires refused residency and recovers the same worker" {
    if (comptime !@import("app_options").vulkan_proof) return error.SkipZigTest;
    const gpu = drawingModule(.compute);
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const owner = try terminal.Terminal.create(a, threaded.io(), std.testing.environ, .{
        .shell = "/bin/sh",
        .command =
        \\stty -echo; printf '\033[?2026hHELLO\033]0;READY\007\033[?2026l'; read line; printf '\033[?2026h\033[2;1H\033_Ga=T,i=1,C=1,q=2,s=1,v=1;/wAA/w==\033\\\033[2;3H\033_Ga=T,i=2,C=1,q=2,s=1,v=1;AP8A/w==\033\\\033]0;PRESSURE\007\033[?2026l'; read line; printf '\033[?2026h\033_Ga=d,d=A,q=2;\033\\\033[2J\033[HWORLD\033]0;CONTINUED\007\033[?2026l'; sleep 30
        ,
        .rows = 4,
        .columns = 20,
    }, .{
        .text = .{ .private = .{ .regular = .{ .path = .{ .primary = @import("test_fonts").primary_font, .size = .{ .pixels = 15 } } } } },
        .box_drawing = .{ .dpi_x = .{ .numerator = 96, .denominator = 1 }, .dpi_y = .{ .numerator = 96, .denominator = 1 } },
        .shape_cache = .{ .entry_capacity = 32, .scalar_capacity = 128, .glyph_capacity = 128, .max_sequence_scalars = 16 },
        .atlas = .{ .width = 256, .height = 256, .entry_capacity = 128 },
        .shaped_capacity = 128,
        .raster_bytes = 256 * 256,
    }, null, true);
    defer owner.destroy();

    const renderer = try gpu.Renderer.init(a, .{
        .extent = .{ .width = 800, .height = 540 },
        .max_targets = 2,
        .sample_targets = true,
        .max_commands = 65536,
        .max_textures = 2,
        .max_texture_bytes = 16 * 1024 * 1024,
        .mapping_coordinates = 2 * 1024 * 1024,
        .max_allocation_bytes = 128 * 1024 * 1024,
        .composite = true,
        .compute_tiles = true,
        .rounded_geometry = true,
    });
    defer renderer.deinit() catch |failure| std.debug.panic("GPU pressure retirement: {t}", .{failure});
    const Direct = CanvasFor(.compute);
    var pane = Direct.init(a, renderer, 64 * 1024 * 1024);
    defer pane.deinit();
    const Wait = struct {
        fn title(t: *terminal.Terminal, io: std.Io, expected: []const u8) !u64 {
            for (0..5000) |_| {
                const status = t.snapshot();
                if (status.failure) |failure| return failure;
                if (status.presentation_failure) |failure| return failure;
                if (std.mem.eql(u8, status.title[0..status.title_len], expected)) return status.revision;
                try std.Io.sleep(io, .fromMilliseconds(1), .awake);
            }
            return error.Timeout;
        }
    };

    const ready = try Wait.title(owner, threaded.io(), "READY");
    owner.requestFrame();
    for (0..5000) |_| {
        const result = try pane.prepareVisible(owner);
        try std.testing.expect(result != .refused);
        if (result == .ready and pane.frame().?.terminal_revision >= ready) break;
        owner.requestFrame();
        try std.Io.sleep(threaded.io(), .fromMilliseconds(1), .awake);
    }
    const initial = pane.frame() orelse return error.MissingFrame;
    const identity = owner.occurrenceIdentity();
    try std.testing.expect(initial.terminal_revision >= ready);
    try renderer.flushUploads();
    try std.testing.expectEqual(@as(u32, 1), renderer.usage().textures);
    // Returning hidden residency preserves the exact accepted lease.
    try std.testing.expect(try pane.releaseResidency());
    try renderer.flushUploads();
    try std.testing.expectEqual(@as(u32, 0), renderer.usage().textures);
    try std.testing.expectEqual(initial, pane.frame().?);
    try std.testing.expect(!(try pane.releaseResidency()));
    try std.testing.expect((try pane.prepareVisible(owner)) == .ready);
    try std.testing.expectEqual(initial, pane.frame().?);
    try renderer.flushUploads();
    try std.testing.expectEqual(@as(u32, 1), renderer.usage().textures);

    try owner.submit(.{ .input = .{ .bytes = "GO\n" } });
    const pressure = try Wait.title(owner, threaded.io(), "PRESSURE");
    try std.testing.expect(pressure > ready);
    owner.requestFrame();
    var refused = false;
    for (0..5000) |_| {
        const outcome = try pane.prepareVisible(owner);
        if (outcome == .refused) {
            try std.testing.expectEqual(error.TextureLimit, outcome.refused);
            refused = true;
            break;
        }
        if (outcome == .ready and pane.frame().?.terminal_revision >= pressure) return error.ExpectedTextureLimit;
        owner.requestFrame();
        try std.Io.sleep(threaded.io(), .fromMilliseconds(1), .awake);
    }
    try std.testing.expect(refused);
    try std.testing.expect(pane.frame() == null and pane.lease == null);
    try std.testing.expectEqual(@as(u32, 0), renderer.usage().textures);
    try std.testing.expectEqual(@as(u32, 1), renderer.info().target_count);
    // Projection credit is not a request to republish a refused cut.
    owner.requestFrame();
    for (0..32) |_| {
        try std.testing.expect((try pane.prepareVisible(owner)) == .waiting);
        try std.Io.sleep(threaded.io(), .fromMilliseconds(1), .awake);
    }
    try std.testing.expect(owner.snapshot().failure == null);
    try owner.submit(.{ .input = .{ .bytes = "GO\n" } });
    const continued = try Wait.title(owner, threaded.io(), "CONTINUED");
    try std.testing.expect(continued > pressure);
    owner.requestFrame();
    for (0..5000) |_| {
        const result = try pane.prepareVisible(owner);
        try std.testing.expect(result != .refused);
        if (result == .ready and pane.frame().?.terminal_revision >= continued) break;
        owner.requestFrame();
        try std.Io.sleep(threaded.io(), .fromMilliseconds(1), .awake);
    }
    const info = pane.frame() orelse return error.MissingFrame;
    try std.testing.expect(info.terminal_revision >= continued);
    try std.testing.expectEqual(identity, owner.occurrenceIdentity());
    try renderer.flushUploads();
    try std.testing.expectEqual(@as(u32, 1), renderer.usage().textures);
    try std.testing.expectEqual(@as(usize, 0), pane.pixels.len);

    const cr = try testRenderer(a, 8 * 1024 * 1024);
    defer cr.deinit();
    var reference = Canvas.init(a, cr, 64 * 1024 * 1024);
    defer reference.deinit();
    const held = &pane.lease.?;
    try reference.prepareCut(held.presentation_generation, &held.snapshot);
    const extent = renderer.extent();
    const bytes = @as(usize, extent.width) * extent.height * 4;
    const expected = try a.alloc(u8, bytes);
    defer a.free(expected);
    const actual = try a.alloc(u8, bytes);
    defer a.free(actual);
    const opts: render.Target.Options = .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = extent.width * 4, .max_bytes = bytes };
    const c = try cr.begin(try render.Target.init(expected, opts), null);
    try c.clear(.{ .red = 11, .green = 23, .blue = 37 });
    const rect: render.Rect = .{ .x = 0, .y = 0, .width = info.surface.width, .height = info.surface.height };
    try reference.drawCut(try c.canvas(), rect, &held.snapshot, .hidden, 1, null);
    try c.end();
    const g = try renderer.begin(null);
    try g.clear(.{ .red = 11, .green = 23, .blue = 37 });
    try pane.draw(try g.canvas(), rect, .hidden, 1, null);
    try g.end();
    try renderer.capture(try render.Target.init(actual, opts));
    try std.testing.expectEqualSlices(u8, expected, actual);
    try std.testing.expect(owner.snapshot().failure == null);
    std.debug.print("GPU_PRESSURE_PASS same_worker=true hidden_lease=true refused=TextureLimit waiting=32 recovered_pixels=true textures={d}\n", .{renderer.usage().textures});
}

fn sampleInk(bytes: []const u8, size: commands.Size, x: usize, y: usize) [4]u8 {
    std.debug.assert(x < size.width and y < size.height);
    const i = (y * size.width + x) * 4;
    const word = std.mem.readInt(u32, bytes[i..][0..4], @import("builtin").target.cpu.arch.endian());
    return .{ @truncate(word >> 16), @truncate(word >> 8), @truncate(word), 255 };
}
test "WezTerm RGBA pixels compose once through retained narrow and missed-cut repairs" {
    const allocator = std.testing.allocator;
    const font = try @import("wattle_text").FontSet.init(allocator, .{
        .primary = @import("test_fonts").primary_font,
        .size = .{ .pixels = 20 },
    });
    defer font.deinit();
    const owner = try output.Terminal.init(allocator, font);
    // zig-audit: acknowledge catch_unreachable
    // reason: Every scoped immutable snapshot releases before the owner.
    defer owner.deinit() catch unreachable;
    try owner.resize(3, 8);
    const renderer = try testRenderer(allocator, 16 * 1024 * 1024);
    defer renderer.deinit();
    var backend = Canvas.init(allocator, renderer, 16 * 1024 * 1024);
    defer backend.deinit();
    var fresh = Canvas.init(allocator, renderer, 16 * 1024 * 1024);
    defer fresh.deinit();
    const cuts = [_][]const u8{
        "\x1b[?25l\x1b]11;#0000ff\x07\x1b[38:6:255:0:0:128;48:6:0:255:0:64m█\x1b[38:6:255:0:0:0m█\x1b[0m",
        "\x1b]11;rgba:00/00/ff/80\x07",
        "\x1b[1;1H\x1b[0m ",
        "\x1b[2;1H\x1b[38:6:0:255:0:128m█",
        "\x1b[1;2H\x1b[0m ",
        "\x1b]11;rgba:00/00/00/00\x07",
        "\x1b[2;1H\x1b[0m ",
    };
    for (cuts, 0..) |bytes, index| {
        if (index == 4) {
            // Miss an accepted frame: the latest narrow band is insufficient.
            try owner.feed("\x1b[3;1H\x1b[38:6:255:255:255:128m█");
            try owner.flush();
        }
        try owner.feed(bytes);
        try owner.flush();
        const held = try owner.hold();
        // zig-audit: acknowledge catch_unreachable
        // reason: Each iteration owns exactly this lease.
        defer owner.release(held) catch unreachable;
        const snap = &held.snapshot;
        try std.testing.expect(snap.surface.width <= 256 and snap.surface.height <= 128);
        if (index == 2) try std.testing.expect(snap.row_damage[0] != null);
        if (index == 4) try std.testing.expect(snap.content_revision > backend.damage.content_revision.? + 1);
        try backend.prepareCut(1, snap);
        fresh.invalidateContent();
        try fresh.prepareCut(1, snap);
        try std.testing.expectEqualSlices(u8, fresh.pixels, backend.pixels);
        if (index == 0) {
            // Independent source-over oracle for fully covered block ink:
            // green@64 over blue, followed by red@128 (or red@0).
            const expected = [_][4]u8{ .{ 128, 32, 95, 255 }, .{ 0, 64, 191, 255 }, .{ 0, 0, 255, 255 } };
            for (expected, 0..) |pixel, col| {
                const x: usize = @intCast(col * snap.cell_width + snap.cell_width / 2);
                const actual = sampleInk(backend.pixels, snap.surface, x, snap.cell_height / 2);
                for (pixel, actual) |want, got| try std.testing.expect(@abs(@as(i16, want) - got) <= 2);
            }
        }
    }
}

test "intrinsic colour glyph pixels ignore RGBA foreground alpha without suppressing text opacity" {
    const allocator = std.testing.allocator;
    const fonts = @import("test_fonts");
    const font = try @import("wattle_text").FontSet.init(allocator, .{
        .primary = fonts.primary_font,
        .fallbacks = &.{fonts.colour_font},
        .size = .{ .pixels = 20 },
    });
    defer font.deinit();
    const owner = try output.Terminal.initConfig(allocator, font, .{ .atlas = .{ .width = 256, .height = 256, .color_height = 256, .entry_capacity = 128 } });
    // zig-audit: acknowledge catch_unreachable
    // reason: This test retires its sole output lease before destruction.
    defer owner.deinit() catch unreachable;
    try owner.resize(4, 8);
    try owner.feed("\x1b[?25l\x1b]11;#0000ff\x07\x1b[38:6:255:0:0:255m😀█\r\n\x1b[38:6:255:0:0:128m😀█\r\n\x1b[38:6:255:0:0:0m😀█\r\n\x1b[2;38:6:255:0:0:128m😀█");
    try owner.flush();
    const lease = try owner.hold();
    // zig-audit: acknowledge catch_unreachable
    // reason: This test holds only this lease.
    defer owner.release(lease) catch unreachable;
    const snap = &lease.snapshot;
    const renderer = try testRenderer(allocator, 16 * 1024 * 1024);
    defer renderer.deinit();
    var backend = Canvas.init(allocator, renderer, 16 * 1024 * 1024);
    defer backend.deinit();
    try backend.prepareCut(1, snap);

    var intrinsic_pixels: usize = 0;
    for (0..snap.cell_height) |y| for (0..@as(usize, snap.cell_width) * 2) |x| {
        const original = sampleInk(backend.pixels, snap.surface, @intCast(x), @intCast(y));
        if (!std.meta.eql(original, [4]u8{ 0, 0, 255, 255 })) intrinsic_pixels += 1;
        for (1..4) |row| {
            const actual = sampleInk(backend.pixels, snap.surface, @intCast(x), @intCast(row * snap.cell_height + y));
            try std.testing.expectEqualDeep(original, actual);
        }
    };
    try std.testing.expect(intrinsic_pixels != 0);
    for ([_]u8{ 255, 128, 0, 70 }, 0..) |red, row| {
        const x = @as(usize, snap.cell_width) * 2 + snap.cell_width / 2;
        const y: usize = @intCast(row * snap.cell_height + snap.cell_height / 2);
        const actual = sampleInk(backend.pixels, snap.surface, x, y);
        const expected = [4]u8{ red, 0, 255 - red, 255 };
        for (expected, actual) |want, got| try std.testing.expect(@abs(@as(i16, want) - got) <= 2);
    }
}

test "Mintty shadow pixels compose muted underlay before original ink" {
    const allocator = std.testing.allocator;
    const font = try @import("wattle_text").FontSet.init(allocator, .{
        .primary = @import("test_fonts").primary_font,
        .size = .{ .pixels = 20 },
    });
    defer font.deinit();
    const owner = try output.Terminal.init(allocator, font);
    // zig-audit: acknowledge catch_unreachable
    // reason: The sole lease is released before the owner is destroyed.
    defer owner.deinit() catch unreachable;
    try owner.resize(2, 6);
    try owner.feed("\x1b[?25l\x1b]11;#143c64\x07\x1b[38:6:200:40:20:128m█\x1b[1:2m█\x1b[22m█");
    try owner.flush();
    const lease = try owner.hold();
    // zig-audit: acknowledge catch_unreachable
    // reason: This proof owns exactly this immutable lease.
    defer owner.release(lease) catch unreachable;
    const snap = &lease.snapshot;
    const renderer = try testRenderer(allocator, 16 * 1024 * 1024);
    defer renderer.deinit();
    var backend = Canvas.init(allocator, renderer, 16 * 1024 * 1024);
    defer backend.deinit();
    try backend.prepareCut(1, snap);

    // Original ink is red/brown at alpha128 over the default background.
    // The shadowed cell adds the muted copy at alpha128 first.
    const expected = [_][4]u8{ .{ 110, 50, 60, 255 }, .{ 133, 48, 50, 255 }, .{ 110, 50, 60, 255 } };
    for (expected, 0..) |pixel, col| {
        const x: usize = @intCast(col * snap.cell_width + snap.cell_width / 2);
        const actual = sampleInk(backend.pixels, snap.surface, x, snap.cell_height / 2);
        for (pixel, actual) |want, got| try std.testing.expect(@abs(@as(i16, want) - got) <= 2);
    }
    // The displaced shadow cannot escape left/right cell boundaries.
    const edge = sampleInk(backend.pixels, snap.surface, snap.cell_width, snap.cell_height / 2);
    for (expected[0], edge) |want, got| try std.testing.expect(@abs(@as(i16, want) - got) <= 2);
}

test "ECMA enclosures and Mintty script ink have distinct bounded pixels" {
    const allocator = std.testing.allocator;
    const font = try @import("wattle_text").FontSet.init(allocator, .{
        .primary = @import("test_fonts").primary_font,
        .size = .{ .pixels = 20 },
    });
    defer font.deinit();
    const owner = try output.Terminal.init(allocator, font);
    // zig-audit: acknowledge catch_unreachable
    // reason: The sole held output lease releases before the owner.
    defer owner.deinit() catch unreachable;
    try owner.resize(2, 6);
    try owner.feed("\x1b[?25l\x1b]11;#000000\x07\x1b[38:6:255:0:0:128;51m \x1b[52m \x1b[54m \r\n\x1b[38;2;255;255;255;75m█\x1b[73m█\x1b[74m█\x1b[75;74m█");
    try owner.flush();
    const lease = try owner.hold();
    // zig-audit: acknowledge catch_unreachable
    // reason: This proof owns exactly the one immutable lease.
    defer owner.release(lease) catch unreachable;
    const snap = &lease.snapshot;
    const renderer = try testRenderer(allocator, 16 * 1024 * 1024);
    defer renderer.deinit();
    var backend = Canvas.init(allocator, renderer, 16 * 1024 * 1024);
    defer backend.deinit();
    try backend.prepareCut(1, snap);

    const w: usize = snap.cell_width;
    const h: usize = snap.cell_height;
    const metrics = font.metrics();
    const thickness: usize = @max(1, metrics.underline_height);
    const ring = snap.decorations[0][4].alpha_mask.resource.source.?;
    try std.testing.expectEqual(w, ring.width);
    try std.testing.expectEqual(h, ring.height);
    for (0..h) |y| for (0..w) |x| {
        const border = x < thickness or x >= w - thickness or y < thickness or y >= h - thickness;
        const coverage = snap.atlas_pixels[(@as(usize, ring.y) + y) * snap.atlas_width + ring.x + x];
        const red = [_]u8{ if (border) 128 else 0, @intCast((@as(u16, coverage) * 128 + 127) / 255), 0 };
        for (red, 0..) |want, col| {
            const actual = sampleInk(backend.pixels, snap.surface, @intCast(col * w + x), @intCast(y));
            try std.testing.expect(@abs(@as(i16, want) - actual[0]) <= 2);
            try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255 }, actual[1..]);
        }
    };

    const sw = (w * 3 + 4) / 5;
    const sh = (h * 3 + 4) / 5;
    const dx = @min(w - sw, w * 3 / 10);
    const small_baseline = @as(usize, metrics.baseline) * 3 / 5;
    const offsets = [_]usize{ 0, @min(h / 8, h - sh), @min(metrics.baseline - small_baseline, h - sh), @min(h * 13 / 32, h - sh) };
    for (offsets, 0..) |dy, col| for (0..h) |y| for (0..w) |x| {
        const ink = col == 0 or (x >= dx and x < dx + sw and y >= dy and y < dy + sh);
        const value: u8 = if (ink) 255 else 0;
        const actual = sampleInk(backend.pixels, snap.surface, @intCast(col * w + x), @intCast(h + y));
        try std.testing.expectEqualDeep([4]u8{ value, value, value, 255 }, actual);
    };
}

test "background packing preserves holes, alpha and disjoint complete cells" {
    var snap = fixtureSnapshot();
    const color: commands.Color = .{ .r = 12, .g = 34, .b = 56, .a = 78 };
    var row = [_]commands.Command{ fixtureSolid(10, 0, 20, 10, color), fixtureSolid(30, 0, 10, 10, color) };
    snap.backgrounds[0] = &row;
    var pixels: [8]Texel = undefined;
    try std.testing.expect(packBackground(&snap, &pixels));
    const clear: Texel = @splat(0);
    const filled: Texel = .{ 12, 34, 56, 78 };
    try std.testing.expectEqual([8]Texel{ clear, filled, filled, filled, clear, clear, clear, clear }, pixels);
    for ([_]commands.Rect{
        .{ .x = -10, .y = 0, .width = 10, .height = 10 },
        .{ .x = 20, .y = 0, .width = 10, .height = 10 },
        .{ .x = 31, .y = 0, .width = 9, .height = 10 },
        .{ .x = 30, .y = 1, .width = 10, .height = 10 },
        .{ .x = 30, .y = 0, .width = 9, .height = 10 },
        .{ .x = 30, .y = 0, .width = 20, .height = 10 },
        .{ .x = 30, .y = 0, .width = 10, .height = 9 },
        .{ .x = 30, .y = 0, .width = 0, .height = 10 },
    }) |rect| {
        row[1].solid.rect = rect;
        try std.testing.expect(!packBackground(&snap, &pixels));
    }
    row[1] = fixtureImage(30, 0, 10, 10, snap.resource);
    try std.testing.expect(!packBackground(&snap, &pixels));
}

test "grid admission uses separate creation and reuse densities" {
    var snap = fixtureSnapshot();
    snap.cols = 384;
    snap.rows = 83;
    const commands_in_row: [96]commands.Command = @splat(fixtureSolid(0, 0, 10, 10, .{ .r = 0, .g = 0, .b = 0, .a = 255 }));
    for (snap.backgrounds[0..snap.rows]) |*row| row.* = &commands_in_row;
    try std.testing.expect(denseBackground(&snap, false));
    snap.backgrounds[0] = commands_in_row[0..95];
    try std.testing.expect(!denseBackground(&snap, false));
    try std.testing.expect(denseBackground(&snap, true));
    for (snap.backgrounds[0..snap.rows]) |*row| row.* = commands_in_row[0..48];
    try std.testing.expect(denseBackground(&snap, true));
    snap.backgrounds[0] = commands_in_row[0..47];
    try std.testing.expect(!denseBackground(&snap, true));
}

test "dense background grid survives aborted refresh, clipped layers and canonical texture pressure" {
    const gles = @import("app_options").gles_proof;
    if (comptime !@import("app_options").vulkan_proof and !gles) return error.SkipZigTest;
    const backend: Backend = if (gles) .gles else .compute;
    const gpu = drawingModule(backend);
    const a = std.testing.allocator;
    const extent: render.Extent = .{ .width = 198, .height = 200 };
    const proof = if (gles) try glesProofRenderer(8192, 3) else {};
    const renderer = if (gles) proof.renderer else try gpu.Renderer.init(a, .{
        .extent = extent,
        .max_commands = 8192,
        .max_textures = 3,
        .max_texture_bytes = background_upload_bytes,
        .overlap_upload_bytes = background_upload_bytes,
        .mapping_coordinates = 4096,
        .max_allocation_bytes = 32 * 1024 * 1024,
        .composite = true,
        .compute_tiles = true,
        .rounded_geometry = true,
    });
    defer renderer.deinit() catch |failure| std.debug.panic("grid retirement: {t}", .{failure});
    const target = if (gles) try renderer.createTarget(extent, proof.modifier) else {};
    defer if (gles) renderer.destroyTarget(target) catch |failure| std.debug.panic("grid proof target retirement: {t}", .{failure});
    const cpu_renderer = try testRenderer(a, 1024 * 1024);
    defer cpu_renderer.deinit();
    var reference = Canvas.init(a, cpu_renderer, 1024 * 1024);
    defer reference.deinit();
    var candidate = CanvasFor(backend).init(a, renderer, 1024 * 1024);
    defer candidate.deinit();
    const bytes = extent.width * extent.height * 4;
    const expected = try a.alloc(u8, bytes);
    defer a.free(expected);
    const actual = try a.alloc(u8, bytes);
    defer a.free(actual);
    const opts: render.Target.Options = .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = extent.width * 4, .max_bytes = bytes };
    const surround: render.Rgb = .{ .red = 17, .green = 33, .blue = 45 };
    var snap = fixtureSnapshot();
    snap.cols = 96;
    snap.rows = 64;
    snap.cell_width = 2;
    snap.cell_height = 3;
    snap.surface = .{ .width = 192, .height = 192 };
    snap.background = fixtureSolid(0, 0, 192, 192, .{ .r = 21, .g = 28, .b = 40, .a = 255 });
    const ref: commands.ResourceRef = .{ .resource = @fromBackingInt(3), .generation = @fromBackingInt(1) };
    snap.graphics = .{ .images = &.{.{ .resource = ref, .size = .{ .width = 1, .height = 1 }, .pixels = &.{ 41, 96, 175, 255 } }}, .deep = &.{fixtureImage(0, 0, 192, 192, ref)}, .negative = &.{fixtureImage(6, 6, 21, 16, ref)}, .positive = &.{fixtureImage(66, 18, 51, 44, ref)} };
    var row: [80]commands.Command = undefined;
    for (&row, 0..) |*c, i| c.* = fixtureSolid(@intCast(i * 2 + 2), 0, 2, 3, .{ .r = @intCast(i + 60), .g = 85, .b = 88, .a = if (i % 2 == 0) 127 else 255 });
    for (snap.backgrounds[0..snap.rows]) |*r| r.* = &row;
    const pane: render.Rect = .{ .x = -3, .y = 5, .width = 192, .height = 192 };
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var starved = CanvasFor(backend).init(failing.allocator(), renderer, 1024 * 1024);
    defer starved.deinit();
    try starved.prepareGrid(&snap);
    try std.testing.expect(failing.has_induced_failure and starved.grid == null);
    for (0..8) |step| {
        snap.content_revision += 1;
        snap.visual_context += 1;
        row[31].solid.color.g = @intCast(10 + step * 30);
        if (step == 3) {
            // The third slot is required by a new atlas. Ordinary replay
            // must still work when the optional texture is refused.
            snap.color_resource = .{ .resource = @fromBackingInt(2), .generation = @fromBackingInt(1) };
            snap.color_atlas_width = 1;
            snap.color_atlas_height = 1;
            snap.color_atlas_pixels = &.{ 255, 255, 255, 255 };
        }
        if (step == 4) snap.color_resource = null;
        if (step == 5) {
            // Same physical extent and texel count, different row stride.
            snap.cols = 64;
            snap.rows = 96;
            snap.cell_width = 3;
            snap.cell_height = 2;
            for (row[0..64], 0..) |*cell, i| cell.* = fixtureSolid(@intCast(i * 3), 0, 3, 2, .{ .r = 10, .g = @intCast(i), .b = 90, .a = 255 });
            for (snap.backgrounds[0..snap.rows]) |*r| r.* = row[0..64];
        }
        if (step == 7) {
            try candidate.releaseRetention();
            try std.testing.expect(candidate.grid == null);
            for (snap.backgrounds[0..snap.rows]) |*r| r.* = row[0..1];
        }
        try reference.prepareCut(1, &snap);
        try candidate.prepareCut(1, &snap);
        try candidate.prepareGrid(&snap);
        try std.testing.expectEqual(step != 3 and step != 7, candidate.grid != null);
        try std.testing.expectEqual(!gles and (step == 1 or step == 2 or step == 6), candidate.stagesBackground());
        if (step == 6) {
            const before = renderer.usage().textures;
            try std.testing.expect(try candidate.evictOptional());
            try std.testing.expect(!try candidate.evictOptional());
            if (!gles) try renderer.flushUploads();
            try std.testing.expectEqual(before - 1, renderer.usage().textures);
        }
        const drawing = if (gles) try renderer.begin(target, null) else if (candidate.stagesBackground()) try renderer.beginOverlap(null) else try renderer.begin(null);
        {
            // zig-audit: acknowledge catch_unreachable
            // reason: Exact GPU lease until abort or completion.
            errdefer drawing.abort() catch unreachable;
            try drawing.clear(surround);
            try candidate.drawCut(try drawing.canvas(), pane, &snap, .hidden, 1, null);
            if (step == 1) {
                try drawing.abort();
                continue;
            }
            try drawing.end();
        }
        const cpu_frame = try cpu_renderer.begin(try render.Target.init(expected, opts), null);
        {
            // zig-audit: acknowledge catch_unreachable
            // reason: This proof owns the CPU frame until successful end.
            errdefer cpu_frame.abort() catch unreachable;
            try cpu_frame.clear(surround);
            try reference.drawCut(try cpu_frame.canvas(), pane, &snap, .hidden, 1, null);
            try cpu_frame.end();
        }
        if (gles) try renderer.capture(target, try render.Target.init(actual, opts)) else try renderer.capture(try render.Target.init(actual, opts));
        try std.testing.expectEqualSlices(u8, expected, actual);
    }
    try std.testing.expect(try candidate.releaseResidency());
    if (!gles) try renderer.flushUploads();
    try std.testing.expectEqual(@as(u32, 0), renderer.usage().textures);
}
