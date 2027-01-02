//! App-local PTY/VT service, owned exclusively by the terminal worker.
//! No separate scheduler, ABI or second canonical terminal lives here.
const std = @import("std");
const pty = @import("howl_pty");
const vt = @import("howl_vt");
const Batch = @import("clipboard_broker.zig").Batch;

const write_queue_bytes = 64 * 1024;
/// Largest standalone pasted payload, allowing room for its VT delimiters.
pub const input_event_limit = write_queue_bytes - 12;
const read_buffer_bytes = 16 * 1024;
const read_calls_per_turn = 8;
const write_bytes_per_turn = 64 * 1024;
const write_calls_per_turn = 4;
const input_retry_ns: u64 = 100 * std.time.ns_per_ms;

/// Copied shell/program launch and canonical grid initialization.
pub const Launch = struct {
    shell: []const u8,
    command: ?[]const u8 = null,
    arguments: ?[]const []const u8 = null,
    cwd: ?[]const u8 = null,
    /// Optional caller-owned snapshot copied during construction, including brokered profile overrides.
    environment_map: ?*const std.process.Environ.Map = null,
    rows: u16,
    columns: u16,
    history_rows: u16 = 4096,
    term: []const u8 = "xterm-256color",
    colorterm: ?[]const u8 = "truecolor",
    color_defaults: vt.Terminal.ColorDefaults = .{},
    cursor_style: vt.Terminal.CursorStyle = .{ .shape = .block, .blink = true },
};

/// Exact VT encoding, PTY signal or bounded admission failures.
pub const InputError = vt.Terminal.InputError || pty.TermiosSignalError || error{ WriteQueueFull, ChildClosed };
/// Failure-safe VT/PTY geometry transaction failures.
pub const ResizeError = pty.ResizeError || vt.Terminal.ResizeError;
/// Exact failures of one bounded canonical service turn.
pub const ServiceError = pty.ReadError || pty.WriteError || pty.ObserveError ||
    vt.Terminal.FeedError || vt.Terminal.ClipboardReplyError ||
    vt.Terminal.ColorPreferenceReplyError || vt.Terminal.ContainerReplyError ||
    vt.Terminal.PointerShapeReplyError || error{WriteQueueFull};
/// Only the progress and deadlines consumed by the owning terminal worker.
pub const Service = struct {
    synchronized_output: vt.Terminal.SynchronizedOutputProgress = .{},
    /// Presentation phase advanced, even if canonical text revision did not.
    animation_changed: bool = false,
    stream_closed: bool,
    child_exit: ?pty.ChildExit,
    write_pending: bool,
    animation_wait_ms: ?u32,
    input_retry_wait_ms: ?u32,
};

const WriteQueue = struct {
    bytes: [write_queue_bytes]u8 = undefined,
    count: usize = 0,
    // At most one already encoded commit. It follows the fixed FIFO and
    // blocks later input/replies until retired, without enlarging idle panes.
    tail: vt.Terminal.EncodedInput = .{},
    tail_offset: usize = 0,
    // An admitted read owns the FIFO through the last encoded packet.
    stream: ?*Batch = null,

    fn remaining(self: *const WriteQueue) usize {
        return if (self.stream != null or self.tail.bytes.len != 0) 0 else self.bytes.len - self.count;
    }

    fn pending(self: *const WriteQueue) []const u8 {
        return if (self.count != 0) self.bytes[0..self.count] else self.tail.bytes[self.tail_offset..];
    }

    fn pendingCount(self: *const WriteQueue) usize {
        return self.count + self.tail.bytes.len - self.tail_offset + if (self.stream) |batch| batch.stream.remaining else 0;
    }

    fn clear(self: *WriteQueue) void {
        if (self.stream) |batch| batch.destroy();
        self.stream = null;
        self.count = 0;
        self.tail.deinit();
        self.tail_offset = 0;
    }

    fn adopt(self: *WriteQueue, encoded: *vt.Terminal.EncodedInput) void {
        std.debug.assert(self.tail.bytes.len == 0 and encoded.allocator != null);
        self.tail = encoded.*;
        encoded.* = .{};
    }
    fn append(self: *WriteQueue, bytes: []const u8) error{WriteQueueFull}!void {
        if (bytes.len > self.remaining()) return error.WriteQueueFull;
        @memcpy(self.bytes[self.count..][0..bytes.len], bytes);
        self.count += bytes.len;
    }
    fn consume(self: *WriteQueue, count: usize) void {
        std.debug.assert(count <= self.pending().len);
        if (self.count != 0) {
            std.mem.copyForwards(u8, self.bytes[0 .. self.count - count], self.bytes[count..self.count]);
            self.count -= count;
        } else {
            self.tail_offset += count;
            if (self.tail_offset == self.tail.bytes.len) self.clear();
        }
    }
};

/// The app-local worker is the sole mutable authority for both members.
/// Its address must remain stable while borrowed VT output points at terminal.
pub const PtyVt = struct {
    allocator: std.mem.Allocator,
    transport: pty.Owned,
    terminal: vt.Terminal,
    writes: WriteQueue = .{},
    reads: [read_buffer_bytes]u8 = undefined,
    read_start: usize = 0,
    read_end: usize = 0,
    input_retry_at: ?u64 = null,
    child_exit: ?pty.ChildExit = null,
    stream_closed: bool = false,
    write_closed: bool = false,
    undelivered_bytes: usize = 0,

    /// Launches the PTY and initializes the one VT in this stable caller-owned allocation.
    pub fn initInto(self: *PtyVt, allocator: std.mem.Allocator, environ: std.process.Environ, launch: Launch, cell: vt.Terminal.CellPixelSize) !void {
        if (launch.rows == 0 or launch.columns == 0 or cell.width == 0 or cell.height == 0)
            return error.InvalidDimensions;
        const win32 = @import("builtin").os.tag == .windows;
        var inherited = environ;
        if (!win32) if (launch.environment_map) |map| {
            inherited = .{ .block = try map.createPosixBlock(allocator, .{}) };
        };
        defer if (!win32 and launch.environment_map != null) inherited.block.deinit(allocator);
        const child_environment: pty.ChildEnvironment = .{ .term = launch.term, .colorterm = launch.colorterm };
        var transport = if (win32 and launch.environment_map != null) blk: {
            if (launch.command != null) return error.InvalidArgument;
            break :blk try pty.Owned.initProgramMap(allocator, launch.environment_map.?, launch.shell, launch.arguments orelse &.{}, launch.cwd, child_environment);
        } else if (launch.arguments) |arguments| blk: {
            if (launch.command != null) return error.InvalidArgument;
            break :blk try pty.Owned.initProgram(allocator, inherited, launch.shell, arguments, launch.cwd, child_environment);
        } else try pty.Owned.init(allocator, inherited, launch.shell, launch.command, launch.cwd, child_environment);
        errdefer transport.deinit();
        const width = try pixelExtent(launch.columns, cell.width);
        const height = try pixelExtent(launch.rows, cell.height);
        try transport.startWithPixels(launch.columns, launch.rows, width, height);
        self.allocator = allocator;
        self.transport = transport;
        self.writes = .{};
        self.read_start = 0;
        self.read_end = 0;
        self.input_retry_at = null;
        self.child_exit = null;
        self.stream_closed = false;
        self.write_closed = false;
        self.undelivered_bytes = 0;
        try vt.Terminal.initWithHistoryInto(&self.terminal, allocator, launch.rows, launch.columns, launch.history_rows);
        errdefer self.terminal.deinit();
        self.terminal.setColorDefaults(launch.color_defaults);
        self.terminal.setDefaultCursorStyle(launch.cursor_style);
        try self.terminal.setCellPixelSize(cell.width, cell.height);
    }

    /// Borrowed output must be destroyed before this canonical owner.
    pub fn deinit(self: *PtyVt) void {
        self.writes.clear();
        self.terminal.deinit();
        self.transport.deinit();
        self.* = undefined;
    }

    /// Retains the current cell-pixel lattice while changing the canonical grid.
    pub fn resize(self: *PtyVt, rows: u16, columns: u16) ResizeError!void {
        return self.resizeGeometry(rows, columns, self.terminal.cellPixelSize().?);
    }
    /// Validates and prepares VT before PTY ioctl, then infallibly commits VT.
    pub fn resizeGeometry(self: *PtyVt, rows: u16, columns: u16, cell: vt.Terminal.CellPixelSize) ResizeError!void {
        return self.resizeGeometryWith(&self.transport, rows, columns, cell);
    }

    // zig-audit: acknowledge anytype
    // reason: The real PTY and a fault-injected ioctl share the exact prepared-VT transaction.
    fn resizeGeometryWith(self: *PtyVt, transport: anytype, rows: u16, columns: u16, cell: vt.Terminal.CellPixelSize) ResizeError!void {
        if (self.terminal.inputBlocked()) return error.InputPending;
        const width = try pixelExtent(columns, cell.width);
        const height = try pixelExtent(rows, cell.height);
        var prepared = try self.terminal.prepareResizeGeometry(rows, columns, cell);
        defer prepared.deinit();
        try transport.resizeWithPixels(columns, rows, width, height);
        prepared.commit();
    }

    /// Preserve the existing app's ordinary input contract. Segmented-paste
    /// machinery is not copied because the app has no streaming paste caller.
    pub fn input(self: *PtyVt, event: vt.Terminal.InputEvent) InputError!void {
        if (self.write_closed) return error.ChildClosed;
        if (self.writes.stream != null or self.writes.tail.bytes.len != 0) return error.WriteQueueFull;
        if (event == .committed_text) {
            if (event.committed_text.len > input_event_limit) return error.KeyTextLimit;
            if (self.terminal.replyBytes().len > self.writes.remaining()) return error.WriteQueueFull;
            var scratch: vt.Terminal.InputScratch = undefined;
            var encoded = try self.terminal.encodeInput(self.allocator, &scratch, event);
            defer encoded.deinit();
            const room = self.writes.remaining() - self.terminal.replyBytes().len;
            if (encoded.bytes.len > room and encoded.allocator == null) return error.WriteQueueFull;
            try self.collectReplies();
            if (encoded.bytes.len <= self.writes.remaining()) {
                try self.writes.append(encoded.bytes);
            } else {
                self.writes.adopt(&encoded);
            }
            return;
        }
        const admission = try inputAdmissionBytes(event);
        const required = std.math.add(usize, admission, self.terminal.replyBytes().len) catch
            return error.WriteQueueFull;
        if (required > self.writes.remaining()) return error.WriteQueueFull;
        var scratch: vt.Terminal.InputScratch = undefined;
        var encoded = try self.terminal.encodeInput(self.allocator, &scratch, event);
        defer encoded.deinit();
        if (encoded.bytes.len == 1 and self.terminal.termiosSignals() and
            try self.transport.handleTermiosSignal(encoded.bytes[0]))
        {
            try self.collectReplies();
            return;
        }
        try self.collectReplies();
        try self.writes.append(encoded.bytes);
    }

    /// PTY descriptor for the existing app worker's poll loop.
    pub fn descriptor(self: *const PtyVt) error{NotStarted}!pty.Descriptor {
        return self.transport.masterFd();
    }
    /// Canonical scalar storage is retaining unfinished input.
    pub fn inputBlocked(self: *const PtyVt) bool {
        return self.terminal.inputBlocked();
    }
    /// Accepted input or replies await PTY writability.
    pub fn writePending(self: *const PtyVt) bool {
        return !self.write_closed and self.writes.pendingCount() != 0;
    }

    /// A stalled child cannot reserve the shared broker a second time.
    pub fn clipboardStreamActive(self: *const PtyVt) bool {
        return self.writes.stream != null;
    }

    /// Offer the exclusive queue only after all earlier input and replies
    /// have drained. The worker cannot interleave another tail.
    pub fn clipboardOutbox(self: *PtyVt) ?*?*Batch {
        if (self.write_closed or self.writes.remaining() != write_queue_bytes or self.terminal.replyBytes().len != 0) return null;
        return &self.writes.stream;
    }

    /// Capacity reclaimed by PTY writes lets the worker retry its retained FIFO head.
    pub fn writeRoom(self: *const PtyVt) usize {
        return self.writes.remaining();
    }
    // Ordered host-owned facts cannot be relieved with invented replies.
    fn hostBoundary(self: *const PtyVt) bool {
        return self.terminal.hasPendingProgramStatus() or self.terminal.hasPendingColorPreferenceQuery() or
            self.terminal.hasPendingKittyClipboard();
    }

    /// Retained bytes can advance without a new PTY readiness event.
    pub fn bufferedOutputRunnable(self: *const PtyVt) bool {
        const replies = self.terminal.replyBytes().len;
        const reply_blocked = if (self.terminal.inputBlockReason()) |reason| reason == error.ReplyLimit else false;
        return self.input_retry_at == null and !self.hostBoundary() and
            (self.read_start < self.read_end or reply_blocked) and
            (self.write_closed or replies <= self.writes.remaining());
    }

    /// Whether new PTY readability can cause progress. Polling POLLIN while a
    /// retained reply cannot fit the outbox wakes indefinitely on unchanged data.
    /// A buffered tail progresses through the existing zero-timeout service path.
    pub fn readAdmissible(self: *const PtyVt) bool {
        if (self.stream_closed or self.terminal.inputBlocked() or self.input_retry_at != null or self.hostBoundary() or
            self.read_start != self.read_end) return false;
        return self.write_closed or self.terminal.replyBytes().len <= self.writes.remaining();
    }

    // Reply pressure cannot recover until earlier replies leave VT; storage
    // pressure retains the existing independent retry policy.
    fn replyCollectionAdmissible(self: *const PtyVt) bool {
        return if (self.terminal.inputBlockReason()) |reason| reason == error.ReplyLimit else true;
    }

    fn collectReplies(self: *PtyVt) error{WriteQueueFull}!void {
        const bytes = self.terminal.replyBytes();
        if (bytes.len == 0) return;
        if (self.write_closed) {
            self.undelivered_bytes +|= bytes.len;
            // zig-audit: acknowledge catch_unreachable
            // reason: A closed PTY cannot consume replies; retire exactly its existing VT buffer.
            self.terminal.consumeReplyBytes(bytes.len) catch unreachable;
            return;
        }
        try self.writes.append(bytes);
        // zig-audit: acknowledge catch_unreachable
        // reason: Only the exact accepted byte count is retired from VT after an atomic append.
        self.terminal.consumeReplyBytes(bytes.len) catch unreachable;
    }

    /// A hung-up slave can leave the master permanently non-writable.
    /// Retire pending writes once and still drain final child output.
    pub fn markWriteClosed(self: *PtyVt) void {
        if (self.write_closed) return;
        self.write_closed = true;
        self.undelivered_bytes +|= self.writes.pendingCount();
        self.writes.clear();
        // Final child output can still arrive. Mandatory replies are no longer
        // deliverable, so account for them without blocking its read-side drain.
        // zig-audit: acknowledge catch_unreachable
        // reason: The closed-write branch retires replies without attempting bounded outbox admission.
        self.collectReplies() catch unreachable;
    }

    // zig-audit: acknowledge anytype
    // reason: The production PTY and deterministic error-scripted writer use identical bounded flush logic.
    fn flushWriteTurn(self: *PtyVt, writer: anytype) pty.WriteError!void {
        if (self.write_closed) return;
        flushWrites(writer, &self.writes) catch |failure| switch (failure) {
            error.ChildClosed => self.markWriteClosed(),
            else => return failure,
        };
    }

    /// One bounded service turn, retaining host consequences for desktop policy.
    pub fn service(self: *PtyVt, readable: bool, writable: bool, timestamp_ns: u64) ServiceError!Service {
        var synchronized_output: vt.Terminal.SynchronizedOutputProgress = .{};
        if (writable and self.writePending()) try self.flushWriteTurn(&self.transport);
        if (self.replyCollectionAdmissible()) {
            self.collectReplies() catch |failure| switch (failure) {
                error.WriteQueueFull => {
                    // A leader may exit while an attached descendant retains
                    // the stream and an unaccepted reply stalls canonical input.
                    try self.observeChild();
                    return self.result(timestamp_ns, synchronized_output);
                },
            };
        }
        try self.processBuffered(timestamp_ns, &synchronized_output);
        if (self.input_retry_at == null and self.terminal.replyBytes().len == 0 and
            !self.terminal.inputBlocked() and !self.hostBoundary() and
            self.read_start == self.read_end and readable and !self.stream_closed)
        {
            var read_calls: u8 = 0;
            while (read_calls < read_calls_per_turn and self.read_start == self.read_end and
                !self.stream_closed and !synchronized_output.ended)
            {
                const count = self.transport.read(&self.reads) catch |failure| switch (failure) {
                    error.Interrupted, error.WouldBlock => 0,
                    error.EndOfStream => closed: {
                        self.stream_closed = true;
                        self.markWriteClosed();
                        break :closed 0;
                    },
                    else => return failure,
                };
                if (count == 0) break;
                read_calls += 1;
                self.read_start = 0;
                self.read_end = count;
                try self.processBuffered(timestamp_ns, &synchronized_output);
                // The final byte can block even with no buffered suffix.
                if (self.terminal.inputBlocked() or self.read_start != self.read_end or self.writePending()) break;
                if (self.terminal.consequenceHead() != null) break;
            }
        }
        try self.observeChild();
        return self.result(timestamp_ns, synchronized_output);
    }

    fn observeChild(self: *PtyVt) pty.ObserveError!void {
        if (self.child_exit != null) return;
        switch (try self.transport.observeChild()) {
            .running => {},
            .exited => |value| self.child_exit = value,
        }
    }

    fn processBuffered(self: *PtyVt, timestamp_ns: u64, synced: *vt.Terminal.SynchronizedOutputProgress) ServiceError!void {
        if (self.input_retry_at) |deadline| if (timestamp_ns < deadline) return;
        while (self.read_start < self.read_end or self.terminal.inputBlocked()) {
            // The worker resolves ordered status and preference facts between
            // prefixes. Later replies cannot overtake a pending preference query.
            if (self.hostBoundary()) return;
            const blocked = self.terminal.inputBlocked();
            if (self.replyCollectionAdmissible()) {
                self.collectReplies() catch |failure| switch (failure) {
                    error.WriteQueueFull => return,
                };
            }
            const bytes = if (blocked) &.{} else self.reads[self.read_start..self.read_end];
            const progress = try self.terminal.feedAtServiceBoundaryRelievingConsequences(bytes, timestamp_ns, relieveConsequencePressure);
            std.debug.assert(progress.consumed <= self.read_end - self.read_start);
            self.read_start += progress.consumed;
            synced.merge(progress.summary.synchronized_output);
            std.debug.assert(!progress.summary.titleChanged() or progress.summary.stateChanged());
            if (progress.input_blocked) |failure| {
                if (failure == error.ScalarCapacity) return error.ScalarCapacity;
                if (failure == error.HistoryCapacity) return error.HistoryCapacity;
                if (failure == error.ReplyLimit) {
                    // The retry either drains earlier replies at the loop head
                    // or yields to PTY writability without a timer spin.
                    std.debug.assert(self.terminal.replyBytes().len != 0);
                    self.input_retry_at = null;
                    continue;
                }
                self.input_retry_at = timestamp_ns +| input_retry_ns;
                return;
            }
            self.input_retry_at = null;
            self.collectReplies() catch |failure| switch (failure) {
                error.WriteQueueFull => return,
            };
            if (progress.summary.synchronized_output.ended and self.read_start < self.read_end) return;
        }
        self.read_start = 0;
        self.read_end = 0;
    }

    fn result(self: *PtyVt, now: u64, synced: vt.Terminal.SynchronizedOutputProgress) Service {
        const animation = self.terminal.serviceAnimations(now);
        return .{
            .synchronized_output = synced,
            .animation_changed = animation.changed,
            .stream_closed = self.stream_closed,
            .child_exit = self.child_exit,
            .write_pending = self.writePending(),
            .animation_wait_ms = animation.next_ms,
            .input_retry_wait_ms = if (self.input_retry_at) |deadline| retry: {
                const remaining = deadline -| now;
                const ms = remaining / std.time.ns_per_ms + @intFromBool(remaining % std.time.ns_per_ms != 0);
                break :retry @intCast(@min(ms, std.math.maxInt(u32)));
            } else null,
        };
    }
};

fn pixelExtent(cells: u16, pixels: u32) error{InvalidDimensions}!u16 {
    if (cells == 0 or pixels == 0) return error.InvalidDimensions;
    return std.math.cast(u16, @as(u64, cells) * pixels) orelse error.InvalidDimensions;
}

fn inputAdmissionBytes(event: vt.Terminal.InputEvent) error{WriteQueueFull}!usize {
    return switch (event) {
        .bytes, .committed_text => |bytes| bytes.len,
        .paste => |bytes| std.math.add(usize, bytes.len, 12) catch return error.WriteQueueFull,
        .key, .mouse, .focus => @sizeOf(vt.Terminal.InputScratch),
    };
}

// zig-audit: acknowledge anytype
// reason: Production specializes for Owned PTY; scripted writers prove partial and error progress.
fn flushWrites(owner: anytype, queue: *WriteQueue) pty.WriteError!void {
    if (queue.count == 0) {
        if (queue.stream) |batch| {
            queue.count = batch.stream.fill(&queue.bytes);
            if (batch.stream.remaining == 0) {
                queue.stream = null;
                batch.destroy();
            }
        }
    }
    const bytes = queue.pending();
    var calls: usize = 0;
    var written: usize = 0;
    defer if (written != 0) queue.consume(written);
    while (calls < write_calls_per_turn and written < write_bytes_per_turn and written < bytes.len) {
        calls += 1;
        const budget = @min(bytes.len - written, write_bytes_per_turn - written);
        const accepted = owner.write(bytes[written..][0..budget]) catch |failure| switch (failure) {
            error.Interrupted => continue,
            error.WouldBlock => return,
            else => return failure,
        };
        std.debug.assert(accepted <= budget);
        written += accepted;
    }
}

/// Keep VT's bounded consequence-pressure fallback, including mandatory replies.
fn relieveConsequencePressure(machine: *vt.Terminal) vt.Terminal.FeedError!void {
    const current = machine.consequenceHead() orelse return error.ConsequencePressure;
    const id = current.id();
    switch (current) {
        .program_status => return error.ConsequencePressure,
        .clipboard => |request| {
            if (request.protocol == .kitty_5522) return error.ConsequencePressure;
            if (request.kind == .query) {
                const replied = machine.replyClipboard(id, "") catch |failure| switch (failure) {
                    // zig-audit: acknowledge unreachable
                    // reason: The retained FIFO head was just checked, so identity cannot become stale.
                    error.StaleClipboardRequest => unreachable,
                    else => |err| return err,
                };
                std.debug.assert(replied);
                return;
            }
        },
        .pointer_shape => |request| if (request.payload.len != 0 and request.payload[0] == '?') {
            machine.replyPointerShape(id, "default") catch |failure| switch (failure) {
                // zig-audit: acknowledge unreachable
                // reason: Valid matching query is still the same unmodified FIFO head.
                error.StalePointerShape, error.PointerShapeReplyMismatch => unreachable,
                else => |err| return err,
            };
            return;
        },
        .container => |request| switch (request.request) {
            .report_screen_cells => {
                const view = machine.semanticView(0);
                machine.replyContainer(id, .{ .screen_cells = .{ .rows = view.rows, .cols = view.cols } }) catch |failure| switch (failure) {
                    // zig-audit: acknowledge unreachable
                    // reason: The inspected exact query and response variant match the retained FIFO head.
                    error.StaleContainerRequest, error.ContainerReplyMismatch => unreachable,
                    else => |err| return err,
                };
                return;
            },
            .report_state, .report_position, .report_icon_title => {
                // zig-audit: acknowledge catch_unreachable
                // reason: An exact pending query is declined on the same serialized VT owner.
                machine.declineContainerQuery(id) catch unreachable;
                return;
            },
            else => {},
        },
        .color_preference_query => return error.ConsequencePressure,
        else => {},
    }
    machine.consumeConsequence(id) catch |failure| switch (failure) {
        // zig-audit: acknowledge unreachable
        // reason: The non-reply head was classified and retains its exact identity.
        error.StaleConsequence, error.ReplyRequired => unreachable,
    };
}

test "app PTY/VT service preserves ordered shell input and terminal output" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const pty_vt_state = try allocator.create(PtyVt);
    defer allocator.destroy(pty_vt_state);
    try pty_vt_state.initInto(allocator, std.testing.environ, .{
        .shell = "/bin/sh",
        .command = "stty -echo; printf '\\033]0;READY\\007'; read answer; printf '\\033]0;%s\\007' \"$answer\"; sleep 2",
        .rows = 4,
        .columns = 20,
        .history_rows = 8,
    }, .{ .width = 8, .height = 16 });
    defer pty_vt_state.deinit();

    var ready = false;
    for (0..5000) |_| {
        const now: u64 = @intCast(std.Io.Clock.awake.now(threaded.io()).toNanoseconds());
        const serviced = try pty_vt_state.service(true, true, now);
        if (serviced.stream_closed and serviced.child_exit != null) return error.ChildExited;
        if (pty_vt_state.terminal.title()) |title| if (std.mem.eql(u8, title, "READY")) {
            ready = true;
            break;
        };
        try std.Io.sleep(threaded.io(), .fromMilliseconds(1), .awake);
    }
    try std.testing.expect(ready);
    try pty_vt_state.input(.{ .bytes = "DONE\n" });
    var done = false;
    for (0..5000) |_| {
        const now: u64 = @intCast(std.Io.Clock.awake.now(threaded.io()).toNanoseconds());
        const serviced = try pty_vt_state.service(true, true, now);
        if (serviced.stream_closed and serviced.child_exit != null) return error.ChildExited;
        if (pty_vt_state.terminal.title()) |title| if (std.mem.eql(u8, title, "DONE")) {
            done = true;
            break;
        };
        try std.Io.sleep(threaded.io(), .fromMilliseconds(1), .awake);
    }
    try std.testing.expect(done);
    try std.testing.expectEqual(@as(usize, 0), pty_vt_state.writes.count);
}

test "bounded app outbox retires exactly written bytes on error" {
    const Writer = struct {
        calls: usize = 0,
        fn write(self: *@This(), _: []const u8) pty.WriteError!usize {
            self.calls += 1;
            return if (self.calls == 1) 2 else error.WouldBlock;
        }
    };
    var queue: WriteQueue = .{};
    try queue.append("abcdef");
    var writer: Writer = .{};
    try flushWrites(&writer, &queue);
    try std.testing.expectEqual(@as(usize, 2), writer.calls);
    try std.testing.expectEqualStrings("cdef", queue.bytes[0..queue.count]);
}

test "canonical service yields the unread suffix on synchronized-output release" {
    const allocator = std.testing.allocator;
    const pty_vt_state = try allocator.create(PtyVt);
    defer allocator.destroy(pty_vt_state);
    pty_vt_state.* = .{ .allocator = allocator, .transport = undefined, .terminal = undefined };
    try vt.Terminal.initWithHistoryInto(&pty_vt_state.terminal, allocator, 3, 12, 0);
    defer pty_vt_state.terminal.deinit();

    const bytes = "\x1b[?2026hA\x1b[?2026lB";
    @memcpy(pty_vt_state.reads[0..bytes.len], bytes);
    pty_vt_state.read_end = bytes.len;
    var synchronized: vt.Terminal.SynchronizedOutputProgress = .{};
    try pty_vt_state.processBuffered(0, &synchronized);
    try std.testing.expect(synchronized.ended);
    try std.testing.expect(pty_vt_state.read_start < pty_vt_state.read_end);
    try std.testing.expect(pty_vt_state.bufferedOutputRunnable());
    try std.testing.expect(!pty_vt_state.readAdmissible());
    try std.testing.expectEqual(@as(u16, 0), pty_vt_state.terminal.consequenceCount());
    synchronized = .{};
    try pty_vt_state.processBuffered(0, &synchronized);
    try std.testing.expectEqual(@as(usize, 0), pty_vt_state.read_start);
    try std.testing.expectEqual(@as(usize, 0), pty_vt_state.read_end);
    try std.testing.expect(pty_vt_state.readAdmissible());
    const visible = pty_vt_state.terminal.semanticView(0);
    try std.testing.expectEqual(@as(u21, 'A'), visible.cellAt(0, 0));
    try std.testing.expectEqual(@as(u21, 'B'), visible.cellAt(0, 1));
}

test "app canonical scalar pressure retries the retained input without re-reading PTY bytes" {
    const allocator = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(allocator, .{});
    const pty_vt_state = try allocator.create(PtyVt);
    defer allocator.destroy(pty_vt_state);
    pty_vt_state.* = .{ .allocator = failing.allocator(), .transport = undefined, .terminal = undefined };
    try vt.Terminal.initWithHistoryInto(&pty_vt_state.terminal, failing.allocator(), 1, 512, 0);
    defer pty_vt_state.terminal.deinit();

    var length: usize = 0;
    const lead = "e";
    const marks = "\xcc\x81\xcc\x82\xcc\x83\xcc\x84\xcc\x85\xcc\x86\xcc\x87\xcc\x88";
    for (0..511) |_| {
        @memcpy(pty_vt_state.reads[length..][0..lead.len], lead);
        length += lead.len;
        @memcpy(pty_vt_state.reads[length..][0..marks.len], marks);
        length += marks.len;
    }
    const tail = "X";
    @memcpy(pty_vt_state.reads[length..][0..tail.len], tail);
    length += tail.len;
    pty_vt_state.read_end = length;
    failing.fail_index = failing.alloc_index;
    var synchronized: vt.Terminal.SynchronizedOutputProgress = .{};
    try pty_vt_state.processBuffered(1, &synchronized);
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expect(pty_vt_state.inputBlocked());
    try std.testing.expect(!pty_vt_state.readAdmissible());
    const unread = pty_vt_state.read_start;
    try std.testing.expect(unread < pty_vt_state.read_end);
    const retry_at = pty_vt_state.input_retry_at.?;
    try pty_vt_state.processBuffered(retry_at - 1, &synchronized);
    try std.testing.expectEqual(unread, pty_vt_state.read_start);
    try std.testing.expect(pty_vt_state.inputBlocked());

    try pty_vt_state.processBuffered(retry_at, &synchronized);
    try std.testing.expect(pty_vt_state.inputBlocked());
    try std.testing.expectEqual(unread, pty_vt_state.read_start);
    const second_retry = pty_vt_state.input_retry_at.?;
    try std.testing.expect(second_retry > retry_at);
    failing.fail_index = std.math.maxInt(usize);
    try pty_vt_state.processBuffered(second_retry, &synchronized);
    try std.testing.expect(!pty_vt_state.inputBlocked());
    try std.testing.expect(pty_vt_state.input_retry_at == null);
    try std.testing.expectEqual(@as(usize, 0), pty_vt_state.read_end);
    try std.testing.expect(pty_vt_state.readAdmissible());
    const view = pty_vt_state.terminal.semanticView(0);
    try std.testing.expectEqual(@as(u21, 'e'), view.cellAt(0, 0));
    try std.testing.expectEqual(@as(u21, 'e'), view.cellAt(0, 510));
    try std.testing.expectEqual(@as(u21, 'X'), view.cellAt(0, 511));
}

test "canonical consequence pressure advances past retained bells without losing output" {
    const allocator = std.testing.allocator;
    const pty_vt_state = try allocator.create(PtyVt);
    defer allocator.destroy(pty_vt_state);
    pty_vt_state.* = .{ .allocator = allocator, .transport = undefined, .terminal = undefined };
    try vt.Terminal.initWithHistoryInto(&pty_vt_state.terminal, allocator, 2, 8, 0);
    defer pty_vt_state.terminal.deinit();

    var bytes: [66]u8 = undefined;
    bytes[0] = 'X';
    @memset(bytes[1..65], 0x07);
    bytes[65] = 'Y';
    @memcpy(pty_vt_state.reads[0..bytes.len], &bytes);
    pty_vt_state.read_end = bytes.len;
    var synchronized: vt.Terminal.SynchronizedOutputProgress = .{};
    try pty_vt_state.processBuffered(1, &synchronized);
    // More bells than the retained consequence capacity plus a final text byte
    // prove pressure relief advanced the feed instead of stalling it.
    try std.testing.expectEqual(@as(u16, 32), pty_vt_state.terminal.consequenceCount());
    const view = pty_vt_state.terminal.semanticView(0);
    try std.testing.expectEqual(@as(u21, 'X'), view.cellAt(0, 0));
    try std.testing.expectEqual(@as(u21, 'Y'), view.cellAt(0, 1));
    try std.testing.expect(pty_vt_state.readAdmissible());
    try std.testing.expectEqual(@as(usize, 0), pty_vt_state.read_end);
}

test "app canonical PTY resize failure discards prepared VT without changing geometry" {
    const ResizeTransport = struct {
        calls: usize = 0,
        fail: bool = true,
        cols: u16 = 0,
        rows: u16 = 0,
        width: u16 = 0,
        height: u16 = 0,
        fn resizeWithPixels(self: *@This(), cols: u16, rows: u16, width: u16, height: u16) pty.ResizeError!void {
            self.calls += 1;
            if (self.fail) return error.ResizeFailed;
            self.cols = cols;
            self.rows = rows;
            self.width = width;
            self.height = height;
        }
    };
    const allocator = std.testing.allocator;
    const pty_vt_state = try allocator.create(PtyVt);
    defer allocator.destroy(pty_vt_state);
    pty_vt_state.* = .{ .allocator = allocator, .transport = undefined, .terminal = undefined };
    try vt.Terminal.initWithHistoryInto(&pty_vt_state.terminal, allocator, 2, 4, 8);
    defer pty_vt_state.terminal.deinit();
    try pty_vt_state.terminal.setCellPixelSize(8, 16);
    try std.testing.expect((try pty_vt_state.terminal.feed("A\x1b[?2048h\x1b[5n")).stateChanged());
    const prior = "\x1b[48;2;4;32;32t\x1b[0n";
    try std.testing.expectEqualStrings(prior, pty_vt_state.terminal.replyBytes());
    const before = pty_vt_state.terminal.semanticSequence();
    var transport: ResizeTransport = .{};
    const target: vt.Terminal.CellPixelSize = .{ .width = 9, .height = 17 };

    try std.testing.expectError(error.ResizeFailed, pty_vt_state.resizeGeometryWith(&transport, 3, 5, target));
    try std.testing.expectEqual(@as(usize, 1), transport.calls);
    try std.testing.expectEqual(before, pty_vt_state.terminal.semanticSequence());
    try std.testing.expectEqual(@as(u16, 2), pty_vt_state.terminal.semanticView(0).rows);
    try std.testing.expectEqual(@as(u16, 4), pty_vt_state.terminal.semanticView(0).cols);
    try std.testing.expectEqual(@as(u32, 8), pty_vt_state.terminal.cellPixelSize().?.width);
    try std.testing.expectEqual(@as(u32, 16), pty_vt_state.terminal.cellPixelSize().?.height);
    try std.testing.expectEqual(@as(u21, 'A'), pty_vt_state.terminal.semanticView(0).cellAt(0, 0));

    try std.testing.expectEqualStrings(prior, pty_vt_state.terminal.replyBytes());

    transport.fail = false;
    try pty_vt_state.resizeGeometryWith(&transport, 3, 5, target);
    try std.testing.expectEqual(@as(usize, 2), transport.calls);
    try std.testing.expectEqual(@as(u16, 5), transport.cols);
    try std.testing.expectEqual(@as(u16, 3), transport.rows);
    try std.testing.expectEqual(@as(u16, 45), transport.width);
    try std.testing.expectEqual(@as(u16, 51), transport.height);
    try std.testing.expectEqual(@as(u16, 3), pty_vt_state.terminal.semanticView(0).rows);
    try std.testing.expectEqual(@as(u16, 5), pty_vt_state.terminal.semanticView(0).cols);
    try std.testing.expectEqual(@as(u32, 9), pty_vt_state.terminal.cellPixelSize().?.width);
    try std.testing.expectEqual(@as(u32, 17), pty_vt_state.terminal.cellPixelSize().?.height);
    try std.testing.expectEqualStrings(prior ++ "\x1b[48;3;5;51;45t", pty_vt_state.terminal.replyBytes());
    try std.testing.expectEqual(@as(u21, 'A'), pty_vt_state.terminal.semanticView(0).cellAt(0, 0));
    try std.testing.expectError(error.InvalidDimensions, pty_vt_state.resizeGeometryWith(&transport, 3, 5, .{ .width = 65535, .height = 17 }));
    try std.testing.expectEqual(@as(usize, 2), transport.calls);
}

test "VT reply bytes precede later app input without loss on full outbox" {
    const allocator = std.testing.allocator;
    const pty_vt_state = try allocator.create(PtyVt);
    defer allocator.destroy(pty_vt_state);
    pty_vt_state.* = .{ .allocator = allocator, .transport = undefined, .terminal = undefined };
    try vt.Terminal.initWithHistoryInto(&pty_vt_state.terminal, allocator, 3, 12, 0);
    defer pty_vt_state.terminal.deinit();

    try std.testing.expect((try pty_vt_state.terminal.feed("\x1b]52;c;?\x07")).stateChanged());
    const id = pty_vt_state.terminal.consequenceHead().?.id();
    try std.testing.expect(try pty_vt_state.terminal.replyClipboard(id, ""));
    const reply = try allocator.dupe(u8, pty_vt_state.terminal.replyBytes());
    defer allocator.free(reply);
    try std.testing.expect(reply.len != 0);

    const full: [write_queue_bytes - 1]u8 = @splat('x');
    try pty_vt_state.writes.append(&full);
    try std.testing.expect(!pty_vt_state.readAdmissible());
    try std.testing.expectError(error.WriteQueueFull, pty_vt_state.input(.{ .bytes = "late" }));
    try std.testing.expectEqual(@as(usize, 1), pty_vt_state.writes.remaining());
    try std.testing.expectEqualSlices(u8, reply, pty_vt_state.terminal.replyBytes());
    pty_vt_state.writes = .{};
    try std.testing.expect(pty_vt_state.readAdmissible());
    try pty_vt_state.input(.{ .bytes = "late" });
    try std.testing.expectEqualSlices(u8, reply, pty_vt_state.writes.bytes[0..reply.len]);
    try std.testing.expectEqualStrings("late", pty_vt_state.writes.bytes[reply.len..pty_vt_state.writes.count]);
    try std.testing.expectEqual(@as(usize, 0), pty_vt_state.terminal.replyBytes().len);
}

test "Kitty retained packet resumes only when app reply outbox can advance" {
    const allocator = std.testing.allocator;
    const pty_vt_state = try allocator.create(PtyVt);
    defer allocator.destroy(pty_vt_state);
    for ([_][]const u8{ "", "Z\x1b[5n" }) |tail| {
        pty_vt_state.* = .{ .allocator = allocator, .transport = undefined, .terminal = undefined };
        try vt.Terminal.initWithHistoryInto(&pty_vt_state.terminal, allocator, 3, 12, 0);
        defer pty_vt_state.terminal.deinit();
        try std.testing.expect(!(try pty_vt_state.terminal.feed("\x1b_Ga=T,i=71,p=3,s=1,v=1,C=1,m=1;AQID\x1b\\")).stateChanged());
        for (0..write_queue_bytes / 4) |_|
            try std.testing.expect((try pty_vt_state.terminal.feed("\x1b[5n")).stateChanged());
        const prior = try allocator.dupe(u8, pty_vt_state.terminal.replyBytes());
        defer allocator.free(prior);
        try std.testing.expectEqual(@as(usize, write_queue_bytes), prior.len);
        const final = "\x1b_Gm=0;BA==\x1b\\";
        const blocked = try pty_vt_state.terminal.feedAtServiceBoundary(final, 1);
        try std.testing.expectEqual(error.ReplyLimit, blocked.input_blocked.?);
        try std.testing.expectEqual(final.len, blocked.consumed);
        @memset(pty_vt_state.writes.bytes[0..], 'x');
        pty_vt_state.writes.count = write_queue_bytes;
        @memcpy(pty_vt_state.reads[0..tail.len], tail);
        pty_vt_state.read_end = tail.len;
        var synced: vt.Terminal.SynchronizedOutputProgress = .{};
        try std.testing.expect(!pty_vt_state.bufferedOutputRunnable());
        try std.testing.expect(!pty_vt_state.readAdmissible());
        try pty_vt_state.processBuffered(2, &synced);
        try std.testing.expect(pty_vt_state.inputBlocked());
        try std.testing.expectEqual(@as(usize, 0), pty_vt_state.read_start);
        try std.testing.expectEqualSlices(u8, prior, pty_vt_state.terminal.replyBytes());
        try std.testing.expectEqual(@as(usize, 0), pty_vt_state.terminal.images(0).imageCount());

        pty_vt_state.writes.consume(write_queue_bytes);
        try std.testing.expect(pty_vt_state.bufferedOutputRunnable());
        try pty_vt_state.processBuffered(3, &synced);
        try std.testing.expect(!pty_vt_state.inputBlocked());
        try std.testing.expectEqualSlices(u8, prior, pty_vt_state.writes.pending());
        const ack = "\x1b_Gi=71,p=3;OK\x1b\\";
        try std.testing.expectEqualStrings(ack, pty_vt_state.terminal.replyBytes());
        try std.testing.expectEqual(@as(usize, 0), pty_vt_state.read_start);
        try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, pty_vt_state.terminal.images(0).image(0).?.pixels);
        try std.testing.expect(!pty_vt_state.bufferedOutputRunnable());
        try std.testing.expect(!pty_vt_state.readAdmissible());
        pty_vt_state.writes.consume(write_queue_bytes);
        try pty_vt_state.processBuffered(4, &synced);
        const expected = if (tail.len != 0) ack ++ "\x1b[0n" else ack;
        // For a completed read, service's initial collection handles the
        // outstanding acknowledgement even with no remaining input.
        try pty_vt_state.collectReplies();
        try std.testing.expectEqualStrings(expected, pty_vt_state.writes.pending());
        try std.testing.expectEqual(@as(usize, 0), pty_vt_state.terminal.replyBytes().len);
        try std.testing.expectEqual(@as(usize, 0), pty_vt_state.read_end);
        try std.testing.expect(pty_vt_state.readAdmissible());
        if (tail.len != 0)
            try std.testing.expectEqual(@as(u21, 'Z'), pty_vt_state.terminal.semanticView(0).cellAt(0, 0));
    }
}

test "child write closure accounts for undelivered suffix and leaves read-side service available" {
    const Writer = struct {
        calls: usize = 0,
        fn write(self: *@This(), _: []const u8) pty.WriteError!usize {
            self.calls += 1;
            return if (self.calls == 1) 2 else error.ChildClosed;
        }
    };
    const allocator = std.testing.allocator;
    const pty_vt_state = try allocator.create(PtyVt);
    defer allocator.destroy(pty_vt_state);
    pty_vt_state.* = .{ .allocator = allocator, .transport = undefined, .terminal = undefined };
    try vt.Terminal.initWithHistoryInto(&pty_vt_state.terminal, allocator, 3, 12, 0);
    defer pty_vt_state.terminal.deinit();
    try pty_vt_state.writes.append("abcdef");
    var writer: Writer = .{};
    try pty_vt_state.flushWriteTurn(&writer);
    try std.testing.expectEqual(@as(usize, 2), writer.calls);
    try std.testing.expect(pty_vt_state.write_closed);
    try std.testing.expectEqual(@as(usize, 4), pty_vt_state.undelivered_bytes);
    try std.testing.expectEqual(@as(usize, 0), pty_vt_state.writes.count);
    try std.testing.expect(!pty_vt_state.writePending());
    try std.testing.expect(pty_vt_state.readAdmissible());
    try std.testing.expectError(error.ChildClosed, pty_vt_state.input(.{ .bytes = "late" }));

    try std.testing.expect((try pty_vt_state.terminal.feed("\x1b]52;c;?\x07")).stateChanged());
    const id = pty_vt_state.terminal.consequenceHead().?.id();
    try std.testing.expect(try pty_vt_state.terminal.replyClipboard(id, ""));
    const reply_len = pty_vt_state.terminal.replyBytes().len;
    try std.testing.expect(reply_len != 0);
    try pty_vt_state.collectReplies();
    try std.testing.expectEqual(@as(usize, 4) + reply_len, pty_vt_state.undelivered_bytes);
    try std.testing.expectEqual(@as(usize, 0), pty_vt_state.terminal.replyBytes().len);
    try std.testing.expect(pty_vt_state.readAdmissible());
}

test "exited child with queued input still yields final PTY output and exit observation" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const pty_vt_state = try allocator.create(PtyVt);
    defer allocator.destroy(pty_vt_state);
    try pty_vt_state.initInto(allocator, std.testing.environ, .{
        .shell = "/bin/sh",
        .command = "printf '\\033]0;LAST\\007'; exit 0",
        .rows = 4,
        .columns = 20,
        .history_rows = 8,
    }, .{ .width = 8, .height = 16 });
    defer pty_vt_state.deinit();

    var exited = false;
    for (0..5000) |_| {
        switch (try pty_vt_state.transport.observeChild()) {
            .running => try std.Io.sleep(threaded.io(), .fromMilliseconds(1), .awake),
            .exited => {
                exited = true;
                break;
            },
        }
    }
    try std.testing.expect(exited);
    try pty_vt_state.input(.{ .bytes = "undeliverable" });
    var saw_final = false;
    var observed_exit = false;
    for (0..5000) |_| {
        const now: u64 = @intCast(std.Io.Clock.awake.now(threaded.io()).toNanoseconds());
        // Reproduce a hung-up master with no further POLLOUT signal.
        const result = try pty_vt_state.service(true, false, now);
        saw_final = saw_final or if (pty_vt_state.terminal.title()) |title| std.mem.eql(u8, title, "LAST") else false;
        observed_exit = observed_exit or result.child_exit != null;
        if (saw_final and observed_exit and result.stream_closed) break;
        try std.Io.sleep(threaded.io(), .fromMilliseconds(1), .awake);
    }
    try std.testing.expect(saw_final);
    try std.testing.expect(observed_exit);
    try std.testing.expect(pty_vt_state.stream_closed);
    try std.testing.expect(pty_vt_state.write_closed and !pty_vt_state.writePending());
    try std.testing.expectEqual("undeliverable".len, pty_vt_state.undelivered_bytes);
}

test "Rex buffered PTY reports reach the host in order without pressure drops" {
    const allocator = std.testing.allocator;
    const pty_vt_state = try allocator.create(PtyVt);
    defer allocator.destroy(pty_vt_state);
    pty_vt_state.* = .{ .allocator = allocator, .transport = undefined, .terminal = undefined };
    try vt.Terminal.initWithHistoryInto(&pty_vt_state.terminal, allocator, 2, 8, 0);
    defer pty_vt_state.terminal.deinit();
    pty_vt_state.terminal.setProgramStatusConsumer(true);
    var used: usize = 0;
    for (0..12) |i| {
        const body = try std.fmt.bufPrint(pty_vt_state.reads[used..], "\x1b]7501;state=working:id=job{d}\x07", .{i});
        used += body.len;
    }
    pty_vt_state.read_end = used;
    var synchronized: vt.Terminal.SynchronizedOutputProgress = .{};
    var seen: usize = 0;
    for (0..13) |_| {
        try pty_vt_state.processBuffered(1, &synchronized);
        while (pty_vt_state.terminal.consequenceHead()) |head| {
            var expected: [16]u8 = undefined;
            const id = try std.fmt.bufPrint(&expected, "job{d}", .{seen});
            try std.testing.expectEqualStrings(id, head.program_status.action.report.id);
            seen += 1;
            try pty_vt_state.terminal.consumeConsequence(head.id());
        }
        if (pty_vt_state.read_end == 0) break;
    }
    try std.testing.expectEqual(@as(usize, 12), seen);
    try std.testing.expectEqual(@as(usize, 0), pty_vt_state.read_end);
}

test "large Kitty committed text stays behind earlier replies and ahead of later input under pressure" {
    const allocator = std.testing.allocator;
    const pty_vt_state = try allocator.create(PtyVt);
    defer allocator.destroy(pty_vt_state);
    pty_vt_state.* = .{ .allocator = allocator, .transport = undefined, .terminal = undefined };
    defer pty_vt_state.writes.clear();
    try vt.Terminal.initWithHistoryInto(&pty_vt_state.terminal, allocator, 2, 8, 0);
    defer pty_vt_state.terminal.deinit();
    try std.testing.expect((try pty_vt_state.terminal.feed("\x1b[=31u\x1b[?u")).stateChanged());
    try pty_vt_state.writes.append("before");
    const text = try allocator.alloc(u8, input_event_limit);
    defer allocator.free(text);
    @memset(text, 'z');
    var scratch: vt.Terminal.InputScratch = .{};
    var expected = try pty_vt_state.terminal.encodeInput(allocator, &scratch, .{ .committed_text = text });
    defer expected.deinit();
    try pty_vt_state.input(.{ .committed_text = text });
    @memset(text, '?');
    try std.testing.expect(pty_vt_state.writePending());
    try std.testing.expectEqual(@as(usize, 0), pty_vt_state.writeRoom());
    try std.testing.expectEqualStrings("before\x1b[?31u", pty_vt_state.writes.pending());
    try std.testing.expectEqual(4 * input_event_limit + 5, pty_vt_state.writes.tail.bytes.len);
    try std.testing.expectEqualStrings(expected.bytes, pty_vt_state.writes.tail.bytes);
    try std.testing.expect((try pty_vt_state.terminal.feed("\x1b[=0u\x1b[5n")).stateChanged());
    try std.testing.expectError(error.WriteQueueFull, pty_vt_state.input(.{ .bytes = "after" }));
    try std.testing.expectError(error.WriteQueueFull, pty_vt_state.input(.{ .committed_text = "late" }));
    try std.testing.expectError(error.WriteQueueFull, pty_vt_state.collectReplies());
    try std.testing.expectEqualStrings("\x1b[0n", pty_vt_state.terminal.replyBytes());

    const Writer = struct {
        output: []u8,
        count: usize = 0,
        calls: usize = 0,
        fn write(self: *@This(), bytes: []const u8) pty.WriteError!usize {
            self.calls += 1;
            if (self.calls % 3 == 0) return error.WouldBlock;
            const n = @min(bytes.len, 8191);
            @memcpy(self.output[self.count..][0..n], bytes[0..n]);
            self.count += n;
            return n;
        }
    };
    const prefix = "before\x1b[?31u";
    const out = try allocator.alloc(u8, prefix.len + expected.bytes.len);
    defer allocator.free(out);
    var writer: Writer = .{ .output = out };
    for (0..100) |_| {
        if (!pty_vt_state.writePending()) break;
        try pty_vt_state.flushWriteTurn(&writer);
        if (pty_vt_state.writePending()) try std.testing.expectEqual(@as(usize, 0), pty_vt_state.writeRoom());
    }
    try std.testing.expect(!pty_vt_state.writePending());
    try std.testing.expectEqual(out.len, writer.count);
    try std.testing.expectEqualStrings(prefix, out[0..prefix.len]);
    try std.testing.expectEqualStrings(expected.bytes, out[prefix.len..]);
    try std.testing.expect(pty_vt_state.writes.tail.allocator == null);
    try pty_vt_state.input(.{ .committed_text = "late" });
    try pty_vt_state.input(.{ .bytes = "after" });
    try std.testing.expectEqualStrings("\x1b[0nlateafter", pty_vt_state.writes.pending());
}

test "large Kitty committed text allocation failure and child closure retain exact accounting" {
    const allocator = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(allocator, .{});
    const pty_vt_state = try allocator.create(PtyVt);
    defer allocator.destroy(pty_vt_state);
    pty_vt_state.* = .{ .allocator = failing.allocator(), .transport = undefined, .terminal = undefined };
    defer pty_vt_state.writes.clear();
    try vt.Terminal.initWithHistoryInto(&pty_vt_state.terminal, failing.allocator(), 2, 8, 0);
    defer pty_vt_state.terminal.deinit();
    try std.testing.expect((try pty_vt_state.terminal.feed("\x1b[=31u\x1b[?u")).stateChanged());
    try pty_vt_state.writes.append("before");
    const text = try allocator.alloc(u8, input_event_limit);
    defer allocator.free(text);
    @memset(text, 'z');
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, pty_vt_state.input(.{ .committed_text = text }));
    try std.testing.expectEqualStrings("before", pty_vt_state.writes.pending());
    try std.testing.expectEqualStrings("\x1b[?31u", pty_vt_state.terminal.replyBytes());
    try std.testing.expect(pty_vt_state.writes.tail.allocator == null);
    failing.fail_index = std.math.maxInt(usize);
    try pty_vt_state.input(.{ .committed_text = text });
    const count = pty_vt_state.writes.pendingCount();
    const Writer = struct {
        calls: usize = 0,
        fn write(self: *@This(), bytes: []const u8) pty.WriteError!usize {
            self.calls += 1;
            if (self.calls == 1) return bytes.len;
            if (self.calls == 2) return @min(bytes.len, 17);
            return error.ChildClosed;
        }
    };
    var writer: Writer = .{};
    const prefix_len = pty_vt_state.writes.pending().len;
    try pty_vt_state.flushWriteTurn(&writer);
    try pty_vt_state.flushWriteTurn(&writer);
    try std.testing.expect(pty_vt_state.write_closed);
    try std.testing.expectEqual(count - prefix_len - 17, pty_vt_state.undelivered_bytes);
    try std.testing.expect(!pty_vt_state.writePending());
    try std.testing.expect(pty_vt_state.writes.tail.allocator == null);
    try std.testing.expect(pty_vt_state.readAdmissible());
}

test "color preference query yields before later canonical replies" {
    const allocator = std.testing.allocator;
    const pty_vt_state = try allocator.create(PtyVt);
    defer allocator.destroy(pty_vt_state);
    pty_vt_state.* = .{ .allocator = allocator, .transport = undefined, .terminal = undefined };
    try vt.Terminal.initWithHistoryInto(&pty_vt_state.terminal, allocator, 2, 8, 0);
    defer pty_vt_state.terminal.deinit();
    const query = "\x1b[?996n";
    const tail = "\x1b[5n";
    const bytes = query ++ tail;
    @memcpy(pty_vt_state.reads[0..bytes.len], bytes);
    pty_vt_state.read_end = bytes.len;
    var synchronized: vt.Terminal.SynchronizedOutputProgress = .{};
    try pty_vt_state.processBuffered(1, &synchronized);
    try std.testing.expectEqual(query.len, pty_vt_state.read_start);
    try std.testing.expectEqualStrings("", pty_vt_state.writes.bytes[0..pty_vt_state.writes.count]);
    try std.testing.expect(!pty_vt_state.readAdmissible());
    try std.testing.expect(!pty_vt_state.bufferedOutputRunnable());
    try pty_vt_state.terminal.replyColorPreference(pty_vt_state.terminal.consequenceHead().?.id(), .light);
    try std.testing.expect(pty_vt_state.bufferedOutputRunnable());
    try pty_vt_state.processBuffered(2, &synchronized);
    try std.testing.expectEqualStrings("\x1b[?997;2n\x1b[0n", pty_vt_state.writes.bytes[0..pty_vt_state.writes.count]);
    try std.testing.expectEqual(@as(usize, 0), pty_vt_state.read_end);
}

test "MIME packet allocation backoff resumes before later PTY input even at the read boundary" {
    const a = std.testing.allocator;
    const pty_vt_state = try a.create(PtyVt);
    defer a.destroy(pty_vt_state);
    const query = "\x1b]5522;type=read:id=list;Lg==\x07";
    const refusal = "\x1b]5522;type=read:status=EPERM:id=list\x1b\\";
    for ([_][]const u8{ "", "\x1b[5n" }) |tail| {
        var failing = std.testing.FailingAllocator.init(a, .{});
        pty_vt_state.* = .{ .allocator = a, .transport = undefined, .terminal = undefined };
        try vt.Terminal.initWithHistoryInto(&pty_vt_state.terminal, failing.allocator(), 2, 8, 0);
        defer pty_vt_state.terminal.deinit();
        @memcpy(pty_vt_state.reads[0..query.len], query);
        @memcpy(pty_vt_state.reads[query.len..][0..tail.len], tail);
        pty_vt_state.read_end = query.len + tail.len;
        var synced: vt.Terminal.SynchronizedOutputProgress = .{};
        failing.fail_index = failing.alloc_index;
        try pty_vt_state.processBuffered(1, &synced);
        try std.testing.expectEqual(query.len, pty_vt_state.read_start);
        try std.testing.expect(pty_vt_state.inputBlocked() and !pty_vt_state.readAdmissible() and !pty_vt_state.bufferedOutputRunnable());
        try std.testing.expectEqual(1 + input_retry_ns, pty_vt_state.input_retry_at.?);
        try pty_vt_state.processBuffered(1 + input_retry_ns, &synced);
        try std.testing.expectEqual(query.len, pty_vt_state.read_start);
        const retry = 1 + 2 * input_retry_ns;
        try std.testing.expectEqual(retry, pty_vt_state.input_retry_at.?);
        failing.fail_index = std.math.maxInt(usize);
        try pty_vt_state.processBuffered(retry - 1, &synced);
        try std.testing.expect(pty_vt_state.inputBlocked() and pty_vt_state.terminal.consequenceHead() == null);
        try pty_vt_state.processBuffered(retry, &synced);
        try std.testing.expect(!pty_vt_state.inputBlocked() and pty_vt_state.input_retry_at == null and !pty_vt_state.readAdmissible());
        try std.testing.expectEqualStrings("", pty_vt_state.writes.pending());
        try std.testing.expectEqualStrings("type=read:id=list;Lg==", pty_vt_state.terminal.consequenceHead().?.clipboard.payload);
        try pty_vt_state.terminal.declineKittyClipboard(1);
        try pty_vt_state.collectReplies();
        try pty_vt_state.processBuffered(retry + 1, &synced);
        try std.testing.expectEqualStrings(if (tail.len == 0) refusal else refusal ++ "\x1b[0n", pty_vt_state.writes.pending());
        try std.testing.expect(pty_vt_state.readAdmissible() and pty_vt_state.terminal.consequenceHead() == null);
    }
}

test "MIME clipboard request yields before later device status reply" {
    const allocator = std.testing.allocator;
    const pty_vt_state = try allocator.create(PtyVt);
    defer allocator.destroy(pty_vt_state);
    pty_vt_state.* = .{ .allocator = allocator, .transport = undefined, .terminal = undefined };
    try vt.Terminal.initWithHistoryInto(&pty_vt_state.terminal, allocator, 2, 8, 0);
    defer pty_vt_state.terminal.deinit();
    const query = "\x1b]5522;type=read:id=list;Lg==\x07";
    const tail = "\x1b[5n";
    const bytes = query ++ tail;
    @memcpy(pty_vt_state.reads[0..bytes.len], bytes);
    pty_vt_state.read_end = bytes.len;
    var synchronized: vt.Terminal.SynchronizedOutputProgress = .{};
    try pty_vt_state.processBuffered(1, &synchronized);
    try std.testing.expectEqual(query.len, pty_vt_state.read_start);
    try std.testing.expectEqualStrings("", pty_vt_state.writes.pending());
    try std.testing.expect(!pty_vt_state.readAdmissible());
    try std.testing.expect(!pty_vt_state.bufferedOutputRunnable());
    const head = pty_vt_state.terminal.consequenceHead().?.id();
    try std.testing.expectError(error.ConsequencePressure, relieveConsequencePressure(&pty_vt_state.terminal));
    try std.testing.expectEqual(head, pty_vt_state.terminal.consequenceHead().?.id());
    try pty_vt_state.terminal.declineKittyClipboard(head);
    try std.testing.expect(pty_vt_state.bufferedOutputRunnable());
    try pty_vt_state.processBuffered(2, &synchronized);
    try std.testing.expectEqualStrings("\x1b]5522;type=read:status=EPERM:id=list\x1b\\\x1b[0n", pty_vt_state.writes.pending());
    try std.testing.expectEqual(@as(usize, 0), pty_vt_state.read_end);
}

test "committed clipboard stream survives backpressure without interleaving or holding the broker" {
    const broker_module = @import("clipboard_broker.zig");
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    var broker = broker_module.Broker.init(threaded.io());
    defer broker.deinit();
    broker.payload_reads = true;
    const pty_vt_state = try a.create(PtyVt);
    defer a.destroy(pty_vt_state);
    pty_vt_state.* = .{ .allocator = a, .transport = undefined, .terminal = undefined };
    try vt.Terminal.initWithHistoryInto(&pty_vt_state.terminal, a, 3, 12, 0);
    defer pty_vt_state.terminal.deinit();
    defer pty_vt_state.writes.clear();
    const terminal = &pty_vt_state.terminal;
    const owner = terminal.observation().occurrenceIdentity();
    broker.setFocus(owner, 0);

    const Writer = struct {
        output: []u8,
        count: usize = 0,
        calls: usize = 0,
        close: bool = false,

        fn write(self: *@This(), bytes: []const u8) pty.WriteError!usize {
            if (self.close) return error.ChildClosed;
            self.calls += 1;
            if (self.calls % 3 == 1) return error.WouldBlock;
            const n = @min(bytes.len, 4093);
            @memcpy(self.output[self.count..][0..n], bytes[0..n]);
            self.count += n;
            return n;
        }
    };
    const End = enum { done, closed, hangup };
    for ([_]End{ .done, .hangup, .closed }) |end| {
        try std.testing.expect((try terminal.feed("\x1b]5522;type=read:id=x/y;YSBi\x07")).stateChanged());
        try std.testing.expectEqual(broker_module.Service.waiting, try broker.service(terminal, 1));
        const ticket = broker.prompt(1).?.ticket;
        try std.testing.expect(broker.decide(ticket, .once, 2));
        const batch = try Batch.create(a, &broker.read_budget, ticket, broker.takeRead(ticket, 2).?.requested, 100);
        try batch.append(&(@as([65536]u8, @splat(0xff))));
        batch.finish();
        try batch.append(&.{0});
        batch.finish();
        try std.testing.expect(broker.recordRead(ticket, batch, 3));
        try pty_vt_state.writes.append("prior");
        try std.testing.expect(pty_vt_state.clipboardOutbox() == null);
        try std.testing.expectEqual(broker_module.Service.waiting, try broker.serviceInto(terminal, 4, pty_vt_state.clipboardOutbox()));
        try std.testing.expect(!broker.receiving(ticket, 4));
        pty_vt_state.writes.consume(5);
        try std.testing.expectEqual(broker_module.Service.progressed, try broker.serviceInto(terminal, 5, pty_vt_state.clipboardOutbox()));
        try std.testing.expect(terminal.consequenceHead() == null and broker.deadline() == null);
        try std.testing.expectEqual(128 * 1024, broker.read_budget.retained());
        try std.testing.expect(broker.supersede(.clipboard));
        try std.testing.expectEqual(128 * 1024, broker.read_budget.retained());
        const total = pty_vt_state.writes.pendingCount();
        try std.testing.expect(total > write_queue_bytes);
        const buffer = try a.alloc(u8, total);
        defer a.free(buffer);
        var writer: Writer = .{ .output = buffer };
        try pty_vt_state.flushWriteTurn(&writer);
        try std.testing.expectEqual(total, pty_vt_state.writes.pendingCount());
        try std.testing.expectError(error.WriteQueueFull, pty_vt_state.input(.{ .bytes = "late" }));
        try std.testing.expectError(error.WriteQueueFull, pty_vt_state.input(.{ .committed_text = "text" }));
        try std.testing.expect((try terminal.feed("\x1b[5n")).stateChanged());
        try std.testing.expectError(error.WriteQueueFull, pty_vt_state.collectReplies());
        try pty_vt_state.flushWriteTurn(&writer);
        try std.testing.expect(writer.count > 0);
        if (end == .hangup) {
            pty_vt_state.markWriteClosed();
            pty_vt_state.markWriteClosed();
            try std.testing.expect(!pty_vt_state.writePending() and !pty_vt_state.clipboardStreamActive());
            try std.testing.expectEqual(0, broker.read_budget.retained());
            try std.testing.expectEqual(total - writer.count + 4, pty_vt_state.undelivered_bytes);
            try std.testing.expect(pty_vt_state.readAdmissible());
            pty_vt_state.write_closed = false;
            pty_vt_state.undelivered_bytes = 0;
            continue;
        }
        writer.close = end == .closed;
        for (0..100) |_| {
            if (!pty_vt_state.writePending()) break;
            const before = writer.count;
            try pty_vt_state.flushWriteTurn(&writer);
            try std.testing.expect(writer.count - before <= write_bytes_per_turn);
        }
        try std.testing.expect(!pty_vt_state.writePending() and pty_vt_state.writes.stream == null);
        try std.testing.expectEqual(0, broker.read_budget.retained());
        if (end == .closed) {
            try std.testing.expectEqual(total - writer.count + 4, pty_vt_state.undelivered_bytes);
        } else {
            try std.testing.expectEqual(total, writer.count);
            try std.testing.expect(std.mem.startsWith(u8, buffer, "\x1b]5522;type=read:status=OK:id=xy\x1b\\"));
            try std.testing.expectEqual(16, std.mem.count(u8, buffer, "status=DATA:id=xy:mime=YQ==;"));
            try std.testing.expectEqual(16, std.mem.count(u8, buffer, "/w==\x1b\\"));
            try std.testing.expect(std.mem.endsWith(u8, buffer, "\x1b]5522;type=read:status=DATA:id=xy:mime=Yg==;AA==\x1b\\\x1b]5522;type=read:status=DONE:id=xy\x1b\\"));
            try pty_vt_state.input(.{ .bytes = "late" });
            try std.testing.expectEqualStrings("\x1b[0nlate", pty_vt_state.writes.pending());
            pty_vt_state.writes.clear();
        }
    }
}
