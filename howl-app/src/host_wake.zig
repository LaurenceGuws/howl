//! App-owned, nonblocking worker-to-host notification. No GUI object or
//! mutable terminal state crosses this boundary. A selected notification
//! target must outlive every worker that can signal it.
const std = @import("std");
const posix = std.posix;

/// Immutable caller-selected wake target. A false callback result records
/// a presentation notification failure, never a canonical service failure.
/// The callback must be thread-safe, nonblocking and not call into the worker.
pub const Notification = struct {
    cookie: u32,
    send: *const fn (u32) bool,

    /// Signal the selected host target.
    pub fn signal(self: Notification) bool {
        return self.send(self.cookie);
    }

    /// Borrow a caller-owned, live nonblocking eventfd.
    pub fn eventFd(fd: posix.fd_t) Notification {
        return .{ .cookie = @intCast(fd), .send = signalCookie };
    }
};

/// Open one caller-owned Linux event counter, close-on-exec and nonblocking.
pub fn open() error{WakeFailed}!posix.fd_t {
    const fd = std.c.eventfd(0, std.os.linux.EFD.CLOEXEC | std.os.linux.EFD.NONBLOCK);
    if (fd < 0) return error.WakeFailed;
    return fd;
}

/// Retire the owned descriptor after every signaling worker has joined.
pub fn close(fd: posix.fd_t) void {
    const status = posix.errno(posix.system.close(fd));
    // Linux consumes the descriptor even when close reports EINTR.
    std.debug.assert(status == .SUCCESS or status == .INTR);
}

/// Add one pending wake; saturation means a wake is already pending.
pub fn signal(fd: posix.fd_t) bool {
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

fn signalCookie(cookie: u32) bool {
    return signal(@intCast(cookie));
}

/// Drain one accumulated counter. A signal racing this read stays ready
/// for the next host turn. Zero means no pending wake.
pub fn drain(fd: posix.fd_t) error{WakeFailed}!u64 {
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

test "eventfd notification coalesces pending signals and reports actual readiness" {
    const fd = try open();
    defer close(fd);
    const wake = Notification.eventFd(fd);
    try std.testing.expectEqual(@as(u64, 0), try drain(fd));
    try std.testing.expect(wake.signal());
    try std.testing.expect(wake.signal());
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 1), try posix.poll(&fds, 0));
    try std.testing.expect(fds[0].revents & posix.POLL.IN != 0);
    try std.testing.expectEqual(@as(u64, 2), try drain(fd));
    try std.testing.expectEqual(@as(usize, 0), try posix.poll(&fds, 0));
    const maximum: u64 = std.math.maxInt(u64) - 1;
    try std.testing.expectEqual(@as(isize, 8), posix.system.write(fd, std.mem.asBytes(&maximum).ptr, 8));
    try std.testing.expect(wake.signal());
    try std.testing.expectEqual(maximum, try drain(fd));
    try std.testing.expect(!signal(-1));
    try std.testing.expectError(error.WakeFailed, drain(-1));
}
