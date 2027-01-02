const std = @import("std");
const vt = @import("howl_vt");

/// Existing HTTP(S) desktop link policy's maximum URI bytes.
pub const uri_limit = 2048;
/// Existing file-drop path bound before POSIX quoting.
pub const file_limit = 4096;
/// Existing exact text-drop bound.
pub const text_limit = 64 * 1024;
/// Worst-case single-quote spelling, including closing quote and trailing separator.
pub const quoted_limit = file_limit * 4 + 3;
/// Exact file/text rejection; a drop never executes or interprets its content.
pub const DropError = error{ InvalidDrop, DropLimit };

/// Allows only explicit canonical HTTP(S), preserving Odin's bounded UTF-8 policy.
pub fn uriAllowed(uri: []const u8) bool {
    if (uri.len == 0 or uri.len > uri_limit or !std.unicode.utf8ValidateSlice(uri)) return false;
    for (uri) |byte| if (byte <= 0x20 or byte == 0x7f) return false;
    for ([_][]const u8{ "http://", "https://" }) |prefix|
        if (uri.len > prefix.len and std.ascii.eqlIgnoreCase(uri[0..prefix.len], prefix)) return true;
    return false;
}
// CPU and copy builds launch New Window in an independent process.
// Reaping owns only the exact child PID, not a borrowed App or Io lifetime.
// Bound outstanding launch/reaper occurrences; a long-lived browser or
// child window must not cause unbounded per-process helper allocation.
const Launch = enum { window, hyperlink };
const launch_limit = 16;
var live_launches: std.atomic.Value(u32) = .init(0);

fn launch(io: std.Io, argv: []const []const u8, kind: Launch) !void {
    const prior = live_launches.fetchAdd(1, .acq_rel);
    errdefer {
        const held = live_launches.fetchSub(1, .acq_rel);
        std.debug.assert(held != 0);
    }
    if (prior >= launch_limit) return error.DesktopLaunchLimit;
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = if (kind == .hyperlink) .ignore else .inherit,
        .stderr = if (kind == .hyperlink) .ignore else .inherit,
    });
    errdefer child.kill(io);
    const thread = try std.Thread.spawn(.{}, reap, .{ child.id.?, kind });
    thread.detach();
}

fn reap(pid: std.posix.pid_t, kind: Launch) void {
    defer {
        const held = live_launches.fetchSub(1, .acq_rel);
        std.debug.assert(held != 0);
    }
    var status: c_int = 0;
    while (true) {
        const result = std.posix.system.waitpid(pid, &status, 0);
        switch (std.posix.errno(result)) {
            .INTR => continue,
            .SUCCESS => {
                const value: u32 = @bitCast(status);
                if (!std.posix.W.IFEXITED(value) or std.posix.W.EXITSTATUS(value) != 0)
                    std.log.warn("desktop {t} child failed (wait status {d})", .{ kind, value });
                return;
            },
            .CHILD => return,
            else => {
                std.log.warn("desktop {t} child reap failed", .{kind});
                return;
            },
        }
    }
}

/// Reexec this exact running Linux image, not an installed pathname
/// that might have been replaced. The new window owns its own workspace.
pub fn newWindow(io: std.Io) !void {
    try launch(io, &.{"/proc/self/exe"}, .window);
}

/// Delegate only an admitted HTTP(S) URI to the user's desktop handler.
/// One argv element, no shell command construction. Launch acceptance
/// is not a guarantee that the browser subsequently opens the page.
pub fn openUri(io: std.Io, uri: []const u8) !void {
    if (!uriAllowed(uri)) return error.InvalidHyperlink;
    try launch(io, &.{ "xdg-open", uri }, .hyperlink);
}

/// Quotes one path as terminal paste text, keeping a trailing argument separator.
pub fn quoteFile(path: []const u8, output: []u8) DropError![]const u8 {
    if (path.len > file_limit) return error.DropLimit;
    if (path.len == 0 or !std.unicode.utf8ValidateSlice(path) or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidDrop;
    var needed: usize = 3;
    for (path) |byte| needed += if (byte == '\'') @as(usize, 4) else 1;
    if (needed > output.len) return error.DropLimit;
    output[0] = '\'';
    var offset: usize = 1;
    for (path) |byte| {
        if (byte == '\'') {
            @memcpy(output[offset..][0..4], "'\\''");
            offset += 4;
        } else {
            output[offset] = byte;
            offset += 1;
        }
    }
    output[offset] = '\'';
    output[offset + 1] = ' ';
    return output[0 .. offset + 2];
}
/// Quote a complete list of local drive-qualified Windows paths for paste.
/// Double quotes retain spaces; trailing backslashes are escaped for Win32 argv.
pub fn quoteWindowsFiles(paths: []const u8, output: []u8) DropError![]const u8 {
    if (paths.len == 0 or paths[paths.len - 1] != 0) return error.InvalidDrop;
    var names = std.mem.splitScalar(u8, paths[0 .. paths.len - 1], 0);
    var used: usize = 0;
    while (names.next()) |path| {
        if (path.len > file_limit) return error.DropLimit;
        if (path.len < 3 or !std.ascii.isAlphabetic(path[0]) or path[1] != ':' or path[2] != '\\' or !std.unicode.utf8ValidateSlice(path)) return error.InvalidDrop;
        for (path) |byte| if (byte < 0x20 or byte == 0x7f or byte == '"') return error.InvalidDrop;
        const trailing = path.len - std.mem.trimEnd(u8, path, "\\").len;
        const needed = path.len + trailing + 3;
        if (needed > output.len - used) return error.DropLimit;
        output[used] = '"';
        @memcpy(output[used + 1 ..][0..path.len], path);
        @memset(output[used + 1 + path.len ..][0..trailing], '\\');
        output[used + needed - 2] = '"';
        output[used + needed - 1] = ' ';
        used += needed;
    }
    return output[0..used];
}

test "Windows file drops preserve complete Unicode paths and reject nonlocal or malformed lists" {
    var output: [128]u8 = undefined;
    try std.testing.expectEqualStrings("\"C:\\one file.txt\" \"D:\\日本🦉.png\" ", try quoteWindowsFiles("C:\\one file.txt\x00D:\\日本🦉.png\x00", &output));
    try std.testing.expectEqualStrings("\"C:" ++ "\\\\" ++ "\" ", try quoteWindowsFiles("C:" ++ "\\" ++ "\x00", &output));
    for ([_][]const u8{ "", "C:\\file", "relative\x00", "C:relative\x00", "\\\\server\\share\x00", "C:\\line\nfile\x00", "C:\\bad\"quote\x00", "C:\\\xff\x00", "C:\\ok\x00\x00" }) |bad| {
        try std.testing.expectError(error.InvalidDrop, quoteWindowsFiles(bad, &output));
    }
    try std.testing.expectError(error.DropLimit, quoteWindowsFiles("C:\\ok\x00D:\\next\x00", output[0..9]));
}

/// Validates exact text paste without changing bytes or executing a shell.
pub fn dropText(text: []const u8) DropError![]const u8 {
    if (text.len > text_limit) return error.DropLimit;
    if (text.len == 0 or !std.unicode.utf8ValidateSlice(text) or std.mem.indexOfScalar(u8, text, 0) != null) return error.InvalidDrop;
    return text;
}
/// Decode a complete URI list of local absolute file paths into the
/// shell-quoted paste spelling. No filesystem access, URI
/// opening, remote fetch or partial paste occurs here. Comments and
/// CRLF/LF separators are metadata, not terminal input.
pub fn dropUris(text: []const u8, output: []u8) DropError![]const u8 {
    // zig-audit: acknowledge discard
    // reason: The exact supplied bytes remain borrowed; only admission is needed.
    _ = try dropText(text);
    var path: [file_limit]u8 = undefined;
    var used: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
        if (line.len == 0 or line[0] == '#') continue;
        if (line.len < 8 or !std.ascii.eqlIgnoreCase(line[0..7], "file://")) return error.InvalidDrop;
        const rest = line[7..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return error.InvalidDrop;
        const authority = rest[0..slash];
        if (authority.len != 0 and !std.ascii.eqlIgnoreCase(authority, "localhost")) return error.InvalidDrop;
        const encoded = rest[slash..];
        var len: usize = 0;
        var i: usize = 0;
        while (i < encoded.len) {
            var byte = encoded[i];
            if (byte == '%') {
                if (encoded.len - i < 3 or !std.ascii.isHex(encoded[i + 1]) or !std.ascii.isHex(encoded[i + 2])) return error.InvalidDrop;
                byte = std.fmt.parseInt(u8, encoded[i + 1 .. i + 3], 16) catch return error.InvalidDrop;
                i += 3;
            } else {
                if (byte == ' ' or byte == '?' or byte == '#') return error.InvalidDrop;
                i += 1;
            }
            // Reject control-bearing paths, including escaped NUL and
            // line breaks, before they reach the interactive PTY.
            if (byte < 0x20 or byte == 0x7f) return error.InvalidDrop;
            if (len == path.len) return error.DropLimit;
            path[len] = byte;
            len += 1;
        }
        const quoted = try quoteFile(path[0..len], output[used..]);
        used += quoted.len;
    }
    if (used == 0) return error.InvalidDrop;
    return output[0..used];
}

test "desktop HTTP policy rejects nonbrowser schemes whitespace controls malformed UTF8 and oversize" {
    for ([_][]const u8{ "https://howl.example/path?q=1", "HTTP://example.com", "http://127.0.0.1:8080/x", "https://例.example/界" }) |uri|
        try std.testing.expect(uriAllowed(uri));
    for ([_][]const u8{ "", "https://", "file:///secret", "mailto:a@b", "javascript:alert(1)", "https://example.com/a b", "https://example.com/a\nb", "https://x\x00y", "https://\xff" }) |uri|
        try std.testing.expect(!uriAllowed(uri));
    const too_long: [uri_limit + 1]u8 = @splat('x');
    try std.testing.expect(!uriAllowed(&too_long));
}
test "desktop launch rejects before spawn and rolls back refused child admission" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    try std.testing.expectEqual(@as(u32, 0), live_launches.load(.acquire));
    try std.testing.expectError(error.InvalidHyperlink, openUri(io, "file:///not-a-browser-link"));
    try std.testing.expectError(error.FileNotFound, launch(io, &.{"/proc/self/howl-nonexistent-launch-target"}, .hyperlink));
    try std.testing.expectEqual(@as(u32, 0), live_launches.load(.acquire));
    // Exercise the exact limit before any external process can start.
    live_launches.store(launch_limit, .release);
    defer live_launches.store(0, .release);
    try std.testing.expectError(error.DesktopLaunchLimit, newWindow(io));
    try std.testing.expectError(error.DesktopLaunchLimit, openUri(io, "https://example.invalid/limit"));
    try std.testing.expectEqual(@as(u32, launch_limit), live_launches.load(.acquire));
}
test "file and text drop preserve exact paste spelling while rejecting invalid and bounded inputs" {
    var output: [quoted_limit]u8 = undefined;
    try std.testing.expectEqualStrings("'/notes/Captain'\\''s $(touch nope).txt' ", try quoteFile("/notes/Captain's $(touch nope).txt", &output));
    try std.testing.expectEqualStrings("line one\n界 line two", try dropText("line one\n界 line two"));
    for ([_][]const u8{ "", "a\x00b", "\xff" }) |bad| {
        try std.testing.expectError(error.InvalidDrop, quoteFile(bad, &output));
        try std.testing.expectError(error.InvalidDrop, dropText(bad));
    }
    var short: [2]u8 = undefined;
    try std.testing.expectError(error.DropLimit, quoteFile("abc", &short));
    const huge: [file_limit + 1]u8 = @splat('x');
    try std.testing.expectError(error.DropLimit, quoteFile(&huge, &output));
    const huge_text: [text_limit + 1:0]u8 = @splat('x');
    try std.testing.expectError(error.DropLimit, dropText(&huge_text));
    const full: [file_limit]u8 = @splat('\'');
    try std.testing.expectEqual(@as(usize, quoted_limit), (try quoteFile(&full, &output)).len);
}

/// Host light/dark preference follows the configured background, independently of app chrome.
pub fn colorPreference(background: vt.Terminal.Rgb) vt.Terminal.ColorSchemePreference {
    const luma = @as(u32, background.r) * 299 + @as(u32, background.g) * 587 + @as(u32, background.b) * 114;
    return if (luma >= 128000) .light else .dark;
}
test "terminal background decides host color preference rather than application chrome" {
    try std.testing.expectEqual(vt.Terminal.ColorSchemePreference.light, colorPreference(.{ .r = 246, .g = 244, .b = 239 }));
    try std.testing.expectEqual(vt.Terminal.ColorSchemePreference.dark, colorPreference(.{ .r = 24, .g = 25, .b = 33 }));
}

test "URI list drops decode local files atomically through the existing quote policy" {
    var output: [quoted_limit * 2]u8 = undefined;
    try std.testing.expectEqualStrings(
        "'/tmp/one file' '/tmp/Captain'\\''s 界.txt' '/tmp/%#?.txt' ",
        try dropUris("# comment\r\nfile:///tmp/one%20file\r\nFILE://LOCALHOST/tmp/Captain%27s%20%E7%95%8C.txt\nfile:///tmp/%25%23%3F.txt", &output),
    );
    for ([_][]const u8{
        "",                             "# only metadata",     "https://example.com/file", "file://remote/tmp/a",
        "file://localhost",             "file:///tmp/a?query", "file:///tmp/a#fragment",   "file:///tmp/a b",
        "file:///tmp/%",                "file:///tmp/%1",      "file:///tmp/%+1",          "file:///tmp/%gg",
        "file:///tmp/%00",              "file:///tmp/%0A",     "file:///tmp/%FF",          "file:///tmp/ok\nfile://remote/no",
        "file:///tmp/a\rfile:///tmp/b",
    }) |invalid| try std.testing.expectError(error.InvalidDrop, dropUris(invalid, &output));
    var short: [4]u8 = undefined;
    try std.testing.expectError(error.DropLimit, dropUris("file:///tmp/x", &short));
    var long_path: [8 + file_limit]u8 = @splat('x');
    @memcpy(long_path[0..8], "file:///");
    try std.testing.expectError(error.DropLimit, dropUris(&long_path, &output));
}
