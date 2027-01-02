//! Owns one Windows ConPTY, its child process, bounded I/O, and cleanup.
//!
//! This is the Windows implementation of the same platform PTY contract used by
//! direct local hosts. It owns process/pipe/ConPTY mechanics only; VT semantics,
//! VT-owned presentation output, HWLS, and desktop policy remain outside this module.

const std = @import("std");
const windows = std.os.windows;
const kernel32 = windows.kernel32;

const pipe_buffer_bytes: u32 = 64 * 1024;
const read_buffer_bytes: usize = 16 * 1024;
const pipe_nowait: u32 = 0x0000_0001;
const pseudo_console_attribute: usize = 0x0002_0016;
const wait_object_0: u32 = 0;
const wait_timeout: u32 = 258;
const stop_wait_ms: u32 = 2_000;
const argument_max_entries: usize = 1024;
// CreateProcessW admits 32767 UTF-16 code units including the terminator.
const command_line_max_units: usize = 32766;
const command_line_max_bytes: usize = command_line_max_units * 3;
const environment_max_entries: usize = 1024;
const environment_max_bytes: usize = 1024 * 1024;

const HRESULT = i32;
const HPCON = windows.LPVOID;

const StartupInfoEx = extern struct {
    startup: windows.STARTUPINFOW,
    attributes: windows.LPVOID,
};

extern "kernel32" fn CreatePipe(
    read_pipe: *windows.HANDLE,
    write_pipe: *windows.HANDLE,
    attributes: ?*windows.SECURITY_ATTRIBUTES,
    size: u32,
) callconv(.winapi) windows.BOOL;
extern "kernel32" fn SetNamedPipeHandleState(
    pipe: windows.HANDLE,
    mode: ?*u32,
    maximum_collection_count: ?*u32,
    collect_data_timeout: ?*u32,
) callconv(.winapi) windows.BOOL;
extern "kernel32" fn CreateEventW(
    attributes: ?*windows.SECURITY_ATTRIBUTES,
    manual_reset: windows.BOOL,
    initial_state: windows.BOOL,
    name: ?[*:0]const u16,
) callconv(.winapi) ?windows.HANDLE;
extern "kernel32" fn SetEvent(event: windows.HANDLE) callconv(.winapi) windows.BOOL;
extern "kernel32" fn WriteFile(
    file: windows.HANDLE,
    buffer: windows.LPCVOID,
    bytes_to_write: u32,
    bytes_written: *u32,
    overlapped: ?windows.LPVOID,
) callconv(.winapi) windows.BOOL;
extern "kernel32" fn CreatePseudoConsole(
    size: windows.COORD,
    input: windows.HANDLE,
    output: windows.HANDLE,
    flags: u32,
    pseudo_console: *HPCON,
) callconv(.winapi) HRESULT;
extern "kernel32" fn ResizePseudoConsole(
    pseudo_console: HPCON,
    size: windows.COORD,
) callconv(.winapi) HRESULT;
extern "kernel32" fn ReleasePseudoConsole(pseudo_console: HPCON) callconv(.winapi) HRESULT;
extern "kernel32" fn ClosePseudoConsole(pseudo_console: HPCON) callconv(.winapi) void;
extern "kernel32" fn InitializeProcThreadAttributeList(
    attributes: ?windows.LPVOID,
    count: u32,
    flags: u32,
    bytes: *usize,
) callconv(.winapi) windows.BOOL;
extern "kernel32" fn UpdateProcThreadAttribute(
    attributes: windows.LPVOID,
    flags: u32,
    attribute: usize,
    value: windows.LPVOID,
    value_bytes: usize,
    previous_value: ?windows.LPVOID,
    return_bytes: ?*usize,
) callconv(.winapi) windows.BOOL;
extern "kernel32" fn DeleteProcThreadAttributeList(attributes: windows.LPVOID) callconv(.winapi) void;
extern "kernel32" fn GetExitCodeProcess(
    process: windows.HANDLE,
    exit_code: *u32,
) callconv(.winapi) windows.BOOL;
extern "kernel32" fn WaitForSingleObject(
    handle: windows.HANDLE,
    milliseconds: u32,
) callconv(.winapi) u32;
extern "kernel32" fn TerminateProcess(
    process: windows.HANDLE,
    exit_code: u32,
) callconv(.winapi) windows.BOOL;

/// Platform-native descriptor used by Windows readiness owners.
pub const Descriptor = windows.HANDLE;

/// Reports copied launch allocation or invalid inherited environment.
pub const InitError = std.mem.Allocator.Error || error{
    ArgumentByteLimit,
    ArgumentCountLimit,
    InvalidArgument,
    EnvironmentByteLimit,
    EnvironmentCountLimit,
    InvalidEnvironment,
    UnsupportedPlatform,
};

/// Selects terminal-owned child identity values copied with the inherited environment.
pub const ChildEnvironment = struct {
    /// Selects one nonempty installed TERM identity without equals or NUL bytes.
    term: []const u8,
    /// Optionally selects COLORTERM under the same value constraints.
    colorterm: ?[]const u8,
};

/// Reports an invalid lifecycle transition or failed Windows child construction.
pub const StartError = error{
    AlreadyStarted,
    ChildCwdFailed,
    ChildExecFailed,
    ChildSessionFailed,
    ChildStdioFailed,
    ForkFailed,
    LaunchStatusFailed,
    LaunchStatusPipeFailed,
    MasterConfigureFailed,
    OpenPtyFailed,
    ShellUnavailable,
    InvalidDimensions,
};

/// Names cross-platform child-control requests accepted by the PTY owner.
pub const Signal = enum(u8) {
    hangup = 1,
    interrupt = 2,
    resize_notify = 3,
    kill = 9,
    terminate = 15,
};

/// Reports a nonblocking ConPTY output read failure.
pub const ReadError = error{ EndOfStream, Interrupted, NotStarted, ReadFailed, WouldBlock };

/// Reports invalid dimensions or a failed ConPTY resize.
pub const ResizeError = error{ InvalidDimensions, NotStarted, ResizeFailed };

/// Reports unavailable terminal-control state.
pub const TermiosSignalError = error{
    ForegroundGroupFailed,
    NotStarted,
    SignalFailed,
    TermiosQueryFailed,
};

/// Reports one nonblocking ConPTY input write failure.
pub const WriteError = error{ ChildClosed, Interrupted, NotStarted, WouldBlock, WriteFailed };

/// Reports the conventional child exit status retained by the host.
pub const ChildExit = union(enum) {
    code: u8,
    signal: u8,
};

/// Reports whether the child remains live or has exited.
pub const ChildObservation = union(enum) {
    running,
    exited: ChildExit,
};

/// Reports child observation before start or when Win32 cannot report state.
pub const ObserveError = error{ NotStarted, ObserveFailed };

/// Reports exact child-control delivery outcomes.
pub const SignalResult = enum {
    delivered,
    target_missing,
    permission_denied,
    native_signal_failed,
};

/// Nonconsuming output readiness. Buffered bytes and EOF are distinct so a
/// caller may keep waiting for closure while ordinary input is backpressured.
pub const OutputReadiness = enum { pending, readable, closed };

// One stable, bounded asynchronous request. The kernel borrows this storage
// until completion or cancellation; moving Owned does not move the request.
const Output = struct {
    pipe: windows.HANDLE,
    event: windows.HANDLE,
    status: windows.IO_STATUS_BLOCK = undefined,
    pending: bool = false,
    offset: usize = 0,
    bytes: [read_buffer_bytes]u8 = undefined,

    fn open(allocator: std.mem.Allocator) StartError!struct { output: *Output, writer: windows.HANDLE } {
        // Create an unnamed, local pipe pair through the standard library's
        // native pipe device. The ConPTY write end must remain synchronous.
        var threaded = std.Io.Threaded.init(allocator, .{});
        defer threaded.deinit();
        const read_end: std.Io.Threaded.CreatePipeOptions.End = .{ .mode = .{ .IO = .ASYNCHRONOUS } };
        const write_end: std.Io.Threaded.CreatePipeOptions.End = .{ .mode = .{ .IO = .SYNCHRONOUS_NONALERT } };
        const pair = threaded.windowsCreatePipe(.{
            .server = read_end,
            .client = write_end,
            .inbound = true,
            .quota = pipe_buffer_bytes,
        }) catch return error.OpenPtyFailed;
        errdefer closeHandle(pair[1]);
        errdefer closeHandle(pair[0]);
        const self = allocator.create(Output) catch return error.OpenPtyFailed;
        errdefer allocator.destroy(self);
        const event = CreateEventW(null, .TRUE, .FALSE, null) orelse return error.OpenPtyFailed;
        self.* = .{ .pipe = pair[0], .event = event };
        return .{ .output = self, .writer = pair[1] };
    }

    fn arm(self: *Output) void {
        std.debug.assert(!self.pending and self.offset == 0);
        self.status = .{ .u = .{ .Status = .PENDING }, .Information = 0 };
        const status = windows.ntdll.NtReadFile(
            self.pipe,
            self.event,
            null,
            null,
            &self.status,
            &self.bytes,
            self.bytes.len,
            null,
            null,
        );
        self.pending = status == .PENDING;
        if (!self.pending) {
            self.status.u.Status = status;
            // Some immediate errors do not signal the event. Every outcome,
            // including EOF, must be visible to a sleeping caller.
            if (!SetEvent(self.event).toBool())
                // zig-audit: acknowledge panic
                // reason: The exclusively owned read completion event is live until request retirement.
                @panic("ConPTY read completion event failed");
        }
    }

    fn readiness(self: *Output) ReadError!OutputReadiness {
        if (self.pending) {
            switch (WaitForSingleObject(self.event, 0)) {
                wait_timeout => return .pending,
                wait_object_0 => self.pending = false,
                else => return error.ReadFailed,
            }
        }
        return switch (self.status.u.Status) {
            .SUCCESS => if (self.status.Information == 0) .closed else .readable,
            .END_OF_FILE, .PIPE_BROKEN, .PIPE_DISCONNECTED, .PIPE_CLOSING => .closed,
            .CANCELLED => {
                self.arm();
                return error.Interrupted;
            },
            else => return error.ReadFailed,
        };
    }

    fn read(self: *Output, buffer: []u8) ReadError!usize {
        if (buffer.len == 0) return 0;
        switch (try self.readiness()) {
            .pending => return error.WouldBlock,
            .closed => return error.EndOfStream,
            .readable => {},
        }
        const available = self.status.Information;
        std.debug.assert(available <= self.bytes.len and self.offset < available);
        const count = @min(buffer.len, available - self.offset);
        @memcpy(buffer[0..count], self.bytes[self.offset..][0..count]);
        self.offset += count;
        if (self.offset == available) {
            self.offset = 0;
            self.arm();
        }
        return count;
    }

    fn destroy(self: *Output, allocator: std.mem.Allocator) void {
        if (self.pending) {
            var cancelled: windows.IO_STATUS_BLOCK = undefined;
            switch (windows.ntdll.NtCancelIoFileEx(self.pipe, &self.status, &cancelled)) {
                .SUCCESS, .NOT_FOUND => {},
                // zig-audit: acknowledge panic
                // reason: The kernel may still borrow the request's storage; releasing it on a cancellation failure would violate ownership.
                else => @panic("ConPTY pending read cancellation failed"),
            }
            if (WaitForSingleObject(self.event, stop_wait_ms) != wait_object_0)
                // zig-audit: acknowledge panic
                // reason: Request storage remains kernel-owned until the exact completion is signalled.
                @panic("ConPTY read did not retire within cleanup bound");
        }
        closeHandle(self.pipe);
        closeHandle(self.event);
        allocator.destroy(self);
    }
};

/// Owns copied launch values, one ConPTY, its host pipe ends, and one child process.
pub const Owned = struct {
    allocator: std.mem.Allocator,
    executable: [:0]u16,
    launch_line: [:0]u16,
    command_line: [:0]u16,
    start_path: ?[:0]u16,
    environment: std.process.Environ.WindowsBlock,

    started: bool = false,
    input_write: ?windows.HANDLE = null,
    output: ?*Output = null,
    pseudo_console: ?HPCON = null,
    process: ?windows.HANDLE = null,
    process_id: u32 = 0,
    child_exit: ?ChildExit = null,
    last_cols: u16 = 0,
    last_rows: u16 = 0,

    const Self = @This();

    /// Copies an interactive executable and its inherited environment.
    /// Windows command arguments are admitted through initProgram.
    pub fn init(
        allocator: std.mem.Allocator,
        inherited_environment: std.process.Environ,
        shell_path: []const u8,
        command: ?[]const u8,
        start_path: ?[]const u8,
        child_environment: ChildEnvironment,
    ) InitError!Self {
        if (command != null) return error.InvalidArgument;
        return initProgram(allocator, inherited_environment, shell_path, &.{}, start_path, child_environment);
    }

    /// Copies one executable and its literal arguments, without a shell.
    pub fn initProgram(
        allocator: std.mem.Allocator,
        inherited_environment: std.process.Environ,
        executable: []const u8,
        arguments: []const []const u8,
        start_path: ?[]const u8,
        child_environment: ChildEnvironment,
    ) InitError!Self {
        if (comptime @import("builtin").os.tag != .windows) return error.UnsupportedPlatform;
        var environment_map = std.process.Environ.createMap(inherited_environment, allocator) catch |failure| switch (failure) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidEnvironment,
        };
        defer environment_map.deinit();
        return initProgramFromMap(allocator, &environment_map, executable, arguments, start_path, child_environment);
    }

    /// Copies an explicit caller-owned environment snapshot without modifying the process environment.
    pub fn initProgramMap(
        allocator: std.mem.Allocator,
        inherited_environment: *const std.process.Environ.Map,
        executable: []const u8,
        arguments: []const []const u8,
        start_path: ?[]const u8,
        child_environment: ChildEnvironment,
    ) InitError!Self {
        try validateEnvironmentMap(inherited_environment);
        var environment_map = try inherited_environment.clone(allocator);
        defer environment_map.deinit();
        return initProgramFromMap(allocator, &environment_map, executable, arguments, start_path, child_environment);
    }

    fn initProgramFromMap(
        allocator: std.mem.Allocator,
        environment_map: *std.process.Environ.Map,
        executable: []const u8,
        arguments: []const []const u8,
        start_path: ?[]const u8,
        child_environment: ChildEnvironment,
    ) InitError!Self {
        try validateEnvironmentValue(child_environment.term);
        if (child_environment.colorterm) |value| try validateEnvironmentValue(value);

        const launch_line = try encodeCommandLine(allocator, executable, arguments);
        errdefer allocator.free(launch_line);
        const executable_w = try launchPath(allocator, executable);
        errdefer allocator.free(executable_w);
        const command_line_w = try allocator.dupeSentinel(u16, launch_line, 0);
        errdefer allocator.free(command_line_w);

        const start_path_w = if (start_path) |value| try launchPath(allocator, value) else null;
        errdefer if (start_path_w) |value| allocator.free(value);

        try environment_map.put("TERM", child_environment.term);
        if (child_environment.colorterm) |value| {
            try environment_map.put("COLORTERM", value);
        } else {
            if (environment_map.orderedRemove("COLORTERM")) {}
        }
        try validateEnvironmentMap(environment_map);
        const environment = environment_map.createWindowsBlock(allocator, .{}) catch |failure| switch (failure) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidWtf8 => return error.InvalidEnvironment,
        };
        errdefer environment.deinit(allocator);
        if (environment.slice.len >= environment_max_bytes / @sizeOf(u16)) return error.EnvironmentByteLimit;

        return .{
            .allocator = allocator,
            .executable = executable_w,
            .launch_line = launch_line,
            .command_line = command_line_w,
            .start_path = start_path_w,
            .environment = environment,
        };
    }

    /// Stops the child, closes ConPTY/pipe handles, and releases copied launch data.
    pub fn deinit(self: *Self) void {
        self.stop();
        self.allocator.free(self.executable);
        self.allocator.free(self.launch_line);
        self.allocator.free(self.command_line);
        if (self.start_path) |value| self.allocator.free(value);
        self.environment.deinit(self.allocator);
        self.* = undefined;
    }

    /// Starts one child at the supplied nonzero terminal dimensions.
    pub fn start(self: *Self, cols: u16, rows: u16) StartError!void {
        return self.startWithPixels(cols, rows, 0, 0);
    }

    /// Starts one ConPTY. Pixel extents remain canonical VT facts, not ConPTY inputs.
    pub fn startWithPixels(
        self: *Self,
        cols: u16,
        rows: u16,
        pixel_width: u16,
        pixel_height: u16,
    ) StartError!void {
        if ((pixel_width == 0) != (pixel_height == 0)) return error.InvalidDimensions;
        if (self.started) return error.AlreadyStarted;
        if (cols == 0 or rows == 0 or cols > std.math.maxInt(i16) or rows > std.math.maxInt(i16))
            return error.InvalidDimensions;
        var pseudo_input_read: windows.HANDLE = undefined;
        var host_input_write: windows.HANDLE = undefined;
        if (!CreatePipe(&pseudo_input_read, &host_input_write, null, pipe_buffer_bytes).toBool())
            return error.OpenPtyFailed;
        var pseudo_input_read_owned = true;
        defer if (pseudo_input_read_owned) closeHandle(pseudo_input_read);
        var host_input_write_owned = true;
        defer if (host_input_write_owned) closeHandle(host_input_write);

        const output_pipe = try Output.open(self.allocator);
        const pseudo_output_write = output_pipe.writer;
        var pseudo_output_write_owned = true;
        defer if (pseudo_output_write_owned) closeHandle(pseudo_output_write);
        const output = output_pipe.output;
        var output_owned = true;
        defer if (output_owned) output.destroy(self.allocator);

        var pseudo: HPCON = undefined;
        if (!hresultSucceeded(CreatePseudoConsole(
            .{ .X = @intCast(cols), .Y = @intCast(rows) },
            pseudo_input_read,
            pseudo_output_write,
            0,
            &pseudo,
        ))) return error.OpenPtyFailed;
        var pseudo_owned = true;
        defer if (pseudo_owned) {
            // The output reader must close before retiring a failed launch.
            if (output_owned) {
                output.destroy(self.allocator);
                output_owned = false;
            }
            ClosePseudoConsole(pseudo);
        };

        var attribute_bytes: usize = 0;
        const size_probe = InitializeProcThreadAttributeList(null, 1, 0, &attribute_bytes);
        if (size_probe.toBool() or windows.GetLastError() != .INSUFFICIENT_BUFFER or attribute_bytes == 0)
            return error.ChildExecFailed;
        const attribute_storage = self.allocator.alignedAlloc(u8, .of(usize), attribute_bytes) catch
            return error.ChildExecFailed;
        defer self.allocator.free(attribute_storage);
        // zig-audit: acknowledge ptr_cast
        // reason: This boundary owns or proves the concrete pointee layout; the cast only adapts it to the C/opaque ABI without changing address or lifetime.
        const attributes: windows.LPVOID = @ptrCast(attribute_storage.ptr);
        if (!InitializeProcThreadAttributeList(attributes, 1, 0, &attribute_bytes).toBool())
            return error.ChildExecFailed;
        defer DeleteProcThreadAttributeList(attributes);

        if (!UpdateProcThreadAttribute(
            attributes,
            0,
            pseudo_console_attribute,
            pseudo,
            @sizeOf(HPCON),
            null,
            null,
        ).toBool()) return error.ChildExecFailed;

        var startup = StartupInfoEx{
            .startup = emptyStartupInfo(),
            .attributes = attributes,
        };
        startup.startup.cb = @sizeOf(StartupInfoEx);

        var process_info: windows.PROCESS.INFORMATION = undefined;
        std.debug.assert(self.command_line.len == self.launch_line.len);
        @memcpy(self.command_line, self.launch_line);
        self.command_line[self.command_line.len] = 0;
        const flags: windows.CreateProcessFlags = .{
            .create_unicode_environment = true,
            .extended_startupinfo_present = true,
        };
        if (!kernel32.CreateProcessW(
            self.executable.ptr,
            self.command_line.ptr,
            null,
            null,
            .FALSE,
            flags,
            self.environment.slice.ptr,
            if (self.start_path) |value| value.ptr else null,
            &startup.startup,
            &process_info,
        ).toBool()) {
            return switch (windows.GetLastError()) {
                .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.ShellUnavailable,
                .DIRECTORY => error.ChildCwdFailed,
                else => error.ChildExecFailed,
            };
        }
        errdefer {
            closeHandle(process_info.hThread);
            retireProcess(process_info.hProcess);
        }

        // Windows 11 24H2 transfers session lifetime to the attached clients.
        // The retained HPCON remains valid for resize and eventual close.
        if (!hresultSucceeded(ReleasePseudoConsole(pseudo))) return error.ChildSessionFailed;

        // ConPTY requires the handles supplied to CreatePseudoConsole to remain
        // valid through hosted-process creation. Once CreateProcess succeeds,
        // the pseudoconsole owns its references and the host must release these
        // local copies so broken-channel detection remains truthful.
        closeHandle(pseudo_input_read);
        pseudo_input_read_owned = false;
        closeHandle(pseudo_output_write);
        pseudo_output_write_owned = false;

        // Keep exact nonblocking input byte admission. Arm the first output
        // request before publishing the waitable read descriptor.
        try configureNonblockingPipe(host_input_write);
        output.arm();

        closeHandle(process_info.hThread);
        self.input_write = host_input_write;
        self.output = output;
        self.pseudo_console = pseudo;
        self.process = process_info.hProcess;
        self.process_id = process_info.dwProcessId;
        self.child_exit = null;
        self.last_cols = cols;
        self.last_rows = rows;
        self.started = true;
        host_input_write_owned = false;
        output_owned = false;
        pseudo_owned = false;
    }

    /// Stops the ConPTY and guarantees the owned child leader is no longer live.
    pub fn stop(self: *Self) void {
        if (!self.started) return;

        if (self.input_write) |handle| {
            closeHandle(handle);
            self.input_write = null;
        }
        if (self.output) |output| {
            output.destroy(self.allocator);
            self.output = null;
        }
        if (self.pseudo_console) |pseudo| {
            ClosePseudoConsole(pseudo);
            self.pseudo_console = null;
        }
        if (self.process) |process| {
            retireProcess(process);
            self.process = null;
        }

        self.started = false;
        self.process_id = 0;
        self.child_exit = null;
        self.last_cols = 0;
        self.last_rows = 0;
    }

    /// Borrows the output completion event. It stays signalled while an unread
    /// chunk or terminal read outcome remains, then resets on the next request.
    pub fn masterFd(self: *const Self) error{NotStarted}!Descriptor {
        const output = self.output orelse return error.NotStarted;
        return output.event;
    }

    /// Observe completion or closure without consuming any output bytes.
    pub fn outputReadiness(self: *Self) ReadError!OutputReadiness {
        const output = self.output orelse return error.NotStarted;
        return output.readiness();
    }

    /// Borrows the waitable process handle until stop. The caller removes it
    /// from its wait set after observing the leader exit.
    pub fn childDescriptor(self: *const Self) error{NotStarted}!Descriptor {
        return self.process orelse error.NotStarted;
    }

    /// Observes the child process without consuming its retained process handle.
    pub fn observeChild(self: *Self) ObserveError!ChildObservation {
        if (!self.started) return error.NotStarted;
        if (self.child_exit) |value| return .{ .exited = value };
        const process = self.process orelse return error.ObserveFailed;
        switch (WaitForSingleObject(process, 0)) {
            wait_timeout => return .running,
            wait_object_0 => {},
            else => return error.ObserveFailed,
        }
        var exit_code: u32 = 0;
        if (!GetExitCodeProcess(process, &exit_code).toBool()) return error.ObserveFailed;
        const value = ChildExit{ .code = @truncate(exit_code) };
        self.child_exit = value;
        return .{ .exited = value };
    }

    /// Writes one bounded chunk to ConPTY input without waiting for pipe space.
    pub fn write(self: *Self, bytes: []const u8) WriteError!usize {
        const handle = self.input_write orelse return error.NotStarted;
        if (bytes.len == 0) return 0;
        const count: u32 = @intCast(@min(bytes.len, pipe_buffer_bytes));
        var written: u32 = 0;
        // zig-audit: acknowledge ptr_cast
        // reason: WriteFile borrows count bytes from this already-bounded live input slice and retains no pointer after the synchronous call.
        if (!WriteFile(handle, @ptrCast(bytes.ptr), count, &written, null).toBool()) {
            return switch (windows.GetLastError()) {
                .BROKEN_PIPE, .NO_DATA, .PIPE_NOT_CONNECTED => error.ChildClosed,
                .OPERATION_ABORTED => error.Interrupted,
                else => error.WriteFailed,
            };
        }
        if (written == 0) return error.WouldBlock;
        std.debug.assert(written <= count);
        return written;
    }

    /// Reads one available ConPTY output chunk without waiting for future bytes.
    pub fn read(self: *Self, buffer: []u8) ReadError!usize {
        const output = self.output orelse return error.NotStarted;
        return output.read(buffer);
    }

    /// Resizes the ConPTY cell geometry.
    pub fn resize(self: *Self, cols: u16, rows: u16) ResizeError!void {
        return self.resizeWithPixels(cols, rows, 0, 0);
    }

    /// Resizes cell geometry while retaining pixel facts in canonical VT only.
    pub fn resizeWithPixels(
        self: *Self,
        cols: u16,
        rows: u16,
        pixel_width: u16,
        pixel_height: u16,
    ) ResizeError!void {
        if ((pixel_width == 0) != (pixel_height == 0) or
            cols == 0 or rows == 0 or
            cols > std.math.maxInt(i16) or rows > std.math.maxInt(i16))
            return error.InvalidDimensions;
        const pseudo = self.pseudo_console orelse return error.NotStarted;
        if (!hresultSucceeded(ResizePseudoConsole(
            pseudo,
            .{ .X = @intCast(cols), .Y = @intCast(rows) },
        ))) return error.ResizeFailed;
        self.last_cols = cols;
        self.last_rows = rows;
    }

    /// Windows ConPTY owns console control processing; no POSIX termios interception applies.
    pub fn handleTermiosSignal(self: *Self, byte: u8) TermiosSignalError!bool {
        if (!self.started) return error.NotStarted;
        std.mem.doNotOptimizeAway(byte);
        return false;
    }

    /// Delivers the closest ConPTY-native equivalent of the requested child control.
    pub fn signal(self: *Self, requested: Signal) SignalResult {
        if (!self.started) return .target_missing;
        const process = self.process orelse return .target_missing;
        return switch (requested) {
            .interrupt => interrupt: {
                const accepted = self.write(&.{0x03}) catch break :interrupt .native_signal_failed;
                break :interrupt if (accepted == 1) .delivered else .native_signal_failed;
            },
            .resize_notify => .delivered,
            .hangup, .terminate, .kill => if (TerminateProcess(process, @backingInt(requested)).toBool())
                .delivered
            else
                .native_signal_failed,
        };
    }
};

fn launchPath(allocator: std.mem.Allocator, path: []const u8) InitError![:0]u16 {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidArgument;
    if (path.len > command_line_max_bytes) return error.ArgumentByteLimit;
    const units = std.unicode.calcWtf16LeLen(path) catch return error.InvalidArgument;
    if (units > command_line_max_units) return error.ArgumentByteLimit;
    return std.unicode.wtf8ToWtf16LeAllocZ(allocator, path) catch |failure| switch (failure) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidWtf8 => error.InvalidArgument,
    };
}

/// Windows parses argv[0] separately. All later arguments use the
/// conventional Windows CRT quoted-argument grammar.
fn encodeCommandLine(
    allocator: std.mem.Allocator,
    executable: []const u8,
    arguments: []const []const u8,
) InitError![:0]u16 {
    if (executable.len == 0 or std.mem.indexOfAny(u8, executable, "\x00\"") != null)
        return error.InvalidArgument;
    if (arguments.len >= argument_max_entries) return error.ArgumentCountLimit;
    if (executable.len > command_line_max_bytes - 2) return error.ArgumentByteLimit;

    var bytes = try std.ArrayList(u8).initCapacity(allocator, executable.len + 2);
    defer bytes.deinit(allocator);
    bytes.appendAssumeCapacity('"');
    bytes.appendSliceAssumeCapacity(executable);
    bytes.appendAssumeCapacity('"');
    for (arguments) |argument| {
        const count = try quotedArgumentBytes(argument);
        if (count > command_line_max_bytes - bytes.items.len) return error.ArgumentByteLimit;
        try bytes.ensureUnusedCapacity(allocator, count);
        const before = bytes.items.len;
        appendQuotedArgument(&bytes, argument);
        std.debug.assert(bytes.items.len - before == count);
    }
    const units = std.unicode.calcWtf16LeLen(bytes.items) catch return error.InvalidArgument;
    if (units > command_line_max_units) return error.ArgumentByteLimit;
    return std.unicode.wtf8ToWtf16LeAllocZ(allocator, bytes.items) catch |failure| switch (failure) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidWtf8 => error.InvalidArgument,
    };
}

fn quotedArgumentBytes(argument: []const u8) InitError!usize {
    if (argument.len > command_line_max_bytes - 3) return error.ArgumentByteLimit;
    if (std.mem.indexOfScalar(u8, argument, 0) != null) return error.InvalidArgument;
    if (!requiresQuotes(argument)) return argument.len + 1;
    // The original bytes, one separator and two enclosing quotes.
    var count = argument.len + 3;
    var slashes: usize = 0;
    for (argument) |byte| {
        if (byte == '\\') {
            slashes += 1;
            continue;
        }
        if (byte == '"') count += slashes + 1;
        slashes = 0;
    }
    return count + slashes;
}

fn appendQuotedArgument(bytes: *std.ArrayList(u8), argument: []const u8) void {
    if (!requiresQuotes(argument)) {
        bytes.appendAssumeCapacity(' ');
        bytes.appendSliceAssumeCapacity(argument);
        return;
    }
    bytes.appendSliceAssumeCapacity(" \"");
    var slashes: usize = 0;
    for (argument) |byte| {
        if (byte == '\\') {
            slashes += 1;
            continue;
        }
        const count = if (byte == '"') slashes * 2 + 1 else slashes;
        @memset(bytes.addManyAsSliceAssumeCapacity(count), '\\');
        bytes.appendAssumeCapacity(byte);
        slashes = 0;
    }
    @memset(bytes.addManyAsSliceAssumeCapacity(slashes * 2), '\\');
    bytes.appendAssumeCapacity('"');
}

fn requiresQuotes(argument: []const u8) bool {
    for (argument) |byte| if (byte <= ' ' or byte == '"') return true;
    return argument.len == 0;
}

fn retireProcess(process: windows.HANDLE) void {
    switch (WaitForSingleObject(process, 0)) {
        wait_object_0 => {},
        wait_timeout => {
            // zig-audit: acknowledge discard
            // reason: A concurrent natural exit may race termination. The bounded process wait below proves retirement.
            _ = TerminateProcess(process, 1);
        },
        // zig-audit: acknowledge panic
        // reason: The process handle is exclusively owned and must remain waitable through retirement.
        else => @panic("ConPTY process observation failed during teardown"),
    }
    if (WaitForSingleObject(process, stop_wait_ms) != wait_object_0)
        // zig-audit: acknowledge panic
        // reason: Teardown cannot return while the child leader is still live.
        @panic("ConPTY child did not stop within cleanup bound");
    closeHandle(process);
}

fn validateEnvironmentValue(value: []const u8) error{InvalidEnvironment}!void {
    if (value.len == 0 or std.mem.indexOfAny(u8, value, "=\x00") != null)
        return error.InvalidEnvironment;
}

fn validateEnvironmentMap(map: *const std.process.Environ.Map) InitError!void {
    if (map.count() > environment_max_entries) return error.EnvironmentCountLimit;
    const limit = environment_max_bytes / @sizeOf(u16);
    var units: usize = 1;
    var entries = map.iterator();
    while (entries.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (!std.process.Environ.Map.validateKeyForPut(key) or std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidEnvironment;
        if (key.len > limit * 3 or value.len > limit * 3) return error.EnvironmentByteLimit;
        const key_units = std.unicode.calcWtf16LeLen(key) catch return error.InvalidEnvironment;
        const value_units = std.unicode.calcWtf16LeLen(value) catch return error.InvalidEnvironment;
        const needed = key_units + value_units + 2;
        if (needed > limit - units) return error.EnvironmentByteLimit;
        units += needed;
    }
}

fn hresultSucceeded(result: HRESULT) bool {
    return result >= 0;
}

fn configureNonblockingPipe(handle: windows.HANDLE) error{MasterConfigureFailed}!void {
    var mode: u32 = pipe_nowait;
    if (!SetNamedPipeHandleState(handle, &mode, null, null).toBool())
        return error.MasterConfigureFailed;
}

fn closeHandle(handle: windows.HANDLE) void {
    windows.CloseHandle(handle);
}

fn emptyStartupInfo() windows.STARTUPINFOW {
    return .{
        .cb = @sizeOf(windows.STARTUPINFOW),
        .lpReserved = null,
        .lpDesktop = null,
        .lpTitle = null,
        .dwX = 0,
        .dwY = 0,
        .dwXSize = 0,
        .dwYSize = 0,
        .dwXCountChars = 0,
        .dwYCountChars = 0,
        .dwFillAttribute = 0,
        // Prevent CreateProcess from duplicating redirected parent std handles
        // into the hosted console child. Null handles plus USESTDHANDLES leave
        // standard-stream establishment to the attached pseudoconsole.
        .dwFlags = windows.STARTF_USESTDHANDLES,
        .wShowWindow = 0,
        .cbReserved2 = 0,
        .lpReserved2 = null,
        .hStdInput = null,
        .hStdOutput = null,
        .hStdError = null,
    };
}

test "Windows PTY rejects malformed child environment values before native access" {
    try std.testing.expectError(
        error.InvalidEnvironment,
        Owned.init(
            std.testing.allocator,
            std.testing.environ,
            "C:\\Windows\\System32\\cmd.exe",
            null,
            null,
            .{ .term = "xterm=bad", .colorterm = null },
        ),
    );
}

test "Windows direct launch preserves literal arguments and the executable path" {
    const executable = "C:\\Program Files\\Howl\\child.exe";
    const arguments = [_][]const u8{
        "plain",            "", "two words", "tab\tspace", "a\"b", "C:\\ends with slash\\",
        "\\\"quoted",
        "λ日本",
        "%PATH% & | < > ^",
    };
    const line = try encodeCommandLine(std.testing.allocator, executable, &arguments);
    defer std.testing.allocator.free(line);
    var parsed = try std.process.Args.Iterator.initAllocator(.{ .vector = line }, std.testing.allocator);
    defer parsed.deinit();
    try std.testing.expectEqualStrings(executable, parsed.next().?);
    for (arguments) |argument| try std.testing.expectEqualStrings(argument, parsed.next().?);
    try std.testing.expect(parsed.next() == null);
}

test "Windows direct launch refuses malformed and oversized command lines" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidArgument, encodeCommandLine(allocator, "", &.{}));
    try std.testing.expectError(error.InvalidArgument, encodeCommandLine(allocator, "child.exe", &.{"bad\x00arg"}));
    try std.testing.expectError(error.InvalidArgument, encodeCommandLine(allocator, "bad\"path.exe", &.{}));
    const many: [argument_max_entries][]const u8 = @splat("arg");
    try std.testing.expectError(error.ArgumentCountLimit, encodeCommandLine(allocator, "child.exe", &many));
    var large: [command_line_max_units]u8 = @splat('x');
    const overhead = "\"child.exe\" ".len;
    const exact = try encodeCommandLine(allocator, "child.exe", &.{large[0 .. large.len - overhead]});
    defer allocator.free(exact);
    try std.testing.expectEqual(command_line_max_units, exact.len);
    try std.testing.expectError(error.ArgumentByteLimit, encodeCommandLine(allocator, "child.exe", &.{large[0 .. large.len - overhead + 1]}));
}

test "Windows explicit environment rejects embedded NUL before native launch" {
    const allocator = std.testing.allocator;
    var map = std.process.Environ.Map.init(allocator);
    defer map.deinit();
    try map.put("HOWL_TEST", "first\x00SECOND=bad");
    try std.testing.expectError(error.InvalidEnvironment, Owned.initProgramMap(allocator, &map, "cmd.exe", &.{}, null, .{
        .term = "xterm-256color",
        .colorterm = null,
    }));
}

test "Windows output completion preserves exact bytes, quiet readiness, EOF, and cancellation" {
    const allocator = std.testing.allocator;
    const pair = try Output.open(allocator);
    var writer_open = true;
    defer if (writer_open) closeHandle(pair.writer);
    const output = pair.output;
    defer output.destroy(allocator);
    output.arm();

    var sent: [read_buffer_bytes]u8 = undefined;
    var received: [257]u8 = undefined;
    for (0..64) |round| {
        try std.testing.expectEqual(wait_timeout, WaitForSingleObject(output.event, 0));
        try std.testing.expectEqual(OutputReadiness.pending, try output.readiness());
        try std.testing.expectError(error.WouldBlock, output.read(&received));
        for (&sent, 0..) |*byte, index| byte.* = @truncate(index * 31 + round * 17);
        var written: u32 = 0;
        try std.testing.expect(WriteFile(pair.writer, &sent, sent.len, &written, null).toBool());
        try std.testing.expectEqual(sent.len, written);
        var offset: usize = 0;
        while (offset < sent.len) {
            try std.testing.expectEqual(wait_object_0, WaitForSingleObject(output.event, stop_wait_ms));
            try std.testing.expectEqual(OutputReadiness.readable, try output.readiness());
            const count = try output.read(received[0..@min(received.len, sent.len - offset)]);
            try std.testing.expect(count > 0);
            try std.testing.expectEqualSlices(u8, sent[offset..][0..count], received[0..count]);
            offset += count;
        }
    }
    try std.testing.expectEqual(wait_timeout, WaitForSingleObject(output.event, 0));
    closeHandle(pair.writer);
    writer_open = false;
    try std.testing.expectEqual(wait_object_0, WaitForSingleObject(output.event, stop_wait_ms));
    try std.testing.expectEqual(OutputReadiness.closed, try output.readiness());
    try std.testing.expectError(error.EndOfStream, output.read(&received));
    try std.testing.expectEqual(wait_object_0, WaitForSingleObject(output.event, 0));
    try std.testing.expectError(error.EndOfStream, output.read(&received));

    const cancel_pair = try Output.open(allocator);
    defer closeHandle(cancel_pair.writer);
    const cancelled = cancel_pair.output;
    defer cancelled.destroy(allocator);
    cancelled.arm();
    try std.testing.expectEqual(wait_timeout, WaitForSingleObject(cancelled.event, 0));
    try std.testing.expectError(error.WouldBlock, cancelled.read(&received));
    // Its peer remains open while destroy cancels and joins the pending read.
}
