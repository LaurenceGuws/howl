//! Exact Snowman workspace admission for a physical benchmark.
//! The operator owns cooperative scope acceptance; benchmarks borrow it.
const std = @import("std");
const process = @import("process");
const Io = std.Io;

/// Exact operator-accepted scope for a physical Snowman workspace.
pub const Scope = struct {
    workspace: u64,
    agent: []const u8,
    socket: []const u8,
    incarnation: []const u8,
    monitor: []const u8,

    /// Reject ambiguous selectors before contacting a physical compositor.
    pub fn validate(self: Scope) !void {
        if (self.workspace == 0 or self.agent.len == 0 or self.monitor.len == 0 or
            !std.fs.path.isAbsolute(self.socket) or self.incarnation.len != 32) return error.InvalidPhysicalScope;
        for (self.incarnation) |byte| if (!std.ascii.isHex(byte)) return error.InvalidPhysicalScope;
    }

    /// Use a scoped Wayland connection, with no ambient display fallback.
    pub fn launch(self: Scope, a: std.mem.Allocator, snowman: []const u8, program: []const []const u8) ![]const []const u8 {
        const workspace = try std.fmt.allocPrint(a, "{d}", .{self.workspace});
        return std.mem.concat(a, []const u8, &.{ &.{ snowman, "--socket", self.socket, "--expect-incarnation", self.incarnation, "launch", "workspace", workspace, "--agent", self.agent, "--" }, program });
    }
};

/// Exact logical output work area, including the operator's panel reservation.
pub const Rect = struct { x: i32, y: i32, width: u32, height: u32 };

/// Physical output identity and its immutable admission for one trial.
pub const Placement = struct {
    revision: u64,
    output: u64,
    registration: u64,
    width: u32,
    height: u32,
    refresh_mhz: u32,
    work_area: Rect,
};

const Snapshot = struct {
    ok: bool,
    data: struct {
        incarnation_id: []const u8,
        display_revision: u64,
        lock: struct { phase: []const u8 },
        agents: []const struct { name: []const u8, registration_id: u64, selected_workspace_id: ?u64, controlled_workspace_ids: []const u64, focused_window: ?u64 },
        workspaces: []const struct { id: u64, window_count: u32, mapped_window_count: u32, presented_output_id: ?u64 },
        outputs: []const struct { id: u64, work_area: Rect, scale: struct { numerator: u32, denominator: u32 }, presented_workspace_id: ?u64 },
        monitors: []const struct { logical_output_id: ?u64, name: []const u8, enabled: bool, width_px: u32, height_px: u32, refresh_mhz: u32 },
        windows: []const struct { id: u64, workspace_id: ?u64, output_id: ?u64, mapped: bool, geometry: Rect, mode: []const u8 },
    },
};

fn command(init: std.process.Init, snowman: []const u8, scope: Scope, argv: []const []const u8) ![]u8 {
    const a = init.arena.allocator();
    const args = try std.mem.concat(a, []const u8, &.{ &.{ snowman, "--socket", scope.socket, "--expect-incarnation", scope.incarnation }, argv });
    var result = try process.runBounded(a, init.io, args, "/", null, .fromSeconds(3), null, .{ .stdout = 256 * 1024, .stderr = 16 * 1024 });
    defer result.deinit(a);
    if (result.timed_out or result.truncated or result.term == null or !result.term.?.success()) return error.SnowmanCommandFailed;
    return a.dupe(u8, result.stdout);
}

fn snapshot(init: std.process.Init, snowman: []const u8, scope: Scope, receipt: []const u8) !Snapshot {
    const a = init.arena.allocator();
    const bytes = try command(init, snowman, scope, &.{ "desktop", "get" });
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = receipt, .data = bytes });
    const parsed = try std.json.parseFromSlice(Snapshot, a, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    if (!parsed.value.ok or !std.mem.eql(u8, parsed.value.data.incarnation_id, scope.incarnation) or !std.mem.eql(u8, parsed.value.data.lock.phase, "unlocked")) return error.PhysicalSessionUnavailable;
    return parsed.value;
}

fn placement(state: Snapshot, scope: Scope, expected_windows: u32) !Placement {
    const agent = for (state.data.agents) |agent| {
        if (std.mem.eql(u8, agent.name, scope.agent)) break agent;
    } else return error.PhysicalAgentMissing;
    if (agent.selected_workspace_id != scope.workspace or std.mem.indexOfScalar(u64, agent.controlled_workspace_ids, scope.workspace) == null) return error.PhysicalControlMissing;
    const workspace = for (state.data.workspaces) |ws| {
        if (ws.id == scope.workspace) break ws;
    } else return error.PhysicalWorkspaceMissing;
    if (workspace.window_count != expected_windows or workspace.mapped_window_count != expected_windows) return error.PhysicalWorkspaceOccupied;
    const output = for (state.data.outputs) |output| {
        if (output.id == workspace.presented_output_id) break output;
    } else return error.PhysicalOutputMissing;
    if (output.presented_workspace_id != scope.workspace or output.scale.numerator != output.scale.denominator or output.scale.numerator == 0) return error.PhysicalOutputChanged;
    const monitor = for (state.data.monitors) |monitor| {
        if (monitor.enabled and monitor.logical_output_id == output.id and std.mem.eql(u8, monitor.name, scope.monitor)) break monitor;
    } else return error.PhysicalMonitorMissing;
    return .{ .revision = state.data.display_revision, .output = output.id, .registration = agent.registration_id, .width = monitor.width_px, .height = monitor.height_px, .refresh_mhz = monitor.refresh_mhz, .work_area = output.work_area };
}

/// Admit only an empty, armed, visible workspace on the requested monitor.
pub fn admit(init: std.process.Init, snowman: []const u8, scope: Scope, receipt: []const u8) !Placement {
    try scope.validate();
    return placement(try snapshot(init, snowman, scope, receipt), scope, 0);
}

/// Verify the one mapped trial window in the exact unchanged work area.
/// A second verification also matches the original window occurrence.
pub fn verify(init: std.process.Init, snowman: []const u8, scope: Scope, accepted: Placement, original: ?u64, receipt: []const u8) !u64 {
    const state = try snapshot(init, snowman, scope, receipt);
    if (!std.meta.eql(accepted, try placement(state, scope, 1))) return error.PhysicalOutputChanged;
    const window = for (state.data.windows) |window| {
        if (window.workspace_id == scope.workspace and window.mapped) break window;
    } else return error.PhysicalWindowMissing;
    if (window.output_id != accepted.output or !std.meta.eql(window.geometry, accepted.work_area) or !std.mem.eql(u8, window.mode, "tiled")) return error.PhysicalWindowGeometry;
    if (original) |id| {
        if (window.id != id) return error.PhysicalWindowChanged;
        for (state.data.agents) |agent| {
            if (agent.registration_id == accepted.registration and agent.focused_window != id) return error.PhysicalFocusChanged;
        }
    }
    return window.id;
}

test "physical selectors require a specific workspace, endpoint and incarnation" {
    var scope: Scope = .{ .workspace = 1, .agent = "race", .socket = "/run/command.sock", .incarnation = "0123456789abcdef0123456789abcdef", .monitor = "DP-1" };
    try scope.validate();
    scope.workspace = 0;
    try std.testing.expectError(error.InvalidPhysicalScope, scope.validate());
    scope.workspace = 1;
    scope.socket = "command.sock";
    try std.testing.expectError(error.InvalidPhysicalScope, scope.validate());
    scope.socket = "/run/command.sock";
    scope.incarnation = "0123456789abcdef0123456789abcdeg";
    try std.testing.expectError(error.InvalidPhysicalScope, scope.validate());
}

/// Focus only the verified window for the accepted agent, not the human seat.
pub fn focus(init: std.process.Init, snowman: []const u8, scope: Scope, id: u64, receipt: []const u8) !void {
    const number = try std.fmt.allocPrint(init.arena.allocator(), "{d}", .{id});
    const response = try command(init, snowman, scope, &.{ "window", "focus", number, "--agent", scope.agent });
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = receipt, .data = response });
}

/// Observe complete window retirement before admitting a subsequent horse.
pub fn empty(init: std.process.Init, snowman: []const u8, scope: Scope, accepted: Placement, receipt: []const u8) !void {
    for (0..30) |_| {
        const state = try snapshot(init, snowman, scope, receipt);
        const current = placement(state, scope, 0) catch |err| switch (err) {
            error.PhysicalWorkspaceOccupied => {
                try init.io.sleep(.fromMilliseconds(100), .awake);
                continue;
            },
            else => return err,
        };
        if (!std.meta.eql(accepted, current)) return error.PhysicalOutputChanged;
        return;
    }
    return error.PhysicalWindowDidNotRetire;
}
