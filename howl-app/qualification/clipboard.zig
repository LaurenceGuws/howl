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
    {
        errdefer clipboard.clear(peer, null) catch |failure| std.debug.panic("clipboard retirement: {t}", .{failure});
        try @import("clipboard_transport.zig").run(session);
        try clipboard.expectText(peer, std.unicode.utf8ToUtf16LeStringLiteral("protocol-sentinel"));
    }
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

    try delayedPaste(&candidate, peer, &expected, .complete);
    try delayedPaste(&candidate, peer, &expected, .focus_loss);
    try delayedPaste(&candidate, peer, &expected, .input);
    try delayedPaste(&candidate, peer, &expected, .timeout);
    try qualifyField(&candidate, peer, &expected);
    try delayedCopy(&candidate, peer, &expected);

    try clipboard.clear(peer, hwnd);
    try delayedPaste(&candidate, peer, &expected, .close);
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
    // Let the isolated read finish or expire before the independent progress marker.
    try pause(io, 1200);
    try barrier(io, dir, hwnd, expected);
}

const DelayedCase = enum { complete, focus_loss, input, timeout, close };

fn waitProcesses(io: Io, candidate: *const desktop.Candidate, count: u32) !void {
    const deadline = abi.GetTickCount64() + 2000;
    while (abi.GetTickCount64() < deadline) {
        if (try candidate.activeProcesses() == count) return;
        try pause(io, clipboard_poll_ms);
    }
    return error.ClipboardProcessRetirement;
}

fn awaitBlocked(candidate: *const desktop.Candidate, delayed: *clipboard.Delayed, baseline: u32, keys: []const u16) !void {
    const io = candidate.session.init.io;
    const hwnd = candidate.hwnd;
    const start_until = abi.GetTickCount64() + 5000;
    while (abi.WaitForSingleObject(delayed.ready, 0) == abi.WAIT_TIMEOUT and abi.GetTickCount64() < start_until) try pause(io, clipboard_poll_ms);
    if (!delayed.admitted()) return error.DelayedClipboardStart;
    try chord(hwnd, keys);
    const until = abi.GetTickCount64() + 3000;
    while (abi.WaitForSingleObject(delayed.requested, 0) == abi.WAIT_TIMEOUT and abi.GetTickCount64() < until) try pause(io, clipboard_poll_ms);
    if (abi.WaitForSingleObject(delayed.requested, 0) != abi.WAIT_OBJECT_0) return error.DelayedClipboardRequestDeadline;
    if (abi.GetOpenClipboardWindow() != hwnd) {
        std.log.err("delayed transfer HWND did not match the candidate", .{});
        return error.DelayedClipboardOwner;
    }
    const active = try candidate.activeProcesses();
    if (active != baseline + 1) {
        std.log.err("clipboard helper process count: baseline {d}, observed {d}", .{ baseline, active });
        return error.DelayedClipboardProcess;
    }
}

fn delayedPaste(candidate: *const desktop.Candidate, peer: abi.HWND, expected: *std.ArrayList(u16), scenario: DelayedCase) !void {
    const io = candidate.session.init.io;
    const dir = candidate.dir;
    const hwnd = candidate.hwnd;
    const baseline = try candidate.activeProcesses();
    var delayed: clipboard.Delayed = undefined;
    try delayed.start(.render);
    defer delayed.stop() catch |failure| {
        std.debug.panic("delayed provider retirement: {t}", .{failure});
    };
    try awaitBlocked(candidate, &delayed, baseline, &.{ abi.VK_CONTROL, abi.VK_SHIFT, 'V' });
    if (scenario == .complete) {
        desktop.require(abi.SetEvent(delayed.release) != 0);
        if (abi.WaitForSingleObject(delayed.completed, 3000) != abi.WAIT_OBJECT_0) return error.DelayedClipboardRender;
        expected.appendSliceAssumeCapacity(paste_start);
        expected.appendSliceAssumeCapacity(std.unicode.utf8ToUtf16LeStringLiteral("delayed-payload"));
        expected.appendSliceAssumeCapacity(paste_end);
        try waitWire(io, dir, expected.items.len);
        try waitProcesses(io, candidate, baseline);
        std.debug.print("PASS delayed clipboard successful completion\n", .{});
        return;
    }
    delayed.abandoned.store(true, .release);
    if (scenario == .close) {
        try candidate.requestClose();
        if (abi.WaitForSingleObject(candidate.process, 2000) != abi.WAIT_OBJECT_0) return error.QualificationCloseDeadline;
        try waitProcesses(io, candidate, 0);
        if (abi.WaitForSingleObject(delayed.completed, 0) != abi.WAIT_TIMEOUT) return error.DelayedClipboardPrematureRender;
        desktop.require(abi.SetEvent(delayed.release) != 0);
        if (abi.WaitForSingleObject(delayed.completed, 3000) != abi.WAIT_OBJECT_0) return error.DelayedClipboardRender;
        const cleanup_until = abi.GetTickCount64() + 1000;
        while (abi.GetOpenClipboardWindow() != null and abi.GetTickCount64() < cleanup_until) try pause(io, clipboard_poll_ms);
        try clipboard.clear(peer, delayed.hwnd);
        std.debug.print("PASS native close retires the complete candidate before provider rendering\n", .{});
        return;
    }
    switch (scenario) {
        .complete, .close => return error.DelayedClipboardProcess,
        .input => try barrier(io, dir, hwnd, expected),
        .timeout => {},
        .focus_loss => {
            // zig-audit: acknowledge discard
            // reason: ShowWindow reports the previous state; focus() checks actual foreground ownership.
            _ = abi.ShowWindow(peer, abi.SW_SHOW);
            try focus(io, peer);
        },
    }
    // Observe process retirement independently of the blocked provider.
    try waitProcesses(io, candidate, baseline);
    if (scenario == .focus_loss) {
        try focus(io, hwnd);
        // zig-audit: acknowledge discard
        // reason: The peer is hidden and subsequently destroyed by its unique owner.
        _ = abi.ShowWindow(peer, abi.SW_HIDE);
    }
    if (scenario == .timeout) try barrier(io, dir, hwnd, expected);
    if (abi.WaitForSingleObject(delayed.completed, 0) != abi.WAIT_TIMEOUT) return error.DelayedClipboardPrematureRender;
    desktop.require(abi.SetEvent(delayed.release) != 0);
    if (abi.WaitForSingleObject(delayed.completed, 3000) != abi.WAIT_OBJECT_0) return error.DelayedClipboardRender;
    try barrier(io, dir, hwnd, expected);
    std.debug.print("PASS delayed clipboard {t} retires the helper before provider rendering\n", .{scenario});
}

fn confirmPublication(candidate: *const desktop.Candidate, peer: abi.HWND, value: []const u16, baseline: u32) !void {
    const io = candidate.session.init.io;
    try clipboard.waitOwner(io, candidate.hwnd);
    try clipboard.expectText(peer, value);
    try waitProcesses(io, candidate, baseline);
    // Allow the native loop to consume the signalled transfer before next input.
    try pause(io, 100);
}

fn copyField(candidate: *const desktop.Candidate, peer: abi.HWND, baseline: u32) !void {
    try clipboard.publish(peer, "field-copy-sentinel");
    try chord(candidate.hwnd, &.{ abi.VK_CONTROL, 'A' });
    try chord(candidate.hwnd, &.{ abi.VK_CONTROL, 'C' });
    try confirmPublication(candidate, peer, title, baseline);
}

fn expectEmptyField(candidate: *const desktop.Candidate, peer: abi.HWND) !void {
    try clipboard.publish(peer, "empty-field-sentinel");
    try chord(candidate.hwnd, &.{ abi.VK_CONTROL, 'A' });
    try chord(candidate.hwnd, &.{ abi.VK_CONTROL, 'C' });
    try pause(candidate.session.init.io, 1200);
    if (abi.GetClipboardOwner() != peer) return error.FieldCutNotCommitted;
    try clipboard.expectText(peer, std.unicode.utf8ToUtf16LeStringLiteral("empty-field-sentinel"));
}

fn qualifyField(candidate: *const desktop.Candidate, peer: abi.HWND, expected: *std.ArrayList(u16)) !void {
    const io = candidate.session.init.io;
    const hwnd = candidate.hwnd;
    const baseline = try candidate.activeProcesses();
    try desktop.click(io, hwnd, 30, 19, 2);
    try chord(hwnd, &.{ abi.VK_CONTROL, 'A' });
    try clipboard.publish(peer, witness.title);
    try chord(hwnd, &.{ abi.VK_CONTROL, 'V' });
    try pause(io, 500);
    try copyField(candidate, peer, baseline);

    try clipboard.publish(peer, "busy-cut");
    if (abi.OpenClipboard(peer) == 0) return error.ClipboardBusy;
    {
        defer desktop.require(abi.CloseClipboard() != 0);
        try chord(hwnd, &.{ abi.VK_CONTROL, 'X' });
        try pause(io, 1200);
    }
    try copyField(candidate, peer, baseline);
    try delayedCut(candidate, peer, baseline, .input);
    try delayedCut(candidate, peer, baseline, .focus_loss);
    try delayedCut(candidate, peer, baseline, .timeout);
    try delayedCut(candidate, peer, baseline, .complete);
    try expectEmptyField(candidate, peer);
    try clipboard.publish(peer, witness.title);
    try chord(hwnd, &.{ abi.VK_CONTROL, 'V' });
    try pause(io, 500);
    try copyField(candidate, peer, baseline);
    try chord(hwnd, &.{abi.VK_RETURN});
    try barrier(io, candidate.dir, hwnd, expected);
    std.debug.print("PASS field copy, paste, cut, busy cut and terminal isolation\n", .{});
}

fn delayedCut(candidate: *const desktop.Candidate, peer: abi.HWND, baseline: u32, scenario: DelayedCase) !void {
    const io = candidate.session.init.io;
    const hwnd = candidate.hwnd;
    var delayed: clipboard.Delayed = undefined;
    try delayed.start(.destroy);
    defer delayed.stop() catch |failure| std.debug.panic("delayed provider retirement: {t}", .{failure});
    try awaitBlocked(candidate, &delayed, baseline, &.{ abi.VK_CONTROL, 'X' });
    switch (scenario) {
        .complete => {},
        .input => try chord(hwnd, &.{ abi.VK_CONTROL, 'A' }),
        .focus_loss => {
            // zig-audit: acknowledge discard
            // reason: focus independently verifies foreground ownership.
            _ = abi.ShowWindow(peer, abi.SW_SHOW);
            try focus(io, peer);
        },
        .timeout => try waitProcesses(io, candidate, baseline),
        .close => return error.DelayedClipboardProcess,
    }
    if (abi.WaitForSingleObject(delayed.completed, 0) != abi.WAIT_TIMEOUT) return error.DelayedClipboardPrematureRender;
    // Present subsequent input and focus facts while publication remains blocked.
    if (scenario == .input or scenario == .focus_loss) try pause(io, 100);
    desktop.require(abi.SetEvent(delayed.release) != 0);
    if (abi.WaitForSingleObject(delayed.completed, 3000) != abi.WAIT_OBJECT_0) return error.DelayedClipboardRender;
    if (scenario != .timeout) try confirmPublication(candidate, peer, title, baseline);
    if (scenario == .focus_loss) {
        try focus(io, hwnd);
        // zig-audit: acknowledge discard
        // reason: The peer is hidden and subsequently destroyed by its unique owner.
        _ = abi.ShowWindow(peer, abi.SW_HIDE);
    }
    if (scenario != .complete) try copyField(candidate, peer, baseline);
    std.debug.print("PASS delayed publication {t} and checked cut\n", .{scenario});
}

fn delayedCopy(candidate: *const desktop.Candidate, peer: abi.HWND, expected: *std.ArrayList(u16)) !void {
    const io = candidate.session.init.io;
    const hwnd = candidate.hwnd;
    const baseline = try candidate.activeProcesses();
    try desktop.click(io, hwnd, 25, 59, 2);
    var delayed: clipboard.Delayed = undefined;
    try delayed.start(.destroy);
    defer delayed.stop() catch |failure| std.debug.panic("delayed provider retirement: {t}", .{failure});
    try awaitBlocked(candidate, &delayed, baseline, &.{ abi.VK_CONTROL, abi.VK_SHIFT, 'C' });
    try barrier(io, candidate.dir, hwnd, expected);
    if (abi.WaitForSingleObject(delayed.completed, 0) != abi.WAIT_TIMEOUT) return error.DelayedClipboardPrematureRender;
    if (try candidate.activeProcesses() != baseline + 1) return error.DelayedClipboardProcess;
    desktop.require(abi.SetEvent(delayed.release) != 0);
    if (abi.WaitForSingleObject(delayed.completed, 3000) != abi.WAIT_OBJECT_0) return error.DelayedClipboardRender;
    try confirmPublication(candidate, peer, selection, baseline);
    std.debug.print("PASS terminal selection copy with input progress before owner release\n", .{});
}
