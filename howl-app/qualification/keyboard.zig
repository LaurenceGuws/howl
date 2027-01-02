//! Native foreground physical keyboard, negotiated protocol and layout cases.
const std = @import("std");
const abi = @import("win32-abi");
const desktop = @import("desktop.zig");
const layouts = @import("layouts.zig");
const expected = @import("keyboard_expected.zig");
const witness = @import("witness.zig");
const Io = std.Io;
const down = desktop.Scan.down;
const up = desktop.Scan.up;

/// Run all previously qualified keyboard cases with restored native state.
pub fn run(session: desktop.Session) !void {
    var owner = try layouts.Owner.create(session.init.io);
    defer owner.destroy() catch |failure| std.debug.panic("layout retirement: {t}", .{failure});
    const us = try owner.load(std.unicode.utf8ToUtf16LeStringLiteral("00000409"));
    const international = try owner.load(std.unicode.utf8ToUtf16LeStringLiteral("00020409"));
    const russian = try owner.load(std.unicode.utf8ToUtf16LeStringLiteral("00000419"));
    for ([_]witness.Mode{ .enhanced, .legacy, .application, .basic }) |mode| {
        try owner.baseline();
        try keypad(session, us, russian, mode);
    }
    for ([_]bool{ true, false }) |enhanced| {
        try owner.baseline();
        try layoutCases(session, us, international, russian, enhanced);
    }
}

fn keypad(session: desktop.Session, us: abi.HKL, russian: abi.HKL, mode: witness.Mode) !void {
    const io = session.init.io;
    var candidate = try desktop.Candidate.create(session, mode);
    defer candidate.destroy();
    const hwnd = candidate.hwnd;
    try layouts.select(io, hwnd, us);
    const prefix = switch (mode) {
        .enhanced => "\x1b[?31u".len,
        .legacy => "\x1b[?0u".len * 2,
        .application => "\x1b[?66;1$y\x1b[?0u".len * 2,
        .basic => "\x1b[?3u".len * 2,
        else => return error.QualificationArguments,
    };
    try desktop.waitWire(io, candidate.dir, prefix);
    // Operators remain printable while NumLock is off.
    try desktop.scan(io, hwnd, &.{ down(.keypad_add), up(.keypad_add), down(.keypad_subtract), up(.keypad_subtract), down(.keypad_multiply), up(.keypad_multiply), down(.keypad_divide), up(.keypad_divide) });
    try desktop.chord(hwnd, &.{abi.VK_NUMLOCK});
    try desktop.pause(io, 200);
    try desktop.scan(io, hwnd, &.{
        down(.keypad_0),       up(.keypad_0),       down(.keypad_1), up(.keypad_1),
        down(.keypad_2),       up(.keypad_2),       down(.keypad_3), up(.keypad_3),
        down(.keypad_4),       up(.keypad_4),       down(.keypad_5), up(.keypad_5),
        down(.keypad_6),       up(.keypad_6),       down(.keypad_7), up(.keypad_7),
        down(.keypad_8),       up(.keypad_8),       down(.keypad_9), up(.keypad_9),
        down(.keypad_decimal), up(.keypad_decimal), down(.keypad_1), down(.keypad_1),
        up(.keypad_1),
    });
    // Native Alt+065 produces one independent A, with no keypad leakage.
    try desktop.scan(io, hwnd, &.{ down(.left_alt), down(.keypad_0), up(.keypad_0), down(.keypad_6), up(.keypad_6), down(.keypad_5), up(.keypad_5), up(.left_alt) });
    try desktop.chord(hwnd, &.{abi.VK_NUMLOCK});
    try desktop.pause(io, 200);
    try altLetters(io, hwnd);
    try desktop.scan(io, hwnd, &.{ down(.left_alt), down(.keypad_divide), up(.keypad_divide), up(.left_alt) });
    try layouts.select(io, hwnd, russian);
    try altLetters(io, hwnd);
    try layouts.select(io, hwnd, us);
    const wire = try expected.keypad(mode);
    try desktop.waitWire(io, candidate.dir, wire.len);
    if (mode == .legacy) {
        try systemMenu(io, hwnd);
        try desktop.scan(io, hwnd, &.{ down(.left_alt), down(.f4), up(.f4), up(.left_alt) });
    } else try candidate.requestClose();
    const label = try std.fmt.allocPrint(session.init.arena.allocator(), "keypad/Alt {s}", .{@tagName(mode)});
    try candidate.finish(wire, label);
}

fn altLetters(io: Io, hwnd: abi.HWND) !void {
    try desktop.scan(io, hwnd, &.{ down(.left_alt), down(.a), up(.a), up(.left_alt), down(.left_alt), down(.left_shift), down(.a), up(.a), up(.left_shift), up(.left_alt) });
}

fn ownsMenu(hwnd: abi.HWND) !bool {
    const thread = abi.GetWindowThreadProcessId(hwnd, null);
    if (thread == 0) return error.KeyboardMenuThread;
    var info: abi.GUITHREADINFO = std.mem.zeroes(abi.GUITHREADINFO);
    info.cbSize = @sizeOf(abi.GUITHREADINFO);
    if (abi.GetGUIThreadInfo(thread, &info) == 0) return error.KeyboardMenuInfo;
    return info.flags & abi.GUI_INMENUMODE != 0 and info.hwndMenuOwner == hwnd;
}

fn systemMenu(io: Io, hwnd: abi.HWND) !void {
    try desktop.scan(io, hwnd, &.{ down(.left_alt), down(.space), up(.space), up(.left_alt) });
    const deadline = abi.GetTickCount64() + 3000;
    while (abi.GetTickCount64() < deadline and !try ownsMenu(hwnd)) try desktop.pause(io, 50);
    if (!try ownsMenu(hwnd)) return error.KeyboardMenuAbsent;
    try desktop.scan(io, hwnd, &.{ down(.escape), up(.escape) });
    if (try ownsMenu(hwnd)) {
        if (abi.PostMessageW(hwnd, abi.WM_CANCELMODE, 0, 0) == 0) return error.KeyboardMenuCancel;
        try desktop.pause(io, 250);
    }
    if (try ownsMenu(hwnd)) return error.KeyboardMenuRetirement;
    std.debug.print("PASS native Alt+Space system menu and retirement\n", .{});
}

fn layoutCases(session: desktop.Session, us: abi.HKL, international: abi.HKL, russian: abi.HKL, enhanced: bool) !void {
    const io = session.init.io;
    var candidate = try desktop.Candidate.create(session, if (enhanced) .enhanced else .legacy);
    defer candidate.destroy();
    const hwnd = candidate.hwnd;
    try layouts.select(io, hwnd, us);
    try desktop.waitWire(io, candidate.dir, if (enhanced) "\x1b[?31u".len else "\x1b[?0u".len * 2);
    if (enhanced) {
        try desktop.scan(io, hwnd, &.{
            down(.left_control), down(.a),            up(.a),               up(.left_control),
            down(.left_shift),   down(.right_shift),  up(.left_shift),      down(.up),
            up(.up),             up(.right_shift),    down(.keypad_8),      up(.keypad_8),
            down(.keypad_enter), up(.keypad_enter),   down(.f5),            down(.f5),
            up(.f5),             down(.left_control), down(.right_control), up(.left_control),
            down(.a),            up(.a),              up(.right_control),   down(.b),
            down(.b),            up(.b),              down(.left_shift),    down(.a),
            up(.a),              up(.left_shift),
        });
    } else {
        try desktop.scan(io, hwnd, &.{ down(.b), down(.b), up(.b), down(.left_shift), down(.a), up(.a), up(.left_shift) });
    }
    try desktop.scan(io, hwnd, &.{ down(.keypad_add), up(.keypad_add) });
    try desktop.unicode(hwnd, std.unicode.utf8ToUtf16LeStringLiteral("🦉"));
    try desktop.pause(io, 500);
    try layouts.select(io, hwnd, international);
    try desktop.scan(io, hwnd, &.{ down(.apostrophe), up(.apostrophe), down(.e), up(.e), down(.apostrophe), up(.apostrophe), down(.apostrophe), up(.apostrophe), down(.a), up(.a) });
    // An unfinished dead key must retire when the pane loses its logical owner.
    try desktop.scan(io, hwnd, &.{ down(.apostrophe), up(.apostrophe) });
    try desktop.click(io, hwnd, 220, 19, 1);
    try desktop.pause(io, 900);
    try desktop.click(io, hwnd, 30, 19, 1);
    try desktop.pause(io, 500);
    try desktop.scan(io, hwnd, &.{ down(.e), up(.e) });
    try desktop.scan(io, hwnd, &.{ down(.right_alt), down(.e), up(.e), up(.right_alt) });
    try layouts.select(io, hwnd, russian);
    try desktop.scan(io, hwnd, &.{ down(.a), up(.a), down(.left_shift), down(.a), up(.a), up(.left_shift), down(.left_control), down(.a), up(.a), up(.left_control) });
    try layouts.select(io, hwnd, us);
    const wire = expected.layout(enhanced);
    try desktop.waitWire(io, candidate.dir, wire.len);
    try candidate.requestClose();
    try candidate.finish(wire, if (enhanced) "layout enhanced" else "layout legacy");
}
