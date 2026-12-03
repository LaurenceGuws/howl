const std = @import("std");
const VT = @import("howl_vt").Terminal;
const layout = @import("layout.zig");

/// Daily action vocabulary; execution and contextual availability stay in the app.
pub const Action = enum {
    new_tab,
    new_window,
    duplicate_tab,
    rename_tab,
    reset_tab_title,
    split_right,
    split_down,
    toggle_pane_zoom,
    next_pane,
    previous_pane,
    balance_panes,
    open_local,
    recover_instance,
    open_settings,
    open_command_palette,
    open_profile_menu,
    close_pane,
    toggle_fullscreen,
    next_tab,
    previous_tab,
    close_tab,
    move_tab_left,
    move_tab_right,
    take_size_control,
    stop_resizing,
};
/// UI grouping only; no terminal authority.
pub const Category = enum { application, window, tab, pane, pane_navigation, terminal };
/// A typed action or parameterized daily command.
pub const Target = union(enum) {
    action: Action,
    toggle_find,
    select_tab: u8,
    adjust_font: i8,
    copy_selection,
    paste_clipboard,
    history_oldest,
    history_live,
    history_page: i8,
    pane_focus: layout.Direction,
    pane_resize: layout.Direction,
    pane_swap: layout.Direction,
};
/// One stable persisted mapping id, human label and default binding.
pub const Definition = struct { target: Target, id: []const u8, label: []const u8, default_shortcut: []const u8, category: Category };

/// The Local daily registry, including unbound directional commands.
pub const definitions = [_]Definition{
    .{ .target = .{ .action = .new_tab }, .id = "new_tab", .label = "New tab", .default_shortcut = "Ctrl+T", .category = .tab },
    .{ .target = .{ .action = .new_window }, .id = "new_window", .label = "New window", .default_shortcut = "Ctrl+Shift+N", .category = .window },
    .{ .target = .{ .action = .rename_tab }, .id = "rename_tab", .label = "Rename tab", .default_shortcut = "", .category = .tab },
    .{ .target = .{ .action = .reset_tab_title }, .id = "reset_tab_title", .label = "Use automatic tab title", .default_shortcut = "", .category = .tab },
    .{ .target = .{ .action = .duplicate_tab }, .id = "duplicate_tab", .label = "Duplicate tab recipe", .default_shortcut = "Ctrl+Shift+D", .category = .tab },
    .{ .target = .{ .action = .split_right }, .id = "split_right", .label = "Split pane right", .default_shortcut = "", .category = .pane },
    .{ .target = .{ .action = .split_down }, .id = "split_down", .label = "Split pane down", .default_shortcut = "", .category = .pane },
    .{ .target = .{ .action = .toggle_pane_zoom }, .id = "toggle_pane_zoom", .label = "Toggle pane zoom", .default_shortcut = "Ctrl+Shift+Z", .category = .pane },
    .{ .target = .{ .action = .next_pane }, .id = "next_pane", .label = "Next pane", .default_shortcut = "", .category = .pane },
    .{ .target = .{ .action = .previous_pane }, .id = "previous_pane", .label = "Previous pane", .default_shortcut = "", .category = .pane },
    .{ .target = .{ .action = .balance_panes }, .id = "balance_panes", .label = "Balance pane splits", .default_shortcut = "", .category = .pane },
    .{ .target = .{ .action = .open_local }, .id = "open_local", .label = "Open Local shell", .default_shortcut = "", .category = .application },
    .{ .target = .{ .action = .recover_instance }, .id = "recover_instance", .label = "Restart pane", .default_shortcut = "Ctrl+Shift+R", .category = .pane },
    .{ .target = .{ .action = .open_settings }, .id = "open_settings", .label = "Open settings", .default_shortcut = "Ctrl+,", .category = .application },
    .{ .target = .{ .action = .open_command_palette }, .id = "command_palette", .label = "Command Palette", .default_shortcut = "Ctrl+Shift+P", .category = .application },
    .{ .target = .{ .action = .open_profile_menu }, .id = "profile_menu", .label = "Profile menu", .default_shortcut = "Ctrl+Shift+Space", .category = .application },
    .{ .target = .{ .action = .close_pane }, .id = "close_pane", .label = "Close pane / tab", .default_shortcut = "Ctrl+Shift+W", .category = .pane },
    .{ .target = .{ .action = .toggle_fullscreen }, .id = "toggle_fullscreen", .label = "Toggle fullscreen", .default_shortcut = "F11", .category = .window },
    .{ .target = .{ .action = .next_tab }, .id = "next_tab", .label = "Next tab", .default_shortcut = "Ctrl+Tab", .category = .tab },
    .{ .target = .{ .action = .previous_tab }, .id = "previous_tab", .label = "Previous tab", .default_shortcut = "Ctrl+Shift+Tab", .category = .tab },
    .{ .target = .{ .action = .close_tab }, .id = "close_tab", .label = "Close entire tab", .default_shortcut = "", .category = .tab },
    .{ .target = .{ .action = .move_tab_left }, .id = "move_tab_left", .label = "Move tab left", .default_shortcut = "Ctrl+Shift+PageUp", .category = .tab },
    .{ .target = .{ .action = .move_tab_right }, .id = "move_tab_right", .label = "Move tab right", .default_shortcut = "Ctrl+Shift+PageDown", .category = .tab },
    .{ .target = .{ .action = .take_size_control }, .id = "take_size_control", .label = "Take pane size control", .default_shortcut = "", .category = .pane },
    .{ .target = .{ .action = .stop_resizing }, .id = "stop_resizing", .label = "Stop resizing pane", .default_shortcut = "", .category = .pane },
    .{ .target = .toggle_find, .id = "toggle_find", .label = "Toggle terminal find", .default_shortcut = "Ctrl+Shift+F", .category = .terminal },
    .{ .target = .{ .select_tab = 0 }, .id = "select_tab_1", .label = "Select tab 1", .default_shortcut = "Ctrl+1", .category = .tab },
    .{ .target = .{ .select_tab = 1 }, .id = "select_tab_2", .label = "Select tab 2", .default_shortcut = "Ctrl+2", .category = .tab },
    .{ .target = .{ .select_tab = 2 }, .id = "select_tab_3", .label = "Select tab 3", .default_shortcut = "Ctrl+3", .category = .tab },
    .{ .target = .{ .select_tab = 3 }, .id = "select_tab_4", .label = "Select tab 4", .default_shortcut = "Ctrl+4", .category = .tab },
    .{ .target = .{ .select_tab = 4 }, .id = "select_tab_5", .label = "Select tab 5", .default_shortcut = "Ctrl+5", .category = .tab },
    .{ .target = .{ .select_tab = 5 }, .id = "select_tab_6", .label = "Select tab 6", .default_shortcut = "Ctrl+6", .category = .tab },
    .{ .target = .{ .select_tab = 6 }, .id = "select_tab_7", .label = "Select tab 7", .default_shortcut = "Ctrl+7", .category = .tab },
    .{ .target = .{ .select_tab = 7 }, .id = "select_tab_8", .label = "Select tab 8", .default_shortcut = "Ctrl+8", .category = .tab },
    .{ .target = .{ .adjust_font = -1 }, .id = "font_decrease", .label = "Decrease terminal font", .default_shortcut = "Ctrl+-", .category = .terminal },
    .{ .target = .{ .adjust_font = 1 }, .id = "font_increase", .label = "Increase terminal font", .default_shortcut = "Ctrl+Plus", .category = .terminal },
    .{ .target = .copy_selection, .id = "copy_selection", .label = "Copy terminal selection", .default_shortcut = "Ctrl+Shift+C", .category = .terminal },
    .{ .target = .paste_clipboard, .id = "paste_clipboard", .label = "Paste clipboard", .default_shortcut = "Ctrl+Shift+V", .category = .terminal },
    .{ .target = .history_oldest, .id = "history_oldest", .label = "Jump to oldest history", .default_shortcut = "Ctrl+Shift+Home", .category = .terminal },
    .{ .target = .history_live, .id = "history_live", .label = "Return history to LIVE", .default_shortcut = "Ctrl+Shift+End", .category = .terminal },
    .{ .target = .{ .history_page = 1 }, .id = "history_page_up", .label = "History page up", .default_shortcut = "Shift+PageUp", .category = .terminal },
    .{ .target = .{ .history_page = -1 }, .id = "history_page_down", .label = "History page down", .default_shortcut = "Shift+PageDown", .category = .terminal },
    .{ .target = .{ .pane_focus = .left }, .id = "focus_pane_left", .label = "Focus pane left", .default_shortcut = "", .category = .pane_navigation },
    .{ .target = .{ .pane_focus = .right }, .id = "focus_pane_right", .label = "Focus pane right", .default_shortcut = "", .category = .pane_navigation },
    .{ .target = .{ .pane_focus = .up }, .id = "focus_pane_up", .label = "Focus pane up", .default_shortcut = "", .category = .pane_navigation },
    .{ .target = .{ .pane_focus = .down }, .id = "focus_pane_down", .label = "Focus pane down", .default_shortcut = "", .category = .pane_navigation },
    .{ .target = .{ .pane_resize = .left }, .id = "resize_pane_left", .label = "Resize pane left", .default_shortcut = "", .category = .pane_navigation },
    .{ .target = .{ .pane_resize = .right }, .id = "resize_pane_right", .label = "Resize pane right", .default_shortcut = "", .category = .pane_navigation },
    .{ .target = .{ .pane_resize = .up }, .id = "resize_pane_up", .label = "Resize pane up", .default_shortcut = "", .category = .pane_navigation },
    .{ .target = .{ .pane_resize = .down }, .id = "resize_pane_down", .label = "Resize pane down", .default_shortcut = "", .category = .pane_navigation },
    .{ .target = .{ .pane_swap = .left }, .id = "swap_pane_left", .label = "Swap pane left", .default_shortcut = "", .category = .pane_navigation },
    .{ .target = .{ .pane_swap = .right }, .id = "swap_pane_right", .label = "Swap pane right", .default_shortcut = "", .category = .pane_navigation },
    .{ .target = .{ .pane_swap = .up }, .id = "swap_pane_up", .label = "Swap pane up", .default_shortcut = "", .category = .pane_navigation },
    .{ .target = .{ .pane_swap = .down }, .id = "swap_pane_down", .label = "Swap pane down", .default_shortcut = "", .category = .pane_navigation },
};

/// The persisted shortcut vocabulary is ASCII or a named functional
/// key. Null is deliberately unbound, not a fabricated keycode.
pub const Key = union(enum) { ascii: u7, named: VT.NamedKey };

/// Only application modifier bits participate; locks never affect a chord.
pub fn modifiers(mod: VT.InputModifier) u8 {
    return @as(u8, if (mod.shift) 1 else 0) |
        @as(u8, if (mod.control) 2 else 0) |
        @as(u8, if (mod.alt) 4 else 0) |
        @as(u8, if (mod.super) 8 else 0);
}

fn plusKey(key: Key, shifted: bool) bool {
    return key == .ascii and (key.ascii == '+' or (key.ascii == '=' and shifted));
}

/// One normalized, backend-independent chord.
pub const Shortcut = struct {
    key: ?Key = null,
    mods: u8 = 0,

    /// Treat shifted equals as the persisted Plus alias.
    pub fn matches(self: Shortcut, candidate: ?Key, mod: VT.InputModifier) bool {
        const wanted = self.key orelse return false;
        const key = candidate orelse return false;
        var actual = modifiers(mod);
        if (wanted == .ascii and wanted.ascii == '+' and plusKey(key, mod.shift)) {
            if (self.mods & 1 == 0) actual &= ~@as(u8, 1);
            return actual == self.mods;
        }
        return std.meta.eql(wanted, key) and self.mods == actual;
    }
};

/// Parses bounded persisted shortcuts; unknown keys or duplicate modifiers are errors.
pub fn parse(text: []const u8) error{InvalidShortcut}!Shortcut {
    if (text.len == 0) return .{};
    if (text.len > 63) return error.InvalidShortcut;
    var result: Shortcut = .{};
    var tokens = std.mem.splitScalar(u8, text, '+');
    while (tokens.next()) |token| {
        if (token.len == 0) return error.InvalidShortcut;
        const bit: u8 = if (std.ascii.eqlIgnoreCase(token, "Shift")) 1 else if (std.ascii.eqlIgnoreCase(token, "Ctrl") or std.ascii.eqlIgnoreCase(token, "Control")) 2 else if (std.ascii.eqlIgnoreCase(token, "Alt")) 4 else if (std.ascii.eqlIgnoreCase(token, "Super") or std.ascii.eqlIgnoreCase(token, "Win") or std.ascii.eqlIgnoreCase(token, "Meta")) 8 else 0;
        if (bit != 0) {
            if (result.mods & bit != 0) return error.InvalidShortcut;
            result.mods |= bit;
            continue;
        }
        if (result.key != null) return error.InvalidShortcut;
        result.key = try parseKey(token);
    }
    if (result.key == null) return error.InvalidShortcut;
    return result;
}

/// Owns bounded editable binding text and the parsed runtime chord.
pub const Binding = struct { shortcut: Shortcut = .{}, text: [64]u8 = @splat(0), len: u8 = 0, customized: bool = false };
/// Borrowed schema-compatible persisted override, consumed synchronously.
pub const Override = struct { action: []const u8 = "", shortcut: []const u8 = "" };
/// Exact whole-table validation failures, including duplicate persisted ids.
pub const LoadError = SetError || error{ MappingLimit, DuplicateMapping };
/// Precise binding validation failures; collision never mutates either row.
pub const SetError = error{ InvalidMapping, InvalidShortcut, BindingConflict };
/// Fixed registry state; one owner serves dispatch, palette and settings.
pub const Bindings = struct {
    rows: [definitions.len]Binding = @splat(.{}),

    /// Loads every default, including deliberately unbound rows.
    pub fn init() !Bindings {
        var bindings: Bindings = .{};
        for (definitions, 0..) |definition, index| {
            bindings.rows[index].shortcut = try parse(definition.default_shortcut);
            bindings.rows[index].len = @intCast(definition.default_shortcut.len);
            @memcpy(bindings.rows[index].text[0..definition.default_shortcut.len], definition.default_shortcut);
        }
        return bindings;
    }

    /// Loads all overrides before validating conflicts, so valid chord swaps remain atomic.
    pub fn fromOverrides(overrides: []const Override) LoadError!Bindings {
        if (overrides.len > definitions.len) return error.MappingLimit;
        var result = try init();
        var seen: [definitions.len]bool = @splat(false);
        for (overrides) |row| {
            const index = indexForId(row.action) orelse return error.InvalidMapping;
            if (seen[index]) return error.DuplicateMapping;
            seen[index] = true;
            const shortcut = try parse(row.shortcut);
            var next: Binding = .{ .shortcut = shortcut, .len = @intCast(row.shortcut.len), .customized = !std.mem.eql(u8, row.shortcut, definitions[index].default_shortcut) };
            @memcpy(next.text[0..row.shortcut.len], row.shortcut);
            result.rows[index] = next;
        }
        for (result.rows, 0..) |a, index| for (result.rows[index + 1 ..]) |b|
            if (overlaps(a.shortcut, b.shortcut)) return error.BindingConflict;
        return result;
    }

    /// Returns the one mapping matching a physical chord.
    pub fn find(self: *const Bindings, key: ?Key, mod: VT.InputModifier) ?usize {
        for (self.rows, 0..) |binding, index| if (binding.shortcut.matches(key, mod)) return index;
        return null;
    }

    /// Applies one valid conflict-free chord atomically.
    pub fn set(self: *Bindings, index: usize, text: []const u8) SetError!void {
        if (index >= self.rows.len) return error.InvalidMapping;
        const shortcut = try parse(text);
        if (shortcut.key != null) for (self.rows, 0..) |binding, other| {
            if (other != index and overlaps(binding.shortcut, shortcut)) return error.BindingConflict;
        };
        var next: Binding = .{ .shortcut = shortcut, .len = @intCast(text.len), .customized = !std.mem.eql(u8, text, definitions[index].default_shortcut) };
        @memcpy(next.text[0..text.len], text);
        self.rows[index] = next;
    }
};

/// Resolves an exact persisted id; unknown ids are never silently ignored.
pub fn indexForId(id: []const u8) ?usize {
    for (definitions, 0..) |definition, index| if (std.mem.eql(u8, definition.id, id)) return index;
    return null;
}

test "daily defaults preserve Local mappings, unbound Alt directions and shifted Plus" {
    const bindings = try Bindings.init();
    try std.testing.expectEqual(@as(usize, 54), definitions.len);
    for (definitions, bindings.rows) |definition, binding| {
        if (definition.target == .pane_focus or definition.target == .pane_resize or definition.target == .pane_swap)
            try std.testing.expectEqual(@as(?Key, null), binding.shortcut.key);
    }
    for ([_][]const u8{ "rename_tab", "reset_tab_title" }) |id| {
        const index = indexForId(id) orelse return error.MissingBinding;
        try std.testing.expectEqual(@as(?Key, null), bindings.rows[index].shortcut.key);
    }
    const plus = try parse("Ctrl+Plus");
    try std.testing.expect(plus.matches(.{ .ascii = '=' }, .{ .control = true, .shift = true }));
    try std.testing.expect(!plus.matches(.{ .ascii = '=' }, .{ .shift = true }));
}

test "pane actions retain persisted mapping ids while exposing their current meaning" {
    const cases = [_]struct { id: []const u8, action: Action, label: []const u8 }{
        .{ .id = "split_right", .action = .split_right, .label = "Split pane right" },
        .{ .id = "split_down", .action = .split_down, .label = "Split pane down" },
        .{ .id = "take_size_control", .action = .take_size_control, .label = "Take pane size control" },
        .{ .id = "stop_resizing", .action = .stop_resizing, .label = "Stop resizing pane" },
        .{ .id = "recover_instance", .action = .recover_instance, .label = "Restart pane" },
    };
    for (cases) |entry| {
        const index = indexForId(entry.id) orelse return error.MissingBinding;
        const definition = definitions[index];
        try std.testing.expectEqualStrings(entry.id, definition.id);
        try std.testing.expectEqualStrings(entry.label, definition.label);
        try std.testing.expectEqual(Target{ .action = entry.action }, definition.target);
        try std.testing.expectEqual(Category.pane, definition.category);
    }
    const overrides = [_]Override{
        .{ .action = "split_right", .shortcut = "F7" },
        .{ .action = "split_down", .shortcut = "F8" },
    };
    const loaded = try Bindings.fromOverrides(&overrides);
    try std.testing.expectEqual(indexForId("split_right"), loaded.find(.{ .named = .f7 }, .{}));
    try std.testing.expectEqual(indexForId("split_down"), loaded.find(.{ .named = .f8 }, .{}));
}

test "invalid or conflicting saved bindings leave every registry row unchanged" {
    var bindings = try Bindings.init();
    const before = bindings;
    try std.testing.expectError(error.BindingConflict, bindings.set(2, "Ctrl+T"));
    try std.testing.expectError(error.InvalidShortcut, bindings.set(2, "Ctrl+Ctrl+D"));
    try std.testing.expectError(error.InvalidShortcut, bindings.set(2, "Ctrl+"));
    try std.testing.expectEqualDeep(before, bindings);
    try bindings.set(2, "");
    try std.testing.expectEqual(@as(?Key, null), bindings.rows[2].shortcut.key);
    try std.testing.expect(indexForId("no_such_mapping") == null);
}

const Named = struct { label: []const u8, key: VT.NamedKey };
const named_keys = [_]Named{
    .{ .label = "Enter", .key = .enter },    .{ .label = "Tab", .key = .tab },
    .{ .label = "Escape", .key = .escape },  .{ .label = "Backspace", .key = .backspace },
    .{ .label = "Delete", .key = .delete },  .{ .label = "Insert", .key = .insert },
    .{ .label = "Home", .key = .home },      .{ .label = "End", .key = .end },
    .{ .label = "PageUp", .key = .page_up }, .{ .label = "PageDown", .key = .page_down },
    .{ .label = "Left", .key = .left },      .{ .label = "Right", .key = .right },
    .{ .label = "Up", .key = .up },          .{ .label = "Down", .key = .down },
};

/// Formats one recording into the same persisted vocabulary as dispatch.
pub fn format(candidate: ?Key, mod: VT.InputModifier, buffer: []u8) ![]const u8 {
    const key = candidate orelse return error.InvalidShortcut;
    var name_buffer: [16]u8 = undefined;
    const plus = plusKey(key, mod.shift);
    const name = if (plus) "Plus" else switch (key) {
        .ascii => |value| blk: {
            if (value == ' ') break :blk "Space";
            if (value < 0x21 or value > 0x7e) return error.InvalidShortcut;
            name_buffer[0] = std.ascii.toUpper(value);
            break :blk name_buffer[0..1];
        },
        .named => |value| blk: {
            for (named_keys) |entry| if (entry.key == value) break :blk entry.label;
            if (@backingInt(value) >= @backingInt(VT.NamedKey.f1) and @backingInt(value) <= @backingInt(VT.NamedKey.f12))
                break :blk try std.fmt.bufPrint(&name_buffer, "F{d}", .{@backingInt(value) - @backingInt(VT.NamedKey.f1) + 1});
            return error.InvalidShortcut;
        },
    };
    const result = try std.fmt.bufPrint(buffer, "{s}{s}{s}{s}{s}", .{
        if (mod.control) "Ctrl+" else "",
        if (mod.alt) "Alt+" else "",
        if (mod.super) "Super+" else "",
        if (!plus and mod.shift) "Shift+" else "",
        name,
    });
    const shortcut = try parse(result);
    std.debug.assert(shortcut.key != null);
    return result;
}

fn parseKey(token: []const u8) error{InvalidShortcut}!Key {
    if (token.len == 1 and token[0] >= 32 and token[0] <= 126 and token[0] != '+') return .{ .ascii = @intCast(std.ascii.toLower(token[0])) };
    if (std.ascii.eqlIgnoreCase(token, "Space")) return .{ .ascii = ' ' };
    if (std.ascii.eqlIgnoreCase(token, "Plus")) return .{ .ascii = '+' };
    if (std.ascii.eqlIgnoreCase(token, "Esc")) return .{ .named = .escape };
    for (named_keys) |entry| if (std.ascii.eqlIgnoreCase(token, entry.label)) return .{ .named = entry.key };
    if (token.len >= 2 and (token[0] == 'F' or token[0] == 'f')) {
        const number = std.fmt.parseInt(u8, token[1..], 10) catch return error.InvalidShortcut;
        if (number >= 1 and number <= 12) return .{ .named = @fromBackingInt(@intCast(@backingInt(VT.NamedKey.f1) + number - 1)) };
    }
    return error.InvalidShortcut;
}

fn overlaps(a: Shortcut, b: Shortcut) bool {
    const first = a.key orelse return false;
    const second = b.key orelse return false;
    for ([_]Key{ first, second, .{ .ascii = '+' }, .{ .ascii = '=' } }) |key| {
        for (0..16) |bits| {
            const mod: VT.InputModifier = .{ .shift = bits & 1 != 0, .control = bits & 2 != 0, .alt = bits & 4 != 0, .super = bits & 8 != 0 };
            if (a.matches(key, mod) and b.matches(key, mod)) return true;
        }
    }
    return false;
}

test "Plus aliases cannot shadow another active binding and legacy modifier order remains readable" {
    var bindings = try Bindings.init();
    const before = bindings;
    try std.testing.expectError(error.BindingConflict, bindings.set(2, "Ctrl+Shift+="));
    try std.testing.expectEqualDeep(before, bindings);
    const legacy = try parse("F5+Meta");
    try std.testing.expect(legacy.matches(.{ .named = .f5 }, .{ .super = true }));
    try std.testing.expectError(error.InvalidShortcut, parse("Ctrl+F13"));
}

test "saved mapping tables permit complete chord swaps but reject duplicate and conflicting rows" {
    const values = [_]Override{
        .{ .action = "new_tab", .shortcut = "F11" },
        .{ .action = "toggle_fullscreen", .shortcut = "Ctrl+T" },
    };
    const swapped = try Bindings.fromOverrides(&values);
    try std.testing.expectEqual(@as(?usize, 0), swapped.find(.{ .named = .f11 }, .{}));
    try std.testing.expectEqual(indexForId("toggle_fullscreen"), swapped.find(.{ .ascii = 't' }, .{ .control = true }));
    try std.testing.expectError(error.BindingConflict, Bindings.fromOverrides(values[0..1]));
    try std.testing.expectError(error.DuplicateMapping, Bindings.fromOverrides(&.{ values[0], values[0] }));
    try std.testing.expectError(error.InvalidMapping, Bindings.fromOverrides(&.{.{ .action = "missing", .shortcut = "" }}));
}

test "physical shortcut recording preserves semantic Plus and named modifier chords" {
    var buffer: [64]u8 = undefined;
    const plus = try format(.{ .ascii = '=' }, .{ .control = true, .shift = true }, &buffer);
    try std.testing.expectEqualStrings("Ctrl+Plus", plus);
    try std.testing.expect((try parse(plus)).matches(.{ .ascii = '=' }, .{ .control = true, .shift = true }));
    try std.testing.expectEqualStrings("Alt+Shift+F5", try format(.{ .named = .f5 }, .{ .alt = true, .shift = true }, &buffer));
    try std.testing.expectEqualStrings("Ctrl+Alt+T", try format(.{ .ascii = 't' }, .{ .control = true, .alt = true }, &buffer));
    try std.testing.expectEqualStrings("Ctrl+Shift+G", try format(.{ .ascii = 'g' }, .{ .control = true, .shift = true }, &buffer));
    try std.testing.expectError(error.InvalidShortcut, format(.{ .named = .left_control }, .{ .control = true }, &buffer));
    var tiny: [2]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, format(.{ .named = .left }, .{ .control = true }, &tiny));
}

test "persisted shortcut recording round trips every supported normalized key and modifier combination" {
    var buffer: [64]u8 = undefined;
    var keys: [128]Key = undefined;
    var count: usize = 0;
    for (32..127) |value| {
        if (value >= 'A' and value <= 'Z') continue; // normalized ASCII facts
        keys[count] = .{ .ascii = @intCast(value) };
        count += 1;
    }
    for (named_keys) |entry| {
        keys[count] = .{ .named = entry.key };
        count += 1;
    }
    for (0..12) |i| {
        keys[count] = .{ .named = @fromBackingInt(@intCast(@backingInt(VT.NamedKey.f1) + i)) };
        count += 1;
    }
    for (keys[0..count]) |key| {
        for (0..16) |bits| {
            const mod: VT.InputModifier = .{ .shift = bits & 1 != 0, .control = bits & 2 != 0, .alt = bits & 4 != 0, .super = bits & 8 != 0, .caps_lock = true, .num_lock = true };
            const recorded = try format(key, mod, &buffer);
            const chord = try parse(recorded);
            try std.testing.expect(chord.matches(key, mod));
        }
    }
    try std.testing.expectError(error.InvalidShortcut, format(null, .{}, &buffer));
}
