//! Opt-in native foreground qualification entrypoint and exact scenario admission.
const std = @import("std");
const abi = @import("win32-abi");
const desktop = @import("desktop.zig");
const clipboard = @import("clipboard.zig");
const files = @import("file_drop.zig");
const fullscreen = @import("fullscreen.zig");
const windows = @import("windows.zig");
const render_compare = @import("render_compare.zig");
const keyboard = @import("keyboard.zig");
const ime = @import("ime.zig");
const transport = @import("clipboard_transport.zig");
const witness = @import("witness.zig");

/// Run an authorized proof or the independent console child.
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "--clipboard-transport-child")) return transport.child(init);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--witness")) {
        return witness.run(init, std.meta.stringToEnum(witness.Mode, args[2]) orelse return error.QualificationArguments);
    }
    const ime_requested = args.len == 4 and std.mem.eql(u8, args[2], "--ime") and std.mem.eql(u8, args[3], "--clipboard-disposable");
    const render_requested = args.len == 4 and std.mem.eql(u8, args[2], "--render-against");
    if (!ime_requested and !render_requested and (args.len != 3 or (!std.mem.eql(u8, args[2], "--clipboard-disposable") and !std.mem.eql(u8, args[2], "--keyboard") and !std.mem.eql(u8, args[2], "--files") and !std.mem.eql(u8, args[2], "--fullscreen") and !std.mem.eql(u8, args[2], "--windows")))) {
        std.debug.print("Usage: howl-qualify-win32 <howl-app.exe> --keyboard | --files | --fullscreen | --windows | --render-against <reference.exe> | --clipboard-disposable | --ime --clipboard-disposable\nRequires a dedicated interactive desktop. Clipboard and IME tests require permission to replace clipboard contents.\n", .{});
        return error.QualificationArguments;
    }
    if (abi.GetForegroundWindow() == null) return error.InteractiveDesktopRequired;
    const previous_dpi = abi.SetThreadDpiAwarenessContext(abi.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) orelse return error.DpiAwareness;
    defer desktop.require(abi.SetThreadDpiAwarenessContext(previous_dpi) != null);
    const session = try desktop.Session.open(init, args[1]);
    if (render_requested) try render_compare.run(session, args[3]) else if (ime_requested) try ime.run(session) else if (std.mem.eql(u8, args[2], "--keyboard")) try keyboard.run(session) else if (std.mem.eql(u8, args[2], "--files")) try files.run(session) else if (std.mem.eql(u8, args[2], "--fullscreen")) try fullscreen.run(session) else if (std.mem.eql(u8, args[2], "--windows")) try windows.run(session) else try clipboard.run(session);
}
