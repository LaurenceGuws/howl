//! App-owned menu model, geometry, interaction and paint policy. Hosts own
//! effects and recipe admission; no catalogue I/O or terminal state lives here.
const std = @import("std");
const widgets = @import("widgets.zig");
const config = @import("config.zig");
const keybindings = @import("keybindings.zig");
const layout = @import("layout.zig");
const chrome = @import("chrome.zig");

/// Complete bounded view: seven saved profiles, discovered recipes and two app actions.
pub const limit = @max(keybindings.definitions.len, config.scanned_limit + 9);
/// Saved commands have no inferred runtime category; Local is also a Shell.
pub const Filter = enum { all, saved, shell, repl, remote };
/// Visible chip labels in keyboard cycle order.
pub const labels = [_][]const u8{ "All", "Saved", "Shell", "REPL", "Remote" };

/// One disposable overlay. Hover never changes the keyboard's launch selection.
pub const Picker = struct {
    query: [128]u8 = @splat(0),
    len: usize = 0,
    edit: widgets.Text = .{},
    list: widgets.List = .{},
    profile: bool = false,
    filter: Filter = .all,

    /// Returns stable recipe/action indexes, ranked by exact, prefix, substring, then subsequence.
    /// Equal ranks retain source order. Filtering cannot reinterpret a saved command.
    pub fn indices(self: *const Picker, configuration: *const config.Config, out: *[limit]usize) error{InvalidDefaultProfile}!usize {
        var count: usize = 0;
        var ranks: [limit]u32 = undefined;
        const saved = configuration.profileCount();
        const scanned = configuration.value.scanned_profiles;
        const profiles = @as(usize, saved) + scanned.len;
        const candidates = if (self.profile) profiles + 2 else keybindings.definitions.len;
        for (0..candidates) |i| {
            if (self.profile and i >= saved and i < profiles and (!scanned[i - saved].enabled or scanned[i - saved].stale)) continue;
            if (self.profile and self.filter != .all) {
                const accepted = if (i < saved)
                    self.filter == .saved or (i == 0 and self.filter == .shell)
                else if (i < profiles) switch (scanned[i - saved].kind) {
                    .shell => self.filter == .shell,
                    .repl => self.filter == .repl,
                    .ssh => self.filter == .remote,
                } else false;
                if (!accepted) continue;
            }
            const label = if (!self.profile) keybindings.definitions[i].label else if (i < saved)
                (try configuration.profile(@intCast(i))).name
            else if (i < profiles)
                scanned[i - saved].recipe.name
            else if (i == profiles) "Command Palette" else "Settings";
            const rank = match(label, self.query[0..self.len]) orelse continue;
            var at = count;
            while (at > 0 and rank < ranks[at - 1]) : (at -= 1) {
                out[at] = out[at - 1];
                ranks[at] = ranks[at - 1];
            }
            out[at] = i;
            ranks[at] = rank;
            count += 1;
        }
        return count;
    }
    /// Restarts navigation after a query/category change without changing either input.
    pub fn reset(self: *Picker) void {
        self.list = .{};
    }
    /// Shares the same UTF-8 editor as settings and installed fonts.
    pub fn append(self: *Picker, bytes: []const u8) error{ InvalidPickerText, PickerQueryLimit }!void {
        self.edit.insert(&self.query, &self.len, bytes) catch |failure| return switch (failure) {
            error.InvalidText => error.InvalidPickerText,
            error.TextLimit => error.PickerQueryLimit,
        };
        self.reset();
    }
    /// Removes the previous grapheme or an explicitly selected complete query.
    pub fn erase(self: *Picker, all: bool) !void {
        if (all) try self.edit.editor.selectAll(self.query[0..self.len]);
        try self.edit.erase(&self.query, &self.len, false);
        self.reset();
    }
    /// Removes the following grapheme.
    pub fn delete(self: *Picker) !void {
        try self.edit.erase(&self.query, &self.len, true);
        self.reset();
    }
    /// Changes category while retaining typed search; command palettes have no categories.
    pub fn cycle(self: *Picker, reverse: bool) void {
        if (!self.profile) return;
        const current: usize = @backingInt(self.filter);
        self.filter = @fromBackingInt(@intCast((current + (if (reverse) labels.len - 1 else @as(usize, 1))) % labels.len));
        self.reset();
    }
};

/// The same actual menu geometry, launch and interaction policy for both hosts.
pub fn ForHost(comptime Host: type) type {
    return struct {
        /// Count saved and discovered profile occurrences.
        pub fn menuProfileCount(self: *const Host) usize {
            return @as(usize, self.configuration.profileCount()) + self.configuration.value.scanned_profiles.len;
        }
        /// Resolve an exact profile recipe index.
        pub fn menuProfile(self: *const Host, index: usize) !config.Profile {
            if (index < self.configuration.profileCount()) return self.configuration.profile(@intCast(index));
            const offset = index - self.configuration.profileCount();
            if (offset >= self.configuration.value.scanned_profiles.len) return error.InvalidDefaultProfile;
            return self.configuration.value.scanned_profiles[offset].recipe;
        }
        /// Admit the chosen action or exact profile recipe.
        pub fn choosePalette(self: *Host, index: usize) !void {
            if (!self.palette.?.profile) {
                if (index >= keybindings.definitions.len) return error.InvalidPickerIndex;
                return self.dispatch(keybindings.definitions[index].target);
            }
            if (index >= self.menuProfileCount()) {
                if (index == self.menuProfileCount()) return self.dispatch(.{ .action = .open_command_palette });
                if (index == self.menuProfileCount() + 1) return self.dispatch(.{ .action = .open_settings });
                return error.InvalidPickerIndex;
            }
            if (index >= self.configuration.profileCount()) {
                const entry = self.configuration.value.scanned_profiles[index - self.configuration.profileCount()];
                if (!entry.enabled or entry.stale) return error.InactiveScannedProfile;
            }
            const recipe = try self.menuProfile(index);
            // Keep the overlay and original input owner intact if construction cannot commit.
            try self.createTab(recipe, null);
            try self.closePalette();
        }
        /// Resolve bounded visible row capacity.
        pub fn paletteRows(self: *const Host) usize {
            if (self.palette.?.profile) return @min(self.menuProfileCount() + 2, @max(1, @as(usize, @intFromFloat(@floor(@max(0, self.height - self.headerHeight() - 148) / 44)))));
            return @max(1, @min(keybindings.definitions.len, @as(usize, @intFromFloat(@floor(@max(0, self.height - 134) / 36)))));
        }
        /// Resolve the shared menu bounds.
        pub fn paletteRect(self: *const Host) layout.Rect {
            if (self.palette.?.profile) {
                const width = @min(480, @max(1, self.width - 24));
                return .{ .x = @min(self.headerTabs(self.width).profiles().x, @max(0, self.width - width - 12)), .y = self.headerHeight(), .width = width, .height = @min(@max(1, self.height - self.headerHeight() - 12), 136 + @as(f32, @floatFromInt(self.paletteRows())) * 44) };
            }
            const tall = @min(@max(1, self.height - 32), 102 + @as(f32, @floatFromInt(self.paletteRows())) * 36);
            const width = @min(580, @max(1, self.width - 32));
            return .{ .x = (self.width - width) / 2, .y = @min(92, @max(0, (self.height - tall) / 2)), .width = width, .height = tall };
        }
        /// Resolve the shared query field.
        pub fn paletteField(self: *const Host) layout.Rect {
            const box = self.paletteRect();
            return .{ .x = box.x + 12, .y = box.y + 12, .width = @max(1, box.width - 24), .height = 34 };
        }
        /// Resolve an exact category chip.
        pub fn paletteFilterRect(self: *const Host, index: usize) layout.Rect {
            const box = self.paletteRect();
            const width = @max(1, (box.width - 24) / @as(f32, @floatFromInt(labels.len)));
            return .{ .x = box.x + 12 + @as(f32, @floatFromInt(index)) * width, .y = box.y + 54, .width = @max(1, width - 4), .height = 28 };
        }
        /// Reconcile the list viewport.
        pub fn paletteStart(self: *Host, count: usize) usize {
            self.palette.?.list.reveal(count, self.paletteRows());
            return self.palette.?.list.first;
        }
        /// Resolve the shared row lattice.
        pub fn paletteList(self: *const Host) widgets.Rows {
            const box = self.paletteRect();
            const profiles = self.palette.?.profile;
            const stride: f32 = if (profiles) 44 else 36;
            return .{ .rect = .{ .x = box.x + (if (profiles) @as(f32, 8) else 18), .y = box.y + (if (profiles) @as(f32, 94) else 62), .width = @max(1, box.width - (if (profiles) @as(f32, 24) else 44)), .height = @as(f32, @floatFromInt(self.paletteRows())) * stride }, .stride = stride };
        }
        /// Resolve one painted row.
        pub fn paletteRow(self: *const Host, number: usize) layout.Rect {
            return self.paletteList().row(number);
        }
        /// Update hover independently of keyboard selection.
        pub fn paletteHover(self: *Host, x: f32, y: f32) !void {
            var matches: [limit]usize = undefined;
            const count = try self.palette.?.indices(self.configuration, &matches);
            const first = self.paletteStart(count);
            self.palette.?.list.hovered = null;
            for (0..@min(count - first, self.paletteRows())) |row| {
                if (self.paletteRow(row).contains(x, y)) {
                    self.palette.?.list.hovered = first + row;
                    break;
                }
            }
        }
        /// Retire the current modal occurrence before returning to terminal input.
        pub fn clearPalette(self: *Host) void {
            if (self.palette == null) return;
            self.retireFieldPresentation();
            self.keyboard.retireOverlay();
            self.palette = null;
        }

        /// Close and restore the currently eligible keyboard owner.
        pub fn closePalette(self: *Host) !void {
            self.clearPalette();
            try self.gainKeyboard();
        }

        /// Shared logical menu navigation. The caller owns text and clipboard effects.
        pub fn paletteNavigate(self: *Host, named: ?@import("howl_vt").Terminal.NamedKey, mods: @import("howl_vt").Terminal.InputModifier) !bool {
            const key = named orelse return false;
            var matches: [limit]usize = undefined;
            const count = try self.palette.?.indices(self.configuration, &matches);
            const selected = &self.palette.?.list.selected;
            switch (key) {
                .escape => try self.closePalette(),
                .up => if (count != 0) {
                    selected.* -|= 1;
                },
                .down => if (count != 0) {
                    selected.* = @min(count - 1, selected.* + 1);
                },
                .page_up, .page_down => if (count != 0) {
                    const delta = self.paletteRows();
                    selected.* = if (key == .page_up) selected.* -| delta else @min(count - 1, selected.* + delta);
                },
                .home, .end => if (mods.control) {
                    selected.* = if (key == .home) 0 else count -| 1;
                } else return false,
                .tab => self.palette.?.cycle(mods.shift),
                .enter => if (count != 0) try self.choosePalette(matches[@min(selected.*, count - 1)]),
                else => return false,
            }
            return true;
        }

        /// Reset hover and keep the selected result visible after any key action.
        pub fn paletteReconcile(self: *Host) !void {
            if (self.palette) |*value| {
                var matches: [limit]usize = undefined;
                value.list.hovered = null;
                value.list.reveal(try value.indices(self.configuration, &matches), self.paletteRows());
            }
        }

        /// Apply the incumbent bounded wheel policy without retargeting the terminal.
        pub fn paletteScroll(self: *Host, delta: f32) !void {
            self.wheel.reset();
            if (!std.math.isFinite(delta)) return;
            var matches: [limit]usize = undefined;
            const count = try self.palette.?.indices(self.configuration, &matches);
            self.palette.?.list.scroll(@intFromFloat(std.math.clamp(-delta * 3, -256, 256)), count, self.paletteRows());
        }

        /// Dispatch a click on a category or visible result, or dismiss outside.
        /// The graphical host separately handles hits in its actual text field.
        pub fn paletteClick(self: *Host, x: f32, y: f32) !void {
            if (!self.paletteRect().contains(x, y)) return self.closePalette();
            if (self.palette.?.profile) for (0..labels.len) |index| {
                if (self.paletteFilterRect(index).contains(x, y)) {
                    self.palette.?.filter = @fromBackingInt(@intCast(index));
                    self.palette.?.reset();
                    return;
                }
            };
            var matches: [limit]usize = undefined;
            const count = try self.palette.?.indices(self.configuration, &matches);
            const start = self.paletteStart(count);
            if (self.paletteList().hit(x, y)) |row| {
                if (row < @min(count - start, self.paletteRows())) try self.choosePalette(matches[start + row]);
            }
        }

        /// Paint the search or chooser list scrollbar.
        // zig-audit: acknowledge anytype
        // reason: Selected graphical sink only.
        pub fn drawListScroll(self: *Host, sink: anytype, rows: widgets.Rows, first: usize, count: usize) !void {
            const shown = @min(count, rows.visible());
            if (shown == 0 or count <= shown) return;
            const colors = try self.uiPalette();
            const style = @import("app_palette.zig").ForColor(@TypeOf(colors.text));
            const height = @as(f32, @floatFromInt(rows.visible())) * rows.stride - rows.gap;
            const thumb = @min(height, @max(16, height * @as(f32, @floatFromInt(shown)) / @as(f32, @floatFromInt(count))));
            const offset = @as(f32, @floatFromInt(first)) / @as(f32, @floatFromInt(count - shown));
            const track: layout.Rect = .{ .x = rows.rect.x + rows.rect.width - 3, .y = rows.rect.y, .width = 3, .height = height };
            const chip: layout.Rect = .{ .x = track.x, .y = track.y + (height - thumb) * offset, .width = 3, .height = thumb };
            try sink.rounded(track, if (self.isHovered(track)) style.hover(colors.border) else colors.border, 1.5);
            try sink.rounded(chip, if (self.isHovered(chip)) style.hover(colors.muted) else colors.muted, 1.5);
        }
        /// Paint selection and hover for a list-style row.
        // zig-audit: acknowledge anytype
        // reason: Selected graphical sink only.
        pub fn drawListRow(self: *Host, sink: anytype, rect: layout.Rect, selected: bool, hovered: bool, focused: bool) !void {
            const colors = try self.uiPalette();
            const style = @import("app_palette.zig").ForColor(@TypeOf(colors.text));
            if (selected or hovered) {
                const base = if (selected) colors.active else colors.idle;
                try sink.rounded(rect, if (hovered) style.hover(base) else base, chrome.Geometry.chip_radius);
            }
            if (selected and focused) {
                const inset = @min(7, @max(0, (rect.height - 1) / 2));
                try sink.rounded(.{ .x = rect.x, .y = rect.y + inset, .width = @min(2, rect.width), .height = @max(1, rect.height - 2 * inset) }, colors.accent, 1);
            }
        }
        /// Paint the exact menu model and geometry through the selected host sink.
        // zig-audit: acknowledge anytype
        // reason: Concrete SDL and Wattle paint sinks share this policy without a runtime adapter.
        pub fn drawPalette(self: *Host, sink: anytype) !void {
            var matches: [limit]usize = undefined;
            const count = try self.palette.?.indices(self.configuration, &matches);
            const box = self.paletteRect();
            const colors = try self.uiPalette();
            const profiles = self.palette.?.profile;
            const style = @import("app_palette.zig").ForColor(@TypeOf(colors.text));
            try sink.rounded(box, colors.border, chrome.Geometry.chip_radius);
            try sink.rounded(.{ .x = box.x + 1, .y = box.y + 1, .width = @max(1, box.width - 2), .height = @max(1, box.height - 2) }, colors.title, chrome.Geometry.chip_radius - 1);
            const field = self.paletteField();
            try sink.fieldStyled(field, &self.palette.?.edit, self.palette.?.query[0..self.palette.?.len], if (profiles) "Search profiles" else "Search commands", true, true);
            if (profiles) for (labels, 0..) |label, index| {
                const chip = self.paletteFilterRect(index);
                const active = @backingInt(self.palette.?.filter) == index;
                const base = if (active) colors.active else colors.idle;
                try sink.rounded(chip, if (active) colors.accent else colors.border, chrome.Geometry.chip_radius);
                try sink.rounded(.{ .x = chip.x + 1, .y = chip.y + 1, .width = @max(1, chip.width - 2), .height = @max(1, chip.height - 2) }, if (self.isHovered(chip)) style.hover(base) else base, chrome.Geometry.chip_radius - 1);
                try sink.menuLabel(label, .{ .x = chip.x + 7, .y = chip.y, .width = @max(1, chip.width - 14), .height = chip.height }, chip.x + 7, if (active) colors.text else colors.muted);
            };
            const start = self.paletteStart(count);
            const default_id = if (profiles) (try self.configuration.defaultProfile()).id else "";
            if (count == 0) try sink.menuLabel("No matching entries", self.paletteRow(0), box.x + 18, colors.muted);
            const shown = @min(count - start, self.paletteRows());
            for (matches[start .. start + shown], start..) |index, number| {
                const row = self.paletteRow(number - start);
                try drawListRow(self, sink, row, number == self.palette.?.list.selected, self.palette.?.list.hovered == number, true);
                if (profiles) {
                    if (index < self.menuProfileCount()) {
                        const recipe = try self.menuProfile(index);
                        const default = std.mem.eql(u8, recipe.id, default_id);
                        try sink.menuLabel(recipe.name, .{ .x = row.x + 10, .y = row.y, .width = @max(1, row.width - (if (default) @as(f32, 90) else 20)), .height = 23 }, row.x + 10, colors.text);
                        var detail_buffer: [640]u8 = undefined;
                        const kind = if (index < self.configuration.profileCount()) "Saved" else switch (self.configuration.value.scanned_profiles[index - self.configuration.profileCount()].kind) {
                            .shell => "Shell",
                            .repl => "REPL",
                            .ssh => "Remote",
                        };
                        const detail = try std.fmt.bufPrint(&detail_buffer, "{s} · {s}", .{ kind, if (recipe.shell.len != 0) recipe.shell else "default shell" });
                        try sink.menuLabel(detail, .{ .x = row.x + 10, .y = row.y + 18, .width = @max(1, row.width - 20), .height = 23 }, row.x + 10, colors.muted);
                        if (default) try sink.menuLabel("default", .{ .x = row.x + row.width - 72, .y = row.y, .width = 68, .height = 23 }, row.x + row.width - 72, colors.muted);
                    } else try sink.menuLabel(if (index == self.menuProfileCount()) "Command Palette" else "Settings", row, row.x + 10, colors.text);
                } else {
                    const binding = self.bindings.rows[index];
                    const label: layout.Rect = .{ .x = row.x + 10, .y = row.y + 2, .width = @max(1, row.width - 205), .height = 28 };
                    try sink.menuLabel(keybindings.definitions[index].label, label, label.x, if (self.targetEnabled(keybindings.definitions[index].target)) colors.text else colors.muted);
                    if (binding.len != 0) try sink.menuLabel(binding.text[0..binding.len], .{ .x = row.x + row.width - 195, .y = row.y + 2, .width = 185, .height = 28 }, row.x + row.width - 195, colors.text);
                }
            }
            try drawListScroll(self, sink, self.paletteList(), start, count);
            var footer: [128]u8 = undefined;
            const text = if (count > self.paletteRows())
                try std.fmt.bufPrint(&footer, "{d}–{d} of {d} · {s}", .{ start + 1, start + shown, count, if (profiles) "Tab: category" else "↑↓: select" })
            else if (profiles)
                try std.fmt.bufPrint(&footer, "{d} entries · Tab: category", .{count})
            else
                "Enter: run · Esc: close";
            try sink.menuLabel(text, .{ .x = box.x + 18, .y = box.y + box.height - 32, .width = @max(1, box.width - 36), .height = 26 }, box.x + 18, colors.muted);
        }
    };
}

// Ranks fit bounded profile/action labels. No edit-distance correction guesses remote names.
fn match(value: []const u8, query: []const u8) ?u32 {
    if (query.len == 0 or std.ascii.eqlIgnoreCase(value, query)) return 0;
    if (query.len <= value.len) {
        for (0..value.len - query.len + 1) |start| {
            if (std.ascii.eqlIgnoreCase(value[start..][0..query.len], query))
                return (if (start == 0) @as(u32, 1) else 2) << 24 | @as(u32, @intCast(start)) << 12;
        }
    }
    var next: usize = 0;
    var first: usize = 0;
    for (value, 0..) |byte, i| {
        if (std.ascii.toLower(byte) != std.ascii.toLower(query[next])) continue;
        if (next == 0) first = i;
        next += 1;
        if (next == query.len) return @as(u32, 3) << 24 | @as(u32, @intCast(first)) << 12 | @as(u32, @intCast(i - first + 1));
    }
    return null;
}

test "ranked search prefers an exact destination before prefix, substring and abbreviation" {
    var configuration = try config.Config.parse(std.testing.allocator, std.testing.io, "{\"schema\":1,\"terminal_font_pixels\":15,\"profiles\":[{\"id\":\"a\",\"name\":\"prod-east\"},{\"id\":\"b\",\"name\":\"my-prod\"},{\"id\":\"c\",\"name\":\"prod\"},{\"id\":\"d\",\"name\":\"p-r-o-d\"}]}");
    defer configuration.deinit();
    var p: Picker = .{ .profile = true };
    try p.append("PROD");
    var indexes: [limit]usize = undefined;
    const count = try p.indices(&configuration, &indexes);
    try std.testing.expectEqualSlices(usize, &.{ 3, 1, 2, 4 }, indexes[0..count]);
    p.reset();
    try std.testing.expectEqualStrings("PROD", p.query[0..p.len]);
    try std.testing.expectEqual(@as(?u32, null), match("prod", "prdo"));
}

test "categories preserve custom saved identity and never admit app actions" {
    var configuration = try config.Config.parse(std.testing.allocator, std.testing.io, "{\"schema\":1,\"terminal_font_pixels\":15,\"profiles\":[{\"id\":\"custom\",\"name\":\"Mystery\",\"command\":\"ssh remote\"}]}");
    defer configuration.deinit();
    const cached = [_]config.ScannedProfile{
        .{ .kind = .shell, .recipe = .{ .id = "auto.shell.fish", .name = "Fish" } },
        .{ .kind = .repl, .recipe = .{ .id = "auto.repl.python", .name = "Python" } },
        .{ .kind = .ssh, .recipe = .{ .id = "auto.ssh.remote", .name = "Remote" } },
    };
    configuration.value.scanned_profiles = &cached;
    var p: Picker = .{ .profile = true };
    var indexes: [limit]usize = undefined;
    for ([_]Filter{ .saved, .shell, .repl, .remote }, [_][]const usize{ &.{ 0, 1 }, &.{ 0, 2 }, &.{3}, &.{4} }) |filter, expected| {
        p.filter = filter;
        const count = try p.indices(&configuration, &indexes);
        try std.testing.expectEqualSlices(usize, expected, indexes[0..count]);
    }
    try p.append("Python");
    p.filter = .remote;
    try std.testing.expectEqual(@as(usize, 0), try p.indices(&configuration, &indexes));
    p.cycle(true);
    try std.testing.expectEqual(Filter.repl, p.filter);
    try std.testing.expectEqualStrings("Python", p.query[0..p.len]);
    try std.testing.expectEqual(@as(usize, 1), try p.indices(&configuration, &indexes));
}

test "disabled and stale scans never appear among launch suggestions" {
    var configuration = config.Config.defaults(std.testing.allocator);
    defer configuration.deinit();
    const cached = [_]config.ScannedProfile{
        .{ .kind = .shell, .recipe = .{ .id = "auto.shell.bash", .name = "Bash" } },
        .{ .kind = .ssh, .recipe = .{ .id = "auto.ssh.disabled", .name = "Disabled" }, .enabled = false },
        .{ .kind = .ssh, .recipe = .{ .id = "auto.ssh.missing", .name = "Missing" }, .stale = true },
    };
    configuration.value.scanned_profiles = &cached;
    var picker: Picker = .{ .profile = true };
    var indexes: [limit]usize = undefined;
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 4, 5 }, indexes[0..try picker.indices(&configuration, &indexes)]);
    picker.filter = .remote;
    try std.testing.expectEqual(@as(usize, 0), try picker.indices(&configuration, &indexes));
}

test "viewport stays still until needed; wheel, empty results and resize keep selection valid" {
    var p: Picker = .{};
    for (0..6) |selected| {
        p.list.selected = selected;
        p.list.reveal(100, 10);
        try std.testing.expectEqual(@as(usize, 0), p.list.first);
    }
    p.list.selected = 10;
    p.list.reveal(100, 10);
    try std.testing.expectEqual(@as(usize, 1), p.list.first);
    p.list.hovered = 8;
    p.list.scroll(8, 100, 10);
    try std.testing.expectEqual(@as(usize, 9), p.list.first);
    try std.testing.expectEqual(@as(usize, 10), p.list.selected);
    try std.testing.expectEqual(@as(?usize, null), p.list.hovered);
    p.list.scroll(1000, 100, 10);
    try std.testing.expectEqual(@as(usize, 90), p.list.first);
    p.list.reveal(100, 4);
    try std.testing.expect(p.list.selected >= p.list.first and p.list.selected < p.list.first + 4);
    p.list.scroll(-1000, 0, 0);
    p.list.reveal(0, 0);
    try std.testing.expectEqual(@as(usize, 0), p.list.first);
    try std.testing.expectEqual(@as(usize, 0), p.list.selected);
    const maximum: [128]u8 = @splat('a');
    try p.append(&maximum);
    try std.testing.expectError(error.PickerQueryLimit, p.append("b"));
    try std.testing.expectError(error.InvalidPickerText, p.append("\xff"));
    try std.testing.expectEqual(@as(usize, 128), p.len);
    try p.erase(true);
    try p.append("é");
    try p.erase(false);
    try std.testing.expectEqual(@as(usize, 0), p.len);
}

test "a full catalogue stays bounded and keeps exact launch indexes through filtering" {
    var configuration = config.Config.defaults(std.testing.allocator);
    defer configuration.deinit();
    var cached: [config.scanned_limit]config.ScannedProfile = undefined;
    for (&cached) |*entry| entry.* = .{ .kind = .ssh, .recipe = .{ .id = "auto.ssh.host", .name = "host" } };
    configuration.value.scanned_profiles = &cached;
    var p: Picker = .{ .profile = true, .filter = .remote };
    var indexes: [limit]usize = undefined;
    try p.append("host");
    try std.testing.expectEqual(@as(usize, config.scanned_limit), try p.indices(&configuration, &indexes));
    for (indexes[0..config.scanned_limit], 1..) |index, expected| try std.testing.expectEqual(expected, index);
    p.list.first = 500;
    p.list.scroll(1, 0, 8);
    try std.testing.expectEqual(@as(usize, 0), p.list.first);
    for (0..labels.len) |_| p.cycle(false);
    try std.testing.expectEqual(Filter.remote, p.filter);
    try std.testing.expectEqualStrings("host", p.query[0..p.len]);
}

test "palette caret inserts and deletes inside UTF8 text without splitting codepoints or overflowing" {
    var p: Picker = .{};
    try p.append("a界z");
    try p.edit.navigate(p.query[0..p.len], -1, false);
    try p.edit.navigate(p.query[0..p.len], -1, false);
    try std.testing.expectEqual(@as(usize, 1), p.edit.editor.cursor);
    try p.append("é");
    try std.testing.expectEqualStrings("aé界z", p.query[0..p.len]);
    try p.erase(false);
    try std.testing.expectEqualStrings("a界z", p.query[0..p.len]);
    try p.delete();
    try std.testing.expectEqualStrings("az", p.query[0..p.len]);
    try p.append("界");
    try std.testing.expectEqualStrings("a界z", p.query[0..p.len]);
    p.edit.editor.cursor = 0;
    try p.edit.navigate(p.query[0..p.len], -1, false);
    try p.erase(false);
    try std.testing.expectEqual(@as(usize, 0), p.edit.editor.cursor);
    p.edit.editor.cursor = p.len;
    try p.edit.navigate(p.query[0..p.len], 1, false);
    try p.delete();
    try std.testing.expectEqualStrings("a界z", p.query[0..p.len]);
    const too_long: [128]u8 = @splat('x');
    try std.testing.expectError(error.PickerQueryLimit, p.append(&too_long));
    try std.testing.expectEqual(@as(usize, 5), p.edit.editor.cursor);
    try std.testing.expectEqualStrings("a界z", p.query[0..p.len]);
    try std.testing.expectEqual(@as(f32, 80), p.edit.reveal(100, 100, 20));
    try std.testing.expectEqual(@as(f32, 0), p.edit.reveal(0, 100, 20));
    try p.erase(true);
    try std.testing.expectEqual(@as(usize, 0), p.edit.editor.cursor);
}
