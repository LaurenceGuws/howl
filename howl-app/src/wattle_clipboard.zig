//! Selected ordinary clipboard transport. Platform owns protocol objects and
//! pipe mechanics; Howl owns text admission, target identity and scheduling.
const std = @import("std");
const api = @import("wattle_window");
const platform = @import("wattle_platform");
const clip = platform.clipboard;
const linux = std.os.linux;
const allocator = std.heap.smp_allocator;

/// The existing worker admits at most one bounded standalone paste.
pub const paste_limit = @import("pty_vt.zig").input_event_limit;
/// Outgoing terminal selection retains the incumbent copy bound.
pub const copy_limit = 1024 * 1024;
const writers = 4;
/// Maximum clipboard descriptors in the existing reactor.
pub const interest_count = 1 + writers;
const total_ns = 5 * std.time.ns_per_s;
const idle_ns = 1 * std.time.ns_per_s;
const Owner = clip.Owner(api);

/// Exact local destination occurrence; no borrowed pane or field pointer.
pub const Destination = struct {
    worker: u64,
    epoch: u64,
    field: bool,
};

const Read = struct {
    id: clip.ReadId,
    offer: clip.OfferId,
    destination: Destination,
    storage: []u8,
    len: usize = 0,
};

/// Only completed, validated payload storage may leave this owner.
pub const Completed = struct {
    storage: []u8,
    len: usize,

    /// Borrow the complete admitted text.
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

/// One optional selection lease and at most one in-flight paste.
/// All methods run on the graphical thread; no hidden worker.
pub const Clipboard = struct {
    owner: *Owner,
    read: ?Read = null,

    /// Attach to the exact already discovered input-enabled display.
    pub fn open(display: *api.Window.Display) !Clipboard {
        return .{ .owner = try Owner.open(allocator, display, .{
            .readers = 1,
            .committed_bytes = paste_limit,
            .publication = .{ .writers = writers, .sources = 4, .retained_bytes = 4 * copy_limit, .total_ns = total_ns, .idle_ns = idle_ns },
        }) };
    }

    /// Publish only with the current delivered physical gesture. Platform
    /// captures the immutable payload before returning to the caller.
    pub fn publish(self: *Clipboard, trigger: ?api.Window.DataTrigger, bytes: []const u8) !void {
        if (bytes.len > copy_limit) return error.CopyLimit;
        try validate(bytes);
        try self.owner.publish(trigger orelse return error.NoClipboardTrigger, &.{bytes}, &representations);
    }

    /// Admit a focused selection read with one bounded payload allocation.
    pub fn begin(self: *Clipboard, destination: Destination, now: u64) !void {
        try self.cancel();
        const offer = (try self.owner.selection()) orelse return error.ClipboardEmpty;
        var inventory: clip.Inventory = .{};
        try self.owner.inventory(offer, &inventory);
        const mime = try chooseMime(&inventory);
        const storage = try allocator.alloc(u8, paste_limit);
        errdefer allocator.free(storage);
        const id = try self.owner.receive(offer, mime, now, .{ .max_bytes = storage.len, .deadline_ns = now +| total_ns, .idle_ns = idle_ns });
        self.read = .{ .id = id, .offer = offer, .destination = destination, .storage = storage };
    }

    /// Revoke the exact pending read before changing local input ownership.
    pub fn cancel(self: *Clipboard) !void {
        if (self.read) |read| {
            try self.owner.cancel(read.id);
            allocator.free(read.storage);
            self.read = null;
        }
    }

    /// One bounded read step. A new selection/focus/destination never
    /// retargets a pipe, and incomplete bytes never escape.
    pub fn readTurn(self: *Clipboard, destination: ?Destination, now: u64) !?Completed {
        const read = if (self.read) |*value| value else return null;
        if (!std.meta.eql(destination, @as(?Destination, read.destination))) {
            try self.cancel();
            return null;
        }
        const current = self.owner.selection() catch |failure| {
            try self.cancel();
            return failure;
        };
        if (!std.meta.eql(current, @as(?clip.OfferId, read.offer))) {
            try self.cancel();
            return error.ClipboardSuperseded;
        }
        const interest = try self.owner.interest(read.id);
        const progress = self.owner.step(read.id, now, try ready(interest.poll), read.storage[read.len..]) catch |failure| {
            // A failed bounded syscall retires its pipe; if admission failed
            // before service, cancel the still-live exact read instead.
            if (self.owner.interest(read.id)) |_| {
                try self.cancel();
            } else |state| {
                if (state != error.StaleRead) return state;
                allocator.free(read.storage);
                self.read = null;
            }
            return failure;
        };
        switch (progress) {
            .bytes => |count| read.len += count,
            .complete => {
                const completed: Completed = .{ .storage = read.storage, .len = read.len };
                self.read = null;
                errdefer completed.deinit();
                try validate(completed.bytes());
                return completed;
            },
            else => {},
        }
        return null;
    }

    /// Service each admitted outgoing transfer once per application turn.
    pub fn sendTurn(self: *Clipboard, now: u64) !void {
        for (0..self.owner.sendSlots()) |slot| {
            const interest = (try self.owner.sendInterest(slot)) orelse continue;
            // zig-audit: acknowledge discard
            // reason: The Platform owner records exact job retirement, not peer receipt.
            _ = self.owner.stepSend(interest.id, now, try ready(interest.poll)) catch |failure| {
                std.log.warn("Howl clipboard send: {s}", .{@errorName(failure)});
                continue;
            };
        }
    }

    /// Add only live pipe interests and their absolute deadlines to the
    /// existing application reactor; no periodic idle poll.
    pub fn interests(self: *Clipboard, fds: *[interest_count]linux.pollfd, deadline: *u64) !void {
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
    pub fn close(self: *Clipboard) !void {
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
