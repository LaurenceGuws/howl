//! Clipboard grammar, bounded Base64 codec, and child-directed replies.
//!
//! Terminal composition retains validated occurrences through `consequences.zig`;
//! this owner classifies borrowed OSC 52 payloads and performs exact codec work.

const std = @import("std");
const consequences = @import("consequences.zig");
const replies = @import("replies.zig");
const grammar = @import("vt_clipboard_grammar");

/// OSC 52 names four standard selections and eight numbered cut buffers.
const selection_bytes_max = grammar.maximum_selection_bytes;
/// One query reply fits regardless of selection length and seven-bit framing.
const query_reply_bytes_max: u32 =
    ((replies.max_bytes - selection_bytes_max - 8) / 4) * 3;

/// Borrows one validated OSC 52 occurrence until its parser payload changes.
pub const ParsedRequest = struct {
    selection: []const u8,
    data: []const u8,
    kind: consequences.ClipboardRequestKind,
};

/// Reports malformed syntax, unsupported query input, invalid Base64, or allocation failure.
pub const DecodeError = error{
    InvalidCharacter,
    InvalidOsc52Payload,
    InvalidPadding,
    OutOfMemory,
    UnsupportedOsc52Query,
};

/// Reports malformed syntax or unsupported query input while measuring decoded bytes.
pub const SizeError = error{
    InvalidOsc52Payload,
    InvalidPadding,
    UnsupportedOsc52Query,
};

/// Reports allocation or either exact retained-reply bound.
pub const QueryReplyError = error{ OutOfMemory, ReplyLimit, ConsequenceLimit };

const IntoError = error{
    InvalidCharacter,
    InvalidOsc52Payload,
    InvalidPadding,
    ShortBuffer,
    UnsupportedOsc52Query,
};

comptime {
    std.debug.assert(query_reply_bytes_max < replies.max_bytes);
}

/// Classifies one complete OSC 52 payload and validates replacement Base64.
pub fn parse(raw: []const u8) ?ParsedRequest {
    const request = grammar.parse(raw) orelse return null;
    return projected(request);
}

/// Allocates and decodes one validated OSC 52 replacement into caller ownership.
pub fn decodeSet(allocator: std.mem.Allocator, raw: []const u8) DecodeError![]u8 {
    const decoded_len = try decodedSetSize(raw);
    const output = try allocator.alloc(u8, @intCast(decoded_len));
    errdefer allocator.free(output);
    std.debug.assert(output.len == decoded_len);
    const written = decodeSetInto(raw, output) catch |failure| switch (failure) {
        // zig-audit: acknowledge unreachable
        // reason: decodeSet allocated the exact length measured from these unchanged request bytes before calling decodeSetInto.
        error.ShortBuffer => unreachable,
        error.InvalidCharacter => return error.InvalidCharacter,
        error.InvalidOsc52Payload => return error.InvalidOsc52Payload,
        error.InvalidPadding => return error.InvalidPadding,
        error.UnsupportedOsc52Query => return error.UnsupportedOsc52Query,
    };
    std.debug.assert(written == decoded_len);
    return output;
}

/// Measures decoded replacement bytes without allocating or accepting a query.
pub fn decodedSetSize(raw: []const u8) SizeError!u64 {
    const request = parseEnvelope(raw) orelse return error.InvalidOsc52Payload;
    if (request.kind == .query) return error.UnsupportedOsc52Query;
    return @intCast(try decodedBase64Size(request.data));
}

/// Appends one caller-approved query reply as an atomic OSC transaction.
pub fn appendQueryReply(
    output: *replies.Buffer,
    allocator: std.mem.Allocator,
    selection: []const u8,
    bytes: []const u8,
) QueryReplyError!void {
    if (bytes.len > query_reply_bytes_max) return error.ConsequenceLimit;
    const encoded_len = std.base64.standard.Encoder.calcSize(bytes.len);
    const prefix_len = std.math.add(usize, 4, selection.len) catch
        return error.ConsequenceLimit;
    const payload_len = std.math.add(usize, prefix_len, encoded_len) catch
        return error.ConsequenceLimit;
    if (payload_len > replies.max_bytes) return error.ReplyLimit;
    const payload = try allocator.alloc(u8, payload_len);
    defer allocator.free(payload);
    @memcpy(payload[0..3], "52;");
    @memcpy(payload[3 .. 3 + selection.len], selection);
    payload[prefix_len - 1] = ';';
    const encoded = std.base64.standard.Encoder.encode(payload[prefix_len..], bytes);
    std.debug.assert(encoded.len == encoded_len);
    try output.appendString(.terminal, .osc, payload);
}

/// The two distinct caller-owned clipboard locations.
pub const KittyLocation = enum { clipboard, primary };

/// Caller scratch for decoding the bounded request, never clipboard storage.
pub const KittyReadScratch = [consequences.retained_packet_bytes_max]u8;
/// Borrows decoded requested MIME names from caller scratch.
pub const KittyReadRequest = struct {
    location: KittyLocation,
    mime_types: []const u8,
    routing_bytes: usize,
    /// Digest of a nonempty password with a nonempty validated name. No authority is implied.
    password_digest: ?[32]u8,

    /// The same separators apply to consent, responses and streaming.
    pub fn names(self: KittyReadRequest) std.mem.TokenIterator(u8, .any) {
        return std.mem.tokenizeAny(u8, self.mime_types, mime_whitespace);
    }

    /// Reserve for one DATA per requested type plus at most two extra
    /// chunks anywhere in the aggregate. Each repeats the original route.
    pub fn fitsSnapshot(self: KittyReadRequest) bool {
        if (self.routing_bytes > consequences.retained_packet_bytes_max or self.mime_types.len > consequences.retained_packet_bytes_max) return false;
        const encoder = std.base64.standard.Encoder;
        var types = self.names();
        const extra = snapshot_limit / max_read_chunk - 1;
        var packets: usize = extra;
        var longest: usize = 0;
        var metadata: usize = 0;
        while (types.next()) |name| {
            const encoded = encoder.calcSize(name.len);
            longest = @max(longest, encoded);
            metadata += encoded;
            packets += 1;
        }
        metadata += longest * extra;
        // Seven-bit OSC/ST, longest fixed header, unfiltered id and
        // up to one extra Base64 quartet per independently padded chunk.
        const header = "\x1b]5522;type=read:status=DATA:id=:mime=;\x1b\\".len + self.routing_bytes;
        const opening_extra: usize = if (self.location == .primary) ":loc=primary".len else 0;
        return opening_extra + (packets + 2) * header + metadata + encoder.calcSize(snapshot_limit) + packets * 4 <= replies.max_bytes;
    }
};

/// One caller-owned result for each requested type in order.
pub const Representation = struct { mime: []const u8, bytes: []const u8 };
/// Aggregate decoded limit for one atomically queued read response.
pub const snapshot_limit = 3 * max_read_chunk;
/// One atomic response step. Caller owns all data and retries only the
/// step rejected by reply pressure or allocation failure.
pub const KittyReadReply = union(enum) {
    begin: KittyLocation,
    data: struct { mime: []const u8, bytes: []const u8, last: bool },
    list: struct { names: []const []const u8, last: bool },
    done,
    unavailable,
    denied,
    busy,
};
/// An invalid caller response cannot change the admitted stream.
pub const KittyReadError = replies.AppendError || error{InvalidClipboardResponse};
/// Originating protocol bound before Base64 encoding.
const max_read_chunk = 4096;
const mime_whitespace = " \t\r\n\x0b\x0c";
const KittyOperation = enum { read, write };
const KittyStatus = enum { OK, DATA, DONE, ENOSYS, EPERM, EBUSY, EINVAL, EIO, EFBIG };
const KittyStart = struct {
    kind: KittyOperation,
    id: []const u8,
    valid: bool,
    password_digest: ?[32]u8 = null,
    paste_password: ?*const [32]u8 = null,
    location: KittyLocation,
    mime_types: []const u8,
};

// Validate complete encoded strings without repairing malformed wire bytes.
// Write-data fragments are deliberately not decoded here: no write has been
// admitted by the caller that selects this refusal lane.
fn encodedText(data: []const u8, scratch: []u8) ?[]const u8 {
    if (data.len % 4 != 0) return null;
    const decoder = std.base64.standard.Decoder;
    const count = decoder.calcSizeForSlice(data) catch return null;
    if (count > scratch.len) return null;
    decoder.decode(scratch[0..count], data) catch return null;
    const decoded = scratch[0..count];
    if (!std.unicode.utf8ValidateSlice(decoded)) return null;
    return decoded;
}

// Classify only unambiguous known start metadata. A malformed structural
// envelope cannot supply a reliable routing identity; ignore it. A recognized
// write with invalid encoded metadata or unexpected data gets EINVAL.
fn kittyStart(raw: []const u8, scratch: *KittyReadScratch) ?KittyStart {
    const separator = std.mem.indexOfScalar(u8, raw, ';') orelse raw.len;
    const data = if (separator == raw.len) "" else raw[separator + 1 ..];
    var fields = std.mem.splitScalar(u8, raw[0..separator], ':');
    var kind: ?KittyOperation = null;
    var id: []const u8 = "";
    var seen: u8 = 0;
    var valid = true;
    var location: KittyLocation = .clipboard;
    var named = false;
    var password: ?[32]u8 = null;
    while (fields.next()) |field| {
        const equals = std.mem.indexOfScalar(u8, field, '=') orelse return null;
        const key = field[0..equals];
        const value = field[equals + 1 ..];
        const slot: u3 = if (std.mem.eql(u8, key, "type")) blk: {
            kind = if (std.mem.eql(u8, value, "read")) .read else if (std.mem.eql(u8, value, "write")) .write else return null;
            break :blk 0;
        } else if (std.mem.eql(u8, key, "id")) blk: {
            id = value;
            break :blk 1;
        } else if (std.mem.eql(u8, key, "loc")) blk: {
            if (std.mem.eql(u8, value, "primary"))
                location = .primary
            else
                valid = false;
            break :blk 2;
        } else if (std.mem.eql(u8, key, "name")) blk: {
            if (encodedText(value, scratch) == null) valid = false;
            named = value.len != 0;
            break :blk 3;
        } else if (std.mem.eql(u8, key, "pw")) blk: {
            if (encodedText(value, scratch)) |decoded| {
                if (decoded.len != 0) {
                    var digest: [32]u8 = undefined;
                    std.crypto.hash.sha2.Sha256.hash(decoded, &digest, .{});
                    password = digest;
                }
            } else valid = false;
            std.crypto.secureZero(u8, scratch[0..@min(value.len, scratch.len)]);
            break :blk 4;
        } else return null;
        const bit = @as(u8, 1) << slot;
        if (seen & bit != 0) return null;
        seen |= bit;
    }
    const operation = kind orelse return null;
    var mime_types: []const u8 = "";
    switch (operation) {
        .read => {
            mime_types = encodedText(data, scratch) orelse return null;
            if (std.mem.trim(u8, mime_types, mime_whitespace).len == 0) return null;
            for (mime_types) |byte| {
                if ((byte < 0x20 and !std.ascii.isWhitespace(byte)) or byte == 0x7f) return null;
            }
        },
        .write => if (data.len != 0) {
            valid = false;
        },
    }
    return .{ .kind = operation, .id = id, .valid = valid, .password_digest = if (named) password else null, .location = location, .mime_types = mime_types };
}

/// Returns the validated read location and decoded MIME list in caller scratch.
pub fn inspectKittyRead(raw: []const u8, scratch: *KittyReadScratch) ?KittyReadRequest {
    const request = kittyStart(raw, scratch) orelse return null;
    if (request.kind != .read or !request.valid) return null;
    return readRequest(request);
}

fn readRequest(request: KittyStart) KittyReadRequest {
    return .{ .location = request.location, .mime_types = request.mime_types, .routing_bytes = request.id.len, .password_digest = request.password_digest };
}

fn routeByte(byte: u8) bool {
    return switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '+', '.' => true,
        else => false,
    };
}

// Serialize the response through one bounded owner for both positive and
// negative paths. A caller-selected MIME token comes from the original
// request (or the special period), so encoded metadata is also bounded.
fn appendKittyResponse(output: *replies.Buffer, request: KittyStart, status: KittyStatus, mime: []const u8, data: []const u8) replies.AppendError!void {
    const encoder = std.base64.standard.Encoder;
    var response: [consequences.retained_packet_bytes_max + 128 + encoder.calcSize(consequences.retained_packet_bytes_max) + encoder.calcSize(max_read_chunk)]u8 = undefined;
    const header = std.fmt.bufPrint(&response, "5522;type={s}:status={s}{s}", .{
        @tagName(request.kind),
        @tagName(status),
        if (request.kind == .read and status == .OK and request.location == .primary) ":loc=primary" else "",
    }) catch return error.ReplyLimit;
    const id_start = header.len + ":id=".len;
    var end = id_start;
    for (request.id) |byte| {
        if (!routeByte(byte)) continue;
        response[end] = byte;
        end += 1;
    }
    if (end == id_start)
        end = header.len
    else
        @memcpy(response[header.len..id_start], ":id=");
    if (mime.len != 0) {
        @memcpy(response[end..][0..6], ":mime=");
        end += 6;
        end += encoder.encode(response[end..], mime).len;
    }
    if (request.paste_password) |pw| {
        @memcpy(response[end..][0..4], ":pw=");
        end += 4;
        end += encoder.encode(response[end..], pw).len;
    }
    if (data.len != 0) {
        response[end] = ';';
        end += 1;
        end += encoder.encode(response[end..], data).len;
    }
    try output.appendString(.kitty, .osc, response[0..end]);
}

fn appendInventory(output: *replies.Buffer, request: KittyStart, names: []const []const u8) KittyReadError!void {
    var bytes: [max_read_chunk]u8 = undefined;
    var used: usize = 0;
    for (names) |name| {
        if (name.len >= bytes.len - used or !validMimeName(name)) return error.InvalidClipboardResponse;
        @memcpy(bytes[used..][0..name.len], name);
        used += name.len;
        bytes[used] = ' ';
        used += 1;
    }
    if (used != 0) bytes[used - 1] = '\n';
    try appendKittyResponse(output, request, .DATA, ".", bytes[0..used]);
}

/// Encode a user-triggered, unrouted listing. The caller supplies a fresh
/// printable UTF-8 password and owns the returned allocation.
pub fn encodePaste(allocator: std.mem.Allocator, location: KittyLocation, names: []const []const u8, password: *const [32]u8) KittyReadError![]u8 {
    if (!std.unicode.utf8ValidateSlice(password)) return error.InvalidClipboardResponse;
    var output = replies.Buffer.init(allocator);
    defer output.deinit();
    const request: KittyStart = .{ .kind = .read, .id = "", .valid = true, .location = location, .mime_types = ".", .paste_password = password };
    try appendKittyResponse(&output, request, .OK, "", "");
    try appendInventory(&output, request, names);
    try appendKittyResponse(&output, request, .DONE, "", "");
    return output.toOwnedSlice();
}

// Validate every representation before committing the FIFO head. Empty
// items stand for unavailable or empty types in their exact requested slot.
fn validateSnapshot(raw: []const u8, location: KittyLocation, items: []const Representation, scratch: *KittyReadScratch) KittyReadError!KittyStart {
    if (raw.len > consequences.retained_packet_bytes_max) return error.InvalidClipboardResponse;
    const request = kittyStart(raw, scratch) orelse return error.InvalidClipboardResponse;
    if (!request.valid or request.kind != .read or request.location != location) return error.InvalidClipboardResponse;
    var types = readRequest(request).names();
    var remaining: usize = std.math.maxInt(u32);
    for (items) |item| {
        const name = types.next() orelse return error.InvalidClipboardResponse;
        if (!std.mem.eql(u8, name, item.mime) or !validMimeName(name) or item.bytes.len > remaining) return error.InvalidClipboardResponse;
        remaining -= item.bytes.len;
    }
    if (types.next() != null) return error.InvalidClipboardResponse;
    return request;
}

/// A committed response borrows the complete immutable item array and
/// payloads until DONE. The original VT request may retire immediately.
pub const ReadStream = struct {
    /// A complete maximum packet always fits this caller-owned window.
    pub const window = replies.max_bytes;
    location: KittyLocation,
    route: KittyReadScratch = undefined,
    route_len: usize = 0,
    items: []const Representation,
    offset: usize = 0,
    started: bool = false,
    remaining: usize = 0,

    /// Copy routing before the request retires. Compute the exact pending
    /// byte count without touching payload contents or allocating wire data.
    pub fn init(raw: []const u8, location: KittyLocation, items: []const Representation) KittyReadError!ReadStream {
        var scratch: KittyReadScratch = undefined;
        const request = try validateSnapshot(raw, location, items, &scratch);
        var stream: ReadStream = .{ .location = location, .items = items };
        for (request.id) |byte| {
            if (!routeByte(byte)) continue;
            stream.route[stream.route_len] = byte;
            stream.route_len += 1;
        }
        const common = "\x1b]5522;type=read:status=\x1b\\".len + if (stream.route_len == 0) 0 else ":id=".len + stream.route_len;
        const encoder = std.base64.standard.Encoder;
        var total: u64 = 2 * common + "OKDONE".len;
        if (location == .primary) total += ":loc=primary".len;
        for (items) |item| {
            const header = common + "DATA:mime=;".len + encoder.calcSize(item.mime.len);
            const whole: u64 = item.bytes.len / max_read_chunk;
            const last = item.bytes.len % max_read_chunk;
            total += whole * (header + encoder.calcSize(max_read_chunk));
            if (last != 0) total += header + encoder.calcSize(last);
        }
        stream.remaining = std.math.cast(usize, total) orelse return error.InvalidClipboardResponse;
        return stream;
    }

    // Only advance after each whole packet has been admitted. A partially
    // filled window can stop before any DATA or the final DONE.
    fn append(self: *ReadStream, output: *replies.Buffer) replies.AppendError!void {
        const request: KittyStart = .{ .kind = .read, .id = self.route[0..self.route_len], .valid = true, .location = self.location, .mime_types = "" };
        if (!self.started) {
            try appendKittyResponse(output, request, .OK, "", "");
            self.started = true;
        }
        while (self.items.len != 0) {
            const item = self.items[0];
            while (self.offset < item.bytes.len) {
                const n = @min(item.bytes.len - self.offset, max_read_chunk);
                try appendKittyResponse(output, request, .DATA, item.mime, item.bytes[self.offset..][0..n]);
                self.offset += n;
            }
            self.offset = 0;
            self.items = self.items[1..];
        }
        try appendKittyResponse(output, request, .DONE, "", "");
    }

    /// Fill a fresh window with whole packets. No allocation or provider
    /// access is possible after admission. Zero remaining bytes means DONE.
    pub fn fill(self: *ReadStream, destination: *[window]u8) usize {
        std.debug.assert(self.remaining != 0);
        var fixed = std.heap.FixedBufferAllocator.init(&.{});
        var output: replies.Buffer = .{ .allocator = fixed.allocator(), .bytes_storage = .initBuffer(destination) };
        self.append(&output) catch |failure| switch (failure) {
            error.ReplyLimit => std.debug.assert(output.len() < self.remaining),
            // zig-audit: acknowledge unreachable
            // reason: The supplied array covers the entire bounded reply window.
            error.OutOfMemory => unreachable,
        };
        std.debug.assert(output.len() != 0);
        self.remaining -= output.len();
        return output.len();
    }
};

/// Small responses use the same packet serializer in a single VT turn.
pub fn appendSnapshot(output: *replies.Buffer, raw: []const u8, location: KittyLocation, items: []const Representation) KittyReadError!void {
    var stream = try ReadStream.init(raw, location, items);
    var remaining: usize = snapshot_limit;
    for (items) |item| {
        if (item.bytes.len > remaining) return error.InvalidClipboardResponse;
        remaining -= item.bytes.len;
    }
    if (stream.remaining > replies.max_bytes) return error.InvalidClipboardResponse;
    try stream.append(output);
}

/// Serializes the caller's refusal of an OSC 5522 packet. No clipboard
/// data, permission token, or host action is accepted. Invalid reads and
/// unassociated write continuations are silent; valid starts receive EPERM.
/// The original packet is bounded by the canonical consequence owner.
pub fn appendKittyRefusal(output: *replies.Buffer, raw: []const u8) replies.AppendError!void {
    std.debug.assert(raw.len <= consequences.retained_packet_bytes_max);
    var scratch: KittyReadScratch = undefined;
    const request = kittyStart(raw, &scratch) orelse return;
    if (request.kind == .read and !request.valid) return;
    try appendKittyResponse(output, request, if (request.valid) .EPERM else .EINVAL, "", "");
}

// Select the next requested MIME in order. Unavailable ordinary types can
// be skipped; an open type must finish before any later type is sent.
// A period requests an inventory, which must not be silently skipped.
fn selectReadMime(request: KittyStart, cursor: consequences.KittyReadCursor, mime: []const u8, last: bool) error{InvalidClipboardResponse}!consequences.KittyReadCursor {
    var names = std.mem.tokenizeAny(u8, request.mime_types, mime_whitespace);
    var ordinal: u16 = 0;
    while (names.next()) |name| : (ordinal += 1) {
        if (ordinal < cursor.next_mime) continue;
        if (std.mem.eql(u8, name, mime))
            return .{ .next_mime = ordinal + @intFromBool(last), .open = !last };
        if (cursor.open or std.mem.eql(u8, name, ".")) return error.InvalidClipboardResponse;
    }
    return error.InvalidClipboardResponse;
}

fn readCanFinish(request: KittyStart, cursor: consequences.KittyReadCursor) bool {
    if (cursor.open) return false;
    var names = std.mem.tokenizeAny(u8, request.mime_types, mime_whitespace);
    var ordinal: u16 = 0;
    while (names.next()) |name| : (ordinal += 1) {
        if (ordinal >= cursor.next_mime and std.mem.eql(u8, name, ".")) return false;
    }
    return true;
}

/// True for a single non-inventory MIME token without separators.
fn validMimeName(name: []const u8) bool {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or !std.unicode.utf8ValidateSlice(name)) return false;
    for (name) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return false;
    }
    return true;
}

/// Appends one complete caller-approved read step. Return null only when
/// the exact request can retire (opening error or DONE). No cursor or
/// caller borrows are changed until a complete reply fits the queue.
pub fn appendKittyRead(output: *replies.Buffer, raw: []const u8, progress: ?consequences.KittyReadCursor, reply: KittyReadReply) KittyReadError!?consequences.KittyReadCursor {
    std.debug.assert(raw.len <= consequences.retained_packet_bytes_max);
    var scratch: KittyReadScratch = undefined;
    const request = kittyStart(raw, &scratch) orelse return error.InvalidClipboardResponse;
    if (request.kind != .read or !request.valid) return error.InvalidClipboardResponse;
    switch (reply) {
        .begin => |location| {
            if (progress != null or location != request.location) return error.InvalidClipboardResponse;
            try appendKittyResponse(output, request, .OK, "", "");
            return .{};
        },
        .unavailable, .denied, .busy => {
            if (progress != null) return error.InvalidClipboardResponse;
            const status: KittyStatus = switch (reply) {
                .unavailable => .ENOSYS,
                .denied => .EPERM,
                .busy => .EBUSY,
                else => return error.InvalidClipboardResponse,
            };
            try appendKittyResponse(output, request, status, "", "");
            return null;
        },
        .data => |chunk| {
            const cursor = progress orelse return error.InvalidClipboardResponse;
            if (chunk.bytes.len > max_read_chunk or (chunk.bytes.len == 0 and !chunk.last) or
                std.mem.eql(u8, chunk.mime, ".")) return error.InvalidClipboardResponse;
            const next = try selectReadMime(request, cursor, chunk.mime, chunk.last);
            try appendKittyResponse(output, request, .DATA, chunk.mime, chunk.bytes);
            return next;
        },
        .list => |listing| {
            const cursor = progress orelse return error.InvalidClipboardResponse;
            if (listing.names.len == 0 and !listing.last) return error.InvalidClipboardResponse;
            const next = try selectReadMime(request, cursor, ".", listing.last);
            try appendInventory(output, request, listing.names);
            return next;
        },
        .done => {
            const cursor = progress orelse return error.InvalidClipboardResponse;
            if (!readCanFinish(request, cursor)) return error.InvalidClipboardResponse;
            try appendKittyResponse(output, request, .DONE, "", "");
            return null;
        },
    }
}

/// Maximum owned decoded bytes across all direct MIME entries. Aliases
/// never consume this budget a second time.
pub const max_write_bytes: usize = 64 * 1024 * 1024;
const max_write_mimes = 256;
const max_mime_name_bytes = 4096;

/// Terminal write completion is chosen by the authorized embedding caller.
pub const KittyWriteStatus = enum { DONE, EIO, EINVAL, ENOSYS, EPERM, EBUSY, EFBIG };
/// Failure status for a write which has not published data.
pub const KittyWriteFailure = enum { EIO, EINVAL, ENOSYS, EPERM, EBUSY, EFBIG };
/// Staging result: only ready permits observing or transferring the complete data.
pub const KittyWriteProgress = enum { ignored, staged, ready, aborted };
const WriteStageError = error{ InvalidClipboardResponse, ClipboardLimit, OutOfMemory };
/// Reports an invalid selected write start or allocation failure.
pub const KittyWriteInitError = error{ InvalidClipboardResponse, OutOfMemory };

const MimeRange = struct { start: usize, len: usize };
const MimeEntry = struct {
    name: []const u8,
    range: ?MimeRange = null,
    alias: ?u16 = null,
};

/// Borrows one completed immutable MIME inventory until its owner mutates.
pub const KittyWriteView = struct {
    location: KittyLocation,
    bytes: []const u8,
    entries: []const MimeEntry,

    /// Count of direct and aliased names.
    pub fn count(self: KittyWriteView) usize {
        return self.entries.len;
    }

    /// Borrow a name and its shared payload by inventory index.
    pub fn entry(self: KittyWriteView, index: usize) ?struct { mime: []const u8, bytes: []const u8 } {
        if (index >= self.entries.len) return null;
        const item = self.entries[index];
        const target = if (item.alias) |alias| self.entries[alias] else item;
        const range = target.range orelse return null;
        return .{ .mime = item.name, .bytes = self.bytes[range.start..][0..range.len] };
    }

    /// Borrow the direct or aliased payload of a named MIME.
    pub fn get(self: KittyWriteView, name: []const u8) ?[]const u8 {
        for (self.entries, 0..) |item, index| {
            if (std.mem.eql(u8, item.name, name)) return if (self.entry(index)) |value| value.bytes else null;
        }
        return null;
    }
};

/// Caller-owned completed clipboard bytes. The transaction owner moves
/// these allocations once, before external publication is acknowledged.
pub const KittyWriteData = struct {
    /// Maximum unique decoded payload for one completed transaction.
    pub const max_bytes = max_write_bytes;

    allocator: std.mem.Allocator,
    location: KittyLocation,
    bytes: std.ArrayList(u8) = .empty,
    entries: std.ArrayList(MimeEntry) = .empty,

    /// Releases every unique allocation, never freeing an alias payload twice.
    pub fn deinit(self: *KittyWriteData) void {
        for (self.entries.items) |item| self.allocator.free(item.name);
        self.entries.deinit(self.allocator);
        self.bytes.deinit(self.allocator);
        self.* = .{ .allocator = self.allocator, .location = self.location };
    }

    /// Borrows the completed inventory from caller ownership.
    pub fn view(self: *const KittyWriteData) KittyWriteView {
        return .{ .location = self.location, .bytes = self.bytes.items, .entries = self.entries.items };
    }

    fn indexOf(self: *const KittyWriteData, name: []const u8) ?u16 {
        for (self.entries.items, 0..) |item, index| {
            if (std.mem.eql(u8, item.name, name)) return @intCast(index);
        }
        return null;
    }

    fn ensureName(self: *KittyWriteData, name: []const u8) WriteStageError!u16 {
        if (name.len > max_mime_name_bytes or !validMimeName(name)) return error.InvalidClipboardResponse;
        if (self.indexOf(name)) |index| return index;
        if (self.entries.items.len == max_write_mimes) return error.ClipboardLimit;
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        const index: u16 = @intCast(self.entries.items.len);
        if (self.entries.items.len == self.entries.capacity)
            try self.entries.ensureTotalCapacityPrecise(self.allocator, @min(max_write_mimes, @max(8, self.entries.capacity * 2)));
        self.entries.appendAssumeCapacity(.{ .name = owned });
        return index;
    }

    fn appendBytes(self: *KittyWriteData, bytes: []const u8) WriteStageError!void {
        if (bytes.len > max_write_bytes - self.bytes.items.len) return error.ClipboardLimit;
        const required = self.bytes.items.len + bytes.len;
        if (required > self.bytes.capacity)
            try self.bytes.ensureTotalCapacityPrecise(self.allocator, @min(max_write_bytes, @max(required, self.bytes.capacity * 2)));
        self.bytes.appendSliceAssumeCapacity(bytes);
    }
};

/// Validated write start location, without a permission grant.
pub fn inspectKittyWrite(raw: []const u8) ?KittyLocation {
    var scratch: KittyReadScratch = undefined;
    const request = kittyStart(raw, &scratch) orelse return null;
    return if (request.kind == .write and request.valid) request.location else null;
}

/// Reject a validated write start with an explicit caller-selected failure.
pub fn appendKittyWriteStartFailure(output: *replies.Buffer, raw: []const u8, failure: KittyWriteFailure) KittyReadError!void {
    var scratch: KittyReadScratch = undefined;
    const request = kittyStart(raw, &scratch) orelse return error.InvalidClipboardResponse;
    if (request.kind != .write or !request.valid) return error.InvalidClipboardResponse;
    try appendKittyResponse(output, request, switch (failure) {
        .EIO => .EIO,
        .EINVAL => .EINVAL,
        .ENOSYS => .ENOSYS,
        .EPERM => .EPERM,
        .EBUSY => .EBUSY,
        .EFBIG => .EFBIG,
    }, "", "");
}

/// Whether the exact packet is a structurally recognized start, including
/// an invalid encoded write. Continuations use the separate grammar below.
pub fn isKittyWriteStart(raw: []const u8) bool {
    var scratch: KittyReadScratch = undefined;
    const request = kittyStart(raw, &scratch) orelse return false;
    return request.kind == .write;
}

const WritePacketKind = enum { data, alias, end };
const WritePacket = struct {
    kind: WritePacketKind,
    mime: []const u8,
    data: []const u8,
};

fn parseWritePacket(raw: []const u8, route: []const u8, location: KittyLocation, scratch: *KittyReadScratch) ?WritePacket {
    const separator = std.mem.indexOfScalar(u8, raw, ';') orelse raw.len;
    const data = if (separator == raw.len) "" else raw[separator + 1 ..];
    var fields = std.mem.splitScalar(u8, raw[0..separator], ':');
    var kind: ?WritePacketKind = null;
    var mime: ?[]const u8 = null;
    var seen_id = false;
    var seen_location = false;
    while (fields.next()) |field| {
        const equals = std.mem.indexOfScalar(u8, field, '=') orelse return null;
        const key = field[0..equals];
        const value = field[equals + 1 ..];
        if (std.mem.eql(u8, key, "type")) {
            if (kind != null) return null;
            kind = if (std.mem.eql(u8, value, "wdata")) .data else if (std.mem.eql(u8, value, "walias")) .alias else return null;
        } else if (std.mem.eql(u8, key, "mime")) {
            if (mime != null) return null;
            mime = encodedText(value, scratch) orelse return null;
            if (!validMimeName(mime.?) or mime.?.len > max_mime_name_bytes) return null;
        } else if (std.mem.eql(u8, key, "id")) {
            if (seen_id or !std.mem.eql(u8, value, route)) return null;
            seen_id = true;
        } else if (std.mem.eql(u8, key, "loc")) {
            // kitten repeats the start location even on aliases and the end.
            // A continuation can confirm, never select, its destination.
            if (seen_location or location != .primary or !std.mem.eql(u8, value, "primary")) return null;
            seen_location = true;
        } else return null;
    }
    const operation = kind orelse return null;
    if (mime == null) {
        if (operation != .data or data.len != 0) return null;
        return .{ .kind = .end, .mime = "", .data = "" };
    }
    return .{ .kind = operation, .mime = mime.?, .data = data };
}

fn alphabetByte(byte: u8) bool {
    return switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '+', '/' => true,
        else => false,
    };
}

/// Owns a single admitted transient write. No allocation occurs for a
/// terminal without an explicitly authorized start; no host I/O occurs here.
pub const KittyWrite = struct {
    contents: KittyWriteData,
    route: []u8,
    current: ?u16 = null,
    tail: [3]u8 = undefined,
    tail_len: u2 = 0,
    ready: bool = false,
    transferred: bool = false,
    failure: ?KittyWriteStatus = null,

    /// Allocates the small owner and route only after caller selection.
    pub fn init(allocator: std.mem.Allocator, raw: []const u8, location: KittyLocation) KittyWriteInitError!*KittyWrite {
        var scratch: KittyReadScratch = undefined;
        const request = kittyStart(raw, &scratch) orelse return error.InvalidClipboardResponse;
        if (request.kind != .write or !request.valid or request.location != location)
            return error.InvalidClipboardResponse;
        const value = try allocator.create(KittyWrite);
        errdefer allocator.destroy(value);
        value.* = .{
            .contents = .{ .allocator = allocator, .location = location },
            .route = try allocator.dupe(u8, request.id),
        };
        return value;
    }

    /// Releases staging and route. Completed data may already have moved.
    pub fn deinit(self: *KittyWrite) void {
        const allocator = self.contents.allocator;
        self.contents.deinit();
        allocator.free(self.route);
        allocator.destroy(self);
    }

    /// Release all staged bytes on first failure; retain only routing and
    /// status until that error can be admitted into the bounded reply queue.
    pub fn fail(self: *KittyWrite, status: KittyWriteStatus) void {
        if (self.failure != null) return;
        std.debug.assert(status != .DONE);
        self.contents.deinit();
        self.current = null;
        self.tail_len = 0;
        self.ready = false;
        self.failure = status;
    }

    /// Serialize status with the original start identity, not the last chunk.
    pub fn appendStatus(self: *const KittyWrite, output: *replies.Buffer, status: KittyWriteStatus) replies.AppendError!void {
        try appendKittyResponse(output, .{
            .kind = .write,
            .id = self.route,
            .valid = true,
            .location = self.contents.location,
            .mime_types = "",
        }, switch (status) {
            .DONE => KittyStatus.DONE,
            .EIO => KittyStatus.EIO,
            .EINVAL => KittyStatus.EINVAL,
            .ENOSYS => KittyStatus.ENOSYS,
            .EPERM => KittyStatus.EPERM,
            .EBUSY => KittyStatus.EBUSY,
            .EFBIG => KittyStatus.EFBIG,
        }, "", "");
    }

    // Close the previous group before a new direct MIME begins.
    fn closeGroup(self: *KittyWrite) WriteStageError!void {
        if (self.tail_len != 0) return error.InvalidClipboardResponse;
        self.current = null;
    }

    fn appendData(self: *KittyWrite, mime: []const u8, data: []const u8) WriteStageError!void {
        const index = try self.contents.ensureName(mime);
        if (self.current != index) {
            try self.closeGroup();
            const item = &self.contents.entries.items[index];
            if (item.alias != null or item.range != null) return error.InvalidClipboardResponse;
            item.range = .{ .start = self.contents.bytes.items.len, .len = 0 };
            self.current = index;
        }
        var encoded: [consequences.retained_packet_bytes_max + 3]u8 = undefined;
        const prefix: usize = self.tail_len;
        @memcpy(encoded[0..prefix], self.tail[0..prefix]);
        @memcpy(encoded[prefix..][0..data.len], data);
        const all = encoded[0 .. prefix + data.len];
        const complete_len = all.len - all.len % 4;
        const complete = all[0..complete_len];
        const tail = all[complete_len..];
        // A padded quartet can close a packet (kitten pads each chunk).
        // Only unfinished quartets carry over. The decoder rejects interior padding.
        if (tail.len != 0 and std.mem.endsWith(u8, complete, "=")) return error.InvalidClipboardResponse;
        for (tail, 0..) |byte, position| {
            if (!alphabetByte(byte) and !(byte == '=' and position == 2)) return error.InvalidClipboardResponse;
        }
        const decoder = std.base64.standard.Decoder;
        const size = decoder.calcSizeForSlice(complete) catch return error.InvalidClipboardResponse;
        if (size > max_read_chunk) return error.InvalidClipboardResponse;
        var decoded: [max_read_chunk]u8 = undefined;
        decoder.decode(decoded[0..size], complete) catch return error.InvalidClipboardResponse;
        try self.contents.appendBytes(decoded[0..size]);
        self.contents.entries.items[index].range.?.len += size;
        @memcpy(self.tail[0..tail.len], tail);
        self.tail_len = @intCast(tail.len);
    }

    fn addAliases(self: *KittyWrite, target_name: []const u8, encoded: []const u8) WriteStageError!void {
        var scratch: KittyReadScratch = undefined;
        const names = encodedText(encoded, &scratch) orelse return error.InvalidClipboardResponse;
        const target = try self.contents.ensureName(target_name);
        if (self.contents.entries.items[target].alias != null) return error.InvalidClipboardResponse;
        var tokens = std.mem.tokenizeAny(u8, names, mime_whitespace);
        if (tokens.peek() == null) return error.InvalidClipboardResponse;
        while (tokens.next()) |name| {
            const alias = try self.contents.ensureName(name);
            if (alias == target) return error.InvalidClipboardResponse;
            const item = &self.contents.entries.items[alias];
            if (item.range != null) return error.InvalidClipboardResponse;
            if (item.alias) |prior| {
                if (prior != target) return error.InvalidClipboardResponse;
                continue;
            }
            // A forward target is reserved by aliases already pointing at
            // it. It cannot later become an alias or form a cycle.
            for (self.contents.entries.items) |entry_value| {
                if (entry_value.alias == alias) return error.InvalidClipboardResponse;
            }
            item.alias = target;
        }
    }

    /// Stages one bounded packet. Failure invalidates the whole transaction
    /// at the terminal owner, not just this fragment.
    pub fn stage(self: *KittyWrite, raw: []const u8) WriteStageError!KittyWriteProgress {
        std.debug.assert(self.failure == null and !self.ready and raw.len <= consequences.retained_packet_bytes_max);
        var scratch: KittyReadScratch = undefined;
        const packet = parseWritePacket(raw, self.route, self.contents.location, &scratch) orelse return error.InvalidClipboardResponse;
        switch (packet.kind) {
            .data => try self.appendData(packet.mime, packet.data),
            .alias => try self.addAliases(packet.mime, packet.data),
            .end => {
                try self.closeGroup();
                for (self.contents.entries.items) |item| {
                    const direct = if (item.alias) |target| self.contents.entries.items[target] else item;
                    if (direct.range == null) return error.InvalidClipboardResponse;
                }
                self.ready = true;
                return .ready;
            },
        }
        return .staged;
    }

    /// Move completed allocations to the caller without copying bytes.
    pub fn take(self: *KittyWrite) KittyWriteData {
        std.debug.assert(self.ready and self.failure == null and !self.transferred);
        self.transferred = true;
        const result = self.contents;
        self.contents = .{ .allocator = result.allocator, .location = result.location };
        return result;
    }
};

fn decodeSetInto(raw: []const u8, output: []u8) IntoError!u64 {
    const request = parseEnvelope(raw) orelse return error.InvalidOsc52Payload;
    if (request.kind == .query) return error.UnsupportedOsc52Query;
    const decoded_len = try decodedBase64Size(request.data);
    if (output.len < decoded_len) return error.ShortBuffer;
    std.debug.assert(output.len >= decoded_len);
    std.base64.standard.Decoder.decode(output[0..decoded_len], request.data) catch |failure| switch (failure) {
        error.InvalidCharacter => return error.InvalidCharacter,
        error.InvalidPadding => return error.InvalidPadding,
        // zig-audit: acknowledge unreachable
        // reason: The destination is sliced to the exact Base64 size computed from the same unchanged payload; invalid alphabet and padding still return typed errors.
        error.NoSpaceLeft => unreachable,
    };
    return @intCast(decoded_len);
}

fn decodedBase64Size(data: []const u8) error{InvalidPadding}!usize {
    // Size calculation cannot inspect alphabet bytes or consume destination space.
    return std.base64.standard.Decoder.calcSizeForSlice(data) catch |failure| switch (failure) {
        error.InvalidPadding => return error.InvalidPadding,
        // zig-audit: acknowledge unreachable
        // reason: calcSizeForSlice inspects length/padding only and has no destination; the pinned Base64 implementation cannot report alphabet or output-space failures here.
        error.InvalidCharacter, error.NoSpaceLeft => unreachable,
    };
}

fn parseEnvelope(raw: []const u8) ?ParsedRequest {
    const request = grammar.parseEnvelope(raw) orelse return null;
    return projected(request);
}
fn projected(request: grammar.ParsedRequest) ParsedRequest {
    return .{ .selection = request.selection, .data = request.data, .kind = switch (request.kind) {
        .set => .set,
        .query => .query,
    } };
}

test "OSC 52 replacement payload decodes into exact caller ownership" {
    const decoded = try decodeSet(std.testing.allocator, "c;SG93bA==");
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualStrings("Howl", decoded);
}

test "OSC 52 query is unsupported for replacement drain" {
    try std.testing.expectError(error.UnsupportedOsc52Query, decodeSet(std.testing.allocator, "c;?"));
}

test "OSC 52 decode reports exact syntax Base64 buffer and allocation failures" {
    const decode: *const fn (std.mem.Allocator, []const u8) DecodeError![]u8 = decodeSet;
    try std.testing.expectError(error.InvalidOsc52Payload, decode(std.testing.allocator, "SG93bA=="));
    try std.testing.expectError(error.InvalidPadding, decode(std.testing.allocator, "c;A"));
    try std.testing.expectError(error.InvalidCharacter, decode(std.testing.allocator, "c;!!!!"));

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, decode(failing.allocator(), "c;SG93bA=="));
    try std.testing.expect(failing.has_induced_failure);

    var short: [3]u8 = undefined;
    try std.testing.expectError(error.ShortBuffer, decodeSetInto("c;SG93bA==", &short));
}

test "OSC 52 query serialization honors framing and exact bytes" {
    var output = replies.Buffer.init(std.testing.allocator);
    defer output.deinit();

    try appendQueryReply(&output, std.testing.allocator, "cp", "A\x00B");
    try std.testing.expectEqualStrings("\x1b]52;cp;QQBC\x1b\\", output.bytes());
    output.truncate(0);

    try std.testing.expect(output.setEightBitControls(true));
    try appendQueryReply(&output, std.testing.allocator, "", "");
    try std.testing.expectEqualStrings("\x9d52;;\x9c", output.bytes());
}

test "OSC 52 query failures preserve prior reply bytes" {
    var output = replies.Buffer.init(std.testing.allocator);
    defer output.deinit();
    try output.append("kept");

    const oversized = try std.testing.allocator.alloc(u8, query_reply_bytes_max + 1);
    defer std.testing.allocator.free(oversized);
    @memset(oversized, 'x');
    try std.testing.expectError(
        error.ConsequenceLimit,
        appendQueryReply(&output, std.testing.allocator, "c", oversized),
    );
    try std.testing.expectEqualStrings("kept", output.bytes());

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        appendQueryReply(&output, failing.allocator(), "c", "Howl"),
    );
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqualStrings("kept", output.bytes());
}

test "Kitty refusal route filter admits exactly the author ASCII alphabet" {
    const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_+.";
    var output = replies.Buffer.init(std.testing.allocator);
    defer output.deinit();
    for (0..256) |n| {
        const byte: u8 = @intCast(n);
        const allowed = std.mem.indexOfScalar(u8, alphabet, byte) != null;
        try std.testing.expectEqual(allowed, routeByte(byte));
        // Colon and semicolon belong to the envelope grammar, not an id.
        if (byte == ':' or byte == ';') continue;
        var raw = "type=write:id=AZZ".*;
        raw[raw.len - 2] = byte;
        try appendKittyRefusal(&output, &raw);
        var expected: [64]u8 = undefined;
        const reply = try std.fmt.bufPrint(&expected, "\x1b]5522;type=write:status=EPERM:id=A{s}Z\x1b\\", .{if (allowed) &.{byte} else ""});
        try std.testing.expectEqualStrings(reply, output.bytes());
        output.truncate(0);
    }
}

test "Kitty incremental read echoes every legal route length through DONE" {
    // One byte of MIME needs four Base64 bytes. This leaves 8174 bytes
    // for the longest possible id in an 8192-byte read request.
    const route: [8174]u8 = @splat('Z');
    var request: [8192]u8 = undefined;
    var expected: [3 * (route.len + 64)]u8 = undefined;
    var output = replies.Buffer.init(std.testing.allocator);
    defer output.deinit();
    for (0..route.len + 1) |len| {
        const id = route[0..len];
        const raw = try std.fmt.bufPrint(&request, "type=read:id={s};YQ==", .{id});
        const opened = try appendKittyRead(&output, raw, null, .{ .begin = .clipboard });
        const closed = try appendKittyRead(&output, raw, opened, .{ .data = .{ .mime = "a", .bytes = "\x00\xff", .last = true } });
        try std.testing.expect(try appendKittyRead(&output, raw, closed, .done) == null);
        const key = if (len == 0) "" else ":id=";
        const wire = try std.fmt.bufPrint(&expected, "\x1b]5522;type=read:status=OK{s}{s}\x1b\\" ++
            "\x1b]5522;type=read:status=DATA{s}{s}:mime=YQ==;AP8=\x1b\\" ++
            "\x1b]5522;type=read:status=DONE{s}{s}\x1b\\", .{ key, id, key, id, key, id });
        try std.testing.expectEqualStrings(wire, output.bytes());
        try output.consumePrefix(wire.len);
    }
}

test "Kitty primary continuations reject duplicate and invalid locations" {
    const writer = try KittyWrite.init(std.testing.allocator, "type=write:loc=primary", .primary);
    defer writer.deinit();
    for ([_][]const u8{
        "type=wdata:loc=primary:loc=primary",
        "type=wdata:loc=clipboard",
        "type=wdata:loc=",
        "type=walias:loc=primary:mime=YQ==:loc=primary;Yg==",
    }) |packet| try std.testing.expectError(error.InvalidClipboardResponse, writer.stage(packet));
    try std.testing.expect(!writer.ready and writer.contents.entries.items.len == 0);
}

test "Kitty continuation grammar binds every ordered field subset to its original raw route and selection" {
    const Variant = enum { exact, empty_id, filtered_id, wrong_id, empty_loc, wrong_loc, empty_mime, invalid_mime, duplicate, unknown, missing_equals, bad_type };
    var combinations: usize = 1;
    for (1..5) |count| {
        combinations *= 4;
        for (0..combinations) |word| {
            var remaining = word;
            var order: [4]u2 = undefined;
            var seen: u8 = 0;
            for (order[0..count]) |*field| {
                field.* = @intCast(remaining % 4);
                remaining /= 4;
                seen |= @as(u8, 1) << field.*;
            }
            if (@popCount(seen) != count) continue;
            for (std.enums.values(KittyLocation)) |location| for ([_][]const u8{ "", "a/b+" }) |route| for ([_]bool{ false, true }) |alias| for (std.enums.values(Variant)) |variant| {
                if ((variant == .empty_id or variant == .filtered_id or variant == .wrong_id) and seen & 4 == 0) continue;
                if ((variant == .empty_loc or variant == .wrong_loc) and seen & 8 == 0) continue;
                if ((variant == .empty_mime or variant == .invalid_mime) and seen & 2 == 0) continue;
                if (variant == .bad_type and seen & 1 == 0) continue;
                const continuation_id = switch (variant) {
                    .empty_id => "",
                    .filtered_id => if (route.len == 0) "" else "ab+",
                    .wrong_id => "other",
                    else => route,
                };
                const values = [_][]const u8{
                    if (variant == .bad_type) "read" else if (alias) "walias" else "wdata",
                    if (variant == .empty_mime) "" else if (variant == .invalid_mime) "/w==" else "YQ==",
                    continuation_id,
                    if (variant == .empty_loc) "" else if (variant == .wrong_loc) "clipboard" else "primary",
                };
                const keys = [_][]const u8{ "type", "mime", "id", "loc" };
                for ([_][]const u8{ "", ";", ";Yg==" }) |payload| {
                    var raw: [256]u8 = undefined;
                    var output = std.Io.Writer.fixed(&raw);
                    for (order[0..count], 0..) |field, i| {
                        if (i != 0) try output.writeByte(':');
                        try output.print("{s}={s}", .{ keys[field], values[field] });
                    }
                    switch (variant) {
                        .duplicate => try output.print(":{s}={s}", .{ keys[order[count - 1]], values[order[count - 1]] }),
                        .unknown => try output.writeAll(":unknown=x"),
                        .missing_equals => try output.writeAll(":id"),
                        else => {},
                    }
                    try output.writeAll(payload);
                    var scratch: KittyReadScratch = undefined;
                    const parsed = parseWritePacket(output.buffered(), route, location, &scratch);
                    const data = if (payload.len == 0) "" else payload[1..];
                    const mime_present = seen & 2 != 0;
                    const invalid = seen & 1 == 0 or variant == .bad_type or variant == .duplicate or variant == .unknown or variant == .missing_equals or
                        (seen & 4 != 0 and !std.mem.eql(u8, continuation_id, route)) or
                        (seen & 8 != 0 and (location != .primary or variant == .empty_loc or variant == .wrong_loc)) or
                        (mime_present and (variant == .empty_mime or variant == .invalid_mime)) or
                        (!mime_present and (alias or data.len != 0));
                    if (invalid) {
                        try std.testing.expect(parsed == null);
                    } else {
                        const packet = parsed.?;
                        const kind: WritePacketKind = if (!mime_present) .end else if (alias) .alias else .data;
                        try std.testing.expectEqual(kind, packet.kind);
                        try std.testing.expectEqualStrings(if (mime_present) "a" else "", packet.mime);
                        try std.testing.expectEqualStrings(data, packet.data);
                    }
                }
            };
        }
    }
}

test "Kitty continuation name and decoded packet limits preserve direct and alias ownership" {
    const a = std.testing.allocator;
    const encoder = std.base64.standard.Encoder;
    const name: [max_mime_name_bytes + 1]u8 = @splat('x');
    const payload: [max_read_chunk + 1]u8 = @splat(0xa5);
    const Field = enum { direct, target, alias };
    for (std.enums.values(KittyLocation)) |location| {
        const start = if (location == .primary) "type=write:loc=primary:id=a/b+" else "type=write:id=a/b+";
        for (std.enums.values(Field)) |field| for ([_]bool{ false, true }) |excess| {
            const n = name[0 .. max_mime_name_bytes + @as(usize, @intFromBool(excess))];
            var encoded: [encoder.calcSize(name.len)]u8 = undefined;
            const token = encoder.encode(&encoded, n);
            var raw: [consequences.retained_packet_bytes_max]u8 = undefined;
            const packet = switch (field) {
                .direct => try std.fmt.bufPrint(&raw, "type=wdata:mime={s};QQ==", .{token}),
                .target => try std.fmt.bufPrint(&raw, "type=walias:mime={s};Yg==", .{token}),
                .alias => try std.fmt.bufPrint(&raw, "type=walias:mime=YQ==;{s}", .{token}),
            };
            const writer = try KittyWrite.init(a, start, location);
            defer writer.deinit();
            if (excess) {
                try std.testing.expectError(error.InvalidClipboardResponse, writer.stage(packet));
                writer.fail(.EINVAL);
                try std.testing.expectEqual(@as(usize, 0), writer.contents.entries.capacity);
                continue;
            }
            try std.testing.expectEqual(KittyWriteProgress.staged, try writer.stage(packet));
            if (field != .direct) {
                // Repeat exactly the alias declaration before and after its
                // direct target is supplied. Neither repetition owns more bytes.
                try std.testing.expectEqual(KittyWriteProgress.staged, try writer.stage(packet));
                var data: [consequences.retained_packet_bytes_max]u8 = undefined;
                const direct = try std.fmt.bufPrint(&data, "type=wdata:mime={s};QQ==", .{if (field == .target) token else "YQ=="});
                try std.testing.expectEqual(KittyWriteProgress.staged, try writer.stage(direct));
                try std.testing.expectEqual(KittyWriteProgress.staged, try writer.stage(packet));
            }
            try std.testing.expectEqual(KittyWriteProgress.ready, try writer.stage("type=wdata:id=a/b+"));
            var moved = writer.take();
            defer moved.deinit();
            const view = moved.view();
            try std.testing.expectEqual(location, view.location);
            try std.testing.expectEqual(@as(usize, if (field == .direct) 1 else 2), view.count());
            try std.testing.expectEqualStrings("A", view.bytes);
            const direct = view.get(n).?;
            try std.testing.expectEqualStrings("A", direct);
            if (field != .direct) try std.testing.expectEqual(direct.ptr, view.get(if (field == .target) "b" else "a").?.ptr);
        };
        for ([_]bool{ false, true }) |carry| {
            const writer = try KittyWrite.init(a, start, location);
            defer writer.deinit();
            const prefix = "type=wdata:mime=YQ==;";
            var raw: [prefix.len + encoder.calcSize(payload.len)]u8 = undefined;
            @memcpy(raw[0..prefix.len], prefix);
            const full = encoder.encode(raw[prefix.len..], payload[0..max_read_chunk]);
            try std.testing.expectEqual(KittyWriteProgress.staged, try writer.stage(raw[0 .. prefix.len + full.len]));
            try std.testing.expectEqual(max_read_chunk, writer.contents.bytes.items.len);
            if (carry) try std.testing.expectEqual(KittyWriteProgress.staged, try writer.stage(prefix ++ "p"));
            const extra = encoder.encode(raw[prefix.len..], &payload);
            // A retained initial Base64 character contributes to the next
            // complete group. The decoded limit is still enforced at admission.
            if (carry) {
                std.mem.copyForwards(u8, raw[prefix.len..][0 .. extra.len - 1], extra[1..]);
            }
            try std.testing.expectError(error.InvalidClipboardResponse, writer.stage(raw[0 .. prefix.len + extra.len - @intFromBool(carry)]));
            writer.fail(.EINVAL);
            try std.testing.expectEqual(@as(usize, 0), writer.contents.bytes.capacity);
            try std.testing.expectEqual(@as(usize, 0), writer.contents.entries.capacity);
        }
    }
}

test "Kitty decoded write accepts the full 64 MiB byte budget without alias duplication" {
    const allocator = std.testing.allocator;
    const writer = try KittyWrite.init(allocator, "type=write:id=large", .clipboard);
    defer writer.deinit();
    const prefix = "type=wdata:mime=YXBwbGljYXRpb24vb2N0ZXQtc3RyZWFt;";
    const raw: [4096]u8 = @splat(0xa5);
    const encoder = std.base64.standard.Encoder;
    var packet: [prefix.len + encoder.calcSize(raw.len)]u8 = undefined;
    @memcpy(packet[0..prefix.len], prefix);
    var remaining: usize = max_write_bytes;
    while (remaining != 0) {
        const count = @min(remaining, raw.len);
        const encoded = encoder.encode(packet[prefix.len..], raw[0..count]);
        try std.testing.expectEqual(KittyWriteProgress.staged, try writer.stage(packet[0 .. prefix.len + encoded.len]));
        remaining -= count;
        try std.testing.expect(writer.contents.bytes.capacity <= max_write_bytes);
    }
    try std.testing.expectEqual(max_write_bytes, writer.contents.bytes.items.len);
    try std.testing.expectEqual(max_write_bytes, writer.contents.bytes.capacity);
    try std.testing.expectEqual(KittyWriteProgress.staged, try writer.stage("type=walias:mime=YXBwbGljYXRpb24vb2N0ZXQtc3RyZWFt;YmluYXJ5"));
    try std.testing.expectEqual(KittyWriteProgress.ready, try writer.stage("type=wdata"));
    var completed = writer.take();
    defer completed.deinit();
    const view = completed.view();
    const bytes = view.get("application/octet-stream").?;
    try std.testing.expectEqual(max_write_bytes, bytes.len);
    try std.testing.expectEqual(bytes.ptr, view.get("binary").?.ptr);
    try std.testing.expect(std.mem.allEqual(u8, bytes, 0xa5));
    try std.testing.expectEqual(@as(usize, 0), writer.contents.bytes.capacity);
}

test "Kitty decoded write refuses the first byte beyond its actual 64 MiB budget" {
    const allocator = std.testing.allocator;
    const writer = try KittyWrite.init(allocator, "type=write:id=large", .clipboard);
    defer writer.deinit();
    const prefix = "type=wdata:mime=YQ==;";
    const raw: [4095]u8 = @splat(0x42);
    const encoder = std.base64.standard.Encoder;
    var packet: [prefix.len + encoder.calcSize(raw.len)]u8 = undefined;
    @memcpy(packet[0..prefix.len], prefix);
    var remaining: usize = max_write_bytes;
    while (remaining != 0) {
        const count = @min(remaining, raw.len);
        const encoded = encoder.encode(packet[prefix.len..], raw[0..count]);
        try std.testing.expectEqual(KittyWriteProgress.staged, try writer.stage(packet[0 .. prefix.len + encoded.len]));
        remaining -= count;
    }
    // Aggregate capacity is shared even across distinct MIME groups.
    try std.testing.expectError(error.ClipboardLimit, writer.stage("type=wdata:mime=Yg==;QQ=="));
    try std.testing.expectEqual(max_write_bytes, writer.contents.bytes.items.len);
    writer.fail(.EFBIG);
    try std.testing.expectEqual(@as(usize, 0), writer.contents.bytes.capacity);
    try std.testing.expectEqual(@as(usize, 0), writer.contents.entries.capacity);
    var output = replies.Buffer.init(allocator);
    defer output.deinit();
    try writer.appendStatus(&output, writer.failure.?);
    try std.testing.expectEqualStrings("\x1b]5522;type=write:status=EFBIG:id=large\x1b\\", output.bytes());
}

test "Kitty write MIME metadata count is bounded independently of payload bytes" {
    const writer = try KittyWrite.init(std.testing.allocator, "type=write", .clipboard);
    defer writer.deinit();
    const encoder = std.base64.standard.Encoder;
    for (0..max_write_mimes + 1) |index| {
        var name: [32]u8 = undefined;
        const mime = try std.fmt.bufPrint(&name, "text/x-{d}", .{index});
        var encoded: [44]u8 = undefined;
        const enc = encoder.encode(&encoded, mime);
        var packet: [96]u8 = undefined;
        const raw = try std.fmt.bufPrint(&packet, "type=wdata:mime={s};", .{enc});
        if (index == max_write_mimes) {
            try std.testing.expectError(error.ClipboardLimit, writer.stage(raw));
        } else {
            try std.testing.expectEqual(KittyWriteProgress.staged, try writer.stage(raw));
        }
    }
    try std.testing.expectEqual(max_write_mimes, writer.contents.entries.items.len);
    try std.testing.expectEqual(max_write_mimes, writer.contents.entries.capacity);
    try std.testing.expectEqual(@as(usize, 0), writer.contents.bytes.items.len);
}

test "Kitty notification encoding frees every partial allocation before retry" {
    const a = std.testing.allocator;
    const password = "0123456789abcdef0123456789abcdef";
    const longest: [4095]u8 = @splat('a');
    for (std.enums.values(KittyLocation)) |location| {
        for ([_][]const []const u8{ &.{}, &.{"a"}, &.{&longest} }) |names| {
            var control = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
            const expected = try encodePaste(control.allocator(), location, names, password);
            defer control.allocator().free(expected);
            const allocations = control.alloc_index;
            try std.testing.expect(allocations > 0);
            for (0..allocations) |index| {
                var failure = std.testing.FailingAllocator.init(a, .{ .fail_index = index, .resize_fail_index = 0 });
                try std.testing.expectError(error.OutOfMemory, encodePaste(failure.allocator(), location, names, password));
                try std.testing.expect(failure.has_induced_failure);
                try std.testing.expectEqual(index, failure.alloc_index);
                try std.testing.expectEqual(failure.allocated_bytes, failure.freed_bytes);
                failure.fail_index = std.math.maxInt(usize);
                const retry = try encodePaste(failure.allocator(), location, names, password);
                try std.testing.expectEqualStrings(expected, retry);
                failure.allocator().free(retry);
                try std.testing.expectEqual(failure.allocated_bytes, failure.freed_bytes);
            }
        }
    }
}
