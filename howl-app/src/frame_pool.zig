//! Owns the window’s bounded pool of GPU images and Wattle buffer imports.
//! A slot is reusable only after the compositor releases its exact write.
const std = @import("std");
const linux = std.os.linux;
const api = @import("wattle_window");
const W = api.Window;
const backend = @import("app_options").renderer;
const gles = backend == .gles;
const gpu = @import("canvas.zig").drawingModule(backend);
const ImageId = if (gles) gpu.TargetId else gpu.ExportId;
const render = @import("wattle_render");
const Self = @This();
/// Direct storage writes and transfer copies have different modifier requirements.
pub const direct = gles or backend == .compute_direct;

const Slot = struct {
    size: render.Extent,
    image: ImageId,
    buffer: W.DmaBufId,
};

/// Up to four imports encompass both the displayed size and a resize generation.
pub const capacity = 4;
slots: [capacity]?Slot = @splat(null),

// VGEM exposes a DRM render node for buffer sharing, not a GPU.
// Unknown devices (including inaccessible sysfs) must still count.
fn isVgem(io: std.Io, name: []const u8) !bool {
    var path: [linux.NAME_MAX + 32]u8 = undefined;
    const device = try std.fmt.bufPrint(&path, "/sys/class/drm/{s}/device", .{name});
    var resolved: [linux.PATH_MAX]u8 = undefined;
    const len = std.Io.Dir.cwd().realPathFile(io, device, &resolved) catch |err| switch (err) {
        error.FileNotFound, error.AccessDenied, error.PermissionDenied => return false,
        else => return err,
    };
    return vgemDevice(resolved[0..len]);
}

fn vgemDevice(path: []const u8) bool {
    return std.mem.eql(u8, path, "/sys/devices/faux/vgem") or
        std.mem.eql(u8, path, "/sys/devices/platform/vgem");
}

test "only VGEM is excluded from automatic render selection" {
    try std.testing.expect(vgemDevice("/sys/devices/faux/vgem"));
    try std.testing.expect(vgemDevice("/sys/devices/platform/vgem"));
    try std.testing.expect(!vgemDevice("/sys/devices/platform/gpu"));
    try std.testing.expect(!vgemDevice("/sys/devices/pci0000:00/0000:01:00.0"));
    try std.testing.expect(!vgemDevice("/sys/devices/faux/vgem-other"));
}

/// Select the sole local DRM renderer, or use an explicit node on a
/// multi-GPU host. Wattle still validates device identity against compositor feedback.
pub fn renderNode(io: std.Io, arena: std.mem.Allocator, override: ?[]const u8) ![:0]const u8 {
    if (override) |path| {
        if (!std.fs.path.isAbsolute(path)) return error.InvalidRenderNode;
        return arena.dupeSentinel(u8, path, 0);
    }
    const root = "/dev/dri";
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var entries = dir.iterate();
    var selected: ?[:0]const u8 = null;
    while (try entries.next(io)) |entry| {
        const prefix = "renderD";
        if (entry.kind != .character_device or !std.mem.startsWith(u8, entry.name, prefix)) continue;
        const suffix = entry.name[prefix.len..];
        if (suffix.len == 0 or std.mem.indexOfNone(u8, suffix, "0123456789") != null) continue;
        if (try isVgem(io, entry.name)) continue;
        if (selected != null) return error.ExplicitRenderNodeRequired;
        selected = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ root, entry.name }, 0);
    }
    return selected orelse error.RenderNodeUnavailable;
}

fn close(fd: i32) void {
    // zig-audit: acknowledge discard
    // reason: An owned Linux fd is retired by close even on interruption.
    if (fd >= 0) _ = linux.close(fd);
}

fn source(image: ImageId) W.DmaBufSource {
    return .{ .owner_identity = image.owner_identity, .slot = image.slot, .generation = image.generation };
}

fn release(value: ?W.DmaBufRelease) ?gpu.ExportRelease {
    const r = value orelse return null;
    const id = r.write.source;
    return .{ .fd = r.fd, .write = .{ .image = .{ .owner_identity = id.owner_identity, .slot = id.slot, .generation = id.generation }, .serial = r.write.serial } };
}

/// The selected GPU device must match both compositor feedback sets.
pub fn offer(surface: *W.Surface, renderer: *gpu.Renderer) !W.DmaBufOffer {
    const id = try renderer.dmabufDevice();
    return surface.dmabufOffer(.{ .render = id.render, .primary = id.primary });
}

fn import(self: *Self, index: usize, surface: *W.Surface, renderer: *gpu.Renderer, size: render.Extent, offered: W.DmaBufOffer) !void {
    var mods: [256]u64 = undefined;
    const candidates = try surface.dmabufModifiers(offered, &mods);
    const supports = if (gles) gpu.Renderer.supportsTargetModifier else if (direct) gpu.Renderer.supportsRenderExport else gpu.Renderer.supportsExport;
    const chosen = for (candidates) |modifier| {
        if (try supports(renderer, size, modifier)) break modifier;
    } else return error.ModifierUnavailable;
    const image = if (gles)
        try renderer.createTarget(size, chosen)
    else if (direct)
        try renderer.createRenderExport(size, chosen)
    else
        try renderer.createExport(size, .{ .modifier = chosen });
    errdefer {
        const retirement = if (gles) renderer.destroyTarget(image) else renderer.destroyExport(image, null);
        retirement catch |err| std.debug.panic("unused export retirement: {t}", .{err});
    }
    const memory = try renderer.exportMemory(image);
    defer close(memory.fd);
    const buffer = try surface.importDmaBuf(offered, .{
        .source = source(image),
        .extent = .{ .width = size.width, .height = size.height },
        .modifier = memory.info.modifier,
        .stride = memory.info.stride,
        .offset = memory.info.offset,
        .fd_bytes = memory.info.fd_bytes,
        .fd = memory.fd,
    });
    self.slots[index] = .{ .size = size, .image = image, .buffer = buffer };
}

// The synchronous lane must reclaim its target before any recording.
fn reclaim(slot: Slot, surface: *W.Surface, renderer: *gpu.Renderer, deadline: u64) !void {
    if (!(try renderer.targetInfo(slot.image)).published) return;
    const receipt = (try surface.dmabufRelease(slot.buffer, deadline)) orelse return error.ExportReleaseRequired;
    defer close(receipt.fd);
    try renderer.release(release(receipt).?);
}

fn retire(self: *Self, index: usize, surface: *W.Surface, renderer: *gpu.Renderer, deadline: u64) !void {
    const slot = self.slots[index].?;
    if (gles) {
        try reclaim(slot, surface, renderer, deadline);
        try surface.destroyDmaBuf(slot.buffer);
        try renderer.destroyTarget(slot.image);
    } else {
        const receipt = try surface.dmabufRelease(slot.buffer, deadline);
        defer if (receipt) |r| close(r.fd);
        try surface.destroyDmaBuf(slot.buffer);
        try renderer.destroyExport(slot.image, release(receipt));
    }
    self.slots[index] = null;
}

/// Retire obsolete released storage even without paint demand. Reuse
/// only a ready same-size slot, or start one asynchronous import.
pub fn acquire(self: *Self, surface: *W.Surface, renderer: *gpu.Renderer, size: render.Extent, paint: bool) !?usize {
    var ready: ?usize = null;
    var free: ?usize = null;
    var matching_pending = false;
    for (&self.slots, 0..) |*entry, i| {
        if (entry.*) |slot| {
            const matching = std.meta.eql(slot.size, size);
            if (matching and (!paint or ready != null)) continue;
            switch (try surface.dmabufStatus(slot.buffer)) {
                .creating => {
                    if (matching) matching_pending = true;
                    continue;
                },
                .failed => if (matching) return error.ImportRefused,
                .ready => {},
            }
            if (!try surface.dmabufReleaseReady(slot.buffer)) continue;
            if (matching) {
                if (gles) try reclaim(slot, surface, renderer, try api.wait.nowNs());
                ready = i;
                continue;
            }
            try self.retire(i, surface, renderer, try api.wait.nowNs());
        }
        if (free == null) free = i;
    }
    if (!paint or ready != null) return ready;
    if (!matching_pending) if (free) |i| {
        const offered = offer(surface, renderer) catch |err| switch (err) {
            error.FeedbackPending => return null,
            else => return err,
        };
        try self.import(i, surface, renderer, size, offered);
    };
    return null;
}

/// Watch releases needed by blocked painting or obsolete storage retirement.
pub fn interests(self: *const Self, surface: *W.Surface, size: render.Extent, blocked: bool, fds: []linux.pollfd) !bool {
    std.debug.assert(fds.len == capacity);
    for (self.slots, fds) |entry, *fd| {
        const slot = entry orelse continue;
        if (!blocked and std.meta.eql(slot.size, size)) continue;
        if (try surface.dmabufStatus(slot.buffer) == .creating) continue;
        if (try surface.dmabufReleaseReady(slot.buffer)) return true;
        const interest = (try surface.dmabufReleaseInterest(slot.buffer)) orelse continue;
        if (try surface.dmabufObserveRelease(interest)) return true;
        fd.* = .{ .fd = interest.fd, .events = linux.POLL.IN, .revents = 0 };
    }
    return false;
}

/// Physical bounds of the acquired compositor buffer.
pub fn sizeOf(self: *const Self, index: usize) render.Extent {
    return self.slots[index].?.size;
}

/// Modifier actually admitted for this imported target.
pub fn modifierOf(self: *const Self, index: usize, renderer: *gpu.Renderer) !u64 {
    return (try renderer.targetInfo(self.slots[index].?.image)).modifier;
}

/// Record into the exact acquired export or into the retained copy source.
pub fn begin(self: *const Self, index: usize, renderer: *gpu.Renderer, staged: bool) !gpu.Frame {
    if (gles) return renderer.begin(self.slots[index].?.image, null);
    if (direct) return renderer.beginExport(self.slots[index].?.image, null);
    return if (staged) renderer.beginOverlap(null) else renderer.begin(null);
}

/// Reuse requires a release for this exact buffer's last published write.
pub fn submit(self: *const Self, index: usize, surface: *W.Surface, renderer: *gpu.Renderer, drawing: if (direct) gpu.Frame else void) !gpu.ExportWrite {
    const slot = self.slots[index].?;
    if (gles) return drawing.submitExport();
    const receipt = try surface.dmabufRelease(slot.buffer, try api.wait.nowNs());
    defer if (receipt) |r| close(r.fd);
    if (direct) return drawing.submitExport(slot.image, release(receipt));
    return renderer.queueExport(slot.image, release(receipt));
}

/// Queue and flush the external commit. The caller still owns producer retirement.
pub fn present(self: *Self, index: usize, surface: *W.Surface, renderer: *gpu.Renderer, write: gpu.ExportWrite) !void {
    const slot = self.slots[index].?;
    var published = false;
    errdefer if (published) {
        renderer.finishExport(write) catch |err| std.debug.panic("published producer retirement: {t}", .{err});
    } else {
        renderer.cancelExport(write) catch |err| std.debug.panic("unpublished export retirement: {t}", .{err});
    };
    const offered = try offer(surface, renderer);
    const completion = try renderer.exportCompletion(write);
    defer close(completion);
    try surface.presentDmaBuf(offered, slot.buffer, .{ .source = source(write.image), .serial = write.serial }, completion);
    published = true;
    renderer.publishExport(write) catch |err| std.debug.panic("committed export publication: {t}", .{err});
    switch (try surface.display.flushSome()) {
        .idle, .transferred, .blocked, .interrupted => {},
    }
}

/// No export is freed until its exact committed writer has been released.
pub fn deinit(self: *Self, surface: *W.Surface, renderer: *gpu.Renderer) !void {
    const deadline = try api.wait.nowNs() + 5 * std.time.ns_per_s;
    try surface.display.terminateDmaBuf();
    for (self.slots, 0..) |entry, i| if (entry != null) try self.retire(i, surface, renderer, deadline);
    try surface.retireDmaBuf();
}
