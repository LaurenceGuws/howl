//! Matched actual terminal scenes from independently launched native executables.
const std = @import("std");
const abi = @import("win32-abi");
const desktop = @import("desktop.zig");
const witness = @import("witness.zig");
const debug = @import("debug");

const query = std.unicode.utf8ToUtf16LeStringLiteral(witness.query_reply);
const Capture = struct { width: i32, height: i32, pixels: []u8 };

fn containsPatch(pixels: []const u8, rgb: [3]u8) bool {
    var count: u32 = 0;
    for (0..pixels.len / 4) |index| {
        const p = pixels[index * 4 ..][0..3];
        if (p[0] == rgb[2] and p[1] == rgb[1] and p[2] == rgb[0]) count += 1;
    }
    return count >= 64;
}

fn capture(session: desktop.Session) !Capture {
    const io = session.init.io;
    const allocator = session.init.gpa;
    var candidate = try desktop.Candidate.create(session, .render);
    defer candidate.destroy();
    try desktop.waitWire(io, candidate.dir, query.len * 2);
    const hwnd = candidate.hwnd;
    try desktop.placeForCapture(hwnd);
    var client: abi.RECT = undefined;
    if (abi.GetClientRect(hwnd, &client) == 0 or client.right < 700 or client.bottom < 400) return error.CaptureExtent;
    const crop: abi.RECT = .{ .left = 12, .top = 44, .right = @min(client.right - 24, 680), .bottom = @min(client.bottom - 24, 400) };
    var point: abi.POINT = .{ .x = 20, .y = 300 };
    if (abi.ClientToScreen(hwnd, &point) == 0 or abi.SetCursorPos(point.x, point.y) == 0) return error.CaptureExtent;
    try desktop.pause(io, 100);
    const until = abi.GetTickCount64() + 12000;
    var previous: ?[]u8 = null;
    defer if (previous) |pixels| allocator.free(pixels);
    while (abi.GetTickCount64() < until) {
        const pixels = desktop.captureClient(allocator, hwnd, crop, .displayed) catch |failure| switch (failure) {
            error.CaptureObscured => {
                try desktop.pause(io, 100);
                continue;
            },
            else => return failure,
        };
        var owned = true;
        defer if (owned) allocator.free(pixels);
        if (containsPatch(pixels, .{ 19, 113, 151 }) and containsPatch(pixels, .{ 218, 119, 45 })) {
            if (previous) |last| {
                if ((try debug.pixels.compare(last, pixels)).rgb_different == 0) {
                    try candidate.requestClose();
                    try candidate.finish(std.mem.sliceAsBytes(query[0..query.len]), "render");
                    for (0..pixels.len / 4) |index| pixels[index * 4 + 3] = 0;
                    owned = false;
                    return .{ .width = crop.right - crop.left, .height = crop.bottom - crop.top, .pixels = pixels };
                }
                allocator.free(last);
            }
            previous = pixels;
            owned = false;
        }
        try desktop.pause(io, 100);
    }
    return error.RenderCaptureDeadline;
}

/// Compare deterministic colored Unicode terminal pixels in actual desktop captures.
pub fn run(session: desktop.Session, reference_path: []const u8) !void {
    const allocator = session.init.gpa;
    var cursor: abi.POINT = undefined;
    if (abi.GetCursorPos(&cursor) == 0) return error.CaptureExtent;
    defer desktop.require(abi.SetCursorPos(cursor.x, cursor.y) != 0);
    const reference = try desktop.Session.open(session.init, reference_path);
    const first = try capture(reference);
    defer allocator.free(first.pixels);
    const second = try capture(session);
    defer allocator.free(second.pixels);
    if (first.width != second.width or first.height != second.height) return error.CaptureExtent;
    const result = try debug.pixels.compare(first.pixels, second.pixels);
    std.debug.print("Actual terminal {d}x{d}: {d} RGB pixels, {d} differing, max channel delta {d}\n", .{ first.width, first.height, result.pixels, result.rgb_different, result.max_channel_difference });
    if (result.rgb_different != 0) return error.RenderPixelMismatch;
    std.debug.print("PASS exact actual terminal RGB comparison sha256 reference={s} candidate={s}\n", .{ debug.evidence.hash(first.pixels), debug.evidence.hash(second.pixels) });
}
