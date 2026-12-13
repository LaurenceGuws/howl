//! Selected ordinary and primary selection transport. Platform owns protocol objects and
//! pipe mechanics; Howl owns text admission, target identity and scheduling.
const std = @import("std");
const api = @import("wattle_window");
const platform = @import("wattle_platform");
const clip = platform.clipboard;
const linux = std.os.linux;
const allocator = std.heap.smp_allocator;
const Terminal = @import("howl_vt").Terminal;
const broker = @import("clipboard_broker.zig");
const desktop = @import("desktop.zig");

/// The existing worker admits at most one bounded standalone paste.
pub const paste_limit = @import("pty_vt.zig").input_event_limit;
const writers = 4;
/// Maximum clipboard descriptors in the existing reactor.
pub const interest_count = 1 + writers;
const total_ns = 5 * std.time.ns_per_s;
const idle_ns = 1 * std.time.ns_per_s;
/// The exact focused selection occurrence, including its focus identity.
pub const Offer = clip.OfferId;
/// Exact ordinary-device drag occurrence.
pub const DragId = clip.DragId;
/// Copy-only hover facts supplied by Platform.
pub const DragHover = clip.DragHover;
/// Exact retained drop and phase.
pub const DropView = clip.DropView;
/// Application admission of a representation; URI list never falls back.
pub const DropFormat = enum { text, files };
const Origin = union(enum) { selection: Offer, drop: DragId };
// Wattle captures the replacement before the compositor retires the
// previous source. Neither budget allocates payload storage up front.
const source_count = 4;

/// Exact local destination occurrence; no borrowed pane or field pointer.
pub const Destination = struct {
    worker: u64,
    epoch: u64,
    field: bool,
    paste_event_generation: ?u64 = null,
};

const Read = struct {
    id: clip.ReadId,
    origin: Origin,
    target: union(enum) { local: Destination, kitty: *broker.Batch },
    storage: []u8,
    len: usize = 0,

    fn discard(self: Read) void {
        switch (self.target) {
            .local => allocator.free(self.storage),
            .kitty => |batch| batch.destroy(),
        }
    }
};

/// A complete owned transfer. Local selection text is validated before
/// delivery. Child MIME payloads remain opaque and drops require admission.
pub const Completed = struct {
    storage: []u8,
    len: usize,
    drop: ?DragId = null,

    /// Borrow the complete admitted payload.
    pub fn bytes(self: Completed) []const u8 {
        return self.storage[0..self.len];
    }

    /// Return the one owned allocation after delivery or refusal.
    pub fn deinit(self: Completed) void {
        allocator.free(self.storage);
    }
};

const text_mimes = [_][:0]const u8{ "text/plain;charset=utf-8", "UTF8_STRING", "text/plain" };
const representations = [_]clip.Representation{
    .{ .mime = text_mimes[0], .blob = 0 },
    .{ .mime = text_mimes[1], .blob = 0 },
    .{ .mime = text_mimes[2], .blob = 0 },
};

fn kittyInventory(names: *const clip.Inventory) broker.InventoryResult {
    var result: broker.Inventory = .{};
    var extent: usize = 0;
    for (0..names.count) |index| {
        const name = names.name(index) orelse return .busy;
        // Count every source terminator, including a hidden transport name.
        extent += name.len + 1;
        // A foreign SDL offer includes its internal transport identity.
        if (std.mem.eql(u8, name, "application/x-sdl3-source-id")) continue;
        result.append(name) catch return .busy;
    }
    if (extent != names.len) return .busy;
    return .{ .available = result };
}

fn hasMime(inventory: *const clip.Inventory, mime: []const u8) bool {
    for (0..inventory.count) |i| {
        const name = inventory.name(i) orelse return false;
        if (std.mem.eql(u8, mime, name)) return true;
    }
    return false;
}

fn chooseMime(inventory: *const clip.Inventory) ![]const u8 {
    for (text_mimes) |wanted| {
        for (0..inventory.count) |i| {
            const name = inventory.name(i) orelse return error.InvalidClipboardInventory;
            if (std.mem.eql(u8, wanted, name)) return wanted;
        }
    }
    return error.ClipboardTextUnavailable;
}

fn validate(bytes: []const u8) !void {
    if (!std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfScalar(u8, bytes, 0) != null) return error.InvalidClipboardText;
}

fn ready(fd: linux.pollfd) !bool {
    var fds = [_]linux.pollfd{fd};
    return try api.wait.readyNow(&fds) == .ready and fds[0].revents != 0;
}

/// Ordinary text and explicitly approved Kitty MIME selection.
pub const Clipboard = Selection(false);
/// Independent highlight-to-copy and middle-paste selection.
pub const Primary = Selection(true);

/// One optional selection lease and at most one in-flight paste.
/// All methods run on the graphical thread; no hidden worker.
fn Selection(comptime primary: bool) type {
    const Owner = if (primary) clip.PrimaryOwner(api) else clip.Owner(api);
    return struct {
        const Self = @This();
        const location: Terminal.KittyLocation = if (primary) .primary else .clipboard;
        owner: *Owner,
        read: ?Read = null,

        const publication_limits: clip.PublicationLimits = .{
            .writers = writers,
            .sources = source_count,
            .retained_bytes = 2 * Terminal.KittyWriteData.max_bytes,
            .total_ns = total_ns,
            .idle_ns = idle_ns,
        };

        /// Attach to the exact already discovered input-enabled display.
        pub fn open(display: *api.Window.Display) !Self {
            return .{ .owner = try Owner.open(allocator, display, .{
                .readers = 1,
                .committed_bytes = @max(paste_limit, broker.Batch.limit),
                .accept_drops = !primary,
                .publication = publication_limits,
            }) };
        }

        /// Publish only with the current delivered physical gesture. Platform
        /// captures the immutable payload before returning to the caller.
        pub fn publish(self: *Self, trigger: ?api.Window.DataTrigger, bytes: []const u8) !void {
            if (comptime primary) {
                if (bytes.len == 0) return error.EmptyPrimarySelection;
            }
            if (bytes.len > @import("selection.zig").copy_limit) return error.CopyLimit;
            try validate(bytes);
            try self.owner.publish(trigger orelse return error.NoClipboardTrigger, &.{bytes}, &representations);
        }

        /// OSC 52 empty text clears only the named selection.
        pub fn publishOsc52(self: *Self, trigger: api.Window.DataTrigger, bytes: []const u8) !void {
            if (bytes.len == 0) return self.owner.clear(trigger);
            try self.publish(trigger, bytes);
        }

        /// Observe an ordinary-device drag without reading payloads.
        pub fn hover(self: *Self) !?DragHover {
            if (comptime primary) return error.DragDisabled;
            return self.owner.dragHover();
        }

        /// Negotiate exactly one supported MIME at the current revision.
        /// URI lists take precedence over other text representations.
        pub fn chooseDrop(self: *Self, view: DragHover, accept: bool) !?DropFormat {
            if (comptime primary) return error.DragDisabled;
            var chosen: ?[]const u8 = null;
            var format: ?DropFormat = null;
            if (accept and view.copy_offered and self.read == null and try self.owner.pendingDrop() == null) {
                var names: clip.Inventory = .{};
                try self.owner.dragInventory(view.id, &names);
                if (hasMime(&names, "text/uri-list")) {
                    chosen = "text/uri-list";
                    format = .files;
                } else if (chooseMime(&names)) |mime| {
                    chosen = mime;
                    format = .text;
                } else |failure| {
                    if (failure != error.ClipboardTextUnavailable) return failure;
                }
            }
            try self.owner.chooseDrag(view, chosen);
            return format;
        }

        /// Borrow the exact retained drop; no clipboard selection fallback.
        pub fn pendingDrop(self: *Self) !?DropView {
            if (comptime primary) return error.DragDisabled;
            return self.owner.pendingDrop();
        }

        /// Admit a single bounded copy-drop payload into the same read lane.
        pub fn beginDrop(self: *Self, drop: DragId, destination: Destination, now: u64) !void {
            if (comptime primary) return error.DragDisabled;
            if (self.read != null) return error.ReadLimit;
            const storage = try allocator.alloc(u8, paste_limit);
            errdefer allocator.free(storage);
            const id = try self.owner.receiveDrop(drop, now, .{ .max_bytes = storage.len, .deadline_ns = now +| total_ns, .idle_ns = idle_ns });
            self.read = .{ .id = id, .origin = .{ .drop = drop }, .target = .{ .local = destination }, .storage = storage };
        }

        /// Retire exactly this drop, including its live pipe, without finish.
        pub fn discardDrop(self: *Self, drop: DragId) !void {
            if (comptime primary) return error.DragDisabled;
            try self.owner.discardDrop(drop);
            if (self.read) |read| {
                if (read.origin == .drop and std.meta.eql(read.origin.drop, drop)) {
                    read.discard();
                    self.read = null;
                }
            }
        }

        /// Confirm local consumption of one complete copy drop.
        pub fn finishDrop(self: *Self, drop: DragId) !void {
            if (comptime primary) return error.DragDisabled;
            try self.owner.finishDrop(drop);
        }

        /// A hover may negotiate only while the shared receive lane is free.
        pub fn readIdle(self: *const Self) bool {
            return self.read == null;
        }

        /// True only while an exact copy-drop read occupies the shared lane.
        pub fn readingDrop(self: *const Self) bool {
            return if (self.read) |read| read.origin == .drop else false;
        }

        /// Observe selection authority without reading any payload.
        pub fn selection(self: *Self) !?Offer {
            return self.owner.selection();
        }

        /// Copy only bounded MIME metadata, never request clipboard contents.
        pub fn inventory(self: *Self) broker.InventoryResult {
            const offer = (self.owner.selection() catch return .unavailable) orelse return .{ .available = .{} };
            var names: clip.Inventory = .{};
            self.owner.inventory(offer, &names) catch return .busy;
            return kittyInventory(&names);
        }

        /// Publish one already-approved, fully staged opaque MIME bundle.
        /// Aliases retain a single captured blob; the terminal write is not
        /// coerced to text and no source payload is exposed before admission.
        pub fn publishKitty(self: *Self, trigger: api.Window.DataTrigger, data: *const Terminal.KittyWriteData) Terminal.KittyWriteStatus {
            const view = data.view();
            if (view.location != location) return .EPERM;
            if (view.bytes.len > Terminal.KittyWriteData.max_bytes) return .EFBIG;
            if (view.count() == 0) {
                self.owner.clear(trigger) catch |failure| return writeFailure(failure);
                return .DONE;
            }
            var bundle: Bundle = undefined;
            bundle.prepare(view) catch |failure| return writeFailure(failure);
            self.owner.publish(trigger, bundle.blobs[0..bundle.count], bundle.representations[0..view.count()]) catch |failure| return writeFailure(failure);
            return .DONE;
        }

        /// Admit a focused selection read with one bounded payload allocation.
        pub fn begin(self: *Self, destination: Destination, now: u64) !void {
            try self.cancel();
            const offer = (try self.owner.selection()) orelse return error.ClipboardEmpty;
            var names: clip.Inventory = .{};
            try self.owner.inventory(offer, &names);
            const mime = try chooseMime(&names);
            const storage = try allocator.alloc(u8, paste_limit);
            errdefer allocator.free(storage);
            const id = try self.owner.receive(offer, mime, now, .{ .max_bytes = storage.len, .deadline_ns = now +| total_ns, .idle_ns = idle_ns });
            self.read = .{ .id = id, .origin = .{ .selection = offer }, .target = .{ .local = destination }, .storage = storage };
        }

        /// One consent, one exact offer and one deadline across the list.
        /// Synchronous completion means no representation was available.
        pub fn beginKitty(self: *Self, budget: *broker.ReadBudget, ticket: broker.Ticket, approved: ?Offer, requested: broker.Inventory, now: u64) !?*broker.Batch {
            if (ticket.location != location) return error.StaleDataTrigger;
            if (self.read != null or (!primary and try self.owner.pendingDrop() != null)) return error.ReadLimit;
            if (!std.meta.eql(try self.owner.selection(), approved)) return error.ClipboardSuperseded;
            const batch = try broker.Batch.create(allocator, budget, ticket, requested, now +| total_ns);
            errdefer batch.destroy();
            return self.nextKitty(batch, approved, now);
        }

        fn nextKitty(self: *Self, batch: *broker.Batch, offer: ?Offer, now: u64) !?*broker.Batch {
            while (batch.current()) |mime| {
                const selected = offer orelse {
                    batch.finish();
                    continue;
                };
                // Platform checks both the original occurrence and MIME.
                // Even a zero remaining cap must distinguish EOF from overflow.
                const id = self.owner.receive(selected, mime, now, .{
                    .max_bytes = broker.Batch.limit - batch.used,
                    .deadline_ns = batch.deadline_ns,
                    .idle_ns = idle_ns,
                }) catch |failure| switch (failure) {
                    error.MimeUnavailable => {
                        batch.finish();
                        continue;
                    },
                    else => return failure,
                };
                self.read = .{ .id = id, .origin = .{ .selection = selected }, .target = .{ .kitty = batch }, .storage = &.{} };
                return null;
            }
            return batch;
        }

        /// Pending child data is never a local paste or drop.
        pub fn kittyTicket(self: *const Self) ?broker.Ticket {
            const read = self.read orelse return null;
            return if (read.target == .kitty) read.target.kitty.ticket else null;
        }

        /// Revoke the exact pending read before changing local input ownership.
        pub fn cancel(self: *Self) !void {
            if (self.read) |read| {
                if (comptime !primary) {
                    if (read.origin == .drop) return self.discardDrop(read.origin.drop);
                }
                try self.owner.cancel(read.id);
                read.discard();
                self.read = null;
            }
        }

        /// One bounded read step. A new selection/focus/destination never
        /// retargets a pipe, and incomplete bytes never escape.
        pub fn readTurn(self: *Self, destination: ?Destination, now: u64) !?Completed {
            const read = if (self.read) |*value| value else return null;
            if (read.target != .local) return null;
            if (!std.meta.eql(destination, @as(?Destination, read.target.local))) {
                try self.cancel();
                return null;
            }
            if (!try self.advanceRead(now)) return null;
            const completed: Completed = .{ .storage = read.storage, .len = read.len, .drop = if (read.origin == .drop) read.origin.drop else null };
            self.read = null;
            errdefer completed.deinit();
            if (completed.drop == null) try validate(completed.bytes());
            return completed;
        }

        /// Only the exact consent holder can advance this opaque read.
        pub fn kittyTurn(self: *Self, ticket: broker.Ticket, now: u64) !?*broker.Batch {
            if (!std.meta.eql(self.kittyTicket(), @as(?broker.Ticket, ticket))) return error.StaleRead;
            if (!try self.advanceRead(now)) return null;
            const read = self.read.?;
            self.read = null;
            const batch = read.target.kitty;
            errdefer batch.destroy();
            batch.finish();
            return self.nextKitty(batch, read.origin.selection, now);
        }

        // On EOF the caller takes the storage before starting any next job.
        fn advanceRead(self: *Self, now: u64) !bool {
            const read = &self.read.?;
            if (read.origin == .selection) {
                const current = self.owner.selection() catch |failure| {
                    try self.cancel();
                    return failure;
                };
                if (!std.meta.eql(current, @as(?Offer, read.origin.selection))) {
                    try self.cancel();
                    return error.ClipboardSuperseded;
                }
            } else if (comptime !primary) {
                const current = try self.owner.pendingDrop();
                if (current == null or !std.meta.eql(current.?.id, read.origin.drop) or current.?.phase != .reading) {
                    try self.cancel();
                    return error.StaleDrop;
                }
            }
            const interest = try self.owner.interest(read.id);
            var scratch: [platform.transfer.quantum]u8 = undefined;
            const destination = switch (read.target) {
                .local => read.storage[read.len..],
                .kitty => &scratch,
            };
            const progress = self.owner.step(read.id, now, try ready(interest.poll), destination) catch |failure| {
                // A failed bounded syscall retires its pipe; if admission failed
                // before service, cancel the still-live exact read instead.
                if (self.owner.interest(read.id)) |_| {
                    try self.cancel();
                } else |state| {
                    if (state != error.StaleRead) return state;
                    if (comptime !primary) {
                        if (read.origin == .drop) {
                            try self.discardDrop(read.origin.drop);
                            return failure;
                        }
                    }
                    read.discard();
                    self.read = null;
                }
                return failure;
            };
            switch (progress) {
                .bytes => |count| switch (read.target) {
                    .local => read.len += count,
                    .kitty => |batch| {
                        defer std.crypto.secureZero(u8, scratch[0..count]);
                        batch.append(scratch[0..count]) catch |failure| {
                            try self.cancel();
                            return failure;
                        };
                    },
                },
                .complete => return true,
                else => {},
            }
            return false;
        }

        /// Service each admitted outgoing transfer once per application turn.
        pub fn sendTurn(self: *Self, now: u64) !void {
            for (0..self.owner.sendSlots()) |slot| {
                const interest = (try self.owner.sendInterest(slot)) orelse continue;
                // zig-audit: acknowledge discard
                // reason: The Platform owner records exact job retirement, not peer receipt.
                _ = self.owner.stepSend(interest.id, now, try ready(interest.poll)) catch |failure| {
                    // The peer may stop reading at any time. Platform has
                    // retired this send. Synchronous logging here can block
                    // every other pipe on a full stderr.
                    if (failure == error.PeerClosed or failure == error.Timeout) continue;
                    std.log.warn("Howl clipboard send: {s}", .{@errorName(failure)});
                    continue;
                };
            }
        }

        /// Add only live pipe interests and their absolute deadlines to the
        /// existing application reactor; no periodic idle poll.
        pub fn interests(self: *Self, fds: *[interest_count]linux.pollfd, deadline: *u64) !void {
            if (self.read) |read| {
                const interest = try self.owner.interest(read.id);
                fds[0] = interest.poll;
                deadline.* = @min(deadline.*, interest.deadline_ns);
            }
            for (0..self.owner.sendSlots()) |slot| {
                const interest = (try self.owner.sendInterest(slot)) orelse continue;
                fds[slot + 1] = interest.poll;
                deadline.* = @min(deadline.*, interest.deadline_ns);
            }
        }

        /// Retire all local jobs before releasing the exact Window lease.
        pub fn close(self: *Self) !void {
            try self.cancel();
            for (0..self.owner.sendSlots()) |slot| {
                const interest = (try self.owner.sendInterest(slot)) orelse continue;
                try self.owner.cancelSend(interest.id);
            }
            switch (try self.owner.close()) {
                .retired => {},
                .connection_failed => return error.ConnectionFailed,
            }
        }
    };
}

/// Convert a complete copy-drop payload to the canonical bounded paste.
/// Caller owns output storage; plain text borrows the captured bytes.
pub fn dropPayload(format: DropFormat, bytes: []const u8, output: []u8) ![]const u8 {
    const text = switch (format) {
        .text => try desktop.dropText(bytes),
        .files => try desktop.dropUris(bytes, output),
    };
    if (text.len > paste_limit) return error.DropLimit;
    return text;
}

// Bounded temporary metadata only. The Platform owner copies each unique
// blob once before returning; the broker retains the original until then.
const Bundle = struct {
    names: [clip.Inventory.max_bytes]u8,
    blobs: [clip.Inventory.max_names][]const u8,
    representations: [clip.Inventory.max_names]clip.Representation,
    count: usize,

    fn prepare(self: *Bundle, view: Terminal.KittyWriteView) !void {
        if (view.count() > clip.Inventory.max_names) return error.MimeLimit;
        self.count = 0;
        var used: usize = 0;
        for (0..view.count()) |index| {
            const entry = view.entry(index) orelse return error.InvalidPublication;
            if (entry.mime.len == 0 or entry.mime.len >= self.names.len - used or std.mem.indexOfScalar(u8, entry.mime, 0) != null) return error.MimeLimit;
            const end = used + entry.mime.len;
            @memcpy(self.names[used..end], entry.mime);
            self.names[end] = 0;
            var blob: usize = 0;
            while (blob < self.count) : (blob += 1) {
                if (self.blobs[blob].ptr == entry.bytes.ptr and self.blobs[blob].len == entry.bytes.len) break;
            }
            if (blob == self.count) {
                self.blobs[blob] = entry.bytes;
                self.count += 1;
            }
            self.representations[index] = .{ .mime = self.names[used..end :0], .blob = blob };
            used = end + 1;
        }
    }
};

// zig-audit: acknowledge anyerror
// reason: Transport and local bundle errors converge to the finite protocol reply vocabulary.
fn writeFailure(failure: anyerror) Terminal.KittyWriteStatus {
    return switch (failure) {
        error.StaleDataTrigger, error.NotFocused, error.StaleDataDevice => .EPERM,
        error.ClipboardUnavailable, error.PublicationDisabled => .ENOSYS,
        error.SourceLimit, error.SourceBudget => .EBUSY,
        error.InvalidPublication, error.MimeLimit => .EINVAL,
        else => .EIO,
    };
}

test "explicit clipboard text formats prefer UTF-8 and refuse non-text" {
    var inventory: clip.Inventory = .{};
    const names = "image/png\x00text/plain\x00UTF8_STRING\x00text/plain;charset=utf-8\x00";
    @memcpy(inventory.bytes[0..names.len], names);
    inventory.len = names.len;
    inventory.count = 4;
    try std.testing.expectEqualStrings(text_mimes[0], try chooseMime(&inventory));
    inventory.count = 3;
    try std.testing.expectEqualStrings(text_mimes[1], try chooseMime(&inventory));
    inventory.count = 2;
    try std.testing.expectEqualStrings(text_mimes[2], try chooseMime(&inventory));
    inventory.count = 1;
    try std.testing.expectError(error.ClipboardTextUnavailable, chooseMime(&inventory));
    try validate("line\n\t café");
    try std.testing.expectError(error.InvalidClipboardText, validate("a\x00b"));
    try std.testing.expectError(error.InvalidClipboardText, validate("\xff"));
    try std.testing.expect(!std.meta.eql(Destination{ .worker = 1, .epoch = 2, .field = true }, Destination{ .worker = 1, .epoch = 3, .field = true }));
}

test "prepared Kitty bundle retains opaque direct bytes and shares exact aliases" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    try std.testing.expect((try terminal.feed("\x1b]5522;type=write:id=bundle\x07")).stateChanged());
    try terminal.beginKittyClipboardWrite(terminal.consequenceHead().?.id(), .clipboard);
    try std.testing.expect((try terminal.feed(
        "\x1b]5522;type=wdata:mime=YXBwbGljYXRpb24vb2N0ZXQtc3RyZWFt;AAEC/w==\x07" ++
            "\x1b]5522;type=walias:mime=YXBwbGljYXRpb24vb2N0ZXQtc3RyZWFt;YmluYXJ5\x07" ++
            "\x1b]5522;type=wdata:mime=dGV4dC9odG1s;PGI+eDwvYj4=\x07" ++
            "\x1b]5522;type=wdata\x07",
    )).stateChanged());
    for (0..3) |_| try std.testing.expectEqual(Terminal.KittyWriteProgress.staged, try terminal.stageKittyClipboardWrite(terminal.consequenceHead().?.id()));
    const end = terminal.consequenceHead().?.id();
    try std.testing.expectEqual(Terminal.KittyWriteProgress.ready, try terminal.stageKittyClipboardWrite(end));
    var data = try terminal.takeKittyClipboardWrite(end);
    defer data.deinit();
    var bundle: Bundle = undefined;
    try bundle.prepare(data.view());
    try std.testing.expectEqual(@as(usize, 2), bundle.count);
    try std.testing.expectEqual(@as(usize, 3), data.view().count());
    try std.testing.expectEqualStrings("application/octet-stream", bundle.representations[0].mime);
    try std.testing.expectEqualStrings("binary", bundle.representations[1].mime);
    try std.testing.expectEqual(bundle.representations[0].blob, bundle.representations[1].blob);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 255 }, bundle.blobs[bundle.representations[0].blob]);
    try std.testing.expectEqualStrings("<b>x</b>", bundle.blobs[bundle.representations[2].blob]);
    try terminal.acknowledgeKittyClipboardWrite(end, .DONE);
}

test "clipboard publication failures distinguish authority capacity and malformed offers" {
    try std.testing.expectEqual(Terminal.KittyWriteStatus.EPERM, writeFailure(error.StaleDataTrigger));
    try std.testing.expectEqual(Terminal.KittyWriteStatus.EBUSY, writeFailure(error.SourceBudget));
    try std.testing.expectEqual(Terminal.KittyWriteStatus.EINVAL, writeFailure(error.MimeLimit));
    try std.testing.expectEqual(Terminal.KittyWriteStatus.ENOSYS, writeFailure(error.ClipboardUnavailable));
    try std.testing.expectEqual(Terminal.KittyWriteStatus.EINVAL, writeFailure(error.InvalidPublication));
}

test "Kitty inventory hides only the transport identity and rejects a malformed suffix atomically" {
    var names: clip.Inventory = .{};
    const raw = "application/x-sdl3-source-id\x00application/x-sdl3-source-id-extra\x00text/plain\x00";
    @memcpy(names.bytes[0..raw.len], raw);
    names.len = raw.len;
    names.count = 3;
    const result = kittyInventory(&names);
    try std.testing.expect(result == .available);
    const list = &result.available;
    try std.testing.expectEqualStrings("application/x-sdl3-source-id-extra\ntext/plain\n", list.bytes[0..list.len]);
    names.len -= 1;
    try std.testing.expect(kittyInventory(&names) == .busy);
    names.count = 1;
    try std.testing.expect(kittyInventory(&names) == .busy);
    names.len = "application/x-sdl3-source-id\x00".len;
    try std.testing.expectEqual(0, kittyInventory(&names).available.count);
}

test "Kitty inventory requires the complete declared extent at both metadata limits" {
    var names: clip.Inventory = .{};
    var expected: [4096]u8 = undefined;
    for (0..256) |i| {
        const token = expected[i * 16 ..][0..16];
        try std.testing.expectEqual(15, (try std.fmt.bufPrint(token, "application/x{x:0>2}", .{i})).len);
        token[15] = '\n';
        @memcpy(names.bytes[i * 16 ..][0..16], token);
        names.bytes[i * 16 + 15] = 0;
    }
    names.len = 4096;
    names.count = 256;
    const full = kittyInventory(&names);
    try std.testing.expectEqual(256, full.available.count);
    try std.testing.expectEqualStrings(&expected, full.available.bytes[0..full.available.len]);
    names.count -= 1;
    try std.testing.expect(kittyInventory(&names) == .busy);
    names.count = 0;
    try std.testing.expect(kittyInventory(&names) == .busy);
    names.count = 256;
    names.len -= 1;
    try std.testing.expect(kittyInventory(&names) == .busy);
    names.len += 1;
    names.bytes[4094] = ' ';
    try std.testing.expect(kittyInventory(&names) == .busy);
    names.bytes[4094] = 0xff;
    try std.testing.expect(kittyInventory(&names) == .busy);
    names.len = 0;
    names.count = 0;
    try std.testing.expectEqual(0, kittyInventory(&names).available.count);
}

test "each selection can retain a full Kitty offer while capturing its replacement" {
    try std.testing.expectEqual(64 * 1024 * 1024, Terminal.KittyWriteData.max_bytes);
    try std.testing.expectEqual(128 * 1024 * 1024, Clipboard.publication_limits.retained_bytes);
    try std.testing.expectEqual(4, Clipboard.publication_limits.sources);
    try std.testing.expectEqual(128 * 1024 * 1024, Primary.publication_limits.retained_bytes);
}
