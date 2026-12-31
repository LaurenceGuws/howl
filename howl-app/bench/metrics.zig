//! Resource summary for the terminal racing workload.
const std = @import("std");
const resources = @import("debug").resources;

/// Root and descendant accounting at one sample time.
pub const Sample = resources.Sample;
/// Root and descendant resource summary.
pub const Summary = resources.Summary;
/// Observe the bounded Linux process tree.
pub fn sample(init: std.process.Init, pid: i32, start: std.Io.Timestamp) !Sample {
    return resources.sample(init.io, init.arena.allocator(), pid, start);
}
/// Read a bounded proc pseudo-file.
pub const readProc = resources.readProc;
const Peaks = resources.Peaks;
const peakSample = resources.peakSample;
const cpu = resources.cpu;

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
