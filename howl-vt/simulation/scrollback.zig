const std = @import("std");
const terminal_mod = @import("../src/howl_vt.zig");

// Shared VT simulation helper for scrollback churn. Workloads use deterministic
// seeded input space with explicit preservation claims.

const Terminal = terminal_mod.Terminal;

/// Minimum row count used by the scrollback simulation.
pub const RowsMin: u16 = 1;
/// Minimum column count used by the scrollback simulation.
pub const ColsMin: u16 = 1;
/// Maximum row count used by the scrollback simulation.
pub const RowsMax: u16 = 80;
/// Maximum column count used by the scrollback simulation.
pub const ColsMax: u16 = 220;

const BurstCount = u32;
const ScenarioOpCount = u32;

/// One bounded generated screen/history operation.
pub const ChurnStep = union(enum) {
    resize: struct { rows: u16, cols: u16 },
    zoom_jitter: struct {
        start_rows: u16,
        start_cols: u16,
        end_rows: u16,
        end_cols: u16,
        steps: u8,
    },
};

/// Copied canonical geometry and content facts for divergence diagnostics.
pub const CoreStateSummary = struct {
    rows: u16,
    cols: u16,
    history_count: u32,
};

/// Bounds canonical-content preservation and geometry churn.
pub const PreservationOptions = struct {
    initial_rows: u16 = 24,
    initial_cols: u16 = 80,
    history_capacity: u16 = 4096,
    warmup_bursts: BurstCount = 320,
    churn_ops: ScenarioOpCount = 400,
};

/// Proves canonical content survives bounded seeded geometry/history churn.
pub fn runCanonicalPreservation(allocator: std.mem.Allocator, seed: u64, options: PreservationOptions) !void {
    var phase: enum { initialization, warmup, baseline, churn, restore } = .initialization;
    var event: u32 = 0;
    errdefer std.debug.print(
        "scrollback simulation failed seed={d} phase={t} event={d} options={any}\nreplay: zig build sim -- scrollback {d} --events-max {d}\n",
        .{ seed, phase, event, options, seed, options.churn_ops },
    );
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();

    var vt = try Terminal.initWithHistory(
        allocator,
        options.initial_rows,
        options.initial_cols,
        options.history_capacity,
    );
    defer vt.deinit();

    phase = .warmup;
    var line_idx: BurstCount = 0;
    while (line_idx < options.warmup_bursts) : (line_idx += 1) {
        event = line_idx;
        try applyWriteBurst(&vt, rand);
    }

    phase = .baseline;
    event = options.warmup_bursts;
    const before = try canonicalLogicalHash(allocator, &vt);

    phase = .churn;
    var churn_idx: ScenarioOpCount = 0;
    while (churn_idx < options.churn_ops) : (churn_idx += 1) {
        event = churn_idx;
        const pre_state = summarizeCoreState(&vt);
        const step = if (rand.boolean())
            try applyResizeStep(&vt, rand)
        else
            try applyZoomJitterStep(&vt, rand);
        const actual = try canonicalLogicalHash(allocator, &vt);
        if (actual != before) {
            logBreakpoint(churn_idx, pre_state, step, before, actual, summarizeCoreState(&vt));
            return error.CanonicalContentMismatch;
        }
    }

    phase = .restore;
    event = options.churn_ops;
    const restore_pre_state = summarizeCoreState(&vt);
    try resizeChecked(&vt, options.initial_rows, options.initial_cols);
    const restore_step: ChurnStep = .{ .resize = .{
        .rows = options.initial_rows,
        .cols = options.initial_cols,
    } };

    const after = try canonicalLogicalHash(allocator, &vt);
    if (after != before) {
        logBreakpoint(options.churn_ops, restore_pre_state, restore_step, before, after, summarizeCoreState(&vt));
        return error.CanonicalContentMismatch;
    }
}

/// Parses a decimal seed or a 40-digit hexadecimal commit identity.
pub fn parseSeed(bytes: []const u8) !u64 {
    if (bytes.len == 40) {
        const commit_hash = std.fmt.parseUnsigned(u160, bytes, 16) catch return error.InvalidSeed;
        return @truncate(commit_hash);
    }

    return std.fmt.parseUnsigned(u64, bytes, 10) catch return error.InvalidSeed;
}

/// Returns bounded preservation options with an optional event limit.
pub fn defaultPreservationOptions(events_max: ?ScenarioOpCount) PreservationOptions {
    var options: PreservationOptions = .{};
    options.churn_ops = events_max orelse options.churn_ops;
    return options;
}

fn applyWriteBurst(vt: *Terminal, rand: std.Random) !void {
    const lines = rand.uintLessThan(u8, 8) + 1;
    var line_idx: u8 = 0;
    while (line_idx < lines) : (line_idx += 1) {
        var buf: [96]u8 = undefined;
        const len = rand.uintLessThan(u8, 90) + 1;
        var i: u8 = 0;
        while (i < len) : (i += 1) {
            const cp = "0123456789abcdefXYZ+-_=./[]{}()";
            buf[@intCast(i)] = cp[@intCast(rand.uintLessThan(u8, @intCast(cp.len)))];
        }
        try feedChecked(vt, buf[0..len]);
        try feedChecked(vt, "\n");
    }
}

fn feedChecked(vt: *Terminal, bytes: []const u8) !void {
    const summary = try vt.feed(bytes);
    std.debug.assert(!summary.historyLost() or summary.stateChanged());
}

fn applyResizeStep(vt: *Terminal, rand: std.Random) !ChurnStep {
    const rows = RowsMin + rand.uintLessThan(u16, RowsMax - RowsMin + 1);
    const cols = ColsMin + rand.uintLessThan(u16, ColsMax - ColsMin + 1);
    try resizeChecked(vt, rows, cols);
    return .{ .resize = .{ .rows = rows, .cols = cols } };
}

fn applyZoomJitterStep(vt: *Terminal, rand: std.Random) !ChurnStep {
    const view = vt.semanticView(0);
    const cur_rows = view.rows;
    const cur_cols = view.cols;
    const steps = rand.uintLessThan(u8, 5) + 2;
    var end_rows = cur_rows;
    var end_cols = cur_cols;
    var i: u8 = 0;
    while (i < steps) : (i += 1) {
        const delta_rows: i16 = @as(i16, @intCast(rand.uintLessThan(u8, 7))) - 3;
        const delta_cols: i16 = @as(i16, @intCast(rand.uintLessThan(u8, 19))) - 9;
        end_rows = clampDimI16(cur_rows, delta_rows, RowsMin, RowsMax);
        end_cols = clampDimI16(cur_cols, delta_cols, ColsMin, ColsMax);
        try resizeChecked(vt, end_rows, end_cols);
    }
    try resizeChecked(vt, cur_rows, cur_cols);
    return .{ .zoom_jitter = .{
        .start_rows = cur_rows,
        .start_cols = cur_cols,
        .end_rows = end_rows,
        .end_cols = end_cols,
        .steps = steps,
    } };
}

fn clampDimI16(base: u16, delta: i16, min_v: u16, max_v: u16) u16 {
    const signed = @as(i32, @intCast(base)) + @as(i32, delta);
    const clamped = std.math.clamp(signed, @as(i32, @intCast(min_v)), @as(i32, @intCast(max_v)));
    return @intCast(clamped);
}

// Content preservation alone would also accept an ignored resize. Observe
// every requested geometry, including intermediate jitter and restoration.
fn resizeChecked(vt: *Terminal, rows: u16, cols: u16) !void {
    try vt.resize(rows, cols);
    const view = vt.semanticView(0);
    if (view.rows != rows or view.cols != cols) {
        std.debug.print("resize mismatch requested={d}x{d} observed={d}x{d}\n", .{ rows, cols, view.rows, view.cols });
        return error.ResizeGeometryMismatch;
    }
}

fn canonicalLogicalHash(allocator: std.mem.Allocator, vt: *const Terminal) !u64 {
    var h = std.hash.Wyhash.init(0xd1b54a32d192ed03);
    var output = try vt.copyLogicalOutput(allocator, 0, std.math.maxInt(u16), 1024 * 1024);
    switch (output) {
        .output => |*value| {
            defer value.deinit();
            if (value.more or value.open_line_omitted) return error.IncompleteCanonicalOutput;
            h.update(value.text);
            h.update(value.open_line);
            h.update(std.mem.asBytes(&value.open_line_omitted));
            for (value.losses) |loss| {
                h.update(std.mem.asBytes(&loss.id));
                h.update(std.mem.asBytes(&loss.byte_count));
                h.update(std.mem.asBytes(&loss.reason));
            }
        },
        .cursor_stale => return error.CanonicalCursorStale,
        .cursor_ahead => return error.CanonicalCursorAhead,
        .line_too_long => return error.CanonicalLineTooLong,
        .open_line_too_long => return error.CanonicalOpenLineTooLong,
    }
    return h.final();
}

/// Verifies the smoke oracle cannot turn an unavailable copy into a digest.
pub fn verifyCanonicalCopyRefusal(allocator: std.mem.Allocator) !void {
    var vt = try Terminal.initWithHistory(allocator, 24, 80, 4096);
    defer vt.deinit();
    try feedChecked(&vt, "oracle witness\n");
    var bytes: [0]u8 = .{};
    var unavailable = std.heap.FixedBufferAllocator.init(&bytes);
    if (canonicalLogicalHash(unavailable.allocator(), &vt)) |_| {
        return error.OracleAcceptedCopyFailure;
    } else |failure| {
        if (failure != error.OutOfMemory) return failure;
    }
}

fn summarizeCoreState(vt: *const Terminal) CoreStateSummary {
    const view = vt.semanticView(0);
    return .{
        .rows = view.rows,
        .cols = view.cols,
        .history_count = view.history_count,
    };
}

fn logBreakpoint(index: ScenarioOpCount, before: CoreStateSummary, step: ChurnStep, expected: u64, actual: u64, after: CoreStateSummary) void {
    std.debug.print(
        "scrollback simulation breakpoint at step {d}\nstate before: rows={d} cols={d} history={d}\n",
        .{
            index,
            before.rows,
            before.cols,
            before.history_count,
        },
    );
    switch (step) {
        .resize => |v| std.debug.print("step: resize rows={d} cols={d}\n", .{ v.rows, v.cols }),
        .zoom_jitter => |v| std.debug.print(
            "step: zoom_jitter start={d}x{d} last_jitter={d}x{d} steps={d} restored_to_start\n",
            .{ v.start_rows, v.start_cols, v.end_rows, v.end_cols, v.steps },
        ),
    }
    std.debug.print("expected output hash: {d}\nactual output hash: {d}\n", .{ expected, actual });
    std.debug.print(
        "state after: rows={d} cols={d} history={d}\n",
        .{
            after.rows,
            after.cols,
            after.history_count,
        },
    );
}
