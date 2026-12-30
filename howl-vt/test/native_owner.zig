//! Public native owner proofs, including injected allocation failures.
const std = @import("std");
const bindings = @import("howl_vt_native");
const abi = @import("howl_vt_abi");
const owner = bindings.owner;
const c = bindings.c;

fn create(allocator: std.mem.Allocator) !*owner.Owner {
    const config = c.hvt_config{ .rows = 2, .columns = 8, .history_rows = 4, .reserved = 0, .cell_width = 8, .cell_height = 16 };
    return owner.create(allocator, &config);
}
fn feedAll(value: *owner.Owner, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const progress = try owner.feed(value, bytes[offset..], 17);
        if (progress.input_block == c.HVT_INPUT_OUT_OF_MEMORY) return error.OutOfMemory;
        if (progress.input_block == c.HVT_INPUT_SCALAR_CAPACITY) return error.ScalarCapacity;
        if (progress.input_block == c.HVT_INPUT_HISTORY_CAPACITY) return error.HistoryCapacity;
        if (progress.input_block == c.HVT_INPUT_REPLY_LIMIT) return error.ReplyLimit;
        try std.testing.expect(progress.consumed > 0 and progress.consumed <= bytes.len - offset);
        offset += progress.consumed;
    }
}
fn pending(value: *const owner.Owner) !usize {
    var required: usize = 0;
    owner.copyReplies(value, &.{}, &required) catch |err| switch (err) {
        error.BufferTooSmall => {},
        else => return err,
    };
    return required;
}

test "opaque native owner constructor unwinds every allocation prefix" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, construction, .{});
}
fn construction(allocator: std.mem.Allocator) !void {
    const value = try create(allocator);
    defer owner.destroy(value);
    const observed = owner.observe(value, 0);
    try std.testing.expect(observed.rows == 2 and observed.columns == 8 and observed.cell_width == 8 and observed.cell_height == 16);
    const Pointer = @typeInfo(@TypeOf(owner.observation(value))).pointer;
    try std.testing.expect(Pointer.attrs.@"const" and @typeInfo(Pointer.child) == .@"opaque");
}

test "native owner rejects malformed geometry and topology ceilings before allocation" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var config = std.mem.zeroes(c.hvt_config);
    try std.testing.expectError(error.InvalidArgument, owner.create(failing.allocator(), &config));
    config.rows = 2;
    config.columns = 8;
    config.reserved = 1;
    try std.testing.expectError(error.InvalidArgument, owner.create(failing.allocator(), &config));
    config.reserved = 0;
    config.cell_height = 16;
    try std.testing.expectError(error.InvalidArgument, owner.create(failing.allocator(), &config));
    config.cell_width = 8;
    config.rows = 1024;
    config.columns = 1024;
    try std.testing.expectError(error.OutOfMemory, owner.create(failing.allocator(), &config));
    config.rows = 1025;
    try std.testing.expectError(error.ResourceLimit, owner.create(failing.allocator(), &config));
    config.rows = 65535;
    config.columns = 65535;
    try std.testing.expectError(error.ResourceLimit, owner.create(failing.allocator(), &config));
    config.rows = 2;
    config.columns = 8;
    config.history_rows = 65535;
    try std.testing.expectError(error.OutOfMemory, owner.create(failing.allocator(), &config));
}

test "native geometry transaction preserves state at every failed allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, geometryCampaign, .{});
}
fn geometryCampaign(allocator: std.mem.Allocator) !void {
    const value = try create(allocator);
    defer owner.destroy(value);
    try feedAll(value, "A\x07\x1b[?2048h");
    const before = owner.observe(value, 0);
    const reply_count = try pending(value);
    const head = owner.observation(value).consequenceHead().?.id();
    owner.resize(value, 3, 10, 12, 24) catch |err| {
        try std.testing.expectEqualDeep(before, owner.observe(value, 0));
        try std.testing.expectEqual(reply_count, try pending(value));
        try std.testing.expectEqual(head, owner.observation(value).consequenceHead().?.id());
        try std.testing.expectEqual(@as(u21, 'A'), owner.observation(value).semanticView(0).cellAt(0, 0));
        return err;
    };
    const changed = owner.observe(value, 0);
    try std.testing.expect(changed.rows == 3 and changed.columns == 10 and changed.cell_width == 12 and changed.cell_height == 24);
    try std.testing.expect(changed.terminal_revision == before.terminal_revision + 1);
}

test "native resize preserves pixels on zero pair and commits pixel-only identity" {
    const value = try create(std.testing.allocator);
    defer owner.destroy(value);
    const before = owner.observe(value, 0);
    try owner.resize(value, 2, 8, 12, 24);
    const pixels = owner.observe(value, 0);
    try std.testing.expect(pixels.rows == 2 and pixels.columns == 8 and pixels.cell_width == 12 and pixels.cell_height == 24);
    try std.testing.expectEqual(before.terminal_revision + 1, pixels.terminal_revision);
    try feedAll(value, "\x1b[?2048h");
    try owner.consumeReplies(value, try pending(value));
    try feedAll(value, "\x1b[5n");
    try owner.resize(value, 3, 10, 0, 0);
    const preserved = owner.observe(value, 0);
    try std.testing.expect(preserved.cell_width == 12 and preserved.cell_height == 24);
    var bytes: [128]u8 = undefined;
    var required: usize = 0;
    try owner.copyReplies(value, &bytes, &required);
    try std.testing.expectEqualStrings("\x1b[0n\x1b[48;3;10;72;120t", bytes[0..required]);
    try std.testing.expectError(error.InvalidArgument, owner.resize(value, 3, 10, 0, 24));
    try std.testing.expectEqualDeep(preserved, owner.observe(value, 0));
}

test "native feed allocation prefixes remain observable resettable and destroyable" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, feedCampaign, .{});
}
fn feedCampaign(allocator: std.mem.Allocator) !void {
    const value = try create(allocator);
    defer owner.destroy(value);
    feedAll(value, "A\x1b]0;native allocated title\x07\x1b]52;c;?\x07") catch |err| {
        const before_reset = owner.observe(value, 0);
        owner.reset(value);
        const after_reset = owner.observe(value, 0);
        try std.testing.expectEqual(before_reset.terminal_revision + 1, after_reset.terminal_revision);
        return err;
    };
    try std.testing.expectEqual(@as(u21, 'A'), owner.observation(value).semanticView(0).cellAt(0, 0));
}

test "native feed success yields exact reply and synchronized boundaries" {
    const value = try create(std.testing.allocator);
    defer owner.destroy(value);
    const bytes = "A\x1b[5nTAIL";
    const first = try owner.feed(value, bytes, 17);
    try std.testing.expect(first.consumed == 5 and first.mutations & c.HVT_MUTATION_TEXT != 0);
    try std.testing.expectEqual(@as(usize, 4), try pending(value));
    try feedAll(value, bytes[first.consumed..]);
    const held = try owner.feed(value, "\x1b[?2026hX", 18);
    try std.testing.expect(held.held == 1);
    const released = try owner.feed(value, "\x1b[?2026lY", 19);
    try std.testing.expect(released.synchronized_ended == 1 and released.held == 0 and released.consumed == 8);
    try feedAll(value, "\x1b[?2026lY"[released.consumed..]);
    const empty = try owner.feed(value, "", 20);
    try std.testing.expect(empty.consumed == 0);
}

test "native feed partial error preserves applied prefix and permits explicit work service" {
    const value = try create(std.testing.allocator);
    defer owner.destroy(value);
    var filled: u16 = 0;
    while (filled < 1024) : (filled += 1) {
        // zig-audit: acknowledge discard
        // reason: The pressure proof counts retained bells and checks the failed marked prefix separately.
        _ = owner.feed(value, "\x07", 1) catch |err| switch (err) {
            error.ConsequencePressure => break,
            else => return err,
        };
    }
    try std.testing.expect(filled > 0 and filled < 1024);
    const before = owner.observe(value, 0);
    try std.testing.expectError(error.ConsequencePressure, owner.feed(value, "Z\x07", 2));
    try std.testing.expect(owner.observe(value, 0).terminal_revision > before.terminal_revision);
    try std.testing.expectEqual(@as(u21, 'Z'), owner.observation(value).semanticView(0).cellAt(0, 0));
    owner.reset(value);
    try std.testing.expectEqual(filled, owner.observation(value).consequenceCount());
    while (owner.observation(value).consequenceHead()) |head| try owner.consumeRequest(value, head.id());
    try feedAll(value, "R");
    try std.testing.expectEqual(@as(u21, 'R'), owner.observation(value).semanticView(0).cellAt(0, 0));
}

test "native pasted output unwinds every bracketed allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, pasteCampaign, .{});
}
fn pasteCampaign(allocator: std.mem.Allocator) !void {
    const value = try create(allocator);
    defer owner.destroy(value);
    try feedAll(value, "\x1b[?2004h");
    var bytes: [32]u8 = @splat(0xa5);
    const written = owner.encode(value, .{ .paste = "paste" }, &bytes) catch |err| {
        try std.testing.expect(std.mem.allEqual(u8, &bytes, 0xa5));
        return err;
    };
    try std.testing.expectEqualSlices(u8, "\x1b[200~paste\x1b[201~", bytes[0..written]);
    try std.testing.expect(bytes[written] == 0xa5);
}

test "native plain paste and ordinary keys need no allocator after construction" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const value = try create(failing.allocator());
    defer owner.destroy(value);
    failing.fail_index = failing.alloc_index;
    var output_bytes: [c.HVT_INPUT_BUFFER_BYTES + 1]u8 = @splat(0xa5);
    const plain = try owner.encode(value, .{ .paste = "plain" }, &output_bytes);
    try std.testing.expectEqualSlices(u8, "plain", output_bytes[0..plain]);
    const key = try bindings.namedInput(c.HVT_KEY_UP, c.HVT_PRESS, 0);
    const count = try owner.encode(value, key, &output_bytes);
    try std.testing.expectEqualSlices(u8, "\x1b[A", output_bytes[0..count]);
    try std.testing.expect(output_bytes[c.HVT_INPUT_BUFFER_BYTES] == 0xa5);
}

test "native paste overlap rejects while adjacent and unused tail ranges remain valid" {
    const value = try create(std.testing.allocator);
    defer owner.destroy(value);
    var bytes: [64]u8 = @splat(0xa5);
    @memcpy(bytes[20..23], "abc");
    const count = try owner.encode(value, .{ .paste = bytes[20..23] }, &bytes);
    try std.testing.expectEqualSlices(u8, "abc", bytes[0..count]);
    try std.testing.expectError(error.InvalidArgument, owner.encode(value, .{ .paste = bytes[0..3] }, bytes[0..15]));
    @memcpy(bytes[15..18], "xyz");
    try std.testing.expectEqual(@as(usize, 3), try owner.encode(value, .{ .paste = bytes[15..18] }, bytes[0..15]));
    try std.testing.expectEqualSlices(u8, "xyz", bytes[0..3]);
    var short: [14]u8 = @splat(0xa5);
    try std.testing.expectError(error.BufferTooSmall, owner.encode(value, .{ .paste = "abc" }, &short));
    try std.testing.expect(std.mem.allEqual(u8, &short, 0xa5));
}

test "native mouse mask and capacity admission precede stateful locator effects" {
    const value = try create(std.testing.allocator);
    defer owner.destroy(value);
    try feedAll(value, "\x1b[1;0'z");
    var bytes: [c.HVT_INPUT_BUFFER_BYTES]u8 = @splat(0xa5);
    const inside = try bindings.mouseInput(c.HVT_MOUSE_MOVE, c.HVT_BUTTON_NONE, 0, 0, 0, 0, 0, 0xffffffff, 0xffffffff);
    try std.testing.expectEqual(@as(usize, 0), try owner.encode(value, inside, &bytes));
    try feedAll(value, "\x1b[1;1;1;1'w");
    const event = try bindings.mouseInput(c.HVT_MOUSE_PRESS, c.HVT_BUTTON_LEFT, 0, 1, 2, 3, 0, 0xffffffff, 0xffffffff);
    const before = owner.observe(value, 0);
    try std.testing.expectError(error.BufferTooSmall, owner.encode(value, event, bytes[0 .. bytes.len - 1]));
    try std.testing.expectEqualDeep(before, owner.observe(value, 0));
    try std.testing.expectEqual(@as(usize, 0), try pending(value));
    try std.testing.expect(std.mem.allEqual(u8, &bytes, 0xa5));
    for (0..256) |mask| {
        const bits: u8 = @intCast(mask);
        if (mask > 7) try std.testing.expectError(error.InvalidArgument, bindings.mouseInput(c.HVT_MOUSE_PRESS, c.HVT_BUTTON_LEFT, 0xff, bits, 2, 3, 0, 0xffffffff, 0xffffffff)) else {
            const valid = try bindings.mouseInput(c.HVT_MOUSE_PRESS, c.HVT_BUTTON_LEFT, 0xff, bits, 2, 3, 0, 0xffffffff, 0xffffffff);
            try std.testing.expect(valid.mouse.pixel_x == null and valid.mouse.pixel_y == null);
        }
    }
    // zig-audit: acknowledge discard
    // reason: Locator-only reporting legitimately returns zero ordinary mouse bytes; the proof checks its queued canonical report.
    _ = try owner.encode(value, event, &bytes);
    var required: usize = 0;
    try owner.copyReplies(value, &bytes, &required);
    try std.testing.expectEqualSlices(u8, "\x1b[10;4;3;4;1&w", bytes[0..required]);
}

test "native search and copied selection unwind all temporary allocation prefixes" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, queryCampaign, .{});
}
fn queryCampaign(allocator: std.mem.Allocator) !void {
    const value = try create(allocator);
    defer owner.destroy(value);
    try feedAll(value, "foo bar");
    var match: c.hvt_search_match = undefined;
    try owner.search(value, "bar", false, false, 0, 0, &match);
    try std.testing.expect(match.found == 1 and match.start_column == 4);
    var bytes: [16]u8 = @splat(0xa5);
    const count = try owner.copySelection(value, 0, 0, 0, 6, 8, false, &bytes);
    try std.testing.expectEqualSlices(u8, "foo bar", bytes[0..count]);
    try std.testing.expect(bytes[count] == 0xa5);
}

const Reply = enum { clipboard, pointer, color, container };
test "native typed replies preserve exact head at every allocation prefix" {
    inline for (.{ Reply.clipboard, Reply.pointer, Reply.color, Reply.container }) |kind|
        try std.testing.checkAllAllocationFailures(std.testing.allocator, replyCampaign, .{kind});
}
fn replyCampaign(allocator: std.mem.Allocator, kind: Reply) !void {
    const value = try create(allocator);
    defer owner.destroy(value);
    const query = switch (kind) {
        .clipboard => "\x1b]52;c;?\x07",
        .pointer => "\x1b]22;?default\x07",
        .color => "\x1b[?996n",
        .container => "\x1b[19t",
    };
    try feedAll(value, query);
    const id = owner.observation(value).consequenceHead().?.id();
    const before = owner.observe(value, 0);
    const result = switch (kind) {
        .clipboard => owner.replyClipboard(value, id, "approved"),
        .pointer => owner.replyPointerShape(value, id, "default"),
        .color => owner.replyColorPreference(value, id, .dark),
        .container => owner.replyContainer(value, id, .{ .screen_cells = .{ .rows = 2, .cols = 8 } }),
    };
    result catch |err| {
        try std.testing.expectEqual(id, owner.observation(value).consequenceHead().?.id());
        try std.testing.expectEqualDeep(before, owner.observe(value, 0));
        try std.testing.expectEqual(@as(usize, 0), try pending(value));
        return err;
    };
    try std.testing.expect(owner.observation(value).consequenceHead() == null and try pending(value) != 0);
}

test "native reply saturation preserves request geometry and exact prefix consumption" {
    const value = try create(std.testing.allocator);
    defer owner.destroy(value);
    try feedAll(value, "\x1b[?2048h");
    try owner.consumeReplies(value, try pending(value));
    for (0..16384) |_| try feedAll(value, "\x1b[5n");
    try std.testing.expectEqual(@as(usize, 65536), try pending(value));
    try feedAll(value, "\x1b]52;c;?\x07");
    const head = owner.observation(value).consequenceHead().?.id();
    const before = owner.observe(value, 0);
    try std.testing.expectError(error.ReplyLimit, owner.replyClipboard(value, head, ""));
    try std.testing.expectEqual(head, owner.observation(value).consequenceHead().?.id());
    try std.testing.expectEqualDeep(before, owner.observe(value, 0));
    try std.testing.expectError(error.ReplyLimit, owner.resize(value, 3, 10, 12, 24));
    try std.testing.expectEqualDeep(before, owner.observe(value, 0));
    try std.testing.expectError(error.InvalidReplyCount, owner.consumeReplies(value, std.math.maxInt(usize)));
    try owner.consumeReplies(value, 0);
    try std.testing.expectEqualDeep(before, owner.observe(value, 0));
    try owner.consumeReplies(value, 7);
    try std.testing.expectEqual(@as(usize, 65529), try pending(value));
    try owner.consumeReplies(value, 65529);
    try owner.replyClipboard(value, head, "");
    try std.testing.expect(owner.observation(value).consequenceHead() == null);
}

const Response = enum { clipboard, pointer, color, container, decline };
fn namedReply(value: *owner.Owner, id: u64, response: Response) owner.Error!void {
    return switch (response) {
        .clipboard => owner.replyClipboard(value, id, "approved"),
        .pointer => owner.replyPointerShape(value, id, "default"),
        .color => owner.replyColorPreference(value, id, .dark),
        .container => owner.replyContainer(value, id, .{ .screen_cells = .{ .rows = 2, .cols = 8 } }),
        .decline => owner.declineContainer(value, id),
    };
}
test "native named replies distinguish exact wrong family from stale identity" {
    for ([_]Reply{ .clipboard, .pointer, .color, .container }) |kind| {
        const value = try create(std.testing.allocator);
        defer owner.destroy(value);
        const query = switch (kind) {
            .clipboard => "\x1b]52;c;?\x07",
            .pointer => "\x1b]22;?default\x07",
            .color => "\x1b[?996n",
            .container => "\x1b[19t",
        };
        try feedAll(value, "\x1b[5n");
        try feedAll(value, query);
        const head = owner.observation(value).consequenceHead().?;
        const before = owner.observe(value, 0);
        var payload: [64]u8 = undefined;
        var payload_len: usize = 0;
        try bindings.requests.copyPayload(owner.observation(value), head.id(), &payload, &payload_len);
        var replies: [64]u8 = undefined;
        var replies_len: usize = 0;
        try owner.copyReplies(value, &replies, &replies_len);
        for ([_]Response{ .pointer, .clipboard, .color, .container, .decline }) |response| {
            const same_family = switch (response) {
                .clipboard => kind == .clipboard,
                .pointer => kind == .pointer,
                .color => kind == .color,
                .container, .decline => kind == .container,
            };
            if (!same_family) {
                try std.testing.expectError(error.RequestMismatch, namedReply(value, head.id(), response));
                try unchangedReplyHead(value, head, before, payload[0..payload_len], replies[0..replies_len]);
            }
            try std.testing.expectError(error.StaleRequest, namedReply(value, head.id() + 1, response));
            try unchangedReplyHead(value, head, before, payload[0..payload_len], replies[0..replies_len]);
        }
        const correct: Response = switch (kind) {
            .clipboard => .clipboard,
            .pointer => .pointer,
            .color => .color,
            .container => .container,
        };
        try namedReply(value, head.id(), correct);
        try std.testing.expect(owner.observation(value).consequenceHead() == null);
        for ([_]Response{ .clipboard, .pointer, .color, .container, .decline }) |response|
            try std.testing.expectError(error.StaleRequest, namedReply(value, head.id(), response));
    }
}
fn unchangedReplyHead(value: *owner.Owner, head: bindings.Terminal.Consequence, before: c.hvt_state, payload: []const u8, replies: []const u8) !void {
    try std.testing.expectEqualDeep(head, owner.observation(value).consequenceHead().?);
    try std.testing.expectEqualDeep(before, owner.observe(value, 0));
    var bytes: [64]u8 = undefined;
    var required: usize = 0;
    try bindings.requests.copyPayload(owner.observation(value), head.id(), &bytes, &required);
    try std.testing.expectEqualSlices(u8, payload, bytes[0..required]);
    try owner.copyReplies(value, &bytes, &required);
    try std.testing.expectEqualSlices(u8, replies, bytes[0..required]);
}

fn graphicsCopy(value: *const owner.Owner, history: u32, images: []c.hvt_image, placements: []c.hvt_image_placement) !c.hvt_graphics {
    var result: c.hvt_graphics = undefined;
    try bindings.graphics.copyManifest(owner.observation(value), history, images.ptr, images.len, placements.ptr, placements.len, &result);
    return result;
}
const graphics_packet = "\x1b_Ga=T,f=32,s=2,v=2,i=7,x=1,y=0,w=1,h=2,X=3,Y=5,z=-2,c=1,r=1,C=1,q=2;AQIDBAUGBwgJCgsMDQ4PEA==\x1b\\";
const red_unplaced = "\x1b_Ga=t,f=32,s=1,v=1,i=56,q=2;/wAA/w==\x1b\\";
const red_placeholder = "\x1b[1;1H\x1b[38;5;56m\xf4\x8e\xbb\xae\xcc\x85\xcc\x85\x1b[0m";

fn graphicsEquivalent(value: *const owner.Owner, history: u32, images: []c.hvt_image, placements: []c.hvt_image_placement) !c.hvt_graphics {
    const before = owner.observe(value, history);
    const expected = owner.observation(value).images(history);
    const actual = try graphicsCopy(value, history, images, placements);
    try std.testing.expectEqualDeep(before, owner.observe(value, history));
    try std.testing.expectEqual(expected.semantic_generation, actual.terminal_revision);
    try std.testing.expectEqual(expected.generation, actual.graphics_revision);
    try std.testing.expectEqual(expected.content_generation, actual.content_revision);
    try std.testing.expectEqual(expected.view.history_offset, actual.history_offset);
    try std.testing.expectEqual(expected.cell_pixel_width, actual.cell_width);
    try std.testing.expectEqual(expected.cell_pixel_height, actual.cell_height);
    try std.testing.expectEqual(expected.view.rows, actual.rows);
    try std.testing.expectEqual(expected.view.cols, actual.columns);
    try std.testing.expectEqual(@intFromBool(expected.view.is_alternate_screen), actual.alternate_screen);
    try std.testing.expect(std.mem.allEqual(u8, &actual.reserved, 0));
    try std.testing.expectEqual(expected.imageCount(), actual.image_count);
    for (images[0..actual.image_count], 0..) |copied, index| {
        const image = expected.image(index).?;
        try std.testing.expectEqual(image.id, copied.image_id);
        try std.testing.expectEqual(image.generation, copied.generation);
        try std.testing.expectEqual(image.width, copied.width);
        try std.testing.expectEqual(image.height, copied.height);
        try std.testing.expectEqual(image.pixels.len, copied.byte_count);
    }
    var visible: usize = 0;
    for (0..expected.placementCount()) |index| {
        const placement = expected.placement(index) orelse continue;
        const copied = placements[visible];
        try std.testing.expectEqual(placement.image_id, copied.image_id);
        try std.testing.expectEqual(placement.generation, copied.generation);
        try std.testing.expectEqual(placement.row, copied.row);
        try std.testing.expectEqual(placement.col, copied.column);
        try std.testing.expectEqual(placement.source_x, copied.source_x);
        try std.testing.expectEqual(placement.source_y, copied.source_y);
        try std.testing.expectEqual(placement.source_width, copied.source_width);
        try std.testing.expectEqual(placement.source_height, copied.source_height);
        try std.testing.expectEqual(placement.cell_x, copied.cell_x);
        try std.testing.expectEqual(placement.cell_y, copied.cell_y);
        try std.testing.expectEqual(placement.pixel_width, copied.pixel_width);
        try std.testing.expectEqual(placement.pixel_height, copied.pixel_height);
        try std.testing.expectEqual(placement.z, copied.z);
        try std.testing.expectEqual(@as(u32, 0), copied.reserved);
        visible += 1;
    }
    try std.testing.expectEqual(visible, actual.placement_count);
    return actual;
}

test "native copied graphics preserves dense inventory and sparse physical placeholder history bank projection" {
    const value = try create(std.testing.allocator);
    defer owner.destroy(value);
    var images: [3]c.hvt_image = undefined;
    var placements: [4]c.hvt_image_placement = undefined;
    const empty = try graphicsEquivalent(value, 0, &images, &placements);
    try std.testing.expect(empty.image_count == 0 and empty.placement_count == 0);
    try feedAll(value, red_unplaced ++ graphics_packet);
    const physical = try graphicsEquivalent(value, 0, &images, &placements);
    try std.testing.expect(physical.image_count == 2 and physical.placement_count == 1);
    try std.testing.expect(placements[0].source_x == 1 and placements[0].source_height == 2 and placements[0].z == -2);
    try std.testing.expect(placements[0].cell_x == 3 and placements[0].cell_y == 5);
    try feedAll(value, "\r\nL\r\nM\r\nN");
    const live = try graphicsEquivalent(value, 0, &images, &placements);
    try std.testing.expectEqual(@as(u32, 0), live.placement_count);
    const history = try graphicsEquivalent(value, std.math.maxInt(u32), &images, &placements);
    try std.testing.expect(history.history_offset > 0 and history.placement_count == 1);
    try feedAll(value, "\x1b[?1049h\x1b_Ga=T,i=56,p=2,c=1,r=1,U=1,C=1,q=2,s=1,v=1;/wAA/w==\x1b\\" ++ red_placeholder);
    const alternate = try graphicsEquivalent(value, std.math.maxInt(u32), &images, &placements);
    try std.testing.expect(alternate.alternate_screen == 1 and alternate.history_offset == 0 and alternate.image_count == 3);
    try std.testing.expectEqual(@as(u32, 1), alternate.placement_count);
    try std.testing.expect(owner.observation(value).images(0).placementCount() > alternate.placement_count);
    try feedAll(value, "\x1b[?1049l");
    const returned = try graphicsEquivalent(value, std.math.maxInt(u32), &images, &placements);
    try std.testing.expect(returned.alternate_screen == 0 and returned.placement_count == 1);
}

test "native graphics permits unknown pixels and checks both arrays before any write" {
    const value = try owner.create(std.testing.allocator, &.{ .rows = 2, .columns = 8, .history_rows = 4, .reserved = 0, .cell_width = 0, .cell_height = 0 });
    defer owner.destroy(value);
    try feedAll(value, "\x1b_Ga=T,f=32,s=1,v=1,i=7,C=1,q=2;AQIDBA==\x1b\\");
    var images: [2]c.hvt_image = undefined;
    var placements: [2]c.hvt_image_placement = undefined;
    const result = try graphicsEquivalent(value, 0, &images, &placements);
    try std.testing.expect(result.cell_width == 0 and result.cell_height == 0 and result.placement_count == 1);
    const observed = owner.observation(value);
    var out: c.hvt_graphics = undefined;
    for (0..2) |short| {
        @memset(std.mem.asBytes(&images), 0xa5);
        @memset(std.mem.asBytes(&placements), 0xa5);
        try std.testing.expectError(error.BufferTooSmall, bindings.graphics.copyManifest(observed, 0, &images, if (short == 0) 0 else images.len, &placements, if (short == 1) 0 else placements.len, &out));
        try std.testing.expectEqualDeep(result, out);
        try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&images), 0xa5));
        try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&placements), 0xa5));
    }
    try bindings.graphics.copyManifest(observed, 0, &images, images.len, &placements, placements.len, &out);
    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&images[1]), 0xa5));
    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&placements[1]), 0xa5));
    try std.testing.expectError(error.ResourceLimit, bindings.graphics.copyManifest(observed, 0, &images, c.HVT_MAX_IMAGES + 1, &placements, 1, &out));
    try std.testing.expectEqualDeep(std.mem.zeroes(c.hvt_graphics), out);
    try std.testing.expectError(error.ResourceLimit, bindings.graphics.copyManifest(observed, 0, &images, 1, &placements, c.HVT_MAX_IMAGE_PLACEMENTS + 1, &out));
    try std.testing.expectError(error.InvalidArgument, bindings.graphics.copyManifest(observed, 0, null, 1, &placements, 1, &out));
    try std.testing.expectError(error.InvalidArgument, bindings.graphics.copyManifest(observed, 0, &images, 1, null, 1, &out));
    @memset(std.mem.asBytes(&images), 0xa5);
    @memset(std.mem.asBytes(&placements), 0xa5);
    // Both fake pointers are aligned; checked addition rejects them before any access.
    // zig-audit: acknowledge ptr_from_int
    // reason: An aligned wrapping address must be rejected by prefix admission before any memory access.
    const wrapping_image: [*]c.hvt_image = @ptrFromInt(std.math.maxInt(usize) - 7);
    // zig-audit: acknowledge ptr_from_int
    // reason: A wrapping second array proves neither array is written before both prefixes are admitted.
    const wrapping_placement: [*]c.hvt_image_placement = @ptrFromInt(std.math.maxInt(usize) - 7);
    try std.testing.expectError(error.InvalidArgument, bindings.graphics.copyManifest(observed, 0, wrapping_image, 1, &placements, 1, &out));
    try std.testing.expectError(error.InvalidArgument, bindings.graphics.copyManifest(observed, 0, &images, 1, wrapping_placement, 1, &out));
    try std.testing.expectEqualDeep(std.mem.zeroes(c.hvt_graphics), out);
    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&images), 0xa5));
    try std.testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&placements), 0xa5));
}

test "native RGBA copies survive mutation destruction and reject unrelated reset replacement contexts" {
    var images: [2]c.hvt_image = undefined;
    var placements: [2]c.hvt_image_placement = undefined;
    var pixels: [17]u8 = @splat(0xa5);
    var copied: c.hvt_image = undefined;
    var required: usize = 99;
    {
        const value = try create(std.testing.allocator);
        defer owner.destroy(value);
        try feedAll(value, graphics_packet);
        const manifest = try graphicsCopy(value, 0, &images, &placements);
        copied = images[0];
        const observed = owner.observation(value);
        const before = owner.observe(value, 0);
        try std.testing.expectError(error.BufferTooSmall, bindings.graphics.copyPixels(observed, manifest.terminal_revision, copied.image_id, copied.generation, null, 0, &required));
        try std.testing.expectEqual(@as(usize, 16), required);
        try std.testing.expectError(error.BufferTooSmall, bindings.graphics.copyPixels(observed, manifest.terminal_revision, copied.image_id, copied.generation, &pixels, 15, &required));
        try std.testing.expect(std.mem.allEqual(u8, &pixels, 0xa5));
        try bindings.graphics.copyPixels(observed, manifest.terminal_revision, copied.image_id, copied.generation, &pixels, pixels.len, &required);
        try std.testing.expectEqual(@as(usize, 16), required);
        try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 }, pixels[0..16]);
        try std.testing.expect(pixels[16] == 0xa5);
        try std.testing.expectEqualDeep(before, owner.observe(value, 0));
        var rejected: [16]u8 = @splat(0xa5);
        try std.testing.expectError(error.InvalidArgument, bindings.graphics.copyPixels(observed, manifest.terminal_revision, 0, copied.generation, &rejected, rejected.len, &required));
        try std.testing.expectError(error.InvalidArgument, bindings.graphics.copyPixels(observed, manifest.terminal_revision, copied.image_id, 0, &rejected, rejected.len, &required));
        try std.testing.expectError(error.InvalidArgument, bindings.graphics.copyPixels(observed, manifest.terminal_revision, copied.image_id, copied.generation, null, 1, &required));
        try std.testing.expectError(error.ResourceLimit, bindings.graphics.copyPixels(observed, manifest.terminal_revision, copied.image_id, copied.generation, &rejected, c.HVT_MAX_IMAGE_BYTES + 1, &required));
        // zig-audit: acknowledge ptr_from_int
        // reason: The hostile RGBA address exercises checked prefix addition without any memory access.
        try std.testing.expectError(error.InvalidArgument, bindings.graphics.copyPixels(observed, manifest.terminal_revision, copied.image_id, copied.generation, @ptrFromInt(std.math.maxInt(usize) - 2), rejected.len, &required));
        try std.testing.expectEqual(@as(usize, 0), required);
        try std.testing.expectError(error.ContextChanged, bindings.graphics.copyPixels(observed, manifest.terminal_revision, copied.image_id + 999, copied.generation, &rejected, rejected.len, &required));
        try std.testing.expectError(error.ContextChanged, bindings.graphics.copyPixels(observed, manifest.terminal_revision, copied.image_id, copied.generation + 1, &rejected, rejected.len, &required));
        try feedAll(value, "A");
        try std.testing.expectError(error.ContextChanged, bindings.graphics.copyPixels(observed, manifest.terminal_revision, copied.image_id, copied.generation, &rejected, rejected.len, &required));
        const current = try graphicsCopy(value, 0, &images, &placements);
        try feedAll(value, "\x1b_Ga=t,f=32,s=1,v=1,i=7,q=2;/wAA/w==\x1b\\");
        try std.testing.expectError(error.ContextChanged, bindings.graphics.copyPixels(observed, current.terminal_revision, copied.image_id, copied.generation, &rejected, rejected.len, &required));
        const replaced = try graphicsCopy(value, 0, &images, &placements);
        try std.testing.expect(images[0].generation != copied.generation);
        owner.reset(value);
        try std.testing.expectError(error.ContextChanged, bindings.graphics.copyPixels(observed, replaced.terminal_revision, images[0].image_id, images[0].generation, &rejected, rejected.len, &required));
        try std.testing.expectEqual(@as(usize, 0), required);
        try std.testing.expect(std.mem.allEqual(u8, &rejected, 0xa5));
    }
    try std.testing.expect(copied.width == 2 and copied.height == 2 and copied.byte_count == 16);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 }, pixels[0..16]);
}

test "native service reports pending scalar and exact unconsumed suffix" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const config = c.hvt_config{ .rows = 1, .columns = 512, .history_rows = 0, .reserved = 0, .cell_width = 8, .cell_height = 16 };
    const value = try owner.create(failing.allocator(), &config);
    defer owner.destroy(value);
    const grapheme = "e\u{0301}\u{0302}\u{0303}\u{0304}\u{0305}\u{0306}\u{0307}\u{0308}";
    var payload: [16384]u8 = undefined;
    var length: usize = 0;
    for (0..511) |_| {
        @memcpy(payload[length..][0..grapheme.len], grapheme);
        length += grapheme.len;
    }
    payload[length] = 'X';
    length += 1;
    failing.fail_index = failing.alloc_index;
    const first = try owner.feed(value, payload[0..length], 1);
    try std.testing.expectEqual(@as(u8, c.HVT_INPUT_OUT_OF_MEMORY), first.input_block);
    try std.testing.expect(first.consumed > 0 and first.consumed < length);
    try std.testing.expectError(error.InputPending, owner.resize(value, 1, 511, 8, 16));
    const stalled = try owner.feed(value, payload[first.consumed..length], 2);
    try std.testing.expectEqual(@as(usize, 0), stalled.consumed);
    try std.testing.expectEqual(@as(u8, c.HVT_INPUT_OUT_OF_MEMORY), stalled.input_block);
    failing.fail_index = std.math.maxInt(usize);
    const resumed = try owner.feed(value, payload[first.consumed..length], 3);
    try std.testing.expectEqual(@as(u8, c.HVT_INPUT_READY), resumed.input_block);
    try std.testing.expectEqual(length - first.consumed, resumed.consumed);
    const view = owner.observation(value).semanticView(0);
    const expected = [_]u21{ 'e', 0x301, 0x302, 0x303, 0x304, 0x305, 0x306, 0x307, 0x308 };
    var scalars: [24]u21 = undefined;
    for (0..511) |col| try std.testing.expectEqualSlices(u21, &expected, view.cellScalarsAt(0, @intCast(col), &scalars));
    try std.testing.expectEqual(@as(u21, 'X'), view.cellAt(0, 511));

    // Explicit reset cancels pending input instead of applying it to a new screen.
    const reset_owner = try owner.create(failing.allocator(), &config);
    defer owner.destroy(reset_owner);
    failing.fail_index = failing.alloc_index;
    const pending_before_reset = try owner.feed(reset_owner, payload[0..length], 4);
    try std.testing.expectEqual(@as(u8, c.HVT_INPUT_OUT_OF_MEMORY), pending_before_reset.input_block);
    owner.reset(reset_owner);
    failing.fail_index = std.math.maxInt(usize);
    const after_reset = try owner.feed(reset_owner, "X", 5);
    try std.testing.expectEqual(@as(u8, c.HVT_INPUT_READY), after_reset.input_block);
    try std.testing.expectEqual(@as(usize, 1), after_reset.consumed);
    try std.testing.expectEqual(@as(u21, 'X'), owner.observation(reset_owner).semanticView(0).cellAt(0, 0));
}

test "native graphics manifest retains centered pixel offsets spanning multiple cells" {
    const value = try create(std.testing.allocator);
    defer owner.destroy(value);
    try feedAll(value, "\x1b_Ga=T,i=7,s=1,v=1,c=6,r=1,C=1,q=2;AQIDBA==\x1b\\");
    var images: [1]c.hvt_image = undefined;
    var placements: [1]c.hvt_image_placement = undefined;
    const manifest = try graphicsEquivalent(value, 0, &images, &placements);
    try std.testing.expectEqual(@as(u32, 1), manifest.placement_count);
    try std.testing.expectEqual(@as(u16, 0), placements[0].row);
    try std.testing.expectEqual(@as(u16, 0), placements[0].column);
    try std.testing.expectEqual(@as(u32, 16), placements[0].cell_x);
    try std.testing.expectEqual(@as(u32, 0), placements[0].cell_y);
    try std.testing.expectEqual(@as(u32, 16), placements[0].pixel_width);
    try std.testing.expectEqual(@as(u32, 16), placements[0].pixel_height);
}

test "native blocked Kitty continuation resumes before finalization without losing staged bytes" {
    const a = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(a, .{});
    const value = try create(failing.allocator());
    defer owner.destroy(value);
    try feedAll(value, "\x1b]5522;type=write:id=r\x07");
    try owner.kittyWriteBegin(value, 1, .clipboard);
    try feedAll(value, "\x1b]5522;type=wdata:mime=YQ==;QQ==\x07");
    try std.testing.expectEqual(bindings.Terminal.KittyWriteProgress.staged, try owner.kittyWriteStage(value, 2));
    const chunk = "\x1b]5522;type=wdata:mime=YQ==;Qg==\x07";
    const final = "\x1b]5522;type=wdata\x07";
    failing.fail_index = failing.alloc_index;
    const blocked = try owner.feed(value, chunk ++ final, 1);
    try std.testing.expectEqual(c.HVT_INPUT_OUT_OF_MEMORY, blocked.input_block);
    try std.testing.expectEqual(chunk.len, blocked.consumed);
    try std.testing.expectEqual(0, blocked.mutations);
    try std.testing.expectError(error.InputPending, owner.resize(value, 3, 8, 8, 16));
    const stalled = try owner.feed(value, final, 2);
    try std.testing.expectEqual(c.HVT_INPUT_OUT_OF_MEMORY, stalled.input_block);
    try std.testing.expectEqual(0, stalled.consumed);
    try std.testing.expectEqual(blocked.terminal_revision, stalled.terminal_revision);
    failing.fail_index = std.math.maxInt(usize);
    const resumed = try owner.feed(value, final, 3);
    try std.testing.expectEqual(c.HVT_INPUT_READY, resumed.input_block);
    try std.testing.expectEqual(0, resumed.consumed);
    try std.testing.expect(resumed.mutations != 0 and resumed.terminal_revision > blocked.terminal_revision);
    try std.testing.expectEqual(bindings.Terminal.KittyWriteProgress.staged, try owner.kittyWriteStage(value, 3));
    try feedAll(value, final);
    try std.testing.expectEqual(bindings.Terminal.KittyWriteProgress.ready, try owner.kittyWriteStage(value, 4));
    const moved = try owner.kittyWriteTake(value, 4, a);
    defer {
        moved.deinit();
        a.destroy(moved);
    }
    try std.testing.expectEqualStrings("AB", moved.view().get("a").?);
    try owner.kittyWriteAck(value, 4, .DONE);
    var reply: [128]u8 = undefined;
    var count: usize = 0;
    try owner.copyReplies(value, &reply, &count);
    try std.testing.expectEqualStrings("\x1b]5522;type=write:status=DONE:id=r\x1b\\", reply[0..count]);
}

test "native reset cancels blocked clipboard capture or retention and keeps older requests" {
    const large = "\x1b]5522;type=write:id=" ++ @as([300]u8, @splat('Z')) ++ "\x07";
    for ([_][]const u8{ large, "\x1b]5522;type=read;Lg==\x07" }) |packet| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        const value = try create(failing.allocator());
        defer owner.destroy(value);
        try feedAll(value, "\x1b]5522;type=write:id=old\x07");
        failing.fail_index = failing.alloc_index;
        failing.resize_fail_index = failing.resize_index;
        const blocked = try owner.feed(value, packet, 1);
        try std.testing.expectEqual(c.HVT_INPUT_OUT_OF_MEMORY, blocked.input_block);
        try std.testing.expectEqual(@min(packet.len, "\x1b]5522;".len + 257), blocked.consumed);
        owner.reset(value);
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        try feedAll(value, "X\x1b]5522;type=write:id=next\x07");
        try std.testing.expectEqual(@as(u21, 'X'), owner.observation(value).semanticView(0).cellAt(0, 0));
        try std.testing.expectEqualStrings("type=write:id=old", owner.observation(value).consequenceHead().?.clipboard.payload);
        try owner.kittyDecline(value, 1);
        try std.testing.expectEqualStrings("type=write:id=next", owner.observation(value).consequenceHead().?.clipboard.payload);
        try owner.kittyDecline(value, 2);
        try std.testing.expect(owner.observation(value).consequenceHead() == null);
    }
}

test "native Kitty clipboard reply allocation failure preserves exact head and reset retires active read" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const value = try create(failing.allocator());
    defer owner.destroy(value);
    try feedAll(value, "\x1b]5522;type=read:loc=primary:id=r;YQ==\x07");
    const id = owner.observation(value).consequenceHead().?.id();
    const before = owner.observe(value, 0);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try std.testing.expectError(error.OutOfMemory, owner.kittyReadReply(value, id, .{ .begin = .primary }));
    try std.testing.expectEqualDeep(before, owner.observe(value, 0));
    try std.testing.expectEqual(id, owner.observation(value).consequenceHead().?.id());
    try std.testing.expectEqual(0, try pending(value));
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    try owner.kittyReadReply(value, id, .{ .begin = .primary });
    try std.testing.expectError(error.ReplyRequired, owner.consumeRequest(value, id));
    const epoch = owner.observation(value).resetSequence();
    owner.reset(value);
    try std.testing.expect(owner.observation(value).resetSequence() != epoch);
    try std.testing.expectError(error.StaleRequest, owner.kittyReadReply(value, id, .done));
    var output: [128]u8 = undefined;
    var count: usize = 0;
    try owner.copyReplies(value, &output, &count);
    try std.testing.expectEqualStrings("\x1b]5522;type=read:status=OK:loc=primary:id=r\x1b\\", output[0..count]);
}

test "native Kitty moved write allocation failure retains prepared ownership and aliases outlive source" {
    const a = std.testing.allocator;
    const value = try create(a);
    var live = true;
    defer if (live) owner.destroy(value);
    try feedAll(value, "\x1b]5522;type=write:loc=primary:id=r\x07");
    try owner.kittyWriteBegin(value, owner.observation(value).consequenceHead().?.id(), .primary);
    for ([_][]const u8{ "\x1b]5522;type=walias:mime=YQ==;Yg==\x07", "\x1b]5522;type=wdata:mime=YQ==;AP8=\x07" }) |packet| {
        try feedAll(value, packet);
        try std.testing.expectEqual(bindings.Terminal.KittyWriteProgress.staged, try owner.kittyWriteStage(value, owner.observation(value).consequenceHead().?.id()));
    }
    try feedAll(value, "\x1b]5522;type=wdata\x07");
    const id = owner.observation(value).consequenceHead().?.id();
    try std.testing.expectEqual(bindings.Terminal.KittyWriteProgress.ready, try owner.kittyWriteStage(value, id));
    const before = owner.observe(value, 0);
    const info = try owner.kittyWritePrepared(value, id);
    try std.testing.expectEqual(2, info.unique_bytes);
    try std.testing.expectEqual(2, info.count);
    try std.testing.expectError(error.OutOfMemory, owner.kittyWriteTake(value, id, std.testing.failing_allocator));
    try std.testing.expectEqualDeep(info, try owner.kittyWritePrepared(value, id));
    try std.testing.expectEqualDeep(before, owner.observe(value, 0));
    try std.testing.expectEqual(0, try pending(value));
    const moved = try owner.kittyWriteTake(value, id, a);
    defer {
        moved.deinit();
        a.destroy(moved);
    }
    try std.testing.expectError(error.InvalidClipboardResponse, owner.kittyWriteTake(value, id, std.testing.failing_allocator));
    try owner.kittyWriteAck(value, id, .DONE);
    owner.destroy(value);
    live = false;
    const first = moved.view().get("a").?;
    const alias = moved.view().get("b").?;
    try std.testing.expectEqual(first.ptr, alias.ptr);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255 }, alias);
}

test "C and canonical detached clipboard stream enforce the exact u32 aggregate without copying payloads" {
    if (comptime @import("builtin").os.tag != .linux or @sizeOf(usize) < 8) return error.SkipZigTest;
    const t = std.testing;
    const capacity: usize = @as(usize, std.math.maxInt(u32)) + 1;
    const half = capacity / 2;
    // Real readable caller storage, backed by lazy anonymous zero pages.
    // No initialization, private physical payload allocation or wire-sized
    // output buffer is required. Only the first bounded window is read.
    const mapped = try std.posix.mmap(null, capacity, .{ .READ = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
    defer std.posix.munmap(mapped);
    for (std.enums.values(bindings.Terminal.KittyLocation)) |location| {
        const value = try create(t.allocator);
        // zig-audit: acknowledge ptr_cast
        // reason: The public native Owner is exactly the constructor-owned object adapted by the C terminal handle.
        var raw: ?*c.hvt_terminal = @ptrCast(value);
        defer abi.hvt_release(&raw);
        const packet: []const u8 = if (location == .primary) "\x1b]5522;type=read:loc=primary:id=a/b+;YSB4IGI=\x07" else "\x1b]5522;type=read:id=a/b+;YSB4IGI=\x07";
        const progress = try owner.feed(value, packet, 1);
        try t.expectEqual(@as(u32, c.HVT_INPUT_READY), progress.input_block);
        try t.expectEqual(packet.len, progress.consumed);
        const head = owner.observation(value).consequenceHead().?.id();
        const before = owner.observe(value, 0);
        const canonical = [_]bindings.Terminal.KittyRepresentation{
            .{ .mime = "a", .bytes = mapped[0..half] },
            .{ .mime = "x", .bytes = "" },
            .{ .mime = "b", .bytes = mapped[half..] },
        };
        var items = [_]c.hvt_kitty_representation{
            .{ .mime = .{ .bytes = "a", .length = 1 }, .data = .{ .bytes = canonical[0].bytes.ptr, .length = canonical[0].bytes.len } },
            .{ .mime = .{ .bytes = "x", .length = 1 }, .data = .{ .bytes = null, .length = 0 } },
            .{ .mime = .{ .bytes = "b", .length = 1 }, .data = .{ .bytes = canonical[2].bytes.ptr, .length = canonical[2].bytes.len } },
        };
        var stream: ?*c.hvt_kitty_read_stream = null;
        defer abi.hvt_kitty_stream_release(&stream);
        const selected: u8 = if (location == .primary) c.HVT_KITTY_PRIMARY else c.HVT_KITTY_CLIPBOARD;
        // Each individual representation fits. Only the aggregate exceeds
        // the limit. Exercise canonical validation independently of C.
        try t.expectError(error.InvalidClipboardResponse, owner.kittyReadStream(value, head, location, &canonical));
        try t.expectEqualDeep(before, owner.observe(value, 0));
        try t.expectEqual(@as(u32, c.HVT_RESOURCE_LIMIT), abi.hvt_kitty_stream_open(c.HVT_NATIVE_VERSION, raw, head, selected, &items, items.len, &stream));
        try t.expect(stream == null);
        try t.expectEqualDeep(before, owner.observe(value, 0));
        try t.expectEqual(head, owner.observation(value).consequenceHead().?.id());
        try t.expectEqualStrings(packet[7 .. packet.len - 1], owner.observation(value).consequenceHead().?.clipboard.payload);
        var count: usize = 0;
        try owner.copyReplies(value, &.{}, &count);
        try t.expectEqual(@as(usize, 0), count);

        items[2].data.length -= 1;
        try t.expectEqual(@as(u32, c.HVT_OK), abi.hvt_kitty_stream_open(c.HVT_NATIVE_VERSION, raw, head, selected, &items, items.len, &stream));
        try t.expect(owner.observation(value).consequenceHead() == null);
        @memset(&items, std.mem.zeroes(c.hvt_kitty_representation));
        abi.hvt_release(&raw);

        // Independent lengths: 4096 zero bytes encode as 5462 A and ==.
        // The final 4095-byte chunk of the second MIME uses 5460 bytes.
        const opening = if (location == .primary) "\x1b]5522;type=read:status=OK:loc=primary:id=ab+\x1b\\" else "\x1b]5522;type=read:status=OK:id=ab+\x1b\\";
        const header = "\x1b]5522;type=read:status=DATA:id=ab+:mime=YQ==;";
        var full: [header.len + 5464 + 2]u8 = undefined;
        @memcpy(full[0..header.len], header);
        @memset(full[header.len..][0..5462], 'A');
        @memcpy(full[header.len + 5462 ..], "==\x1b\\");
        const tail = "\x1b]5522;type=read:status=DATA:id=ab+:mime=Yg==;".len + 5460 + 2;
        const done = "\x1b]5522;type=read:status=DONE:id=ab+\x1b\\".len;
        const total = opening.len + (half / 4096 + (half - 1) / 4096) * full.len + tail + done;
        var bytes: [c.HVT_KITTY_STREAM_WINDOW + 1]u8 = @splat(0xa5);
        var remaining: usize = 0;
        try t.expectEqual(@as(u32, c.HVT_OK), abi.hvt_kitty_stream_fill(stream, &bytes, c.HVT_KITTY_STREAM_WINDOW, &count, &remaining));
        const full_packets = (c.HVT_KITTY_STREAM_WINDOW - opening.len) / full.len;
        try t.expectEqual(opening.len + full_packets * full.len, count);
        try t.expectEqual(total - count, remaining);
        try t.expectEqualStrings(opening, bytes[0..opening.len]);
        for (0..full_packets) |i| try t.expectEqualStrings(&full, bytes[opening.len + i * full.len ..][0..full.len]);
        try t.expectEqual(@as(u8, 0xa5), bytes[count]);
        abi.hvt_kitty_stream_release(&stream);
        try t.expect(stream == null);
    }
}
