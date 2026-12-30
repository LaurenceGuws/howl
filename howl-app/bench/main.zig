//! Owns bounded terminal races; Snowman owns the display and TUI Zoo owns the workload.
const std = @import("std");
const cli = @import("cli");
const process = @import("process");
const workload = @import("workload.zig");
const live = @import("live.zig");
const Track = workload.Track;
const Producer = workload.Producer;
const metrics = @import("metrics.zig");
const Sample = metrics.Sample;
const linux = std.os.linux;
const Io = std.Io;
const Allocator = std.mem.Allocator;
var interrupted: std.atomic.Value(bool) = .init(false);
const retirement_ms = 5000;

fn stop(_: linux.SIG) callconv(.c) void {
    interrupted.store(true, .release);
}

fn checkInterrupted() !void {
    if (interrupted.load(.acquire)) return error.Interrupted;
}

const Horse = @import("horse.zig").Horse;

const Action = enum { doctor, plan, probe, calibrate, run, race, sweep, runner };
const G = cli.Grammar(Action);
const display_options = [_]cli.Option{
    .{ .name = "width", .description = "Physical output width (default 1920)", .kind = .unsigned },
    .{ .name = "height", .description = "Physical output height (default 1080)", .kind = .unsigned },
    .{ .name = "refresh-mhz", .description = "Output refresh in millihertz (default 60000)", .kind = .unsigned },
    .{ .name = "settle-ms", .description = "Window settling interval (default 750)", .kind = .unsigned },
    .{ .name = "render-node", .description = "Private Snowman render node", .kind = .text },
    .{ .name = "config-root", .description = "Absolute override of the calibrated config pack", .kind = .text },
    .{ .name = "howl-bin", .description = "Absolute Howl candidate used across a cohort", .kind = .text },
    .{ .name = "workspace", .description = "Explicitly armed physical Snowman workspace", .kind = .unsigned },
    .{ .name = "agent", .description = "Accepted control agent for the physical workspace", .kind = .text },
    .{ .name = "socket", .description = "Exact physical Snowman command socket", .kind = .text },
    .{ .name = "incarnation", .description = "Exact physical Snowman session incarnation", .kind = .text },
    .{ .name = "monitor", .description = "Expected physical connector name", .kind = .text },
};
const track_options = display_options ++ [_]cli.Option{
    .{ .name = "cols", .description = "Workload columns (default 60)", .kind = .unsigned },
    .{ .name = "rows", .description = "Workload rows (default 16)", .kind = .unsigned },
    .{ .name = "fps", .description = "Producer cadence (default 60)", .kind = .unsigned },
    .{ .name = "frames", .description = "Finite frame count (default 120)", .kind = .unsigned },
    .{ .name = "duration-ms", .description = "Time-bounded workload (up to 60000 ms)", .kind = .unsigned },
    .{ .name = "dose", .description = "Writes per frame (default 128; repeat for a race matrix)", .kind = .unsigned, .max_occurrences = 12 },
    .{ .name = "seed", .description = "Deterministic producer seed", .kind = .unsigned },
    .{ .name = "workload", .description = "Producer workload", .kind = .text, .choices = cli.enumChoices(workload.Workload) },
    .{ .name = "glyph-set", .description = "Cells glyph set", .kind = .text, .choices = cli.enumChoices(workload.GlyphSet) },
    .{ .name = "unicode-case", .description = "Unicode corpus", .kind = .text, .choices = cli.enumChoices(workload.UnicodeCase) },
    .{ .name = "pattern", .description = "Unicode slot order", .kind = .text, .choices = cli.enumChoices(workload.Pattern) },
    .{ .name = "foreground", .description = "Vary Unicode foreground colors" },
    .{ .name = "background", .description = "Vary indexed backgrounds" },
    .{ .name = "synchronized-output", .description = "Bracket each semantic frame with synchronized output" },
    .{ .name = "sample-ms", .description = "Resource sample interval (50..1000, default 100)", .kind = .unsigned },
    .{ .name = "exact-grid", .description = "Require the complete PTY grid to match the workload" },
};
const binary_option = [_]cli.Option{.{ .name = "binary", .description = "Override the horse executable with an absolute path", .kind = .text }};
const repeats_option = [_]cli.Option{.{ .name = "repeats", .description = "Alternate execution order (1..5)", .kind = .unsigned }};
const run_options = track_options ++ binary_option;
const race_options = track_options ++ repeats_option;
const sweep_options = run_options ++ repeats_option;
const probe_options = display_options ++ binary_option;
const horse_arg: cli.Argument = .{ .name = "HORSE", .description = "Terminal emulator", .choices = cli.enumChoices(Horse) };
const horses_arg: cli.Argument = .{ .name = "HORSE", .description = "Terminal emulators", .choices = cli.enumChoices(Horse), .min = 1, .max = 11 };
const evidence_arg: cli.Argument = .{ .name = "EVIDENCE", .description = "New absolute evidence directory" };
const zoo_arg: cli.Argument = .{ .name = "TUI_ZOO", .description = "Absolute producer executable" };
const grammar: G.Command = .{
    .name = "howl-bench",
    .description = "Terminal racing track",
    .version_options = &.{},
    .children = &.{
        .{ .name = "doctor", .description = "Inventory installed horses and private track support", .action = .doctor, .options = &.{.{ .name = "tui-zoo", .description = "Verify a producer executable and its build receipt", .kind = .text }} },
        .{ .name = "plan", .description = "Print the deterministic race matrix without launching", .action = .plan, .arguments = &.{horses_arg}, .options = &race_options },
        .{ .name = "probe", .description = "Measure one mapped horse's complete PTY geometry", .action = .probe, .arguments = &.{ horse_arg, evidence_arg }, .options = &probe_options },
        .{ .name = "calibrate", .description = "Measure common PTY geometry across horses", .action = .calibrate, .arguments = &.{ evidence_arg, horses_arg }, .options = &display_options },
        .{ .name = "run", .description = "Run one fresh workload trial", .action = .run, .arguments = &.{ horse_arg, evidence_arg, zoo_arg }, .options = &run_options },
        .{ .name = "race", .description = "Run fresh horses and doses in alternating order", .action = .race, .arguments = &.{ evidence_arg, zoo_arg, horses_arg }, .options = &race_options },
        .{ .name = "sweep", .description = "Run one horse through a bounded dose series", .action = .sweep, .arguments = &.{ horse_arg, evidence_arg, zoo_arg }, .options = &sweep_options },
        .{ .name = "runner", .description = "Terminal-side workload entrypoint", .action = .runner, .arguments = &.{
            evidence_arg,
            .{ .name = "TUI_ZOO", .description = "Producer executable; omitted for a geometry probe", .min = 0 },
        } },
    },
};

fn parseTrack(call: G.Invocation) !Track {
    var value: Track = .{};
    inline for (.{ "width", "height", "cols", "rows", "fps", "dose", "seed" }) |field| {
        if (call.option(field)) |option| @field(value, field) = std.math.cast(@TypeOf(@field(value, field)), option.unsigned) orelse return error.TrackLimit;
    }
    if (call.option("frames")) |option| value.frames = std.math.cast(u32, option.unsigned) orelse return error.TrackLimit;
    if (call.option("duration-ms")) |option| {
        if (call.option("frames") != null) return error.TrackLimit;
        value.frames = null;
        value.duration_ms = std.math.cast(u32, option.unsigned) orelse return error.TrackLimit;
    }
    inline for (.{ .{ "sample-ms", "sample_ms" }, .{ "settle-ms", "settle_ms" }, .{ "refresh-mhz", "refresh_mhz" } }) |pair| {
        if (call.option(pair[0])) |option| @field(value, pair[1]) = std.math.cast(u32, option.unsigned) orelse return error.TrackLimit;
    }
    if (call.option("workload")) |option| value.workload = option.asEnum(workload.Workload).?;
    if (call.option("glyph-set")) |option| value.glyph_set = option.asEnum(workload.GlyphSet).?;
    if (call.option("unicode-case")) |option| value.unicode_case = option.asEnum(workload.UnicodeCase).?;
    if (call.option("pattern")) |option| value.pattern = option.asEnum(workload.Pattern).?;
    value.background = call.option("background") != null;
    value.foreground = call.option("foreground") != null;
    value.synchronized_output = call.option("synchronized-output") != null;
    value.exact_grid = call.option("exact-grid") != null;
    if (call.option("render-node")) |node| value.render_node = node.text;
    if (call.option("config-root")) |root| value.config_root = root.text;
    if (call.option("workspace")) |workspace| {
        value.physical = .{
            .workspace = workspace.unsigned,
            .agent = (call.option("agent") orelse return error.PhysicalScopeRequired).text,
            .socket = (call.option("socket") orelse return error.PhysicalScopeRequired).text,
            .incarnation = (call.option("incarnation") orelse return error.PhysicalScopeRequired).text,
            .monitor = (call.option("monitor") orelse return error.PhysicalScopeRequired).text,
        };
    } else {
        for ([_][]const u8{ "agent", "socket", "incarnation", "monitor" }) |name| if (call.option(name) != null) return error.PhysicalScopeRequired;
    }
    try value.validate();
    return value;
}

const Geometry = struct { cols: u16, rows: u16 };
const Attachment = struct { wayland_display: []const u8, bus_address: []const u8, compositor_pid: i32 };
const Result = struct {
    schema: []const u8 = "howl-app-bench/v2",
    horse: Horse,
    executable: []const u8,
    track: Track,
    geometry: Geometry,
    startup_ms: i64,
    clock_ticks_per_second: usize,
    process_scope: []const u8 = "terminal-root",
    executable_sha256: [64]u8,
    producer_sha256: [64]u8,
    pid: i32,
    idle: Sample,
    active: []const Sample,
    loaded: Sample,
    gpu_framebuffer_mib: ?u64,
    active_cpu_core_percent: ?f64,
    resources: metrics.Summary,
    producer: Producer,
};

fn path(a: Allocator, root: []const u8, name: []const u8) ![]const u8 {
    return std.fs.path.join(a, &.{ root, name });
}

fn exists(io: Io, name: []const u8) bool {
    Io.Dir.cwd().access(io, name, .{}) catch return false;
    return true;
}

// zig-audit: acknowledge anytype
// reason: Each call writes a statically typed benchmark receipt.
fn writeJson(init: std.process.Init, name: []const u8, value: anytype) !void {
    const bytes = try std.json.Stringify.valueAlloc(init.arena.allocator(), value, .{});
    const temporary = try std.fmt.allocPrint(init.arena.allocator(), "{s}.new", .{name});
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = temporary, .data = bytes });
    try Io.Dir.renameAbsolute(temporary, name, init.io);
}

fn readJson(init: std.process.Init, comptime T: type, name: []const u8) !T {
    const a = init.arena.allocator();
    const bytes = try Io.Dir.cwd().readFileAlloc(init.io, name, a, .limited(64 * 1024));
    return (try std.json.parseFromSlice(T, a, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always })).value;
}

fn waitFile(io: Io, name: []const u8, iterations: u32) !void {
    for (0..iterations) |_| {
        try checkInterrupted();
        if (exists(io, name)) return;
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    return error.Deadline;
}

fn executable(init: std.process.Init, name: []const u8) !?[]const u8 {
    const a = init.arena.allocator();
    var dirs = std.mem.splitScalar(u8, init.environ_map.get("PATH") orelse "", ':');
    while (dirs.next()) |dir| {
        if (!std.fs.path.isAbsolute(dir)) continue;
        const candidate = try path(a, dir, name);
        Io.Dir.cwd().access(init.io, candidate, .{ .execute = true }) catch continue;
        return try Io.Dir.cwd().realPathFileAlloc(init.io, candidate, a);
    }
    return null;
}

fn version(init: std.process.Init, binary: []const u8, argument: []const u8) !?[]const u8 {
    const a = init.arena.allocator();
    var result = try process.runBounded(a, init.io, &.{ binary, argument }, "/", null, .fromSeconds(3), null, .{ .stdout = 16384, .stderr = 16384 });
    defer result.deinit(a);
    if (result.timed_out or result.truncated or result.term == null) return null;
    if (!result.term.?.success() and !std.mem.eql(u8, argument, "-v")) return null;
    const output = if (result.stdout.len != 0) result.stdout else result.stderr;
    var lines = std.mem.tokenizeScalar(u8, output, '\n');
    return if (lines.next()) |line| try a.dupe(u8, line) else null;
}

fn doctor(init: std.process.Init, zoo: ?[]const u8) !void {
    const snowman = (try executable(init, "snowman")) orelse return error.SnowmanUnavailable;
    if (zoo) |binary| {
        if (!std.fs.path.isAbsolute(binary)) return error.InvalidPath;
        const producer = try producerBuild(init, binary);
        try printJson(init, .{ .tui_zoo = binary, .sha256 = try digest(init.io, binary), .build = producer, .snowman = snowman });
    }
    for (std.enums.values(Horse)) |horse| {
        const binary = try executable(init, horse.executable());
        const identity = if (binary) |name| version(init, name, horse.versionArgument()) catch null else null;
        try printJson(init, .{ .horse = horse, .executable = binary, .private_wayland = !horse.x11Only(), .private_x11 = horse.x11Only(), .version = identity, .config_sha256 = horse.configDigest() });
    }
}

fn ready(child: *const process.Child, timeout_ms: i32) !bool {
    var polls = [_]linux.pollfd{.{ .fd = child.handle orelse return error.ChildRetired, .events = linux.POLL.IN, .revents = 0 }};
    const result = linux.poll(&polls, polls.len, timeout_ms);
    if (linux.errno(result) != .SUCCESS) return error.ChildPoll;
    return result != 0;
}

fn retire(io: Io, child: *process.Child) !?std.process.Child.Term {
    if (child.handle == null) return null;
    if (!try ready(child, 0)) {
        try child.signal(.TERM);
        if (!try ready(child, retirement_ms)) {
            const term = try child.kill(io);
            std.log.err("forced child retirement: {f}", .{term});
            return error.ChildTimeout;
        }
    }
    return try child.wait(io);
}

fn cancelChild(io: Io, child: *process.Child) void {
    const term = retire(io, child) catch |err| {
        std.log.err("child {d} cleanup: {t}", .{ child.pid, err });
        return;
    };
    if (term) |value| std.log.info("child {d} retired: {f}", .{ child.pid, value });
}

fn retireDisplay(io: Io, child: *process.Child) !void {
    const term = (try retire(io, child)) orelse return error.ChildRetired;
    if (!term.success()) return error.ChildFailed;
}

fn waitRunner(io: Io, child: *const process.Child, target: []const u8, failure: []const u8, iterations: u32) !void {
    for (0..iterations) |_| {
        try checkInterrupted();
        if (exists(io, failure)) return error.RunnerFailed;
        if (exists(io, target)) return;
        if (try ready(child, 0)) return error.HorseExited;
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    return error.Deadline;
}

fn digest(io: Io, name: []const u8) ![64]u8 {
    const file = try Io.Dir.cwd().openFile(io, name, .{});
    defer file.close(io);
    var stream = file.readerStreaming(io, &.{});
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    for (0..8192) |_| {
        const len = try stream.interface.readSliceShort(&buffer);
        hash.update(buffer[0..len]);
        if (len < buffer.len) return std.fmt.bytesToHex(hash.finalResult(), .lower);
    }
    return error.ExecutableTooLarge;
}

const ProducerBuild = struct {
    type: []const u8,
    zig_version: []const u8,
    optimize: []const u8,
    zig_backend: []const u8,
};

fn producerBuild(init: std.process.Init, binary: []const u8) !ProducerBuild {
    const a = init.arena.allocator();
    var result = try process.runBounded(a, init.io, &.{ binary, "build-info" }, "/", null, .fromSeconds(3), null, .{});
    defer result.deinit(a);
    if (result.timed_out or result.truncated or result.term == null or !result.term.?.success()) return error.ProducerIdentity;
    const parsed = try std.json.parseFromSlice(ProducerBuild, a, result.stderr, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
    if (!std.mem.eql(u8, parsed.value.type, "tui_zoo.build/v1")) return error.ProducerIdentity;
    return parsed.value;
}

const Diagnostic = struct {
    stdout: []u8,
    stderr: []u8,
    success: bool,
    timed_out: bool,
    truncated: bool,
};

fn diagnostic(init: std.process.Init, name: []const u8, args: []const []const u8) !?Diagnostic {
    const a = init.arena.allocator();
    const binary = (try executable(init, name)) orelse return null;
    const argv = try std.mem.concat(a, []const u8, &.{ &.{binary}, args });
    const result = try process.runBounded(a, init.io, argv, "/", null, .fromSeconds(4), null, .{ .stdout = 65536, .stderr = 16384 });
    return .{ .stdout = result.stdout, .stderr = result.stderr, .success = if (result.term) |term| term.success() else false, .timed_out = result.timed_out, .truncated = result.truncated };
}

const Governor = struct { cpu: u32, name: []const u8 };

fn compareGovernor(_: void, a: Governor, b: Governor) bool {
    return a.cpu < b.cpu;
}

fn governors(init: std.process.Init) ![]Governor {
    const a = init.arena.allocator();
    const io = init.io;
    var dir = try Io.Dir.cwd().openDir(io, "/sys/devices/system/cpu", .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    var rows: std.ArrayList(Governor) = .empty;
    var buffer: [128]u8 = undefined;
    var name: [128]u8 = undefined;
    for (0..4096) |_| {
        const entry = (try iterator.next(io)) orelse break;
        if (!std.mem.startsWith(u8, entry.name, "cpu")) continue;
        const cpu = std.fmt.parseInt(u32, entry.name[3..], 10) catch continue;
        const filename = try std.fmt.bufPrint(&name, "/sys/devices/system/cpu/cpu{d}/cpufreq/scaling_governor", .{cpu});
        const value = metrics.readProc(io, filename, &buffer) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        try rows.append(a, .{ .cpu = cpu, .name = try a.dupe(u8, std.mem.trimEnd(u8, value, "\n")) });
    } else return error.CpuInventoryLimit;
    std.mem.sortUnstable(Governor, rows.items, {}, compareGovernor);
    return rows.toOwnedSlice(a);
}

fn recordMetadata(init: std.process.Init, evidence: []const u8, horse: Horse, binary: []const u8, snowman: []const u8, zoo: ?[]const u8) !?[64]u8 {
    const a = init.arena.allocator();
    const io = init.io;
    const config_name = try path(a, evidence, "horse-config");
    var buffer: [8192]u8 = undefined;
    const kernel = try a.dupe(u8, std.mem.trimEnd(u8, try metrics.readProc(io, "/proc/sys/kernel/osrelease", &buffer), "\n"));
    const load = try a.dupe(u8, std.mem.trimEnd(u8, try metrics.readProc(io, "/proc/loadavg", &buffer), "\n"));
    const producer_hash = if (zoo) |name| try digest(io, name) else null;
    try writeJson(init, try path(a, evidence, "metadata.json"), .{
        .horse = horse,
        .version = version(init, binary, horse.versionArgument()) catch null,
        .snowman_version = version(init, snowman, "--version") catch null,
        .benchmark_zig = @import("builtin").zig_version_string,
        .benchmark_optimize = @tagName(@import("builtin").optimize),
        .benchmark_sha256 = try digest(io, "/proc/self/exe"),
        .kernel = kernel,
        .architecture = @tagName(@import("builtin").cpu.arch),
        .loadavg = load,
        .logical_cpus = std.Thread.getCpuCount() catch null,
        .config_sha256 = if (exists(io, config_name)) try digest(io, config_name) else null,
        .producer_build = if (zoo) |name| try producerBuild(init, name) else null,
        .producer_sha256 = producer_hash,
        .cpu_governors = try governors(init),
        .cpu_topology = try diagnostic(init, "lscpu", &.{"-J"}),
    });
    return producer_hash;
}

fn gpuMemory(init: std.process.Init, pid: i32, evidence: []const u8) !?u64 {
    const a = init.arena.allocator();
    const smi = (try executable(init, "nvidia-smi")) orelse return null;
    var result = try process.runBounded(a, init.io, &.{ smi, "pmon", "-s", "m", "-c", "1" }, evidence, null, .fromSeconds(4), null, .{});
    defer result.deinit(a);
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = try path(a, evidence, "gpu-pmon.txt"), .data = result.stdout });
    if (result.timed_out or result.truncated or result.term == null or !result.term.?.success()) return null;
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    var total: ?u64 = null;
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const gpu = fields.next() orelse continue;
        if (gpu[0] == '#') continue;
        const number = std.fmt.parseInt(i32, fields.next() orelse continue, 10) catch continue;
        if (number != pid) continue;
        // zig-audit: acknowledge discard
        // reason: pmon's C/G type is separate from framebuffer memory.
        _ = fields.next() orelse continue;
        const mib = std.fmt.parseInt(u64, fields.next() orelse continue, 10) catch continue;
        total = (total orelse 0) + mib;
    }
    return total;
}

fn runner(init: std.process.Init, evidence: []const u8, zoo: ?[]const u8) !void {
    const failure = try path(init.arena.allocator(), evidence, "runner-failure.json");
    runWorkload(init, evidence, zoo) catch |err| {
        writeJson(init, failure, .{ .schema = "howl-app-bench/runner-failure-v1", .error_name = @errorName(err) }) catch |write_err| std.log.err("runner failure receipt: {t}", .{write_err});
        return err;
    };
}

fn runWorkload(init: std.process.Init, evidence: []const u8, zoo: ?[]const u8) !void {
    const a = init.arena.allocator();
    const track = try readJson(init, Track, try path(a, evidence, "workload.json"));
    try track.validate();
    const required: Geometry = if (zoo == null) .{ .cols = 1, .rows = 1 } else .{ .cols = track.cols, .rows = track.rows };
    var size: std.posix.winsize = undefined;
    for (0..100) |_| {
        try checkInterrupted();
        if (linux.errno(linux.ioctl(0, linux.T.IOCGWINSZ, @intFromPtr(&size))) == .SUCCESS and size.col >= required.cols and size.row >= required.rows) break;
        try init.io.sleep(.fromMilliseconds(50), .awake);
    } else return error.GeometryUnavailable;
    try writeJson(init, try path(a, evidence, "ready.json"), Geometry{ .cols = size.col, .rows = size.row });
    try waitFile(init.io, try path(a, evidence, "go"), (track.settle_ms + 10000) / 50);
    if (linux.errno(linux.ioctl(0, linux.T.IOCGWINSZ, @intFromPtr(&size))) != .SUCCESS or size.col < required.cols or size.row < required.rows) return error.GeometryUnavailable;
    if (zoo != null and track.exact_grid and (size.col != track.cols or size.row != track.rows)) return error.GridMismatch;
    try writeJson(init, try path(a, evidence, "geometry.json"), Geometry{ .cols = size.col, .rows = size.row });
    if (zoo) |binary| {
        const stderr = try Io.Dir.cwd().createFile(init.io, try path(a, evidence, "producer.json"), .{ .exclusive = true });
        defer stderr.close(init.io);
        const argv = try track.arguments(a, binary);
        try writeJson(init, try path(a, evidence, "producer-argv.json"), argv);
        var producer = try process.Child.spawn(init.io, .{ .argv = argv, .stderr = .{ .file = stderr } });
        errdefer cancelChild(init.io, &producer);
        if (!try ready(&producer, @intCast(track.deadlineMs()))) return error.ProducerTimeout;
        if (!(try producer.wait(init.io)).success()) return error.ProducerFailed;
    }
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = try path(a, evidence, "done"), .data = "" });
    try waitFile(init.io, try path(a, evidence, "release"), (track.settle_ms + 20000) / 50);
}

fn configure(init: std.process.Init, horse: Horse, evidence: []const u8, runtime: []const u8, config_root: ?[]const u8) ![]const []const u8 {
    const a = init.arena.allocator();
    const config = horse.configuration() orelse return &.{};
    const bytes = if (config_root) |root| try Io.Dir.cwd().readFileAlloc(init.io, try path(a, root, config.name), a, .limited(64 * 1024)) else config.bytes;
    const config_name = try path(a, evidence, "horse-config");
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = config_name, .data = bytes });
    if (config.option) |option| return a.dupe([]const u8, &.{ option, config_name });
    const directory = try path(a, runtime, "config/howl");
    try Io.Dir.cwd().createDirPath(init.io, directory);
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = try path(a, directory, "app.json"), .data = bytes });
    return &.{};
}

const Trial = struct { horse: Horse, dose: u32, repetition: u32, binary: ?[]const u8 };

fn overrideBinary(call: G.Invocation, horse: Horse) !?[]const u8 {
    const exact = if (call.option("binary")) |value| value.text else null;
    const howl = if (horse == .howl) (if (call.option("howl-bin")) |value| value.text else null) else null;
    if (exact != null and howl != null) return error.BinaryConflict;
    const binary = exact orelse howl orelse return null;
    if (!std.fs.path.isAbsolute(binary)) return error.InvalidPath;
    return binary;
}
const Plan = struct {
    schema: []const u8 = "howl-app-bench/plan-v1",
    track: Track,
    trials: []const Trial,
    multidose: bool,

    fn make(a: Allocator, call: G.Invocation) !Plan {
        const track = try parseTrack(call);
        const sweep = call.action == .sweep;
        const repeats = if (call.option("repeats")) |value| value.unsigned else @as(u64, if (sweep) 1 else 2);
        if (repeats == 0 or repeats > 5) return error.TrackLimit;
        const horses = try selectHorses(a, call, if (call.action == .race) 2 else 0, sweep);
        defer a.free(horses);
        const default_doses = [_]u32{ 1, 4, 16, 64, 256, 1024, 4096, 8192, 16384, 32768, 65536 };
        var selected: [12]u32 = undefined;
        const count = call.optionCount("dose");
        const doses = if (count == 0 and sweep) &default_doses else if (count == 0) &[_]u32{track.dose} else blk: {
            for (0..count) |index| {
                const dose = std.math.cast(u32, call.optionAt("dose", index).?.unsigned) orelse return error.TrackLimit;
                if (dose == 0 or dose > 65536 or std.mem.indexOfScalar(u32, selected[0..index], dose) != null) return error.TrackLimit;
                selected[index] = dose;
            }
            break :blk selected[0..count];
        };
        if (track.workload == .rain and doses.len != 1) return error.WorkloadOptions;
        const trials = try a.alloc(Trial, horses.len * doses.len * @as(usize, @intCast(repeats)));
        errdefer a.free(trials);
        var used: usize = 0;
        for (0..@as(usize, @intCast(repeats))) |rep| {
            for (0..doses.len) |di| {
                const dose = doses[if (rep % 2 == 0) di else doses.len - di - 1];
                for (0..horses.len) |hi| {
                    const horse = horses[if (rep % 2 == 0) hi else horses.len - hi - 1];
                    trials[used] = .{ .horse = horse, .dose = dose, .repetition = @intCast(rep + 1), .binary = try overrideBinary(call, horse) };
                    used += 1;
                }
            }
        }
        std.debug.assert(used == trials.len);
        return .{ .track = track, .trials = trials, .multidose = doses.len > 1 };
    }
};

fn selectHorses(a: Allocator, call: G.Invocation, first: usize, single: bool) ![]Horse {
    var horses: [std.enums.values(Horse).len]Horse = undefined;
    var count: usize = 0;
    for (0..horses.len) |index| {
        const value = call.argument(first + index) orelse break;
        const horse = value.asEnum(Horse).?;
        if (call.option("workspace") != null and horse.x11Only()) return error.PhysicalX11Unavailable;
        if (std.mem.indexOfScalar(Horse, horses[0..count], horse) != null) return error.InvalidHorse;
        horses[count] = horse;
        count += 1;
        if (single) break;
    }
    if (count == 0) return error.InvalidHorse;
    return a.dupe(Horse, horses[0..count]);
}

// zig-audit: acknowledge anytype
// reason: Each caller emits its exact typed plan, probe or trial receipt.
fn printJson(init: std.process.Init, value: anytype) !void {
    const encoded = try std.json.Stringify.valueAlloc(init.arena.allocator(), value, .{});
    try Io.File.stdout().writeStreamingAll(init.io, encoded);
    try Io.File.stdout().writeStreamingAll(init.io, "\n");
}

const Probe = struct {
    schema: []const u8 = "howl-app-bench/probe-v1",
    horse: Horse,
    geometry: Geometry,
    track: Track,
    startup_ms: i64,
    idle: Sample,
};

const Activity = struct {
    samples: []Sample,
    producer: Producer,
    producer_hash: [64]u8,
    loaded: Sample,
    gpu_memory: ?u64,
};

fn collect(init: std.process.Init, child: *const process.Child, start: Io.Timestamp, track: Track, evidence: []const u8, idle: Sample, zoo: []const u8) !Activity {
    const a = init.arena.allocator();
    const io = init.io;
    const deadline = track.deadlineMs() + retirement_ms + 1000;
    const active_start = Io.Clock.awake.now(io);
    const samples = try a.alloc(Sample, deadline / track.sample_ms + 2);
    var count: usize = 0;
    const partial = try path(a, evidence, "partial-samples.json");
    errdefer writeJson(init, partial, .{ .schema = "howl-app-bench/partial-samples-v1", .clock_ticks_per_second = linux.getauxval(std.elf.AT.CLKTCK), .idle = idle, .active = samples[0..count] }) catch |write_err| std.log.err("partial sample receipt: {t}", .{write_err});
    const done = try path(a, evidence, "done");
    const failure = try path(a, evidence, "runner-failure.json");
    for (samples) |*item| {
        try checkInterrupted();
        if (exists(io, failure)) return error.RunnerFailed;
        if (exists(io, done)) break;
        if (try ready(child, 0)) return error.HorseExited;
        if (active_start.durationTo(Io.Clock.awake.now(io)).toMilliseconds() >= deadline) return error.ProducerTimeout;
        item.* = try metrics.sample(init, child.pid, start);
        count += 1;
        const target_ms: i64 = @as(i64, @intCast(count)) * track.sample_ms;
        const delay = target_ms - active_start.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
        if (delay > 0) try io.sleep(.fromMilliseconds(@intCast(delay)), .awake);
    }
    if (!exists(io, done)) return error.ProducerTimeout;
    const producer = try readJson(init, Producer, try path(a, evidence, "producer.json"));
    try track.validateReceipt(producer);
    try io.sleep(.fromMilliseconds(track.settle_ms), .awake);
    const loaded = try metrics.sample(init, child.pid, start);
    const gpu_memory = try gpuMemory(init, child.pid, evidence);
    return .{ .samples = samples[0..count], .producer = producer, .producer_hash = try digest(io, zoo), .loaded = loaded, .gpu_memory = gpu_memory };
}

fn privateEnvironment(init: std.process.Init, runtime: []const u8, attachment: Attachment) !std.process.Environ.Map {
    const a = init.arena.allocator();
    var env = try init.environ_map.clone(a);
    errdefer env.deinit();
    for ([_][]const u8{ "DISPLAY", "XAUTHORITY", "WAYLAND_SOCKET", "XDG_ACTIVATION_TOKEN", "DESKTOP_STARTUP_ID", "SSH_AUTH_SOCK", "PULSE_SERVER", "PIPEWIRE_REMOTE" }) |key| {
        // zig-audit: acknowledge discard
        // reason: The inherited endpoint may already be absent.
        _ = env.swapRemove(key);
    }
    for ([_][]const u8{ "HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME" }, [_][]const u8{ "home", "config", "cache", "data", "state" }) |key, directory| try env.put(key, try path(a, runtime, directory));
    try env.put("XDG_RUNTIME_DIR", runtime);
    try env.put("WAYLAND_DISPLAY", attachment.wayland_display);
    try env.put("DBUS_SESSION_BUS_ADDRESS", attachment.bus_address);
    try env.put("XDG_SESSION_TYPE", "wayland");
    try env.put("QT_QPA_PLATFORM", "wayland");
    return env;
}

fn verifyWindow(init: std.process.Init, snowman: []const u8, attachment_name: []const u8, evidence: []const u8, track: Track) !void {
    const a = init.arena.allocator();
    const io = init.io;
    var windows = try process.runBounded(a, io, &.{ snowman, "--session", attachment_name, "window", "list", "--mapped" }, evidence, null, .fromSeconds(3), null, .{});
    defer windows.deinit(a);
    if (windows.timed_out or windows.truncated or windows.term == null or !windows.term.?.success()) return error.WindowQueryFailed;
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try path(a, evidence, "window.json"), .data = windows.stdout });
    const window_list = try std.json.parseFromSlice(struct { ok: bool, data: []const struct { geometry: struct { x: i32, y: i32, width: u32, height: u32 } } }, a, windows.stdout, .{ .ignore_unknown_fields = true });
    if (!window_list.value.ok or window_list.value.data.len != 1) return error.WindowAdmission;
    const rect = window_list.value.data[0].geometry;
    if (rect.x != 0 or rect.y != 0 or rect.width != track.width or rect.height != track.height) return error.WindowGeometry;
}

const Display = struct {
    runtime: []const u8,
    owner: process.Child,
    env: std.process.Environ.Map,
    attachment: ?[]const u8 = null,
    placement: ?live.Placement = null,
    retirement_attempted: bool = false,
};

fn closeDisplay(init: std.process.Init, display: *Display) !void {
    if (display.retirement_attempted) return;
    display.retirement_attempted = true;
    try retireDisplay(init.io, &display.owner);
    try Io.Dir.cwd().deleteTree(init.io, display.runtime);
}

fn openDisplay(init: std.process.Init, snowman: []const u8, evidence: []const u8, track: *Track, x11: bool) !Display {
    const a = init.arena.allocator();
    const io = init.io;
    const runtime = try std.fmt.allocPrint(a, "/run/user/{d}/howl-race-{d}", .{ linux.getuid(), linux.getpid() });
    if (exists(io, runtime)) return error.RuntimeAlreadyExists;
    if (track.physical) |scope| {
        const accepted = try live.admit(init, snowman, scope, try path(a, evidence, "workspace-before.json"));
        track.width = accepted.width;
        track.height = accepted.height;
        track.refresh_mhz = accepted.refresh_mhz;
        try track.validate();
        try writeJson(init, try path(a, evidence, "physical-track.json"), accepted);
        return openLiveDisplay(init, evidence, runtime, accepted);
    }
    const config = try path(a, evidence, "track.json");
    try writeJson(init, config, .{ .schema = "snowman-config/v3", .backend = .{ .driver = "headless", .input = "none", .headless_outputs = @as(u8, 1) }, .features = .{ .xwayland = x11 }, .renderer = .{ .render_node = track.render_node }, .session = .{ .publish_environment = false }, .outputs = .{.{ .name = "HEADLESS-1", .mode = .{ .width = track.width, .height = track.height, .refresh_mhz = track.refresh_mhz }, .at = .{ .x = @as(i32, 0), .y = @as(i32, 0) } }} });
    const log = try Io.Dir.cwd().createFile(io, try path(a, evidence, "snowman.log"), .{ .exclusive = true });
    defer log.close(io);
    var session = try process.Child.spawn(io, .{ .argv = &.{ snowman, "session", "run", "--directory", runtime, "--config", config }, .stdin = .ignore, .stdout = .{ .file = log }, .stderr = .{ .file = log } });
    errdefer cleanupDisplayOwner(io, &session, runtime);
    const attachment_name = try path(a, runtime, "attachment.json");
    for (0..300) |_| {
        try checkInterrupted();
        if (exists(io, attachment_name)) break;
        if (try ready(&session, 0)) return error.PrivateCompositorExited;
        try io.sleep(.fromMilliseconds(50), .awake);
    } else return error.Deadline;
    const attachment = try readJson(init, Attachment, attachment_name);
    var env = try privateEnvironment(init, runtime, attachment);
    errdefer env.deinit();
    if (x11) try bindX11(init, snowman, evidence, attachment_name, &env);
    return .{ .runtime = runtime, .owner = session, .env = env, .attachment = attachment_name };
}

fn bindX11(init: std.process.Init, snowman: []const u8, evidence: []const u8, attachment: []const u8, env: *std.process.Environ.Map) !void {
    const a = init.arena.allocator();
    var result = try process.runBounded(a, init.io, &.{ snowman, "--session", attachment, "desktop", "status" }, evidence, null, .fromSeconds(3), null, .{ .stdout = 64 * 1024 });
    defer result.deinit(a);
    if (result.timed_out or result.truncated or result.term == null or !result.term.?.success()) return error.PrivateX11Unavailable;
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = try path(a, evidence, "private-desktop.json"), .data = result.stdout });
    const status = try std.json.parseFromSlice(struct { ok: bool, data: struct { environment: struct { session_overrides: struct { DISPLAY: ?[]const u8 = null } } } }, a, result.stdout, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    if (!status.value.ok) return error.PrivateX11Unavailable;
    const display = status.value.data.environment.session_overrides.DISPLAY orelse return error.PrivateX11Unavailable;
    if (init.environ_map.get("DISPLAY")) |ambient| if (std.mem.eql(u8, ambient, display)) return error.PrivateX11Unavailable;
    try env.put("DISPLAY", display);
    try env.put("WAYLAND_DISPLAY", "/dev/null");
    try env.put("QT_QPA_PLATFORM", "xcb");
    try env.put("XDG_SESSION_TYPE", "x11");
}

fn cleanupDisplayOwner(io: Io, child: *process.Child, runtime: []const u8) void {
    retireDisplay(io, child) catch |err| {
        std.log.err("display cleanup: {t}; runtime {s}", .{ err, runtime });
        return;
    };
    Io.Dir.cwd().deleteTree(io, runtime) catch |err| std.log.err("runtime cleanup: {t}", .{err});
}

fn openLiveDisplay(init: std.process.Init, evidence: []const u8, runtime: []const u8, accepted: live.Placement) !Display {
    const a = init.arena.allocator();
    const io = init.io;
    const daemon = (try executable(init, "dbus-daemon")) orelse return error.BusUnavailable;
    const busctl = (try executable(init, "busctl")) orelse return error.BusUnavailable;
    const address = try std.fmt.allocPrint(a, "unix:path={s}/bus", .{runtime});
    const argument = try std.fmt.allocPrint(a, "--address={s}", .{address});
    try Io.Dir.cwd().createDir(io, runtime, .fromMode(0o700));
    var owner: ?process.Child = null;
    errdefer if (owner) |*child| {
        cleanupDisplayOwner(io, child, runtime);
    } else {
        Io.Dir.cwd().deleteTree(io, runtime) catch |err| std.log.err("runtime cleanup: {t}", .{err});
    };
    for ([_][]const u8{ "home", "config", "cache", "data", "state", "tmp" }) |name| {
        try Io.Dir.cwd().createDir(io, try path(a, runtime, name), .fromMode(0o700));
    }
    const log = try Io.Dir.cwd().createFile(io, try path(a, evidence, "bus.log"), .{ .exclusive = true });
    defer log.close(io);
    owner = try process.Child.spawn(io, .{ .argv = &.{ daemon, "--session", "--nofork", "--nopidfile", argument }, .stdin = .ignore, .stdout = .{ .file = log }, .stderr = .{ .file = log } });
    try waitFile(io, try path(a, runtime, "bus"), 100);
    var probe = try process.runBounded(a, io, &.{ busctl, argument, "call", "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "GetId" }, evidence, null, .fromSeconds(3), null, .{});
    defer probe.deinit(a);
    if (probe.term == null or !probe.term.?.success() or probe.timed_out or probe.truncated) return error.BusUnavailable;
    var env = try privateEnvironment(init, runtime, .{ .wayland_display = "/dev/null", .bus_address = address, .compositor_pid = 0 });
    errdefer env.deinit();
    try env.put("TMPDIR", try path(a, runtime, "tmp"));
    return .{ .runtime = runtime, .owner = owner.?, .env = env, .placement = accepted };
}

const Race = struct {
    fn cohort(init: std.process.Init, call: G.Invocation) !void {
        const a = init.arena.allocator();
        const sweep = call.action == .sweep;
        const evidence = call.argument(if (sweep) 1 else 0).?.text;
        const zoo = call.argument(if (sweep) 2 else 1).?.text;
        if (!std.fs.path.isAbsolute(evidence) or !std.fs.path.isAbsolute(zoo) or !exists(init.io, zoo)) return error.InvalidPath;
        const plan = try Plan.make(a, call);
        try Io.Dir.cwd().createDir(init.io, evidence, .fromMode(0o700));
        try writeJson(init, try path(a, evidence, "plan.json"), plan);
        var failed = false;
        for (plan.trials) |trial| {
            try checkInterrupted();
            const name = if (plan.multidose) try std.fmt.allocPrint(a, "{s}-d{d}-{d}", .{ @tagName(trial.horse), trial.dose, trial.repetition }) else try std.fmt.allocPrint(a, "{s}-{d}", .{ @tagName(trial.horse), trial.repetition });
            var track = plan.track;
            track.dose = trial.dose;
            // zig-audit: acknowledge discard
            // reason: Cohort runs persist and print each trial's receipt.
            _ = run(init, trial.horse, try path(a, evidence, name), zoo, track, trial.binary) catch |err| {
                std.log.err("{s}: {t}", .{ name, err });
                failed = true;
                continue;
            };
        }
        if (failed) return error.RaceFailed;
    }

    fn calibrate(init: std.process.Init, call: G.Invocation) !void {
        const a = init.arena.allocator();
        const evidence = call.argument(0).?.text;
        if (!std.fs.path.isAbsolute(evidence)) return error.InvalidPath;
        const track = try parseTrack(call);
        const horses = try selectHorses(a, call, 1, false);
        try Io.Dir.cwd().createDir(init.io, evidence, .fromMode(0o700));
        const entries = try a.alloc(struct { horse: Horse, geometry: Geometry }, horses.len);
        var common: Geometry = .{ .cols = std.math.maxInt(u16), .rows = std.math.maxInt(u16) };
        for (horses, entries) |horse, *entry| {
            const geometry = try run(init, horse, try path(a, evidence, @tagName(horse)), null, track, try overrideBinary(call, horse));
            entry.* = .{ .horse = horse, .geometry = geometry };
            common.cols = @min(common.cols, geometry.cols);
            common.rows = @min(common.rows, geometry.rows);
        }
        const receipt = .{ .schema = "howl-app-bench/calibration-v1", .horses = entries, .common = common };
        try writeJson(init, try path(a, evidence, "calibration.json"), receipt);
        try printJson(init, receipt);
    }

    fn run(init: std.process.Init, horse: Horse, evidence: []const u8, zoo: ?[]const u8, track: Track, override: ?[]const u8) !Geometry {
        if (!std.fs.path.isAbsolute(evidence)) return error.InvalidPath;
        if (zoo) |binary| {
            if (!std.fs.path.isAbsolute(binary) or !exists(init.io, binary)) return error.InvalidPath;
        }
        if (track.physical != null and horse.x11Only()) return error.PhysicalX11Unavailable;
        var storage = std.heap.ArenaAllocator.init(init.gpa);
        defer storage.deinit();
        var trial_init = init;
        trial_init.arena = &storage;
        const failure = try path(storage.allocator(), evidence, "failure.json");
        try Io.Dir.cwd().createDir(init.io, evidence, .fromMode(0o700));
        return runTrial(trial_init, horse, evidence, zoo, track, override) catch |err| {
            writeJson(trial_init, failure, .{ .schema = "howl-app-bench/failure-v1", .horse = horse, .error_name = @errorName(err), .requested = track }) catch |write_err| std.log.err("trial failure receipt: {t}", .{write_err});
            return err;
        };
    }

    fn runTrial(init: std.process.Init, horse: Horse, evidence: []const u8, zoo: ?[]const u8, requested: Track, override: ?[]const u8) !Geometry {
        var track = requested;
        const a = init.arena.allocator();
        const io = init.io;
        const arguments = horse.arguments();
        const binary = if (override) |name| blk: {
            if (!std.fs.path.isAbsolute(name)) return error.InvalidPath;
            break :blk try Io.Dir.cwd().realPathFileAlloc(io, name, a);
        } else (try executable(init, horse.executable())) orelse return error.HorseUnavailable;
        const snowman = (try executable(init, "snowman")) orelse return error.SnowmanUnavailable;
        var display = try openDisplay(init, snowman, evidence, &track, horse.x11Only());
        errdefer closeDisplay(init, &display) catch |err| std.log.err("display cleanup: {t}; retained {s}", .{ err, display.runtime });
        defer display.env.deinit();
        const workspace_after = try path(a, evidence, "workspace-after.json");
        errdefer if (track.physical) |scope| {
            live.empty(init, snowman, scope, display.placement.?, workspace_after) catch |err| std.log.err("physical workspace retirement: {t}", .{err});
        };
        try writeJson(init, try path(a, evidence, "workload.json"), track);
        const self = try std.process.executablePathAlloc(io, a);
        const config_args = try configure(init, horse, evidence, display.runtime, track.config_root);
        const producer_identity = try recordMetadata(init, evidence, horse, binary, snowman, zoo);
        const runner_args: []const []const u8 = if (zoo) |producer| &.{ self, "runner", evidence, producer } else &.{ self, "runner", evidence };
        const program = try std.mem.concat(a, []const u8, &.{ &.{binary}, config_args, arguments, runner_args });
        const argv = if (track.physical) |scope| try scope.launch(a, snowman, program) else program;
        try writeJson(init, try path(a, evidence, "horse-argv.json"), argv);
        const horse_log = try Io.Dir.cwd().createFile(io, try path(a, evidence, "horse.log"), .{ .exclusive = true });
        defer horse_log.close(io);
        const start = Io.Clock.awake.now(io);
        var child = try process.Child.spawn(io, .{ .argv = argv, .environ_map = &display.env, .stdin = .ignore, .stdout = .{ .file = horse_log }, .stderr = .{ .file = horse_log } });
        errdefer cancelChild(io, &child);
        const ready_name = try path(a, evidence, "ready.json");
        const runner_failure = try path(a, evidence, "runner-failure.json");
        try waitRunner(io, &child, ready_name, runner_failure, 300);
        const startup_ms: i64 = @intCast(start.durationTo(Io.Clock.awake.now(io)).toMilliseconds());

        try io.sleep(.fromMilliseconds(track.settle_ms), .awake);
        if (try ready(&child, 0)) return error.HorseExited;
        const physical_window = if (track.physical) |scope| blk: {
            const accepted = display.placement.?;
            const id = try live.verify(init, snowman, scope, accepted, null, try path(a, evidence, "window.json"));
            try live.focus(init, snowman, scope, id, try path(a, evidence, "window-focus.json"));
            break :blk id;
        } else blk: {
            try verifyWindow(init, snowman, display.attachment.?, evidence, track);
            break :blk null;
        };
        const idle = try metrics.sample(init, child.pid, start);
        const done = try path(a, evidence, "done");
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try path(a, evidence, "go"), .data = "" });
        const activity = if (zoo) |producer| try collect(init, &child, start, track, evidence, idle, producer) else blk: {
            try waitRunner(io, &child, done, runner_failure, 100);
            break :blk null;
        };
        const geometry = try readJson(init, Geometry, try path(a, evidence, "geometry.json"));
        if (track.physical) |scope| {
            // zig-audit: acknowledge discard
            // reason: The verifier checks the exact prior window occurrence.
            _ = try live.verify(init, snowman, scope, display.placement.?, physical_window, try path(a, evidence, "window-after.json"));
        }
        const actual_exe = try std.fmt.allocPrint(a, "/proc/{d}/exe", .{child.pid});
        const actual_hash = if (activity != null) try digest(io, actual_exe) else undefined;
        if (activity) |work| {
            if (producer_identity == null or !std.mem.eql(u8, &producer_identity.?, &work.producer_hash)) return error.ProducerIdentityChanged;
            const gpu_host = try diagnostic(init, "nvidia-smi", &.{ "--query-gpu=name,driver_version,pstate,clocks.current.graphics,clocks.current.memory,power.draw", "--format=csv,noheader" });
            try writeJson(init, try path(a, evidence, "gpu-host.json"), gpu_host);
        }
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try path(a, evidence, "release"), .data = "" });
        if (!try ready(&child, retirement_ms)) return error.HorseDidNotExit;
        if (!(try child.wait(io)).success()) return error.HorseFailed;
        if (track.physical) |scope| try live.empty(init, snowman, scope, display.placement.?, workspace_after);
        try closeDisplay(init, &display);
        if (activity) |work| {
            const resources = metrics.summarize(idle, work.samples, work.loaded, linux.getauxval(std.elf.AT.CLKTCK));
            const result: Result = .{ .horse = horse, .executable = binary, .track = track, .geometry = geometry, .startup_ms = startup_ms, .clock_ticks_per_second = linux.getauxval(std.elf.AT.CLKTCK), .executable_sha256 = actual_hash, .producer_sha256 = work.producer_hash, .pid = child.pid, .idle = idle, .active = work.samples, .loaded = work.loaded, .gpu_framebuffer_mib = work.gpu_memory, .active_cpu_core_percent = resources.root_cpu.mean_core_percent, .resources = resources, .producer = work.producer };
            try writeJson(init, try path(a, evidence, "result.json"), result);
            try printJson(init, result);
        } else {
            const probe: Probe = .{ .horse = horse, .geometry = geometry, .track = track, .startup_ms = startup_ms, .idle = idle };
            try writeJson(init, try path(a, evidence, "probe.json"), probe);
            if (zoo == null) try printJson(init, probe);
        }
        return geometry;
    }
};

/// Dispatch native race operations and the bounded terminal-side workload.
pub fn main(init: std.process.Init) !void {
    const action: linux.Sigaction = .{ .handler = .{ .handler = stop }, .mask = linux.sigemptyset(), .flags = linux.SA.RESTART };
    for ([_]linux.SIG{ .INT, .TERM }) |signal| {
        if (linux.errno(linux.sigaction(signal, &action, null)) != .SUCCESS) return error.SignalSetup;
    }
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var bindings: [(cli.Limits{}).tokens]cli.Binding = undefined;
    switch (G.parse(&grammar, args[1..], &bindings, .{})) {
        .help => |scope| {
            var buffer: [4096]u8 = undefined;
            var output = Io.File.stdout().writerStreaming(init.io, &buffer);
            try G.writeHelp(scope, &output.interface, .plain);
            try output.interface.flush();
        },
        .invoke => |call| switch (call.action) {
            .doctor => try doctor(init, if (call.option("tui-zoo")) |value| value.text else null),
            .plan => try printJson(init, try Plan.make(init.arena.allocator(), call)),
            .race, .sweep => try Race.cohort(init, call),
            .calibrate => try Race.calibrate(init, call),
            .run, .probe => {
                if (call.optionCount("dose") > 1) return error.TrackLimit;
                // zig-audit: acknowledge discard
                // reason: The command emits its typed trial or probe receipt.
                _ = try Race.run(init, call.argument(0).?.asEnum(Horse).?, call.argument(1).?.text, if (call.argument(2)) |value| value.text else null, try parseTrack(call), try overrideBinary(call, call.argument(0).?.asEnum(Horse).?));
            },
            .runner => try runner(init, call.argument(0).?.text, if (call.argument(1)) |value| value.text else null),
        },
        else => return error.InvalidArguments,
    }
}

test {
    std.testing.refAllDecls(workload);
    std.testing.refAllDecls(metrics);
    std.testing.refAllDecls(live);
}

test "matrix reverses both horse and dose order across repetitions" {
    var bindings: [(cli.Limits{}).tokens]cli.Binding = undefined;
    const parsed = G.parse(&grammar, &.{ "plan", "--dose", "1", "--dose", "8", "howl", "foot" }, &bindings, .{});
    const plan = try Plan.make(std.testing.allocator, switch (parsed) {
        .invoke => |call| call,
        else => return error.InvalidPlan,
    });
    defer std.testing.allocator.free(plan.trials);
    try std.testing.expectEqual(@as(usize, 8), plan.trials.len);
    try std.testing.expectEqual(Trial{ .horse = .howl, .dose = 1, .repetition = 1, .binary = null }, plan.trials[0]);
    try std.testing.expectEqual(Trial{ .horse = .foot, .dose = 8, .repetition = 1, .binary = null }, plan.trials[3]);
    try std.testing.expectEqual(Trial{ .horse = .foot, .dose = 8, .repetition = 2, .binary = null }, plan.trials[4]);
    try std.testing.expectEqual(Trial{ .horse = .howl, .dose = 1, .repetition = 2, .binary = null }, plan.trials[7]);
}

test "physical plans refuse X11 horses before launch" {
    var bindings: [(cli.Limits{}).tokens]cli.Binding = undefined;
    const parsed = G.parse(&grammar, &.{ "plan", "--workspace", "1", "--agent", "race", "--socket", "/run/snowman.sock", "--incarnation", "0123456789abcdef0123456789abcdef", "--monitor", "DP-1", "xterm" }, &bindings, .{});
    try std.testing.expectError(error.PhysicalX11Unavailable, Plan.make(std.testing.allocator, switch (parsed) {
        .invoke => |call| call,
        else => return error.InvalidPlan,
    }));
}
