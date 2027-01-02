//! Actual Shell drag source, native HWND target and independent console wire proof.
const std = @import("std");
const abi = @import("win32-abi");
const desktop = @import("desktop.zig");
const witness = @import("witness.zig");

const names = [_][]const u8{ "drop one.txt", "日本 🦉.txt" };
const query = std.unicode.utf8ToUtf16LeStringLiteral(witness.query_reply);

/// Drag two real local files using the system Shell data object and drag loop.
pub fn run(session: desktop.Session) !void {
    const io = session.init.io;
    const allocator = session.init.arena.allocator();
    var candidate = try desktop.Candidate.create(session, .files);
    defer candidate.destroy();
    const result = abi.OleInitialize(null);
    if (result < 0) return error.DropOle;
    defer abi.OleUninitialize();

    var paths: [names.len][]const u8 = undefined;
    for (names, 0..) |name, index| {
        const file = try candidate.dir.createFile(io, name, .{ .exclusive = true });
        file.close(io);
        paths[index] = try std.Io.Dir.cwd().realPathFileAlloc(io, try std.fs.path.join(allocator, &.{ candidate.scratch, name }), allocator);
    }
    try desktop.waitWire(io, candidate.dir, query.len * 2);

    const expected = try std.fmt.allocPrint(allocator, "\x1b[200~\"{s}\" \"{s}\" \x1b[201~", .{ paths[0], paths[1] });
    const wide = try std.unicode.utf8ToUtf16LeAlloc(allocator, expected);
    const valid = try std.mem.concat(allocator, u16, &.{ query, wide });
    try drag(io, allocator, candidate.hwnd, &paths, .{ .x = 200, .y = 120 });
    try desktop.waitWire(io, candidate.dir, valid.len * 2);
    std.debug.print("PASS native Shell file drop delivers two exact Unicode paths\n", .{});

    try drag(io, allocator, candidate.hwnd, &paths, .{ .x = 30, .y = 19 });
    try desktop.focus(io, candidate.hwnd);
    try desktop.unicode(candidate.hwnd, &.{'~'});
    const header = try std.mem.concat(allocator, u16, &.{ valid, &[_]u16{'~'} });
    try desktop.waitWire(io, candidate.dir, header.len * 2);
    try desktop.click(io, candidate.hwnd, 30, 19, 2);
    try drag(io, allocator, candidate.hwnd, &paths, .{ .x = 200, .y = 120 });
    try desktop.focus(io, candidate.hwnd);
    try desktop.chord(candidate.hwnd, &.{abi.VK_ESCAPE});
    try desktop.unicode(candidate.hwnd, &.{'~'});
    const all = try std.mem.concat(allocator, u16, &.{ header, &[_]u16{'~'} });
    try desktop.waitWire(io, candidate.dir, all.len * 2);
    try candidate.requestClose();
    try candidate.finish(std.mem.sliceAsBytes(all), "files");
    std.debug.print("PASS file drops on chrome and modal editor refuse terminal input\n", .{});
}

fn dataObject(allocator: std.mem.Allocator, paths: []const []const u8) !*abi.IDataObject {
    std.debug.assert(paths.len == names.len);
    var ids: [names.len]abi.LPCITEMIDLIST = @splat(null);
    // zig-audit: acknowledge const_cast
    // reason: The array API borrows const PIDLs; this fixture owns and retires each allocation.
    defer for (ids) |id| abi.CoTaskMemFree(@constCast(id));
    for (paths, 0..) |path, index| {
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(allocator, path);
        var id: abi.LPITEMIDLIST = null;
        if (abi.SHParseDisplayName(wide, null, &id, 0, null) < 0 or id == null) return error.DropShellItem;
        ids[index] = id;
    }
    var array: [*c]abi.IShellItemArray = null;
    if (abi.SHCreateShellItemArrayFromIDLists(ids.len, &ids, &array) < 0 or array == null) return error.DropShellItem;
    // zig-audit: acknowledge discard
    // reason: The Shell item array may retain its own internal references.
    defer _ = array.*.lpVtbl.*.Release.?(array);
    // zig-audit: acknowledge anyopaque
    // reason: BindToHandler returns the requested interface through the SDK void** out parameter.
    var object: ?*anyopaque = null;
    if (array.*.lpVtbl.*.BindToHandler.?(array, null, &abi.BHID_DataObject, &abi.IID_IDataObject, &object) < 0 or object == null) return error.DropDataObject;
    // zig-audit: acknowledge ptr_cast
    // reason: BindToHandler returned the explicitly requested IDataObject interface.
    // zig-audit: acknowledge align_cast
    // reason: The COM interface is aligned for its native vtable pointer.
    return @ptrCast(@alignCast(object.?));
}

const Motion = struct {
    target: abi.HWND,
    point: abi.POINT,
    success: bool = false,

    fn release(self: *Motion) void {
        const previous = abi.SetThreadDpiAwarenessContext(abi.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) orelse {
            desktop.require(releaseButton());
            return;
        };
        defer desktop.require(abi.SetThreadDpiAwarenessContext(previous) != null);
        abi.Sleep(150);
        const moved = abi.SetCursorPos(self.point.x, self.point.y) != 0;
        abi.Sleep(200);
        var observed: abi.POINT = undefined;
        const exact = abi.GetCursorPos(&observed) != 0 and observed.x == self.point.x and observed.y == self.point.y;
        const hit = abi.WindowFromPoint(self.point) == self.target;
        self.success = releaseButton() and moved and exact and hit;
    }
};

fn releaseButton() bool {
    var event: abi.INPUT = .{ .type = abi.INPUT_MOUSE, .unnamed_0 = .{ .mi = .{ .dwFlags = abi.MOUSEEVENTF_LEFTUP } } };
    return abi.SendInput(1, &event, @sizeOf(abi.INPUT)) == 1;
}

fn drag(io: std.Io, allocator: std.mem.Allocator, target: abi.HWND, paths: []const []const u8, client: abi.POINT) !void {
    const data = try dataObject(allocator, paths);
    // zig-audit: acknowledge discard
    // reason: Release retires our exact COM reference; the count may include Shell references.
    defer _ = data.lpVtbl.*.Release.?(data);
    var cursor: abi.POINT = undefined;
    if (abi.GetCursorPos(&cursor) == 0) return error.DropPointer;
    defer desktop.require(abi.SetCursorPos(cursor.x, cursor.y) != 0);
    var point = client;
    if (abi.ClientToScreen(target, &point) == 0) return error.DropPointer;
    var anchor: abi.POINT = .{ .x = 350, .y = 250 };
    if (abi.ClientToScreen(target, &anchor) == 0) return error.DropPointer;
    const class_name = std.unicode.utf8ToUtf16LeStringLiteral("Howl.Qualification.FileSource");
    const instance = abi.GetModuleHandleW(null) orelse return error.DropWindow;
    const class: abi.WNDCLASSW = .{ .lpfnWndProc = abi.DefWindowProcW, .hInstance = instance, .lpszClassName = class_name };
    if (abi.RegisterClassW(&class) == 0) return error.DropWindow;
    defer desktop.require(abi.UnregisterClassW(class_name, instance) != 0);
    const source = abi.CreateWindowExW(abi.WS_EX_TOPMOST, class_name, std.unicode.utf8ToUtf16LeStringLiteral("Howl file source"), abi.WS_POPUP | abi.WS_VISIBLE, anchor.x, anchor.y, 120, 80, null, null, instance, null) orelse return error.DropWindow;
    defer desktop.require(abi.DestroyWindow(source) != 0);
    if (abi.WindowFromPoint(point) != target or abi.SetCursorPos(anchor.x + 20, anchor.y + 20) == 0 or abi.GetAsyncKeyState(abi.VK_LBUTTON) < 0) {
        std.log.err("drop target {any} at {d},{d}; hit {any}; held {d}", .{ target, point.x, point.y, abi.WindowFromPoint(point), abi.GetAsyncKeyState(abi.VK_LBUTTON) });
        return error.DropTargetPointer;
    }
    if (abi.WindowFromPoint(.{ .x = anchor.x + 20, .y = anchor.y + 20 }) != source) {
        std.log.err("drop source {any} at {d},{d}; hit {any}", .{ source, anchor.x + 20, anchor.y + 20, abi.WindowFromPoint(.{ .x = anchor.x + 20, .y = anchor.y + 20 }) });
        return error.DropSourcePointer;
    }
    // The dedicated desktop admits a click into our verified synthetic source,
    // allowing Windows itself to grant foreground before the drag.
    var pressed: abi.INPUT = .{ .type = abi.INPUT_MOUSE, .unnamed_0 = .{ .mi = .{ .dwFlags = abi.MOUSEEVENTF_LEFTDOWN } } };
    if (abi.SendInput(1, &pressed, @sizeOf(abi.INPUT)) != 1) return error.DropPointer;
    var held = true;
    defer if (held) desktop.require(releaseButton());
    var motion: Motion = .{ .target = target, .point = point };
    try desktop.pause(io, 100);
    if (abi.GetForegroundWindow() != source) return error.DropSourceFocus;
    const thread = try std.Thread.spawn(.{}, Motion.release, .{&motion});
    held = false;
    var effect: u32 = 0;
    const status = abi.SHDoDragDrop(source, data, null, abi.DROPEFFECT_COPY, &effect);
    thread.join();
    if (!motion.success or abi.GetAsyncKeyState(abi.VK_LBUTTON) < 0 or status != abi.DRAGDROP_S_DROP or effect != abi.DROPEFFECT_COPY) {
        std.log.err("Shell drag status {x}, effect {d}, target hit/release {}", .{ @as(u32, @bitCast(status)), effect, motion.success });
        return error.DropGesture;
    }
    try desktop.pause(io, 200);
}
