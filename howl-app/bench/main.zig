//! Owns bounded private terminal races; Snowman owns the display and TUI Zoo owns the workload.
const std = @import("std");
const cli = @import("cli");
const process = @import("process");
const linux = std.os.linux;
const Io = std.Io;
const Allocator = std.mem.Allocator;
var interrupted: std.atomic.Value(bool) = .init(false);

fn stop(_: linux.SIG) callconv(.c) void {
    interrupted.store(true, .release);
}

fn checkInterrupted() !void {
    if (interrupted.load(.acquire)) return error.Interrupted;
}

const Horse = enum {
    howl,
    foot,
    kitty,
    alacritty,
    wezterm,
    ghostty,
    konsole,
    rio,
    contour,
    xterm,
    st,

    fn executable(self: Horse) []const u8 {
        return switch (self) {
            .howl => "howl-app",
            .wezterm => "wezterm-gui",
            else => @tagName(self),
        };
    }

    fn arguments(self: Horse) ?[]const []const u8 {
        return switch (self) {
            .howl => &.{"--"},
            .foot => &.{"--"},
            .kitty => &.{ "--single-instance=no", "--detach=no" },
            .alacritty => &.{"-e"},
            .wezterm => &.{ "start", "--always-new-process", "--" },
            .ghostty => &.{ "--gtk-single-instance=false", "-e" },
            .konsole => &.{ "--separate", "--builtin-profile", "-e" },
            .rio => &.{"-e"},
            .contour => &.{ "terminal", "execute" },
            .xterm, .st => null,
        };
    }
};

const Action = enum { doctor, run, race, runner };
const G = cli.Grammar(Action);
const track_options = [_]cli.Option{
    .{ .name = "width", .description = "Physical output width (default 1920)", .kind = .unsigned },
    .{ .name = "height", .description = "Physical output height (default 1080)", .kind = .unsigned },
    .{ .name = "refresh-mhz", .description = "Output refresh in millihertz (default 60000)", .kind = .unsigned },
    .{ .name = "cols", .description = "Workload columns (default 60)", .kind = .unsigned },
    .{ .name = "rows", .description = "Workload rows (default 16)", .kind = .unsigned },
    .{ .name = "fps", .description = "Producer cadence (default 60)", .kind = .unsigned },
    .{ .name = "frames", .description = "Finite frame count (default 120)", .kind = .unsigned },
    .{ .name = "dose", .description = "Writes per frame (default 128)", .kind = .unsigned },
    .{ .name = "exact-grid", .description = "Require the complete PTY grid to match the workload" },
    .{ .name = "render-node", .description = "Private Snowman render node", .kind = .text },
};
const run_options = track_options ++ [_]cli.Option{.{ .name = "binary", .description = "Override the horse executable with an absolute path", .kind = .text }};
const race_options = track_options ++ [_]cli.Option{.{ .name = "repeats", .description = "Alternate execution order (1..5, default 2)", .kind = .unsigned }};
const grammar: G.Command = .{
    .name = "howl-bench",
    .description = "Private terminal racing track",
    .version_options = &.{},
    .children = &.{
        .{ .name = "doctor", .description = "Inventory installed horses and private track support", .action = .doctor },
        .{ .name = "run", .description = "Run one fresh private 1080p cells trial", .action = .run, .arguments = &.{
            .{ .name = "HORSE", .description = "Terminal emulator", .choices = cli.enumChoices(Horse) },
            .{ .name = "EVIDENCE", .description = "New absolute evidence directory" },
            .{ .name = "TUI_ZOO", .description = "Absolute producer executable" },
        }, .options = &run_options },
        .{ .name = "race", .description = "Run fresh horses in alternating order", .action = .race, .arguments = &.{
            .{ .name = "EVIDENCE", .description = "New absolute evidence directory" },
            .{ .name = "TUI_ZOO", .description = "Absolute producer executable" },
            .{ .name = "HORSE", .description = "Terminal emulators", .choices = cli.enumChoices(Horse), .min = 1, .max = 11 },
        }, .options = &race_options },
        .{ .name = "runner", .description = "Terminal-side workload entrypoint", .action = .runner, .arguments = &.{
            .{ .name = "EVIDENCE", .description = "Owned race directory" },
            .{ .name = "TUI_ZOO", .description = "Producer executable" },
        } },
    },
};

const Track = struct {
    width: u32 = 1920,
    height: u32 = 1080,
    refresh_mhz: u32 = 60000,
    cols: u16 = 60,
    rows: u16 = 16,
    fps: u32 = 60,
    frames: u32 = 120,
    dose: u32 = 128,
    seed: u32 = 20261020,
    exact_grid: bool = false,
    render_node: []const u8 = "/dev/dri/renderD128",

    fn fromInvocation(call: G.Invocation) !Track {
        var value: Track = .{};
        inline for (.{ "width", "height", "cols", "rows", "fps", "frames", "dose" }) |field| {
            if (call.option(field)) |option| @field(value, field) = std.math.cast(@TypeOf(@field(value, field)), option.unsigned) orelse return error.TrackLimit;
        }
        if (call.option("refresh-mhz")) |option| value.refresh_mhz = std.math.cast(u32, option.unsigned) orelse return error.TrackLimit;
        value.exact_grid = call.option("exact-grid") != null;
        if (call.option("render-node")) |node| value.render_node = node.text;
        try value.validate();
        return value;
    }

    fn validate(self: Track) !void {
        if (self.width < 320 or self.width > 4096 or self.height < 200 or self.height > 4096 or self.refresh_mhz < 1000 or self.refresh_mhz > 1_000_000 or
            self.cols == 0 or self.rows == 0 or @as(u32, self.cols) * self.rows > 65536 or
            self.fps == 0 or self.fps > 240 or self.frames == 0 or self.frames > self.fps * 10 or
            self.dose == 0 or self.dose > 65536 or !std.fs.path.isAbsolute(self.render_node)) return error.TrackLimit;
    }
};
const Geometry = struct { cols: u16, rows: u16 };
const Sample = struct {
    elapsed_ms: i64,
    pss_kib: u64,
    rss_kib: u64,
    swap_kib: u64,
    cpu_ticks: u64,
    tree: ?Tree,
    tree_error: ?[]const u8,
};
const TreeMember = struct { pid: i32, comm: []const u8, start_ticks: u64, memory: Memory };
const Tree = struct { pss_kib: u64, rss_kib: u64, swap_kib: u64, members: []const TreeMember };
const Memory = struct { pss_kib: u64, rss_kib: u64, swap_kib: u64 };
const Attachment = struct { wayland_display: []const u8, bus_address: []const u8, compositor_pid: i32 };
const Producer = struct {
    frames: u32,
    skipped_slots: u32,
    cols: u16,
    rows: u16,
    writes: u64,
    target_fps: f64,
    actual_fps: f64,
    oracle_sha256: []const u8,
};
const Result = struct {
    schema: []const u8 = "howl-app-bench/v1",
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

fn doctor(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var output = Io.File.stdout().writerStreaming(init.io, &buffer);
    for (std.enums.values(Horse)) |horse| {
        try std.json.Stringify.value(.{ .horse = horse, .executable = try executable(init, horse.executable()), .private_wayland = horse.arguments() != null }, .{}, &output.interface);
        try output.interface.writeByte('\n');
    }
    try output.interface.flush();
}

fn ready(child: *const process.Child, timeout_ms: i32) !bool {
    var polls = [_]linux.pollfd{.{ .fd = child.handle orelse return error.ChildRetired, .events = linux.POLL.IN, .revents = 0 }};
    const result = linux.poll(&polls, polls.len, timeout_ms);
    if (linux.errno(result) != .SUCCESS) return error.ChildPoll;
    return result != 0;
}

fn retire(io: Io, child: *process.Child) !void {
    if (child.handle == null) return;
    try child.signal(.TERM);
    if (try ready(child, 5000)) {
        const term = try child.wait(io);
        if (!term.success()) return error.ChildFailed;
    } else {
        const term = try child.kill(io);
        std.log.err("forced child retirement: {f}", .{term});
        return error.ChildTimeout;
    }
}

fn memory(bytes: []const u8) !Memory {
    var result: Memory = undefined;
    var found: u8 = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const key = fields.next() orelse continue;
        const value = fields.next() orelse continue;
        if (std.mem.eql(u8, key, "Pss:")) {
            result.pss_kib = try std.fmt.parseInt(u64, value, 10);
            found |= 1;
        } else if (std.mem.eql(u8, key, "Rss:")) {
            result.rss_kib = try std.fmt.parseInt(u64, value, 10);
            found |= 2;
        } else if (std.mem.eql(u8, key, "Swap:")) {
            result.swap_kib = try std.fmt.parseInt(u64, value, 10);
            found |= 4;
        }
    }
    if (found != 7) return error.IncompleteMemorySample;
    return result;
}

fn cpuTicks(bytes: []const u8) !u64 {
    const end = std.mem.lastIndexOfScalar(u8, bytes, ')') orelse return error.InvalidStat;
    var fields = std.mem.tokenizeScalar(u8, bytes[end + 1 ..], ' ');
    // zig-audit: acknowledge discard
    // reason: Skip kernel stat fields before utime and stime.
    for (0..11) |_| _ = fields.next() orelse return error.InvalidStat;
    const user = try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidStat, 10);
    const system = try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidStat, 10);
    return std.math.add(u64, user, system);
}

fn readProc(io: Io, name: []const u8, buffer: []u8) ![]const u8 {
    const file = try Io.Dir.cwd().openFile(io, name, .{});
    defer file.close(io);
    var stream = file.readerStreaming(io, &.{});
    const count = try stream.interface.readSliceShort(buffer);
    if (count == buffer.len) return error.ProcReceiptTooLarge;
    return buffer[0..count];
}

fn startTicks(bytes: []const u8) !u64 {
    const end = std.mem.lastIndexOfScalar(u8, bytes, ')') orelse return error.InvalidStat;
    var fields = std.mem.tokenizeScalar(u8, bytes[end + 1 ..], ' ');
    // zig-audit: acknowledge discard
    // reason: Kernel starttime is field 22, following nineteen fields after comm.
    for (0..19) |_| _ = fields.next() orelse return error.InvalidStat;
    return std.fmt.parseInt(u64, fields.next() orelse return error.InvalidStat, 10);
}

fn treeMember(a: Allocator, pid: i32, stat: []const u8, mem: Memory) !TreeMember {
    const begin = std.mem.indexOfScalar(u8, stat, '(') orelse return error.InvalidStat;
    const end = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return error.InvalidStat;
    if (begin >= end) return error.InvalidStat;
    return .{ .pid = pid, .comm = try a.dupe(u8, stat[begin + 1 .. end]), .start_ticks = try startTicks(stat), .memory = mem };
}

fn treeMemory(init: std.process.Init, root: i32, root_memory: Memory) !Tree {
    const io = init.io;
    var pids: [64]i32 = undefined;
    pids[0] = root;
    var count: usize = 1;
    var name: [128]u8 = undefined;
    var buffer: [8192]u8 = undefined;
    for (0..pids.len) |index| {
        if (index == count) break;
        const pid = pids[index];
        const task_name = try std.fmt.bufPrint(&name, "/proc/{d}/task", .{pid});
        var tasks = try Io.Dir.cwd().openDir(io, task_name, .{ .iterate = true });
        defer tasks.close(io);
        var iterator = tasks.iterate();
        for (0..256) |_| {
            const entry = (try iterator.next(io)) orelse break;
            const tid = std.fmt.parseInt(i32, entry.name, 10) catch continue;
            const children_name = try std.fmt.bufPrint(&name, "/proc/{d}/task/{d}/children", .{ pid, tid });
            var children = std.mem.tokenizeAny(u8, try readProc(io, children_name, &buffer), " \n");
            while (children.next()) |text| {
                const child = try std.fmt.parseInt(i32, text, 10);
                if (child <= 0) return error.InvalidChild;
                if (std.mem.indexOfScalar(i32, pids[0..count], child) != null) continue;
                if (count == pids.len) return error.TreeLimit;
                pids[count] = child;
                count += 1;
            }
        } else return error.ThreadLimit;
    }
    var members: [pids.len]TreeMember = undefined;
    const root_name = try std.fmt.bufPrint(&name, "/proc/{d}/stat", .{root});
    members[0] = try treeMember(init.arena.allocator(), root, try readProc(io, root_name, &buffer), root_memory);
    var total = root_memory;
    for (pids[1..count], 1..) |pid, index| {
        const stat_name = try std.fmt.bufPrint(&name, "/proc/{d}/stat", .{pid});
        const before = try startTicks(try readProc(io, stat_name, &buffer));
        const memory_name = try std.fmt.bufPrint(&name, "/proc/{d}/smaps_rollup", .{pid});
        const value = try memory(try readProc(io, memory_name, &buffer));
        const after_name = try std.fmt.bufPrint(&name, "/proc/{d}/stat", .{pid});
        members[index] = try treeMember(init.arena.allocator(), pid, try readProc(io, after_name, &buffer), value);
        if (before != members[index].start_ticks) return error.ProcessIdentityChanged;
        total.pss_kib = try std.math.add(u64, total.pss_kib, value.pss_kib);
        total.rss_kib = try std.math.add(u64, total.rss_kib, value.rss_kib);
        total.swap_kib = try std.math.add(u64, total.swap_kib, value.swap_kib);
    }
    return .{
        .pss_kib = total.pss_kib,
        .rss_kib = total.rss_kib,
        .swap_kib = total.swap_kib,
        .members = try init.arena.allocator().dupe(TreeMember, members[0..count]),
    };
}

fn sample(init: std.process.Init, pid: i32, start: Io.Timestamp) !Sample {
    const a = init.arena.allocator();
    const proc = try std.fmt.allocPrint(a, "/proc/{d}", .{pid});
    var buffer: [8192]u8 = undefined;
    const mem = try memory(try readProc(init.io, try path(a, proc, "smaps_rollup"), &buffer));
    const ticks = try cpuTicks(try readProc(init.io, try path(a, proc, "stat"), &buffer));
    var failure: ?[]const u8 = null;
    const tree = treeMemory(init, pid, mem) catch |err| blk: {
        failure = @errorName(err);
        break :blk null;
    };
    return .{ .elapsed_ms = @intCast(start.durationTo(Io.Clock.awake.now(init.io)).toMilliseconds()), .pss_kib = mem.pss_kib, .rss_kib = mem.rss_kib, .swap_kib = mem.swap_kib, .cpu_ticks = ticks, .tree = tree, .tree_error = failure };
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

fn activeCpu(samples: []const Sample, ticks_per_second: usize) ?f64 {
    if (samples.len < 2 or ticks_per_second == 0) return null;
    const first = samples[0];
    const last = samples[samples.len - 1];
    if (last.elapsed_ms <= first.elapsed_ms or last.cpu_ticks < first.cpu_ticks) return null;
    return @as(f64, @floatFromInt(last.cpu_ticks - first.cpu_ticks)) * 100_000 /
        @as(f64, @floatFromInt(ticks_per_second)) / @as(f64, @floatFromInt(last.elapsed_ms - first.elapsed_ms));
}

fn runner(init: std.process.Init, evidence: []const u8, zoo: []const u8) !void {
    const a = init.arena.allocator();
    const track = try readJson(init, Track, try path(a, evidence, "workload.json"));
    try track.validate();
    var size: std.posix.winsize = undefined;
    for (0..100) |_| {
        if (linux.errno(linux.ioctl(0, linux.T.IOCGWINSZ, @intFromPtr(&size))) == .SUCCESS and size.col >= track.cols and size.row >= track.rows) break;
        try init.io.sleep(.fromMilliseconds(50), .awake);
    } else return error.GeometryUnavailable;
    try writeJson(init, try path(a, evidence, "ready.json"), Geometry{ .cols = size.col, .rows = size.row });
    try waitFile(init.io, try path(a, evidence, "go"), 300);
    if (linux.errno(linux.ioctl(0, linux.T.IOCGWINSZ, @intFromPtr(&size))) != .SUCCESS or size.col < track.cols or size.row < track.rows) return error.GeometryUnavailable;
    if (track.exact_grid and (size.col != track.cols or size.row != track.rows)) return error.GridMismatch;
    try writeJson(init, try path(a, evidence, "geometry.json"), Geometry{ .cols = size.col, .rows = size.row });
    const stderr = try Io.Dir.cwd().createFile(init.io, try path(a, evidence, "producer.json"), .{ .exclusive = true });
    defer stderr.close(init.io);
    const values = [_]u32{ track.frames, track.fps, track.dose, track.cols, track.rows, track.seed };
    var numbers: [values.len][]const u8 = undefined;
    for (values, &numbers) |value, *number| number.* = try std.fmt.allocPrint(a, "{d}", .{value});
    var producer = try process.Child.spawn(init.io, .{ .argv = &.{ zoo, "cells", "--frames", numbers[0], "--fps", numbers[1], "--dose", numbers[2], "--cols", numbers[3], "--rows", numbers[4], "--seed", numbers[5], "--no-alt-screen", "--oracle" }, .stderr = .{ .file = stderr } });
    errdefer retire(init.io, &producer) catch |err| std.log.err("producer cleanup: {t}", .{err});
    if (!try ready(&producer, 15000)) return error.ProducerTimeout;
    if (!(try producer.wait(init.io)).success()) return error.ProducerFailed;
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = try path(a, evidence, "done"), .data = "" });
    try waitFile(init.io, try path(a, evidence, "release"), 300);
}

fn configure(init: std.process.Init, horse: Horse, evidence: []const u8, runtime: []const u8) ![]const []const u8 {
    const a = init.arena.allocator();
    const config = switch (horse) {
        .howl => @embedFile("configs/howl-xdg/howl/app.json"),
        .foot => @embedFile("configs/foot.ini"),
        .kitty => @embedFile("configs/kitty.conf"),
        .alacritty => @embedFile("configs/alacritty.toml"),
        .wezterm => @embedFile("configs/wezterm.lua"),
        else => return &.{},
    };
    const config_name = try path(a, evidence, "horse-config");
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = config_name, .data = config });
    if (horse == .howl) {
        const directory = try path(a, runtime, "config/howl");
        try Io.Dir.cwd().createDirPath(init.io, directory);
        try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = try path(a, directory, "app.json"), .data = config });
        return &.{};
    }
    const option = switch (horse) {
        .foot, .kitty => "--config",
        .alacritty, .wezterm => "--config-file",
        else => return error.InvalidHorse,
    };
    return a.dupe([]const u8, &.{ option, config_name });
}

const Race = struct {
    fn cohort(init: std.process.Init, call: G.Invocation) !void {
        const a = init.arena.allocator();
        const evidence = call.argument(0).?.text;
        const zoo = call.argument(1).?.text;
        if (!std.fs.path.isAbsolute(evidence) or !std.fs.path.isAbsolute(zoo) or !exists(init.io, zoo)) return error.InvalidPath;
        const track = try Track.fromInvocation(call);
        const repeats = if (call.option("repeats")) |value| value.unsigned else 2;
        if (repeats == 0 or repeats > 5) return error.TrackLimit;
        var horses: [std.enums.values(Horse).len]Horse = undefined;
        var count: usize = 0;
        while (call.argument(count + 2)) |value| {
            const horse = value.asEnum(Horse).?;
            if (horse.arguments() == null or std.mem.indexOfScalar(Horse, horses[0..count], horse) != null) return error.InvalidHorse;
            horses[count] = horse;
            count += 1;
        }
        try Io.Dir.cwd().createDir(init.io, evidence, .fromMode(0o700));
        var failed = false;
        for (0..@as(usize, @intCast(repeats))) |rep| {
            for (0..count) |index| {
                try checkInterrupted();
                const horse = horses[if (rep % 2 == 0) index else count - index - 1];
                const name = try std.fmt.allocPrint(a, "{s}-{d}", .{ @tagName(horse), rep + 1 });
                run(init, horse, try path(a, evidence, name), zoo, track, null) catch |err| {
                    std.log.err("{s}: {t}", .{ name, err });
                    failed = true;
                };
            }
        }
        if (failed) return error.RaceFailed;
    }

    fn run(init: std.process.Init, horse: Horse, evidence: []const u8, zoo: []const u8, track: Track, override: ?[]const u8) !void {
        const a = init.arena.allocator();
        const io = init.io;
        if (!std.fs.path.isAbsolute(evidence) or !std.fs.path.isAbsolute(zoo) or !exists(io, zoo)) return error.InvalidPath;
        const arguments = horse.arguments() orelse return error.X11TrackUnavailable;
        const binary = if (override) |name| blk: {
            if (!std.fs.path.isAbsolute(name)) return error.InvalidPath;
            break :blk try Io.Dir.cwd().realPathFileAlloc(io, name, a);
        } else (try executable(init, horse.executable())) orelse return error.HorseUnavailable;
        const snowman = (try executable(init, "snowman")) orelse return error.SnowmanUnavailable;
        try Io.Dir.cwd().createDir(io, evidence, .fromMode(0o700));
        const runtime = try std.fmt.allocPrint(a, "/run/user/{d}/howl-race-{d}", .{ linux.getuid(), linux.getpid() });
        if (exists(io, runtime)) return error.RuntimeAlreadyExists;
        try writeJson(init, try path(a, evidence, "workload.json"), track);
        const config = try path(a, evidence, "track.json");
        try writeJson(init, config, .{ .schema = "snowman-config/v3", .backend = .{ .driver = "headless", .input = "none", .headless_outputs = @as(u8, 1) }, .features = .{ .xwayland = false }, .renderer = .{ .render_node = track.render_node }, .session = .{ .publish_environment = false }, .outputs = .{.{ .name = "HEADLESS-1", .mode = .{ .width = track.width, .height = track.height, .refresh_mhz = track.refresh_mhz }, .at = .{ .x = @as(i32, 0), .y = @as(i32, 0) } }} });
        const log = try Io.Dir.cwd().createFile(io, try path(a, evidence, "snowman.log"), .{ .exclusive = true });
        defer log.close(io);
        var session = try process.Child.spawn(io, .{ .argv = &.{ snowman, "session", "run", "--directory", runtime, "--config", config }, .stdin = .ignore, .stdout = .{ .file = log }, .stderr = .{ .file = log } });
        var drained = false;
        var runtime_collected = false;
        defer if (drained and !runtime_collected) Io.Dir.cwd().deleteTree(io, runtime) catch |err| std.log.err("runtime cleanup: {t}", .{err});
        errdefer {
            if (retire(io, &session)) |_| {
                drained = true;
            } else |err| std.log.err("session cleanup: {t}; retained {s}", .{ err, runtime });
        }
        const attachment_name = try path(a, runtime, "attachment.json");
        try waitFile(io, attachment_name, 300);
        const attachment = try readJson(init, Attachment, attachment_name);
        var env = try init.environ_map.clone(a);
        defer env.deinit();
        for ([_][]const u8{ "DISPLAY", "WAYLAND_SOCKET", "XDG_ACTIVATION_TOKEN", "DESKTOP_STARTUP_ID", "SSH_AUTH_SOCK", "PULSE_SERVER", "PIPEWIRE_REMOTE" }) |key| {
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
        const self = try std.process.executablePathAlloc(io, a);
        const config_args = try configure(init, horse, evidence, runtime);
        const argv = try std.mem.concat(a, []const u8, &.{ &.{binary}, config_args, arguments, &.{ self, "runner", evidence, zoo } });
        const horse_log = try Io.Dir.cwd().createFile(io, try path(a, evidence, "horse.log"), .{ .exclusive = true });
        defer horse_log.close(io);
        const start = Io.Clock.awake.now(io);
        var child = try process.Child.spawn(io, .{ .argv = argv, .environ_map = &env, .stdin = .ignore, .stdout = .{ .file = horse_log }, .stderr = .{ .file = horse_log } });
        errdefer retire(io, &child) catch |err| std.log.err("horse cleanup: {t}", .{err});
        const ready_name = try path(a, evidence, "ready.json");
        for (0..300) |_| {
            try checkInterrupted();
            if (exists(io, ready_name)) break;
            if (try ready(&child, 0)) return error.HorseExited;
            try io.sleep(.fromMilliseconds(50), .awake);
        } else return error.Deadline;
        const startup_ms: i64 = @intCast(start.durationTo(Io.Clock.awake.now(io)).toMilliseconds());

        try io.sleep(.fromMilliseconds(750), .awake);
        if (try ready(&child, 0)) return error.HorseExited;
        var windows = try process.runBounded(a, io, &.{ snowman, "--session", attachment_name, "window", "list", "--mapped" }, evidence, null, .fromSeconds(3), null, .{});
        defer windows.deinit(a);
        if (windows.timed_out or windows.truncated or windows.term == null or !windows.term.?.success()) return error.WindowQueryFailed;
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try path(a, evidence, "window.json"), .data = windows.stdout });
        const window_list = try std.json.parseFromSlice(struct { ok: bool, data: []const struct { geometry: struct { x: i32, y: i32, width: u32, height: u32 } } }, a, windows.stdout, .{ .ignore_unknown_fields = true });
        if (!window_list.value.ok or window_list.value.data.len != 1) return error.WindowAdmission;
        const rect = window_list.value.data[0].geometry;
        if (rect.x != 0 or rect.y != 0 or rect.width != track.width or rect.height != track.height) return error.WindowGeometry;
        const idle = try sample(init, child.pid, start);
        const done = try path(a, evidence, "done");
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try path(a, evidence, "go"), .data = "" });
        var samples: [150]Sample = undefined;
        var count: usize = 0;
        for (&samples) |*item| {
            try checkInterrupted();
            if (exists(io, done)) break;
            if (try ready(&child, 0)) return error.HorseExited;
            item.* = try sample(init, child.pid, start);
            count += 1;
            try io.sleep(.fromMilliseconds(100), .awake);
        }
        if (!exists(io, done) or count == 0) return error.ProducerTimeout;
        const producer = try readJson(init, Producer, try path(a, evidence, "producer.json"));
        const geometry = try readJson(init, Geometry, try path(a, evidence, "geometry.json"));
        if (producer.frames != track.frames or producer.cols != track.cols or producer.rows != track.rows or
            producer.writes != @as(u64, track.frames) * track.dose or producer.target_fps != @as(f64, @floatFromInt(track.fps)) or
            !std.math.isFinite(producer.actual_fps) or producer.actual_fps <= 0 or producer.oracle_sha256.len != 64) return error.InvalidProducerReceipt;
        try io.sleep(.fromMilliseconds(750), .awake);
        const loaded = try sample(init, child.pid, start);
        const gpu_memory = try gpuMemory(init, child.pid, evidence);
        const actual_exe = try std.fmt.allocPrint(a, "/proc/{d}/exe", .{child.pid});
        const actual_hash = try digest(io, actual_exe);
        const producer_hash = try digest(io, zoo);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try path(a, evidence, "release"), .data = "" });
        if (!try ready(&child, 5000)) return error.HorseDidNotExit;
        if (!(try child.wait(io)).success()) return error.HorseFailed;
        try retire(io, &session);
        drained = true;
        try Io.Dir.cwd().deleteTree(io, runtime);
        runtime_collected = true;
        const result: Result = .{ .horse = horse, .executable = binary, .track = track, .geometry = geometry, .startup_ms = startup_ms, .clock_ticks_per_second = linux.getauxval(std.elf.AT.CLKTCK), .executable_sha256 = actual_hash, .producer_sha256 = producer_hash, .pid = child.pid, .idle = idle, .active = samples[0..count], .loaded = loaded, .gpu_framebuffer_mib = gpu_memory, .active_cpu_core_percent = activeCpu(samples[0..count], linux.getauxval(std.elf.AT.CLKTCK)), .producer = producer };
        try writeJson(init, try path(a, evidence, "result.json"), result);
        const encoded = try std.json.Stringify.valueAlloc(a, result, .{});
        try Io.File.stdout().writeStreamingAll(io, encoded);
        try Io.File.stdout().writeStreamingAll(io, "\n");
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
            .doctor => try doctor(init),
            .race => try Race.cohort(init, call),
            .run => try Race.run(init, call.argument(0).?.asEnum(Horse).?, call.argument(1).?.text, call.argument(2).?.text, try Track.fromInvocation(call), if (call.option("binary")) |value| value.text else null),
            .runner => try runner(init, call.argument(0).?.text, call.argument(1).?.text),
        },
        else => return error.InvalidArguments,
    }
}

test "proc receipts reject missing measurements and parse process names with parentheses" {
    try std.testing.expectEqual(Memory{ .pss_kib = 12, .rss_kib = 30, .swap_kib = 0 }, try memory("Rss: 30 kB\nPss: 12 kB\nSwap: 0 kB\n"));
    try std.testing.expectError(error.IncompleteMemorySample, memory("Pss: 0 kB\n"));
    try std.testing.expectEqual(@as(u64, 30), try cpuTicks("12 (horse ) one) S 1 2 3 4 5 6 7 8 9 10 11 19 0"));
    try std.testing.expectError(error.InvalidStat, cpuTicks("broken"));
}

test "track admission bounds dimensions and producer deadline" {
    try (Track{}).validate();
    try std.testing.expectError(error.TrackLimit, (Track{ .frames = 601 }).validate());
    try std.testing.expectError(error.TrackLimit, (Track{ .cols = 65535, .rows = 65535 }).validate());
    try std.testing.expectError(error.TrackLimit, (Track{ .width = 4097 }).validate());
    try std.testing.expectError(error.TrackLimit, (Track{ .fps = 0 }).validate());
}
