//! Real ConPTY launch, geometry, literal argument and restart proof.
//! The same executable acts as the hosted console child.
const std = @import("std");
const pty = @import("howl_pty");
const windows = std.os.windows;

const Rect = extern struct { left: i16, top: i16, right: i16, bottom: i16 };
const ConsoleInfo = extern struct {
    size: windows.COORD,
    cursor: windows.COORD,
    attributes: u16,
    window: Rect,
    maximum_window_size: windows.COORD,
};
comptime {
    std.debug.assert(@sizeOf(ConsoleInfo) == 22);
    std.debug.assert(@alignOf(ConsoleInfo) == 2);
}

extern "kernel32" fn GetStdHandle(kind: u32) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn GetConsoleScreenBufferInfo(handle: windows.HANDLE, info: *ConsoleInfo) callconv(.winapi) windows.BOOL;
extern "kernel32" fn GetConsoleMode(handle: windows.HANDLE, mode: *u32) callconv(.winapi) windows.BOOL;
extern "kernel32" fn SetConsoleMode(handle: windows.HANDLE, mode: u32) callconv(.winapi) windows.BOOL;
extern "kernel32" fn ReadFile(handle: windows.HANDLE, buffer: *u8, count: u32, read: *u32, overlapped: ?windows.LPVOID) callconv(.winapi) windows.BOOL;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) windows.HANDLE;
extern "kernel32" fn GetProcessHandleCount(process: windows.HANDLE, count: *u32) callconv(.winapi) windows.BOOL;
extern "kernel32" fn ExitProcess(status: u32) callconv(.winapi) noreturn;

const literal_arguments = [_][]const u8{
    "",              "two words", "quote\"inside", "C:\\space dir\\",
    "λ日本",
    "%PATH% & | <>",
};
const ready = "HOWL_PTY_READY";
const resized = "HOWL_PTY_RESIZED";
const descendant_ready = "HOWL_DESCENDANT_READY";
const descendant_done = "HOWL_DESCENDANT_DONE";
const rounds = 3;

fn standardHandle(kind: u32) !windows.HANDLE {
    const handle = GetStdHandle(kind) orelse return error.MissingConsole;
    if (handle == windows.INVALID_HANDLE_VALUE) return error.MissingConsole;
    return handle;
}

fn geometry(handle: windows.HANDLE, columns: i16, rows: i16) !bool {
    var info: ConsoleInfo = undefined;
    if (!GetConsoleScreenBufferInfo(handle, &info).toBool()) return error.ConsoleGeometry;
    return info.window.right - info.window.left + 1 == columns and
        info.window.bottom - info.window.top + 1 == rows;
}

fn child(init: std.process.Init, args: []const [:0]const u8) !void {
    if (args.len != literal_arguments.len + 3) return error.Arguments;
    for (literal_arguments, args[3..]) |expected, actual| {
        if (!std.mem.eql(u8, expected, actual)) return error.Arguments;
    }
    const cwd = try std.process.currentPathAlloc(init.io, init.arena.allocator());
    if (!std.ascii.eqlIgnoreCase(cwd, args[2])) return error.ChildDirectory;
    if (!std.mem.eql(u8, init.environ_map.get("TERM") orelse "", "xterm-256color") or
        !std.mem.eql(u8, init.environ_map.get("COLORTERM") orelse "", "truecolor"))
        return error.ChildEnvironment;

    const input = try standardHandle(@bitCast(@as(i32, -10)));
    const output = try standardHandle(@bitCast(@as(i32, -11)));
    if (!try geometry(output, 80, 24)) return error.InitialGeometry;
    var mode: u32 = 0;
    if (!GetConsoleMode(input, &mode).toBool()) return error.ConsoleMode;
    // Disable line buffering and echo for the single-byte resize handshake.
    if (!SetConsoleMode(input, mode & ~@as(u32, 0x0006)).toBool()) return error.ConsoleMode;
    try std.Io.File.stdout().writeStreamingAll(init.io, ready ++ "\r\n");
    var byte: u8 = undefined;
    var count: u32 = 0;
    if (!ReadFile(input, &byte, 1, &count, null).toBool() or count != 1 or byte != 'r')
        return error.ResizeHandshake;
    for (0..100) |_| {
        if (try geometry(output, 91, 31)) {
            try std.Io.File.stdout().writeStreamingAll(init.io, resized ++ "\r\n");
            if (!SetConsoleMode(input, mode).toBool()) return error.ConsoleMode;
            // STILL_ACTIVE is also a legal process exit status.
            ExitProcess(259);
        }
        try pause(init.io);
    }
    return error.ResizeGeometry;
}

fn launchDescendant(init: std.process.Init) !void {
    const executable = try std.process.executablePathAlloc(init.io, init.arena.allocator());
    const process = try std.process.spawn(init.io, .{ .argv = &.{ executable, "descendant" } });
    // The attached descendant deliberately outlives this leader process.
    windows.CloseHandle(process.thread_handle);
    windows.CloseHandle(process.id.?);
    ExitProcess(259);
}

fn descendant(init: std.process.Init) !void {
    const input = try standardHandle(@bitCast(@as(i32, -10)));
    var mode: u32 = 0;
    if (!GetConsoleMode(input, &mode).toBool()) return error.ConsoleMode;
    if (!SetConsoleMode(input, mode & ~@as(u32, 0x0006)).toBool()) return error.ConsoleMode;
    try std.Io.File.stdout().writeStreamingAll(init.io, descendant_ready ++ "\r\n");
    var byte: u8 = undefined;
    var count: u32 = 0;
    if (!ReadFile(input, &byte, 1, &count, null).toBool() or count != 1 or byte != 'd')
        return error.DescendantHandshake;
    try std.Io.File.stdout().writeStreamingAll(init.io, descendant_done ++ "\r\n");
}

fn pause(io: std.Io) !void {
    try std.Io.sleep(io, .fromMilliseconds(10), .awake);
}

fn waitMarker(owner: *pty.Owned, io: std.Io, marker: []const u8) !void {
    var buffer: [16384]u8 = undefined;
    var used: usize = 0;
    for (0..1000) |_| {
        if (used == buffer.len) return error.OutputLimit;
        const count = owner.read(buffer[used..]) catch |err| switch (err) {
            error.WouldBlock, error.Interrupted => {
                try pause(io);
                continue;
            },
            else => return err,
        };
        used += count;
        if (std.mem.indexOf(u8, buffer[0..used], marker) != null) return;
    }
    return error.MarkerTimeout;
}

fn waitExit(owner: *pty.Owned, io: std.Io) !void {
    var discard: [4096]u8 = undefined;
    var eof = false;
    var exited = false;
    for (0..1000) |_| {
        if (!eof) {
            // zig-audit: acknowledge discard
            // reason: The handshake markers have been proved. Drain remaining output independently of process exit.
            _ = owner.read(&discard) catch |err| switch (err) {
                error.WouldBlock, error.Interrupted => 0,
                error.EndOfStream => closed: {
                    eof = true;
                    break :closed 0;
                },
                else => return err,
            };
        }
        switch (try owner.observeChild()) {
            .running => {},
            .exited => |exit| {
                if (exit != .code or exit.code != 3) return error.ExitStatus;
                exited = true;
            },
        }
        if (eof and exited) return;
        try pause(io);
    }
    return error.ExitTimeout;
}

fn handleCount() !u32 {
    var count: u32 = 0;
    if (!GetProcessHandleCount(GetCurrentProcess(), &count).toBool()) return error.HandleCount;
    return count;
}

fn proveDescendant(init: std.process.Init, executable: []const u8, expected_handles: u32) !void {
    var owner = try pty.Owned.initProgram(init.gpa, init.minimal.environ, executable, &.{"leader"}, null, .{
        .term = "xterm-256color",
        .colorterm = null,
    });
    defer owner.deinit();
    try owner.start(80, 24);
    try waitMarker(&owner, init.io, descendant_ready);
    for (0..1000) |_| {
        switch (try owner.observeChild()) {
            .running => try pause(init.io),
            .exited => |exit| {
                if (exit != .code or exit.code != 3) return error.ExitStatus;
                if (try owner.write("d") != 1) return error.DescendantHandshake;
                try waitMarker(&owner, init.io, descendant_done);
                try waitExit(&owner, init.io);
                owner.stop();
                if (try handleCount() != expected_handles) return error.HandleLeak;
                std.debug.print("Attached descendant survives leader exit and retains ConPTY until its own exit\n", .{});
                return;
            },
        }
    }
    return error.ExitTimeout;
}

fn parent(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const executable = try std.process.executablePathAlloc(init.io, allocator);
    const cwd = try std.process.currentPathAlloc(init.io, allocator);
    const arguments = [_][]const u8{ "child", cwd } ++ literal_arguments;
    var owner = try pty.Owned.initProgram(init.gpa, init.minimal.environ, executable, &arguments, cwd, .{
        .term = "xterm-256color",
        .colorterm = "truecolor",
    });
    defer owner.deinit();
    var handles: ?u32 = null;
    for (0..rounds) |_| {
        try owner.start(80, 24);
        try waitMarker(&owner, init.io, ready);
        try owner.resizeWithPixels(91, 31, 910, 620);
        if (try owner.write("r") != 1) return error.ResizeHandshake;
        try waitMarker(&owner, init.io, resized);
        try waitExit(&owner, init.io);
        owner.stop();
        if (owner.observeChild() != error.NotStarted) return error.LiveChild;
        const count = try handleCount();
        if (handles) |expected| {
            if (count != expected) return error.HandleLeak;
        } else handles = count;
        std.debug.print("ConPTY direct launch, 80x24 to 91x31, exit 259 and retirement proved; handles={d}\n", .{count});
    }

    try owner.start(80, 24);
    try waitMarker(&owner, init.io, ready);
    owner.stop();
    if (owner.observeChild() != error.NotStarted or try handleCount() != handles.?) return error.LiveChild;
    std.debug.print("Active stop releases every host handle\n", .{});

    const absent = try std.fs.path.join(allocator, &.{ executable, "missing.exe" });
    var invalid = try pty.Owned.initProgram(init.gpa, init.minimal.environ, absent, &.{}, cwd, .{
        .term = "xterm-256color",
        .colorterm = null,
    });
    defer invalid.deinit();
    for (0..rounds) |round| {
        if (invalid.start(80, 24) != error.ShellUnavailable) return error.InvalidExecutableAccepted;
        if (invalid.observeChild() != error.NotStarted) return error.LiveChild;
        const after_failure = try handleCount();
        // The first failed launch can increase the process-wide handle count.
        // Subsequent failures must leave the warmed count unchanged.
        if (round != 0 and after_failure != handles.?) return error.HandleLeak;
        std.debug.print("Failed launch handles={d}\n", .{after_failure});
        handles = after_failure;
    }
    try proveDescendant(init, executable, handles.?);
}

/// Run the bounded proof or its attached console child.
// zig-audit: acknowledge anyerror
// reason: Executable entry point reports every proof failure through the Zig process startup contract; no library caller consumes this error set.
pub fn main(init: std.process.Init) anyerror!void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "leader")) return launchDescendant(init);
    if (args.len == 2 and std.mem.eql(u8, args[1], "descendant")) return descendant(init);
    if (args.len > 1) return child(init, args);
    try parent(init);
}
