//! Samples bounded Linux process identities and summarizes stable CPU intervals.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const max_processes = 64;
const max_threads = 256;

/// Byte ownership is reported in KiB, preserving unavailable kernel fields.
pub const Memory = struct {
    pss_kib: u64,
    rss_kib: u64,
    swap_kib: u64,
    anonymous_kib: ?u64 = null,
    private_clean_kib: ?u64 = null,
    private_dirty_kib: ?u64 = null,
    pss_anon_kib: ?u64 = null,
    pss_file_kib: ?u64 = null,
    anon_huge_pages_kib: ?u64 = null,
};

/// Thread count and lifetime context-switch counters from proc status.
pub const Status = struct {
    threads: u32,
    voluntary_context_switches: u64,
    nonvoluntary_context_switches: u64,
};

/// Exact observed member of the terminal process tree.
pub const TreeMember = struct {
    pid: i32,
    comm: []const u8,
    start_ticks: u64,
    cpu_ticks: u64,
    memory: Memory,
    status: Status,
};

/// Aggregated memory and members of one complete bounded tree observation.
pub const Tree = struct {
    pss_kib: u64,
    rss_kib: u64,
    swap_kib: u64,
    anonymous_kib: ?u64,
    private_clean_kib: ?u64,
    private_dirty_kib: ?u64,
    pss_anon_kib: ?u64,
    pss_file_kib: ?u64,
    anon_huge_pages_kib: ?u64,
    status: Status,
    members: []const TreeMember,
};

/// Root sample and an optional complete tree measured at its associated time.
pub const Sample = struct {
    elapsed_ms: i64,
    pss_kib: u64,
    rss_kib: u64,
    swap_kib: u64,
    anonymous_kib: ?u64,
    private_clean_kib: ?u64,
    private_dirty_kib: ?u64,
    pss_anon_kib: ?u64,
    pss_file_kib: ?u64,
    anon_huge_pages_kib: ?u64,
    cpu_ticks: u64,
    status: Status,
    tree: ?Tree,
    tree_error: ?[]const u8,
};

const Stat = struct { comm: []const u8, cpu_ticks: u64, start_ticks: u64 };

fn memory(bytes: []const u8) !Memory {
    var result: Memory = .{ .pss_kib = 0, .rss_kib = 0, .swap_kib = 0 };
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
        } else {
            inline for (.{ .{ "Anonymous:", "anonymous_kib" }, .{ "Private_Clean:", "private_clean_kib" }, .{ "Private_Dirty:", "private_dirty_kib" }, .{ "Pss_Anon:", "pss_anon_kib" }, .{ "Pss_File:", "pss_file_kib" }, .{ "AnonHugePages:", "anon_huge_pages_kib" } }) |pair| {
                if (std.mem.eql(u8, key, pair[0])) @field(result, pair[1]) = try std.fmt.parseInt(u64, value, 10);
            }
        }
    }
    if (found != 7) return error.IncompleteMemorySample;
    return result;
}

fn status(bytes: []const u8) !Status {
    var result: Status = .{ .threads = 0, .voluntary_context_switches = 0, .nonvoluntary_context_switches = 0 };
    var found: u8 = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const key = fields.next() orelse continue;
        const value = fields.next() orelse continue;
        if (std.mem.eql(u8, key, "Threads:")) {
            result.threads = try std.fmt.parseInt(u32, value, 10);
            found |= 1;
        } else if (std.mem.eql(u8, key, "voluntary_ctxt_switches:")) {
            result.voluntary_context_switches = try std.fmt.parseInt(u64, value, 10);
            found |= 2;
        } else if (std.mem.eql(u8, key, "nonvoluntary_ctxt_switches:")) {
            result.nonvoluntary_context_switches = try std.fmt.parseInt(u64, value, 10);
            found |= 4;
        }
    }
    if (found != 7 or result.threads == 0) return error.IncompleteStatusSample;
    return result;
}

fn stat(bytes: []const u8) !Stat {
    const begin = std.mem.indexOfScalar(u8, bytes, '(') orelse return error.InvalidStat;
    const end = std.mem.lastIndexOfScalar(u8, bytes, ')') orelse return error.InvalidStat;
    if (begin >= end) return error.InvalidStat;
    var fields = std.mem.tokenizeScalar(u8, bytes[end + 1 ..], ' ');
    // zig-audit: acknowledge discard
    // reason: Skip kernel stat fields 3 through 13 before utime and stime.
    for (0..11) |_| _ = fields.next() orelse return error.InvalidStat;
    const user = try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidStat, 10);
    const system = try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidStat, 10);
    // zig-audit: acknowledge discard
    // reason: Skip fields 16 through 21 before exact starttime.
    for (0..6) |_| _ = fields.next() orelse return error.InvalidStat;
    const started = try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidStat, 10);
    return .{ .comm = bytes[begin + 1 .. end], .cpu_ticks = try std.math.add(u64, user, system), .start_ticks = started };
}

/// Read a proc pseudo-file through a bounded streaming buffer.
pub fn readProc(io: Io, name: []const u8, buffer: []u8) ![]const u8 {
    const file = try Io.Dir.cwd().openFile(io, name, .{});
    defer file.close(io);
    var stream = file.readerStreaming(io, &.{});
    const count = try stream.interface.readSliceShort(buffer);
    if (count == buffer.len) return error.ProcReceiptTooLarge;
    return buffer[0..count];
}

fn readMember(a: Allocator, io: Io, pid: i32) !TreeMember {
    var name: [128]u8 = undefined;
    var buffer: [8192]u8 = undefined;
    const stat_name = try std.fmt.bufPrint(&name, "/proc/{d}/stat", .{pid});
    const before = (try stat(try readProc(io, stat_name, &buffer))).start_ticks;
    const memory_name = try std.fmt.bufPrint(&name, "/proc/{d}/smaps_rollup", .{pid});
    const mem = try memory(try readProc(io, memory_name, &buffer));
    const status_name = try std.fmt.bufPrint(&name, "/proc/{d}/status", .{pid});
    const state = try status(try readProc(io, status_name, &buffer));
    const after_name = try std.fmt.bufPrint(&name, "/proc/{d}/stat", .{pid});
    const after = try stat(try readProc(io, after_name, &buffer));
    if (before != after.start_ticks) return error.ProcessIdentityChanged;
    return .{ .pid = pid, .comm = try a.dupe(u8, after.comm), .start_ticks = after.start_ticks, .cpu_ticks = after.cpu_ticks, .memory = mem, .status = state };
}

fn appendChildren(io: Io, pid: i32, pids: *[max_processes]i32, count: *usize) !void {
    var name: [128]u8 = undefined;
    var buffer: [8192]u8 = undefined;
    const task_name = try std.fmt.bufPrint(&name, "/proc/{d}/task", .{pid});
    var tasks = try Io.Dir.cwd().openDir(io, task_name, .{ .iterate = true });
    defer tasks.close(io);
    var iterator = tasks.iterate();
    for (0..max_threads) |_| {
        const entry = (try iterator.next(io)) orelse return;
        const tid = std.fmt.parseInt(i32, entry.name, 10) catch continue;
        const children_name = try std.fmt.bufPrint(&name, "/proc/{d}/task/{d}/children", .{ pid, tid });
        var children = std.mem.tokenizeAny(u8, try readProc(io, children_name, &buffer), " \n");
        while (children.next()) |text| {
            const child = try std.fmt.parseInt(i32, text, 10);
            if (child <= 0) return error.InvalidChild;
            if (std.mem.indexOfScalar(i32, pids[0..count.*], child) != null) continue;
            if (count.* == pids.len) return error.TreeLimit;
            pids[count.*] = child;
            count.* += 1;
        }
    }
    return error.ThreadLimit;
}

fn sumOptional(left: ?u64, right: ?u64) !?u64 {
    return try std.math.add(u64, left orelse return null, right orelse return null);
}

fn less(_: void, left: TreeMember, right: TreeMember) bool {
    return left.pid < right.pid;
}

fn treeMemory(a: Allocator, io: Io, root: TreeMember) !Tree {
    var pids: [max_processes]i32 = undefined;
    pids[0] = root.pid;
    var count: usize = 1;
    for (0..pids.len) |index| {
        if (index == count) break;
        try appendChildren(io, pids[index], &pids, &count);
    }
    const members = try a.alloc(TreeMember, count);
    members[0] = root;
    var total = root.memory;
    var state = root.status;
    for (pids[1..count], members[1..]) |pid, *member| {
        member.* = try readMember(a, io, pid);
        inline for (.{ "pss_kib", "rss_kib", "swap_kib" }) |field| {
            @field(total, field) = try std.math.add(u64, @field(total, field), @field(member.memory, field));
        }
        inline for (.{ "anonymous_kib", "private_clean_kib", "private_dirty_kib", "pss_anon_kib", "pss_file_kib", "anon_huge_pages_kib" }) |field| {
            @field(total, field) = try sumOptional(@field(total, field), @field(member.memory, field));
        }
        state.threads = try std.math.add(u32, state.threads, member.status.threads);
        state.voluntary_context_switches = try std.math.add(u64, state.voluntary_context_switches, member.status.voluntary_context_switches);
        state.nonvoluntary_context_switches = try std.math.add(u64, state.nonvoluntary_context_switches, member.status.nonvoluntary_context_switches);
    }
    std.mem.sortUnstable(TreeMember, members, {}, less);
    return .{
        .pss_kib = total.pss_kib,
        .rss_kib = total.rss_kib,
        .swap_kib = total.swap_kib,
        .anonymous_kib = total.anonymous_kib,
        .private_clean_kib = total.private_clean_kib,
        .private_dirty_kib = total.private_dirty_kib,
        .pss_anon_kib = total.pss_anon_kib,
        .pss_file_kib = total.pss_file_kib,
        .anon_huge_pages_kib = total.anon_huge_pages_kib,
        .status = state,
        .members = members,
    };
}

/// Read one terminal root and its bounded descendant tree. Missing trees
/// retain the exact failure instead of substituting zero memory.
pub fn sample(init: std.process.Init, pid: i32, start: Io.Timestamp) !Sample {
    const a = init.arena.allocator();
    const root = try readMember(a, init.io, pid);
    var failure: ?[]const u8 = null;
    const tree = treeMemory(a, init.io, root) catch |err| blk: {
        failure = @errorName(err);
        break :blk null;
    };
    return .{
        .elapsed_ms = @intCast(start.durationTo(Io.Clock.awake.now(init.io)).toMilliseconds()),
        .pss_kib = root.memory.pss_kib,
        .rss_kib = root.memory.rss_kib,
        .swap_kib = root.memory.swap_kib,
        .anonymous_kib = root.memory.anonymous_kib,
        .private_clean_kib = root.memory.private_clean_kib,
        .private_dirty_kib = root.memory.private_dirty_kib,
        .pss_anon_kib = root.memory.pss_anon_kib,
        .pss_file_kib = root.memory.pss_file_kib,
        .anon_huge_pages_kib = root.memory.anon_huge_pages_kib,
        .cpu_ticks = root.cpu_ticks,
        .status = root.status,
        .tree = tree,
        .tree_error = failure,
    };
}

fn treeDelta(before: Tree, after: Tree) ?u64 {
    if (before.members.len != after.members.len) return null;
    var delta: u64 = 0;
    for (before.members, after.members) |a, b| {
        if (a.pid != b.pid or a.start_ticks != b.start_ticks or b.cpu_ticks < a.cpu_ticks) return null;
        delta = std.math.add(u64, delta, b.cpu_ticks - a.cpu_ticks) catch return null;
    }
    return delta;
}

/// Weighted CPU usage across the admitted stable intervals.
pub const Cpu = struct {
    valid_intervals: u32 = 0,
    measured_ms: u64 = 0,
    mean_core_percent: ?f64 = null,
    peak_core_percent: ?f64 = null,
    mean_machine_percent: ?f64 = null,
    peak_machine_percent: ?f64 = null,
};

fn percent(ticks: u64, ms: u64, hz: usize) f64 {
    std.debug.assert(ms > 0 and hz > 0);
    return @as(f64, @floatFromInt(ticks)) * 100_000 / @as(f64, @floatFromInt(hz)) / @as(f64, @floatFromInt(ms));
}

fn cpu(samples: []const Sample, hz: usize, cpus: ?usize, tree: bool) Cpu {
    var result: Cpu = .{};
    if (samples.len < 2 or hz == 0) return result;
    var ticks: u64 = 0;
    var peak: f64 = 0;
    for (samples[0 .. samples.len - 1], samples[1..]) |a, b| {
        if (b.elapsed_ms <= a.elapsed_ms) continue;
        const delta = if (tree) blk: {
            break :blk treeDelta(a.tree orelse continue, b.tree orelse continue) orelse continue;
        } else blk: {
            if (b.cpu_ticks < a.cpu_ticks) continue;
            break :blk b.cpu_ticks - a.cpu_ticks;
        };
        const ms: u64 = @intCast(b.elapsed_ms - a.elapsed_ms);
        ticks = std.math.add(u64, ticks, delta) catch return .{};
        result.measured_ms += ms;
        result.valid_intervals += 1;
        peak = @max(peak, percent(delta, ms, hz));
    }
    if (result.valid_intervals == 0) return result;
    result.mean_core_percent = percent(ticks, result.measured_ms, hz);
    result.peak_core_percent = peak;
    if (cpus) |count| if (count > 0) {
        result.mean_machine_percent = result.mean_core_percent.? / @as(f64, @floatFromInt(count));
        result.peak_machine_percent = peak / @as(f64, @floatFromInt(count));
    };
    return result;
}

/// Observed high-water resource figures; missing kernel counters stay null.
pub const Peaks = struct {
    samples: u32 = 0,
    pss_kib: u64 = 0,
    rss_kib: u64 = 0,
    swap_kib: u64 = 0,
    anonymous_kib: ?u64 = null,
    private_dirty_kib: ?u64 = null,
    threads: u32 = 0,
    processes: u32 = 0,
};

fn addPeak(current: ?u64, value: ?u64) ?u64 {
    return if (value) |present| @max(current orelse 0, present) else current;
}

fn peakSample(peaks: *Peaks, observation: Sample, tree: bool) void {
    if (tree) {
        const value = observation.tree orelse return;
        peaks.samples += 1;
        peaks.pss_kib = @max(peaks.pss_kib, value.pss_kib);
        peaks.rss_kib = @max(peaks.rss_kib, value.rss_kib);
        peaks.swap_kib = @max(peaks.swap_kib, value.swap_kib);
        peaks.anonymous_kib = addPeak(peaks.anonymous_kib, value.anonymous_kib);
        peaks.private_dirty_kib = addPeak(peaks.private_dirty_kib, value.private_dirty_kib);
        peaks.threads = @max(peaks.threads, value.status.threads);
        peaks.processes = @max(peaks.processes, @as(u32, @intCast(value.members.len)));
    } else {
        peaks.samples += 1;
        peaks.pss_kib = @max(peaks.pss_kib, observation.pss_kib);
        peaks.rss_kib = @max(peaks.rss_kib, observation.rss_kib);
        peaks.swap_kib = @max(peaks.swap_kib, observation.swap_kib);
        peaks.anonymous_kib = addPeak(peaks.anonymous_kib, observation.anonymous_kib);
        peaks.private_dirty_kib = addPeak(peaks.private_dirty_kib, observation.private_dirty_kib);
        peaks.threads = @max(peaks.threads, observation.status.threads);
        peaks.processes = 1;
    }
}

/// Distinguishes root CPU and stable tree CPU from memory peaks.
pub const Summary = struct {
    root_peaks: Peaks,
    tree_peaks: ?Peaks,
    root_cpu: Cpu,
    tree_cpu: Cpu,
    logical_cpus: ?usize,
};

/// Include startup/loaded memory samples, and only active work CPU intervals.
pub fn summarize(idle: Sample, active: []const Sample, loaded: Sample, hz: usize) Summary {
    var root: Peaks = .{};
    var tree: Peaks = .{};
    peakSample(&root, idle, false);
    peakSample(&tree, idle, true);
    for (active) |observation| {
        peakSample(&root, observation, false);
        peakSample(&tree, observation, true);
    }
    peakSample(&root, loaded, false);
    peakSample(&tree, loaded, true);
    const cpus = std.Thread.getCpuCount() catch null;
    return .{ .root_peaks = root, .tree_peaks = if (tree.samples != 0) tree else null, .root_cpu = cpu(active, hz, cpus, false), .tree_cpu = cpu(active, hz, cpus, true), .logical_cpus = cpus };
}

test "proc receipts reject missing measurements and parse process names with parentheses" {
    try std.testing.expectEqual(Memory{ .pss_kib = 12, .rss_kib = 30, .swap_kib = 0, .anonymous_kib = 4 }, try memory("Rss: 30 kB\nPss: 12 kB\nSwap: 0 kB\nAnonymous: 4 kB\n"));
    try std.testing.expectError(error.IncompleteMemorySample, memory("Pss: 0 kB\n"));
    const value = try stat("12 (horse ) one) S 1 2 3 4 5 6 7 8 9 10 11 19 0 0 0 0 0 0 77");
    try std.testing.expectEqual(@as(u64, 30), value.cpu_ticks);
    try std.testing.expectEqual(@as(u64, 77), value.start_ticks);
    try std.testing.expectEqualStrings("horse ) one", value.comm);
    try std.testing.expectError(error.InvalidStat, stat("broken"));
}

test "tree CPU requires stable identities and nondecreasing counters" {
    const mem: Memory = .{ .pss_kib = 10, .rss_kib = 20, .swap_kib = 0 };
    const state: Status = .{ .threads = 1, .voluntary_context_switches = 0, .nonvoluntary_context_switches = 0 };
    const before_members = [_]TreeMember{.{ .pid = 7, .comm = "horse", .start_ticks = 11, .cpu_ticks = 20, .memory = mem, .status = state }};
    var after_members = before_members;
    const before: Tree = .{ .pss_kib = 10, .rss_kib = 20, .swap_kib = 0, .anonymous_kib = null, .private_clean_kib = null, .private_dirty_kib = null, .pss_anon_kib = null, .pss_file_kib = null, .anon_huge_pages_kib = null, .status = state, .members = &before_members };
    var after = before;
    after.members = &after_members;
    after_members[0].cpu_ticks = 30;
    try std.testing.expectEqual(@as(?u64, 10), treeDelta(before, after));
    after_members[0].start_ticks = 12;
    try std.testing.expectEqual(@as(?u64, null), treeDelta(before, after));
    after_members[0].start_ticks = 11;
    after_members[0].cpu_ticks = 19;
    try std.testing.expectEqual(@as(?u64, null), treeDelta(before, after));
    after.members = &.{};
    try std.testing.expectEqual(@as(?u64, null), treeDelta(before, after));
}
