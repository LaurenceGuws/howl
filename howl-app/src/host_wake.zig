//! App-owned, nonblocking worker-to-host notification. No GUI object or
//! mutable terminal state crosses this boundary. A selected notification
//! target must outlive every worker that can signal it.
const std = @import("std");
const windows = std.os.windows;
const posix = std.posix;
const win32 = @import("builtin").os.tag == .windows;

/// A native event counter or auto-reset event owned by the host.
pub const Descriptor = if (win32) windows.HANDLE else posix.fd_t;

extern "kernel32" fn CreateEventW(attributes: ?*windows.SECURITY_ATTRIBUTES, manual_reset: windows.BOOL, initial_state: windows.BOOL, name: ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn SetEvent(event: windows.HANDLE) callconv(.winapi) windows.BOOL;
extern "kernel32" fn WaitForMultipleObjects(count: u32, handles: [*]const windows.HANDLE, wait_all: windows.BOOL, milliseconds: u32) callconv(.winapi) u32;

/// Open one caller-owned nonblocking, noninherited notification target.
pub fn open() error{WakeFailed}!Descriptor {
    if (win32) return CreateEventW(null, .FALSE, .FALSE, null) orelse error.WakeFailed;
    const fd = std.c.eventfd(0, std.os.linux.EFD.CLOEXEC | std.os.linux.EFD.NONBLOCK);
    if (fd < 0) return error.WakeFailed;
    return fd;
}

/// Retire the owned descriptor after every signaling worker has joined.
pub fn close(fd: Descriptor) void {
    if (win32) return windows.CloseHandle(fd);
    const status = posix.errno(posix.system.close(fd));
    // Linux consumes the descriptor even when close reports EINTR.
    std.debug.assert(status == .SUCCESS or status == .INTR);
}

/// Add one pending wake; saturation means a wake is already pending.
pub fn signal(fd: Descriptor) bool {
    if (win32) return SetEvent(fd).toBool();
    const one: u64 = 1;
    while (true) {
        const result = posix.system.write(fd, std.mem.asBytes(&one).ptr, 8);
        switch (posix.errno(result)) {
            .INTR => continue,
            .AGAIN => return true,
            .SUCCESS => return result == 8,
            else => return false,
        }
    }
}

/// Consume a pending notification without waiting. Linux returns its counter;
/// Win32 returns one for a consumed auto-reset event. Zero means no pending wake.
pub fn drain(fd: Descriptor) error{WakeFailed}!u64 {
    if (win32) return if (waitWindows(&.{fd}, 0) catch return error.WakeFailed) |_| 1 else 0;
    var value: u64 = undefined;
    while (true) {
        const result = posix.system.read(fd, std.mem.asBytes(&value).ptr, 8);
        switch (posix.errno(result)) {
            .INTR => continue,
            .AGAIN => return 0,
            .SUCCESS => return if (result == 8) value else error.WakeFailed,
            else => return error.WakeFailed,
        }
    }
}

/// Wait for one native Win32 handle or the caller's timeout. A selected
/// auto-reset wake is already consumed; completion/process handles stay ready.
pub fn waitWindows(handles: []const windows.HANDLE, timeout_ms: i32) error{WaitFailed}!?usize {
    std.debug.assert(handles.len > 0 and handles.len <= 64);
    std.debug.assert(timeout_ms >= -1);
    const timeout: u32 = if (timeout_ms < 0) std.math.maxInt(u32) else @intCast(timeout_ms);
    const result = WaitForMultipleObjects(@intCast(handles.len), handles.ptr, .FALSE, timeout);
    if (result == 258) return null;
    if (result >= handles.len) return error.WaitFailed;
    return result;
}

test "eventfd notification coalesces pending signals and reports actual readiness" {
    if (win32) return error.SkipZigTest;
    const fd = try open();
    defer close(fd);
    try std.testing.expectEqual(@as(u64, 0), try drain(fd));
    try std.testing.expect(signal(fd));
    try std.testing.expect(signal(fd));
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 1), try posix.poll(&fds, 0));
    try std.testing.expect(fds[0].revents & posix.POLL.IN != 0);
    try std.testing.expectEqual(@as(u64, 2), try drain(fd));
    try std.testing.expectEqual(@as(usize, 0), try posix.poll(&fds, 0));
    const maximum: u64 = std.math.maxInt(u64) - 1;
    try std.testing.expectEqual(@as(isize, 8), posix.system.write(fd, std.mem.asBytes(&maximum).ptr, 8));
    try std.testing.expect(signal(fd));
    try std.testing.expectEqual(maximum, try drain(fd));
    try std.testing.expect(!signal(-1));
    try std.testing.expectError(error.WakeFailed, drain(-1));
}

test "Win32 terminal worker wake consumes exactly one coalesced notification" {
    if (!win32) return error.SkipZigTest;
    const event = try open();
    defer close(event);
    try std.testing.expectEqual(@as(u64, 0), try drain(event));
    try std.testing.expect(signal(event));
    try std.testing.expect(signal(event));
    try std.testing.expectEqual(@as(?usize, 0), try waitWindows(&.{event}, 0));
    try std.testing.expectEqual(@as(?usize, null), try waitWindows(&.{event}, 0));
    try std.testing.expect(signal(event));
    try std.testing.expectEqual(@as(u64, 1), try drain(event));
    try std.testing.expectEqual(@as(u64, 0), try drain(event));
}
