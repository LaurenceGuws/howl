//! An independent console child for the actual foreground proofs.
const std = @import("std");
const abi = @import("win32-abi");

/// The admitted standalone paste size, independent of the application implementation.
pub const paste_limit = 65_524;
/// Native Unicode text with CRLF and supplementary UTF-16.
pub const sample = "café 日本 🦉\r\nsecond";
/// Exact text for the checked rename editor.
pub const title = "rename café 🦉";
/// Expected replies to the bracketed-paste and enhanced-keyboard mode queries.
pub const query_reply = "\x1b[?2004;1$y\x1b[?0u";
/// Independently rendered terminal word for selection and copy.
pub const marker = "HOWL_CLIPBOARD_READY";
/// Child-owned exact wide console evidence.
pub const wire_file = "wire.bin";

/// Console mode and exact capture representation selected by a scenario.
pub const Mode = enum { clipboard, enhanced, legacy, application, basic, ime, files, windows, render };

/// Observe the actual console stream. Enhanced sequences are ASCII bytes;
/// ordinary input uses wide console reads to preserve supplementary scalars.
pub fn run(init: std.process.Init, selected: Mode) !void {
    const input = abi.GetStdHandle(abi.STD_INPUT_HANDLE) orelse return error.ConsoleInput;
    const output = abi.GetStdHandle(abi.STD_OUTPUT_HANDLE) orelse return error.ConsoleOutput;
    var mode: u32 = 0;
    if (abi.GetConsoleMode(output, &mode) == 0 or abi.SetConsoleMode(output, mode | 5) == 0 or
        abi.SetConsoleMode(input, abi.ENABLE_VIRTUAL_TERMINAL_INPUT) == 0 or abi.SetConsoleCP(65001) == 0) return error.ConsoleMode;
    const dir = std.Io.Dir.cwd();
    const wire = try dir.createFile(init.io, wire_file, .{ .exclusive = true });
    defer wire.close(init.io);
    const setup = switch (selected) {
        .clipboard => "\x1b[?2004h\x1b[?2004$p\x1b[?u" ++
            "\x1b]52;c;RXZpbA==\x07\x1b]52;c;?\x07" ++
            "\x1b]5522;type=read:id=win;dGV4dC9wbGFpbg==\x07" ++
            "\x1b]5522;type=write:id=win:pw=QQ==:name=QQ==\x07" ++
            "\x1b]5522;type=wdata:mime=dGV4dC9wbGFpbg==;QQ==\x07\x1b]5522;type=wdata\x07" ++
            "\x1b[2J\x1b[HCOPYME cafe\r\n" ++ marker ++ "\r\n",
        .enhanced => "\x1b[>31u\x1b[?u\r\nHOWL_KEY_READY\r\n",
        .legacy => "\x1b[?u\r\nHOWL_KEY_READY\r\n",
        .application => "\x1b=\x1b[?66h\x1b[?66$p\x1b[?u\r\nHOWL_KEY_READY\r\n",
        .basic => "\x1b[=3u\x1b[?u\r\nHOWL_KEY_READY\r\n",
        .ime => "\x1b[2J\x1b[HHOWL_IME_READY\r\n",
        .render => "\x1b[?25l\x1b[2J\x1b[H\x1b]2;Howl render witness\x07" ++
            "\x1b[2;2H\x1b[1;38;2;240;210;100mHowl actual terminal render proof\x1b[0m" ++
            "\x1b[3;2H\x1b[48;2;19;113;151m                                  \x1b[0m" ++
            "\x1b[5;2H\x1b[38;2;224;124;180mcafé 日本 العربية नमस्ते বাংলা 🦉 😀\x1b[0m" ++
            "\x1b[6;2H\x1b[4;38;2;80;233;130mcombining é ä ┌─┬─┐  ░▒▓█\x1b[0m" ++
            "\x1b[8;2H\x1b[48;2;218;119;45m                                  \x1b[0m" ++
            "\x1b[?2004h\x1b[?2004$p\x1b[?u",
        .files, .windows => "\x1b[?2004h\x1b[?2004$p\x1b[?u\r\nHOWL_FILES_READY\r\n",
    };
    try std.Io.File.stdout().writeStreamingAll(init.io, setup);
    const ready = try dir.createFile(init.io, "ready", .{ .exclusive = true });
    ready.close(init.io);
    for (0..262_144) |_| {
        var count: u32 = 0;
        if (selected == .enhanced) {
            var bytes: [64]u8 = undefined;
            if (abi.ReadFile(input, &bytes, bytes.len, &count, null) == 0 or count == 0 or count > bytes.len) return error.ConsoleRead;
            try wire.writeStreamingAll(init.io, bytes[0..count]);
        } else {
            var units: [64]u16 = undefined;
            if (abi.ReadConsoleW(input, &units, units.len, &count, null) == 0 or count == 0 or count > units.len) return error.ConsoleRead;
            try wire.writeStreamingAll(init.io, std.mem.sliceAsBytes(units[0..count]));
        }
    }
    return error.ConsoleReadBudget;
}
