//! C export root for the optional VT-owned standalone artifact.
const std = @import("std");
const bindings = @import("howl_vt_native");
const owner = bindings.owner;
const c = bindings.c;
const heap = std.heap.c_allocator;
const Terminal = bindings.Terminal;
const Error = owner.Error || bindings.Error || bindings.requests.Error || bindings.graphics.Error || bindings.logical_output.Error;

fn failure(err: Error) u32 {
    return switch (err) {
        error.OutOfMemory => c.HVT_OUT_OF_MEMORY,
        error.InputPending => c.HVT_BUSY,
        error.InvalidArgument, error.InvalidDimensions, error.InvalidUtf8, error.InvalidText, error.InvalidRange, error.InvalidReplyCount, error.CodepointTooLarge, error.Utf8CannotEncodeSurrogateHalf => c.HVT_INVALID_ARGUMENT,
        error.ResourceLimit, error.ConsequenceLimit, error.ConsequencePressure, error.PropertyLimit, error.ReplyLimit, error.ParsedEventLimit, error.ScalarCapacity, error.HistoryCapacity, error.KeyTextLimit, error.LengthOverflow, error.CoordinateLimit, error.Overflow, error.RequestLimit => c.HVT_RESOURCE_LIMIT,
        error.BufferTooSmall, error.TextLimit => c.HVT_BUFFER_TOO_SMALL,
        error.StaleRequest, error.StaleConsequence, error.StaleClipboardRequest, error.StalePointerShape, error.StaleColorPreferenceQuery, error.StaleContainerRequest => c.HVT_STALE_REQUEST,
        error.ReplyRequired => c.HVT_REPLY_REQUIRED,
        error.ContextChanged => c.HVT_CONTEXT_CHANGED,
        error.RequestMismatch, error.InvalidClipboardResponse, error.PointerShapeReplyMismatch, error.ContainerReplyMismatch => c.HVT_REQUEST_MISMATCH,
    };
}
fn mutable(raw: *c.hvt_terminal) *owner.Owner {
    // zig-audit: acknowledge ptr_cast
    // reason: Only the matching constructor-owned Owner allocation is adapted through the C opaque handle.
    return @ptrCast(raw);
}
fn constant(raw: *const c.hvt_terminal) *const owner.Owner {
    // zig-audit: acknowledge ptr_cast
    // reason: This C handle lends only the matching opaque owner const capability.
    return @ptrCast(raw);
}
fn address(start: usize, length: usize) Error!usize {
    return std.math.add(usize, start, length) catch error.InvalidArgument;
}
fn input(pointer: ?[*]const u8, length: usize, maximum: usize) Error![]const u8 {
    if (length > maximum) return error.ResourceLimit;
    const ptr = pointer orelse return if (length == 0) "" else error.InvalidArgument;
    // zig-audit: acknowledge discard
    // reason: Checked address addition validates the complete logical input extent before forming its slice.
    _ = try address(@intFromPtr(ptr), length);
    return ptr[0..length];
}
fn output(pointer: ?[*]u8, capacity: usize, extent: usize) Error![]u8 {
    if (capacity != 0 and pointer == null) return error.InvalidArgument;
    if (capacity < extent) return error.BufferTooSmall;
    if (extent == 0) return &.{};
    const ptr = pointer orelse return error.InvalidArgument;
    // zig-audit: acknowledge discard
    // reason: Only the admitted required output prefix is checked and sliced, never the unchecked full capacity.
    _ = try address(@intFromPtr(ptr), extent);
    return ptr[0..extent];
}
fn copyBudget(capacity: usize) Error!void {
    if (capacity > c.HVT_MAX_COPY_BYTES) return error.ResourceLimit;
}
fn completeSize(result: Error!void) Error!void {
    result catch |err| switch (err) {
        error.BufferTooSmall => {},
        else => return err,
    };
}

/// Reports the exact owned native vocabulary/ABI version.
pub export fn hvt_abi_version() u32 {
    return c.HVT_NATIVE_VERSION;
}
/// Constructs one stable canonical owner and publishes only on complete success.
pub export fn hvt_create(version: u32, config: ?*const c.hvt_config, out: ?*?*c.hvt_terminal) u32 {
    if (version != c.HVT_NATIVE_VERSION) return c.HVT_VERSION_MISMATCH;
    const slot = out orelse return c.HVT_INVALID_ARGUMENT;
    if (slot.* != null) return c.HVT_INVALID_ARGUMENT;
    const request = config orelse return c.HVT_INVALID_ARGUMENT;
    const value = owner.create(heap, request) catch |err| return failure(err);
    // zig-audit: acknowledge ptr_cast
    // reason: Publish only this complete native Owner as its matching C opaque handle.
    slot.* = @ptrCast(value);
    return c.HVT_OK;
}
/// Clears and releases the exact owner; both forms of null are no-ops.
pub export fn hvt_release(out: ?*?*c.hvt_terminal) void {
    const slot = out orelse return;
    const raw = slot.* orelse return;
    slot.* = null;
    owner.destroy(mutable(raw));
}
/// Opens only a Reader reference; no mutable or lifetime-pinning VT authority.
pub export fn hvt_observation_open(version: u32, raw: ?*c.hvt_terminal, out: ?*?*c.hvt_observation) u32 {
    if (version != c.HVT_NATIVE_VERSION) return c.HVT_VERSION_MISMATCH;
    const slot = out orelse return c.HVT_INVALID_ARGUMENT;
    if (slot.* != null) return c.HVT_INVALID_ARGUMENT;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const reader = owner.openObservation(mutable(value)) catch |err| return failure(err);
    slot.* = bindings.observation.toC(reader);
    return c.HVT_OK;
}
/// Clears one Reader reference; both null forms are harmless, even after teardown.
pub export fn hvt_observation_release(out: ?*?*c.hvt_observation) u32 {
    const slot = out orelse return c.HVT_OK;
    const raw = slot.* orelse return c.HVT_OK;
    slot.* = null;
    bindings.observation.release(bindings.observation.fromC(raw));
    return c.HVT_OK;
}
/// Copies coherent actual viewport metadata without exposing a borrow.
pub export fn hvt_observe(raw: ?*const c.hvt_terminal, history: u32, out: ?*c.hvt_state) u32 {
    const result = out orelse return c.HVT_INVALID_ARGUMENT;
    result.* = std.mem.zeroes(c.hvt_state);
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    result.* = owner.observe(constant(value), history);
    return c.HVT_OK;
}
/// Publishes exact progress only for a complete successful canonical prefix.
pub export fn hvt_feed(raw: ?*c.hvt_terminal, ptr: ?[*]const u8, length: usize, timestamp: u64, out: ?*c.hvt_feed_progress) u32 {
    const result = out orelse return c.HVT_INVALID_ARGUMENT;
    result.* = std.mem.zeroes(c.hvt_feed_progress);
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const bytes = input(ptr, length, c.HVT_MAX_INPUT_BYTES) catch |err| return failure(err);
    result.* = owner.feed(mutable(value), bytes, timestamp) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Atomically resizes topology/pixels/replies; zero pixels preserve existing geometry.
pub export fn hvt_resize(raw: ?*c.hvt_terminal, rows: u16, columns: u16, width: u32, height: u32) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    owner.resize(mutable(value), rows, columns, width, height) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Applies canonical RIS while preserving retained queued work.
pub export fn hvt_reset(raw: ?*c.hvt_terminal) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    owner.reset(mutable(value));
    return c.HVT_OK;
}
/// Services retained animation against caller-owned time.
pub export fn hvt_service_animations(raw: ?*c.hvt_terminal, timestamp: u64, out: ?*c.hvt_animation) u32 {
    const result = out orelse return c.HVT_INVALID_ARGUMENT;
    result.* = std.mem.zeroes(c.hvt_animation);
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    result.* = owner.serviceAnimations(mutable(value), timestamp);
    return c.HVT_OK;
}

fn encode(value: *c.hvt_terminal, event: bindings.Terminal.InputEvent, ptr: ?[*]u8, capacity: usize, written: *usize) u32 {
    const extent = owner.inputCapacity(event) catch |err| return failure(err);
    const buffer = output(ptr, capacity, extent) catch |err| return failure(err);
    written.* = owner.encode(mutable(value), event, buffer) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Encodes one defined physical key after caller-capacity admission.
pub export fn hvt_encode_named_key(raw: ?*c.hvt_terminal, key: u8, action: u8, mods: u8, ptr: ?[*]u8, capacity: usize, out: ?*usize) u32 {
    const written = out orelse return c.HVT_INVALID_ARGUMENT;
    written.* = 0;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const event = bindings.namedInput(key, action, mods) catch |err| return failure(err);
    return encode(value, event, ptr, capacity, written);
}
/// Encodes a validated Unicode physical key without retaining caller storage.
pub export fn hvt_encode_unicode_key(raw: ?*c.hvt_terminal, scalar: u32, action: u8, mods: u8, ptr: ?[*]u8, capacity: usize, out: ?*usize) u32 {
    const written = out orelse return c.HVT_INVALID_ARGUMENT;
    written.* = 0;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const event = bindings.unicodeInput(scalar, action, mods) catch |err| return failure(err);
    return encode(value, event, ptr, capacity, written);
}
/// Rejects undefined mouse metadata and shortage before locator effects.
pub export fn hvt_encode_mouse(raw: ?*c.hvt_terminal, kind: u8, button: u8, mods: u8, buttons: u8, row: i32, column: u16, pixels: u8, x: u32, y: u32, ptr: ?[*]u8, capacity: usize, out: ?*usize) u32 {
    const written = out orelse return c.HVT_INVALID_ARGUMENT;
    written.* = 0;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const event = bindings.mouseInput(kind, button, mods, buttons, row, column, pixels, x, y) catch |err| return failure(err);
    return encode(value, event, ptr, capacity, written);
}
/// Encodes focus reporting only after minimum caller capacity is admitted.
pub export fn hvt_encode_focus(raw: ?*c.hvt_terminal, focus: u8, ptr: ?[*]u8, capacity: usize, out: ?*usize) u32 {
    const written = out orelse return c.HVT_INVALID_ARGUMENT;
    written.* = 0;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const event = bindings.focusInput(focus) catch |err| return failure(err);
    return encode(value, event, ptr, capacity, written);
}
/// Checks both exact paste ranges before forming either slice or encoding.
pub export fn hvt_encode_paste(raw: ?*c.hvt_terminal, ptr: ?[*]const u8, length: usize, target: ?[*]u8, capacity: usize, out: ?*usize) u32 {
    const written = out orelse return c.HVT_INVALID_ARGUMENT;
    written.* = 0;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    if (length > c.HVT_MAX_INPUT_BYTES) return c.HVT_RESOURCE_LIMIT;
    if (length != 0 and ptr == null) return c.HVT_INVALID_ARGUMENT;
    if (capacity != 0 and target == null) return c.HVT_INVALID_ARGUMENT;
    const extent = length + c.HVT_PASTE_EXTRA_BYTES;
    if (capacity < extent) return c.HVT_BUFFER_TOO_SMALL;
    const destination = target orelse return c.HVT_INVALID_ARGUMENT;
    const destination_start = @intFromPtr(destination);
    const destination_end = address(destination_start, extent) catch |err| return failure(err);
    if (ptr) |source| {
        const source_start = @intFromPtr(source);
        const source_end = address(source_start, length) catch |err| return failure(err);
        if (length != 0 and source_start < destination_end and destination_start < source_end)
            return c.HVT_INVALID_ARGUMENT;
    }
    const bytes = input(ptr, length, c.HVT_MAX_INPUT_BYTES) catch |err| return failure(err);
    return encode(value, .{ .paste = bytes }, target, capacity, written);
}
/// Copies every queued byte without consuming or exposing a borrow.
pub export fn hvt_copy_replies(raw: ?*const c.hvt_terminal, ptr: ?[*]u8, capacity: usize, out: ?*usize) u32 {
    const required = out orelse return c.HVT_INVALID_ARGUMENT;
    required.* = 0;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    copyBudget(capacity) catch |err| return failure(err);
    completeSize(owner.copyReplies(constant(value), &.{}, required)) catch |err| return failure(err);
    const buffer = output(ptr, capacity, required.*) catch |err| return failure(err);
    owner.copyReplies(constant(value), buffer, required) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Consumes only an externally delivered prefix; zero preserves revisions.
pub export fn hvt_consume_replies(raw: ?*c.hvt_terminal, count: usize) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    owner.consumeReplies(mutable(value), count) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Copies one scalar/occupancy record from the selected viewport.
pub export fn hvt_copy_cell(raw: ?*const c.hvt_terminal, history: u32, row: u16, column: u16, out: ?*c.hvt_cell) u32 {
    const result = out orelse return c.HVT_INVALID_ARGUMENT;
    result.* = std.mem.zeroes(c.hvt_cell);
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    var cell = std.mem.zeroes(c.hvt_cell);
    bindings.copyCell(owner.observation(constant(value)), history, row, column, &cell) catch |err| return failure(err);
    result.* = cell;
    return c.HVT_OK;
}
/// Copies a bounded retained-history search result with canonical cut semantics.
pub export fn hvt_search(raw: ?*const c.hvt_terminal, ptr: ?[*]const u8, length: usize, reverse: u8, origin: u8, row: i32, column: u16, out: ?*c.hvt_search_match) u32 {
    const result = out orelse return c.HVT_INVALID_ARGUMENT;
    result.* = std.mem.zeroes(c.hvt_search_match);
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    if (reverse > 1 or origin > 1) return c.HVT_INVALID_ARGUMENT;
    const query = input(ptr, length, c.HVT_MAX_SEARCH_QUERY_BYTES) catch |err| return failure(err);
    var match = std.mem.zeroes(c.hvt_search_match);
    owner.search(constant(value), query, reverse == 1, origin == 1, row, column, &match) catch |err| return failure(err);
    result.* = match;
    return c.HVT_OK;
}
/// Expands copied stable selection coordinates using canonical native queries.
pub export fn hvt_expand_selection(raw: ?*const c.hvt_terminal, kind: u8, history: u32, row: i32, column: u16, columns: u16, alternate: u8, out: ?*c.hvt_selection_range) u32 {
    const result = out orelse return c.HVT_INVALID_ARGUMENT;
    result.* = std.mem.zeroes(c.hvt_selection_range);
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    if (alternate > 1) return c.HVT_INVALID_ARGUMENT;
    var range = std.mem.zeroes(c.hvt_selection_range);
    bindings.queries.expandSelection(owner.observation(constant(value)), kind, history, row, column, columns, alternate == 1, &range) catch |err| return failure(err);
    result.* = range;
    return c.HVT_OK;
}
/// Copies complete selected text; bounded shortage leaves caller bytes untouched.
pub export fn hvt_copy_selection(raw: ?*const c.hvt_terminal, start_row: i32, start_column: u16, end_row: i32, end_column: u16, columns: u16, alternate: u8, ptr: ?[*]u8, capacity: usize, out: ?*usize) u32 {
    const written = out orelse return c.HVT_INVALID_ARGUMENT;
    written.* = 0;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    if (alternate > 1) return c.HVT_INVALID_ARGUMENT;
    copyBudget(capacity) catch |err| return failure(err);
    const buffer = output(ptr, capacity, capacity) catch |err| return failure(err);
    written.* = owner.copySelection(constant(value), start_row, start_column, end_row, end_column, columns, alternate == 1, buffer) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Copies a complete URI with exact required bytes and context validation.
pub export fn hvt_copy_hyperlink(raw: ?*const c.hvt_terminal, history: u32, row: i32, column: u16, columns: u16, alternate: u8, ptr: ?[*]u8, capacity: usize, out: ?*usize) u32 {
    const required = out orelse return c.HVT_INVALID_ARGUMENT;
    required.* = 0;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    if (alternate > 1) return c.HVT_INVALID_ARGUMENT;
    copyBudget(capacity) catch |err| return failure(err);
    const observation = owner.observation(constant(value));
    completeSize(bindings.queries.copyHyperlink(observation, history, row, column, columns, alternate == 1, &.{}, required)) catch |err| return failure(err);
    const buffer = output(ptr, capacity, required.*) catch |err| return failure(err);
    bindings.queries.copyHyperlink(observation, history, row, column, columns, alternate == 1, buffer, required) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Copies every row shape or reports exact extent without modifying the array.
pub export fn hvt_copy_row_shapes(raw: ?*const c.hvt_terminal, history: u32, ptr: ?[*]c.hvt_row_shape, capacity: usize, out: ?*usize) u32 {
    const required = out orelse return c.HVT_INVALID_ARGUMENT;
    required.* = 0;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const observation = owner.observation(constant(value));
    required.* = observation.semanticView(history).rows;
    if (capacity != 0 and ptr == null) return c.HVT_INVALID_ARGUMENT;
    if (capacity < required.*) return c.HVT_BUFFER_TOO_SMALL;
    const target = ptr orelse return c.HVT_INVALID_ARGUMENT;
    const bytes = std.math.mul(usize, required.*, @sizeOf(c.hvt_row_shape)) catch return c.HVT_INVALID_ARGUMENT;
    // zig-audit: acknowledge discard
    // reason: Check the complete advertised record extent before creating its typed slice.
    _ = address(@intFromPtr(target), bytes) catch |err| return failure(err);
    const count = bindings.queries.copyRowShapes(observation, history, target[0..required.*]) catch |err| return failure(err);
    std.debug.assert(count == required.*);
    return c.HVT_OK;
}
/// Copies interaction tags without exposing mode storage.
pub export fn hvt_get_interaction(raw: ?*const c.hvt_terminal, out: ?*c.hvt_interaction) u32 {
    const result = out orelse return c.HVT_INVALID_ARGUMENT;
    result.* = std.mem.zeroes(c.hvt_interaction);
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    result.* = bindings.queries.interaction(owner.observation(constant(value)));
    return c.HVT_OK;
}
/// Installs an explicit native OSC 7501 consumer, leaving existing
/// exact-head consequences untouched when disabling future input.
pub export fn hvt_set_program_status_consumer(raw: ?*c.hvt_terminal, enabled: u8) u32 {
    if (enabled > 1) return c.HVT_INVALID_ARGUMENT;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    owner.setProgramStatusConsumer(mutable(value), enabled == 1);
    return c.HVT_OK;
}

/// Copies exact-head facts only; observation does not apply host policy.
pub export fn hvt_request_head(raw: ?*const c.hvt_terminal, out: ?*c.hvt_request) u32 {
    const result = out orelse return c.HVT_INVALID_ARGUMENT;
    result.* = std.mem.zeroes(c.hvt_request);
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    var request = std.mem.zeroes(c.hvt_request);
    bindings.requests.head(owner.observation(constant(value)), &request) catch |err| return failure(err);
    result.* = request;
    return c.HVT_OK;
}
/// Copies one complete exact-head payload, never a terminal borrow.
pub export fn hvt_copy_request_payload(raw: ?*const c.hvt_terminal, id: u64, ptr: ?[*]u8, capacity: usize, out: ?*usize) u32 {
    const required = out orelse return c.HVT_INVALID_ARGUMENT;
    required.* = 0;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    copyBudget(capacity) catch |err| return failure(err);
    const observation = owner.observation(constant(value));
    completeSize(bindings.requests.copyPayload(observation, id, &.{}, required)) catch |err| return failure(err);
    const buffer = output(ptr, capacity, required.*) catch |err| return failure(err);
    bindings.requests.copyPayload(observation, id, buffer, required) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Consumes only an exact non-required FIFO head.
pub export fn hvt_consume_request(raw: ?*c.hvt_terminal, id: u64) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    owner.consumeRequest(mutable(value), id) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Supplies caller-approved clipboard bytes through canonical serialization.
pub export fn hvt_reply_clipboard(raw: ?*c.hvt_terminal, id: u64, ptr: ?[*]const u8, length: usize) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const bytes = input(ptr, length, c.HVT_MAX_INPUT_BYTES) catch |err| return failure(err);
    owner.replyClipboard(mutable(value), id, bytes) catch |err| return failure(err);
    return c.HVT_OK;
}
comptime {
    if (@sizeOf(Terminal.KittyReadScratch) != c.HVT_KITTY_PACKET_BYTES or
        Terminal.kitty_snapshot_limit != c.HVT_KITTY_SNAPSHOT_BYTES or
        Terminal.KittyReadStream.window != c.HVT_KITTY_STREAM_WINDOW or
        Terminal.KittyWriteData.max_bytes != c.HVT_KITTY_WRITE_BYTES)
        @compileError("Review the C clipboard bounds against the canonical owner");
}

fn kittyLocation(tag: u8) Error!Terminal.KittyLocation {
    return switch (tag) {
        c.HVT_KITTY_CLIPBOARD => .clipboard,
        c.HVT_KITTY_PRIMARY => .primary,
        else => error.InvalidArgument,
    };
}
fn locationTag(location: Terminal.KittyLocation) u8 {
    return if (location == .clipboard) c.HVT_KITTY_CLIPBOARD else c.HVT_KITTY_PRIMARY;
}
fn kittyWriteStatus(tag: u8) Error!Terminal.KittyWriteStatus {
    return switch (tag) {
        c.HVT_KITTY_DONE => .DONE,
        c.HVT_KITTY_EIO => .EIO,
        c.HVT_KITTY_EINVAL => .EINVAL,
        c.HVT_KITTY_ENOSYS => .ENOSYS,
        c.HVT_KITTY_EPERM => .EPERM,
        c.HVT_KITTY_EBUSY => .EBUSY,
        c.HVT_KITTY_EFBIG => .EFBIG,
        else => error.InvalidArgument,
    };
}
fn kittyWriteFailure(tag: u8) Error!Terminal.KittyWriteFailure {
    return switch (try kittyWriteStatus(tag)) {
        .DONE => error.InvalidArgument,
        .EIO => .EIO,
        .EINVAL => .EINVAL,
        .ENOSYS => .ENOSYS,
        .EPERM => .EPERM,
        .EBUSY => .EBUSY,
        .EFBIG => .EFBIG,
    };
}
fn span(bytes: []const u8) c.hvt_kitty_span {
    return .{ .bytes = if (bytes.len == 0) null else bytes.ptr, .length = bytes.len };
}
fn descriptorArray(comptime T: type, ptr: ?[*]const T, count: usize) Error![]const T {
    if (count > c.HVT_KITTY_NAMES) return error.ResourceLimit;
    const value = ptr orelse return if (count == 0) &.{} else error.InvalidArgument;
    // zig-audit: acknowledge discard
    // reason: Validate the full logical array extent before reading a record.
    _ = try address(@intFromPtr(value), count * @sizeOf(T));
    return value[0..count];
}
fn kittyNames(ptr: ?[*]const c.hvt_kitty_span, count: usize) Error![][]const u8 {
    const records = try descriptorArray(c.hvt_kitty_span, ptr, count);
    const result = try heap.alloc([]const u8, records.len);
    errdefer heap.free(result);
    var total: usize = 0;
    for (records, result) |record, *name| {
        name.* = try input(record.bytes, record.length, c.HVT_KITTY_CHUNK_BYTES);
        if (name.len >= c.HVT_KITTY_CHUNK_BYTES - total) return error.ResourceLimit;
        total += name.len + 1;
    }
    return result;
}
fn kittyItems(allocator: std.mem.Allocator, ptr: ?[*]const c.hvt_kitty_representation, count: usize, maximum: usize) Error![]Terminal.KittyRepresentation {
    const records = try descriptorArray(c.hvt_kitty_representation, ptr, count);
    const result = try allocator.alloc(Terminal.KittyRepresentation, records.len);
    errdefer allocator.free(result);
    var remaining = maximum;
    for (records, result) |record, *item| {
        item.* = .{ .mime = try input(record.mime.bytes, record.mime.length, c.HVT_KITTY_PACKET_BYTES), .bytes = try input(record.data.bytes, record.data.length, remaining) };
        remaining -= item.bytes.len;
    }
    return result;
}

/// Copy a validated decoded read request without exposing terminal storage.
pub export fn hvt_kitty_read_inspect(raw: ?*const c.hvt_terminal, id: u64, out: ?*c.hvt_kitty_read_info, ptr: ?[*]u8, capacity: usize, required: ?*usize) u32 {
    if (out) |result| result.* = std.mem.zeroes(c.hvt_kitty_read_info);
    if (required) |count| count.* = 0;
    const result = out orelse return c.HVT_INVALID_ARGUMENT;
    const count = required orelse return c.HVT_INVALID_ARGUMENT;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    var scratch: Terminal.KittyReadScratch = undefined;
    defer std.crypto.secureZero(u8, &scratch);
    const request = owner.kittyReadInspect(constant(value), id, &scratch) catch |err| return failure(err);
    const destination = output(ptr, capacity, request.mime_types.len) catch |err| {
        if (err == error.BufferTooSmall) count.* = request.mime_types.len;
        return failure(err);
    };
    @memcpy(destination, request.mime_types);
    count.* = request.mime_types.len;
    result.* = .{ .routing_bytes = @intCast(request.routing_bytes), .location = locationTag(request.location), .fits_snapshot = @intFromBool(request.fitsSnapshot()), .password_present = @intFromBool(request.password_digest != null), .reserved = 0, .password_digest = request.password_digest orelse @splat(0) };
    return c.HVT_OK;
}
/// Return the location of one validated exact-head write start.
pub export fn hvt_kitty_write_inspect(raw: ?*const c.hvt_terminal, id: u64, out: ?*u8) u32 {
    const result = out orelse return c.HVT_INVALID_ARGUMENT;
    result.* = 0;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    result.* = locationTag(owner.kittyWriteInspect(constant(value), id) catch |err| return failure(err));
    return c.HVT_OK;
}
/// Apply canonical fallback refusal to the exact retained Kitty packet.
pub export fn hvt_kitty_decline(raw: ?*c.hvt_terminal, id: u64) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    owner.kittyDecline(mutable(value), id) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Admit opening OK for the caller-selected matching location.
pub export fn hvt_kitty_read_begin(raw: ?*c.hvt_terminal, id: u64, location: u8) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const selected = kittyLocation(location) catch |err| return failure(err);
    owner.kittyReadReply(mutable(value), id, .{ .begin = selected }) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Admit one bounded DATA chunk, retaining cursor on failure.
pub export fn hvt_kitty_read_data(raw: ?*c.hvt_terminal, id: u64, record: ?*const c.hvt_kitty_representation, last: u8) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const chunk = record orelse return c.HVT_INVALID_ARGUMENT;
    if (last > 1) return c.HVT_INVALID_ARGUMENT;
    const mime = input(chunk.mime.bytes, chunk.mime.length, c.HVT_KITTY_PACKET_BYTES) catch |err| return failure(err);
    const bytes = input(chunk.data.bytes, chunk.data.length, c.HVT_KITTY_CHUNK_BYTES) catch |err| return failure(err);
    owner.kittyReadReply(mutable(value), id, .{ .data = .{ .mime = mime, .bytes = bytes, .last = last == 1 } }) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Admit one complete typed inventory chunk in order.
pub export fn hvt_kitty_read_list(raw: ?*c.hvt_terminal, id: u64, ptr: ?[*]const c.hvt_kitty_span, count: usize, last: u8) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    if (last > 1) return c.HVT_INVALID_ARGUMENT;
    const names = kittyNames(ptr, count) catch |err| return failure(err);
    defer heap.free(names);
    owner.kittyReadReply(mutable(value), id, .{ .list = .{ .names = names, .last = last == 1 } }) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Complete a started read or refuse an unstarted read.
pub export fn hvt_kitty_read_status(raw: ?*c.hvt_terminal, id: u64, status: u8) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const reply: Terminal.KittyReadReply = switch (status) {
        c.HVT_KITTY_DONE => .done,
        c.HVT_KITTY_ENOSYS => .unavailable,
        c.HVT_KITTY_EPERM => .denied,
        c.HVT_KITTY_EBUSY => .busy,
        else => return c.HVT_INVALID_ARGUMENT,
    };
    owner.kittyReadReply(mutable(value), id, reply) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Serialize a complete atomic metadata-only reply.
pub export fn hvt_kitty_read_inventory(raw: ?*c.hvt_terminal, id: u64, location: u8, ptr: ?[*]const c.hvt_kitty_span, count: usize) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const selected = kittyLocation(location) catch |err| return failure(err);
    const names = kittyNames(ptr, count) catch |err| return failure(err);
    defer heap.free(names);
    owner.kittyReadInventory(mutable(value), id, selected, names) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Serialize one complete small immutable payload response atomically.
pub export fn hvt_kitty_read_snapshot(raw: ?*c.hvt_terminal, id: u64, location: u8, ptr: ?[*]const c.hvt_kitty_representation, count: usize) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const selected = kittyLocation(location) catch |err| return failure(err);
    const items = kittyItems(heap, ptr, count, c.HVT_KITTY_SNAPSHOT_BYTES) catch |err| return failure(err);
    defer heap.free(items);
    owner.kittyReadSnapshot(mutable(value), id, selected, items) catch |err| return failure(err);
    return c.HVT_OK;
}

// The opaque stream owns converted descriptors, not their payloads. Keep the
// original slice for retirement even when the canonical cursor advances.
const KittyStream = struct { items: []Terminal.KittyRepresentation, stream: Terminal.KittyReadStream };
fn streamOwner(raw: *c.hvt_kitty_read_stream) *KittyStream {
    // zig-audit: acknowledge ptr_cast
    // reason: Only a completed ABI stream allocation is published as this handle.
    // zig-audit: acknowledge align_cast
    // reason: The original allocation preserves the alignment of its concrete owner.
    return @ptrCast(@alignCast(raw));
}
/// Commit a detached stream only after allocation and canonical validation.
pub export fn hvt_kitty_stream_open(version: u32, raw: ?*c.hvt_terminal, id: u64, location: u8, ptr: ?[*]const c.hvt_kitty_representation, count: usize, out: ?*?*c.hvt_kitty_read_stream) u32 {
    return kittyStreamOpen(heap, version, raw, id, location, ptr, count, out);
}

fn kittyStreamOpen(allocator: std.mem.Allocator, version: u32, raw: ?*c.hvt_terminal, id: u64, location: u8, ptr: ?[*]const c.hvt_kitty_representation, count: usize, out: ?*?*c.hvt_kitty_read_stream) u32 {
    if (version != c.HVT_NATIVE_VERSION) return c.HVT_VERSION_MISMATCH;
    const slot = out orelse return c.HVT_INVALID_ARGUMENT;
    if (slot.* != null) return c.HVT_INVALID_ARGUMENT;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const selected = kittyLocation(location) catch |err| return failure(err);
    const items = kittyItems(allocator, ptr, count, std.math.maxInt(u32)) catch |err| return failure(err);
    const result = allocator.create(KittyStream) catch |err| {
        allocator.free(items);
        return failure(err);
    };
    const stream = owner.kittyReadStream(mutable(value), id, selected, items) catch |err| {
        allocator.destroy(result);
        allocator.free(items);
        return failure(err);
    };
    result.* = .{ .items = items, .stream = stream };
    // zig-audit: acknowledge ptr_cast
    // reason: Publish the uniquely owned stream only after complete canonical admission.
    slot.* = @ptrCast(result);
    return c.HVT_OK;
}
fn overlaps(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    // Both complete logical ranges have already passed checked address admission.
    return @intFromPtr(a.ptr) < @intFromPtr(b.ptr) + b.len and @intFromPtr(b.ptr) < @intFromPtr(a.ptr) + a.len;
}
/// Advance one complete-packet window without allocating or touching VT.
pub export fn hvt_kitty_stream_fill(raw: ?*c.hvt_kitty_read_stream, ptr: ?[*]u8, capacity: usize, written: ?*usize, remaining: ?*usize) u32 {
    if (written) |count| count.* = 0;
    if (remaining) |rest| rest.* = 0;
    const count = written orelse return c.HVT_INVALID_ARGUMENT;
    const rest = remaining orelse return c.HVT_INVALID_ARGUMENT;
    const result = streamOwner(raw orelse return c.HVT_INVALID_ARGUMENT);
    const extent: usize = if (result.stream.remaining == 0) 0 else c.HVT_KITTY_STREAM_WINDOW;
    const destination = output(ptr, capacity, extent) catch |err| return failure(err);
    if (extent == 0) return c.HVT_OK;
    for (result.items) |item| if (overlaps(item.mime, destination) or overlaps(item.bytes, destination)) return c.HVT_INVALID_ARGUMENT;
    count.* = result.stream.fill(destination[0..c.HVT_KITTY_STREAM_WINDOW]);
    rest.* = result.stream.remaining;
    return c.HVT_OK;
}
/// Retire only owned descriptor storage after all stream calls end.
pub export fn hvt_kitty_stream_release(out: ?*?*c.hvt_kitty_read_stream) void {
    kittyStreamRelease(heap, out);
}

fn kittyStreamRelease(allocator: std.mem.Allocator, out: ?*?*c.hvt_kitty_read_stream) void {
    const slot = out orelse return;
    const result = streamOwner(slot.* orelse return);
    slot.* = null;
    allocator.free(result.items);
    allocator.destroy(result);
}

/// Start the selected write transaction without performing provider I/O.
pub export fn hvt_kitty_write_begin(raw: ?*c.hvt_terminal, id: u64, location: u8) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const selected = kittyLocation(location) catch |err| return failure(err);
    owner.kittyWriteBegin(mutable(value), id, selected) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Stage exactly one packet, returning canonical continuation progress.
pub export fn hvt_kitty_write_stage(raw: ?*c.hvt_terminal, id: u64, out: ?*u8) u32 {
    const result = out orelse return c.HVT_INVALID_ARGUMENT;
    result.* = 0;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    result.* = switch (owner.kittyWriteStage(mutable(value), id) catch |err| return failure(err)) {
        .ignored => c.HVT_KITTY_IGNORED,
        .staged => c.HVT_KITTY_STAGED,
        .ready => c.HVT_KITTY_READY,
        .aborted => c.HVT_KITTY_ABORTED,
    };
    return c.HVT_OK;
}
/// Copy prepared metadata without lending live terminal storage.
pub export fn hvt_kitty_write_prepared(raw: ?*const c.hvt_terminal, id: u64, out: ?*c.hvt_kitty_write_info) u32 {
    const result = out orelse return c.HVT_INVALID_ARGUMENT;
    result.* = std.mem.zeroes(c.hvt_kitty_write_info);
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    result.* = owner.kittyWritePrepared(constant(value), id) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Move complete payload ownership once before acknowledging success.
pub export fn hvt_kitty_write_take(version: u32, raw: ?*c.hvt_terminal, id: u64, out: ?*?*c.hvt_kitty_write_data) u32 {
    if (version != c.HVT_NATIVE_VERSION) return c.HVT_VERSION_MISMATCH;
    const slot = out orelse return c.HVT_INVALID_ARGUMENT;
    if (slot.* != null) return c.HVT_INVALID_ARGUMENT;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const result = owner.kittyWriteTake(mutable(value), id, heap) catch |err| return failure(err);
    // zig-audit: acknowledge ptr_cast
    // reason: Publish only the independently owned canonical completed payload.
    slot.* = @ptrCast(result);
    return c.HVT_OK;
}
fn writeData(raw: *const c.hvt_kitty_write_data) *const Terminal.KittyWriteData {
    // zig-audit: acknowledge ptr_cast
    // reason: The C handle is the matching moved canonical allocation, lent immutably.
    // zig-audit: acknowledge align_cast
    // reason: The constructor allocation preserves the original data-owner alignment.
    return @ptrCast(@alignCast(raw));
}
/// Copy immutable moved-data location and inventory extent.
pub export fn hvt_kitty_write_info_read(raw: ?*const c.hvt_kitty_write_data, out: ?*c.hvt_kitty_write_info) u32 {
    const result = out orelse return c.HVT_INVALID_ARGUMENT;
    result.* = std.mem.zeroes(c.hvt_kitty_write_info);
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    result.* = owner.kittyWriteInfo(writeData(value).view());
    return c.HVT_OK;
}
/// Lend one exact immutable moved-data representation until release.
pub export fn hvt_kitty_write_entry(raw: ?*const c.hvt_kitty_write_data, index: usize, out: ?*c.hvt_kitty_representation) u32 {
    const result = out orelse return c.HVT_INVALID_ARGUMENT;
    result.* = std.mem.zeroes(c.hvt_kitty_representation);
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const entry = writeData(value).view().entry(index) orelse return c.HVT_INVALID_ARGUMENT;
    result.* = .{ .mime = span(entry.mime), .data = span(entry.bytes) };
    return c.HVT_OK;
}
/// Release the independent moved payload and clear the handle slot.
pub export fn hvt_kitty_write_release(out: ?*?*c.hvt_kitty_write_data) void {
    const slot = out orelse return;
    const raw = slot.* orelse return;
    slot.* = null;
    // zig-audit: acknowledge const_cast
    // reason: This exclusive release regains the original mutable allocation after all immutable views end.
    const value = @constCast(writeData(raw));
    value.deinit();
    heap.destroy(value);
}
/// Serialize a caller-recorded provider result at the exact final head.
pub export fn hvt_kitty_write_ack(raw: ?*c.hvt_terminal, id: u64, status: u8) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const selected = kittyWriteStatus(status) catch |err| return failure(err);
    owner.kittyWriteAck(mutable(value), id, selected) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Reject one validated pending write start.
pub export fn hvt_kitty_write_reject(raw: ?*c.hvt_terminal, id: u64, status: u8) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const selected = kittyWriteFailure(status) catch |err| return failure(err);
    owner.kittyWriteReject(mutable(value), id, selected) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Retire write staging and serialize its retained first failure.
pub export fn hvt_kitty_write_abort(raw: ?*c.hvt_terminal, status: u8, out: ?*u8) u32 {
    const result = out orelse return c.HVT_INVALID_ARGUMENT;
    result.* = 0;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const selected = kittyWriteFailure(status) catch |err| return failure(err);
    result.* = @intFromBool(owner.kittyWriteAbort(mutable(value), selected) catch |err| return failure(err));
    return c.HVT_OK;
}
/// Retire staging on host transport loss without a reply.
pub export fn hvt_kitty_write_abandon(raw: ?*c.hvt_terminal) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    owner.kittyWriteAbandon(mutable(value));
    return c.HVT_OK;
}
/// Install explicit mode-5522 consumer capability; no permission grant.
pub export fn hvt_set_paste_event_consumer(raw: ?*c.hvt_terminal, enabled: u8) u32 {
    if (enabled > 1) return c.HVT_INVALID_ARGUMENT;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    owner.setPasteEventConsumer(mutable(value), enabled == 1);
    return c.HVT_OK;
}
/// Copy the canonical reset epoch independently of retained request identity.
pub export fn hvt_reset_generation(raw: ?*const c.hvt_terminal, out: ?*u64) u32 {
    const result = out orelse return c.HVT_INVALID_ARGUMENT;
    result.* = 0;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    result.* = owner.observation(constant(value)).resetSequence();
    return c.HVT_OK;
}
/// Copy the active gesture generation, or zero when inactive.
pub export fn hvt_paste_event_generation(raw: ?*const c.hvt_terminal, out: ?*u64) u32 {
    const result = out orelse return c.HVT_INVALID_ARGUMENT;
    result.* = 0;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    result.* = owner.pasteEventGeneration(constant(value)) orelse 0;
    return c.HVT_OK;
}
/// Encode complete notification bytes for a still-active generation.
pub export fn hvt_encode_kitty_paste(raw: ?*const c.hvt_terminal, generation: u64, location: u8, ptr: ?[*]const c.hvt_kitty_span, count: usize, password: ?[*]const u8, password_len: usize, target: ?[*]u8, capacity: usize, required: ?*usize) u32 {
    const result = required orelse return c.HVT_INVALID_ARGUMENT;
    result.* = 0;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const selected = kittyLocation(location) catch |err| return failure(err);
    if (password_len != c.HVT_KITTY_PASSWORD_BYTES) return c.HVT_INVALID_ARGUMENT;
    const secret = input(password, password_len, c.HVT_KITTY_PASSWORD_BYTES) catch |err| return failure(err);
    const names = kittyNames(ptr, count) catch |err| return failure(err);
    defer heap.free(names);
    const bytes = owner.encodeKittyPaste(constant(value), generation, heap, selected, names, secret[0..c.HVT_KITTY_PASSWORD_BYTES]) catch |err| return failure(err);
    defer {
        std.crypto.secureZero(u8, bytes);
        heap.free(bytes);
    }
    const destination = output(target, capacity, bytes.len) catch |err| {
        if (err == error.BufferTooSmall) result.* = bytes.len;
        return failure(err);
    };
    @memcpy(destination, bytes);
    result.* = bytes.len;
    return c.HVT_OK;
}

/// Supplies a matching pointer query response without retaining caller bytes.
pub export fn hvt_reply_pointer_shape(raw: ?*c.hvt_terminal, id: u64, ptr: ?[*]const u8, length: usize) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const bytes = input(ptr, length, c.HVT_MAX_INPUT_BYTES) catch |err| return failure(err);
    owner.replyPointerShape(mutable(value), id, bytes) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Validates preference before invoking the exact typed reply.
pub export fn hvt_reply_color_preference(raw: ?*c.hvt_terminal, id: u64, preference: u8) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const selected: bindings.Terminal.ColorSchemePreference = switch (preference) {
        c.HVT_COLOR_DARK => .dark,
        c.HVT_COLOR_LIGHT => .light,
        else => return c.HVT_INVALID_ARGUMENT,
    };
    owner.replyColorPreference(mutable(value), id, selected) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Supplies a defined container state, preserving type/identity rejection.
pub export fn hvt_reply_container_state(raw: ?*c.hvt_terminal, id: u64, state: u8) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const reply: bindings.Terminal.ContainerReply = .{ .state = switch (state) {
        c.HVT_CONTAINER_STATE_NORMAL => .normal,
        c.HVT_CONTAINER_STATE_ICONIFIED => .iconified,
        else => return c.HVT_INVALID_ARGUMENT,
    } };
    owner.replyContainer(mutable(value), id, reply) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Serializes native window position through VT-owned grammar.
pub export fn hvt_reply_container_position(raw: ?*c.hvt_terminal, id: u64, x: u32, y: u32) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    owner.replyContainer(mutable(value), id, .{ .position = .{ .x = x, .y = y } }) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Serializes native screen dimensions through VT-owned grammar.
pub export fn hvt_reply_container_screen_cells(raw: ?*c.hvt_terminal, id: u64, rows: u32, columns: u32) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    owner.replyContainer(mutable(value), id, .{ .screen_cells = .{ .rows = rows, .cols = columns } }) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Supplies bounded icon-title bytes only to the matching typed request.
pub export fn hvt_reply_container_icon_title(raw: ?*c.hvt_terminal, id: u64, ptr: ?[*]const u8, length: usize) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const bytes = input(ptr, length, c.HVT_MAX_INPUT_BYTES) catch |err| return failure(err);
    owner.replyContainer(mutable(value), id, .{ .icon_title = bytes }) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Explicitly declines a matching container query without fabricating state.
pub export fn hvt_decline_container(raw: ?*c.hvt_terminal, id: u64) u32 {
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    owner.declineContainer(mutable(value), id) catch |err| return failure(err);
    return c.HVT_OK;
}

/// Copies canonical graphics through VT's optional native graphics helper.
pub export fn hvt_copy_graphics(raw: ?*const c.hvt_terminal, history: u32, images: ?[*]c.hvt_image, image_capacity: usize, placements: ?[*]c.hvt_image_placement, placement_capacity: usize, out: ?*c.hvt_graphics) u32 {
    const result = out orelse return c.HVT_INVALID_ARGUMENT;
    result.* = std.mem.zeroes(c.hvt_graphics);
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    bindings.graphics.copyManifest(owner.observation(constant(value)), history, images, image_capacity, placements, placement_capacity, result) catch |err| return failure(err);
    return c.HVT_OK;
}
/// Copies exact current image bytes, never a terminal-owned pointer.
pub export fn hvt_copy_image_pixels(raw: ?*const c.hvt_terminal, revision: u64, id: u32, generation: u64, bytes: ?[*]u8, capacity: usize, out: ?*usize) u32 {
    const required = out orelse return c.HVT_INVALID_ARGUMENT;
    required.* = 0;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    bindings.graphics.copyPixels(owner.observation(constant(value)), revision, id, generation, bytes, capacity, required) catch |err| return failure(err);
    return c.HVT_OK;
}

/// Allocates an immutable canonical logical-output result independent of source lifetime.
pub export fn hvt_output_open(version: u32, raw: ?*const c.hvt_terminal, cursor: u64, max_entries: u16, max_bytes: usize, out: ?*?*c.hvt_output) u32 {
    if (version != c.HVT_NATIVE_VERSION) return c.HVT_VERSION_MISMATCH;
    const slot = out orelse return c.HVT_INVALID_ARGUMENT;
    if (slot.* != null) return c.HVT_INVALID_ARGUMENT;
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    const result = bindings.logical_output.create(heap, owner.observation(constant(value)), cursor, max_entries, max_bytes) catch |err| return failure(err);
    // zig-audit: acknowledge ptr_cast
    // reason: Only the exact VT-owned immutable result is published as its matching C handle.
    slot.* = @ptrCast(result);
    return c.HVT_OK;
}
/// Returns immutable result-owned spans; zeros fixed output before null rejection.
pub export fn hvt_output_read(raw: ?*const c.hvt_output, out: ?*c.hvt_output_view) u32 {
    const result = out orelse return c.HVT_INVALID_ARGUMENT;
    result.* = std.mem.zeroes(c.hvt_output_view);
    const value = raw orelse return c.HVT_INVALID_ARGUMENT;
    // zig-audit: acknowledge ptr_cast
    // reason: The matching C result handle lends only the exact optional native Owner.
    result.* = bindings.logical_output.read(@ptrCast(value));
    return c.HVT_OK;
}
/// Clears and releases one result after all immutable borrows end; nulls are no-ops.
pub export fn hvt_output_release(out: ?*?*c.hvt_output) void {
    const slot = out orelse return;
    const value = slot.* orelse return;
    slot.* = null;
    // zig-audit: acknowledge ptr_cast
    // reason: Only constructor-owned result handles enter the exact native destructor.
    bindings.logical_output.destroy(@ptrCast(value));
}

test "C detached clipboard stream allocation rollback preserves the exact request and null slot" {
    const t = std.testing;
    const config = c.hvt_config{ .rows = 2, .columns = 8, .history_rows = 4, .reserved = 0, .cell_width = 8, .cell_height = 16 };
    for (std.enums.values(Terminal.KittyLocation)) |location| for (0..2) |offset| {
        var raw: ?*c.hvt_terminal = null;
        try t.expectEqual(@as(u32, c.HVT_OK), hvt_create(c.HVT_NATIVE_VERSION, &config, &raw));
        defer hvt_release(&raw);
        const value = mutable(raw.?);
        const packet: []const u8 = if (location == .primary) "\x1b]5522;type=read:loc=primary:id=a/b+;YSB4IGI=\x07" else "\x1b]5522;type=read:id=a/b+;YSB4IGI=\x07";
        const successor = "\x1b]5522;type=read:id=next;YQ==\x07";
        for ([_][]const u8{ "\x1b[5n", packet, successor }) |bytes| {
            const progress = try owner.feed(value, bytes, 1);
            try t.expectEqual(@as(u32, c.HVT_INPUT_READY), progress.input_block);
            try t.expectEqual(bytes.len, progress.consumed);
        }
        const head = owner.observation(value).consequenceHead().?.id();
        var items = [_]c.hvt_kitty_representation{
            .{ .mime = span("a"), .data = span("\x00\xff") },
            .{ .mime = span("x"), .data = span("") },
            .{ .mime = span("b"), .data = span("Q") },
        };
        var failing = t.FailingAllocator.init(t.allocator, .{});
        const allocator = failing.allocator();
        var stream: ?*c.hvt_kitty_read_stream = null;
        defer kittyStreamRelease(allocator, &stream);
        const before = owner.observe(value, 0);
        const selected = locationTag(location);

        // The real earlier reply prevents canonical admission. Both adapter
        // allocations must retire before the caller may retry.
        try t.expectEqual(@as(u32, c.HVT_RESOURCE_LIMIT), kittyStreamOpen(allocator, c.HVT_NATIVE_VERSION, raw, head, selected, &items, items.len, &stream));
        try t.expect(stream == null);
        try t.expectEqual(@as(usize, 2), failing.alloc_index);
        try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try t.expectEqualDeep(before, owner.observe(value, 0));
        try t.expectEqual(head, owner.observation(value).consequenceHead().?.id());
        var prior: [4]u8 = undefined;
        var count: usize = 0;
        try owner.copyReplies(value, &prior, &count);
        try t.expectEqualStrings("\x1b[0n", prior[0..count]);
        try owner.consumeReplies(value, count);
        const drained = owner.observe(value, 0);

        // No canonical pressure remains. Fail descriptor allocation or
        // handle allocation, proving that neither reaches the take.
        const allocation_start = failing.alloc_index;
        failing.fail_index = allocation_start + offset;
        try t.expectEqual(@as(u32, c.HVT_OUT_OF_MEMORY), kittyStreamOpen(allocator, c.HVT_NATIVE_VERSION, raw, head, selected, &items, items.len, &stream));
        try t.expect(failing.has_induced_failure and stream == null);
        try t.expectEqual(allocation_start + offset, failing.alloc_index);
        try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try t.expectEqualDeep(drained, owner.observe(value, 0));
        try t.expectEqual(head, owner.observation(value).consequenceHead().?.id());
        try t.expectEqualStrings(packet[7 .. packet.len - 1], owner.observation(value).consequenceHead().?.clipboard.payload);
        try owner.copyReplies(value, &prior, &count);
        try t.expectEqual(@as(usize, 0), count);

        failing.fail_index = std.math.maxInt(usize);
        try t.expectEqual(@as(u32, c.HVT_REQUEST_MISMATCH), kittyStreamOpen(allocator, c.HVT_NATIVE_VERSION, raw, head, selected, &items, items.len - 1, &stream));
        try t.expect(stream == null);
        try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try t.expectEqualDeep(drained, owner.observe(value, 0));
        try t.expectEqual(head, owner.observation(value).consequenceHead().?.id());

        const retry_start = failing.alloc_index;
        try t.expectEqual(@as(u32, c.HVT_OK), kittyStreamOpen(allocator, c.HVT_NATIVE_VERSION, raw, head, selected, &items, items.len, &stream));
        try t.expectEqual(retry_start + 2, failing.alloc_index);
        try t.expectEqual(items.len * @sizeOf(Terminal.KittyRepresentation) + @sizeOf(KittyStream), failing.allocated_bytes - failing.freed_bytes);
        try t.expectEqual(head + 1, owner.observation(value).consequenceHead().?.id());
        try t.expectEqualStrings(successor[7 .. successor.len - 1], owner.observation(value).consequenceHead().?.clipboard.payload);
        try t.expectEqual(items[0].data.bytes.?, streamOwner(stream.?).items[0].bytes.ptr);
        @memset(&items, std.mem.zeroes(c.hvt_kitty_representation));
        hvt_release(&raw);

        // Source and caller descriptor storage are gone. The immutable
        // payload borrows and copied route remain; fill cannot allocate.
        failing.fail_index = failing.alloc_index;
        var expected: [256]u8 = undefined;
        const wire = try std.fmt.bufPrint(&expected, "\x1b]5522;type=read:status=OK{s}:id=ab+\x1b\\" ++
            "\x1b]5522;type=read:status=DATA:id=ab+:mime=YQ==;AP8=\x1b\\" ++
            "\x1b]5522;type=read:status=DATA:id=ab+:mime=Yg==;UQ==\x1b\\" ++
            "\x1b]5522;type=read:status=DONE:id=ab+\x1b\\", .{if (location == .primary) ":loc=primary" else ""});
        var bytes: [c.HVT_KITTY_STREAM_WINDOW + 1]u8 = @splat(0xa5);
        var remaining: usize = 0;
        try t.expectEqual(@as(u32, c.HVT_OK), hvt_kitty_stream_fill(stream, &bytes, c.HVT_KITTY_STREAM_WINDOW, &count, &remaining));
        try t.expectEqualStrings(wire, bytes[0..count]);
        try t.expectEqual(@as(usize, 0), remaining);
        try t.expectEqual(@as(u8, 0xa5), bytes[count]);
        try t.expectEqual(retry_start + 2, failing.alloc_index);
        try t.expectEqual(@as(u32, c.HVT_OK), hvt_kitty_stream_fill(stream, null, 0, &count, &remaining));
        try t.expect(count == 0 and remaining == 0);
        kittyStreamRelease(allocator, &stream);
        kittyStreamRelease(allocator, &stream);
        kittyStreamRelease(allocator, null);
        try t.expect(stream == null);
        try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    };
}
