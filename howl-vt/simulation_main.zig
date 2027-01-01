const std = @import("std");
const protocol = @import("simulation/protocol.zig");
const scrollback = @import("simulation/scrollback.zig");

// Proof statement: this root runs deterministic VT-owned protocol and scrollback
// simulation workloads with replayable seeds; it is not a unit test.

const Simulation = enum {
    smoke,
    protocol,
    scrollback,
};

const EventMax = u32;

const CLIArgs = struct {
    simulation: Simulation,
    seed: ?u64 = null,
    events_max: ?EventMax = null,
};

/// Runs the selected deterministic VT simulation.
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const argv = try init.minimal.args.toSlice(arena);

    const cli_args = try parseArgs(argv);

    switch (cli_args.simulation) {
        .smoke => try mainSmoke(gpa),
        .protocol => try mainProtocol(gpa, cli_args),
        .scrollback => try mainScrollback(gpa, cli_args),
    }
}

fn mainSmoke(gpa: std.mem.Allocator) !void {
    try scrollback.verifyCanonicalCopyRefusal(gpa);
    const seeds = [_]u64{
        0x1111111111111111,
        0x2222222222222222,
        0x3333333333333333,
    };

    for (seeds) |seed| {
        try scrollback.runCanonicalPreservation(gpa, seed, scrollback.defaultPreservationOptions(64));
    }
    try protocol.runSmoke(gpa);
}

fn mainProtocol(gpa: std.mem.Allocator, cli_args: CLIArgs) !void {
    const seed = cli_args.seed orelse 0x70726f746f636f6c;

    try protocol.runDeterminism(gpa, seed, protocol.defaultOptions(cli_args.events_max));
}

fn mainScrollback(gpa: std.mem.Allocator, cli_args: CLIArgs) !void {
    const seed = cli_args.seed orelse 0x7363726f6c6c6261;

    try scrollback.runCanonicalPreservation(gpa, seed, scrollback.defaultPreservationOptions(cli_args.events_max));
}

fn parseArgs(argv: []const [:0]const u8) !CLIArgs {
    var result = CLIArgs{ .simulation = .smoke };
    var positional: [2][]const u8 = undefined;
    var positional_len: usize = 0;

    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--events-max") or std.mem.startsWith(u8, arg, "--events-max=")) {
            if (result.events_max != null) return error.DuplicateEventsMax;
            const value = if (arg.len == "--events-max".len) separate: {
                i += 1;
                if (i >= argv.len) return error.MissingEventsMax;
                break :separate argv[i];
            } else arg["--events-max=".len..];
            result.events_max = std.fmt.parseUnsigned(EventMax, value, 10) catch return error.InvalidEventsMax;
            continue;
        }
        if (positional_len >= positional.len) return error.InvalidArguments;
        positional[positional_len] = arg;
        positional_len += 1;
    }

    if (positional_len > 0) {
        result.simulation = std.meta.stringToEnum(Simulation, positional[0]) orelse return error.UnknownSimulation;
    }
    if (result.simulation == .smoke and positional_len > 1) return error.SmokeUsesFixedWorkload;
    if (result.events_max) |count| {
        // Protocol reserves 16 bytes per op in each of 32 cases. Scrollback
        // reflows and hashes the warmed history on every churn step.
        const limit: EventMax = switch (result.simulation) {
            .smoke => return error.SmokeUsesFixedWorkload,
            .protocol => 4096,
            .scrollback => 512,
        };
        if (count == 0 or count > limit) return error.InvalidEventsMax;
    }
    if (positional_len == 2) result.seed = try scrollback.parseSeed(positional[1]);
    return result;
}

test "simulation accepts exact workload boundaries without clamping" {
    const expectError = std.testing.expectError;
    try std.testing.expectEqual(@as(?EventMax, 4096), (try parseArgs(&.{ "sim", "protocol", "--events-max=4096" })).events_max);
    try std.testing.expectEqual(@as(?EventMax, 512), (try parseArgs(&.{ "sim", "scrollback", "--events-max", "512" })).events_max);
    try expectError(error.InvalidEventsMax, parseArgs(&.{ "sim", "protocol", "--events-max", "4097" }));
    try expectError(error.InvalidEventsMax, parseArgs(&.{ "sim", "scrollback", "--events-max=513" }));
    for ([_][:0]const u8{ "protocol", "scrollback" }) |lane| {
        try expectError(error.InvalidEventsMax, parseArgs(&.{ "sim", lane, "--events-max=0" }));
        try expectError(error.InvalidEventsMax, parseArgs(&.{ "sim", lane, "--events-max", "4294967295" }));
    }
    try expectError(error.SmokeUsesFixedWorkload, parseArgs(&.{ "sim", "smoke", "--events-max=1" }));
    try expectError(error.DuplicateEventsMax, parseArgs(&.{ "sim", "protocol", "--events-max=1", "--events-max", "2" }));
}
