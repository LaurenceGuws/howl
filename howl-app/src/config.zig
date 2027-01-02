const std = @import("std");
const bindings = @import("keybindings.zig");
const colors = @import("colors.zig");
const themes = @import("themes.zig");
const cursor = @import("cursor.zig");
const win32 = @import("builtin").os.tag == .windows;

const file_limit = 2 * 1024 * 1024;
const allocation_limit = 4 * 1024 * 1024;

/// The exact six optional font paths; blank fields inherit discovery.
pub const Font = struct {
    regular: []const u8 = "",
    italic: []const u8 = "",
    bold: []const u8 = "",
    bold_italic: []const u8 = "",
    fallback: []const u8 = "",
    secondary_fallback: []const u8 = "",

    /// Borrows the regular/style/Arabic/CJK recipe in its canonical ordering.
    pub fn paths(self: Font) [6][]const u8 {
        return .{ self.regular, self.italic, self.bold, self.bold_italic, self.fallback, self.secondary_fallback };
    }
};
/// Persisted inherited-environment entry; launch support remains an explicit platform capability.
pub const Environment = struct { name: []const u8 = "", value: []const u8 = "" };
/// A Local launch recipe, excluding terminal state.
pub const Profile = struct {
    id: []const u8 = "",
    name: []const u8 = "",
    shell: []const u8 = "",
    command: []const u8 = "",
    arguments: ?[]const []const u8 = null,
    cwd: []const u8 = "",
    environment: []const Environment = &.{},
    font_pixels: i32 = 0,
};
/// One cached discovery fact. Scanning updates the recipe; the user's enable
/// decision survives rescans, and absence is recorded rather than discarded.
pub const ScanKind = enum { shell, repl, ssh };
/// Shared limit for discovery, persisted cache and the launch picker.
pub const scanned_limit = 512;
/// Immutable discovered recipe plus mutable user visibility and scan freshness.
pub const ScannedProfile = struct {
    kind: ScanKind,
    recipe: Profile,
    enabled: bool = true,
    stale: bool = false,
};
/// Saved tab sizing policy; fitted chips share the available caption space equally.
pub const TabWidth = enum { fixed, fit };
/// A tiny noninteractive status toast floats above the terminal content.
pub const StatusToastPosition = @import("status_toast.zig").Position;
/// Strict Local-only saved configuration; no remote route vocabulary.
pub const Schema = struct {
    schema: i16 = 0,
    terminal_font_pixels: i32 = 0,
    default_profile: []const u8 = "",
    profiles: []const Profile = &.{},
    scanned_profiles: []const ScannedProfile = &.{},
    keybindings: []const bindings.Override = &.{},
    app_theme: []const u8 = "howl_dark",
    app_colors: colors.Application = .{},
    terminal_theme: []const u8 = "howl_dark",
    terminal_colors: colors.TerminalColors = .{},
    hide_single_tab: bool = false,
    tab_width: TabWidth = .fixed,
    /// Top-right keeps the left prompt area clear; top-left is explicit opt-in.
    status_toast_position: StatusToastPosition = .top_right,
    cursor_blink: cursor.Policy = .off,
    cursor_shape: cursor.Shape = .block,
    cursor_motion: bool = false,
    cursor_motion_ms: u16 = 80,
    cursor_easing: cursor.Easing = .linear,
    cursor_effect: cursor.Effect = .none,
    // Reference widths at a 15-pixel font; the host scales and clamps to 1–16 physical pixels.
    cursor_stroke_pixels: u8 = 2,
    cursor_outline_pixels: u8 = 1,
    cursor_blink_interval_ms: u16 = 500,
    cursor_blink_idle_ms: u32 = 0,
    // Persisted source selectors for explicit Profile scans; neither enables startup I/O.
    discover_shells: bool = false,
    discover_ssh_hosts: bool = false,
    font: Font = .{},
};

/// Exact semantic validation failures, separate from JSON, allocation and filesystem errors.
pub const ValidationError = bindings.LoadError || std.Io.Dir.AccessError || error{
    UnsupportedSchema,
    InvalidFontSize,
    InvalidCursorStroke,
    InvalidCursorTiming,
    InvalidCursorMotion,
    InvalidTheme,
    InvalidColor,
    ProfileLimit,
    InvalidProfileID,
    DuplicateProfileID,
    InvalidProfileName,
    InvalidProfileText,
    InvalidProfileEnvironment,
    InvalidProfileArguments,
    DuplicateEnvironment,
    InvalidDefaultProfile,
    InvalidScannedProfile,
    DuplicateScannedProfile,
    InvalidFontPath,
};

/// Saved recipes reconcile with configuration; transient and one-shot recipes retain owned overrides.
/// Only one-shot recipes close their pane on a successful, fully drained child exit.
pub const RecipeOrigin = enum { saved, transient, one_shot };

/// A pane's owned Local launch recipe; saved-config replacement cannot invalidate it.
pub const Recipe = struct {
    arena: std.heap.ArenaAllocator,
    value: Profile,
    origin: RecipeOrigin = .saved,

    /// Validates and copies every recipe string and environment row before returning.
    pub fn copy(allocator: std.mem.Allocator, supplied: Profile) !Recipe {
        try validateProfile(supplied);
        var result: Recipe = .{ .arena = .init(allocator), .value = supplied };
        errdefer result.arena.deinit();
        const owned = result.arena.allocator();
        inline for (.{ "id", "name", "shell", "command", "cwd" }) |field|
            @field(result.value, field) = try owned.dupe(u8, @field(supplied, field));
        if (supplied.arguments) |arguments| {
            const copies = try owned.alloc([]const u8, arguments.len);
            for (arguments, copies) |argument, *destination| destination.* = try owned.dupe(u8, argument);
            result.value.arguments = copies;
        }
        const environment = try owned.alloc(Environment, supplied.environment.len);
        for (supplied.environment, environment) |source, *destination| destination.* = .{
            .name = try owned.dupe(u8, source.name),
            .value = try owned.dupe(u8, source.value),
        };
        result.value.environment = environment;
        return result;
    }
    /// Releases the recipe only after its pane's worker and all synchronous borrowers retire.
    pub fn deinit(self: *Recipe) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

const Storage = struct {
    bytes: []u8,
    fixed: std.heap.FixedBufferAllocator,
    parsed: std.json.Parsed(Schema),
};

/// Owns every decoded string in one bounded allocation; input bytes may retire immediately.
pub const Config = struct {
    allocator: std.mem.Allocator,
    value: Schema,
    storage: ?*Storage = null,

    /// Missing files use the built-in Local shell and fifteen-pixel font.
    pub fn defaults(allocator: std.mem.Allocator) Config {
        return .{ .allocator = allocator, .value = .{
            .schema = 1,
            .terminal_font_pixels = 15,
            .app_theme = "howl_dark",
        } };
    }
    /// Parses the Local schema with fixed memory, owns strings, and rejects malformed/invalid data.
    pub fn parse(allocator: std.mem.Allocator, io: std.Io, bytes: []const u8) !Config {
        if (bytes.len > file_limit) return error.ConfigFileLimit;
        const storage = try allocator.create(Storage);
        errdefer allocator.destroy(storage);
        storage.bytes = try allocator.alloc(u8, allocation_limit);
        errdefer allocator.free(storage.bytes);
        storage.fixed = .init(storage.bytes);
        storage.parsed = std.json.parseFromSlice(Schema, storage.fixed.allocator(), bytes, .{
            .allocate = .alloc_always,
            .max_value_len = 4096,
            .ignore_unknown_fields = false,
        }) catch |failure| {
            if (failure == error.OutOfMemory) return error.ConfigAllocationLimit;
            return failure;
        };
        errdefer storage.parsed.deinit();
        const value = try validate(io, storage.parsed.value);
        return .{ .allocator = allocator, .value = value, .storage = storage };
    }
    /// Copies a validated schema into owned parser storage before any supplied slices retire.
    pub fn fromValue(allocator: std.mem.Allocator, io: std.Io, supplied: Schema) !Config {
        const value = try validate(io, supplied);
        const bytes = try std.json.Stringify.valueAlloc(allocator, value, .{});
        defer allocator.free(bytes);
        return parse(allocator, io, bytes);
    }
    /// Reads one bounded file; only FileNotFound chooses built-in defaults.
    pub fn loadAt(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, target: []const u8) !Config {
        const bytes = dir.readFileAlloc(io, target, allocator, .limited(file_limit)) catch |failure| {
            if (failure == error.FileNotFound) return defaults(allocator);
            return failure;
        };
        defer allocator.free(bytes);
        return parse(allocator, io, bytes);
    }
    /// Resolves the platform's user configuration directory and optional XDG override.
    pub fn path(allocator: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
        const xdg = env.get("XDG_CONFIG_HOME") orelse "";
        const home = env.get(if (win32) "APPDATA" else "HOME") orelse "";
        const root = if (xdg.len != 0) xdg else home;
        if (root.len == 0) return error.ConfigHomeMissing;
        if (root.len >= 4096 or std.mem.indexOfScalar(u8, root, 0) != null) return error.ConfigPathLimit;
        if (win32 and !std.fs.path.isAbsolute(root)) return error.ConfigPathLimit;
        const result = try std.fs.path.join(allocator, if (win32 or xdg.len != 0) &.{ root, "howl", "app.json" } else &.{ root, ".config", "howl", "app.json" });
        if (result.len >= 4096) {
            allocator.free(result);
            return error.ConfigPathLimit;
        }
        return result;
    }
    /// Loads the user's saved Local configuration; parse errors never become defaults.
    pub fn load(allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !Config {
        const target = try path(allocator, env);
        defer allocator.free(target);
        return loadAt(allocator, io, .cwd(), target);
    }
    /// Atomically replaces a complete validated Local file; failure retires its private temporary.
    pub fn saveAt(self: *const Config, io: std.Io, dir: std.Io.Dir, target: []const u8) !void {
        var value = try validate(io, self.value);
        if (value.default_profile.len == 0) value.default_profile = "local";
        const bytes = try std.json.Stringify.valueAlloc(self.allocator, value, .{ .whitespace = .indent_2 });
        defer self.allocator.free(bytes);
        if (bytes.len > file_limit) return error.ConfigFileLimit;
        var atomic = try dir.createFileAtomic(io, target, .{ .make_path = true, .replace = true });
        defer atomic.deinit(io);
        try atomic.file.writeStreamingAll(io, bytes);
        try atomic.file.sync(io);
        try atomic.replace(io);
    }
    /// Saves to the same resolved location while retaining this live configuration on failure.
    pub fn save(self: *const Config, io: std.Io, env: *const std.process.Environ.Map) !void {
        const target = try path(self.allocator, env);
        defer self.allocator.free(target);
        try self.saveAt(io, .cwd(), target);
    }
    /// Retires the parser before its stable fixed allocator and backing memory.
    pub fn deinit(self: *Config) void {
        if (self.storage) |storage| {
            storage.parsed.deinit();
            self.allocator.free(storage.bytes);
            self.allocator.destroy(storage);
        }
        self.* = undefined;
    }
    /// Returns the validated catalogue size, including the built-in Local recipe.
    pub fn profileCount(self: *const Config) u8 {
        return @intCast(self.value.profiles.len + 1);
    }
    /// Borrows one recipe for synchronous use; invalid catalogue indexes fail explicitly.
    pub fn profile(self: *const Config, index: u8) error{InvalidDefaultProfile}!Profile {
        return switch (index) {
            0 => .{ .id = "local", .name = "Local shell" },
            else => if (index - 1 < self.value.profiles.len) self.value.profiles[index - 1] else error.InvalidDefaultProfile,
        };
    }
    /// Resolves the selected saved or active cached recipe. An unavailable id
    /// cannot silently launch Local; scan and disable transitions clear it first.
    pub fn defaultProfile(self: *const Config) error{InvalidDefaultProfile}!Profile {
        return self.profileByID(if (self.value.default_profile.len == 0) "local" else self.value.default_profile);
    }
    /// Borrows the exact saved or enabled, non-stale discovered recipe.
    pub fn profileByID(self: *const Config, selected: []const u8) error{InvalidDefaultProfile}!Profile {
        var index: u8 = 0;
        while (index < self.profileCount()) : (index += 1) {
            const recipe = try self.profile(index);
            if (std.mem.eql(u8, recipe.id, selected)) return recipe;
        }
        for (self.value.scanned_profiles) |entry| {
            if (entry.enabled and !entry.stale and std.mem.eql(u8, entry.recipe.id, selected)) return entry.recipe;
        }
        return error.InvalidDefaultProfile;
    }
};

fn text(value: []const u8, maximum: usize, required: bool) bool {
    return value.len < maximum and (!required or value.len != 0) and
        std.mem.indexOfScalar(u8, value, 0) == null and std.unicode.utf8ValidateSlice(value);
}
fn id(value: []const u8) bool {
    if (!text(value, 48, true)) return false;
    for (value) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') return false;
    return true;
}
fn fontSize(value: i32, inherited: bool) bool {
    return (inherited and value == 0) or (value >= 8 and value <= 48);
}
/// Validate one recipe against the same persisted and transient launch bounds.
pub fn validateProfile(p: Profile) !void {
    if (!id(p.id)) return error.InvalidProfileID;
    if (!text(p.name, 256, true)) return error.InvalidProfileName;
    if (p.arguments) |arguments| {
        if (p.command.len != 0 or p.shell.len == 0 or arguments.len > 16) return error.InvalidProfileArguments;
        var bytes: usize = 0;
        var encoded: usize = 2;
        for (arguments) |argument| {
            if (!text(argument, 2049, false)) return error.InvalidProfileArguments;
            bytes += argument.len;
            encoded += 3;
            for (argument) |byte| encoded += if (byte < 0x20) @as(usize, 6) else if (byte == '"' or byte == '\\') @as(usize, 2) else 1;
        }
        if (bytes > 2048 or encoded >= 4096) return error.InvalidProfileArguments;
    }
    if (!fontSize(p.font_pixels, true)) return error.InvalidFontSize;
    if (!text(p.shell, 512, false) or !text(p.command, 4096, false) or !text(p.cwd, 1024, false)) return error.InvalidProfileText;
    if (p.environment.len > 16) return error.InvalidProfileEnvironment;
    for (p.environment, 0..) |entry, env_index| {
        if (!text(entry.name, 128, true) or std.mem.indexOfScalar(u8, entry.name, '=') != null or
            !text(entry.value, 2048, false)) return error.InvalidProfileEnvironment;
        for (p.environment[0..env_index]) |other| {
            if (if (win32) std.ascii.eqlIgnoreCase(entry.name, other.name) else std.mem.eql(u8, entry.name, other.name)) return error.DuplicateEnvironment;
        }
    }
}
fn validate(io: std.Io, supplied: Schema) ValidationError!Schema {
    if (supplied.schema != 1) return error.UnsupportedSchema;
    if (!fontSize(supplied.terminal_font_pixels, false)) return error.InvalidFontSize;
    const value = supplied;
    if (value.cursor_stroke_pixels == 0 or value.cursor_stroke_pixels > 16 or
        value.cursor_outline_pixels == 0 or value.cursor_outline_pixels > 16) return error.InvalidCursorStroke;
    if (!(cursor.Options{ .interval_ms = value.cursor_blink_interval_ms, .idle_ms = value.cursor_blink_idle_ms }).valid())
        return error.InvalidCursorTiming;
    if (!(cursor.MotionOptions{ .enabled = value.cursor_motion, .duration_ms = value.cursor_motion_ms }).valid())
        return error.InvalidCursorMotion;
    try value.app_colors.validate();
    // zig-audit: acknowledge discard
    // reason: Parsing every resolved terminal role validates the candidate; live workers receive a separate owned value after persistence.
    _ = try value.terminal_colors.resolve(value.terminal_theme);
    if (!themes.validApp(value.app_theme)) return error.InvalidTheme;
    const loaded_bindings = try bindings.Bindings.fromOverrides(value.keybindings);
    std.debug.assert(loaded_bindings.rows.len == bindings.definitions.len);
    if (value.profiles.len > 6) return error.ProfileLimit;
    for (value.profiles, 0..) |p, index| {
        try validateProfile(p);
        if (std.mem.eql(u8, p.id, "local")) return error.DuplicateProfileID;
        for (value.profiles[0..index]) |other| if (std.mem.eql(u8, p.id, other.id)) return error.DuplicateProfileID;
    }
    if (value.scanned_profiles.len > scanned_limit) return error.ProfileLimit;
    for (value.scanned_profiles, 0..) |entry, index| {
        try validateProfile(entry.recipe);
        if (!std.mem.startsWith(u8, entry.recipe.id, "auto.")) return error.InvalidScannedProfile;
        for (value.profiles) |saved| if (std.mem.eql(u8, saved.id, entry.recipe.id)) return error.DuplicateScannedProfile;
        for (value.scanned_profiles[0..index]) |previous| if (std.mem.eql(u8, previous.recipe.id, entry.recipe.id)) return error.DuplicateScannedProfile;
    }
    for (value.font.paths()) |file| {
        if (!text(file, 4096, false)) return error.InvalidFontPath;
        if (file.len == 0) continue;
        if (!std.fs.path.isAbsolute(file)) return error.InvalidFontPath;
        std.Io.Dir.cwd().access(io, file, .{}) catch |failure| {
            if (failure == error.FileNotFound) return error.InvalidFontPath;
            return failure;
        };
    }
    const candidate: Config = .{ .allocator = std.heap.smp_allocator, .value = value };
    // zig-audit: acknowledge discard
    // reason: The default recipe's existence and availability are validated, but no part of its borrowed value is needed here.
    _ = try candidate.defaultProfile();
    return value;
}

test "config owns decoded bytes and resolves exact Local recipes" {
    const bytes = try std.testing.allocator.dupe(u8, "{\"schema\":1,\"terminal_font_pixels\":23}");
    defer std.testing.allocator.free(bytes);
    var value = try Config.parse(std.testing.allocator, std.testing.io, bytes);
    defer value.deinit();
    @memset(bytes, '?');
    try std.testing.expectEqual(@as(i32, 23), value.value.terminal_font_pixels);
    try std.testing.expectEqualStrings("local", (try value.defaultProfile()).id);
    try std.testing.expectEqualStrings("local", (try value.profile(0)).id);
    var current = try Config.parse(std.testing.allocator, std.testing.io, "{\"schema\":1,\"terminal_font_pixels\":15,\"app_theme\":\"high_contrast\",\"default_profile\":\"custom\",\"profiles\":[{\"id\":\"custom\",\"name\":\"Exact command\",\"command\":\"printf hi\",\"cwd\":\"/\"}]}");
    defer current.deinit();
    try std.testing.expectEqualStrings("custom", (try current.defaultProfile()).id);
    try std.testing.expectEqualStrings("printf hi", (try current.profile(1)).command);
}

test "only active cached discoveries can be selected as startup defaults" {
    var current = try Config.parse(std.testing.allocator, std.testing.io,
        \\{"schema":1,"terminal_font_pixels":15,"default_profile":"auto.repl.python","scanned_profiles":[{"kind":"repl","recipe":{"id":"auto.repl.python","name":"Python","shell":"/usr/bin/python3","arguments":["-q"]}}]}
    );
    defer current.deinit();
    const selected = try current.defaultProfile();
    try std.testing.expectEqualStrings("auto.repl.python", selected.id);
    try std.testing.expectEqualStrings("/usr/bin/python3", selected.shell);
    try std.testing.expectEqualStrings("-q", selected.arguments.?[0]);
    for ([_]ScannedProfile{
        .{ .kind = .repl, .recipe = selected, .enabled = false },
        .{ .kind = .repl, .recipe = selected, .stale = true },
    }) |unavailable| {
        var value = current.value;
        value.scanned_profiles = &.{unavailable};
        try std.testing.expectError(error.InvalidDefaultProfile, Config.fromValue(std.testing.allocator, std.testing.io, value));
    }
}

test "config rejects invalid recipes, duplicate fields and explicit missing fonts" {
    const prefix = "{\"schema\":1,\"terminal_font_pixels\":15,\"app_theme\":\"howl_dark\",";
    try std.testing.expectError(error.UnsupportedSchema, Config.parse(std.testing.allocator, std.testing.io, "{\"schema\":99}"));
    try std.testing.expectError(error.InvalidFontSize, Config.parse(std.testing.allocator, std.testing.io, "{\"schema\":1,\"terminal_font_pixels\":7}"));
    try std.testing.expectError(error.DuplicateField, Config.parse(std.testing.allocator, std.testing.io, "{\"schema\":1,\"schema\":1,\"terminal_font_pixels\":15}"));
    try std.testing.expectError(error.UnknownField, Config.parse(std.testing.allocator, std.testing.io, "{\"schema\":1,\"terminal_font_pixels\":15,\"servers\":[]}"));
    try std.testing.expectError(error.UnknownField, Config.parse(std.testing.allocator, std.testing.io, "{\"schema\":1,\"terminal_font_pixels\":15,\"profiles\":[{\"id\":\"remote\",\"name\":\"Remote\",\"endpoint\":\"unix:/one\"}]}"));
    try std.testing.expectError(error.InvalidDefaultProfile, Config.parse(std.testing.allocator, std.testing.io, prefix ++ "\"default_profile\":\"unknown\"}"));
    try std.testing.expectError(error.DuplicateProfileID, Config.parse(std.testing.allocator, std.testing.io, prefix ++ "\"profiles\":[{\"id\":\"local\",\"name\":\"shadow\"}]}"));
    try std.testing.expectError(error.DuplicateEnvironment, Config.parse(std.testing.allocator, std.testing.io, prefix ++ "\"profiles\":[{\"id\":\"local2\",\"name\":\"two\",\"environment\":[{\"name\":\"A\",\"value\":\"1\"},{\"name\":\"A\",\"value\":\"2\"}]}]}"));
    try std.testing.expectError(error.InvalidFontPath, Config.parse(std.testing.allocator, std.testing.io, prefix ++ "\"font\":{\"regular\":\"/definitely/missing/howl-font.ttf\"}}"));
}

test "missing config differs from malformed data; rejected save and rename failure preserve accepted state" {
    var temporary = std.testing.tmpDir(.{ .iterate = true });
    defer temporary.cleanup();
    var value = try Config.loadAt(std.testing.allocator, std.testing.io, temporary.dir, "app.json");
    defer value.deinit();
    try std.testing.expectEqualStrings("local", (try value.defaultProfile()).id);
    value.value.terminal_font_pixels = 23;
    value.value.hide_single_tab = true;
    value.value.app_colors.accent = "#010203";
    value.value.terminal_theme = "howl_light";
    value.value.terminal_colors.foreground = "#654321";
    value.value.discover_shells = true;
    value.value.discover_ssh_hosts = true;
    value.value.default_profile = "local";
    try value.saveAt(std.testing.io, temporary.dir, "app.json");
    var reopened = try Config.loadAt(std.testing.allocator, std.testing.io, temporary.dir, "app.json");
    defer reopened.deinit();
    try std.testing.expectEqual(@as(i32, 23), reopened.value.terminal_font_pixels);
    try std.testing.expect(reopened.value.hide_single_tab);
    try std.testing.expectEqualStrings("#010203", reopened.value.app_colors.accent);
    try std.testing.expectEqualStrings("howl_light", reopened.value.terminal_theme);
    try std.testing.expectEqualStrings("#654321", reopened.value.terminal_colors.foreground);
    try std.testing.expect(reopened.value.discover_shells and reopened.value.discover_ssh_hosts);
    try std.testing.expectEqualStrings("local", (try reopened.defaultProfile()).id);
    const before = try temporary.dir.readFileAlloc(std.testing.io, "app.json", std.testing.allocator, .limited(file_limit));
    defer std.testing.allocator.free(before);
    value.value.terminal_font_pixels = 7;
    try std.testing.expectError(error.InvalidFontSize, value.saveAt(std.testing.io, temporary.dir, "app.json"));
    const after = try temporary.dir.readFileAlloc(std.testing.io, "app.json", std.testing.allocator, .limited(file_limit));
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
    value.value.terminal_font_pixels = 23;
    try temporary.dir.createDir(std.testing.io, "occupied", .default_dir);
    try std.testing.expectError(error.IsDir, value.saveAt(std.testing.io, temporary.dir, "occupied"));
    const unchanged = try temporary.dir.readFileAlloc(std.testing.io, "app.json", std.testing.allocator, .limited(file_limit));
    defer std.testing.allocator.free(unchanged);
    try std.testing.expectEqualSlices(u8, before, unchanged);
    var iterator = temporary.dir.iterate();
    var count: usize = 0;
    while (try iterator.next(std.testing.io)) |entry| {
        try std.testing.expect(std.mem.eql(u8, entry.name, "app.json") or std.mem.eql(u8, entry.name, "occupied"));
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    try temporary.dir.writeFile(std.testing.io, .{ .sub_path = "broken.json", .data = "{" });
    try std.testing.expectError(error.UnexpectedEndOfInput, Config.loadAt(std.testing.allocator, std.testing.io, temporary.dir, "broken.json"));
}

test "oversized files and hostile arrays are bounded before accepting configuration" {
    const bytes = try std.testing.allocator.alloc(u8, file_limit + 1);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectError(error.ConfigFileLimit, Config.parse(std.testing.allocator, std.testing.io, bytes));
    var huge: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer huge.deinit();
    try huge.writer.writeAll("{\"schema\":1,\"terminal_font_pixels\":15,\"app_theme\":\"howl_dark\",\"profiles\":[");
    for (0..50000) |index| try huge.writer.writeAll(if (index == 0) "{}" else ",{}");
    try huge.writer.writeAll("]}");
    try std.testing.expectError(error.ConfigAllocationLimit, Config.parse(std.testing.allocator, std.testing.io, huge.written()));
}

fn allocationProof(allocator: std.mem.Allocator) !void {
    var value = try Config.parse(allocator, std.testing.io, "{\"schema\":1,\"terminal_font_pixels\":15}");
    defer value.deinit();
}
test "config constructor releases every completed resource on allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationProof, .{});
}

test "status toast placement defaults right and accepts explicit left in persisted JSON" {
    var default = Config.defaults(std.testing.allocator);
    defer default.deinit();
    try std.testing.expectEqual(StatusToastPosition.top_right, default.value.status_toast_position);
    var left = try Config.parse(std.testing.allocator, std.testing.io, "{\"schema\":1,\"terminal_font_pixels\":15,\"status_toast_position\":\"top_left\"}");
    defer left.deinit();
    try std.testing.expectEqual(StatusToastPosition.top_left, left.value.status_toast_position);
    try std.testing.expectError(error.InvalidEnumTag, Config.parse(
        std.testing.allocator,
        std.testing.io,
        "{\"schema\":1,\"terminal_font_pixels\":15,\"status_toast_position\":\"center\"}",
    ));
}

test "saved Local path uses XDG and empty XDG inherits HOME" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectError(error.ConfigHomeMissing, Config.path(std.testing.allocator, &env));
    try env.put("HOME", "/home/example");
    const home = try Config.path(std.testing.allocator, &env);
    defer std.testing.allocator.free(home);
    try std.testing.expectEqualStrings("/home/example/.config/howl/app.json", home);
    try env.put("XDG_CONFIG_HOME", "/config");
    const xdg = try Config.path(std.testing.allocator, &env);
    defer std.testing.allocator.free(xdg);
    try std.testing.expectEqualStrings("/config/howl/app.json", xdg);
    try env.put("XDG_CONFIG_HOME", "");
    const inherited = try Config.path(std.testing.allocator, &env);
    defer std.testing.allocator.free(inherited);
    try std.testing.expectEqualStrings(home, inherited);
}

test "pane recipe remains exact after parsed configuration retires" {
    var recipe = owned: {
        var value = try Config.parse(std.testing.allocator, std.testing.io, "{\"schema\":1,\"terminal_font_pixels\":15,\"app_theme\":\"howl_dark\",\"profiles\":[{\"id\":\"one\",\"name\":\"One\",\"shell\":\"/bin/sh\",\"command\":\"printf exact\",\"cwd\":\"/\",\"environment\":[{\"name\":\"A\",\"value\":\"B\"}],\"font_pixels\":23}]}");
        defer value.deinit();
        break :owned try Recipe.copy(std.testing.allocator, try value.profile(1));
    };
    defer recipe.deinit();
    try std.testing.expectEqualStrings("printf exact", recipe.value.command);
    try std.testing.expectEqualStrings("/bin/sh", recipe.value.shell);
    try std.testing.expectEqualStrings("B", recipe.value.environment[0].value);
    try std.testing.expectEqual(@as(i32, 23), recipe.value.font_pixels);
}
fn recipeAllocationProof(allocator: std.mem.Allocator) !void {
    var recipe = try Recipe.copy(allocator, .{ .id = "one", .name = "One", .command = "printf exact", .environment = &.{.{ .name = "A", .value = "B" }} });
    defer recipe.deinit();
}
test "recipe copy retires every partial allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, recipeAllocationProof, .{});
}

test "literal launch arguments are owned and cannot combine with a shell command" {
    var current = try Config.parse(std.testing.allocator, std.testing.io, "{\"schema\":1,\"terminal_font_pixels\":15,\"profiles\":[{\"id\":\"ssh\",\"name\":\"Remote\",\"shell\":\"/usr/bin/ssh\",\"arguments\":[\"-t\",\"--\",\"alias\"]}]}");
    var recipe = try Recipe.copy(std.testing.allocator, try current.profile(1));
    defer recipe.deinit();
    current.deinit();
    try std.testing.expectEqualStrings("alias", recipe.value.arguments.?[2]);
    recipe.value.command = "unexpected command";
    try std.testing.expectError(error.InvalidProfileArguments, Recipe.copy(std.testing.allocator, recipe.value));
    recipe.value.command = "";
    recipe.value.arguments = &.{};
    recipe.value.shell = "";
    try std.testing.expectError(error.InvalidProfileArguments, Recipe.copy(std.testing.allocator, recipe.value));
    var too_many: [17][]const u8 = @splat("");
    recipe.value.shell = "/bin/sh";
    recipe.value.arguments = &too_many;
    try std.testing.expectError(error.InvalidProfileArguments, Recipe.copy(std.testing.allocator, recipe.value));
}
