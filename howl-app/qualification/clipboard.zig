//! Real foreground clipboard scenario over the shared qualification desktop.
const std = @import("std");
const abi = @import("win32-abi");
const clipboard = @import("clipboard_peer.zig");
const witness = @import("witness.zig");
const desktop = @import("desktop.zig");
const Io = std.Io;

const clipboard_poll_ms = 20;
const max_wire = 160 * 1024;
const pause = desktop.pause;
const focus = desktop.focus;
const chord = desktop.chord;
const paste_start = std.unicode.utf8ToUtf16LeStringLiteral("\x1b[200~");
const paste_end = std.unicode.utf8ToUtf16LeStringLiteral("\x1b[201~");
const query_reply = std.unicode.utf8ToUtf16LeStringLiteral(witness.query_reply);
const sample = std.unicode.utf8ToUtf16LeStringLiteral(witness.sample);
const title = std.unicode.utf8ToUtf16LeStringLiteral(witness.title);
const selection = std.unicode.utf8ToUtf16LeStringLiteral(witness.marker);

/// Run the authorized clipboard scenario on a fresh exact candidate.
pub fn run(session: desktop.Session) !void {
    const allocator = session.init.arena.allocator();
    const io = session.init.io;
    const peer = abi.CreateWindowExW(0, std.unicode.utf8ToUtf16LeStringLiteral("STATIC"), std.unicode.utf8ToUtf16LeStringLiteral("Howl clipboard qualification"), 0, 100, 100, 300, 120, null, null, null, null) orelse return error.ClipboardWindow;
    defer desktop.require(abi.DestroyWindow(peer) != 0);
    try clipboard.publish(peer, "protocol-sentinel");
    var candidate = desktop.Candidate.create(session, .clipboard) catch |failure| {
        clipboard.clear(peer, null) catch |cleanup_failure| std.debug.panic("clipboard retirement: {t}", .{cleanup_failure});
        return failure;
    };
    defer candidate.destroy();
    const hwnd = candidate.hwnd;
    const dir = candidate.dir;
    defer clipboard.clear(peer, hwnd) catch |failure| std.debug.panic("clipboard retirement: {t}", .{failure});
    var expected = try std.ArrayList(u16).initCapacity(allocator, max_wire / 2);
    defer expected.deinit(allocator);
    expected.appendSliceAssumeCapacity(query_reply);
    try waitWire(io, dir, expected.items.len);
    try clipboard.expectText(peer, std.unicode.utf8ToUtf16LeStringLiteral("protocol-sentinel"));
    std.debug.print("PASS child clipboard requests preserve the native clipboard\n", .{});

    try clipboard.publish(peer, witness.sample);
    try chord(hwnd, &.{ abi.VK_CONTROL, abi.VK_SHIFT, 'V' });
    expected.appendSliceAssumeCapacity(paste_start);
    expected.appendSliceAssumeCapacity(sample);
    expected.appendSliceAssumeCapacity(paste_end);
    try waitWire(io, dir, expected.items.len);
    std.debug.print("PASS exact Unicode CRLF paste\n", .{});

    const large = try allocator.alloc(u8, witness.paste_limit + 1);
    @memset(large, 'x');
    try clipboard.publish(peer, large[0..witness.paste_limit]);
    try chord(hwnd, &.{ abi.VK_CONTROL, abi.VK_SHIFT, 'V' });
    expected.appendSliceAssumeCapacity(paste_start);
    expected.appendNTimesAssumeCapacity('x', witness.paste_limit);
    expected.appendSliceAssumeCapacity(paste_end);
    try waitWire(io, dir, expected.items.len);
    std.debug.print("PASS complete {d}-byte ASCII paste\n", .{witness.paste_limit});

    try clipboard.publish(peer, large);
    try refusePaste(io, dir, hwnd, &expected);
    try clipboard.publishRaw(peer, abi.CF_UNICODETEXT, &.{ 0xd800, 0 });
    try refusePaste(io, dir, hwnd, &expected);
    const format = abi.RegisterClipboardFormatW(std.unicode.utf8ToUtf16LeStringLiteral("Howl.Qualification.Binary"));
    if (format == 0) return error.ClipboardFormat;
    try clipboard.publishRaw(peer, format, &.{ 0x1314, 0x1516 });
    try refusePaste(io, dir, hwnd, &expected);
    try clipboard.publish(peer, "busy-sentinel");
    if (abi.OpenClipboard(peer) == 0) return error.ClipboardBusy;
    {
        defer desktop.require(abi.CloseClipboard() != 0);
        try refusePaste(io, dir, hwnd, &expected);
    }
    std.debug.print("PASS oversized, malformed, nontext and busy refusal\n", .{});

    try delayedPaste(io, dir, peer, hwnd, &expected);
    try qualifyField(io, dir, peer, hwnd, &expected);
    try clipboard.publish(peer, "terminal-copy-sentinel");
    try desktop.click(io, hwnd, 25, 59, 2);
    try chord(hwnd, &.{ abi.VK_CONTROL, abi.VK_SHIFT, 'C' });
    try clipboard.waitOwner(io, hwnd);
    try clipboard.expectText(peer, selection);
    try barrier(io, dir, hwnd, &expected);
    std.debug.print("PASS terminal selection copy\n", .{});

    try clipboard.clear(peer, hwnd);
    try candidate.requestClose();
    try candidate.finish(std.mem.sliceAsBytes(expected.items), "clipboard");
}

fn waitWire(io: Io, dir: Io.Dir, units: usize) !void {
    try desktop.waitWire(io, dir, units * 2);
}

/// An independently committed Unicode marker follows each refused gesture in
/// the native input queue, proving forward progress and zero leaked bytes.
fn barrier(io: Io, dir: Io.Dir, hwnd: abi.HWND, expected: *std.ArrayList(u16)) !void {
    try desktop.unicode(hwnd, &.{'~'});
    expected.appendAssumeCapacity('~');
    try waitWire(io, dir, expected.items.len);
}

fn refusePaste(io: Io, dir: Io.Dir, hwnd: abi.HWND, expected: *std.ArrayList(u16)) !void {
    try chord(hwnd, &.{ abi.VK_CONTROL, abi.VK_SHIFT, 'V' });
    try barrier(io, dir, hwnd, expected);
}

fn delayedPaste(io: Io, dir: Io.Dir, peer: abi.HWND, hwnd: abi.HWND, expected: *std.ArrayList(u16)) !void {
    var delayed: clipboard.Delayed = undefined;
    try delayed.start();
    defer delayed.stop() catch |failure| {
        std.debug.panic("delayed provider retirement: {t}", .{failure});
    };
    const start_until = abi.GetTickCount64() + 5000;
    while (abi.WaitForSingleObject(delayed.ready, 0) == abi.WAIT_TIMEOUT and abi.GetTickCount64() < start_until) try pause(io, clipboard_poll_ms);
    if (!delayed.admitted()) return error.DelayedClipboardStart;
    try chord(hwnd, &.{ abi.VK_CONTROL, abi.VK_SHIFT, 'V' });
    const until = abi.GetTickCount64() + 3000;
    while (abi.WaitForSingleObject(delayed.requested, 0) == abi.WAIT_TIMEOUT and abi.GetTickCount64() < until) try pause(io, clipboard_poll_ms);
    if (abi.WaitForSingleObject(delayed.requested, 0) != abi.WAIT_OBJECT_0) return error.DelayedClipboardRequestDeadline;
    if (abi.GetOpenClipboardWindow() != hwnd) {
        std.log.err("delayed reader HWND did not match the candidate", .{});
        return error.DelayedClipboardReader;
    }
    // zig-audit: acknowledge discard
    // reason: ShowWindow reports the previous state; focus() checks actual foreground ownership.
    _ = abi.ShowWindow(peer, abi.SW_SHOW);
    defer {
        // zig-audit: acknowledge discard
        // reason: The peer is hidden and subsequently destroyed by its unique owner.
        _ = abi.ShowWindow(peer, abi.SW_HIDE);
    }
    try focus(io, peer);
    desktop.require(abi.SetEvent(delayed.release) != 0);
    if (abi.WaitForSingleObject(delayed.rendered, 3000) != abi.WAIT_OBJECT_0) return error.DelayedClipboardRender;
    try pause(io, 350);
    if (abi.GetForegroundWindow() != peer) return error.QualificationFocus;
    try waitWire(io, dir, expected.items.len);
    try focus(io, hwnd);
    try barrier(io, dir, hwnd, expected);
    std.debug.print("PASS delayed clipboard refusal across actual foreground loss\n", .{});
}

fn qualifyField(io: Io, dir: Io.Dir, peer: abi.HWND, hwnd: abi.HWND, expected: *std.ArrayList(u16)) !void {
    try desktop.click(io, hwnd, 30, 19, 2);
    try chord(hwnd, &.{ abi.VK_CONTROL, 'A' });
    try clipboard.publish(peer, witness.title);
    try chord(hwnd, &.{ abi.VK_CONTROL, 'V' });
    try chord(hwnd, &.{ abi.VK_CONTROL, 'A' });
    try chord(hwnd, &.{ abi.VK_CONTROL, 'C' });
    try clipboard.waitOwner(io, hwnd);
    try clipboard.expectText(peer, title);

    try clipboard.publish(peer, "busy-cut");
    if (abi.OpenClipboard(peer) == 0) return error.ClipboardBusy;
    {
        defer desktop.require(abi.CloseClipboard() != 0);
        try chord(hwnd, &.{ abi.VK_CONTROL, 'X' });
        try pause(io, 250);
    }
    try chord(hwnd, &.{ abi.VK_CONTROL, 'A' });
    try chord(hwnd, &.{ abi.VK_CONTROL, 'C' });
    try clipboard.waitOwner(io, hwnd);
    try clipboard.expectText(peer, title);
    try clipboard.publish(peer, "cut-sentinel");
    try chord(hwnd, &.{ abi.VK_CONTROL, 'X' });
    try clipboard.waitOwner(io, hwnd);
    try clipboard.expectText(peer, title);
    try clipboard.publish(peer, witness.title);
    try chord(hwnd, &.{ abi.VK_CONTROL, 'V' });
    try chord(hwnd, &.{ abi.VK_CONTROL, 'A' });
    try chord(hwnd, &.{ abi.VK_CONTROL, 'C' });
    try clipboard.waitOwner(io, hwnd);
    try clipboard.expectText(peer, title);
    try chord(hwnd, &.{abi.VK_RETURN});
    try barrier(io, dir, hwnd, expected);
    std.debug.print("PASS field copy, paste, cut, busy cut and terminal isolation\n", .{});
}
