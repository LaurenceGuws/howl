//! Managed native IME qualification: painted preedit, exact committed text,
//! checked editor title and composition retirement across the tab boundary.
const std = @import("std");
const abi = @import("win32-abi");
const desktop = @import("desktop.zig");
const clipboard = @import("clipboard_peer.zig");
const layouts = @import("layouts.zig");
const debug = @import("debug");
const Io = std.Io;
const scalar = std.unicode.utf8ToUtf16LeStringLiteral("あ");

/// Run on the authorized interactive clipboard and a fresh native window.
pub fn run(session: desktop.Session) !void {
    const io = session.init.io;
    var owner = try layouts.Owner.create(io);
    defer owner.destroy() catch |failure| std.debug.panic("IME layout retirement: {t}", .{failure});
    const us = try owner.load(std.unicode.utf8ToUtf16LeStringLiteral("00000409"));
    const japanese = try layouts.japanese();
    try owner.baseline();
    const peer = abi.CreateWindowExW(0, std.unicode.utf8ToUtf16LeStringLiteral("STATIC"), std.unicode.utf8ToUtf16LeStringLiteral("Howl IME witness"), 0, 0, 0, 0, 0, null, null, null, null) orelse return error.ClipboardWindow;
    defer desktop.require(abi.DestroyWindow(peer) != 0);
    var candidate = try desktop.Candidate.create(session, .ime);
    defer candidate.destroy();
    const hwnd = candidate.hwnd;
    defer clipboard.clear(peer, hwnd) catch |failure| std.debug.panic("IME clipboard retirement: {t}", .{failure});

    try terminalPreedit(&candidate, japanese);
    try editorPreedit(&candidate, peer, us);

    try hiragana(io, hwnd, japanese);
    try desktop.chord(hwnd, &.{'A'});
    try desktop.pause(io, 400);
    try desktop.waitWire(io, candidate.dir, scalar.len * 2);
    try desktop.click(io, hwnd, 220, 19, 1);
    try desktop.pause(io, 1000);
    // The new tab uses the local shell. Its command receipt establishes that
    // input belongs to the distinct tab, while the original wire stays exact.
    try postText(hwnd, "echo HOWL_IME_SECOND>ime-second.ok");
    try desktop.chord(hwnd, &.{abi.VK_RETURN});
    try waitMarker(io, candidate.dir, session.init.arena.allocator());
    try desktop.waitWire(io, candidate.dir, scalar.len * 2);
    try desktop.click(io, hwnd, 30, 19, 1);
    try desktop.pause(io, 500);
    try layouts.select(io, hwnd, us);
    try desktop.unicode(hwnd, &.{'z'});
    const expected = [_]u16{ scalar[0], 'z' };
    try desktop.waitWire(io, candidate.dir, expected.len * 2);
    std.debug.print("PASS IME preedit retired across tabs with independent shell and original console progress\n", .{});
    try clipboard.clear(peer, hwnd);
    try candidate.requestClose();
    try candidate.finish(std.mem.sliceAsBytes(&expected), "ime");
}

fn terminalPreedit(candidate: *const desktop.Candidate, japanese: abi.HKL) !void {
    const io = candidate.session.init.io;
    const allocator = candidate.session.init.gpa;
    const hwnd = candidate.hwnd;
    try hiragana(io, hwnd, japanese);
    const terminal_region: Region = .{ .x = 12, .y = 54, .width = 120, .height = 30 };
    const before = try capture(allocator, hwnd, terminal_region);
    defer allocator.free(before);
    try desktop.chord(hwnd, &.{'A'});
    try desktop.pause(io, 500);
    const preedit = try capture(allocator, hwnd, terminal_region);
    defer allocator.free(preedit);
    const terminal_difference = try debug.pixels.compare(before, preedit);
    if (terminal_difference.rgb_different == 0) return error.ImePreeditAbsent;
    try desktop.waitWire(io, candidate.dir, 0);
    std.debug.print("PASS terminal preedit painted {d} changed RGB pixels sha256={s} with zero committed bytes\n", .{ terminal_difference.rgb_different, debug.evidence.hash(preedit) });
    try desktop.chord(hwnd, &.{abi.VK_RETURN});
    try desktop.waitWire(io, candidate.dir, scalar.len * 2);
    std.debug.print("PASS terminal native IME commits U+3042 exactly once\n", .{});
}

fn editorPreedit(candidate: *const desktop.Candidate, peer: abi.HWND, us: abi.HKL) !void {
    const io = candidate.session.init.io;
    const allocator = candidate.session.init.gpa;
    const hwnd = candidate.hwnd;
    try desktop.click(io, hwnd, 30, 19, 2);
    try desktop.chord(hwnd, &.{ abi.VK_CONTROL, 'A' });
    try desktop.pause(io, 250);
    const editor_region: Region = .{ .x = 15, .y = 4, .width = 150, .height = 28 };
    const editor_before = try capture(allocator, hwnd, editor_region);
    defer allocator.free(editor_before);
    try desktop.chord(hwnd, &.{'A'});
    try desktop.pause(io, 500);
    const editor_preedit = try capture(allocator, hwnd, editor_region);
    defer allocator.free(editor_preedit);
    const editor_difference = try debug.pixels.compare(editor_before, editor_preedit);
    if (editor_difference.rgb_different == 0) return error.ImeEditorPreeditAbsent;
    try desktop.waitWire(io, candidate.dir, scalar.len * 2);
    try desktop.chord(hwnd, &.{abi.VK_RETURN});
    try desktop.pause(io, 350);
    try desktop.chord(hwnd, &.{abi.VK_RETURN});
    try desktop.pause(io, 300);
    // Reopen the committed title and independently inspect the actual native
    // clipboard. The checked editor must retain the single committed scalar.
    try layouts.select(io, hwnd, us);
    try desktop.click(io, hwnd, 30, 19, 2);
    try desktop.chord(hwnd, &.{ abi.VK_CONTROL, 'A' });
    try clipboard.publish(peer, "ime-title-sentinel");
    try desktop.chord(hwnd, &.{ abi.VK_CONTROL, 'C' });
    try clipboard.waitOwner(io, hwnd);
    try clipboard.expectText(peer, scalar);
    try desktop.chord(hwnd, &.{abi.VK_ESCAPE});
    try desktop.waitWire(io, candidate.dir, scalar.len * 2);
    std.debug.print("PASS editor native preedit {d} changed RGB pixels sha256={s}, committed title U+3042, no terminal leakage\n", .{ editor_difference.rgb_different, debug.evidence.hash(editor_preedit) });
}

fn hiragana(io: Io, hwnd: abi.HWND, japanese: abi.HKL) !void {
    try layouts.select(io, hwnd, japanese);
    // The installed Microsoft Japanese IME uses Ctrl+CapsLock for Hiragana.
    try desktop.chord(hwnd, &.{ abi.VK_CONTROL, abi.VK_CAPITAL });
    try desktop.pause(io, 400);
}

fn postText(hwnd: abi.HWND, text: []const u8) !void {
    if (text.len > 128) return error.QualificationInput;
    for (text) |byte| {
        if (abi.GetForegroundWindow() != hwnd) return error.QualificationFocus;
        if (abi.PostMessageW(hwnd, abi.WM_CHAR, byte, 1) == 0) return error.QualificationInput;
    }
}

fn waitMarker(io: Io, dir: Io.Dir, allocator: std.mem.Allocator) !void {
    const deadline = abi.GetTickCount64() + 6000;
    while (abi.GetTickCount64() < deadline) {
        const bytes = dir.readFileAlloc(io, "ime-second.ok", allocator, .limited(128)) catch |failure| switch (failure) {
            error.FileNotFound => {
                try desktop.pause(io, 50);
                continue;
            },
            else => return failure,
        };
        defer allocator.free(bytes);
        if (std.mem.eql(u8, std.mem.trim(u8, bytes, " \r\n"), "HOWL_IME_SECOND")) return;
        if (bytes.len != 0) return error.ImeSecondTabMarker;
        try desktop.pause(io, 50);
    }
    return error.ImeSecondTabDeadline;
}

const Region = struct { x: i32, y: i32, width: i32, height: i32 };

/// Copy a bounded independent client XRGB crop for debug-mod's RGB comparison.
fn capture(allocator: std.mem.Allocator, hwnd: abi.HWND, logical: Region) ![]u8 {
    if (abi.GetForegroundWindow() != hwnd) return error.QualificationFocus;
    const dpi = abi.GetDpiForWindow(hwnd);
    if (dpi < 96 or dpi > 384) return error.QualificationDpi;
    const scale: i32 = @intCast(dpi);
    const x = @divTrunc(logical.x * scale, 96);
    const y = @divTrunc(logical.y * scale, 96);
    const width = @divTrunc(logical.width * scale, 96);
    const height = @divTrunc(logical.height * scale, 96);
    var client: abi.RECT = undefined;
    if (abi.GetClientRect(hwnd, &client) == 0 or x < 0 or y < 0 or width <= 0 or height <= 0 or x + width > client.right or y + height > client.bottom or width > 1024 or height > 256) return error.ImeCaptureExtent;
    const dc = abi.CreateCompatibleDC(null) orelse return error.ImeCapture;
    defer desktop.require(abi.DeleteDC(dc) != 0);
    var info: abi.BITMAPINFO = std.mem.zeroes(abi.BITMAPINFO);
    info.bmiHeader.biSize = @sizeOf(abi.BITMAPINFOHEADER);
    info.bmiHeader.biWidth = width;
    info.bmiHeader.biHeight = -height;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = abi.BI_RGB;
    var bits: abi.LPVOID = null;
    const bitmap = abi.CreateDIBSection(dc, &info, abi.DIB_RGB_COLORS, &bits, null, 0) orelse return error.ImeCapture;
    defer desktop.require(abi.DeleteObject(bitmap) != 0);
    const previous = abi.SelectObject(dc, bitmap) orelse return error.ImeCapture;
    if (@intFromPtr(previous) == std.math.maxInt(usize)) return error.ImeCapture;
    defer desktop.require(abi.SelectObject(dc, previous) != null);
    const source = abi.GetDC(hwnd) orelse return error.ImeCapture;
    defer desktop.require(abi.ReleaseDC(hwnd, source) != 0);
    if (abi.BitBlt(dc, 0, 0, width, height, source, x, y, abi.SRCCOPY) == 0 or abi.GdiFlush() == 0) return error.ImeCapture;
    // zig-audit: acknowledge ptr_cast
    // reason: The bounded 32-bit DIB owns exactly width*height pixels.
    const pixels: [*]const u8 = @ptrCast(bits orelse return error.ImeCapture);
    const pixel_count: usize = @intCast(width * height);
    return allocator.dupe(u8, pixels[0 .. pixel_count * 4]);
}
