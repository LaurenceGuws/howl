//! Independent native placement, pixel and console proof of the F11 action.
const std = @import("std");
const abi = @import("win32-abi");
const desktop = @import("desktop.zig");
const witness = @import("witness.zig");

const query = std.unicode.utf8ToUtf16LeStringLiteral(witness.query_reply);

const Placement = struct {
    client: abi.RECT,
    normal: abi.RECT,
    style: u32,
    topmost: bool,
    maximized: bool,
};

fn observe(hwnd: abi.HWND) !Placement {
    var placement: abi.WINDOWPLACEMENT = .{ .length = @sizeOf(abi.WINDOWPLACEMENT) };
    if (abi.GetWindowPlacement(hwnd, &placement) == 0) return error.Placement;
    var client: abi.RECT = undefined;
    if (abi.GetClientRect(hwnd, &client) == 0) return error.Placement;
    var origin: abi.POINT = .{ .x = 0, .y = 0 };
    if (abi.ClientToScreen(hwnd, &origin) == 0) return error.Placement;
    return .{
        .client = .{ .left = origin.x, .top = origin.y, .right = origin.x + client.right, .bottom = origin.y + client.bottom },
        .normal = placement.rcNormalPosition,
        .style = @bitCast(abi.GetWindowLongW(hwnd, abi.GWL_STYLE)),
        .topmost = abi.GetWindowLongW(hwnd, abi.GWL_EXSTYLE) & abi.WS_EX_TOPMOST != 0,
        .maximized = abi.IsZoomed(hwnd) != 0,
    };
}

fn monitorRect(hwnd: abi.HWND) !abi.RECT {
    const monitor = abi.MonitorFromWindow(hwnd, abi.MONITOR_DEFAULTTONEAREST) orelse return error.Placement;
    var info: abi.MONITORINFO = .{ .cbSize = @sizeOf(abi.MONITORINFO) };
    if (abi.GetMonitorInfoW(monitor, &info) == 0) return error.Placement;
    return info.rcMonitor;
}

fn pixel(hwnd: abi.HWND, rect: abi.RECT) !u32 {
    const dc = abi.GetDC(hwnd) orelse return error.WindowPixel;
    defer desktop.require(abi.ReleaseDC(hwnd, dc) != 0);
    const value = abi.GetPixel(dc, rect.right - rect.left - 32, rect.bottom - rect.top - 32);
    if (value == abi.CLR_INVALID) return error.WindowPixel;
    return value;
}

fn waitPlacement(io: std.Io, hwnd: abi.HWND, expected: Placement, full: bool, color: u32) !void {
    const until = abi.GetTickCount64() + 5000;
    var current = try observe(hwnd);
    while (abi.GetTickCount64() < until) {
        current = try observe(hwnd);
        const geometry = std.meta.eql(expected.client, current.client);
        const style = if (full) current.style & abi.WS_OVERLAPPEDWINDOW == 0 and !current.maximized else std.meta.eql(expected, current);
        if (geometry and style and current.topmost == expected.topmost and abi.GetForegroundWindow() == hwnd and try pixel(hwnd, current.client) == color) return;
        try desktop.pause(io, 20);
    }
    std.log.err("placement expected {any}, observed {any}; pixel expected {x}, actual {x}; foreground {}", .{ expected, current, color, try pixel(hwnd, current.client), abi.GetForegroundWindow() == hwnd });
    return error.PlacementDeadline;
}

/// Exercise full-monitor coverage, normal and maximized restoration, and live input.
pub fn run(session: desktop.Session) !void {
    const io = session.init.io;
    var candidate = try desktop.Candidate.create(session, .files);
    defer candidate.destroy();
    const hwnd = candidate.hwnd;
    try desktop.waitWire(io, candidate.dir, query.len * 2);
    try desktop.pause(io, 200);
    const normal = try observe(hwnd);
    const color = try pixel(hwnd, normal.client);
    if (normal.maximized or normal.style & abi.WS_OVERLAPPEDWINDOW != abi.WS_OVERLAPPEDWINDOW or color == 0) return error.InitialPlacement;
    var full = normal;
    full.client = try monitorRect(hwnd);
    try desktop.chord(hwnd, &.{abi.VK_F11});
    try waitPlacement(io, hwnd, full, true, color);
    std.debug.print("PASS F11 fullscreen client {}x{} with painted pixels and foreground retained\n", .{ full.client.right - full.client.left, full.client.bottom - full.client.top });
    try desktop.unicode(hwnd, &.{'~'});
    try desktop.waitWire(io, candidate.dir, (query.len + 1) * 2);
    try desktop.chord(hwnd, &.{abi.VK_F11});
    try waitPlacement(io, hwnd, normal, false, color);

    // zig-audit: acknowledge discard
    // reason: ShowWindow returns previous visibility; the following observation verifies maximization.
    _ = abi.ShowWindow(hwnd, abi.SW_MAXIMIZE);
    try desktop.pause(io, 300);
    const maximized = try observe(hwnd);
    if (!maximized.maximized or !std.meta.eql(normal.normal, maximized.normal)) return error.MaximizedPlacement;
    full = maximized;
    full.client = try monitorRect(hwnd);
    try desktop.chord(hwnd, &.{abi.VK_F11});
    try waitPlacement(io, hwnd, full, true, color);
    try desktop.chord(hwnd, &.{abi.VK_F11});
    try waitPlacement(io, hwnd, maximized, false, color);
    // zig-audit: acknowledge discard
    // reason: The following observation verifies the original normal placement.
    _ = abi.ShowWindow(hwnd, abi.SW_RESTORE);
    try waitPlacement(io, hwnd, normal, false, color);
    try desktop.unicode(hwnd, &.{'~'});
    const expected = query.* ++ [_]u16{ '~', '~' };
    try desktop.waitWire(io, candidate.dir, expected.len * 2);
    try candidate.requestClose();
    try candidate.finish(std.mem.sliceAsBytes(&expected), "fullscreen");
    std.debug.print("PASS exact normal and maximized placements restored; no F11 leaked to console\n", .{});
}
