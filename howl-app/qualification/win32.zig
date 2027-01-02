//! Opt-in native foreground qualification of an exact Howl executable.
//! The controller owns the candidate job, isolated configuration, native peer
//! and finite witnesses. No qualification code is linked into Howl itself.
const std = @import("std");
const abi = @import("win32-abi");
const clipboard = @import("clipboard_peer.zig");
const witness = @import("witness.zig");
const evidence = @import("debug").evidence;
const Io = std.Io;

const deadline_ms = 12_000;
const clipboard_poll_ms = 20;
const max_wire = 160 * 1024;
const paste_start = std.unicode.utf8ToUtf16LeStringLiteral("\x1b[200~");
const paste_end = std.unicode.utf8ToUtf16LeStringLiteral("\x1b[201~");
const query_reply = std.unicode.utf8ToUtf16LeStringLiteral(witness.query_reply);
const sample = std.unicode.utf8ToUtf16LeStringLiteral(witness.sample);
const title = std.unicode.utf8ToUtf16LeStringLiteral(witness.title);
const selection = std.unicode.utf8ToUtf16LeStringLiteral(witness.marker);

/// Run an explicitly authorized candidate proof or its independent console child.
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "--witness")) return witness.run(init);
    if (args.len != 3 or !std.mem.eql(u8, args[2], "--clipboard-disposable")) {
        std.debug.print("Usage: howl-qualify-win32 <howl-app.exe> --clipboard-disposable\nRequires the dedicated interactive desktop and permission to replace its clipboard.\n", .{});
        return error.QualificationArguments;
    }
    try qualify(init, args[1]);
}

fn qualify(init: std.process.Init, candidate: []const u8) !void {
    if (abi.GetForegroundWindow() == null) return error.InteractiveDesktopRequired;
    const previous_dpi = abi.SetThreadDpiAwarenessContext(abi.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) orelse return error.DpiAwareness;
    defer clipboard.require(abi.SetThreadDpiAwarenessContext(previous_dpi) != null);
    const allocator = init.arena.allocator();
    const io = init.io;
    const cwd = Io.Dir.cwd();
    const app = try cwd.realPathFileAlloc(io, candidate, allocator);
    const self = try std.process.executablePathAlloc(io, allocator);
    const candidate_hash = try evidence.digest(io, cwd, app);
    std.debug.print("Howl candidate sha256={s}\nQualification sha256={s}\n", .{ candidate_hash, try evidence.digest(io, cwd, self) });
    var random: [8]u8 = undefined;
    try io.randomSecure(&random);
    const scratch = try std.fmt.allocPrint(allocator, "howl-qualification-{x}", .{random});
    try cwd.createDir(io, scratch, .default_dir);
    defer cwd.deleteTree(io, scratch) catch |failure| {
        std.debug.panic("qualification directory retirement: {t}", .{failure});
    };
    const dir = try cwd.openDir(io, scratch, .{});
    defer dir.close(io);
    const config_path = try cwd.realPathFileAlloc(io, scratch, allocator);
    var environ = try std.process.Environ.createMap(init.minimal.environ, allocator);
    defer environ.deinit();
    try environ.put("XDG_CONFIG_HOME", config_path);

    const peer = abi.CreateWindowExW(0, std.unicode.utf8ToUtf16LeStringLiteral("STATIC"), std.unicode.utf8ToUtf16LeStringLiteral("Howl clipboard qualification"), 0, 100, 100, 300, 120, null, null, null, null) orelse return error.ClipboardWindow;
    defer clipboard.require(abi.DestroyWindow(peer) != 0);

    const job = abi.CreateJobObjectW(null, null) orelse return error.QualificationJob;
    defer clipboard.require(abi.CloseHandle(job) != 0);
    var limits: abi.JOBOBJECT_EXTENDED_LIMIT_INFORMATION = std.mem.zeroes(abi.JOBOBJECT_EXTENDED_LIMIT_INFORMATION);
    limits.BasicLimitInformation.LimitFlags = abi.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (abi.SetInformationJobObject(job, abi.JobObjectExtendedLimitInformation, &limits, @sizeOf(@TypeOf(limits))) == 0) return error.QualificationJob;
    var child = try std.process.spawn(io, .{
        .argv = &.{ app, "--hold", "--", self, "--witness" },
        .cwd = .{ .dir = dir },
        .environ_map = &environ,
        .stdin = .ignore,
        .create_no_window = true,
        .start_suspended = true,
    });
    defer child.kill(io);
    // zig-audit: acknowledge ptr_cast
    // reason: The standard library and translated SDK represent the same native process and thread handles.
    const process: abi.HANDLE = @ptrCast(child.id.?);
    if (abi.AssignProcessToJobObject(job, process) == 0) return error.QualificationJob;
    var app_window: abi.HWND = null;
    defer clipboard.clear(peer, app_window) catch |failure| {
        std.debug.panic("clipboard retirement: {t}", .{failure});
    };
    try clipboard.publish(peer, "protocol-sentinel");
    // zig-audit: acknowledge ptr_cast
    // reason: Exactly the initial suspended thread owned by std.process.Child is resumed.
    if (abi.ResumeThread(@ptrCast(child.thread_handle)) != 1) return error.QualificationResume;
    const pid = abi.GetProcessId(process);
    if (pid == 0) return error.QualificationProcess;
    const hwnd = try waitWindow(io, dir, process, pid);
    app_window = hwnd;
    try focus(io, hwnd);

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
        defer clipboard.require(abi.CloseClipboard() != 0);
        try refusePaste(io, dir, hwnd, &expected);
    }
    std.debug.print("PASS oversized, malformed, nontext and busy refusal\n", .{});

    try delayedPaste(io, dir, peer, hwnd, &expected);
    try qualifyField(io, dir, peer, hwnd, &expected);
    try clipboard.publish(peer, "terminal-copy-sentinel");
    try doubleClick(io, hwnd, 25, 59);
    try chord(hwnd, &.{ abi.VK_CONTROL, abi.VK_SHIFT, 'C' });
    try waitClipboardOwner(io, hwnd);
    try clipboard.expectText(peer, selection);
    try barrier(io, dir, hwnd, &expected);
    std.debug.print("PASS terminal selection copy\n", .{});

    try clipboard.clear(peer, hwnd);
    if (abi.PostMessageW(hwnd, abi.WM_CLOSE, 0, 0) == 0) return error.QualificationClose;
    if (abi.WaitForSingleObject(process, 5000) != abi.WAIT_OBJECT_0) return error.QualificationCloseDeadline;
    if (!(try child.wait(io)).success()) return error.QualificationExit;
    const actual = try dir.readFileAlloc(io, witness.wire_file, allocator, .limited(max_wire));
    if (!std.mem.eql(u8, std.mem.sliceAsBytes(expected.items), actual)) return error.WireMismatch;
    const final_candidate_hash = try evidence.digest(io, cwd, app);
    if (!std.mem.eql(u8, &candidate_hash, &final_candidate_hash)) return error.CandidateChanged;
    std.debug.print("PASS actual Howl clipboard: {d} exact UTF-16 wire bytes sha256={s}\n", .{ actual.len, evidence.hash(actual) });
}

fn pump() !void {
    var message: abi.MSG = undefined;
    for (0..256) |_| {
        if (abi.PeekMessageW(&message, null, 0, 0, abi.PM_REMOVE) == 0) return;
        if (message.message == abi.WM_QUIT) return error.QualificationQuit;
        // zig-audit: acknowledge discard
        // reason: Peer window procedures own their individual result; the finite pump services sent clipboard messages too.
        _ = abi.DispatchMessageW(&message);
    }
    return error.QualificationMessageBudget;
}

fn pause(io: Io, duration_ms: u32) !void {
    const until = abi.GetTickCount64() + duration_ms;
    while (abi.GetTickCount64() < until) {
        try pump();
        try Io.sleep(io, .fromMilliseconds(clipboard_poll_ms), .awake);
    }
    try pump();
}

fn waitWindow(io: Io, dir: Io.Dir, process: abi.HANDLE, pid: u32) !abi.HWND {
    const until = abi.GetTickCount64() + deadline_ms;
    const class = std.unicode.utf8ToUtf16LeStringLiteral("Wattle.Win32");
    while (abi.GetTickCount64() < until) {
        if (abi.WaitForSingleObject(process, 0) != abi.WAIT_TIMEOUT) return error.QualificationProcessExit;
        var previous: abi.HWND = null;
        for (0..256) |_| {
            const hwnd = abi.FindWindowExW(null, previous, class, null) orelse break;
            previous = hwnd;
            var owner: u32 = 0;
            if (abi.GetWindowThreadProcessId(hwnd, &owner) == 0 or owner != pid or abi.IsWindowVisible(hwnd) == 0) continue;
            if (dir.access(io, "ready", .{})) |_| return hwnd else |failure| switch (failure) {
                error.FileNotFound => break,
                else => return failure,
            }
        }
        try pause(io, clipboard_poll_ms);
    }
    return error.QualificationWindowDeadline;
}

fn focus(io: Io, hwnd: abi.HWND) !void {
    // zig-audit: acknowledge discard
    // reason: The exact global foreground observation below establishes admission.
    _ = abi.SetForegroundWindow(hwnd);
    const until = abi.GetTickCount64() + 1500;
    while (abi.GetTickCount64() < until) {
        if (abi.GetForegroundWindow() == hwnd) {
            try pause(io, 200);
            if (abi.GetForegroundWindow() == hwnd) return;
        }
        try pause(io, clipboard_poll_ms);
    }
    return error.QualificationFocus;
}

fn inject(hwnd: abi.HWND, events: []abi.INPUT) !void {
    if (abi.GetForegroundWindow() != hwnd) return error.QualificationFocus;
    if (abi.SendInput(@intCast(events.len), events.ptr, @sizeOf(abi.INPUT)) != events.len) return error.QualificationInput;
}

fn chord(hwnd: abi.HWND, keys: []const u16) !void {
    std.debug.assert(keys.len > 0 and keys.len <= 3);
    var events: [6]abi.INPUT = undefined;
    for (keys, 0..) |key, i| {
        events[i] = .{ .type = abi.INPUT_KEYBOARD, .unnamed_0 = .{ .ki = .{ .wVk = key } } };
        events[keys.len * 2 - 1 - i] = .{ .type = abi.INPUT_KEYBOARD, .unnamed_0 = .{ .ki = .{ .wVk = key, .dwFlags = abi.KEYEVENTF_KEYUP } } };
    }
    try inject(hwnd, events[0 .. keys.len * 2]);
}

fn doubleClick(io: Io, hwnd: abi.HWND, x: i32, y: i32) !void {
    const dpi = abi.GetDpiForWindow(hwnd);
    if (dpi < 96 or dpi > 384) return error.QualificationDpi;
    var point: abi.POINT = .{ .x = @divTrunc(x * @as(i32, @intCast(dpi)), 96), .y = @divTrunc(y * @as(i32, @intCast(dpi)), 96) };
    var previous: abi.POINT = undefined;
    if (abi.GetForegroundWindow() != hwnd or abi.GetCursorPos(&previous) == 0 or abi.ClientToScreen(hwnd, &point) == 0 or abi.SetCursorPos(point.x, point.y) == 0) return error.QualificationPointer;
    defer clipboard.require(abi.SetCursorPos(previous.x, previous.y) != 0);
    var events = [_]abi.INPUT{
        .{ .type = abi.INPUT_MOUSE, .unnamed_0 = .{ .mi = .{ .dwFlags = abi.MOUSEEVENTF_LEFTDOWN } } },
        .{ .type = abi.INPUT_MOUSE, .unnamed_0 = .{ .mi = .{ .dwFlags = abi.MOUSEEVENTF_LEFTUP } } },
    };
    try inject(hwnd, &events);
    try pause(io, 60);
    try inject(hwnd, &events);
    try pause(io, 250);
}

fn waitWire(io: Io, dir: Io.Dir, units: usize) !void {
    const until = abi.GetTickCount64() + deadline_ms;
    const expected = units * 2;
    while (abi.GetTickCount64() < until) {
        const stat = try dir.statFile(io, witness.wire_file, .{});
        if (stat.size > expected) {
            std.log.err("unexpected wire length: expected {d}, got {d}", .{ expected, stat.size });
            return error.WireLength;
        }
        if (stat.size == expected) return;
        try pause(io, clipboard_poll_ms);
    }
    return error.WireDeadline;
}

/// An independently committed Unicode marker follows each refused gesture in
/// the native input queue, proving forward progress and zero leaked bytes.
fn barrier(io: Io, dir: Io.Dir, hwnd: abi.HWND, expected: *std.ArrayList(u16)) !void {
    var events = [_]abi.INPUT{
        .{ .type = abi.INPUT_KEYBOARD, .unnamed_0 = .{ .ki = .{ .wScan = '~', .dwFlags = abi.KEYEVENTF_UNICODE } } },
        .{ .type = abi.INPUT_KEYBOARD, .unnamed_0 = .{ .ki = .{ .wScan = '~', .dwFlags = abi.KEYEVENTF_UNICODE | abi.KEYEVENTF_KEYUP } } },
    };
    try inject(hwnd, &events);
    expected.appendAssumeCapacity('~');
    try waitWire(io, dir, expected.items.len);
}

fn refusePaste(io: Io, dir: Io.Dir, hwnd: abi.HWND, expected: *std.ArrayList(u16)) !void {
    try chord(hwnd, &.{ abi.VK_CONTROL, abi.VK_SHIFT, 'V' });
    try barrier(io, dir, hwnd, expected);
}

fn waitClipboardOwner(io: Io, hwnd: abi.HWND) !void {
    const until = abi.GetTickCount64() + 2000;
    while (abi.GetTickCount64() < until) {
        if (abi.GetClipboardOwner() == hwnd and abi.GetOpenClipboardWindow() == null) return;
        try pause(io, clipboard_poll_ms);
    }
    return error.ClipboardOwnerDeadline;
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
    clipboard.require(abi.SetEvent(delayed.release) != 0);
    if (abi.WaitForSingleObject(delayed.rendered, 3000) != abi.WAIT_OBJECT_0) return error.DelayedClipboardRender;
    try pause(io, 350);
    if (abi.GetForegroundWindow() != peer) return error.QualificationFocus;
    try waitWire(io, dir, expected.items.len);
    try focus(io, hwnd);
    try barrier(io, dir, hwnd, expected);
    std.debug.print("PASS delayed clipboard refusal across actual foreground loss\n", .{});
}

fn qualifyField(io: Io, dir: Io.Dir, peer: abi.HWND, hwnd: abi.HWND, expected: *std.ArrayList(u16)) !void {
    try doubleClick(io, hwnd, 30, 19);
    try chord(hwnd, &.{ abi.VK_CONTROL, 'A' });
    try clipboard.publish(peer, witness.title);
    try chord(hwnd, &.{ abi.VK_CONTROL, 'V' });
    try chord(hwnd, &.{ abi.VK_CONTROL, 'A' });
    try chord(hwnd, &.{ abi.VK_CONTROL, 'C' });
    try waitClipboardOwner(io, hwnd);
    try clipboard.expectText(peer, title);

    try clipboard.publish(peer, "busy-cut");
    if (abi.OpenClipboard(peer) == 0) return error.ClipboardBusy;
    {
        defer clipboard.require(abi.CloseClipboard() != 0);
        try chord(hwnd, &.{ abi.VK_CONTROL, 'X' });
        try pause(io, 250);
    }
    try chord(hwnd, &.{ abi.VK_CONTROL, 'A' });
    try chord(hwnd, &.{ abi.VK_CONTROL, 'C' });
    try waitClipboardOwner(io, hwnd);
    try clipboard.expectText(peer, title);
    try clipboard.publish(peer, "cut-sentinel");
    try chord(hwnd, &.{ abi.VK_CONTROL, 'X' });
    try waitClipboardOwner(io, hwnd);
    try clipboard.expectText(peer, title);
    try clipboard.publish(peer, witness.title);
    try chord(hwnd, &.{ abi.VK_CONTROL, 'V' });
    try chord(hwnd, &.{ abi.VK_CONTROL, 'A' });
    try chord(hwnd, &.{ abi.VK_CONTROL, 'C' });
    try waitClipboardOwner(io, hwnd);
    try clipboard.expectText(peer, title);
    try chord(hwnd, &.{abi.VK_RETURN});
    try barrier(io, dir, hwnd, expected);
    std.debug.print("PASS field copy, paste, cut, busy cut and terminal isolation\n", .{});
}
