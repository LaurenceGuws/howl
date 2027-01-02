//! Real same-process HWNDs with independent console witnesses and retirement.
const std = @import("std");
const abi = @import("win32-abi");
const desktop = @import("desktop.zig");
const witness = @import("witness.zig");
const evidence = @import("debug").evidence;

const query = std.unicode.utf8ToUtf16LeStringLiteral(witness.query_reply);
const class = std.unicode.utf8ToUtf16LeStringLiteral("Wattle.Win32");

fn siblingWindow(candidate: *const desktop.Candidate, dir: std.Io.Dir) !abi.HWND {
    const io = candidate.session.init.io;
    var pid: u32 = 0;
    const thread = abi.GetWindowThreadProcessId(candidate.hwnd, &pid);
    if (thread == 0 or pid != abi.GetProcessId(candidate.process)) return error.WindowOwner;
    const until = abi.GetTickCount64() + 12_000;
    while (abi.GetTickCount64() < until) {
        var previous: abi.HWND = null;
        for (0..256) |_| {
            const hwnd = abi.FindWindowExW(null, previous, class, null) orelse break;
            previous = hwnd;
            if (hwnd == candidate.hwnd or abi.IsWindowVisible(hwnd) == 0) continue;
            var owner: u32 = 0;
            const actual = abi.GetWindowThreadProcessId(hwnd, &owner);
            if (owner != pid) continue;
            if (actual != thread) return error.WindowOwner;
            if (dir.access(io, "ready", .{})) |_| return hwnd else |failure| switch (failure) {
                error.FileNotFound => break,
                else => return failure,
            }
        }
        if (abi.WaitForSingleObject(candidate.process, 0) != abi.WAIT_TIMEOUT) return error.WindowOwner;
        try desktop.pause(io, 20);
    }
    return error.SiblingDeadline;
}

fn waitRetired(candidate: *const desktop.Candidate, hwnd: abi.HWND, active: u32) !void {
    const until = abi.GetTickCount64() + 5000;
    while (abi.GetTickCount64() < until) {
        if (abi.IsWindow(hwnd) == 0 and try candidate.activeProcesses() == active and abi.WaitForSingleObject(candidate.process, 0) == abi.WAIT_TIMEOUT) return;
        try desktop.pause(candidate.session.init.io, 20);
    }
    return error.WindowRetirementDeadline;
}

fn expectWire(session: desktop.Session, dir: std.Io.Dir, expected: []const u16) !void {
    const bytes = try dir.readFileAlloc(session.init.io, witness.wire_file, session.init.arena.allocator(), .limited(1024));
    if (!std.mem.eql(u8, bytes, std.mem.sliceAsBytes(expected))) return error.WindowWireMismatch;
    std.debug.print("PASS independent sibling wire {d} bytes sha256={s}\n", .{ bytes.len, evidence.hash(bytes) });
}

fn client(hwnd: abi.HWND) !abi.RECT {
    var rect: abi.RECT = undefined;
    if (abi.GetClientRect(hwnd, &rect) == 0) return error.WindowGeometry;
    return rect;
}

fn pixel(hwnd: abi.HWND, rect: abi.RECT) !u32 {
    const dc = abi.GetDC(hwnd) orelse return error.WindowPixel;
    defer desktop.require(abi.ReleaseDC(hwnd, dc) != 0);
    const value = abi.GetPixel(dc, rect.right - 32, rect.bottom - 32);
    if (value == abi.CLR_INVALID) return error.WindowPixel;
    return value;
}

fn resizeSibling(io: std.Io, primary: abi.HWND, sibling: abi.HWND) !void {
    const original = try client(primary);
    const before = try client(sibling);
    const color = try pixel(sibling, before);
    if (color == 0 or abi.SetWindowPos(sibling, null, 0, 0, 820, 550, abi.SWP_NOMOVE | abi.SWP_NOZORDER | abi.SWP_NOACTIVATE) == 0) return error.WindowGeometry;
    const until = abi.GetTickCount64() + 5000;
    while (abi.GetTickCount64() < until) {
        const after = try client(sibling);
        if (!std.meta.eql(before, after) and try pixel(sibling, after) == color) {
            if (!std.meta.eql(original, try client(primary))) return error.SiblingResizeLeak;
            return;
        }
        try desktop.pause(io, 20);
    }
    return error.SiblingResizeDeadline;
}

fn minimizePrimary(io: std.Io, primary: abi.HWND, sibling: abi.HWND, dir: std.Io.Dir) !void {
    const normal = try client(primary);
    // zig-audit: acknowledge discard
    // reason: ShowWindow reports previous visibility; IsIconic witnesses minimization.
    _ = abi.ShowWindow(primary, abi.SW_MINIMIZE);
    const until = abi.GetTickCount64() + 5000;
    while (abi.GetTickCount64() < until and abi.IsIconic(primary) == 0) try desktop.pause(io, 20);
    if (abi.IsIconic(primary) == 0 or abi.IsIconic(sibling) != 0) return error.WindowMinimize;
    try desktop.focus(io, sibling);
    try desktop.unicode(sibling, &.{'m'});
    try desktop.waitWire(io, dir, (query.len + 2) * 2);
    // zig-audit: acknowledge discard
    // reason: Observe normal geometry and native iconic state after restoration.
    _ = abi.ShowWindow(primary, abi.SW_RESTORE);
    const restored_until = abi.GetTickCount64() + 5000;
    while (abi.GetTickCount64() < restored_until) {
        if (abi.IsIconic(primary) == 0 and std.meta.eql(normal, try client(primary))) return;
        try desktop.pause(io, 20);
    }
    return error.WindowRestore;
}

fn close(hwnd: abi.HWND) !void {
    if (abi.PostMessageW(hwnd, abi.WM_CLOSE, 0, 0) == 0) return error.WindowRetirement;
}

/// Launch, resize, switch focus, close and reopen independent workspaces.
pub fn run(session: desktop.Session) !void {
    const io = session.init.io;
    var candidate = try desktop.Candidate.create(session, .windows);
    defer candidate.destroy();
    const primary = candidate.hwnd;
    const dir = try candidate.dir.openDir(io, "sibling", .{});
    defer dir.close(io);
    try desktop.waitWire(io, candidate.dir, query.len * 2);
    const baseline = try candidate.activeProcesses();
    try desktop.chord(primary, &.{ abi.VK_CONTROL, abi.VK_SHIFT, 'N' });
    var sibling = try siblingWindow(&candidate, dir);
    try desktop.waitWire(io, dir, query.len * 2);
    if (abi.GetForegroundWindow() != sibling) return error.NewWindowFocus;
    try resizeSibling(io, primary, sibling);
    try desktop.unicode(sibling, &.{'b'});
    try desktop.waitWire(io, dir, (query.len + 1) * 2);
    try minimizePrimary(io, primary, sibling, dir);
    try desktop.focus(io, primary);
    try desktop.unicode(primary, &.{'a'});
    try desktop.waitWire(io, candidate.dir, (query.len + 1) * 2);
    try close(sibling);
    try waitRetired(&candidate, sibling, baseline);
    try expectWire(session, dir, &(query.* ++ [_]u16{ 'b', 'm' }));
    try dir.deleteFile(io, witness.wire_file);
    try dir.deleteFile(io, "ready");
    try desktop.focus(io, primary);
    try desktop.unicode(primary, &.{'c'});
    try desktop.waitWire(io, candidate.dir, (query.len + 2) * 2);
    try desktop.chord(primary, &.{ abi.VK_CONTROL, abi.VK_SHIFT, 'N' });
    sibling = try siblingWindow(&candidate, dir);
    try desktop.waitWire(io, dir, query.len * 2);
    if (abi.GetForegroundWindow() != sibling) return error.NewWindowFocus;
    try desktop.unicode(sibling, &.{'d'});
    try desktop.waitWire(io, dir, (query.len + 1) * 2);
    try close(primary);
    try waitRetired(&candidate, primary, baseline);
    try desktop.focus(io, sibling);
    try desktop.unicode(sibling, &.{'e'});
    try desktop.waitWire(io, dir, (query.len + 2) * 2);
    try close(sibling);
    try candidate.finish(std.mem.sliceAsBytes(&(query.* ++ [_]u16{ 'a', 'c' })), "windows");
    try expectWire(session, dir, &(query.* ++ [_]u16{ 'd', 'e' }));
    std.debug.print("PASS independent same-thread HWNDs, resize, minimize, focus, reopen and orderly last-window exit\n", .{});
}
