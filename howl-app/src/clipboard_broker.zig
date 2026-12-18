//! One process-wide clipboard admission and owned provider handoff.
//! The worker alone mutates VT; the main-thread provider never borrows VT.
//! No OS calls or consent UI live here. A host selects this service explicitly.
const std = @import("std");
const Terminal = @import("howl_vt").Terminal;

const Digest = [32]u8;

/// Foreign provider bookkeeping must not become a terminal clipboard format.
pub fn isProviderMetadata(mime: []const u8) bool {
    return std.mem.eql(u8, mime, "application/x-sdl3-source-id");
}

/// Repetition needs an explicit decision and a concrete observed offer.
pub const Decision = enum { deny, once, timed };

/// Identify exactly one source of permission. The host independently
/// checks the matching release or original offer before any receive.
pub const ReadAuthority = union(enum) { gesture, timed: Ticket, paste: Digest };

/// Transfer one authorized request to the display owner.
pub const ReadAdmission = struct { requested: Inventory, authority: ReadAuthority };

/// One exact gesture queued to the worker. The secret exists only in the wire input.
pub const Paste = struct {
    owner: u64,
    mode: u64,
    location: Terminal.KittyLocation,
    digest: Digest,
    expires_ns: u64,
};

const PendingPaste = struct { event: Paste, delivered: bool = false };

const Grant = struct {
    origin: Ticket,
    digest: Digest,
    expires_ns: u64,
};

/// A request cannot survive a pane occurrence or reset-epoch change.
pub const Ticket = struct {
    owner: u64,
    epoch: u64,
    start: u64,
    location: Terminal.KittyLocation,
};
/// The exact final packet which requires the provider's recorded outcome.
pub const Completion = struct {
    ticket: Ticket,
    end: u64,
};
/// One copied prompt, with no untrusted program-supplied name or password.
pub const Prompt = struct {
    ticket: Ticket,
    expires_ns: u64,
    read_count: u16,
    named_read: bool,
};

/// Shared read-storage capacity, including replies detached into workers.
/// Count mapped payload capacity, not wire bytes or just the active slot.
pub const ReadBudget = struct {
    /// Two full-size reads may coexist; additional growth is refused.
    pub const limit = 2 * Terminal.KittyWriteData.max_bytes;
    held: std.atomic.Value(usize) = .init(0),
    // Production uses the Linux page allocator. A fault witness may wrap
    // it, but growth must never copy and free plaintext behind our back.
    pages: std.mem.Allocator = std.heap.page_allocator,

    /// Current reserved payload capacity across every live batch.
    pub fn retained(self: *const ReadBudget) usize {
        return self.held.load(.acquire);
    }

    fn reserve(self: *ReadBudget, bytes: usize) error{ReadBudget}!void {
        var prior = self.held.load(.monotonic);
        while (true) {
            if (bytes > limit - prior) return error.ReadBudget;
            prior = self.held.cmpxchgWeak(prior, prior + bytes, .acq_rel, .monotonic) orelse return;
        }
    }

    fn release(self: *ReadBudget, bytes: usize) void {
        const prior = self.held.fetchSub(bytes, .acq_rel);
        std.debug.assert(prior >= bytes);
    }
};

/// One batch after consent, with payload pages acquired only on progress.
/// Retain offsets until all formats are complete, then lend stable slices
/// to VT. The same budget lease survives broker-to-worker handoff.
pub const Batch = struct {
    /// Symmetric decoded read/write capacity, across all requested formats.
    pub const limit = Terminal.KittyWriteData.max_bytes;
    allocator: std.mem.Allocator,
    budget: *ReadBudget,
    ticket: Ticket,
    requested: Inventory,
    deadline_ns: u64,
    data: []u8 = &.{},
    used: usize = 0,
    ends: [Inventory.max_names]u32 = undefined,
    items: [Inventory.max_names]Terminal.KittyRepresentation = undefined,
    stream: Terminal.KittyReadStream = undefined,
    count: u16 = 0,
    offset: u16 = 0,

    /// Retain one immutable list for both the receive and reply paths.
    pub fn create(a: std.mem.Allocator, budget: *ReadBudget, ticket: Ticket, requested: Inventory, deadline: u64) !*Batch {
        const result = try a.create(Batch);
        result.* = .{ .allocator = a, .budget = budget, .ticket = ticket, .requested = requested, .deadline_ns = deadline };
        return result;
    }

    /// Grow only for received bytes. Linux page remap moves the mapping,
    /// not a copied plaintext allocation; never fall back to realloc.
    /// Growth failure retains the original mapping and its exact charge.
    pub fn append(self: *Batch, bytes: []const u8) error{ ClipboardLimit, ReadBudget, OutOfMemory }!void {
        std.debug.assert(self.count < self.requested.count);
        if (bytes.len > limit - self.used) return error.ClipboardLimit;
        const needed = self.used + bytes.len;
        if (needed > self.data.len) {
            var capacity = @max(self.data.len, 64 * 1024);
            while (capacity < needed) capacity *= 2;
            const extra = capacity - self.data.len;
            try self.budget.reserve(extra);
            errdefer self.budget.release(extra);
            const pages = self.budget.pages;
            self.data = if (self.data.len == 0)
                try pages.alloc(u8, capacity)
            else
                pages.remap(self.data, capacity) orelse return error.OutOfMemory;
        }
        @memcpy(self.data[self.used..needed], bytes);
        self.used = needed;
    }

    /// Erase the complete received prefix, including a cancelled format.
    /// Release the charge only after freeing the backing mapping.
    pub fn destroy(self: *Batch) void {
        std.crypto.secureZero(u8, self.data[0..self.used]);
        const capacity = self.data.len;
        self.budget.pages.free(self.data);
        self.budget.release(capacity);
        self.allocator.destroy(self);
    }

    /// The exact next request in wire order.
    pub fn current(self: *const Batch) ?[]const u8 {
        if (self.count == self.requested.count) return null;
        return std.mem.sliceTo(self.requested.bytes[self.offset..self.requested.len], '\n');
    }

    /// Seal one complete or unavailable representation.
    pub fn finish(self: *Batch) void {
        const mime = self.current().?;
        self.ends[self.count] = @intCast(self.used);
        self.offset += @intCast(mime.len + 1);
        self.count += 1;
    }

    // Only the broker calls this after complete provider handoff. No
    // further growth is possible once the immutable borrows are exposed.
    fn representations(self: *Batch) []const Terminal.KittyRepresentation {
        std.debug.assert(self.count == self.requested.count);
        var names = std.mem.tokenizeScalar(u8, self.requested.bytes[0..self.requested.len], '\n');
        var start: usize = 0;
        for (self.ends[0..self.count], self.items[0..self.count]) |end, *item| {
            item.* = .{ .mime = names.next().?, .bytes = self.data[start..end] };
            start = end;
        }
        std.debug.assert(start == self.used and names.next() == null);
        return self.items[0..self.count];
    }
};

/// Copied main-thread wake fact. No variant borrows the worker.
pub const Notice = union(enum) {
    prompt: Prompt,
    prepared: Ticket,
    inventory: Ticket,
    read: Ticket,
};

/// Complete bounded host inventory. Names are stored once with newline
/// separators; the worker borrows slices only during reply serialization.
pub const Inventory = struct {
    /// Maximum number of complete retained names.
    pub const max_names = 256;
    /// Maximum total metadata bytes including separators.
    pub const max_bytes = 4096;
    bytes: [max_bytes]u8 = undefined,
    len: u16 = 0,
    count: u16 = 0,

    /// Append a complete metadata token, never a partial or malformed name.
    pub fn append(self: *Inventory, name: []const u8) error{InvalidInventory}!void {
        if (self.count == max_names or name.len == 0 or name.len >= max_bytes - @as(usize, self.len) or
            std.mem.eql(u8, name, ".") or !std.unicode.utf8ValidateSlice(name)) return error.InvalidInventory;
        for (name) |byte| if (byte <= 0x20 or byte == 0x7f) return error.InvalidInventory;
        @memcpy(self.bytes[self.len..][0..name.len], name);
        self.len += @intCast(name.len);
        self.bytes[self.len] = '\n';
        self.len += 1;
        self.count += 1;
    }

    /// Borrow complete names while formatting a clipboard notification.
    pub fn names(self: *const Inventory, scratch: *[max_names][]const u8) []const []const u8 {
        var tokens = std.mem.tokenizeScalar(u8, self.bytes[0..self.len], '\n');
        var count: usize = 0;
        while (tokens.next()) |name| : (count += 1) scratch[count] = name;
        std.debug.assert(count == self.count);
        return scratch[0..count];
    }
};

/// Provider returns metadata only, or an opening read failure.
pub const InventoryResult = union(enum) {
    available: Inventory,
    unavailable,
    busy,
};

/// Ownership has moved to the provider. It must retire or adopt the data
/// exactly once, then report its outcome; no mutable VT reference escapes.
pub const Publication = struct {
    completion: Completion,
    data: Terminal.KittyWriteData,
};

/// A bounded worker turn. Waiting does not request a zero-timeout retry.
pub const Service = enum { unhandled, progressed, waiting };
const deadline_ns: u64 = 30 * std.time.ns_per_s;
const Phase = union(enum) {
    pending,
    approved,
    staging,
    prepared: struct { end: u64, data: Terminal.KittyWriteData },
    publishing: u64,
    outcome: struct { end: u64, status: Terminal.KittyWriteStatus },
    rejected: Terminal.KittyWriteFailure, // start still at the head
    revoked, // VT has admitted a writer
    inventory_pending,
    inventory_fetching: bool, // true if revoked during provider call
    inventory_ready: InventoryResult,
    read_authorized,
    receiving,
    read_ready: ?*Batch, // null is a transfer failure
    read_denied,
};
const Slot = struct {
    ticket: Ticket,
    expires_ns: u64,
    phase: Phase,
    read_count: u16 = 0,
    stream_required: bool = false,
    digest: ?Digest = null,
    authority: ReadAuthority = .gesture,
    retired: bool = false,

    fn prompt(self: *const Slot) Prompt {
        return .{ .ticket = self.ticket, .expires_ns = self.expires_ns, .read_count = self.read_count, .named_read = self.digest != null };
    }
};

/// Shared mailbox for the selected host service. All state transitions are
/// serialized by this lock; no provider call or UI wait is made under it.
/// The main owner must wake affected workers after a decision/focus/result
/// change, and arrange a deadline wake.
pub const Broker = struct {
    /// Observed metadata state is independent for each selection.
    pub const Availability = enum { unavailable, unknown, oversized, ready };
    /// Direct callers opt in to primary explicitly.
    pub const Selections = struct {
        clipboard: Availability = .ready,
        primary: Availability = .unavailable,

        fn get(self: Selections, location: Terminal.KittyLocation) Availability {
            return switch (location) {
                .clipboard => self.clipboard,
                .primary => self.primary,
            };
        }
    };

    io: std.Io,
    mutex: std.Io.Mutex = .init,
    focused: ?u64 = null,
    selections: Selections = .{},
    grants: std.EnumArray(Terminal.KittyLocation, ?Grant) = .initFill(null),

    // Opt-in host policy. Only the host retains the actual Window trigger.
    osc52: ?u64 = null,
    slot: ?Slot = null,
    // Only an explicitly selected graphical host may request payload consent.
    payload_reads: bool = false,
    paste_events: bool = false,
    pastes: std.EnumArray(Terminal.KittyLocation, ?PendingPaste) = .initFill(null),
    requested: Inventory = .{},
    read_budget: ReadBudget = .{},

    /// Initialize one broker shared by the process's selected workers.
    pub fn init(io: std.Io) Broker {
        return .{ .io = io };
    }

    /// Select focus-bound OSC 52 writes before starting any worker.
    pub fn initFocusedWrites(io: std.Io) Broker {
        return .{ .io = io, .osc52 = 0 };
    }

    /// Replace or revoke the delivered input occurrence. Zero never authorizes.
    pub fn setWriteTicket(self: *Broker, ticket: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        std.debug.assert(self.osc52 != null);
        self.osc52 = if (self.focused != null and self.selections.clipboard == .ready and self.slot == null) ticket else 0;
    }

    /// Null keeps the default policy. A denied write cannot wait for input.
    pub fn writeTicket(self: *Broker, owner: u64) ?u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const ticket = self.osc52 orelse return null;
        return if (self.focused == owner and self.slot == null) ticket else 0;
    }

    /// After workers and the synchronous provider retire, free any offer.
    pub fn deinit(self: *Broker) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.grants = .initFill(null);
        self.pastes = .initFill(null);
        self.clear();
        std.debug.assert(self.read_budget.retained() == 0);
    }

    fn clear(self: *Broker) void {
        if (self.slot) |*slot| {
            eraseSnapshot(slot);
            if (slot.phase == .prepared) slot.phase.prepared.data.deinit();
        }
        self.slot = null;
    }

    fn eraseSnapshot(slot: *const Slot) void {
        if (slot.phase == .read_ready) {
            if (slot.phase.read_ready) |batch| batch.destroy();
        }
    }

    fn revoke(slot: *Slot) void {
        eraseSnapshot(slot);
        switch (slot.phase) {
            .pending, .approved => slot.phase = if (slot.read_count != 0) .read_denied else .{ .rejected = .EPERM },
            .read_authorized, .receiving, .read_ready => slot.phase = .read_denied,
            .staging => slot.phase = .revoked,
            .prepared => |*prepared| {
                prepared.data.deinit();
                slot.phase = .revoked;
            },
            // Provider admission is the irreversible boundary. A later
            // focus change cannot pretend an already published offer failed.
            .publishing, .outcome, .rejected, .revoked => {},
            .inventory_pending, .inventory_ready => slot.phase = .read_denied,
            .inventory_fetching => slot.phase.inventory_fetching = true,
            .read_denied => {},
        }
    }

    fn retire(self: *Broker, slot: *Slot) void {
        if (slot.phase == .publishing or slot.phase == .inventory_fetching) {
            // The provider still owns its data. Hold the global slot until
            // its matching result arrives, but never acknowledge a dead VT.
            slot.retired = true;
        } else {
            self.clear();
        }
    }

    /// Drive a directly serviced broker with a representable selection.
    pub fn setFocus(self: *Broker, owner: ?u64, now: u64) void {
        // zig-audit: acknowledge discard
        // reason: Synchronous callers service the next turn themselves. Only the UI schedules wakes.
        _ = self.updateFocus(owner, .{}, now);
    }

    /// Losing the exact eligible owner revokes work even if focus returns.
    /// Return whether the host needs to retire input and wake workers.
    pub fn updateFocus(self: *Broker, owner: ?u64, selections: Selections, now: u64) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const changed = self.focused != owner;
        if (!changed and std.meta.eql(self.selections, selections)) return false;
        const ordinary_changed = self.selections.clipboard != selections.clipboard;
        inline for (.{ Terminal.KittyLocation.clipboard, Terminal.KittyLocation.primary }) |location| {
            if (changed or selections.get(location) != .ready) {
                self.grants.set(location, null);
                self.pastes.set(location, null);
            }
        }
        self.focused = owner;
        self.selections = selections;
        if ((changed or ordinary_changed) and self.osc52 != null) self.osc52 = 0;
        if (self.slot) |*slot| {
            if (!changed and selections.get(slot.ticket.location) == .ready and now < slot.expires_ns) return false;
            revoke(slot);
            return true;
        }
        return changed or ordinary_changed;
    }

    /// A newer selection revokes only matching uncommitted work.
    pub fn supersede(self: *Broker, location: Terminal.KittyLocation) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.grants.set(location, null);
        self.pastes.set(location, null);
        if (location == .clipboard and self.osc52 != null) self.osc52 = 0;
        if (self.slot) |*slot| {
            if (slot.ticket.location != location) return false;
            revoke(slot);
            return true;
        }
        return location == .clipboard;
    }

    /// Copied current focus fact, for main-thread reconciliation.
    pub fn focusedOwner(self: *Broker) ?u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.focused;
    }

    /// Exact copied wake fact for one worker. No allocation or VT borrow.
    pub fn noticeFor(self: *Broker, owner: u64) ?Notice {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const slot = if (self.slot) |*value| value else return null;
        if (slot.ticket.owner != owner or slot.retired) return null;
        return switch (slot.phase) {
            .pending => .{ .prompt = slot.prompt() },
            .prepared => .{ .prepared = slot.ticket },
            .inventory_pending => .{ .inventory = slot.ticket },
            .read_authorized => .{ .read = slot.ticket },
            else => null,
        };
    }

    /// Exact worker deadline; idle sibling workers need not poll for it.
    pub fn deadlineFor(self: *Broker, owner: u64) ?u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const slot = if (self.slot) |*value| value else return null;
        if (slot.ticket.owner != owner or slot.retired) return null;
        return switch (slot.phase) {
            .pending, .approved, .staging, .prepared, .inventory_pending, .inventory_ready, .read_authorized, .receiving, .read_ready => slot.expires_ns,
            .inventory_fetching => |revoked| if (revoked) null else slot.expires_ns,
            else => null,
        };
    }

    /// Before stop/join, prevent a new publication for this owner. The
    /// worker still owns staging until it has retired its actual bytes.
    pub fn revokeOwner(self: *Broker, owner: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.focused == owner) {
            self.grants = .initFill(null);
            self.pastes = .initFill(null);
            self.focused = null;
        }
        if (self.slot) |*slot| if (slot.ticket.owner == owner) revoke(slot);
    }

    /// Borrow no VT data: return a small copied prompt to the main owner.
    pub fn prompt(self: *Broker, now: u64) ?Prompt {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // Only the scheduled worker expires its slot. Read-only UI
        // queries must not remove the worker's pending deadline.
        const slot = if (self.slot) |*value| value else return null;
        if (slot.phase != .pending or now >= slot.expires_ns) return null;
        return slot.prompt();
    }

    /// Decide the exact pending request. A stale decision cannot
    /// authorize a later request even if its pane index has been reused.
    pub fn decide(self: *Broker, ticket: Ticket, decision: Decision, now: u64) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const slot = if (self.slot) |*value| value else return false;
        if (!std.meta.eql(ticket, slot.ticket) or slot.phase != .pending or self.focused != ticket.owner or now >= slot.expires_ns) return false;
        switch (decision) {
            .deny => {
                revoke(slot);
                return true;
            },
            .once => {},
            .timed => {
                if (slot.digest == null) return false;
                slot.authority = .{ .timed = ticket };
            },
        }
        slot.phase = if (slot.read_count != 0) .read_authorized else .approved;
        slot.expires_ns = now +| deadline_ns;
        return true;
    }

    /// Return the next absolute wake deadline to the host scheduler.
    pub fn deadline(self: *Broker) ?u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const slot = if (self.slot) |*value| value else return null;
        return switch (slot.phase) {
            .pending, .approved, .staging, .prepared, .inventory_pending, .inventory_ready, .read_authorized, .receiving, .read_ready => slot.expires_ns,
            .inventory_fetching => |revoked| if (revoked) null else slot.expires_ns,
            else => null,
        };
    }

    /// Transfer permission once. The display keeps the exact offer and
    /// receives outside this lock. A stale completion has no authority.
    pub fn takeRead(self: *Broker, ticket: Ticket, now: u64) ?ReadAdmission {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const slot = if (self.slot) |*value| value else return null;
        if (slot.phase != .read_authorized or !std.meta.eql(slot.ticket, ticket) or
            self.focused != ticket.owner or now >= slot.expires_ns) return null;
        slot.phase = .receiving;
        // The first timed read still needs the actual approval release.
        const initial = slot.authority == .timed and std.meta.eql(slot.authority.timed, ticket);
        return .{ .requested = self.requested, .authority = if (initial) .gesture else slot.authority };
    }

    /// Check a pending pipe against authority before servicing readiness.
    pub fn receiving(self: *Broker, ticket: Ticket, now: u64) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const slot = if (self.slot) |*value| value else return false;
        return slot.phase == .receiving and std.meta.eql(slot.ticket, ticket) and
            self.focused == ticket.owner and now < slot.expires_ns;
    }

    /// Consume the caller's allocation on every path, including a stale
    /// completion. Only an exact complete result survives reply pressure.
    pub fn recordRead(self: *Broker, ticket: Ticket, result: ?*Batch, now: u64) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.slot == null or self.slot.?.phase != .receiving or !std.meta.eql(self.slot.?.ticket, ticket)) {
            if (result) |batch| batch.destroy();
            return false;
        }
        const slot = &self.slot.?;
        if (self.focused != ticket.owner or now >= slot.expires_ns) {
            slot.phase = .read_denied;
            if (result) |batch| batch.destroy();
            return true;
        }
        if (result) |batch| {
            if (batch.budget != &self.read_budget or !std.meta.eql(batch.ticket, ticket) or batch.count != slot.read_count or
                !std.mem.eql(u8, batch.requested.bytes[0..batch.requested.len], self.requested.bytes[0..self.requested.len]))
            {
                batch.destroy();
                slot.phase = .{ .read_ready = null };
                return true;
            }
        }
        slot.phase = .{ .read_ready = result };
        return true;
    }

    /// Main-thread admission of one exact focused metadata-only query.
    /// Provider access is outside the lock and cannot borrow VT.
    pub fn takeInventory(self: *Broker, ticket: Ticket, now: u64) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const slot = if (self.slot) |*value| value else return false;
        if (!std.meta.eql(ticket, slot.ticket) or self.focused != ticket.owner or slot.phase != .inventory_pending or now >= slot.expires_ns) return false;
        slot.phase = .{ .inventory_fetching = false };
        return true;
    }

    /// Retain one complete snapshot or opening failure. A superseded,
    /// expired, retired or wrong-owner result cannot reach the child.
    pub fn recordInventory(self: *Broker, ticket: Ticket, result: InventoryResult, now: u64) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const slot = if (self.slot) |*value| value else return false;
        if (!std.meta.eql(ticket, slot.ticket) or slot.phase != .inventory_fetching) return false;
        if (slot.retired) {
            self.clear();
        } else if (slot.phase.inventory_fetching or self.focused != ticket.owner or now >= slot.expires_ns) {
            slot.phase = .read_denied;
        } else {
            slot.phase = .{ .inventory_ready = result };
        }
        return true;
    }

    /// Main-thread admission of the exact prepared offer. Call the provider
    /// synchronously after this move, outside the lock; do not yield to a
    /// different focus/permission event between admission and publication.
    pub fn takePublication(self: *Broker, ticket: Ticket, now: u64) ?Publication {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const slot = if (self.slot) |*value| value else return null;
        if (!std.meta.eql(ticket, slot.ticket) or self.focused != ticket.owner or slot.phase != .prepared or now >= slot.expires_ns) return null;
        const prepared = slot.phase.prepared;
        slot.phase = .{ .publishing = prepared.end };
        return .{ .completion = .{ .ticket = ticket, .end = prepared.end }, .data = prepared.data };
    }

    /// Record one provider outcome. Reply-pressure retries serialize only
    /// this status and can never take the publication or invoke it again.
    pub fn recordOutcome(self: *Broker, completion: Completion, status: Terminal.KittyWriteStatus) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const slot = if (self.slot) |*value| value else return false;
        if (!std.meta.eql(completion.ticket, slot.ticket) or slot.phase != .publishing or slot.phase.publishing != completion.end) return false;
        if (slot.retired) {
            self.clear();
        } else {
            slot.phase = .{ .outcome = .{ .end = completion.end, .status = status } };
        }
        return true;
    }

    /// Call only after the exact worker has stopped and its VT is retired.
    /// A new pane cannot inherit the retired worker's grant.
    pub fn retireOwner(self: *Broker, owner: u64) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.focused == owner) {
            self.grants = .initFill(null);
            self.pastes = .initFill(null);
            self.focused = null;
        }
        if (self.slot) |*slot| if (slot.ticket.owner == owner) self.retire(slot);
    }

    /// Reserve the latest gesture per selection. A queued or rejected input
    /// cannot authorize a read until its worker commits the notification.
    pub fn reservePaste(self: *Broker, owner: u64, mode: u64, location: Terminal.KittyLocation, password: *const [32]u8, now: u64) ?Paste {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.paste_events or !self.payload_reads or self.focused != owner or self.selections.get(location) != .ready) return null;
        var digest: Digest = undefined;
        std.crypto.hash.sha2.Sha256.hash(password, &digest, .{});
        const event: Paste = .{ .owner = owner, .mode = mode, .location = location, .digest = digest, .expires_ns = now +| 5 * std.time.ns_per_s };
        self.pastes.set(location, .{ .event = event });
        return event;
    }

    /// Retire only this unsubmitted notification. A newer reservation or
    /// an already delivered event cannot be cancelled by a stale caller.
    pub fn cancelPaste(self: *Broker, event: Paste) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const stored = self.pastes.getPtr(event.location);
        if (stored.*) |pending| {
            if (!pending.delivered and std.meta.eql(event, pending.event)) stored.* = null;
        }
    }

    /// Check before input and arm only once the complete notification
    /// has entered the ordered PTY queue.
    pub fn pasteDelivery(self: *Broker, event: Paste, now: u64, stage: enum { check, commit }) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const stored = self.pastes.getPtr(event.location);
        const pending = if (stored.*) |*value| value else return false;
        if (pending.delivered or !std.meta.eql(event, pending.event) or now >= event.expires_ns) return false;
        if (stage == .commit) pending.delivered = true;
        return true;
    }

    // Take the prior grant even on a mismatch. A different payload request
    // must start over. Include the raw route, credentials and ordered MIME
    // list without copying any credential bytes into prompts or notices.
    fn matchReadGrant(self: *Broker, raw: []const u8, password_digest: ?Digest, mode: ?u64, now: u64) void {
        const slot = &self.slot.?;
        const ticket = slot.ticket;
        const prior = self.grants.get(ticket.location);
        self.grants.set(ticket.location, null);
        const password = password_digest orelse return;
        if (self.pastes.get(ticket.location)) |pending| {
            const event = pending.event;
            if (pending.delivered and event.owner == ticket.owner and event.mode == mode and now < event.expires_ns and
                std.crypto.timing_safe.eql(Digest, password, event.digest))
            {
                // Spend before any provider call. Neither failure nor
                // successful reply commitment restores a paste password.
                self.pastes.set(ticket.location, null);
                slot.authority = .{ .paste = event.digest };
                slot.phase = .read_authorized;
                return;
            }
        }
        var digest: Digest = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        slot.digest = digest;
        const grant = prior orelse return;
        if (ticket.owner != grant.origin.owner or ticket.epoch != grant.origin.epoch or now >= grant.expires_ns) return;
        if (!std.crypto.timing_safe.eql(Digest, digest, grant.digest)) return;
        slot.phase = .read_authorized;
        slot.expires_ns = grant.expires_ns;
        slot.authority = .{ .timed = grant.origin };
    }

    // Return a grant only after successful reply admission, keeping the original deadline.
    fn commitRead(self: *Broker, slot: *const Slot) void {
        if (slot.authority != .timed) return;
        self.grants.set(slot.ticket.location, .{
            .origin = slot.authority.timed,
            .digest = slot.digest.?,
            .expires_ns = slot.expires_ns,
        });
    }

    /// Sole worker services the selected clipboard head or active revocation.
    /// Unselected requests retain the default policy. No provider/GUI
    /// wait occurs in this turn; the broker retains at most one transaction.
    pub fn service(self: *Broker, terminal: *Terminal, now: u64) Terminal.KittyReadReplyError!Service {
        return self.serviceInto(terminal, now, null);
    }

    /// A free outbox may accept a whole immutable response. Revocation
    /// remains possible until the worker takes exclusive ownership.
    pub fn serviceInto(self: *Broker, terminal: *Terminal, now: u64, destination: ?*?*Batch) Terminal.KittyReadReplyError!Service {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const owner = terminal.observation().occurrenceIdentity();
        const epoch = terminal.resetSequence();
        if (self.slot) |*slot| {
            if (slot.ticket.owner == owner and !slot.retired) {
                if (slot.ticket.epoch != epoch) {
                    // RIS retains unstarted heads. Revoke permission and
                    // finish the original refusal even if admission blocks
                    // again. Never prompt twice for this same occurrence.
                    if (terminal.consequenceHead()) |head| {
                        if (head.id() == slot.ticket.start) {
                            revoke(slot);
                            if (slot.phase == .rejected) {
                                try terminal.rejectKittyClipboardWrite(head.id(), slot.phase.rejected);
                            } else {
                                try terminal.replyKittyClipboardRead(head.id(), .denied);
                            }
                            self.retire(slot);
                            return .progressed;
                        }
                    }
                    self.retire(slot);
                } else if (now >= slot.expires_ns) {
                    revoke(slot);
                }
            }
        }

        if (self.slot) |*slot| {
            if (slot.ticket.owner == owner and !slot.retired) {
                switch (slot.phase) {
                    .revoked => {
                        const aborted = try terminal.abortKittyClipboardWrite(.EPERM);
                        std.debug.assert(aborted);
                        self.clear();
                        return .progressed;
                    },
                    .rejected => |failure| {
                        try terminal.rejectKittyClipboardWrite(slot.ticket.start, failure);
                        self.clear();
                        return .progressed;
                    },
                    .pending, .prepared, .publishing => return .waiting,
                    .approved => {
                        terminal.beginKittyClipboardWrite(slot.ticket.start, slot.ticket.location) catch |failure| switch (failure) {
                            error.OutOfMemory => {
                                // A blocked EIO must never retry the approved allocation.
                                slot.phase = .{ .rejected = .EIO };
                                try terminal.rejectKittyClipboardWrite(slot.ticket.start, .EIO);
                                self.clear();
                                return .progressed;
                            },
                            else => return failure,
                        };
                        slot.phase = .staging;
                        return .progressed;
                    },
                    .outcome => |result| {
                        try terminal.acknowledgeKittyClipboardWrite(result.end, result.status);
                        self.clear();
                        return .progressed;
                    },
                    .inventory_pending, .inventory_fetching, .read_authorized, .receiving => return .waiting,
                    .read_ready => |result| {
                        if (result) |batch| {
                            if (slot.stream_required or batch.used > Terminal.kitty_snapshot_limit) {
                                const out = destination orelse return .waiting;
                                if (out.* != null) return .waiting;
                                batch.stream = try terminal.takeKittyClipboardStream(slot.ticket.start, slot.ticket.location, batch.representations());
                                self.commitRead(slot);
                                out.* = batch;
                                self.slot = null;
                                return .progressed;
                            }
                            try terminal.replyKittyClipboardPayload(slot.ticket.start, slot.ticket.location, batch.representations());
                            self.commitRead(slot);
                        } else try terminal.replyKittyClipboardRead(slot.ticket.start, .busy);
                        self.clear();
                        return .progressed;
                    },
                    .read_denied => {
                        try terminal.replyKittyClipboardRead(slot.ticket.start, .denied);
                        self.clear();
                        return .progressed;
                    },
                    .inventory_ready => |*result| {
                        switch (result.*) {
                            .available => |*inventory| {
                                var names: [Inventory.max_names][]const u8 = undefined;
                                try terminal.replyKittyClipboardInventory(slot.ticket.start, slot.ticket.location, inventory.names(&names));
                            },
                            .unavailable => try terminal.replyKittyClipboardRead(slot.ticket.start, .unavailable),
                            .busy => try terminal.replyKittyClipboardRead(slot.ticket.start, .busy),
                        }
                        self.clear();
                        return .progressed;
                    },
                    .staging => {},
                }
            }
        }

        const head = terminal.consequenceHead() orelse return .unhandled;
        if (head != .clipboard or head.clipboard.protocol != .kitty_5522) return .unhandled;
        const id = head.id();
        var read_scratch: Terminal.KittyReadScratch = undefined;
        if (try terminal.inspectKittyClipboardRead(id, &read_scratch)) |read| {
            // The period is a separate prompt-free metadata operation.
            // Validate the entire list before exposing even a prompt.
            var requested: Inventory = .{};
            if (!std.mem.eql(u8, read.mime_types, ".")) {
                if (!self.payload_reads or
                    std.mem.trim(u8, read.mime_types, " \t\r\n\x0b\x0c").len != read.mime_types.len) return .unhandled;
                var types = read.names();
                while (types.next()) |name| {
                    if (isProviderMetadata(name)) return .unhandled;
                    var prior = std.mem.tokenizeScalar(u8, requested.bytes[0..requested.len], '\n');
                    while (prior.next()) |previous| if (std.mem.eql(u8, previous, name)) return .unhandled;
                    requested.append(name) catch return .unhandled;
                }
            }
            const state = self.selections.get(read.location);
            if (self.focused != owner or state == .unknown) {
                try terminal.replyKittyClipboardRead(id, .denied);
            } else if (state == .unavailable) {
                try terminal.replyKittyClipboardRead(id, .unavailable);
            } else if (state == .oversized or self.slot != null) {
                try terminal.replyKittyClipboardRead(id, .busy);
            } else {
                self.slot = .{
                    .ticket = .{ .owner = owner, .epoch = epoch, .start = id, .location = read.location },
                    .expires_ns = now +| deadline_ns,
                    .phase = if (requested.count != 0) .pending else .inventory_pending,
                    .read_count = requested.count,
                    .stream_required = requested.count != 0 and !read.fitsSnapshot(),
                };
                if (requested.count != 0) {
                    self.requested = requested;
                    self.matchReadGrant(head.clipboard.payload, read.password_digest, terminal.pasteEventGeneration(), now);
                }
                return .waiting;
            }
            return .progressed;
        }
        if (try terminal.inspectKittyClipboardWrite(id)) |location| {
            if (self.slot) |*slot| {
                if (slot.ticket.owner == owner and slot.phase == .staging) {
                    // A replacement start cannot inherit consent. Reject it
                    // and retire the previous staging in the same VT action.
                    try terminal.rejectKittyClipboardWrite(id, .EBUSY);
                    self.clear();
                    return .progressed;
                }
            }
            const state = self.selections.get(location);
            const refusal: ?Terminal.KittyWriteFailure = if (self.focused != owner or state == .unknown or state == .oversized)
                .EPERM
            else if (state == .unavailable)
                .ENOSYS
            else if (self.slot != null)
                .EBUSY
            else
                null;
            if (refusal) |failure| {
                try terminal.rejectKittyClipboardWrite(id, failure);
                return .progressed;
            }
            self.grants.set(location, null);
            self.slot = .{
                .ticket = .{ .owner = owner, .epoch = epoch, .start = id, .location = location },
                .expires_ns = now +| deadline_ns,
                .phase = .pending,
            };
            return .waiting;
        }
        if (self.slot) |*slot| {
            if (slot.ticket.owner == owner and slot.phase == .staging) {
                const progress = terminal.stageKittyClipboardWrite(id) catch |failure| switch (failure) {
                    error.InvalidClipboardResponse => {
                        // A recognized malformed replacement start belongs
                        // to the refusal lane, not the old admitted writer.
                        try terminal.declineKittyClipboard(id);
                        self.clear();
                        return .progressed;
                    },
                    else => return failure,
                };
                switch (progress) {
                    .staged => return .progressed,
                    .ready => {
                        slot.phase = .{ .prepared = .{ .end = id, .data = try terminal.takeKittyClipboardWrite(id) } };
                        return .waiting;
                    },
                    .aborted, .ignored => {
                        self.clear();
                        return .progressed;
                    },
                }
            }
        }
        return .unhandled;
    }
};

const start_packet = "\x1b]5522;type=write:id=route\x07";
const data_packet = "\x1b]5522;type=wdata:mime=dGV4dC9wbGFpbg==;AAEC/w==\x07";
const alias_packet = "\x1b]5522;type=walias:mime=dGV4dC9wbGFpbg==;dGV4dC9odG1s\x07";
const end_packet = "\x1b]5522;type=wdata\x07";

fn feed(terminal: *Terminal, bytes: []const u8) !void {
    try std.testing.expect((try terminal.feed(bytes)).stateChanged());
}

fn prepare(broker: *Broker, terminal: *Terminal, location: Terminal.KittyLocation, now: u64) !Ticket {
    const owner = terminal.observation().occurrenceIdentity();
    // zig-audit: acknowledge discard
    // reason: Direct proof callers service subsequent turns without a host wake.
    _ = broker.updateFocus(owner, .{ .primary = .ready }, now);
    try feed(terminal, if (location == .primary) "\x1b]5522;type=write:loc=primary:id=route\x07" else start_packet);
    try std.testing.expectEqual(Service.waiting, try broker.service(terminal, now));
    const ticket = broker.prompt(now).?.ticket;
    try std.testing.expectEqual(owner, ticket.owner);
    try std.testing.expectEqual(location, ticket.location);
    try std.testing.expect(broker.decide(ticket, .once, now));
    try std.testing.expectEqual(Service.progressed, try broker.service(terminal, now));
    try feed(terminal, data_packet ++ alias_packet ++ end_packet);
    try std.testing.expectEqual(Service.progressed, try broker.service(terminal, now));
    try std.testing.expectEqual(Service.progressed, try broker.service(terminal, now));
    try std.testing.expectEqual(Service.waiting, try broker.service(terminal, now));
    return ticket;
}

test "clipboard broker moves one complete offer and retries acknowledgement without replaying publication" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    for (std.enums.values(Terminal.KittyLocation)) |location| for (std.enums.values(Terminal.KittyWriteStatus)) |status| {
        var broker = Broker.init(threaded.io());
        defer broker.deinit();
        var terminal = try Terminal.init(a, 3, 8);
        defer terminal.deinit();
        const ticket = try prepare(&broker, &terminal, location, 1);
        const end = terminal.consequenceHead().?.id();
        try std.testing.expectEqualStrings("", terminal.replyBytes());
        // The main owner may take the exact publication only once.
        try std.testing.expect(!broker.recordOutcome(.{ .ticket = ticket, .end = end }, status));
        var publication = broker.takePublication(ticket, 2).?;
        defer publication.data.deinit();
        const view = publication.data.view();
        try std.testing.expectEqual(location, view.location);
        try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 255 }, view.get("text/plain").?);
        try std.testing.expectEqual(view.get("text/plain").?.ptr, view.get("text/html").?.ptr);
        try std.testing.expectEqual(end, publication.completion.end);
        try std.testing.expect(broker.takePublication(ticket, 2) == null);
        try std.testing.expectError(error.InvalidClipboardResponse, terminal.takeKittyClipboardWrite(end));
        try std.testing.expectError(error.ReplyRequired, terminal.consumeConsequence(end));
        // Retain actual earlier replies, exactly one byte short of admission
        // of this provider status. The final acknowledgement is atomic.
        while (terminal.replyBytes().len < 65536) {
            const before = terminal.replyBytes().len;
            const summary = try terminal.feed("\x1b[5n");
            try std.testing.expect(!summary.titleChanged());
            try std.testing.expectEqual(before + 4, terminal.replyBytes().len);
        }
        var expected: [128]u8 = undefined;
        const reply = try std.fmt.bufPrint(&expected, "\x1b]5522;type=write:status={s}:id=route\x1b\\", .{@tagName(status)});
        try terminal.consumeReplyBytes(reply.len - 1);
        const prefix = try a.dupe(u8, terminal.replyBytes());
        defer a.free(prefix);
        const revision = terminal.semanticSequence();
        const content = terminal.contentSequence();
        try std.testing.expect(!broker.recordOutcome(.{ .ticket = ticket, .end = end + 1 }, status));
        for (std.enums.values(Terminal.KittyWriteStatus)) |other| {
            var wrong = ticket;
            wrong.owner +%= 1;
            try std.testing.expect(!broker.recordOutcome(.{ .ticket = wrong, .end = end }, other));
            wrong = ticket;
            wrong.epoch +%= 1;
            try std.testing.expect(!broker.recordOutcome(.{ .ticket = wrong, .end = end }, other));
            wrong = ticket;
            wrong.start +%= 1;
            try std.testing.expect(!broker.recordOutcome(.{ .ticket = wrong, .end = end }, other));
            wrong = ticket;
            wrong.location = if (location == .primary) .clipboard else .primary;
            try std.testing.expect(!broker.recordOutcome(.{ .ticket = wrong, .end = end }, other));
        }
        try std.testing.expect(broker.recordOutcome(publication.completion, status));
        for (std.enums.values(Terminal.KittyWriteStatus)) |other|
            try std.testing.expect(!broker.recordOutcome(publication.completion, other));
        try std.testing.expectError(error.ReplyLimit, broker.service(&terminal, 3));
        try std.testing.expectEqual(end, terminal.consequenceHead().?.id());
        try std.testing.expectEqual(revision, terminal.semanticSequence());
        try std.testing.expectEqual(content, terminal.contentSequence());
        try std.testing.expectEqualStrings(prefix, terminal.replyBytes());
        try std.testing.expect(broker.takePublication(ticket, 3) == null);
        // Focus loss and expiry after admission cannot falsify its outcome.
        broker.setFocus(null, 4);
        try std.testing.expect(broker.supersede(location));
        try std.testing.expectError(error.ReplyLimit, broker.service(&terminal, 1 + deadline_ns));
        try std.testing.expectEqualStrings(prefix, terminal.replyBytes());
        try std.testing.expectEqual(revision, terminal.semanticSequence());
        try terminal.consumeReplyBytes(1);
        try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 1 + deadline_ns));
        try std.testing.expectEqual(@as(usize, 65536), terminal.replyBytes().len);
        try std.testing.expectEqualStrings(prefix[1..], terminal.replyBytes()[0 .. prefix.len - 1]);
        try std.testing.expectEqualStrings(reply, terminal.replyBytes()[prefix.len - 1 ..]);
        try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
        try std.testing.expect(broker.slot == null);
        try std.testing.expectEqual(Service.unhandled, try broker.service(&terminal, 1 + deadline_ns));
        try std.testing.expect(!broker.recordOutcome(publication.completion, status));
        try std.testing.expectEqual(view.get("text/plain").?.ptr, view.get("text/html").?.ptr);
        try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 255 }, view.get("text/html").?);
    };
}

test "clipboard broker never restarts an approved write after blocked allocation refusal" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const Block = enum { allocation, full, full_reset };
    for (0..2) |offset| for (std.enums.values(Block)) |block| {
        const full = block != .allocation;
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var terminal = try Terminal.init(failing.allocator(), 3, 8);
        defer terminal.deinit();
        var broker = Broker.init(threaded.io());
        defer broker.deinit();
        broker.setFocus(terminal.observation().occurrenceIdentity(), 0);
        try feed(&terminal, start_packet ++ data_packet ++ end_packet ++ start_packet);
        try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 0));
        const ticket = broker.prompt(0).?.ticket;
        try std.testing.expect(broker.decide(ticket, .once, 0));
        if (full) while (terminal.replyBytes().len < 65536) {
            try std.testing.expect(!(try terminal.feed("\x1b[5n")).titleChanged());
        };
        // Fail either the owner or its route. The refusal itself also blocks.
        failing.fail_index = failing.alloc_index + offset;
        failing.resize_fail_index = failing.resize_index;
        const blocked = if (full) error.ReplyLimit else error.OutOfMemory;
        try std.testing.expectError(blocked, broker.service(&terminal, 1));
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(ticket.start, terminal.consequenceHead().?.id());
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        if (full) {
            if (block == .full_reset) terminal.hardReset();
            try std.testing.expectError(error.ReplyLimit, broker.service(&terminal, 2));
            try terminal.consumeReplyBytes(terminal.replyBytes().len);
        }
        try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 2));
        try std.testing.expectEqualStrings("\x1b]5522;type=write:status=EIO:id=route\x1b\\", terminal.replyBytes());
        for (0..2) |_| {
            try std.testing.expectEqual(Service.unhandled, try broker.service(&terminal, 3));
            try terminal.declineKittyClipboard(terminal.consequenceHead().?.id());
        }
        try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 4));
        try std.testing.expect(broker.prompt(4).?.ticket.start != ticket.start);
        try std.testing.expect(!broker.decide(ticket, .once, 4));
    };
}

test "clipboard broker reset cannot reopen a write start behind reply pressure" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    for ([_]?Decision{ null, .once, .deny }) |decision| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var terminal = try Terminal.init(failing.allocator(), 3, 8);
        defer terminal.deinit();
        var broker = Broker.init(threaded.io());
        defer broker.deinit();
        broker.setFocus(terminal.observation().occurrenceIdentity(), 0);
        try feed(&terminal, start_packet ++ start_packet);
        try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 0));
        const ticket = broker.prompt(0).?.ticket;
        if (decision) |value| try std.testing.expect(broker.decide(ticket, value, 0));
        failing.fail_index = failing.alloc_index;
        failing.resize_fail_index = failing.resize_index;
        if (decision == .deny) try std.testing.expectError(error.OutOfMemory, broker.service(&terminal, 1));
        terminal.hardReset();
        try std.testing.expectError(error.OutOfMemory, broker.service(&terminal, 2));
        try std.testing.expect(broker.prompt(2) == null);
        try std.testing.expectEqual(ticket.start, terminal.consequenceHead().?.id());
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 3));
        try std.testing.expectEqualStrings("\x1b]5522;type=write:status=EPERM:id=route\x1b\\", terminal.replyBytes());
        try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 4));
        const next = broker.prompt(4).?.ticket;
        try std.testing.expect(next.start != ticket.start and next.epoch != ticket.epoch);
        try std.testing.expect(!broker.decide(ticket, .once, 4));
    }
}

test "clipboard broker denies background and unsupported primary writes and never reuses revoked consent" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var broker = Broker.init(threaded.io());
    defer broker.deinit();
    var first = try Terminal.init(std.testing.allocator, 3, 8);
    defer first.deinit();
    var second = try Terminal.init(std.testing.allocator, 3, 8);
    defer second.deinit();
    const a = first.observation().occurrenceIdentity();
    const b = second.observation().occurrenceIdentity();
    broker.setFocus(a, 0);
    try feed(&second, start_packet);
    try std.testing.expectEqual(Service.progressed, try broker.service(&second, 0));
    try std.testing.expectEqualStrings("\x1b]5522;type=write:status=EPERM:id=route\x1b\\", second.replyBytes());
    try second.consumeReplyBytes(second.replyBytes().len);
    try feed(&first, "\x1b]5522;type=write:loc=primary:id=p\x07");
    try std.testing.expectEqual(Service.progressed, try broker.service(&first, 0));
    try std.testing.expectEqualStrings("\x1b]5522;type=write:status=ENOSYS:id=p\x1b\\", first.replyBytes());
    try first.consumeReplyBytes(first.replyBytes().len);
    try feed(&first, start_packet);
    try std.testing.expectEqual(Service.waiting, try broker.service(&first, 0));
    const original = broker.prompt(0).?.ticket;
    try std.testing.expect(!broker.decide(.{ .owner = b, .epoch = original.epoch, .start = original.start, .location = original.location }, .once, 0));
    try std.testing.expect(broker.decide(original, .once, 0));
    try std.testing.expectEqual(Service.progressed, try broker.service(&first, 0));
    try feed(&first, data_packet);
    try std.testing.expectEqual(Service.progressed, try broker.service(&first, 0));
    // The process-wide budget cannot be reused before the old staging retires.
    broker.setFocus(b, 1);
    try feed(&second, start_packet);
    try std.testing.expectEqual(Service.progressed, try broker.service(&second, 1));
    try std.testing.expectEqualStrings("\x1b]5522;type=write:status=EBUSY:id=route\x1b\\", second.replyBytes());
    broker.setFocus(a, 2);
    try std.testing.expect(!broker.decide(original, .once, 2));
    try std.testing.expectEqual(Service.progressed, try broker.service(&first, 2));
    try std.testing.expectEqualStrings("\x1b]5522;type=write:status=EPERM:id=route\x1b\\", first.replyBytes());
    try first.consumeReplyBytes(first.replyBytes().len);
    try feed(&first, end_packet);
    // The default unassociated-continuation lane may retire this stale end.
    try std.testing.expectEqual(Service.unhandled, try broker.service(&first, 2));
    try first.declineKittyClipboard(first.consequenceHead().?.id());
    try std.testing.expectEqualStrings("", first.replyBytes());
    try feed(&first, start_packet);
    try std.testing.expectEqual(Service.waiting, try broker.service(&first, 3));
    const fresh = broker.prompt(3).?.ticket;
    try std.testing.expect(fresh.start != original.start);
    try std.testing.expect(!broker.decide(original, .once, 3));
    try std.testing.expect(broker.decide(fresh, .deny, 3));
    try std.testing.expectEqual(Service.progressed, try broker.service(&first, 3));
}

test "clipboard broker expires pending and prepared writes before provider admission" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var broker = Broker.init(threaded.io());
    defer broker.deinit();
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    broker.setFocus(terminal.observation().occurrenceIdentity(), 0);
    try feed(&terminal, start_packet);
    try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 10));
    const prompt_value = broker.prompt(10).?;
    try std.testing.expectEqual(@as(?u64, 10 + deadline_ns), broker.deadline());
    try std.testing.expect(!broker.decide(prompt_value.ticket, .once, prompt_value.expires_ns));
    try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, prompt_value.expires_ns));
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    const now = 2 * deadline_ns;
    const ticket = try prepare(&broker, &terminal, .clipboard, now);
    try std.testing.expect(broker.takePublication(ticket, now + deadline_ns) == null);
    try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, now + deadline_ns));
    try std.testing.expectEqualStrings("\x1b]5522;type=write:status=EPERM:id=route\x1b\\", terminal.replyBytes());
    try std.testing.expect(broker.deadline() == null);
    try std.testing.expectError(error.InvalidClipboardResponse, terminal.takeKittyClipboardWrite(terminal.consequenceHead().?.id()));
    try terminal.declineKittyClipboard(terminal.consequenceHead().?.id());
}

test "clipboard broker preserves a single provider outcome across focus expiry and retirement orders" {
    const Event = enum { focus_loss, expiry, completion, retire };
    const Finish = enum { retry, reset, stop };
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    for (std.enums.values(Terminal.KittyLocation)) |location| for (std.enums.values(Terminal.KittyWriteStatus)) |status| for (std.enums.values(Finish)) |finish| for (0..24) |order| {
        var failing = std.testing.FailingAllocator.init(a, .{});
        var terminal = try Terminal.init(failing.allocator(), 3, 8);
        var live = true;
        defer if (live) terminal.deinit();
        var broker = Broker.init(threaded.io());
        defer broker.deinit();
        const ticket = try prepare(&broker, &terminal, location, 1);
        var offer = broker.takePublication(ticket, 2).?;
        defer offer.data.deinit();
        const original = offer.data.view().get("text/plain").?.ptr;
        failing.fail_index = failing.alloc_index;
        failing.resize_fail_index = failing.resize_index;
        var now: u64 = 2;
        var retired = false;
        var completed = false;
        // Each of the 24 orders represents the observable serialized
        // transitions under the broker lock, not a timing-based stress test.
        var pending = [_]Event{ .focus_loss, .expiry, .completion, .retire };
        var code = order;
        for (0..pending.len) |i| {
            const count = pending.len - i;
            const index = code % count;
            code /= count;
            const event = pending[index];
            pending[index] = pending[count - 1];
            switch (event) {
                .focus_loss => broker.setFocus(null, now),
                .expiry => now = 1 + deadline_ns,
                .completion => {
                    try std.testing.expect(broker.recordOutcome(offer.completion, status));
                    try std.testing.expect(!broker.recordOutcome(offer.completion, if (status == .EIO) .DONE else .EIO));
                    completed = true;
                },
                .retire => switch (finish) {
                    .retry => try std.testing.expect(broker.supersede(location)),
                    .reset => {
                        terminal.hardReset();
                        retired = true;
                    },
                    .stop => {
                        broker.revokeOwner(ticket.owner);
                        try std.testing.expectEqualStrings("", terminal.replyBytes());
                        terminal.deinit();
                        live = false;
                        broker.retireOwner(ticket.owner);
                        retired = true;
                    },
                },
            }
            try std.testing.expect(broker.takePublication(ticket, now) == null);
            if (!retired) {
                const before = terminal.semanticSequence();
                const content = terminal.contentSequence();
                if (completed) {
                    try std.testing.expectError(error.OutOfMemory, broker.service(&terminal, now));
                    try std.testing.expect(failing.has_induced_failure);
                    try std.testing.expectEqual(status, broker.slot.?.phase.outcome.status);
                } else try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, now));
                try std.testing.expectEqual(before, terminal.semanticSequence());
                try std.testing.expectEqual(content, terminal.contentSequence());
            } else if (finish == .reset) try std.testing.expectEqual(Service.unhandled, try broker.service(&terminal, now));
            try std.testing.expectEqual(retired and completed, broker.slot == null);
            if (retired and !completed) try std.testing.expect(broker.slot.?.retired);
            if (live) {
                try std.testing.expectEqualStrings("", terminal.replyBytes());
                try std.testing.expectEqual(offer.completion.end, terminal.consequenceHead().?.id());
            }
            try std.testing.expectEqual(original, offer.data.view().get("text/html").?.ptr);
            try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 255 }, offer.data.view().get("text/html").?);
        }
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        if (!retired) {
            try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, now));
            var expected: [128]u8 = undefined;
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "\x1b]5522;type=write:status={s}:id=route\x1b\\", .{@tagName(status)}), terminal.replyBytes());
            try std.testing.expect(terminal.consequenceHead() == null);
        } else if (finish == .reset) {
            try terminal.declineKittyClipboard(terminal.consequenceHead().?.id());
            try std.testing.expectEqualStrings("", terminal.replyBytes());
        }
        try std.testing.expect(broker.slot == null);
        try std.testing.expect(!broker.recordOutcome(offer.completion, status));
        // An unrelated successor can neither inherit approval nor accept an
        // old completion. Its fresh occurrence acquires the released slot.
        var successor = try Terminal.init(a, 3, 8);
        defer successor.deinit();
        try std.testing.expect(broker.updateFocus(successor.observation().occurrenceIdentity(), .{ .primary = .ready }, now));
        try feed(&successor, if (location == .primary) "\x1b]5522;type=write:loc=primary:id=next\x07" else "\x1b]5522;type=write:id=next\x07");
        try std.testing.expectEqual(Service.waiting, try broker.service(&successor, now));
        const fresh = broker.prompt(now).?.ticket;
        try std.testing.expect(fresh.owner != ticket.owner);
        try std.testing.expect(!broker.decide(ticket, .once, now));
        try std.testing.expect(!broker.recordOutcome(offer.completion, status));
        try std.testing.expect(broker.decide(fresh, .deny, now));
        try std.testing.expectEqual(Service.progressed, try broker.service(&successor, now));
        try std.testing.expectEqualStrings("\x1b]5522;type=write:status=EPERM:id=next\x1b\\", successor.replyBytes());
        try std.testing.expect(broker.slot == null);
        try std.testing.expectEqual(original, offer.data.view().get("text/html").?.ptr);
        try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 255 }, offer.data.view().get("text/html").?);
    };
}

test "clipboard broker reset and retired provider outcomes cannot authorize a successor" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var broker = Broker.init(threaded.io());
    defer broker.deinit();
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    const ticket = try prepare(&broker, &terminal, .clipboard, 1);
    terminal.hardReset();
    try std.testing.expectEqual(Service.unhandled, try broker.service(&terminal, 2));
    try std.testing.expect(broker.takePublication(ticket, 2) == null);
    try terminal.declineKittyClipboard(terminal.consequenceHead().?.id());
    const fresh = try prepare(&broker, &terminal, .clipboard, 3);
    try std.testing.expect(fresh.epoch != ticket.epoch);
    var publication = broker.takePublication(fresh, 4).?;
    defer publication.data.deinit();
    broker.retireOwner(fresh.owner);
    try std.testing.expect(broker.recordOutcome(publication.completion, .EIO));
    try std.testing.expect(!broker.recordOutcome(publication.completion, .DONE));
    try std.testing.expectEqualStrings("", terminal.replyBytes());
    // Simulate the already stopped worker's actual VT retirement.
    terminal.hardReset();
    try std.testing.expectError(error.InvalidClipboardResponse, terminal.acknowledgeKittyClipboardWrite(publication.completion.end, .DONE));
    try terminal.declineKittyClipboard(terminal.consequenceHead().?.id());
    const successor = try prepare(&broker, &terminal, .clipboard, 5);
    try std.testing.expect(!broker.decide(fresh, .once, 5));
    try std.testing.expect(broker.takePublication(fresh, 5) == null);
    var next = broker.takePublication(successor, 5).?;
    defer next.data.deinit();
    try std.testing.expect(broker.recordOutcome(next.completion, .EIO));
    try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 5));
    try std.testing.expectEqualStrings("\x1b]5522;type=write:status=EIO:id=route\x1b\\", terminal.replyBytes());
}

test "clipboard owner deadline survives expired main queries and unrelated worker turns" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var broker = Broker.init(threaded.io());
    defer broker.deinit();
    var owner = try Terminal.init(std.testing.allocator, 3, 8);
    defer owner.deinit();
    var sibling = try Terminal.init(std.testing.allocator, 3, 8);
    defer sibling.deinit();
    const identity = owner.observation().occurrenceIdentity();
    broker.setFocus(identity, 1);
    try feed(&owner, start_packet);
    try std.testing.expectEqual(Service.waiting, try broker.service(&owner, 1));
    const prompt_value = broker.prompt(1).?;
    const deadline = prompt_value.expires_ns;
    try std.testing.expectEqual(@as(?u64, deadline), broker.deadlineFor(identity));
    try std.testing.expect(broker.deadlineFor(sibling.observation().occurrenceIdentity()) == null);
    try std.testing.expect(broker.prompt(deadline) == null);
    try std.testing.expect(!broker.decide(prompt_value.ticket, .once, deadline));
    try std.testing.expectEqual(Service.unhandled, try broker.service(&sibling, deadline));
    try std.testing.expectEqual(@as(?u64, deadline), broker.deadlineFor(identity));
    try std.testing.expectEqual(Service.progressed, try broker.service(&owner, deadline));
    try std.testing.expectEqualStrings("\x1b]5522;type=write:status=EPERM:id=route\x1b\\", owner.replyBytes());
    try std.testing.expect(broker.deadlineFor(identity) == null);
}

test "clipboard supersession revokes prepared data without changing focus or replaying a provider" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    for (std.enums.values(Terminal.KittyLocation)) |location| for ([_]bool{ false, true }) |take_first| {
        var failing = std.testing.FailingAllocator.init(a, .{});
        var broker = Broker.init(threaded.io());
        defer broker.deinit();
        var terminal = try Terminal.init(failing.allocator(), 3, 8);
        defer terminal.deinit();
        const ticket = try prepare(&broker, &terminal, location, 1);
        const end = terminal.consequenceHead().?.id();
        const other: Terminal.KittyLocation = if (location == .clipboard) .primary else .clipboard;
        const prepared = &broker.slot.?.phase.prepared.data;
        var owned_bytes = prepared.bytes.capacity + prepared.entries.capacity * @sizeOf(@TypeOf(prepared.entries.items[0]));
        for (prepared.entries.items) |entry| owned_bytes += entry.name.len;
        const original = prepared.view().get("text/plain").?.ptr;
        const before_free = failing.freed_bytes;
        try std.testing.expect(!broker.supersede(other));
        try std.testing.expectEqual(before_free, failing.freed_bytes);
        try std.testing.expectEqualDeep(ticket, broker.noticeFor(ticket.owner).?.prepared);
        var publication = if (take_first) broker.takePublication(ticket, 2).? else null;
        defer if (publication) |*offer| offer.data.deinit();
        try std.testing.expect(broker.supersede(location));
        try std.testing.expectEqual(@as(?u64, ticket.owner), broker.focusedOwner());
        try std.testing.expectEqual(before_free + if (take_first) @as(usize, 0) else owned_bytes, failing.freed_bytes);
        try std.testing.expect(broker.takePublication(ticket, 2) == null);
        try std.testing.expect(broker.noticeFor(ticket.owner) == null);
        if (publication) |*offer| {
            try std.testing.expectEqual(original, offer.data.view().get("text/html").?.ptr);
            try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 255 }, offer.data.view().get("text/html").?);
            try std.testing.expect(broker.recordOutcome(offer.completion, .DONE));
        } else {
            try std.testing.expect(!broker.recordOutcome(.{ .ticket = ticket, .end = end }, .DONE));
        }
        const before = terminal.semanticSequence();
        const content = terminal.contentSequence();
        failing.fail_index = failing.alloc_index;
        failing.resize_fail_index = failing.resize_index;
        try std.testing.expectError(error.OutOfMemory, broker.service(&terminal, 2));
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(before, terminal.semanticSequence());
        try std.testing.expectEqual(content, terminal.contentSequence());
        try std.testing.expectEqual(end, terminal.consequenceHead().?.id());
        try std.testing.expectEqualStrings("", terminal.replyBytes());
        try std.testing.expect(!broker.recordOutcome(.{ .ticket = ticket, .end = end }, .EIO));
        try std.testing.expect(broker.takePublication(ticket, 2) == null);
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 3));
        try std.testing.expectEqualStrings(if (take_first) "\x1b]5522;type=write:status=DONE:id=route\x1b\\" else "\x1b]5522;type=write:status=EPERM:id=route\x1b\\", terminal.replyBytes());
        try std.testing.expect(broker.slot == null);
        if (!take_first) {
            try terminal.declineKittyClipboard(terminal.consequenceHead().?.id());
        }
        try std.testing.expect(terminal.consequenceHead() == null);
        try terminal.consumeReplyBytes(terminal.replyBytes().len);
        const fresh = try prepare(&broker, &terminal, location, 4);
        try std.testing.expect(fresh.start != ticket.start);
        try std.testing.expect(!broker.decide(ticket, .once, 4));
        try std.testing.expect(!broker.recordOutcome(.{ .ticket = ticket, .end = end }, .DONE));
        var next = broker.takePublication(fresh, 4).?;
        defer next.data.deinit();
        try std.testing.expect(broker.recordOutcome(next.completion, .DONE));
        try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 5));
        try std.testing.expectEqualStrings("\x1b]5522;type=write:status=DONE:id=route\x1b\\", terminal.replyBytes());
        try std.testing.expect(broker.takePublication(fresh, 5) == null);
    };
}

const inventory_packet = "\x1b]5522;type=read:id=list;Lg==\x07";
const inventory_reply = "\x1b]5522;type=read:status=OK:id=list\x1b\\\x1b]5522;type=read:status=DATA:id=list:mime=Lg==;dGV4dC9wbGFpbgo=\x1b\\\x1b]5522;type=read:status=DONE:id=list\x1b\\";

fn requestInventory(broker: *Broker, terminal: *Terminal, now: u64) !Ticket {
    try feed(terminal, inventory_packet);
    try std.testing.expectEqual(Service.waiting, try broker.service(terminal, now));
    try std.testing.expect(broker.prompt(now) == null);
    const notice = broker.noticeFor(terminal.observation().occurrenceIdentity()) orelse return error.TestUnexpectedResult;
    try std.testing.expect(notice == .inventory);
    return notice.inventory;
}

test "clipboard inventory is focused exact period only and shares the one admission slot" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    var broker = Broker.init(threaded.io());
    defer broker.deinit();
    var terminal = try Terminal.init(a, 3, 8);
    defer terminal.deinit();
    var sibling = try Terminal.init(a, 3, 8);
    defer sibling.deinit();
    const owner = terminal.observation().occurrenceIdentity();
    broker.setFocus(owner, 0);
    try feed(&sibling, inventory_packet);
    try std.testing.expectEqual(Service.progressed, try broker.service(&sibling, 0));
    try std.testing.expectEqualStrings("\x1b]5522;type=read:status=EPERM:id=list\x1b\\", sibling.replyBytes());
    try std.testing.expect(broker.noticeFor(sibling.observation().occurrenceIdentity()) == null);
    try feed(&terminal, "\x1b]5522;type=read:loc=primary:id=p;Lg==\x07");
    try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 0));
    try std.testing.expectEqualStrings("\x1b]5522;type=read:status=ENOSYS:id=p\x1b\\", terminal.replyBytes());
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    for ([_][]const u8{ "dGV4dC9wbGFpbg==", "LiB0ZXh0L3BsYWlu", "IC4g" }) |payload| {
        var bytes: [96]u8 = undefined;
        try feed(&terminal, try std.fmt.bufPrint(&bytes, "\x1b]5522;type=read;{s}\x07", .{payload}));
        try std.testing.expectEqual(Service.unhandled, try broker.service(&terminal, 0));
        try terminal.declineKittyClipboard(terminal.consequenceHead().?.id());
    }
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    try feed(&terminal, start_packet);
    try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 1));
    const writer = broker.prompt(1).?.ticket;
    try std.testing.expect(broker.decide(writer, .once, 1));
    try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 1));
    try feed(&terminal, inventory_packet);
    try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 1));
    try std.testing.expectEqualStrings("\x1b]5522;type=read:status=EBUSY:id=list\x1b\\", terminal.replyBytes());
    try std.testing.expect(broker.noticeFor(owner) == null);
    try std.testing.expect(broker.supersede(.clipboard));
    try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 2));
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    const ticket = try requestInventory(&broker, &terminal, 3);
    try std.testing.expect(!broker.takeInventory(.{ .owner = owner, .epoch = ticket.epoch, .start = ticket.start + 1, .location = ticket.location }, 3));
    try std.testing.expect(broker.takeInventory(ticket, 3));
    try std.testing.expect(!broker.takeInventory(ticket, 3));
    var inventory: Inventory = .{};
    try inventory.append("text/plain");
    try std.testing.expect(broker.recordInventory(ticket, .{ .available = inventory }, 3));
    try std.testing.expect(!broker.recordInventory(ticket, .busy, 3));
    try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 3));
    try std.testing.expectEqualStrings(inventory_reply, terminal.replyBytes());
    try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
}

test "clipboard inventory pressure retries the snapshot without another provider call and revokes before admission" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    var broker = Broker.init(threaded.io());
    defer broker.deinit();
    var terminal = try Terminal.init(a, 3, 8);
    defer terminal.deinit();
    broker.setFocus(terminal.observation().occurrenceIdentity(), 0);
    const ticket = try requestInventory(&broker, &terminal, 1);
    try std.testing.expect(broker.takeInventory(ticket, 1));
    var inventory: Inventory = .{};
    try inventory.append("text/plain");
    try std.testing.expect(broker.recordInventory(ticket, .{ .available = inventory }, 1));
    while (terminal.replyBytes().len < 65532) {
        const before = terminal.replyBytes().len;
        const summary = try terminal.feed("\x1b[5n");
        try std.testing.expect(!summary.titleChanged());
        try std.testing.expectEqual(before + 4, terminal.replyBytes().len);
    }
    const prefix = try a.dupe(u8, terminal.replyBytes());
    defer a.free(prefix);
    try std.testing.expectError(error.ReplyLimit, broker.service(&terminal, 2));
    try std.testing.expectEqualStrings(prefix, terminal.replyBytes());
    try std.testing.expectEqual(ticket.start, terminal.consequenceHead().?.id());
    try std.testing.expect(!broker.takeInventory(ticket, 2));
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    try std.testing.expect(broker.supersede(.clipboard));
    try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 2));
    try std.testing.expectEqualStrings("\x1b]5522;type=read:status=EPERM:id=list\x1b\\", terminal.replyBytes());
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    const fresh = try requestInventory(&broker, &terminal, 3);
    try std.testing.expect(broker.takeInventory(fresh, 3));
    broker.setFocus(null, 4);
    try std.testing.expect(broker.recordInventory(fresh, .{ .available = inventory }, 4));
    try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 4));
    try std.testing.expectEqualStrings("\x1b]5522;type=read:status=EPERM:id=list\x1b\\", terminal.replyBytes());
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    broker.setFocus(fresh.owner, 5);
    const expired = try requestInventory(&broker, &terminal, 5);
    try std.testing.expect(!broker.takeInventory(expired, 5 + deadline_ns));
    try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 5 + deadline_ns));
    try std.testing.expectEqualStrings("\x1b]5522;type=read:status=EPERM:id=list\x1b\\", terminal.replyBytes());
}

test "clipboard inventory reset and dead owner retire outstanding provider results" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    var broker = Broker.init(threaded.io());
    defer broker.deinit();
    var terminal = try Terminal.init(a, 3, 8);
    defer terminal.deinit();
    const owner = terminal.observation().occurrenceIdentity();
    broker.setFocus(owner, 0);
    const ticket = try requestInventory(&broker, &terminal, 1);
    try std.testing.expect(broker.takeInventory(ticket, 1));
    broker.retireOwner(owner);
    try std.testing.expect(broker.recordInventory(ticket, .{ .available = .{} }, 2));
    try std.testing.expect(broker.noticeFor(owner) == null);
    try std.testing.expectEqualStrings("", terminal.replyBytes());
    try terminal.declineKittyClipboard(ticket.start);
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    broker.setFocus(owner, 3);
    const fresh = try requestInventory(&broker, &terminal, 3);
    try std.testing.expect(broker.takeInventory(fresh, 3));
    terminal.hardReset();
    // Reset leaves unstarted raw consequences retained, but no prior grant.
    try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 4));
    try std.testing.expectEqualStrings("\x1b]5522;type=read:status=EPERM:id=list\x1b\\", terminal.replyBytes());
    try std.testing.expect(broker.recordInventory(fresh, .{ .available = .{} }, 4));
    try std.testing.expect(broker.noticeFor(owner) == null);
    try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
}

test "clipboard in-flight inventory outcome cannot cross selection or owner revocation" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const Action = enum { keep, other, replace, refocus, expire, reset, retire };
    const Result = enum { available, unavailable, busy };
    const ready = Broker.Selections{ .primary = .ready };
    var inventory: Inventory = .{};
    try inventory.append("a");
    for (std.enums.values(Terminal.KittyLocation)) |location| for (std.enums.values(Action)) |action| for (std.enums.values(Result)) |result| {
        var broker = Broker.init(threaded.io());
        defer broker.deinit();
        var terminal = try Terminal.init(a, 3, 8);
        defer terminal.deinit();
        const owner = terminal.observation().occurrenceIdentity();
        const loc = if (location == .primary) ":loc=primary" else "";
        var packet: [128]u8 = undefined;
        try std.testing.expect(broker.updateFocus(owner, ready, 0));
        try feed(&terminal, try std.fmt.bufPrint(&packet, "\x1b]5522;type=read{s}:id=r;Lg==\x07", .{loc}));
        try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 1));
        const ticket = broker.noticeFor(owner).?.inventory;
        try std.testing.expect(broker.takeInventory(ticket, 1));
        try std.testing.expect(!broker.takeInventory(ticket, 1));
        var now: u64 = 2;
        switch (action) {
            .keep => {},
            .other => try std.testing.expect(!broker.supersede(if (location == .primary) .clipboard else .primary)),
            .replace => try std.testing.expect(broker.supersede(location)),
            .refocus => {
                try std.testing.expect(broker.updateFocus(null, ready, now));
                try std.testing.expect(broker.updateFocus(owner, ready, now));
            },
            .expire => now = broker.deadlineFor(owner).?,
            .reset => {
                terminal.hardReset();
                try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, now));
            },
            .retire => broker.retireOwner(owner),
        }
        try std.testing.expect(broker.recordInventory(ticket, switch (result) {
            .available => .{ .available = inventory },
            .unavailable => .unavailable,
            .busy => .busy,
        }, now));
        try std.testing.expect(!broker.recordInventory(ticket, .busy, now));
        if (action == .retire) {
            try std.testing.expectEqualStrings("", terminal.replyBytes());
        } else {
            if (action != .reset) try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, now));
            const allowed = action == .keep or action == .other;
            if (allowed and result == .available) {
                var expected: [256]u8 = undefined;
                try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "\x1b]5522;type=read:status=OK{s}:id=r\x1b\\\x1b]5522;type=read:status=DATA:id=r:mime=Lg==;YQo=\x1b\\\x1b]5522;type=read:status=DONE:id=r\x1b\\", .{loc}), terminal.replyBytes());
            } else {
                var expected: [128]u8 = undefined;
                const status = if (!allowed) "EPERM" else if (result == .unavailable) "ENOSYS" else "EBUSY";
                try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "\x1b]5522;type=read:status={s}:id=r\x1b\\", .{status}), terminal.replyBytes());
            }
            try std.testing.expect(terminal.consequenceHead() == null);
        }
        try std.testing.expect(broker.slot == null);
        try std.testing.expect(broker.noticeFor(owner) == null);
    };
}

test "clipboard inventory admits complete owned metadata or rejects without a partial name" {
    var value: Inventory = .{};
    var mime = "text/plain".*;
    try value.append(&mime);
    mime[0] = 'X';
    for ([_][]const u8{ ".", "", "bad\nmime", "a\x00b", "\xff" }) |name| {
        try std.testing.expectError(error.InvalidInventory, value.append(name));
    }
    try std.testing.expectEqualStrings("text/plain\n", value.bytes[0..value.len]);
    const rest: [Inventory.max_bytes - "text/plain\n".len - 1]u8 = @splat('x');
    try value.append(&rest);
    try std.testing.expectError(error.InvalidInventory, value.append("x"));
    try std.testing.expectEqual(Inventory.max_bytes, value.len);
    try std.testing.expectEqual(2, value.count);
}

test "oversized inventory reports busy only to its focused pane and grants no write authority" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    var broker = Broker.initFocusedWrites(threaded.io());
    defer broker.deinit();
    var terminal = try Terminal.init(a, 3, 8);
    defer terminal.deinit();
    const owner = terminal.observation().occurrenceIdentity();
    broker.setFocus(owner, 0);
    broker.setWriteTicket(15);
    try feed(&terminal, start_packet);
    try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 0));
    const ticket = broker.prompt(0).?.ticket;
    try std.testing.expect(broker.updateFocus(owner, .{ .clipboard = .oversized }, 1));
    try std.testing.expect(!broker.updateFocus(owner, .{ .clipboard = .oversized }, 2));
    try std.testing.expect(!broker.decide(ticket, .once, 2));
    try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 2));
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    broker.setWriteTicket(16);
    try std.testing.expectEqual(0, broker.writeTicket(owner).?);
    try feed(&terminal, inventory_packet ++ start_packet);
    for (0..2) |_| try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 3));
    try std.testing.expectEqualStrings("\x1b]5522;type=read:status=EBUSY:id=list\x1b\\\x1b]5522;type=write:status=EPERM:id=route\x1b\\", terminal.replyBytes());
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    try std.testing.expect(broker.noticeFor(owner) == null);
    broker.setFocus(null, 4);
    try feed(&terminal, inventory_packet);
    try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 4));
    try std.testing.expectEqualStrings("\x1b]5522;type=read:status=EPERM:id=list\x1b\\", terminal.replyBytes());
    broker.setFocus(owner, 5);
    try std.testing.expectEqual(0, broker.writeTicket(owner).?);
    const next = try requestInventory(&broker, &terminal, 5);
    try std.testing.expect(broker.takeInventory(next, 5));
    try std.testing.expect(broker.recordInventory(next, .busy, 5));
    try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 5));
}

const payload_packet = "\x1b]5522;type=read:id=r;YQ==\x07";
const payload_denied = "\x1b]5522;type=read:status=EPERM:id=r\x1b\\";

fn approveRead(broker: *Broker, terminal: *Terminal, now: u64) !Ticket {
    try feed(terminal, payload_packet);
    try std.testing.expectEqual(Service.waiting, try broker.service(terminal, now));
    const request = broker.prompt(now).?;
    try std.testing.expectEqual(1, request.read_count);
    const ticket = request.ticket;
    try std.testing.expect(broker.takeRead(ticket, now) == null);
    try std.testing.expect(broker.decide(ticket, .once, now));
    try std.testing.expect(broker.noticeFor(ticket.owner).? == .read);
    const mime = broker.takeRead(ticket, now).?.requested;
    try std.testing.expectEqualStrings("a\n", mime.bytes[0..mime.len]);
    try std.testing.expect(broker.takeRead(ticket, now) == null);
    try std.testing.expect(broker.receiving(ticket, now));
    return ticket;
}

fn testBatch(budget: *ReadBudget, ticket: Ticket, data: []const u8) !*Batch {
    var requested: Inventory = .{};
    try requested.append("a");
    const batch = try Batch.create(std.testing.allocator, budget, ticket, requested, deadline_ns);
    errdefer batch.destroy();
    try batch.append(data);
    batch.finish();
    return batch;
}

test "Kitty read grows only for progress and retains exact aggregate capacity until retirement" {
    const a = std.testing.allocator;
    var budget: ReadBudget = .{};
    var requested: Inventory = .{};
    try requested.append("a");
    try requested.append("b");
    const ticket: Ticket = .{ .owner = 1, .epoch = 2, .start = 3, .location = .clipboard };
    const first = try Batch.create(a, &budget, ticket, requested, deadline_ns);
    defer first.destroy();
    const second = try Batch.create(a, &budget, ticket, requested, deadline_ns);
    var second_live = true;
    defer if (second_live) second.destroy();
    const third = try Batch.create(a, &budget, ticket, requested, deadline_ns);
    defer third.destroy();
    try std.testing.expectEqual(0, budget.retained());
    const quantum = 64 * 1024;
    const block: [quantum]u8 = @splat(0x9d);
    try first.append("abc");
    first.finish();
    try std.testing.expectEqual(quantum, budget.retained());
    for (0..Batch.limit / quantum - 1) |_| try first.append(&block);
    try first.append(block[0 .. quantum - 3]);
    try std.testing.expectEqual(Batch.limit, first.used);
    try std.testing.expectEqual(Batch.limit, budget.retained());
    try std.testing.expectError(error.ClipboardLimit, first.append(&.{1}));
    first.finish();
    const items = first.representations();
    try std.testing.expectEqualStrings("a", items[0].mime);
    try std.testing.expectEqualStrings("abc", items[0].bytes);
    try std.testing.expectEqualStrings("b", items[1].mime);
    try std.testing.expectEqual(Batch.limit - 3, items[1].bytes.len);
    for (0..Batch.limit / quantum - 1) |i| try std.testing.expectEqualSlices(u8, &block, items[1].bytes[i * quantum ..][0..quantum]);
    try std.testing.expectEqualSlices(u8, block[0 .. quantum - 3], items[1].bytes[items[1].bytes.len - (quantum - 3) ..]);
    for (0..Batch.limit / quantum) |_| try second.append(&block);
    try std.testing.expectEqual(ReadBudget.limit, budget.retained());
    try std.testing.expectError(error.ReadBudget, third.append("x"));
    try std.testing.expectEqual(0, third.data.len);
    try std.testing.expectEqual(0, third.used);
    try std.testing.expectEqual(ReadBudget.limit, budget.retained());
    second.destroy();
    second_live = false;
    try std.testing.expectEqual(Batch.limit, budget.retained());
    try third.append("x");
    try std.testing.expectEqual(Batch.limit + quantum, budget.retained());
    try std.testing.expectEqualStrings("abc", items[0].bytes);
}

test "Kitty read failed mapping growth preserves bytes and releases only the failed reservation" {
    const a = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(std.heap.page_allocator, .{});
    var budget: ReadBudget = .{ .pages = failing.allocator() };
    var requested: Inventory = .{};
    try requested.append("a");
    const ticket: Ticket = .{ .owner = 1, .epoch = 2, .start = 3, .location = .clipboard };
    const batch = try Batch.create(a, &budget, ticket, requested, deadline_ns);
    defer batch.destroy();
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, batch.append("first"));
    try std.testing.expectEqual(0, budget.retained());
    failing.fail_index = std.math.maxInt(usize);
    try batch.append("first");
    const before = batch.data.len;
    const block: [64 * 1024]u8 = @splat(0x52);
    failing.resize_fail_index = failing.resize_index;
    try std.testing.expectError(error.OutOfMemory, batch.append(&block));
    try std.testing.expectEqual(before, budget.retained());
    try std.testing.expectEqualStrings("first", batch.data[0..batch.used]);
    failing.resize_fail_index = std.math.maxInt(usize);
    try batch.append(&block);
    try std.testing.expectEqual(2 * before, budget.retained());
    batch.finish();
    const items = batch.representations();
    try std.testing.expectEqualStrings("first", items[0].bytes[0..5]);
    try std.testing.expectEqualSlices(u8, &block, items[0].bytes[5..]);
}

test "Kitty read consent is single use and revocable through final atomic admission" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    var broker = Broker.init(threaded.io());
    defer broker.deinit();
    broker.payload_reads = true;
    var terminal = try Terminal.init(a, 3, 8);
    defer terminal.deinit();
    const owner = terminal.observation().occurrenceIdentity();
    broker.setFocus(owner, 0);
    const Reason = enum { focus, replaced, reset, expired, retired };
    for ([_]Reason{ .focus, .replaced, .reset, .expired, .retired }) |reason| {
        const ticket = try approveRead(&broker, &terminal, 1);
        switch (reason) {
            .focus => broker.setFocus(null, 2),
            .replaced => {
                try std.testing.expect(broker.recordRead(ticket, try testBatch(&broker.read_budget, ticket, "private"), 2));
                try std.testing.expect(broker.supersede(.clipboard));
            },
            .reset => terminal.hardReset(),
            .expired => try std.testing.expect(!broker.receiving(ticket, 1 + deadline_ns)),
            .retired => broker.retireOwner(owner),
        }
        if (reason == .retired) {
            try std.testing.expectEqualStrings("", terminal.replyBytes());
            try terminal.declineKittyClipboard(ticket.start);
        } else try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, if (reason == .expired) 1 + deadline_ns else 2));
        try std.testing.expect(!broker.recordRead(ticket, try testBatch(&broker.read_budget, ticket, "stale"), 2));
        try std.testing.expectEqualStrings(payload_denied, terminal.replyBytes());
        try terminal.consumeReplyBytes(terminal.replyBytes().len);
        broker.setFocus(owner, 0);
    }
}

test "Kitty approved bytes stay immutable under pressure and retries never fetch twice" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    var broker = Broker.init(threaded.io());
    defer broker.deinit();
    broker.payload_reads = true;
    var terminal = try Terminal.init(a, 3, 8);
    defer terminal.deinit();
    broker.setFocus(terminal.observation().occurrenceIdentity(), 0);
    const ticket = try approveRead(&broker, &terminal, 1);
    var bytes = "safe".*;
    try std.testing.expect(broker.recordRead(ticket, try testBatch(&broker.read_budget, ticket, &bytes), 2));
    bytes[0] = 'X';
    while (terminal.replyBytes().len < 65532) {
        const before = terminal.replyBytes().len;
        const summary = try terminal.feed("\x1b[5n");
        try std.testing.expect(!summary.titleChanged());
        try std.testing.expectEqual(before + 4, terminal.replyBytes().len);
    }
    try std.testing.expectError(error.ReplyLimit, broker.service(&terminal, 2));
    try std.testing.expectEqual(65532, terminal.replyBytes().len);
    try std.testing.expect(broker.takeRead(ticket, 2) == null);
    try std.testing.expect(!broker.recordRead(ticket, try testBatch(&broker.read_budget, ticket, "changed"), 2));
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 3));
    try std.testing.expectEqualStrings("\x1b]5522;type=read:status=OK:id=r\x1b\\\x1b]5522;type=read:status=DATA:id=r:mime=YQ==;c2FmZQ==\x1b\\\x1b]5522;type=read:status=DONE:id=r\x1b\\", terminal.replyBytes());
}

test "Kitty read allocation failure preserves the request and revocation erases the snapshot" {
    const a = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(a, .{});
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    var broker = Broker.init(threaded.io());
    defer broker.deinit();
    broker.payload_reads = true;
    var terminal = try Terminal.init(failing.allocator(), 3, 8);
    defer terminal.deinit();
    broker.setFocus(terminal.observation().occurrenceIdentity(), 0);
    const ticket = try approveRead(&broker, &terminal, 1);
    try std.testing.expect(broker.recordRead(ticket, try testBatch(&broker.read_budget, ticket, "private"), 2));
    const sequence = terminal.semanticSequence();
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try std.testing.expectError(error.OutOfMemory, broker.service(&terminal, 2));
    try std.testing.expectEqualStrings("", terminal.replyBytes());
    try std.testing.expectEqual(sequence, terminal.semanticSequence());
    try std.testing.expectEqual(ticket.start, terminal.consequenceHead().?.id());
    try std.testing.expectEqualStrings("private", broker.slot.?.phase.read_ready.?.data[0..7]);
    terminal.hardReset();
    try std.testing.expectError(error.OutOfMemory, broker.service(&terminal, 3));
    try std.testing.expect(broker.slot.?.phase == .read_denied);
    try std.testing.expectEqualStrings("", terminal.replyBytes());
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 3));
    try std.testing.expectEqualStrings(payload_denied, terminal.replyBytes());
}

test "Kitty payload opt-in excludes duplicate types, surrounding whitespace and markers" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    var broker = Broker.init(threaded.io());
    defer broker.deinit();
    broker.payload_reads = true;
    var terminal = try Terminal.init(a, 3, 8);
    defer terminal.deinit();
    broker.setFocus(terminal.observation().occurrenceIdentity(), 0);
    inline for ([_][]const u8{ ";YSBh", ";LiBh", ";IGE=", ";YQk=", ";YXBwbGljYXRpb24veC1zZGwzLXNvdXJjZS1pZA==" }) |tail| {
        try feed(&terminal, "\x1b]5522;type=read:id=r" ++ tail ++ "\x07");
        try std.testing.expectEqual(Service.unhandled, try broker.service(&terminal, 1));
        try std.testing.expect(broker.prompt(1) == null);
        try terminal.declineKittyClipboard(terminal.consequenceHead().?.id());
        try std.testing.expectEqualStrings(payload_denied, terminal.replyBytes());
        try terminal.consumeReplyBytes(terminal.replyBytes().len);
    }
}

test "Kitty reads admit complete long MIME names up to the inventory byte and count limits" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const encoder = std.base64.standard.Encoder;
    const long: [Inventory.max_bytes]u8 = @splat('x');
    var many: [4 * (Inventory.max_names + 1)]u8 = undefined;
    for (0..Inventory.max_names + 1) |i| {
        const entry = try std.fmt.bufPrint(many[i * 4 ..], "{d:0>3} ", .{i});
        try std.testing.expectEqual(4, entry.len);
    }
    for ([_][]const u8{ long[0..256], long[0 .. long.len - 1], &long, many[0 .. many.len - 5], many[0 .. many.len - 1] }) |list| {
        var broker = Broker.init(threaded.io());
        defer broker.deinit();
        broker.payload_reads = true;
        var terminal = try Terminal.init(a, 3, 8);
        defer terminal.deinit();
        broker.setFocus(terminal.observation().occurrenceIdentity(), 0);
        var encoded: [encoder.calcSize(Inventory.max_bytes)]u8 = undefined;
        var packet: [encoded.len + 64]u8 = undefined;
        try feed(&terminal, try std.fmt.bufPrint(&packet, "\x1b]5522;type=read;{s}\x07", .{encoder.encode(&encoded, list)}));
        const count = std.mem.countScalar(u8, list, ' ') + 1;
        if (list.len + 1 > Inventory.max_bytes or count > Inventory.max_names) {
            try std.testing.expectEqual(Service.unhandled, try broker.service(&terminal, 1));
            try std.testing.expect(broker.prompt(1) == null);
            continue;
        }
        try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 1));
        const prompt_value = broker.prompt(1).?;
        try std.testing.expectEqual(count, prompt_value.read_count);
        try std.testing.expect(broker.decide(prompt_value.ticket, .once, 1));
        const requested = broker.takeRead(prompt_value.ticket, 1).?.requested;
        try std.testing.expectEqual(list.len + 1, requested.len);
        var names: [Inventory.max_names][]const u8 = undefined;
        var tokens = std.mem.tokenizeScalar(u8, list, ' ');
        for (requested.names(&names)) |name| try std.testing.expectEqualStrings(tokens.next().?, name);
        try std.testing.expect(tokens.next() == null);
    }
}

test "Kitty one consent covers exact ordered formats and discards incomplete or wrong batches" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    var broker = Broker.init(threaded.io());
    defer broker.deinit();
    broker.payload_reads = true;
    var terminal = try Terminal.init(a, 3, 8);
    defer terminal.deinit();
    const owner = terminal.observation().occurrenceIdentity();
    broker.setFocus(owner, 0);
    const Outcome = enum { partial, wrong, revoked, complete };
    for ([_]Outcome{ .partial, .wrong, .revoked, .complete }) |outcome| {
        try feed(&terminal, "\x1b]5522;type=read:id=r;YSBi\x07");
        try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 1));
        const prompt_value = broker.prompt(1).?;
        const ticket = prompt_value.ticket;
        try std.testing.expectEqual(2, prompt_value.read_count);
        try std.testing.expect(broker.takeRead(ticket, 1) == null);
        try std.testing.expect(broker.decide(ticket, .once, 1));
        const requested = broker.takeRead(ticket, 1).?.requested;
        try std.testing.expect(broker.takeRead(ticket, 1) == null);
        try std.testing.expectEqualStrings("a\nb\n", requested.bytes[0..requested.len]);
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        try std.testing.expectError(error.OutOfMemory, Batch.create(failing.allocator(), &broker.read_budget, ticket, requested, deadline_ns));
        const batch = try Batch.create(a, &broker.read_budget, ticket, requested, deadline_ns);
        try std.testing.expectEqualStrings("a", batch.current().?);
        try batch.append(&.{0});
        batch.finish();
        try std.testing.expectEqualStrings("b", batch.current().?);
        try batch.append(&.{255});
        if (outcome != .partial) batch.finish();
        if (outcome == .wrong) batch.requested.bytes[2] = 'c';
        if (outcome == .revoked) try std.testing.expect(broker.supersede(.clipboard));
        try std.testing.expectEqual(outcome != .revoked, broker.recordRead(ticket, batch, 2));
        try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 3));
        const expected: []const u8 = switch (outcome) {
            .partial, .wrong => "\x1b]5522;type=read:status=EBUSY:id=r\x1b\\",
            .revoked => payload_denied,
            .complete => "\x1b]5522;type=read:status=OK:id=r\x1b\\\x1b]5522;type=read:status=DATA:id=r:mime=YQ==;AA==\x1b\\\x1b]5522;type=read:status=DATA:id=r:mime=Yg==;/w==\x1b\\\x1b]5522;type=read:status=DONE:id=r\x1b\\",
        };
        try std.testing.expectEqualStrings(expected, terminal.replyBytes());
        try terminal.consumeReplyBytes(terminal.replyBytes().len);
    }
}

test "Kitty repeated routing overhead selects the worker stream and remains revocable" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    var broker = Broker.init(threaded.io());
    defer broker.deinit();
    broker.payload_reads = true;
    var terminal = try Terminal.init(a, 3, 8);
    defer terminal.deinit();
    broker.setFocus(terminal.observation().occurrenceIdentity(), 0);
    const routing: [8100]u8 = @splat('r');
    try feed(&terminal, "\x1b]5522;type=read:id=" ++ routing ++ ";YSBiIGM=\x07");
    try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 1));
    try std.testing.expect(broker.slot.?.stream_required);
    const ticket = broker.prompt(1).?.ticket;
    try std.testing.expect(broker.decide(ticket, .once, 1));
    const requested = broker.takeRead(ticket, 1).?.requested;
    const batch = try Batch.create(a, &broker.read_budget, ticket, requested, deadline_ns);
    for (0..3) |_| batch.finish();
    try std.testing.expect(broker.recordRead(ticket, batch, 2));
    try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 2));
    try std.testing.expectEqualStrings("", terminal.replyBytes());
    try std.testing.expect(broker.supersede(.clipboard));
    try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 3));
    try std.testing.expectEqualStrings("\x1b]5522;type=read:status=EPERM:id=" ++ routing ++ "\x1b\\", terminal.replyBytes());
}

test "Kitty approved payload crosses the routing cutoff under allocation pressure and retirement" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const route: [8192]u8 = @splat('R');
    const osc = "\x1b]5522;type=read";
    const first: [8193]u8 = @splat(0xff);
    const second: [4095]u8 = @splat(0);
    const full = @as([5461]u8, @splat('/')) ++ "w==";
    const last: [5460]u8 = @splat('A');
    const window = try a.create([Terminal.KittyReadStream.window]u8);
    defer a.destroy(window);
    @memset(window, 0);
    const Action = enum { commit, replace, reset, expire, stop, growth_failure };
    for (std.enums.values(Terminal.KittyLocation)) |location| {
        const loc = if (location == .primary) ":loc=primary" else "";
        // Two requested formats can occupy four independently padded DATA
        // packets at exactly 12 KiB. Include both sides of the conservative
        // snapshot estimate and the largest possible id for this request.
        const cutoff: usize = if (location == .primary) 8143 else 8145;
        const maximum = 8192 - "type=read:id=;YSBi".len - loc.len;
        for ([_]usize{ cutoff, cutoff + 1, maximum }) |length| {
            const id = route[0..length];
            const packet = try std.fmt.allocPrint(a, osc ++ "{s}:id={s};YSBi\x07", .{ loc, id });
            defer a.free(packet);
            const expected = try std.fmt.allocPrint(a, osc ++ ":status=OK{s}:id={s}\x1b\\" ++
                osc ++ ":status=DATA:id={s}:mime=YQ==;{s}\x1b\\" ++ osc ++ ":status=DATA:id={s}:mime=YQ==;{s}\x1b\\" ++
                osc ++ ":status=DATA:id={s}:mime=YQ==;/w==\x1b\\" ++ osc ++ ":status=DATA:id={s}:mime=Yg==;{s}\x1b\\" ++
                osc ++ ":status=DONE:id={s}\x1b\\", .{ loc, id, id, full, id, full, id, id, &last, id });
            defer a.free(expected);
            try std.testing.expectEqual(length == maximum, expected.len > window.len);
            for (std.enums.values(Action)) |action| {
                var failing = std.testing.FailingAllocator.init(a, .{});
                var pages = std.testing.FailingAllocator.init(std.heap.page_allocator, .{});
                var terminal = try Terminal.init(failing.allocator(), 3, 8);
                defer terminal.deinit();
                var broker = Broker.init(threaded.io());
                defer broker.deinit();
                broker.payload_reads = true;
                broker.read_budget.pages = pages.allocator();
                const owner = terminal.observation().occurrenceIdentity();
                try std.testing.expect(broker.updateFocus(owner, .{ .primary = .ready }, 0));
                try feed(&terminal, packet);
                try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 1));
                const ticket = broker.prompt(1).?.ticket;
                try std.testing.expectEqual(location, ticket.location);
                try std.testing.expectEqual(length > cutoff, broker.slot.?.stream_required);
                try std.testing.expect(broker.decide(ticket, .once, 1));
                const request = broker.takeRead(ticket, 1).?.requested;
                try std.testing.expectEqualStrings("a\nb\n", request.bytes[0..request.len]);
                const batch = try Batch.create(a, &broker.read_budget, ticket, request, deadline_ns);
                try batch.append(&first);
                batch.finish();
                if (action == .growth_failure) {
                    // The first format is complete when the second fails.
                    pages.resize_fail_index = pages.resize_index;
                    try std.testing.expectError(error.OutOfMemory, batch.append(window));
                    try std.testing.expectEqual(65536, broker.read_budget.retained());
                    batch.destroy();
                    try std.testing.expect(broker.recordRead(ticket, null, 2));
                } else {
                    try batch.append(&second);
                    batch.finish();
                    try std.testing.expect(broker.recordRead(ticket, batch, 2));
                }
                try std.testing.expect(!(try terminal.feed("\x1b[5n")).titleChanged());
                const before = terminal.semanticSequence();
                var out: ?*Batch = null;
                defer if (out) |owned| owned.destroy();
                failing.fail_index = failing.alloc_index;
                failing.resize_fail_index = failing.resize_index;
                const stream = length > cutoff and action != .growth_failure;
                if (stream) try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 2));
                try std.testing.expectError(if (stream) error.ReplyLimit else error.OutOfMemory, broker.serviceInto(&terminal, 2, &out));
                try std.testing.expectEqual(!stream, failing.has_induced_failure);
                try std.testing.expectEqualStrings("\x1b[0n", terminal.replyBytes());
                try std.testing.expectEqual(before, terminal.semanticSequence());
                try std.testing.expectEqual(ticket.start, terminal.consequenceHead().?.id());
                try std.testing.expect(out == null and broker.takeRead(ticket, 2) == null);
                try std.testing.expectEqual(if (action == .growth_failure) @as(usize, 0) else 65536, broker.read_budget.retained());
                try terminal.consumeReplyBytes(4);
                var now: u64 = 3;
                switch (action) {
                    .commit, .growth_failure => {},
                    .replace => try std.testing.expect(broker.supersede(location)),
                    .reset => terminal.hardReset(),
                    .expire => now = broker.deadlineFor(owner).?,
                    .stop => {
                        broker.retireOwner(owner);
                        try std.testing.expectEqual(0, broker.read_budget.retained());
                        try std.testing.expect(broker.slot == null and out == null);
                        try std.testing.expectEqualStrings("", terminal.replyBytes());
                        continue;
                    },
                }
                if (action != .commit) {
                    try std.testing.expectError(error.OutOfMemory, broker.serviceInto(&terminal, now, &out));
                    try std.testing.expectEqual(0, broker.read_budget.retained());
                    try std.testing.expect(out == null);
                    try std.testing.expectEqualStrings("", terminal.replyBytes());
                }
                // A detached transfer must succeed with allocation still disabled.
                if (!stream or action != .commit) {
                    failing.fail_index = std.math.maxInt(usize);
                    failing.resize_fail_index = std.math.maxInt(usize);
                }
                try std.testing.expectEqual(Service.progressed, try broker.serviceInto(&terminal, now, &out));
                try std.testing.expect(terminal.consequenceHead() == null and broker.slot == null);
                try std.testing.expect(!broker.recordRead(ticket, null, now));
                try std.testing.expectEqual(stream and action == .commit, out != null);
                if (action != .commit) {
                    const status = if (action == .growth_failure) "EBUSY" else "EPERM";
                    const refusal = try std.fmt.allocPrint(a, osc ++ ":status={s}:id={s}\x1b\\", .{ status, id });
                    defer a.free(refusal);
                    try std.testing.expectEqualStrings(refusal, terminal.replyBytes());
                } else {
                    broker.retireOwner(owner);
                    terminal.hardReset();
                    if (out) |owned| {
                        try std.testing.expectEqual(65536, broker.read_budget.retained());
                        try std.testing.expectEqualStrings("", terminal.replyBytes());
                        var offset: usize = 0;
                        while (owned.stream.remaining != 0) {
                            try std.testing.expectEqual(expected.len - offset, owned.stream.remaining);
                            const n = owned.stream.fill(window);
                            try std.testing.expectEqualStrings(expected[offset..][0..n], window[0..n]);
                            offset += n;
                        }
                        try std.testing.expectEqual(expected.len, offset);
                        owned.destroy();
                        out = null;
                    } else try std.testing.expectEqualStrings(expected, terminal.replyBytes());
                }
                try std.testing.expectEqual(0, broker.read_budget.retained());
            }
        }
    }
}

test "primary read permissions bind the selection through snapshot admission" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    var broker = Broker.initFocusedWrites(threaded.io());
    defer broker.deinit();
    broker.payload_reads = true;
    var terminal = try Terminal.init(a, 3, 8);
    defer terminal.deinit();
    const owner = terminal.observation().occurrenceIdentity();
    const read = "\x1b]5522;type=read:loc=primary:id=r;YQ==\x07";
    try std.testing.expect(broker.updateFocus(owner, .{}, 0));
    broker.setWriteTicket(7);
    try std.testing.expect(!broker.supersede(.primary));
    try std.testing.expectEqual(7, broker.writeTicket(owner).?);
    for ([_]Broker.Availability{ .unavailable, .unknown, .oversized }, [_][]const u8{ "ENOSYS", "EPERM", "EBUSY" }) |state, status| {
        try std.testing.expect(!broker.updateFocus(owner, .{ .primary = state }, 1));
        try feed(&terminal, read);
        try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 1));
        var buf: [96]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "\x1b]5522;type=read:status={s}:id=r\x1b\\", .{status}), terminal.replyBytes());
        try terminal.consumeReplyBytes(terminal.replyBytes().len);
        try std.testing.expect(broker.prompt(1) == null);
    }
    const ordinary = try approveRead(&broker, &terminal, 2);
    try std.testing.expect(!broker.supersede(.primary));
    try std.testing.expect(!broker.updateFocus(owner, .{ .primary = .ready }, 3));
    try std.testing.expect(broker.receiving(ordinary, 3));
    try std.testing.expect(broker.supersede(.clipboard));
    try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 3));
    try std.testing.expectEqualStrings(payload_denied, terminal.replyBytes());
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    for ([_]bool{ true, false }) |replace| {
        try feed(&terminal, read);
        try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 4));
        const ticket = broker.prompt(4).?.ticket;
        try std.testing.expectEqual(Terminal.KittyLocation.primary, ticket.location);
        var wrong = ticket;
        wrong.location = .clipboard;
        try std.testing.expect(!broker.decide(wrong, .once, 4));
        try std.testing.expect(broker.decide(ticket, .once, 4));
        try std.testing.expect(broker.takeRead(wrong, 4) == null);
        try std.testing.expect(broker.takeRead(ticket, 4) != null);
        try std.testing.expect(!broker.recordRead(wrong, try testBatch(&broker.read_budget, wrong, "leak"), 4));
        try std.testing.expect(broker.recordRead(ticket, try testBatch(&broker.read_budget, ticket, "x"), 4));
        try std.testing.expect(!broker.updateFocus(owner, .{ .clipboard = .oversized, .primary = .ready }, 5));
        try std.testing.expect(!broker.supersede(.clipboard));
        if (replace) try std.testing.expect(broker.supersede(.primary));
        try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 5));
        try std.testing.expectEqualStrings(if (replace) payload_denied else "\x1b]5522;type=read:status=OK:loc=primary:id=r\x1b\\\x1b]5522;type=read:status=DATA:id=r:mime=YQ==;eA==\x1b\\\x1b]5522;type=read:status=DONE:id=r\x1b\\", terminal.replyBytes());
        try terminal.consumeReplyBytes(terminal.replyBytes().len);
    }
}

test "primary write and alias publication cannot borrow ordinary consent" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    var broker = Broker.init(threaded.io());
    defer broker.deinit();
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    const owner = terminal.observation().occurrenceIdentity();
    try std.testing.expect(broker.updateFocus(owner, .{ .clipboard = .unavailable, .primary = .ready }, 0));
    try feed(&terminal, "\x1b]5522;type=write:loc=primary:id=p\x07" ++ data_packet ++ alias_packet ++ end_packet);
    try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 1));
    const ticket = broker.prompt(1).?.ticket;
    try std.testing.expectEqual(Terminal.KittyLocation.primary, ticket.location);
    var wrong = ticket;
    wrong.location = .clipboard;
    try std.testing.expect(!broker.decide(wrong, .once, 1));
    try std.testing.expect(broker.decide(ticket, .once, 1));
    for (0..3) |_| try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 1));
    try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 1));
    try std.testing.expect(!broker.supersede(.clipboard));
    try std.testing.expect(broker.takePublication(wrong, 2) == null);
    var publication = broker.takePublication(ticket, 2).?;
    defer publication.data.deinit();
    const view = publication.data.view();
    try std.testing.expectEqual(Terminal.KittyLocation.primary, view.location);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 255 }, view.get("text/html").?);
    try std.testing.expect(!broker.recordOutcome(.{ .ticket = wrong, .end = publication.completion.end }, .DONE));
    try std.testing.expect(broker.recordOutcome(publication.completion, .DONE));
    try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 3));
    try std.testing.expectEqualStrings("\x1b]5522;type=write:status=DONE:id=p\x1b\\", terminal.replyBytes());
}

const named_read = "\x1b]5522;type=read:id=r:name=QQ==:pw=c2VjcmV0;YQ==\x07";

test "Kitty timed consent requires a named payload and commits only after a successful read" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    var broker = Broker.init(threaded.io());
    defer broker.deinit();
    broker.payload_reads = true;
    var terminal = try Terminal.init(a, 3, 8);
    defer terminal.deinit();
    const owner = terminal.observation().occurrenceIdentity();
    broker.setFocus(owner, 0);
    for ([_][]const u8{ payload_packet, "\x1b]5522;type=read:pw=c2VjcmV0;YQ==\x07", "\x1b]5522;type=write:name=QQ==:pw=c2VjcmV0\x07" }) |packet| {
        try feed(&terminal, packet);
        try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 1));
        const prompt_value = broker.prompt(1).?;
        try std.testing.expect(!prompt_value.named_read);
        try std.testing.expect(!broker.decide(prompt_value.ticket, .timed, 1));
        try std.testing.expect(broker.decide(prompt_value.ticket, .deny, 1));
        try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 1));
        try terminal.consumeReplyBytes(terminal.replyBytes().len);
    }
    for ([_]Decision{ .once, .timed, .timed, .deny }, 0..) |decision, i| {
        try feed(&terminal, named_read);
        try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 2));
        const prompt_value = broker.prompt(2).?;
        try std.testing.expect(prompt_value.named_read);
        const ticket = prompt_value.ticket;
        try std.testing.expect(broker.decide(ticket, decision, 2));
        if (decision != .deny) {
            try std.testing.expect(broker.takeRead(ticket, 2).?.authority == .gesture);
            try std.testing.expect(broker.recordRead(ticket, if (i == 1) null else try testBatch(&broker.read_budget, ticket, "x"), 3));
            if (i == 2) try std.testing.expect(broker.supersede(.clipboard));
        }
        try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 3));
        try std.testing.expect(broker.grants.get(.clipboard) == null);
        try terminal.consumeReplyBytes(terminal.replyBytes().len);
    }
}

test "Kitty timed reads retain the original deadline and end on focus offer reset or retirement" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const Reason = enum { focus, offer, reset, retire, expiry, failure };
    for ([_]Reason{ .focus, .offer, .reset, .retire, .expiry, .failure }) |reason| {
        var broker = Broker.init(threaded.io());
        defer broker.deinit();
        broker.payload_reads = true;
        var terminal = try Terminal.init(a, 3, 8);
        defer terminal.deinit();
        const owner = terminal.observation().occurrenceIdentity();
        broker.setFocus(owner, 0);
        try feed(&terminal, named_read);
        try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 1));
        const origin = broker.prompt(1).?.ticket;
        try std.testing.expect(broker.decide(origin, .timed, 1));
        try std.testing.expect(broker.takeRead(origin, 1).?.authority == .gesture);
        try std.testing.expect(broker.recordRead(origin, try testBatch(&broker.read_budget, origin, "x"), 2));
        try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 2));
        try terminal.consumeReplyBytes(terminal.replyBytes().len);
        try std.testing.expect(!broker.supersede(.primary));
        try feed(&terminal, named_read);
        try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 10));
        try std.testing.expect(broker.prompt(10) == null);
        const repeat = broker.noticeFor(owner).?.read;
        try std.testing.expect(repeat.start != origin.start);
        try std.testing.expectEqualDeep(origin, broker.takeRead(repeat, 10).?.authority.timed);
        try std.testing.expectEqual(1 + deadline_ns, broker.deadlineFor(owner).?);
        try std.testing.expect(broker.recordRead(repeat, if (reason == .failure) null else try testBatch(&broker.read_budget, repeat, "x"), 11));
        try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 11));
        try terminal.consumeReplyBytes(terminal.replyBytes().len);
        switch (reason) {
            .focus => broker.setFocus(null, 12),
            .offer => try std.testing.expect(broker.supersede(.clipboard)),
            .reset => terminal.hardReset(),
            .retire => broker.retireOwner(owner),
            .expiry, .failure => {},
        }
        const now = if (reason == .expiry) 1 + deadline_ns else 13;
        broker.setFocus(owner, now);
        try feed(&terminal, named_read);
        try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, now));
        try std.testing.expect(broker.prompt(now) != null);
        try std.testing.expect(!broker.decide(origin, .timed, now));
    }
}

test "Kitty timed read cannot become reusable behind a full VT reply queue" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    var broker = Broker.init(threaded.io());
    defer broker.deinit();
    broker.payload_reads = true;
    var terminal = try Terminal.init(a, 3, 8);
    defer terminal.deinit();
    broker.setFocus(terminal.observation().occurrenceIdentity(), 0);
    try feed(&terminal, named_read);
    try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 1));
    const ticket = broker.prompt(1).?.ticket;
    try std.testing.expect(broker.decide(ticket, .timed, 1));
    try std.testing.expect(broker.takeRead(ticket, 1) != null);
    try std.testing.expect(broker.recordRead(ticket, try testBatch(&broker.read_budget, ticket, "private"), 2));
    while (terminal.replyBytes().len < 65532) {
        const summary = try terminal.feed("\x1b[5n");
        try std.testing.expect(!summary.titleChanged());
    }
    try std.testing.expectError(error.ReplyLimit, broker.service(&terminal, 3));
    try std.testing.expect(broker.grants.get(.clipboard) == null);
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 1 + deadline_ns));
    try std.testing.expectEqualStrings(payload_denied, terminal.replyBytes());
    try feed(&terminal, named_read);
    try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 2 + deadline_ns));
    try std.testing.expect(broker.prompt(2 + deadline_ns) != null);
}

const paste_secret = "0123456789abcdef0123456789abcdef";
const paste_metadata = ":id=r:pw=MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=:name=UGFzdGUgZXZlbnQ=";
const paste_request = "\x1b]5522;type=read" ++ paste_metadata ++ ";YQ==\x07";

test "Kitty paste password arms on complete delivery and is spent before a successful or failed receive" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    for ([_]bool{ false, true }) |success| {
        var broker = Broker.init(threaded.io());
        defer broker.deinit();
        var terminal = try Terminal.init(a, 3, 8);
        defer terminal.deinit();
        const owner = terminal.observation().occurrenceIdentity();
        broker.setFocus(owner, 0);
        terminal.setPasteEventConsumer(true);
        try feed(&terminal, "\x1b[?5522h");
        const mode = terminal.pasteEventGeneration().?;
        try std.testing.expect(broker.reservePaste(owner, mode, .clipboard, paste_secret, 0) == null);
        broker.payload_reads = true;
        broker.paste_events = true;
        const event = broker.reservePaste(owner, mode, .clipboard, paste_secret, 1).?;
        try std.testing.expect(broker.pasteDelivery(event, 2, .check));
        try feed(&terminal, paste_request);
        try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 2));
        try std.testing.expect(broker.decide(broker.prompt(2).?.ticket, .deny, 2));
        try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 2));
        try terminal.consumeReplyBytes(terminal.replyBytes().len);
        try std.testing.expect(broker.pasteDelivery(event, 3, .commit));
        try std.testing.expect(!broker.pasteDelivery(event, 3, .commit));
        try feed(&terminal, paste_request);
        try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 4));
        try std.testing.expect(broker.prompt(4) == null);
        const ticket = broker.noticeFor(owner).?.read;
        const admission = broker.takeRead(ticket, 4).?;
        try std.testing.expectEqualDeep(event.digest, admission.authority.paste);
        try std.testing.expect(broker.pastes.get(.clipboard) == null);
        try std.testing.expect(broker.recordRead(ticket, if (success) try testBatch(&broker.read_budget, ticket, "x") else null, 4));
        try std.testing.expectEqual(Service.progressed, try broker.service(&terminal, 4));
        try std.testing.expectEqualStrings(if (success) "\x1b]5522;type=read:status=OK:id=r\x1b\\\x1b]5522;type=read:status=DATA:id=r:mime=YQ==;eA==\x1b\\\x1b]5522;type=read:status=DONE:id=r\x1b\\" else "\x1b]5522;type=read:status=EBUSY:id=r\x1b\\", terminal.replyBytes());
        try std.testing.expect(broker.grants.get(.clipboard) == null);
        try feed(&terminal, paste_request);
        try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, 5));
        try std.testing.expect(broker.prompt(5) != null);
    }
}

test "Kitty paste permission cannot cross focus offer location mode reset or deadline" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const Change = enum { focus, retired, replaced, toggle, reset, expired, newer, other_location, unnamed, different_password, write };
    for (std.enums.values(Change)) |change| {
        var broker = Broker.init(threaded.io());
        defer broker.deinit();
        var terminal = try Terminal.init(a, 3, 8);
        defer terminal.deinit();
        const owner = terminal.observation().occurrenceIdentity();
        broker.payload_reads = true;
        broker.paste_events = true;
        try std.testing.expect(broker.updateFocus(owner, .{ .primary = .ready }, 0));
        terminal.setPasteEventConsumer(true);
        try feed(&terminal, "\x1b[?5522h");
        const mode = terminal.pasteEventGeneration().?;
        const event = broker.reservePaste(owner, mode, .clipboard, paste_secret, 0).?;
        try std.testing.expect(broker.pasteDelivery(event, 1, .commit));
        var now: u64 = 2;
        var request: []const u8 = paste_request;
        switch (change) {
            .focus, .retired => {
                if (change == .focus) broker.setFocus(null, now) else broker.retireOwner(owner);
                broker.setFocus(owner, now);
            },
            .replaced => try std.testing.expect(broker.supersede(.clipboard)),
            .toggle => try feed(&terminal, "\x1b[?5522l\x1b[?5522h"),
            .reset => {
                terminal.hardReset();
                try feed(&terminal, "\x1b[?5522h");
            },
            .expired => now = event.expires_ns,
            .newer => {
                const newer = broker.reservePaste(owner, mode, .clipboard, "fedcba9876543210fedcba9876543210", now).?;
                try std.testing.expect(broker.pasteDelivery(newer, now, .commit));
            },
            .other_location => request = "\x1b]5522;type=read:loc=primary" ++ paste_metadata ++ ";YQ==\x07",
            .unnamed => request = "\x1b]5522;type=read:pw=MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=;YQ==\x07",
            .different_password => request = "\x1b]5522;type=read:pw=Yg==:name=YQ==;YQ==\x07",
            .write => request = "\x1b]5522;type=write" ++ paste_metadata ++ "\x07",
        }
        try feed(&terminal, request);
        try std.testing.expectEqual(Service.waiting, try broker.service(&terminal, now));
        try std.testing.expect(broker.prompt(now) != null);
    }
}

test "Kitty failed notification submission retires only the exact unarmed reservation" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    var broker = Broker.init(threaded.io());
    defer broker.deinit();
    broker.payload_reads = true;
    broker.paste_events = true;
    try std.testing.expect(broker.updateFocus(1, .{ .primary = .ready }, 0));
    for (std.enums.values(Terminal.KittyLocation)) |location| {
        const opposite: Terminal.KittyLocation = if (location == .primary) .clipboard else .primary;
        const other = broker.reservePaste(1, 1, opposite, paste_secret, 1).?;
        const failed = broker.reservePaste(1, 1, location, paste_secret, 1).?;
        broker.cancelPaste(failed);
        try std.testing.expect(broker.pastes.get(location) == null);
        try std.testing.expect(!broker.pasteDelivery(failed, 2, .commit));
        try std.testing.expect(broker.pasteDelivery(other, 2, .check));
        const next = broker.reservePaste(1, 1, location, "fedcba9876543210fedcba9876543210", 2).?;
        broker.cancelPaste(failed);
        try std.testing.expect(broker.pasteDelivery(next, 2, .check));
        try std.testing.expect(broker.pasteDelivery(next, 2, .commit));
        broker.cancelPaste(next);
        try std.testing.expect(broker.pastes.get(location).?.delivered);
        try std.testing.expect(broker.pasteDelivery(other, 2, .commit));
    }
}
