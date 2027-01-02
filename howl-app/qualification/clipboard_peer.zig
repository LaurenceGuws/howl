//! Independent Win32 clipboard observations and hostile provider for qualification.
const std = @import("std");
const abi = @import("win32-abi");
const platform = @import("wattle_platform");
const desktop = @import("desktop.zig");

const require = desktop.require;

/// Supply valid text through the real Wattle platform owner.
pub fn publish(hwnd: abi.HWND, value: []const u8) !void {
    // zig-audit: acknowledge ptr_cast
    // reason: The translated SDK and Wattle use the same non-null HWND.
    try platform.publish(@ptrCast(hwnd orelse return error.ClipboardOwner), value, 256 * 1024);
}

fn block(units: []const u16) !abi.HGLOBAL {
    if (units.len == 0 or units.len > 2048) return error.ClipboardSize;
    const memory = abi.GlobalAlloc(abi.GMEM_MOVEABLE, units.len * @sizeOf(u16)) orelse return error.ClipboardAllocate;
    errdefer require(abi.GlobalFree(memory) == null);
    const locked = abi.GlobalLock(memory) orelse return error.ClipboardLock;
    defer unlock(memory);
    // zig-audit: acknowledge ptr_cast
    // reason: GlobalAlloc provides exactly the requested writable bytes.
    const bytes: [*]u8 = @ptrCast(locked);
    @memcpy(bytes[0 .. units.len * @sizeOf(u16)], std.mem.sliceAsBytes(units));
    return memory;
}

fn unlock(memory: abi.HGLOBAL) void {
    abi.SetLastError(0);
    require(abi.GlobalUnlock(memory) != 0 or abi.GetLastError() == 0);
}

/// Deliberately bypass the text validator to witness malformed and nontext providers.
pub fn publishRaw(hwnd: abi.HWND, format: u32, units: []const u16) !void {
    const memory = try block(units);
    errdefer require(abi.GlobalFree(memory) == null);
    if (abi.OpenClipboard(hwnd) == 0) return error.ClipboardBusy;
    defer require(abi.CloseClipboard() != 0);
    if (abi.EmptyClipboard() == 0 or abi.SetClipboardData(format, memory) == null) return error.ClipboardPublish;
}

/// Compare the actual system-owned UTF-16 block independently of Wattle's decoder.
pub fn expectText(hwnd: abi.HWND, expected: []const u16) !void {
    if (abi.OpenClipboard(hwnd) == 0) return error.ClipboardBusy;
    defer require(abi.CloseClipboard() != 0);
    const memory = abi.GetClipboardData(abi.CF_UNICODETEXT) orelse return error.ClipboardRead;
    const size = abi.GlobalSize(memory);
    if (size < (expected.len + 1) * 2 or size > 4096 or size % 2 != 0) return error.ClipboardSize;
    const locked = abi.GlobalLock(memory) orelse return error.ClipboardLock;
    defer unlock(memory);
    // zig-audit: acknowledge ptr_cast
    // reason: GlobalSize bounds the borrowed clipboard storage.
    const bytes: [*]const u8 = @ptrCast(locked);
    const length = expected.len * 2;
    if (!std.mem.eql(u8, bytes[0..length], std.mem.sliceAsBytes(expected)) or bytes[length] != 0 or bytes[length + 1] != 0) return error.ClipboardMismatch;
}

/// Wait for actual publication by the exact HWND and clipboard close.
pub fn waitOwner(io: std.Io, hwnd: abi.HWND) !void {
    const deadline = abi.GetTickCount64() + 3000;
    while (abi.GetTickCount64() < deadline) {
        if (abi.GetClipboardOwner() == hwnd and abi.GetOpenClipboardWindow() == null) return;
        try desktop.pause(io, 20);
    }
    return error.ClipboardOwnerDeadline;
}

/// Clear only the clipboard occurrence belonging to the canary's own HWNDs.
pub fn clear(hwnd: abi.HWND, app: abi.HWND) !void {
    if (abi.OpenClipboard(hwnd) == 0) return error.ClipboardBusy;
    defer require(abi.CloseClipboard() != 0);
    const owner = abi.GetClipboardOwner();
    if (owner == hwnd or (app != null and owner == app)) {
        if (abi.EmptyClipboard() == 0) return error.ClipboardClear;
    }
}

const delayed_class = std.unicode.utf8ToUtf16LeStringLiteral("Howl.Qualification.Delayed");
threadlocal var rendering: ?*Delayed = null;

/// A clipboard provider with a finite gate on a native owner callback.
pub const Delay = enum { render, destroy };

/// Own the provider thread and all finite native readiness gates.
pub const Delayed = struct {
    mode: Delay,
    hwnd: abi.HWND = null,
    ready: abi.HANDLE,
    requested: abi.HANDLE,
    release: abi.HANDLE,
    completed: abi.HANDLE,
    thread: ?std.Thread = null,
    failed: std.atomic.Value(bool) = .init(false),
    abandoned: std.atomic.Value(bool) = .init(false),

    /// Allocate finite gates and start the provider's private message thread.
    pub fn start(self: *Delayed, mode: Delay) !void {
        const ready = try event();
        errdefer require(abi.CloseHandle(ready) != 0);
        const requested = try event();
        errdefer require(abi.CloseHandle(requested) != 0);
        const release = try event();
        errdefer require(abi.CloseHandle(release) != 0);
        const completed = try event();
        errdefer require(abi.CloseHandle(completed) != 0);
        self.* = .{ .mode = mode, .ready = ready, .requested = requested, .release = release, .completed = completed };
        self.thread = try std.Thread.spawn(.{}, threadMain, .{self});
    }

    /// The native ready event publishes the HWND before controller admission.
    pub fn admitted(self: *Delayed) bool {
        return abi.WaitForSingleObject(self.ready, 0) == abi.WAIT_OBJECT_0 and self.hwnd != null and !self.failed.load(.acquire);
    }

    /// Release a pending render, retire the thread and close every event.
    pub fn stop(self: *Delayed) !void {
        self.retireThread();
        for ([_]abi.HANDLE{ self.completed, self.release, self.requested, self.ready }) |handle| require(abi.CloseHandle(handle) != 0);
        if (self.failed.load(.acquire)) return error.DelayedClipboardFailure;
    }

    fn event() !abi.HANDLE {
        return abi.CreateEventW(null, 1, 0, null) orelse error.ClipboardEvent;
    }

    fn retireThread(self: *Delayed) void {
        require(abi.SetEvent(self.release) != 0);
        if (abi.WaitForSingleObject(self.ready, 0) == abi.WAIT_OBJECT_0 and self.hwnd != null) {
            require(abi.PostMessageW(self.hwnd, abi.WM_CLOSE, 0, 0) != 0);
        }
        // zig-audit: acknowledge ptr_cast
        // reason: This handle belongs to the same owned native thread and is borrowed until join.
        require(abi.WaitForSingleObject(@ptrCast(self.thread.?.getHandle()), 5000) == abi.WAIT_OBJECT_0);
        self.thread.?.join();
        self.thread = null;
    }

    fn threadMain(self: *Delayed) void {
        self.serve() catch |failure| {
            std.log.err("delayed clipboard provider: {t}", .{failure});
            self.failed.store(true, .release);
            require(abi.SetEvent(self.ready) != 0);
        };
    }

    fn serve(self: *Delayed) !void {
        std.debug.assert(rendering == null);
        rendering = self;
        defer rendering = null;
        const instance = abi.GetModuleHandleW(null) orelse return error.ClipboardModule;
        const class: abi.WNDCLASSW = .{ .lpfnWndProc = procedure, .hInstance = instance, .lpszClassName = delayed_class };
        if (abi.RegisterClassW(&class) == 0) return error.ClipboardClass;
        defer require(abi.UnregisterClassW(delayed_class, instance) != 0);
        const hwnd = abi.CreateWindowExW(0, delayed_class, delayed_class, 0, 0, 0, 0, 0, null, null, instance, null) orelse return error.ClipboardWindow;
        defer require(abi.DestroyWindow(hwnd) != 0);
        if (abi.OpenClipboard(hwnd) == 0) return error.ClipboardBusy;
        {
            defer require(abi.CloseClipboard() != 0);
            if (abi.EmptyClipboard() == 0) return error.ClipboardPublish;
            // Keep the synthetic delayed occurrence out of Windows clipboard
            // history and cloud monitoring before making the text available.
            const exclusion = abi.RegisterClipboardFormatW(std.unicode.utf8ToUtf16LeStringLiteral("ExcludeClipboardContentFromMonitorProcessing"));
            if (exclusion == 0) return error.ClipboardFormat;
            const excluded = try block(&.{0});
            if (abi.SetClipboardData(exclusion, excluded) == null) {
                require(abi.GlobalFree(excluded) == null);
                return error.ClipboardPublish;
            }
            if (self.mode == .render) {
                abi.SetLastError(0);
                // zig-audit: acknowledge discard
                // reason: A null handle declares delayed rendering; format inventory proves admission.
                _ = abi.SetClipboardData(abi.CF_UNICODETEXT, null);
                if (abi.GetLastError() != 0) return error.ClipboardPublish;
            } else {
                const value = std.unicode.utf8ToUtf16LeStringLiteral("publication-provider");
                const memory = try block(value[0 .. value.len + 1]);
                if (abi.SetClipboardData(abi.CF_UNICODETEXT, memory) == null) {
                    require(abi.GlobalFree(memory) == null);
                    return error.ClipboardPublish;
                }
            }
        }
        if (abi.IsClipboardFormatAvailable(abi.CF_UNICODETEXT) == 0) return error.ClipboardPublish;
        self.hwnd = hwnd;
        require(abi.SetEvent(self.ready) != 0);
        if (abi.WaitForSingleObject(self.release, 0) == abi.WAIT_OBJECT_0) return;
        var message: abi.MSG = undefined;
        for (0..4096) |_| {
            const result = abi.GetMessageW(&message, null, 0, 0);
            if (result == 0) return;
            if (result < 0) return error.ClipboardMessage;
            // zig-audit: acknowledge discard
            // reason: The dedicated clipboard procedure owns the messages; their individual result is immaterial to the pump.
            _ = abi.DispatchMessageW(&message);
        }
        return error.ClipboardMessageBudget;
    }

    fn procedure(hwnd: abi.HWND, message: u32, wp: abi.WPARAM, lp: abi.LPARAM) callconv(.winapi) abi.LRESULT {
        const self = rendering orelse return abi.DefWindowProcW(hwnd, message, wp, lp);
        switch (message) {
            abi.WM_RENDERFORMAT => {
                if (self.mode != .render or wp != abi.CF_UNICODETEXT) return 0;
                self.renderText() catch |failure| {
                    std.log.err("delayed render: {t}", .{failure});
                    self.failed.store(true, .release);
                };
                require(abi.SetEvent(self.completed) != 0);
                return 0;
            },
            abi.WM_DESTROYCLIPBOARD => {
                if (self.mode != .destroy) return 0;
                self.awaitRelease() catch {
                    self.failed.store(true, .release);
                };
                require(abi.SetEvent(self.completed) != 0);
                return 0;
            },
            abi.WM_CLOSE => {
                abi.PostQuitMessage(0);
                return 0;
            },
            else => return abi.DefWindowProcW(hwnd, message, wp, lp),
        }
    }

    fn awaitRelease(self: *Delayed) !void {
        require(abi.SetEvent(self.requested) != 0);
        if (abi.WaitForSingleObject(self.release, 6000) != abi.WAIT_OBJECT_0) return error.DelayedClipboardDeadline;
    }

    fn renderText(self: *Delayed) !void {
        try self.awaitRelease();
        const text = std.unicode.utf8ToUtf16LeStringLiteral("delayed-payload");
        const memory = try block(text[0 .. text.len + 1]);
        errdefer require(abi.GlobalFree(memory) == null);
        // WM_RENDERFORMAT is delivered while the requester holds OpenClipboard.
        if (abi.SetClipboardData(abi.CF_UNICODETEXT, memory) == null) {
            if (!self.abandoned.load(.acquire)) return error.ClipboardPublish;
            require(abi.GlobalFree(memory) == null);
        }
    }
};
