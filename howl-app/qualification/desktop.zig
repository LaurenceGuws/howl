//! Owns the opt-in foreground candidate, finite message turns and native input.
const std = @import("std");
const abi = @import("win32-abi");
const witness = @import("witness.zig");
const evidence = @import("debug").evidence;
const Io = std.Io;
const deadline_ms = 12_000;
const message_poll_ms = 20;
const max_wire = 160 * 1024;

/// Failed retirement invalidates a uniquely owned qualification resource.
pub fn require(ok: bool) void {
    // zig-audit: acknowledge panic
    // reason: A failed native retirement invalidates qualification ownership.
    if (!ok) @panic("Win32 qualification resource retirement failed");
}

/// The exact executable identities shared by every scenario in one invocation.
pub const Session = struct {
    init: std.process.Init,
    app: []const u8,
    executable: []const u8,
    candidate_hash: evidence.Hash,

    /// Resolve and hash the two actual binaries before starting any scenario.
    pub fn open(init: std.process.Init, app_path: []const u8) !Session {
        const allocator = init.arena.allocator();
        const cwd = Io.Dir.cwd();
        const app = try cwd.realPathFileAlloc(init.io, app_path, allocator);
        const executable = try std.process.executablePathAlloc(init.io, allocator);
        const hash = try evidence.digest(init.io, cwd, app);
        std.debug.print("Howl candidate sha256={s}\nQualification sha256={s}\n", .{ hash, try evidence.digest(init.io, cwd, executable) });
        return .{ .init = init, .app = app, .executable = executable, .candidate_hash = hash };
    }
};

/// One owned candidate and its exclusive configuration/console evidence directory.
pub const Candidate = struct {
    session: Session,
    scratch: []const u8,
    dir: Io.Dir,
    job: abi.HANDLE,
    child: std.process.Child,
    process: abi.HANDLE,
    hwnd: abi.HWND,

    /// Start suspended, assign the complete candidate to a kill-on-close job,
    /// then admit its actual visible HWND and independent console child.
    pub fn create(session: Session, mode: witness.Mode) !Candidate {
        const allocator = session.init.arena.allocator();
        const io = session.init.io;
        const cwd = Io.Dir.cwd();
        var random: [8]u8 = undefined;
        try io.randomSecure(&random);
        const scratch = try std.fmt.allocPrint(allocator, "howl-qualification-{x}", .{random});
        try cwd.createDir(io, scratch, .default_dir);
        errdefer removeScratch(io, scratch);
        const dir = try cwd.openDir(io, scratch, .{});
        errdefer dir.close(io);
        const config_path = try cwd.realPathFileAlloc(io, scratch, allocator);
        if (mode == .windows) try prepareWindowProfile(session, dir, config_path);
        var environ = try std.process.Environ.createMap(session.init.minimal.environ, allocator);
        defer environ.deinit();
        try environ.put("XDG_CONFIG_HOME", config_path);
        const job = abi.CreateJobObjectW(null, null) orelse return error.QualificationJob;
        errdefer require(abi.CloseHandle(job) != 0);
        var limits: abi.JOBOBJECT_EXTENDED_LIMIT_INFORMATION = std.mem.zeroes(abi.JOBOBJECT_EXTENDED_LIMIT_INFORMATION);
        limits.BasicLimitInformation.LimitFlags = abi.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (abi.SetInformationJobObject(job, abi.JobObjectExtendedLimitInformation, &limits, @sizeOf(@TypeOf(limits))) == 0) return error.QualificationJob;
        var child = try std.process.spawn(io, .{
            .argv = if (mode == .windows) &.{ session.app, "--hold", "--cwd", config_path, "--", session.executable, "--witness", @tagName(mode) } else &.{ session.app, "--hold", "--", session.executable, "--witness", @tagName(mode) },
            .cwd = .{ .dir = dir },
            .environ_map = &environ,
            .stdin = .ignore,
            .create_no_window = true,
            .start_suspended = true,
        });
        errdefer child.kill(io);
        // zig-audit: acknowledge ptr_cast
        // reason: The standard library and SDK identify the same owned native process handle.
        const process: abi.HANDLE = @ptrCast(child.id.?);
        if (abi.AssignProcessToJobObject(job, process) == 0) return error.QualificationJob;
        // zig-audit: acknowledge ptr_cast
        // reason: Resume exactly the initial suspended thread owned by the child.
        if (abi.ResumeThread(@ptrCast(child.thread_handle)) != 1) return error.QualificationResume;
        const pid = abi.GetProcessId(process);
        if (pid == 0) return error.QualificationProcess;
        const hwnd = try waitWindow(io, dir, process, pid);
        try focus(io, hwnd);
        return .{ .session = session, .scratch = scratch, .dir = dir, .job = job, .child = child, .process = process, .hwnd = hwnd };
    }

    /// Retire the process tree and remove the exclusively owned scratch directory.
    pub fn destroy(self: *Candidate) void {
        const io = self.session.init.io;
        self.child.kill(io);
        // Job termination requests are asynchronous for descendants. Wait on
        // the owned job's accounting before deleting their working directory.
        if ((self.activeProcesses() catch |failure| std.debug.panic("qualification job retirement: {t}", .{failure})) != 0) require(abi.TerminateJobObject(self.job, 1) != 0);
        const until = abi.GetTickCount64() + 5000;
        while ((self.activeProcesses() catch |failure| std.debug.panic("qualification job retirement: {t}", .{failure})) != 0) {
            require(abi.GetTickCount64() < until);
            pause(io, message_poll_ms) catch |failure| std.debug.panic("qualification job wait: {t}", .{failure});
        }
        require(abi.CloseHandle(self.job) != 0);
        self.dir.close(io);
        removeScratch(io, self.scratch);
    }

    /// Observe live processes in the candidate's exact containment job.
    pub fn activeProcesses(self: *const Candidate) !u32 {
        var accounting: abi.JOBOBJECT_BASIC_ACCOUNTING_INFORMATION = undefined;
        if (abi.QueryInformationJobObject(self.job, abi.JobObjectBasicAccountingInformation, &accounting, @sizeOf(@TypeOf(accounting)), null) == 0) return error.QualificationJob;
        return accounting.ActiveProcesses;
    }

    /// Request ordinary closure of this exact native window.
    pub fn requestClose(self: *const Candidate) !void {
        if (abi.PostMessageW(self.hwnd, abi.WM_CLOSE, 0, 0) == 0) return error.QualificationClose;
    }

    /// Verify complete child-observed bytes after clean candidate retirement.
    pub fn finish(self: *Candidate, expected: []const u8, label: []const u8) !void {
        const io = self.session.init.io;
        if (abi.WaitForSingleObject(self.process, 5000) != abi.WAIT_OBJECT_0) return error.QualificationCloseDeadline;
        if (!(try self.child.wait(io)).success()) return error.QualificationExit;
        const actual = try self.dir.readFileAlloc(io, witness.wire_file, self.session.init.arena.allocator(), .limited(max_wire));
        if (!std.mem.eql(u8, expected, actual)) {
            std.log.err("{s} wire mismatch: expected {d}, actual {d}; observed {x}", .{ label, expected.len, actual.len, actual[0..@min(actual.len, 1024)] });
            return error.WireMismatch;
        }
        const hash = try evidence.digest(io, Io.Dir.cwd(), self.session.app);
        if (!std.mem.eql(u8, &hash, &self.session.candidate_hash)) return error.CandidateChanged;
        std.debug.print("PASS actual Howl {s}: {d} exact wire bytes sha256={s}\n", .{ label, actual.len, evidence.hash(actual) });
    }
};

fn prepareWindowProfile(session: Session, dir: Io.Dir, path: []const u8) !void {
    const io = session.init.io;
    const allocator = session.init.arena.allocator();
    try dir.createDir(io, "sibling", .default_dir);
    try dir.createDir(io, "howl", .default_dir);
    const sibling = try std.fs.path.join(allocator, &.{ path, "sibling" });
    const bytes = try std.json.Stringify.valueAlloc(allocator, .{
        .schema = 1,
        .terminal_font_pixels = 15,
        .default_profile = "sibling",
        .profiles = .{.{ .id = "sibling", .name = "Sibling witness", .shell = session.executable, .arguments = .{ "--witness", "files" }, .cwd = sibling }},
    }, .{});
    const file = try dir.createFile(io, "howl/app.json", .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

fn removeScratch(io: Io, scratch: []const u8) void {
    const cwd = Io.Dir.cwd();
    for (0..100) |_| {
        cwd.deleteTree(io, scratch) catch |failure| switch (failure) {
            error.FileBusy => {
                pause(io, 50) catch |wait_failure| std.debug.panic("qualification directory wait: {t}", .{wait_failure});
                continue;
            },
            else => std.debug.panic("qualification directory retirement: {t}", .{failure}),
        };
        return;
    }
    // zig-audit: acknowledge panic
    // reason: A leaked directory after the finite owned-job retirement invalidates the proof.
    @panic("qualification directory retirement deadline");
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

/// Pump the controller message queue until the fixed pause elapses.
pub fn pause(io: Io, duration_ms: u32) !void {
    const until = abi.GetTickCount64() + duration_ms;
    while (abi.GetTickCount64() < until) {
        try pump();
        try Io.sleep(io, .fromMilliseconds(message_poll_ms), .awake);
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
        try pause(io, message_poll_ms);
    }
    return error.QualificationWindowDeadline;
}

/// Establish the exact foreground HWND before injection.
pub fn focus(io: Io, hwnd: abi.HWND) !void {
    // zig-audit: acknowledge discard
    // reason: The exact global foreground observation below establishes admission.
    _ = abi.SetForegroundWindow(hwnd);
    const until = abi.GetTickCount64() + 1500;
    while (abi.GetTickCount64() < until) {
        if (abi.GetForegroundWindow() == hwnd) {
            try pause(io, 200);
            if (abi.GetForegroundWindow() == hwnd) return;
        }
        try pause(io, message_poll_ms);
    }
    return error.QualificationFocus;
}

/// Inject only into the currently admitted foreground HWND.
pub fn inject(hwnd: abi.HWND, events: []abi.INPUT) !void {
    if (abi.GetForegroundWindow() != hwnd) return error.QualificationFocus;
    if (abi.SendInput(@intCast(events.len), events.ptr, @sizeOf(abi.INPUT)) != events.len) return error.QualificationInput;
}

/// Press and release a bounded virtual-key chord.
pub fn chord(hwnd: abi.HWND, keys: []const u16) !void {
    std.debug.assert(keys.len > 0 and keys.len <= 3);
    var events: [6]abi.INPUT = undefined;
    for (keys, 0..) |key, i| {
        events[i] = .{ .type = abi.INPUT_KEYBOARD, .unnamed_0 = .{ .ki = .{ .wVk = key } } };
        events[keys.len * 2 - 1 - i] = .{ .type = abi.INPUT_KEYBOARD, .unnamed_0 = .{ .ki = .{ .wVk = key, .dwFlags = abi.KEYEVENTF_KEYUP } } };
    }
    try inject(hwnd, events[0 .. keys.len * 2]);
}

/// PC-101 scan identities, including the E0 prefix for extended keys.
pub const ScanKey = enum(u16) {
    escape = 0x01,
    e = 0x12,
    left_control = 0x1d,
    a = 0x1e,
    apostrophe = 0x28,
    left_shift = 0x2a,
    b = 0x30,
    right_shift = 0x36,
    keypad_multiply = 0x37,
    left_alt = 0x38,
    space = 0x39,
    f4 = 0x3e,
    f5 = 0x3f,
    keypad_7 = 0x47,
    keypad_8 = 0x48,
    keypad_9 = 0x49,
    keypad_subtract = 0x4a,
    keypad_4 = 0x4b,
    keypad_5 = 0x4c,
    keypad_6 = 0x4d,
    keypad_add = 0x4e,
    keypad_1 = 0x4f,
    keypad_2 = 0x50,
    keypad_3 = 0x51,
    keypad_0 = 0x52,
    keypad_decimal = 0x53,
    keypad_enter = 0x11c,
    right_control = 0x11d,
    keypad_divide = 0x135,
    right_alt = 0x138,
    up = 0x148,
};

/// One physical key edge. A second press without release witnesses repeat.
pub const Scan = struct {
    key: ScanKey,
    released: bool,

    /// Physical key press.
    pub fn down(key: ScanKey) Scan {
        return .{ .key = key, .released = false };
    }
    /// Physical key release.
    pub fn up(key: ScanKey) Scan {
        return .{ .key = key, .released = true };
    }
};

/// Submit a finite ordered physical scan sequence to the admitted window.
pub fn scan(io: Io, hwnd: abi.HWND, keys: []const Scan) !void {
    var events: [64]abi.INPUT = undefined;
    if (keys.len == 0 or keys.len > events.len) return error.QualificationInput;
    for (keys, 0..) |key, i| {
        const identity = @backingInt(key.key);
        var flags: u32 = abi.KEYEVENTF_SCANCODE;
        if (identity & 0x100 != 0) flags |= abi.KEYEVENTF_EXTENDEDKEY;
        if (key.released) flags |= abi.KEYEVENTF_KEYUP;
        events[i] = .{ .type = abi.INPUT_KEYBOARD, .unnamed_0 = .{ .ki = .{ .wScan = identity & 0xff, .dwFlags = flags } } };
    }
    try inject(hwnd, events[0..keys.len]);
    try pause(io, 250);
}

/// Independent Unicode packet delivery, including a complete surrogate pair.
pub fn unicode(hwnd: abi.HWND, units: []const u16) !void {
    var events: [32]abi.INPUT = undefined;
    if (units.len == 0 or units.len > events.len / 2) return error.QualificationInput;
    for (units, 0..) |unit, i| {
        events[i * 2] = .{ .type = abi.INPUT_KEYBOARD, .unnamed_0 = .{ .ki = .{ .wScan = unit, .dwFlags = abi.KEYEVENTF_UNICODE } } };
        events[i * 2 + 1] = .{ .type = abi.INPUT_KEYBOARD, .unnamed_0 = .{ .ki = .{ .wScan = unit, .dwFlags = abi.KEYEVENTF_UNICODE | abi.KEYEVENTF_KEYUP } } };
    }
    try inject(hwnd, events[0 .. units.len * 2]);
}

/// Click exact logical client coordinates, restoring the previous pointer position.
pub fn click(io: Io, hwnd: abi.HWND, x: i32, y: i32, count: u8) !void {
    std.debug.assert(count == 1 or count == 2);
    const dpi = abi.GetDpiForWindow(hwnd);
    if (dpi < 96 or dpi > 384) return error.QualificationDpi;
    var point: abi.POINT = .{ .x = @divTrunc(x * @as(i32, @intCast(dpi)), 96), .y = @divTrunc(y * @as(i32, @intCast(dpi)), 96) };
    var previous: abi.POINT = undefined;
    if (abi.GetForegroundWindow() != hwnd or abi.GetCursorPos(&previous) == 0 or abi.ClientToScreen(hwnd, &point) == 0 or abi.SetCursorPos(point.x, point.y) == 0) return error.QualificationPointer;
    defer require(abi.SetCursorPos(previous.x, previous.y) != 0);
    var events = [_]abi.INPUT{
        .{ .type = abi.INPUT_MOUSE, .unnamed_0 = .{ .mi = .{ .dwFlags = abi.MOUSEEVENTF_LEFTDOWN } } },
        .{ .type = abi.INPUT_MOUSE, .unnamed_0 = .{ .mi = .{ .dwFlags = abi.MOUSEEVENTF_LEFTUP } } },
    };
    try inject(hwnd, &events);
    if (count == 2) {
        try pause(io, 60);
        try inject(hwnd, &events);
    }
    try pause(io, 250);
}

/// Place the admitted candidate inside its current monitor's work area.
pub fn placeForCapture(hwnd: abi.HWND) !void {
    const monitor = abi.MonitorFromWindow(hwnd, abi.MONITOR_DEFAULTTONEAREST) orelse return error.CaptureExtent;
    var info: abi.MONITORINFO = .{ .cbSize = @sizeOf(abi.MONITORINFO) };
    if (abi.GetMonitorInfoW(monitor, &info) == 0 or abi.SetWindowPos(hwnd, null, info.rcWork.left + 40, info.rcWork.top + 40, 0, 0, abi.SWP_NOSIZE | abi.SWP_NOZORDER | abi.SWP_NOACTIVATE) == 0) return error.CaptureExtent;
}

/// Select the actual desktop crop or the compositor's isolated HWND image.
pub const CaptureSource = enum { displayed, window };

/// Copy one bounded native client crop. Isolated capture excludes native IME popup windows.
pub fn captureClient(allocator: std.mem.Allocator, hwnd: abi.HWND, crop: abi.RECT, capture: CaptureSource) ![]u8 {
    var client: abi.RECT = undefined;
    if (abi.GetForegroundWindow() != hwnd or abi.GetClientRect(hwnd, &client) == 0 or crop.left < 0 or crop.top < 0 or crop.right > client.right or crop.bottom > client.bottom or crop.right <= crop.left or crop.bottom <= crop.top) return error.CaptureExtent;
    const width = crop.right - crop.left;
    const height = crop.bottom - crop.top;
    const bitmap_width = if (capture == .window) client.right else width;
    const bitmap_height = if (capture == .window) client.bottom else height;
    if (bitmap_width > 2048 or bitmap_height > 2048) return error.CaptureExtent;
    var origin: abi.POINT = .{ .x = crop.left, .y = crop.top };
    if (capture == .displayed) {
        if (abi.ClientToScreen(hwnd, &origin) == 0) return error.CaptureExtent;
        for ([_]abi.POINT{
            origin,
            .{ .x = origin.x + width - 1, .y = origin.y },
            .{ .x = origin.x, .y = origin.y + height - 1 },
            .{ .x = origin.x + width - 1, .y = origin.y + height - 1 },
            .{ .x = origin.x + @divTrunc(width, 2), .y = origin.y + @divTrunc(height, 2) },
        }) |point| if (abi.WindowFromPoint(point) != hwnd) return error.CaptureObscured;
    }
    const source = abi.GetDC(null) orelse return error.CaptureDC;
    defer require(abi.ReleaseDC(null, source) != 0);
    const dc = abi.CreateCompatibleDC(source) orelse return error.CaptureDC;
    defer require(abi.DeleteDC(dc) != 0);
    var info: abi.BITMAPINFO = std.mem.zeroes(abi.BITMAPINFO);
    info.bmiHeader.biSize = @sizeOf(abi.BITMAPINFOHEADER);
    info.bmiHeader.biWidth = bitmap_width;
    info.bmiHeader.biHeight = -bitmap_height;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = abi.BI_RGB;
    var bits: abi.LPVOID = null;
    const bitmap = abi.CreateDIBSection(dc, &info, abi.DIB_RGB_COLORS, &bits, null, 0) orelse return error.CaptureBitmap;
    defer require(abi.DeleteObject(bitmap) != 0);
    const previous = abi.SelectObject(dc, bitmap) orelse return error.CaptureBitmap;
    if (@intFromPtr(previous) == std.math.maxInt(usize)) return error.CaptureBitmap;
    defer require(abi.SelectObject(dc, previous) != null);
    const copied = if (capture == .window)
        abi.PrintWindow(hwnd, dc, abi.PW_CLIENTONLY | abi.PW_RENDERFULLCONTENT)
    else
        abi.BitBlt(dc, 0, 0, width, height, source, origin.x, origin.y, abi.SRCCOPY);
    if (copied == 0 or abi.GdiFlush() == 0) return error.CaptureBitmap;
    // zig-audit: acknowledge ptr_cast
    // reason: The bounded 32-bit DIB owns exactly bitmap_width*bitmap_height pixels.
    const pixels: [*]const u8 = @ptrCast(bits orelse return error.CaptureBitmap);
    if (capture == .displayed) return allocator.dupe(u8, pixels[0 .. @as(usize, @intCast(width * height)) * 4]);
    const result = try allocator.alloc(u8, @as(usize, @intCast(width * height)) * 4);
    const row_bytes: usize = @as(usize, @intCast(width)) * 4;
    const stride: usize = @as(usize, @intCast(bitmap_width)) * 4;
    for (0..@as(usize, @intCast(height))) |row| {
        const offset = (@as(usize, @intCast(crop.top)) + row) * stride + @as(usize, @intCast(crop.left)) * 4;
        @memcpy(result[row * row_bytes ..][0..row_bytes], pixels[offset..][0..row_bytes]);
    }
    return result;
}

/// Observe one actual displayed client pixel, including an external flip chain.
pub fn clientPixel(hwnd: abi.HWND, x: i32, y: i32) !u32 {
    var rect: abi.RECT = undefined;
    if (abi.GetClientRect(hwnd, &rect) == 0 or x < 0 or y < 0 or x >= rect.right or y >= rect.bottom) return error.WindowPixel;
    var point: abi.POINT = .{ .x = x, .y = y };
    if (abi.ClientToScreen(hwnd, &point) == 0 or abi.GetForegroundWindow() != hwnd or abi.WindowFromPoint(point) != hwnd) return error.WindowPixel;
    const dc = abi.GetDC(null) orelse return error.WindowPixel;
    defer require(abi.ReleaseDC(null, dc) != 0);
    const value = abi.GetPixel(dc, point.x, point.y);
    if (value == abi.CLR_INVALID) return error.WindowPixel;
    return value;
}

/// Wait for the foreground candidate's first nonblack interior pixel.
pub fn waitPaintedPixel(io: Io, hwnd: abi.HWND, x: i32, y: i32) !u32 {
    const until = abi.GetTickCount64() + 5000;
    while (abi.GetTickCount64() < until) {
        const value = try clientPixel(hwnd, x, y);
        if (value != 0) return value;
        try pause(io, message_poll_ms);
    }
    return error.WindowPixelDeadline;
}

/// Wait for the exact byte length of the independently observed console stream.
pub fn waitWire(io: Io, dir: Io.Dir, expected: usize) !void {
    const until = abi.GetTickCount64() + deadline_ms;
    while (abi.GetTickCount64() < until) {
        const stat = try dir.statFile(io, witness.wire_file, .{});
        if (stat.size > expected) {
            std.log.err("unexpected wire length: expected {d}, got {d}", .{ expected, stat.size });
            return error.WireLength;
        }
        if (stat.size == expected) return;
        try pause(io, message_poll_ms);
    }
    return error.WireDeadline;
}
