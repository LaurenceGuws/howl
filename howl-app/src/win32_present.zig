//! Native flip-chain lifetime over the shared Wattle D3D12 renderer.
//! A blocked submission retains its exact occurrence until present or discard.
const std = @import("std");
const window = @import("wattle_window");
const gpu = @import("wattle_render_d3d12");
const render = @import("wattle_render");
const shared = @import("main.zig");
const App = shared.App;
const ms = std.time.ns_per_ms;
const retry_ns = 2 * ms;
const retirement_ms = 5000;

/// Admit one physical adapter and the shared process-wide rendering budgets.
pub fn openRenderer(allocator: std.mem.Allocator) !*gpu.Renderer {
    return gpu.Renderer.init(allocator, .{ .adapter_index = 0, .limits = .{
        .max_targets = shared.window_limit * 2,
        .max_side = 8192,
        .max_target_bytes = 128 * 1024 * 1024,
        .max_total_target_bytes = 256 * 1024 * 1024,
        .max_readback_bytes = 0,
        .max_commands = 65535,
        .max_coordinates = 2 * 1024 * 1024,
        .max_tile_references = 4 * 1024 * 1024,
        .max_frame_bytes = 32 * 1024 * 1024,
        .textures = .{ .max_textures = 64 * 260 + 256, .max_texture_bytes = @import("howl_vt").Terminal.maximum_image_bytes, .max_total_texture_bytes = 64 * 1024 * 1024 },
    } });
}

/// One exact external HWND lease and independent lazily admitted flip chain.
pub const Presentation = struct {
    lease: window.PresentationLease,
    chain: ?*gpu.Swapchain = null,
    pending: bool = false,
    retry_at: ?u64 = null,
    blocked_since: ?u64 = null,

    /// Borrow the native window until every outstanding GPU reference retires.
    pub fn init(surface: *window.Surface) !Presentation {
        return .{ .lease = try surface.borrowPresentation() };
    }

    /// Retire the exact chain before returning the HWND lease.
    pub fn deinit(self: *Presentation, surface: *window.Surface) void {
        self.retireChain(retirement_ms) catch |failure| std.debug.panic("DXGI chain retirement: {t}", .{failure});
        surface.releasePresentation(self.lease) catch |failure| std.debug.panic("HWND lease retirement: {t}", .{failure});
    }

    fn retireChain(self: *Presentation, timeout_ms: u32) !void {
        const chain = self.chain orelse return;
        if (self.pending) {
            chain.discardReady(timeout_ms) catch |failure| switch (failure) {
                error.DeviceLost => {},
                else => return failure,
            };
            self.pending = false;
        }
        try chain.destroy(timeout_ms);
        self.chain = null;
        self.retry_at = null;
        self.blocked_since = null;
    }

    fn postpone(self: *Presentation, now: u64) !void {
        const since = self.blocked_since orelse now;
        if (now -| since >= retirement_ms * ms) return error.PresentationDeadline;
        self.blocked_since = since;
        self.retry_at = now +| retry_ns;
    }

    /// Hidden windows return both output targets once their exact GPU use retires.
    pub fn suspendOutput(self: *Presentation, now: u64) !void {
        if (self.retry_at) |due| if (now < due) return;
        self.retireChain(0) catch |failure| switch (failure) {
            error.FenceTimeout => try self.postpone(now),
            else => return failure,
        };
    }

    fn record(chain: *gpu.Swapchain, app: *App) !void {
        const frame = try chain.begin(null, 0);
        // zig-audit: acknowledge catch_unreachable
        // reason: Before successful submission this scope owns the exact recording.
        errdefer frame.abort() catch unreachable;
        try app.paintScene(frame, try app.uiPalette());
        // zig-audit: acknowledge discard
        // reason: The chain owns the exact fence and presentation occurrence after submission.
        _ = try frame.submit();
    }

    /// Submit the current complete scene or retry its pending presentation.
    /// A newer input/geometry occurrence discards a pending obsolete image.
    pub fn draw(self: *Presentation, app: *App, size: window.Extent, density: f32) !bool {
        if (self.retry_at) |due| if (app.now < due) return false;
        const extent: render.Extent = .{ .width = size.width, .height = size.height };
        if (self.chain == null) self.chain = try app.renderer.createSwapchain(try self.lease.hwnd(app.window), extent);
        const chain = self.chain.?;
        if (self.pending and (app.win32_state.dirty or !std.meta.eql(chain.extent(), @as(?render.Extent, extent)))) {
            chain.discardReady(0) catch |failure| switch (failure) {
                error.FenceTimeout => {
                    try self.postpone(app.now);
                    return false;
                },
                else => return failure,
            };
            self.pending = false;
        }
        if (!self.pending) {
            chain.resize(extent, 0) catch |failure| switch (failure) {
                error.FenceTimeout => {
                    try self.postpone(app.now);
                    return false;
                },
                else => return failure,
            };
            try app.prepare(@as(f32, @floatFromInt(size.width)) / density, @as(f32, @floatFromInt(size.height)) / density, density);
            app.hover_divider = (try shared.Gestures.hover(app)).preview;
            record(chain, app) catch |failure| switch (failure) {
                error.FenceTimeout => {
                    try self.postpone(app.now);
                    return false;
                },
                error.CommandBudget, error.MappingBudget, error.TileBudget, error.UploadBudget => {
                    try app.refuseVisibleCuts(@errorCast(failure));
                    try record(chain, app);
                },
                else => return failure,
            };
            self.pending = true;
            app.win32_state.dirty = false;
        }
        switch (try chain.present(1)) {
            .presented => {
                self.pending = false;
                self.retry_at = null;
                self.blocked_since = null;
                self.lease.presented(app.window, size) catch |failure| switch (failure) {
                    error.StalePresentation, error.NotDrawable => {
                        app.invalidate();
                        return false;
                    },
                    else => return failure,
                };
                return true;
            },
            .busy => {
                try self.postpone(app.now);
                return false;
            },
            .status => |status| {
                self.pending = false;
                std.log.err("DXGI present status {x}", .{@as(u32, @bitCast(status))});
                return error.PresentationFailed;
            },
        }
    }
};
