//! Exact clipboard protocol admission at the native ConPTY pipe boundary.
const std = @import("std");
const abi = @import("win32-abi");
const pty = @import("howl_pty");
const desktop = @import("desktop.zig");

const end = "HOWL_PROTOCOL_END";
const returned = "HOWL_PROTOCOL_REPLY_END";
const mode_reply = std.unicode.utf8ToUtf16LeStringLiteral("\x1b[?5522;0$y");
const replies = "\x1b]5522;type=read:status=EPERM:id=win\x1b\\" ++
    "\x1b]5522;type=read:status=OK:id=win\x1b\\" ++
    "\x1b]5522;type=read:status=DATA:id=win:mime=dGV4dC9wbGFpbg==;QQ==\x1b\\" ++
    "\x1b]5522;type=read:status=DONE:id=win\x1b\\" ++
    "\x1b]5522;type=write:status=DONE:id=win\x1b\\";

const requests = [_]struct { bytes: []const u8, forwarded: bool }{
    .{ .bytes = "\x1b]52;c;RXZpbA==\x07", .forwarded = true },
    .{ .bytes = "\x1b]52;c;?\x1b\\", .forwarded = false },
    .{ .bytes = "\x1b]5522;type=read:id=win;dGV4dC9wbGFpbg==\x07", .forwarded = true },
    .{ .bytes = "\x1b]5522;type=write:id=win:pw=QQ==:name=QQ==\x07", .forwarded = true },
    .{ .bytes = "\x1b]5522;type=wdata:mime=dGV4dC9wbGFpbg==;QQ==\x07", .forwarded = true },
    .{ .bytes = "\x1b]5522;type=wdata\x1b\\", .forwarded = true },
    .{ .bytes = "\x1b[?5522h", .forwarded = true },
    .{ .bytes = "\x1b[?5522$p", .forwarded = false },
};

/// Emit exact synthetic requests and independently verify the console response.
/// A separate ordinary input marker witnesses the end of the attempted replies.
pub fn child(init: std.process.Init) !void {
    const input = abi.GetStdHandle(abi.STD_INPUT_HANDLE) orelse return error.ConsoleInput;
    const output = abi.GetStdHandle(abi.STD_OUTPUT_HANDLE) orelse return error.ConsoleOutput;
    var mode: u32 = 0;
    if (abi.GetConsoleMode(output, &mode) == 0 or abi.SetConsoleMode(output, mode | 5) == 0 or
        abi.SetConsoleMode(input, abi.ENABLE_VIRTUAL_TERMINAL_INPUT) == 0) return error.ConsoleMode;
    const stdout = std.Io.File.stdout();
    for (requests) |request| try stdout.writeStreamingAll(init.io, request.bytes);
    try stdout.writeStreamingAll(init.io, end ++ "\r\n");
    var units: [replies.len + mode_reply.len + 1]u16 = undefined;
    for (0..units.len) |index| {
        var count: u32 = 0;
        if (abi.ReadConsoleW(input, &units[index], 1, &count, null) == 0 or count != 1) return error.ConsoleRead;
        if (units[index] != '~') continue;
        if (!std.mem.eql(u16, units[0..index], mode_reply)) {
            std.log.err("ConPTY clipboard reply contract changed; console UTF-16: {x}", .{std.mem.sliceAsBytes(units[0..index])});
            return error.ClipboardTransportChanged;
        }
        try stdout.writeStreamingAll(init.io, returned ++ "\r\n");
        return;
    }
    return error.ConsoleReadBudget;
}

/// Establish both directions independently of Howl's VT and host effects.
/// A changed inbox ConPTY contract requires renewed capability qualification.
pub fn run(session: desktop.Session) !void {
    const init = session.init;
    var owner = try pty.Owned.initProgram(init.gpa, init.minimal.environ, session.executable, &.{"--clipboard-transport-child"}, null, .{ .term = "xterm-256color", .colorterm = "truecolor" });
    defer owner.deinit();
    try owner.start(80, 24);
    var bytes: [8192]u8 = undefined;
    const used = try capture(&owner, init.io, &bytes, end);
    var offset: usize = 0;
    for (requests) |request| {
        if (request.forwarded) {
            const start = std.mem.indexOfPos(u8, bytes[0..used], offset, request.bytes) orelse return error.ClipboardTransportChanged;
            offset = start + request.bytes.len;
        } else if (std.mem.indexOf(u8, bytes[0..used], request.bytes) != null) return error.ClipboardTransportChanged;
    }
    std.debug.print("PASS ConPTY forwards OSC 52 writes and OSC 5522 requests in order; consumes queries\n", .{});
    if (try owner.write(replies ++ "~") != replies.len + 1) return error.ClipboardTransportWrite;
    // zig-audit: acknowledge discard
    // reason: The exact child success marker proves the console received only its mode reply and the ordinary input barrier.
    _ = try capture(&owner, init.io, &bytes, returned);
    // zig-audit: acknowledge ptr_cast
    // reason: The SDK and native PTY owner borrow the same live process handle.
    if (abi.WaitForSingleObject(@ptrCast(try owner.childDescriptor()), 2000) != abi.WAIT_OBJECT_0) return error.ClipboardTransportDeadline;
    const status = try owner.observeChild();
    if (status != .exited or status.exited != .code or status.exited.code != 0) return error.ClipboardTransportChanged;
    std.debug.print("PASS ConPTY filters OSC 5522 refusals, data and completion replies; returns its own unsupported mode status and ordinary input\n", .{});
}

fn capture(owner: *pty.Owned, io: std.Io, bytes: []u8, marker: []const u8) !usize {
    var used: usize = 0;
    const deadline = abi.GetTickCount64() + 5000;
    while (used < bytes.len and abi.GetTickCount64() < deadline) {
        const count = owner.read(bytes[used..]) catch |failure| switch (failure) {
            error.WouldBlock, error.Interrupted => {
                try desktop.pause(io, 20);
                continue;
            },
            else => {
                std.log.err("ConPTY transport before {s}: {x}", .{ marker, bytes[0..used] });
                return failure;
            },
        };
        used += count;
        if (std.mem.indexOf(u8, bytes[0..used], marker) != null) return used;
    }
    std.log.err("ConPTY transport before {s}: {x}", .{ marker, bytes[0..used] });
    return error.ClipboardTransportDeadline;
}
