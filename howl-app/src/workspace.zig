//! Local workspace ownership shared by the selected graphical host.
//! Neither the window backend nor its renderer defines application actions.
const std = @import("std");
const clipboard_ui = @import("clipboard_ui.zig");
const fields = @import("field_policy.zig");
const config = @import("config.zig");
const discovery = @import("discovery.zig");
const terminal = @import("terminal.zig");
const terminal_cursor = @import("cursor.zig");
const app_presentation = @import("presentation.zig");
const font_owner = @import("fonts.zig");
const commands = @import("howl_vt_output_commands");
const vt = @import("howl_vt");
const layout = @import("layout.zig");
const chrome = @import("chrome.zig");
const keybindings = @import("keybindings.zig");
const widgets = @import("widgets.zig");
const tab_title = @import("tab_title.zig");
const find = @import("find.zig");
const status_toast = @import("status_toast.zig");
const allocator = std.heap.smp_allocator;

/// Maximum independently owned Local tabs.
pub const tab_limit = 8;
/// Exact creation failures shared by all local graphical hosts.
pub const CreationError = @typeInfo(@typeInfo(@TypeOf(terminal.Terminal.create)).@"fn".return_type.?).error_union.error_set || error{ InvalidColor, InvalidTheme };

/// Per-pane accepted find editor state.
pub const FindEditor = struct {
    edit: widgets.Text = .{},
    serial: u64 = 0,
    bytes: [find.query_limit]u8 = undefined,
    len: usize = 0,
};

/// Stable copied hit identity from an accepted frame.
pub const SelectionHit = struct { point: vt.Terminal.TextPoint, columns: u16, alternate: bool };

const Backend = @import("main.zig").PaneCanvas;
/// Backend-specific pane update and paint error union.
pub const GraphicsFailure = @typeInfo(@typeInfo(@TypeOf(Backend.update)).@"fn".return_type.?).error_union.error_set ||
    @typeInfo(@typeInfo(@TypeOf(Backend.draw)).@"fn".return_type.?).error_union.error_set;

/// Own one Local worker, accepted frame, and host presentation state.
pub const Pane = struct {
    owner: ?*terminal.Terminal = null,
    recipe: config.Recipe,
    creation_failure: ?CreationError = null,
    canvas: Backend,
    blink: terminal_cursor.Blink = .{},
    motion: terminal_cursor.Motion = .{},
    rows: u16 = 0,
    columns: u16 = 0,
    size_control: bool = true,
    font_size: u16 = 15,
    font_overridden: bool = false,
    selection_serial: u64 = 0,
    selection_failure_reported: u64 = 0,
    selection_hit: ?SelectionHit = null,
    finder: ?FindEditor = null,
    cell_size: ?commands.Size = null,
    font_failure: ?terminal.ConfigureError = null,
    // A settings rollback may be rejected behind PTY input pressure. Until a
    // later configuration reconciles it, the staged lattice remains canonical.
    font_repair_pending: bool = false,
    graphics_failure: ?GraphicsFailure = null,

    /// Borrow the exact live worker.
    pub fn requireOwner(self: *@This()) error{PaneUnavailable}!*terminal.Terminal {
        return self.owner orelse error.PaneUnavailable;
    }
    /// Copy current worker facts without acquiring another VT owner.
    pub fn snapshot(self: *@This()) terminal.Status {
        return if (self.owner) |owner| owner.snapshot() else .{};
    }
    /// Submit through the pane's exact live worker.
    pub fn submit(self: *@This(), task: terminal.Task) !void {
        try (try self.requireOwner()).submit(task);
    }
};
/// Own one Local recipe and bounded pane layout.
pub const Tab = struct {
    recipe: config.Recipe,
    title: tab_title.Title = .{},
    tree: layout.Tree = layout.Tree.init(),
    panes: [layout.pane_limit]?*Pane = @splat(null),
};
/// The title editor borrows its live tab until retirement.
pub const RenameEditor = struct {
    tab: *Tab,
    edit: widgets.Text = .{},
    bytes: [tab_title.limit]u8 = undefined,
    len: usize = 0,
};

/// The actual tab inventory, active index and running lifetime.
pub const State = struct {
    tabs: [tab_limit]?*Tab = @splat(null),
    tab_count: u8 = 0,
    active: u8 = 0,
    running: bool = true,
};

const Host = @import("main.zig").App;

/// Borrow the current active tab.
pub fn tab(self: *Host) *Tab {
    return self.workspace.tabs[self.workspace.active].?;
}

/// Borrow the current active pane.
pub fn pane(self: *Host) *Pane {
    return self.tab().panes[self.tab().tree.active].?;
}

/// Resolve the shared caption geometry.
pub fn headerTabs(self: *const Host, width: f32) chrome.Tabs {
    return chrome.Tabs.init(self.workspace.tab_count, width, self.configuration.value.tab_width == .fit);
}

/// Return the persisted header visibility policy.
pub fn headerHeight(self: *const Host) f32 {
    return if (self.configuration.value.hide_single_tab and self.workspace.tab_count <= 1) 0 else chrome.height;
}

/// Resolve the exact logical pane layout region.
pub fn terminalBody(self: *const Host) layout.Rect {
    const top = self.headerHeight();
    return .{ .x = 0, .y = top, .width = @max(1, self.width), .height = @max(1, self.height - top) };
}

/// Resolve a recipe font size against the saved default.
pub fn profileFont(self: *const Host, recipe: config.Profile) u16 {
    return @intCast(if (recipe.font_pixels != 0) recipe.font_pixels else self.configuration.value.terminal_font_pixels);
}

/// Resolve the saved startup recipe.
pub fn startup(self: *const Host) !config.Profile {
    return self.configuration.defaultProfile();
}

/// Borrow the existing shared Text store and cursor stroke policy.
pub fn presentationConfig(self: *Host, fonts: *font_owner.Fonts, pixels: u16, stroke: u8) !app_presentation.Config {
    var result = try fonts.config(self.init.io, pixels);
    result.cursor_stroke_pixels = cursorStroke(pixels, stroke);
    return result;
}

/// Create the complete selected terminal worker with the original profile policy.
pub fn launch(self: *Host, recipe: config.Profile, font_size: u16) CreationError!*terminal.Terminal {
    var overrides: ?std.process.Environ.Map = if (recipe.environment.len != 0) try self.init.environ_map.clone(allocator) else null;
    defer if (overrides) |*map| map.deinit();
    if (overrides) |*map| for (recipe.environment) |entry| try map.put(entry.name, entry.value);
    const inherited: ?*const std.process.Environ.Map = if (overrides) |*map| map else if (@import("builtin").os.tag == .windows) self.init.environ_map else null;
    const pixels: u16 = @intFromFloat(@round(@as(f32, @floatFromInt(font_size)) * self.scale));
    const presentation = try presentationConfig(self, self.fonts, pixels, self.configuration.value.cursor_stroke_pixels);
    errdefer self.fonts.collect();
    return terminal.Terminal.createSelected(allocator, self.init.io, self.init.minimal.environ, .{
        .shell = if (recipe.shell.len != 0) recipe.shell else try discovery.defaultShell(self.init.environ_map),
        .command = if (recipe.command.len != 0) recipe.command else null,
        .arguments = recipe.arguments,
        .cwd = if (recipe.cwd.len != 0) recipe.cwd else null,
        .environment_map = inherited,
        .color_defaults = try self.configuration.value.terminal_colors.resolve(self.configuration.value.terminal_theme),
        .cursor_style = self.configuration.value.cursor_shape.style(),
        .rows = 37,
        .columns = 80,
    }, presentation, self.wake_descriptor, false, self.broker);
}

/// Create one owned pane or retain its explicit creation failure.
pub fn createPane(self: *Host, supplied: config.Profile, font_size: ?u16, origin: config.RecipeOrigin) !*Pane {
    const result = try allocator.create(Pane);
    errdefer allocator.destroy(result);
    result.* = .{
        .recipe = try config.Recipe.copy(allocator, supplied),
        .canvas = self.makeCanvas(),
        .font_size = font_size orelse profileFont(self, supplied),
    };
    result.recipe.origin = origin;
    result.owner = launch(self, result.recipe.value, result.font_size) catch |failure| blk: {
        result.creation_failure = failure;
        break :blk null;
    };
    return result;
}

/// Retire backend gestures, frame, worker, recipe and pane.
pub fn destroyPane(self: *Host, value: *Pane) void {
    self.retirePane(value);
    value.canvas.deinit();
    if (value.owner) |owner| owner.destroy();
    self.fonts.collect();
    value.recipe.deinit();
    allocator.destroy(value);
}

/// Retire all owned panes and the tab recipe.
pub fn destroyTab(self: *Host, value: *Tab) void {
    if (self.rename_editor) |editor| if (editor.tab == value) fields.clearRename(self);
    for (value.panes) |maybe| if (maybe) |p| destroyPane(self, p);
    value.recipe.deinit();
    allocator.destroy(value);
}

/// Observe tab, zoom and host visibility together.
pub fn panePotentiallyVisible(self: *const Host, tab_index: usize, slot: usize) bool {
    const tree = &self.workspace.tabs[tab_index].?.tree;
    return self.windowVisible() and tab_index == self.workspace.active and (!tree.zoomed or slot == tree.active);
}

/// Apply existing visible-worker projection policy.
pub fn syncVisible(self: *Host) void {
    clipboard_ui.syncClipboardFocus(self);
    self.visibility_retry_pending = false;
    for (self.workspace.tabs[0..self.workspace.tab_count], 0..) |maybe, index| {
        const t = maybe.?;
        for (t.panes, 0..) |maybe_p, slot| if (maybe_p) |p| {
            const visible = panePotentiallyVisible(self, index, slot);
            if (!visible) {
                p.canvas.hide();
                p.motion.reset();
            }
            if (p.owner) |owner| owner.setVisible(visible) catch |failure| {
                self.visibility_retry_pending = true;
                self.report(failure);
            };
        };
    }
}

/// Change tab with exact keyboard and visibility retirement.
pub fn selectTab(self: *Host, index: u8) !void {
    if (index >= self.workspace.tab_count or index == self.workspace.active) return;
    try self.loseKeyboard();
    fields.clearRename(self);
    self.workspace.active = index;
    syncVisible(self);
    try self.gainKeyboard();
}

/// Admit a new tab and initial pane before changing active state.
pub fn createTab(self: *Host, supplied: config.Profile, font_size: ?u16, origin: config.RecipeOrigin) !void {
    if (self.workspace.tab_count == tab_limit) return error.TabLimit;
    const value = try allocator.create(Tab);
    errdefer allocator.destroy(value);
    value.* = .{ .recipe = try config.Recipe.copy(allocator, supplied) };
    errdefer value.recipe.deinit();
    value.recipe.origin = origin;
    value.panes[0] = try createPane(self, value.recipe.value, font_size, origin);
    errdefer destroyPane(self, value.panes[0].?);
    try self.loseKeyboard();
    fields.clearRename(self);
    self.workspace.tabs[self.workspace.tab_count] = value;
    self.workspace.active = self.workspace.tab_count;
    self.workspace.tab_count += 1;
    syncVisible(self);
    self.gainKeyboard() catch |failure| self.report(failure);
}

/// Retire the active tab; closing the last ends the app.
pub fn closeTab(self: *Host) !void {
    try closeTabAt(self, self.workspace.active);
}

/// Retire one exact tab, preserving the active owner if it is not retiring.
fn closeTabAt(self: *Host, index: u8) !void {
    const focused = index == self.workspace.active;
    if (focused) try self.loseKeyboard() else self.retireLayoutGestures();
    const value = self.workspace.tabs[index].?;
    var i: usize = index;
    while (i + 1 < self.workspace.tab_count) : (i += 1) self.workspace.tabs[i] = self.workspace.tabs[i + 1];
    self.workspace.tab_count -= 1;
    self.workspace.tabs[self.workspace.tab_count] = null;
    if (self.workspace.tab_count == 0) {
        destroyTab(self, value);
        self.workspace.running = false;
        return;
    }
    if (index < self.workspace.active) self.workspace.active -= 1 else if (focused)
        self.workspace.active = @min(index, self.workspace.tab_count - 1);
    destroyTab(self, value);
    syncVisible(self);
    if (focused) try self.gainKeyboard();
}

/// Commit the candidate split only after its pane is admitted.
pub fn split(self: *Host, axis: layout.Axis) !void {
    var candidate = self.tab().tree;
    const slot = try candidate.split(axis);
    const value = try createPane(self, try startup(self), null, .saved);
    errdefer destroyPane(self, value);
    try self.loseKeyboard();
    self.tab().panes[slot] = value;
    self.tab().tree = candidate;
    syncVisible(self);
    self.gainKeyboard() catch |failure| self.report(failure);
}

/// Close one pane, or its entire final tab.
pub fn closePane(self: *Host) !void {
    try closePaneAt(self, self.workspace.active, self.tab().tree.active);
}

fn closePaneAt(self: *Host, index: u8, slot: u8) !void {
    const t = self.workspace.tabs[index].?;
    if (t.tree.count == 1) return closeTabAt(self, index);
    const focused = index == self.workspace.active and slot == t.tree.active;
    if (focused) try self.loseKeyboard() else if (index == self.workspace.active) self.retireLayoutGestures();
    const retiring = try t.tree.closeSlot(slot);
    destroyPane(self, t.panes[retiring].?);
    t.panes[retiring] = null;
    syncVisible(self);
    if (focused) try self.gainKeyboard();
}

/// A successful, fully drained explicit command may retire its own pane.
fn closeOnExit(origin: config.RecipeOrigin, status: terminal.Status) bool {
    if (origin != .one_shot or !status.closed or status.failure != null) return false;
    const exited = status.child_exit orelse return false;
    return exited == .code and exited.code == 0;
}

/// Consume completed one-shot lifetimes on worker notification only.
/// Do not activate a background pane or mutate the tree while borrowing its worker.
pub fn reapExited(self: *Host) !void {
    var index: u8 = 0;
    while (index < self.workspace.tab_count) {
        const t = self.workspace.tabs[index].?;
        var removed_tab = false;
        for (t.panes, 0..) |maybe, slot| {
            const p = maybe orelse continue;
            if (p.recipe.origin != .one_shot or !closeOnExit(p.recipe.origin, p.snapshot())) continue;
            // Status publication follows the last serviced output; drain its
            // host consequences again after observing that terminal boundary.
            try self.consequences();
            removed_tab = t.tree.count == 1;
            try closePaneAt(self, index, @intCast(slot));
            if (removed_tab) break;
        }
        if (!removed_tab) index += 1;
    }
}

/// Change active pane without retargeting a held key.
pub fn focusPane(self: *Host, slot: u8) !void {
    if (slot == self.tab().tree.active or self.tab().panes[slot] == null) return;
    try self.loseKeyboard();
    self.tab().tree.active = slot;
    syncVisible(self);
    try self.gainKeyboard();
}

/// Reorder the exact active tab identity.
pub fn moveTab(self: *Host, destination: u8) void {
    if (destination >= self.workspace.tab_count or destination == self.workspace.active) return;
    const value = self.tab();
    if (destination < self.workspace.active) {
        var i: usize = self.workspace.active;
        while (i > destination) : (i -= 1) self.workspace.tabs[i] = self.workspace.tabs[i - 1];
    } else {
        var i: usize = self.workspace.active;
        while (i < destination) : (i += 1) self.workspace.tabs[i] = self.workspace.tabs[i + 1];
    }
    self.workspace.tabs[destination] = value;
    self.workspace.active = destination;
}

/// Recover the actual worker or its presentation from the saved recipe.
pub fn recover(self: *Host) !void {
    const previous = self.pane();
    const status = previous.snapshot();
    if (previous.owner != null and status.failure == null and !status.closed) {
        if (previous.font_failure != null or previous.graphics_failure != null)
            try configureFont(self, previous, previous.font_size, false);
        try previous.submit(.retry_projection);
        return;
    }
    const next = try createPane(self, try savedRecipe(self.configuration, &previous.recipe), previous.font_size, previous.recipe.origin);
    next.font_overridden = previous.font_overridden;
    errdefer destroyPane(self, next);
    try self.loseKeyboard();
    self.tab().panes[self.tab().tree.active] = next;
    destroyPane(self, previous);
    syncVisible(self);
    self.gainKeyboard() catch |failure| self.report(failure);
}

/// Check contextual availability of an application action.
pub fn actionEnabled(self: *Host, action: keybindings.Action) bool {
    var panes: usize = 0;
    for (self.tab().panes) |p| if (p != null) {
        panes += 1;
    };
    return switch (action) {
        .new_tab, .duplicate_tab, .open_local => self.workspace.tab_count < tab_limit,
        .split_right, .split_down => panes < layout.pane_limit,
        .toggle_pane_zoom, .next_pane, .previous_pane, .balance_panes => panes > 1,
        .next_tab, .previous_tab => self.workspace.tab_count > 1,
        .move_tab_left => self.workspace.active > 0,
        .move_tab_right => self.workspace.active + 1 < self.workspace.tab_count,
        .reset_tab_title => self.tab().title.len != 0,
        .take_size_control => !self.pane().size_control,
        .stop_resizing => self.pane().size_control,
        .new_window, .toggle_fullscreen => @import("builtin").os.tag != .windows,
        else => true,
    };
}

/// Check contextual availability of a typed shortcut target.
pub fn targetEnabled(self: *Host, target: keybindings.Target) bool {
    return switch (target) {
        .action => |action| actionEnabled(self, action),
        .select_tab => |index| index < self.workspace.tab_count,
        .pane_focus, .pane_swap => |direction| self.tab().tree.neighbor(self.terminalBody(), direction) != null,
        .pane_resize => self.tab().tree.count > 1 and !self.tab().tree.zoomed,
        else => true,
    };
}

/// Resolve the physical resize extent of a controlled visible pane.
pub fn surfaceFor(self: *Host, value: *Pane) ?commands.Size {
    if (self.chooser) |chooser| if (chooser.previewed) return null;
    if (!value.size_control) return null;
    var places: [layout.pane_limit]layout.Placement = undefined;
    var dividers: [layout.pane_limit - 1]layout.Divider = undefined;
    const visible = self.tab().tree.layout(self.terminalBody(), &places, &dividers);
    for (places[0..visible.panes]) |place| if (self.tab().panes[place.pane] == value)
        return physicalSurface(place.rect, self.scale);
    return null;
}

/// Apply one transactional worker font reconfiguration.
pub fn configureFont(self: *Host, value: *Pane, logical_size: u16, resize: bool) terminal.ConfigureError!void {
    const pixels: u16 = @intFromFloat(@round(@as(f32, @floatFromInt(logical_size)) * self.scale));
    const owner = value.owner orelse {
        value.font_size = logical_size;
        return;
    };
    defer self.fonts.collect();
    const geometry = owner.reconfigure(try presentationConfig(self, self.fonts, pixels, self.configuration.value.cursor_stroke_pixels), if (resize) surfaceFor(self, value) else null) catch |failure| {
        value.font_failure = failure;
        return failure;
    };
    if (value.graphics_failure != null) {
        // The new generation ignores retired GPU residency and supplies complete resources.
        value.canvas.deinit();
        value.canvas = self.makeCanvas();
        value.graphics_failure = null;
    }
    value.font_size = logical_size;
    value.cell_size = geometry.cell_size;
    value.rows = geometry.rows;
    value.columns = geometry.columns;
    value.font_failure = null;
    value.font_repair_pending = false;
}

/// One staged worker font transition.
pub const FontChange = struct {
    pane: *Pane,
    size: u16,
    overridden: bool,
    geometry: ?app_presentation.Geometry = null,
};

/// Preserve the observed worker lattice when rollback is refused.
pub fn preserveStagedFont(change: FontChange, failure: terminal.ConfigureError) void {
    const geometry = change.geometry.?;
    const value = change.pane;
    // A failed rollback does not undo the worker's successful staged commit.
    // Keep the observed lattice authoritative for drawing and future resizing;
    // the next settings transaction retries the saved recipe explicitly.
    value.cell_size = geometry.cell_size;
    value.rows = geometry.rows;
    value.columns = geometry.columns;
    value.font_failure = failure;
    value.font_repair_pending = true;
}
/// Apply and persist a validated configuration.
pub fn applyConfiguration(self: *Host, candidate: *config.Config) !void {
    const target = try config.Config.path(allocator, self.init.environ_map);
    defer allocator.free(target);
    try applyConfigurationAt(self, candidate, .cwd(), target);
}
/// Apply and persist at an explicit path.
pub fn applyConfigurationAt(self: *Host, candidate: *config.Config, dir: std.Io.Dir, target: []const u8) !void {
    try updateConfiguration(self, candidate, dir, target, true);
}
/// Stage every worker and painter before publishing configuration.
pub fn updateConfiguration(self: *Host, candidate: *config.Config, dir: std.Io.Dir, target: []const u8, persist: bool) !void {
    defer self.fonts.collect();
    const bindings = try keybindings.Bindings.fromOverrides(candidate.value.keybindings);
    const previous_colors = try self.configuration.value.terminal_colors.resolve(self.configuration.value.terminal_theme);
    const next_colors = try candidate.value.terminal_colors.resolve(candidate.value.terminal_theme);
    const colors_changed = !std.meta.eql(previous_colors, next_colors);
    const cursor_changed = self.configuration.value.cursor_shape != candidate.value.cursor_shape;
    const stroke_changed = self.configuration.value.cursor_stroke_pixels != candidate.value.cursor_stroke_pixels;
    var paths_changed = false;
    for (self.configuration.value.font.paths(), candidate.value.font.paths()) |old, new| {
        paths_changed = paths_changed or !std.mem.eql(u8, old, new);
    }
    var next_fonts: ?font_owner.Fonts = null;
    defer if (next_fonts) |*owned| owned.deinit();
    var next_ui: ?Host.ConfigurationPainter = null;
    defer if (next_ui) |*owned| owned.*.deinit();
    if (paths_changed) {
        next_fonts = try font_owner.Fonts.discover(allocator, self.init.environ_map, candidate.value.font.paths());
        next_ui = try self.stageConfigurationPainter(&next_fonts.?);
    }
    const fonts = if (next_fonts) |*value| value else self.fonts;
    var changes: [tab_limit * layout.pane_limit]FontChange = undefined;
    var count: usize = 0;
    errdefer rollbackFonts(self, changes[0..count]);
    for (self.workspace.tabs[0..self.workspace.tab_count]) |maybe_tab| for (maybe_tab.?.panes) |maybe_pane| if (maybe_pane) |p| {
        const old = try savedRecipe(self.configuration, &p.recipe);
        const new = try savedRecipe(candidate, &p.recipe);
        const reset = old.font_pixels != new.font_pixels;
        const overridden = p.font_overridden and !reset;
        const size: u16 = if (overridden) p.font_size else @intCast(if (new.font_pixels != 0) new.font_pixels else candidate.value.terminal_font_pixels);
        var change: FontChange = .{ .pane = p, .size = size, .overridden = overridden };
        const status = p.snapshot();
        if (p.owner) |owner| {
            if ((paths_changed or size != p.font_size or stroke_changed or p.font_repair_pending) and status.failure == null and !status.closed) {
                const pixels: u16 = @intFromFloat(@round(@as(f32, @floatFromInt(size)) * self.scale));
                // Stage presentation with the canonical grid unchanged. A failed save must
                // not reset history through a temporary column change.
                change.geometry = try owner.reconfigure(try presentationConfig(self, fonts, pixels, candidate.value.cursor_stroke_pixels), null);
            }
        }
        changes[count] = change;
        count += 1;
    };
    // The private atomic file is replaced only after every font transaction succeeds.
    if (persist) try candidate.saveAt(self.init.io, dir, target);
    for (changes[0..count]) |change| {
        const p = change.pane;
        p.font_size = change.size;
        p.font_overridden = change.overridden;
        if (change.geometry) |geometry| {
            p.cell_size = geometry.cell_size;
            p.rows = geometry.rows;
            p.columns = geometry.columns;
            p.font_failure = null;
            p.font_repair_pending = false;
            if (p.graphics_failure != null) {
                p.canvas.deinit();
                p.canvas = self.makeCanvas();
                p.graphics_failure = null;
            }
        }
    }
    // Swapping returns the old configuration to the caller's existing cleanup path.
    std.mem.swap(config.Config, self.configuration, candidate);
    self.bindings = bindings;
    if (colors_changed) {
        for (self.workspace.tabs[0..self.workspace.tab_count]) |maybe_tab| for (maybe_tab.?.panes) |maybe_pane| if (maybe_pane) |target_pane| {
            if (target_pane.owner) |owner| owner.setColorDefaults(next_colors);
        };
    }
    if (cursor_changed) {
        for (self.workspace.tabs[0..self.workspace.tab_count]) |maybe_tab| for (maybe_tab.?.panes) |maybe_pane| if (maybe_pane) |target_pane| {
            if (target_pane.owner) |owner| owner.setDefaultCursorStyle(self.configuration.value.cursor_shape.style());
        };
    }
    if (next_ui) |owned| {
        self.adoptConfigurationPainter(owned);
        next_ui = null;
    }
    if (next_fonts) |owned| {
        self.fonts.deinit();
        self.fonts.* = owned;
        next_fonts = null;
    }
}
fn rollbackFonts(self: *Host, changes: []const FontChange) void {
    for (changes) |change| {
        if (change.geometry == null) continue;
        const p = change.pane;
        const owner = p.owner orelse continue;
        const pixels: u16 = @intFromFloat(@round(@as(f32, @floatFromInt(p.font_size)) * self.scale));
        const presentation = presentationConfig(self, self.fonts, pixels, self.configuration.value.cursor_stroke_pixels) catch |failure| {
            preserveStagedFont(change, failure);
            continue;
        };
        const geometry = owner.reconfigure(presentation, null) catch |failure| {
            preserveStagedFont(change, failure);
            continue;
        };
        p.cell_size = geometry.cell_size;
        p.rows = geometry.rows;
        p.columns = geometry.columns;
        p.font_failure = null;
        p.font_repair_pending = false;
    }
}

/// Resolve the actual notice and program-status lifetime.
pub fn toastState(self: *Host, now: u64) ?status_toast.View {
    self.expireNotice(now);
    self.toast_animated = false;
    var status: terminal.Status = .{};
    var owner: ?u16 = null;
    if (self.workspace.tab_count != 0) {
        const current_tab = self.tab();
        owner = @as(u16, self.workspace.active) * layout.pane_limit + current_tab.tree.active;
        if (current_tab.panes[current_tab.tree.active]) |owned_pane| status = owned_pane.snapshot();
    }
    // A completion is visible briefly. A blocked/failed job remains
    // until the existing host program-status policy resolves/acknowledges it.
    if (self.toast_owner != owner or !std.meta.eql(self.toast_last_summary, status.program_status)) {
        self.toast_owner = owner;
        self.toast_last_summary = status.program_status;
        self.toast_done_until = if (status.program_status.state == .done) now +| 3000 else 0;
    }
    if (self.toast_done_until != 0 and now >= self.toast_done_until) self.toast_done_until = 0;
    const notice = self.notice[0..self.notice_len];
    if (status.program_status.state == .done and self.toast_done_until == 0 and notice.len == 0) return null;
    const view = status_toast.fromStatus(status.program_status, status.task_progress, notice, now) orelse return null;
    self.toast_animated = view.animated;
    return view;
}

/// Execute the shared workspace action; false delegates a host effect.
pub fn dispatchCommon(self: *Host, target: keybindings.Target) !bool {
    switch (target) {
        .action => |action| switch (action) {
            .new_tab => try createTab(self, try startup(self), null, .saved),
            .open_local => try createTab(self, try self.configuration.profile(0), null, .saved),
            .duplicate_tab => try createTab(self, try savedRecipe(self.configuration, &self.tab().recipe), null, self.tab().recipe.origin),
            .reset_tab_title => self.tab().title.clear(),
            .split_right => try split(self, .horizontal),
            .split_down => try split(self, .vertical),
            .toggle_pane_zoom => {
                self.tab().tree.zoomed = !self.tab().tree.zoomed;
                syncVisible(self);
            },
            .next_pane, .previous_pane => try focusPane(self, self.tab().tree.cycle(action == .previous_pane)),
            .balance_panes => self.tab().tree.balance(),
            .close_pane => try closePane(self),
            .close_tab => try closeTab(self),
            .next_tab => try selectTab(self, (self.workspace.active + 1) % self.workspace.tab_count),
            .previous_tab => try selectTab(self, if (self.workspace.active == 0) self.workspace.tab_count - 1 else self.workspace.active - 1),
            .move_tab_left => if (self.workspace.active > 0) moveTab(self, self.workspace.active - 1),
            .move_tab_right => moveTab(self, self.workspace.active + 1),
            .recover_instance => try recover(self),
            .take_size_control => self.pane().size_control = true,
            .stop_resizing => self.pane().size_control = false,
            .rename_tab, .new_window, .toggle_fullscreen, .open_command_palette, .open_profile_menu, .open_settings => return false,
        },
        .select_tab => |index| try selectTab(self, index),
        .history_oldest => try self.pane().submit(.{ .seek = std.math.maxInt(u32) }),
        .history_live => try self.pane().submit(.{ .seek = 0 }),
        .history_page => |direction| try self.pane().submit(.{ .scroll = @as(i32, @intCast(@max(1, self.pane().rows))) * direction }),
        .pane_focus => |direction| if (self.tab().tree.neighbor(self.terminalBody(), direction)) |slot| try focusPane(self, slot),
        .pane_swap => |direction| {
            if (self.tab().tree.neighbor(self.terminalBody(), direction)) |slot| {
                const changed = self.tab().tree.swap(slot);
                std.debug.assert(changed);
            }
        },
        .pane_resize => |direction| {
            const changed = self.tab().tree.resize(self.terminalBody(), direction);
            if (!changed) self.setNotice("No divider in that direction");
        },
        .adjust_font => |delta| {
            const p = self.pane();
            const next: u16 = @intCast(std.math.clamp(@as(i32, p.font_size) + delta, 8, 48));
            if (next != p.font_size) {
                try configureFont(self, p, next, true);
                p.font_overridden = true;
            }
        },
        .paste_clipboard, .copy_selection, .toggle_find => return false,
    }
    return true;
}

/// Own the exact child environment, including configured overrides.
pub fn profileEnvironment(gpa: std.mem.Allocator, parent: *const std.process.Environ.Map, entries: []const config.Environment) std.mem.Allocator.Error!std.process.Environ {
    var child = try parent.clone(gpa);
    defer child.deinit();
    for (entries) |entry| try child.put(entry.name, entry.value);
    const block = try gpa.allocSentinel(?[*:0]const u8, child.count(), null);
    var initialized: usize = 0;
    errdefer {
        for (block[0..initialized]) |entry| gpa.free(std.mem.span(entry.?));
        gpa.free(block);
    }
    var entries_iter = child.iterator();
    while (entries_iter.next()) |entry| {
        const bytes = try std.fmt.allocPrintSentinel(gpa, "{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* }, 0);
        block[initialized] = bytes.ptr;
        initialized += 1;
    }
    return .{ .block = .{ .slice = block } };
}

/// Resolve the current saved recipe, otherwise retain the pane's owned recipe.
pub fn savedRecipe(current: *const config.Config, owned: *const config.Recipe) !config.Profile {
    if (owned.origin != .saved) return owned.value;
    for (0..current.profileCount()) |index| {
        const value = try current.profile(@intCast(index));
        if (std.mem.eql(u8, value.id, owned.value.id)) return value;
    }
    return owned.value;
}

/// Resolve a bounded physical surface extent from logical geometry.
pub fn physicalSurface(rect: layout.Rect, scale: f32) commands.Size {
    return .{
        .width = @intFromFloat(std.math.clamp(@round(@as(f64, rect.width) * scale), 1, @as(f64, @floatFromInt(std.math.maxInt(u32))))),
        .height = @intFromFloat(std.math.clamp(@round(@as(f64, rect.height) * scale), 1, @as(f64, @floatFromInt(std.math.maxInt(u32))))),
    };
}

/// Settings express the stroke at a 15-pixel reference font.
pub fn cursorStroke(font_pixels: u16, reference: u8) u8 {
    std.debug.assert(reference >= 1 and reference <= 16);
    return @intCast(std.math.clamp((@as(u32, font_pixels) * reference + 7) / 15, 1, 16));
}

test "cursor strokes follow font pixels including display scale and bounded extremes" {
    try std.testing.expectEqual(@as(u8, 1), cursorStroke(6, 2));
    try std.testing.expectEqual(@as(u8, 1), cursorStroke(9, 2));
    try std.testing.expectEqual(@as(u8, 2), cursorStroke(15, 2));
    try std.testing.expectEqual(@as(u8, 3), cursorStroke(23, 2));
    try std.testing.expectEqual(@as(u8, 4), cursorStroke(30, 2));
    try std.testing.expectEqual(@as(u8, 1), cursorStroke(6, 1));
    try std.testing.expectEqual(@as(u8, 2), cursorStroke(30, 1));
    try std.testing.expectEqual(@as(u8, 1), cursorStroke(0, 16));
    try std.testing.expectEqual(@as(u8, 16), cursorStroke(std.math.maxInt(u16), 16));
}
fn environmentAllocationProof(gpa: std.mem.Allocator, parent: *const std.process.Environ.Map) !void {
    const value = try profileEnvironment(gpa, parent, &.{
        .{ .name = "HOWL_OVERRIDE", .value = "界 south" },
        .{ .name = "HOWL_EMPTY", .value = "" },
    });
    defer value.block.deinit(gpa);
    try std.testing.expectEqualStrings("north", std.process.Environ.getPosix(value, "HOWL_BASE").?);
    try std.testing.expectEqualStrings("界 south", std.process.Environ.getPosix(value, "HOWL_OVERRIDE").?);
    try std.testing.expectEqualStrings("", std.process.Environ.getPosix(value, "HOWL_EMPTY").?);
}
test "profile environment owns inherited replacements and empty Unicode values across allocation failure" {
    var parent = std.process.Environ.Map.init(std.testing.allocator);
    defer parent.deinit();
    try parent.put("HOWL_BASE", "north");
    try parent.put("HOWL_OVERRIDE", "original");
    try parent.put("HOWL_EMPTY", "nonempty");
    try std.testing.checkAllAllocationFailures(std.testing.allocator, environmentAllocationProof, .{&parent});
    try std.testing.expectEqualStrings("original", parent.get("HOWL_OVERRIDE").?);
    try std.testing.expectEqualStrings("nonempty", parent.get("HOWL_EMPTY").?);
}

test "startup environment snapshot survives activation removal and parent retirement" {
    const a = std.testing.allocator;
    const owned = snapshot: {
        var parent = std.process.Environ.Map.init(a);
        defer parent.deinit();
        try parent.put("XDG_ACTIVATION_TOKEN", "one-use");
        try parent.put("HOWL_BASE", "retained");
        const value = try profileEnvironment(a, &parent, &.{});
        errdefer value.block.deinit(a);
        try std.testing.expect(parent.orderedRemove("XDG_ACTIVATION_TOKEN"));
        break :snapshot value;
    };
    defer owned.block.deinit(a);
    try std.testing.expectEqualStrings("retained", std.process.Environ.getPosix(owned, "HOWL_BASE").?);
    try std.testing.expectEqualStrings("one-use", std.process.Environ.getPosix(owned, "XDG_ACTIVATION_TOKEN").?);
}

test "transient recipe never rebinds to a saved profile with the same ID" {
    var current = config.Config.defaults(std.testing.allocator);
    defer current.deinit();
    var recipe = try config.Recipe.copy(std.testing.allocator, .{ .id = "local", .name = "Local shell", .shell = "/bin/sh", .arguments = &.{"--help"}, .cwd = "/" });
    defer recipe.deinit();
    recipe.origin = .transient;
    const retained = try savedRecipe(&current, &recipe);
    try std.testing.expectEqualStrings("/", retained.cwd);
    try std.testing.expectEqualStrings("--help", retained.arguments.?[0]);
    recipe.origin = .saved;
    const saved = try savedRecipe(&current, &recipe);
    try std.testing.expectEqualStrings("", saved.cwd);
    try std.testing.expect(saved.arguments == null);
}

test "one-shot retirement requires successful reaping and drained stream" {
    const successful: terminal.Status = .{ .closed = true, .child_exit = .{ .code = 0 } };
    try std.testing.expect(closeOnExit(.one_shot, successful));
    try std.testing.expect(!closeOnExit(.saved, successful));
    try std.testing.expect(!closeOnExit(.transient, successful));
    try std.testing.expect(!closeOnExit(.one_shot, .{ .child_exit = .{ .code = 0 } }));
    try std.testing.expect(!closeOnExit(.one_shot, .{ .closed = true }));
    try std.testing.expect(!closeOnExit(.one_shot, .{ .closed = true, .child_exit = .{ .code = 7 } }));
    try std.testing.expect(!closeOnExit(.one_shot, .{ .closed = true, .child_exit = .{ .signal = 15 } }));
}
