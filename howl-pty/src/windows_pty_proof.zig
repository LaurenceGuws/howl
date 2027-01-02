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
extern "kernel32" fn CreateEventW(attributes: ?*windows.SECURITY_ATTRIBUTES, manual_reset: windows.BOOL, initial_state: windows.BOOL, name: ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn SetEvent(event: windows.HANDLE) callconv(.winapi) windows.BOOL;
extern "kernel32" fn WaitForMultipleObjects(count: u32, handles: [*]const windows.HANDLE, wait_all: windows.BOOL, milliseconds: u32) callconv(.winapi) u32;
extern "kernel32" fn Sleep(milliseconds: u32) callconv(.winapi) void;

const literal_arguments = [_][]const u8{
    "",              "two words", "quote\"inside", "C:\\space dir\\",
    "λ日本",
    "%PATH% & | <>",
};
const ready = "HOWL_PTY_READY";
const resized = "HOWL_PTY_RESIZED";
const descendant_ready = "HOWL_DESCENDANT_READY";
const descendant_done = "HOWL_DESCENDANT_DONE";
const pressure_ready = "HOWL_PRESSURE_READY";
const pressure_done = "HOWL_PRESSURE_DONE";
const pressure_bytes: usize = 512 * 1024;
const burst_rows = 4096;
const burst_columns = 72;
const rounds = 3;
const wait_timeout: u32 = 258;
const proof_ns: u64 = 10 * std.time.ns_per_s;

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

fn pressureByte(index: usize) u8 {
    return 'a' + @as(u8, @intCast(index % 26));
}

fn pressureChild(init: std.process.Init) !void {
    const input = try standardHandle(@bitCast(@as(i32, -10)));
    if (!SetConsoleMode(input, 0).toBool()) return error.ConsoleMode;
    try std.Io.File.stdout().writeStreamingAll(init.io, pressure_ready ++ "\r\n");
    // Let the parent fill the input pipe before this consumer starts reading.
    try std.Io.sleep(init.io, .fromMilliseconds(250), .awake);
    var bytes: [4096]u8 = undefined;
    var offset: usize = 0;
    while (offset < pressure_bytes) {
        var count: u32 = 0;
        const capacity: u32 = @intCast(@min(bytes.len, pressure_bytes - offset));
        if (!ReadFile(input, &bytes[0], capacity, &count, null).toBool() or count == 0 or count > capacity)
            return error.PressureRead;
        for (bytes[0..count], 0..) |byte, index| {
            if (byte != pressureByte(offset + index)) return error.PressureBytes;
        }
        offset += count;
    }
    var block: [(burst_columns + 2) * 64]u8 = undefined;
    for (0..burst_rows / 64) |batch| {
        for (0..64) |row| {
            const line = block[row * (burst_columns + 2) ..][0 .. burst_columns + 2];
            for (line[0..burst_columns], 0..) |*byte, column| byte.* = pressureByte(batch + row + column);
            line[burst_columns..][0..2].* = "\r\n".*;
        }
        try std.Io.File.stdout().writeStreamingAll(init.io, &block);
    }
    try std.Io.File.stdout().writeStreamingAll(init.io, pressure_done ++ "\r\n");
    ExitProcess(259);
}

fn pause(io: std.Io) !void {
    try std.Io.sleep(io, .fromMilliseconds(10), .awake);
}

fn nowNs(io: std.Io) u64 {
    return @intCast(std.Io.Clock.awake.now(io).toNanoseconds());
}

fn waitReady(io: std.Io, handles: []const windows.HANDLE, deadline: u64) !usize {
    std.debug.assert(handles.len > 0 and handles.len <= 64);
    const remaining = deadline -| nowNs(io);
    if (remaining == 0) return error.WaitTimeout;
    const rounded_ms = remaining / std.time.ns_per_ms + @intFromBool(remaining % std.time.ns_per_ms != 0);
    const ms: u32 = @intCast(@min(rounded_ms, std.math.maxInt(u32) - 1));
    const result = WaitForMultipleObjects(@intCast(handles.len), handles.ptr, .FALSE, ms);
    if (result == wait_timeout) return error.WaitTimeout;
    if (result >= handles.len) return error.WaitFailed;
    return result;
}

fn drainMarker(owner: *pty.Owned, io: std.Io, marker: []const u8, limit: usize) !usize {
    var buffer: [16384]u8 = undefined;
    std.debug.assert(marker.len > 0 and marker.len < buffer.len);
    var carry: usize = 0;
    var total: usize = 0;
    const deadline = nowNs(io) + proof_ns;
    while (nowNs(io) < deadline) {
        if (total == limit) return error.OutputLimit;
        const count = owner.read(buffer[carry..][0..@min(buffer.len - carry, limit - total)]) catch |err| switch (err) {
            error.WouldBlock, error.Interrupted => {
                // zig-audit: acknowledge discard
                // reason: This wait has exactly one output completion descriptor.
                _ = try waitReady(io, &.{try owner.masterFd()}, deadline);
                continue;
            },
            else => return err,
        };
        total += count;
        const used = carry + count;
        if (std.mem.indexOf(u8, buffer[0..used], marker) != null) return total;
        carry = @min(used, marker.len - 1);
        std.mem.copyForwards(u8, buffer[0..carry], buffer[used - carry .. used]);
    }
    return error.MarkerTimeout;
}

fn waitMarker(owner: *pty.Owned, io: std.Io, marker: []const u8) !void {
    // zig-audit: acknowledge discard
    // reason: Ordinary handshakes only need the marker, never the byte count.
    _ = try drainMarker(owner, io, marker, 16384);
}

fn waitExit(owner: *pty.Owned, io: std.Io) !void {
    var discard: [4096]u8 = undefined;
    var eof = false;
    var exited = false;
    const deadline = nowNs(io) + proof_ns;
    while (nowNs(io) < deadline) {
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
        var handles: [2]windows.HANDLE = undefined;
        var count: usize = 0;
        if (!eof) {
            handles[count] = try owner.masterFd();
            count += 1;
        }
        if (!exited) {
            handles[count] = try owner.childDescriptor();
            count += 1;
        }
        // zig-audit: acknowledge discard
        // reason: Both independent facts are observed on the next service turn.
        _ = try waitReady(io, handles[0..count], deadline);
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
    // zig-audit: acknowledge discard
    // reason: The only wait target is the leader process.
    _ = try waitReady(init.io, &.{try owner.childDescriptor()}, nowNs(init.io) + proof_ns);
    const child_exit = try owner.observeChild();
    if (child_exit != .exited or child_exit.exited != .code or child_exit.exited.code != 3) return error.ExitStatus;
    if (try owner.write("d") != 1) return error.DescendantHandshake;
    try waitMarker(&owner, init.io, descendant_done);
    try waitExit(&owner, init.io);
    owner.stop();
    if (try handleCount() != expected_handles) return error.HandleLeak;
    std.debug.print("Attached descendant survives leader exit and retains ConPTY until its own exit\n", .{});
}

fn delayedWake(event: windows.HANDLE) void {
    Sleep(30);
    if (!SetEvent(event).toBool())
        // zig-audit: acknowledge panic
        // reason: The parent holds the event through thread join.
        @panic("Host wake failed");
}

fn proveIdleWake(owner: *pty.Owned, io: std.Io) !void {
    var buffer: [4096]u8 = undefined;
    for (0..32) |_| {
        // zig-audit: acknowledge discard
        // reason: The readiness marker has already been proved; retire any remaining initialization bytes.
        _ = owner.read(&buffer) catch |err| switch (err) {
            error.WouldBlock => break,
            else => return err,
        };
    } else return error.OutputLimit;

    const event = CreateEventW(null, .FALSE, .FALSE, null) orelse return error.WakeCreate;
    defer windows.CloseHandle(event);
    const handles = [_]windows.HANDLE{ try owner.masterFd(), try owner.childDescriptor(), event };
    if (WaitForMultipleObjects(handles.len, &handles, .FALSE, 20) != wait_timeout) return error.SpuriousWake;
    const thread = try std.Thread.spawn(.{}, delayedWake, .{event});
    defer thread.join();
    if (try waitReady(io, &handles, nowNs(io) + proof_ns) != 2) return error.WrongWake;
    if (WaitForMultipleObjects(handles.len, &handles, .FALSE, 0) != wait_timeout) return error.SpuriousWake;
    std.debug.print("Quiet ConPTY sleeps; independent host event wakes it once\n", .{});
}

fn provePressure(init: std.process.Init, executable: []const u8) !void {
    var owner = try pty.Owned.initProgram(init.gpa, init.minimal.environ, executable, &.{"pressure"}, null, .{
        .term = "xterm-256color",
        .colorterm = null,
    });
    defer owner.deinit();
    try owner.start(80, 24);
    try waitMarker(&owner, init.io, pressure_ready);
    try proveIdleWake(&owner, init.io);

    var bytes: [128 * 1024]u8 = undefined;
    var sent: usize = 0;
    var blocked: usize = 0;
    var partial: usize = 0;
    var max_write_ns: u64 = 0;
    const start = nowNs(init.io);
    const deadline = start + 3 * proof_ns;
    while (sent < pressure_bytes and nowNs(init.io) < deadline) {
        const count = @min(bytes.len, pressure_bytes - sent);
        for (bytes[0..count], 0..) |*byte, index| byte.* = pressureByte(sent + index);
        const before_write = nowNs(init.io);
        const result = owner.write(bytes[0..count]);
        max_write_ns = @max(max_write_ns, nowNs(init.io) - before_write);
        const written = result catch |err| switch (err) {
            error.WouldBlock => {
                blocked += 1;
                try std.Io.sleep(init.io, .fromMilliseconds(1), .awake);
                continue;
            },
            else => return err,
        };
        if (written < count) partial += 1;
        sent += written;
    }
    if (sent != pressure_bytes) return error.PressureTimeout;
    const output_bytes = try drainMarker(&owner, init.io, pressure_done, 16 * 1024 * 1024);
    try waitExit(&owner, init.io);
    owner.stop();
    std.debug.print("ConPTY input: {d} exact bytes; {d} backpressure retries, {d} partial writes; max call {d} us\n", .{ sent, blocked, partial, max_write_ns / std.time.ns_per_us });
    std.debug.print("ConPTY output: {d} submitted rows, {d} received bytes through final marker; total {d} ms\n", .{ burst_rows, output_bytes, (nowNs(init.io) - start) / std.time.ns_per_ms });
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
    try provePressure(init, executable);
}

/// Run the bounded proof or its attached console child.
// zig-audit: acknowledge anyerror
// reason: Executable entry point reports every proof failure through the Zig process startup contract; no library caller consumes this error set.
pub fn main(init: std.process.Init) anyerror!void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "leader")) return launchDescendant(init);
    if (args.len == 2 and std.mem.eql(u8, args[1], "descendant")) return descendant(init);
    if (args.len == 2 and std.mem.eql(u8, args[1], "pressure")) return pressureChild(init);
    if (args.len > 1) return child(init, args);
    try parent(init);
}
