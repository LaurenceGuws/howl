//! Terminal-specific executable, launch arguments and calibrated configuration.
const std = @import("std");

/// One retained calibrated configuration and its native launch option.
pub const Config = struct {
    name: []const u8,
    bytes: []const u8,
    option: ?[]const u8,
};

/// Supported and inventoried terminal emulators.
pub const Horse = enum {
    howl,
    foot,
    kitty,
    alacritty,
    wezterm,
    ghostty,
    konsole,
    rio,
    contour,
    xterm,
    st,

    /// Name of the actual graphical executable.
    pub fn executable(self: Horse) []const u8 {
        return switch (self) {
            .howl => "howl-app",
            .wezterm => "wezterm-gui",
            else => @tagName(self),
        };
    }

    /// Whether the horse needs a private XWayland display.
    pub fn x11Only(self: Horse) bool {
        return self == .xterm or self == .st;
    }

    /// Exact argument prefix before the terminal-side runner.
    pub fn arguments(self: Horse) []const []const u8 {
        return switch (self) {
            .howl, .foot => &.{"--"},
            .kitty => &.{ "--single-instance=no", "--detach=no" },
            .alacritty, .rio => &.{"-e"},
            .wezterm => &.{ "start", "--always-new-process", "--" },
            .ghostty => &.{ "--gtk-single-instance=false", "-e" },
            .konsole => &.{
                "--separate", "--builtin-profile",                          "--hide-menubar", "--hide-tabbar",              "--hide-toolbars", "--notransparency",
                "-p",         "Font=Iosevka Nerd Font,7,-1,5,50,0,0,0,0,0", "-p",             "HistoryMode=1",              "-p",              "HistorySize=4096",
                "-p",         "ScrollBarPosition=2",                        "-p",             "TerminalMargin=0",           "-p",              "BlinkingCursorEnabled=false",
                "-p",         "AnimatingCursorEnabled=false",               "-p",             "BidiRenderingEnabled=false", "-p",              "SemanticHints=0",
                "-p",         "ShowTerminalSizeHint=false",                 "-p",             "LineSpacing=1",              "-p",              "AntiAliasFonts=true",
                "-e",
            },
            .contour => &.{ "terminal", "execute" },
            .xterm => &.{ "-fa", "Iosevka Nerd Font", "-fs", "7.5", "-b", "0", "-e" },
            .st => &.{ "-f", "Iosevka Nerd Font:pixelsize=10", "-e" },
        };
    }

    /// Offline version request for each executable.
    pub fn versionArgument(self: Horse) []const u8 {
        return switch (self) {
            .contour => "version",
            .xterm => "-version",
            .st => "-v",
            else => "--version",
        };
    }

    /// The stored configuration travels with the benchmark executable.
    pub fn configuration(self: Horse) ?Config {
        return switch (self) {
            .howl => .{ .name = "howl-xdg/howl/app.json", .bytes = @embedFile("configs/howl-xdg/howl/app.json"), .option = null },
            .foot => .{ .name = "foot.ini", .bytes = @embedFile("configs/foot.ini"), .option = "--config" },
            .kitty => .{ .name = "kitty.conf", .bytes = @embedFile("configs/kitty.conf"), .option = "--config" },
            .alacritty => .{ .name = "alacritty.toml", .bytes = @embedFile("configs/alacritty.toml"), .option = "--config-file" },
            .wezterm => .{ .name = "wezterm.lua", .bytes = @embedFile("configs/wezterm.lua"), .option = "--config-file" },
            else => null,
        };
    }

    /// Hash the embedded recipe when it exists.
    pub fn configDigest(self: Horse) ?[64]u8 {
        const config = self.configuration() orelse return null;
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(config.bytes, &hash, .{});
        return std.fmt.bytesToHex(hash, .lower);
    }
};
