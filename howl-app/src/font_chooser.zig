const std = @import("std");
const c = @import("fontconfig");
const widgets = @import("widgets.zig");
const config = @import("config.zig");

const family_limit = 256;
const path_limit = 512;
/// A family pick updates all four faces; a face pick changes only one explicit override.
pub const Mode = @import("settings.zig").FontChooserMode;
const Family = struct {
    name_bytes: [128]u8 = undefined,
    name_len: u8 = 0,
    paths: [4][path_limit]u8 = undefined,
    lengths: [4]u16 = @splat(0),
    scores: [4]u8 = @splat(0),

    fn name(self: *const Family) []const u8 {
        return self.name_bytes[0..self.name_len];
    }
    fn path(self: *const Family, index: usize) []const u8 {
        return self.paths[index][0..self.lengths[index]];
    }
};

/// Bounded installed-family chooser; owns its catalogue and cancellation recipe.
pub const Chooser = struct {
    original: config.Config,
    mode: Mode = .family,
    families: [family_limit]Family = undefined,
    count: u16 = 0,
    results: [family_limit]u16 = undefined,
    result_count: u16 = 0,
    list: widgets.List = .{},
    edit: widgets.Text = .{},
    query: [128]u8 = undefined,
    query_len: usize = 0,
    truncated: bool = false,
    previewed: bool = false,
    button: ?u8 = null,

    /// Copies the cancellation recipe before querying owned terminal-width font families.
    pub fn create(allocator: std.mem.Allocator, io: std.Io, current: *const config.Config, mode: Mode, selected_path: []const u8) !*Chooser {
        const self = try allocator.create(Chooser);
        errdefer allocator.destroy(self);
        self.* = .{ .original = try config.Config.fromValue(allocator, io, current.value), .mode = mode };
        errdefer self.original.deinit();
        try self.load();
        self.refresh();
        for (self.results[0..self.result_count], 0..) |index, number| {
            if (std.mem.eql(u8, self.families[index].path(self.face()), selected_path)) self.list.selected = @intCast(number);
        }
        return self;
    }
    /// Resolves the one face used by filtering, preview and exact selection.
    pub fn face(self: *const Chooser) usize {
        return switch (self.mode) {
            .family => 0,
            .face => |index| index,
        };
    }
    /// Gives the currently configured picker a human-readable heading.
    pub fn title(self: *const Chooser) []const u8 {
        return switch (self.mode) {
            .family => "Installed terminal font families",
            .face => |index| switch (index) {
                0 => "Installed regular fonts",
                1 => "Installed italic fonts",
                2 => "Installed bold fonts",
                3 => "Installed bold italic fonts",
            },
        };
    }
    /// Retire catalogue and cancellation recipe after the selected host sample retires.
    pub fn destroy(self: *Chooser, allocator: std.mem.Allocator) void {
        self.original.deinit();
        allocator.destroy(self);
    }
    fn add(self: *Chooser, name: []const u8, style: []const u8, path: []const u8, spacing: c_int) void {
        if (spacing != c.FC_MONO and spacing != c.FC_DUAL) return;
        if (name.len == 0 or name.len >= 128 or !std.unicode.utf8ValidateSlice(name) or
            path.len == 0 or path.len >= path_limit or path[0] != '/' or !std.unicode.utf8ValidateSlice(path)) return;
        var index: usize = 0;
        while (index < self.count and !std.ascii.eqlIgnoreCase(self.families[index].name(), name)) : (index += 1) {}
        if (index == self.count) {
            if (self.count == family_limit) {
                self.truncated = true;
                return;
            }
            self.families[index] = .{};
            @memcpy(self.families[index].name_bytes[0..name.len], name);
            self.families[index].name_len = @intCast(name.len);
            self.count += 1;
        }
        var slot: usize = 0;
        var score: u8 = regularScore(style);
        if (std.ascii.eqlIgnoreCase(style, "Italic")) {
            slot = 1;
            score = 2;
        } else if (std.ascii.eqlIgnoreCase(style, "Oblique")) {
            slot = 1;
            score = 1;
        } else if (std.ascii.eqlIgnoreCase(style, "Bold")) {
            slot = 2;
            score = 2;
        } else if (std.ascii.eqlIgnoreCase(style, "Bold Italic")) {
            slot = 3;
            score = 2;
        } else if (std.ascii.eqlIgnoreCase(style, "Bold Oblique")) {
            slot = 3;
            score = 1;
        }
        const family = &self.families[index];
        if (score == 0 or score < family.scores[slot] or
            (score == family.scores[slot] and std.mem.order(u8, path, family.path(slot)) != .lt)) return;
        @memcpy(family.paths[slot][0..path.len], path);
        family.lengths[slot] = @intCast(path.len);
        family.scores[slot] = score;
    }
    fn load(self: *Chooser) !void {
        if (c.FcInit() == 0) return error.Fontconfig;
        const query = c.FcPatternCreate() orelse return error.FontPattern;
        defer c.FcPatternDestroy(query);
        const objects = c.FcObjectSetCreate() orelse return error.FontPattern;
        defer c.FcObjectSetDestroy(objects);
        for ([_][*:0]const u8{ c.FC_FAMILY, c.FC_STYLE, c.FC_FILE, c.FC_SPACING }) |name| {
            if (c.FcObjectSetAdd(objects, name) == 0) return error.FontPattern;
        }
        const found = c.FcFontList(null, query, objects) orelse return error.FontCatalogue;
        defer c.FcFontSetDestroy(found);
        if (found.*.nfont < 0 or found.*.nfont > 16 * 1024) return error.FontCatalogueLimit;
        for (0..@as(usize, @intCast(found.*.nfont))) |i| {
            const font = found.*.fonts[i];
            var name: [*c]u8 = null;
            var style: [*c]u8 = null;
            var path: [*c]u8 = null;
            var spacing: c_int = 0;
            if (c.FcPatternGetString(font, c.FC_FAMILY, 0, &name) != c.FcResultMatch or name == null or
                c.FcPatternGetString(font, c.FC_STYLE, 0, &style) != c.FcResultMatch or style == null or
                c.FcPatternGetString(font, c.FC_FILE, 0, &path) != c.FcResultMatch or path == null or
                c.FcPatternGetInteger(font, c.FC_SPACING, 0, &spacing) != c.FcResultMatch) continue;
            self.add(std.mem.span(name), std.mem.span(style), std.mem.span(path), spacing);
        }
        var count: u16 = 0;
        for (self.families[0..self.count]) |family| if (family.lengths[0] != 0) {
            self.families[count] = family;
            count += 1;
        };
        self.count = count;
        std.mem.sort(Family, self.families[0..self.count], {}, less);
        if (self.count == 0) return error.FontMissing;
    }
    /// Strong case-insensitive substrings precede fuzzy subsequences in alphabetic family order.
    pub fn refresh(self: *Chooser) void {
        self.result_count = 0;
        const query = self.query[0..self.query_len];
        for (0..2) |pass| for (self.families[0..self.count], 0..) |*family, index| {
            if (family.lengths[self.face()] == 0) continue;
            const strong = contains(family.name(), query);
            if ((pass == 0 and strong) or (pass == 1 and !strong and subsequence(family.name(), query))) {
                self.results[self.result_count] = @intCast(index);
                self.result_count += 1;
            }
        };
        self.list.selected = @min(self.list.selected, self.result_count -| 1);
    }
    /// Adds complete UTF-8 query text within the fixed byte budget.
    pub fn append(self: *Chooser, text: []const u8) !void {
        if (self.button != null) return;
        self.edit.insert(self.query[0 .. self.query.len - 1], &self.query_len, text) catch |failure| return switch (failure) {
            error.InvalidText => error.InvalidFontQuery,
            error.TextLimit => error.FontQueryLimit,
        };
        self.list = .{};
        self.refresh();
    }
    /// Removes a complete grapheme through the shared editor.
    pub fn backspace(self: *Chooser) !void {
        try self.edit.erase(&self.query, &self.query_len, false);
        self.list = .{};
        self.refresh();
    }
    /// Moves within the exact result set without wrapping.
    pub fn move(self: *Chooser, delta: i16) void {
        self.list.selected = @intCast(std.math.clamp(@as(i32, @intCast(self.list.selected)) + delta, 0, self.result_count -| 1));
    }
    /// Borrows an owned name for one validated result row.
    pub fn label(self: *const Chooser, result: usize) error{InvalidFontSelection}![]const u8 {
        if (result >= self.result_count) return error.InvalidFontSelection;
        return self.families[self.results[result]].name();
    }
    /// Borrows the exact selected face path from the owned installed-font catalogue.
    pub fn selectedPath(self: *const Chooser) error{InvalidFontSelection}![]const u8 {
        if (self.list.selected >= self.result_count) return error.InvalidFontSelection;
        return self.families[self.results[self.list.selected]].path(self.face());
    }
    /// Builds an owned four-face family or one-face candidate, preserving every unrelated override.
    pub fn candidate(self: *const Chooser, allocator: std.mem.Allocator, io: std.Io) !config.Config {
        var value = self.original.value;
        value.font = try self.selectedFont(value.font);
        return config.Config.fromValue(allocator, io, value);
    }

    /// Apply only selected faces to the supplied live or staged recipe.
    pub fn selectedFont(self: *const Chooser, original: config.Font) !config.Font {
        if (self.list.selected >= self.result_count) return error.InvalidFontSelection;
        const family = &self.families[self.results[self.list.selected]];
        var value = original;
        switch (self.mode) {
            .family => {
                value.regular = family.path(0);
                value.italic = family.path(1);
                value.bold = family.path(2);
                value.bold_italic = family.path(3);
            },
            .face => |index| switch (index) {
                0 => value.regular = family.path(0),
                1 => value.italic = family.path(1),
                2 => value.bold = family.path(2),
                3 => value.bold_italic = family.path(3),
            },
        }
        return value;
    }
    /// Exact sample identity within this chooser occurrence and host scale.
    pub fn sampleKey(self: *const Chooser, scale: f32) !SampleKey {
        if (self.list.selected >= self.result_count) return error.InvalidFontSelection;
        return .{ .index = self.results[self.list.selected], .scale = scale };
    }
};

fn regularScore(style: []const u8) u8 {
    if (std.ascii.eqlIgnoreCase(style, "Regular")) return 4;
    for ([_][]const u8{ "Italic", "Oblique", "Bold", "Black" }) |word| if (contains(style, word)) return 0;
    if (contains(style, "Regular")) return 3;
    for ([_][]const u8{ "Medium", "Book", "Retina" }) |word| if (contains(style, word)) return 2;
    return 1;
}
fn contains(name: []const u8, query: []const u8) bool {
    if (query.len > name.len) return false;
    for (0..name.len - query.len + 1) |i| if (std.ascii.eqlIgnoreCase(name[i..][0..query.len], query)) return true;
    return false;
}
fn subsequence(name: []const u8, query: []const u8) bool {
    var i: usize = 0;
    for (name) |byte| if (i < query.len and std.ascii.toLower(byte) == std.ascii.toLower(query[i])) {
        i += 1;
    };
    return i == query.len;
}
fn less(_: void, left: Family, right: Family) bool {
    return std.ascii.orderIgnoreCase(left.name(), right.name()) == .lt;
}

test "terminal-family catalogue owns exact styles and ranks substring before fuzzy matches" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const font = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_fonts").primary_font, a);
    defer a.free(font);
    var current = config.Config.defaults(a);
    defer current.deinit();
    const chooser = try a.create(Chooser);
    defer a.destroy(chooser);
    chooser.* = .{ .original = try config.Config.fromValue(a, io, current.value) };
    defer chooser.original.deinit();
    chooser.add("Zulu Mono", "Regular", "/fonts/zulu.ttf", c.FC_MONO);
    chooser.add("Alpha Mono", "Bold Italic", font, c.FC_DUAL);
    chooser.add("Alpha Mono", "Book", "/fonts/alpha-book.ttf", c.FC_DUAL);
    chooser.add("Alpha Mono", "Regular", font, c.FC_DUAL);
    chooser.add("Alpha Mono", "Oblique", "/fonts/alpha-oblique.ttf", c.FC_DUAL);
    chooser.add("Alpha Mono", "Italic", font, c.FC_DUAL);
    chooser.add("Proportional", "Regular", "/fonts/proportional.ttf", 0);
    chooser.add("JetBrains Mono", "Regular", "/fonts/jetbrains.ttf", c.FC_MONO);
    std.mem.sort(Family, chooser.families[0..chooser.count], {}, less);
    chooser.refresh();
    try std.testing.expectEqual(@as(u16, 3), chooser.count);
    try std.testing.expectEqualStrings("Alpha Mono", try chooser.label(0));
    var candidate = try chooser.candidate(a, io);
    defer candidate.deinit();
    try std.testing.expectEqualStrings(font, candidate.value.font.regular);
    try std.testing.expectEqualStrings(font, candidate.value.font.italic);
    try std.testing.expectEqualStrings(font, candidate.value.font.bold_italic);
    try chooser.append("jm");
    try std.testing.expectEqual(@as(u16, 1), chooser.result_count);
    try std.testing.expectEqualStrings("JetBrains Mono", try chooser.label(0));
    chooser.query_len = 0;
    chooser.edit = .{};
    try chooser.append("Mono");
    try std.testing.expectEqual(@as(u16, 3), chooser.result_count);
    chooser.move(300);
    try std.testing.expectEqual(@as(u16, 2), chooser.list.selected);
    chooser.move(-300);
    try std.testing.expectEqual(@as(u16, 0), chooser.list.selected);
    chooser.query_len = 0;
    chooser.edit = .{};
    try chooser.append("中");
    try chooser.backspace();
    try std.testing.expectEqual(@as(usize, 0), chooser.query_len);
    try std.testing.expectError(error.InvalidFontQuery, chooser.append("\xff"));
    var full: [128]u8 = @splat('x');
    try std.testing.expectError(error.FontQueryLimit, chooser.append(&full));
    try chooser.append("no installed result");
    try std.testing.expectError(error.InvalidFontSelection, chooser.candidate(a, io));
}

fn candidateOwnershipProof(a: std.mem.Allocator) !void {
    const io = std.testing.io;
    const font = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_fonts").primary_font, a);
    defer a.free(font);
    const chooser = try a.create(Chooser);
    defer a.destroy(chooser);
    var original = config.Config.defaults(a);
    original.value.font.fallback = font;
    original.value.font.secondary_fallback = font;
    chooser.* = .{ .original = try config.Config.fromValue(a, io, original.value) };
    defer chooser.original.deinit();
    const path = try a.dupe(u8, font);
    defer a.free(path);
    chooser.add("Owned Mono", "Regular", path, c.FC_MONO);
    @memset(path, 'x');
    chooser.refresh();
    var candidate = try chooser.candidate(a, io);
    defer candidate.deinit();
    @memset(chooser.families[0].paths[0][0..chooser.families[0].lengths[0]], 'y');
    try std.testing.expectEqualStrings(font, candidate.value.font.regular);
    try std.testing.expectEqualStrings(font, candidate.value.font.fallback);
    try std.testing.expectEqualStrings(font, candidate.value.font.secondary_fallback);
}
test "font recipe candidates own catalogue strings and survive every partial allocation failure" {
    try candidateOwnershipProof(std.testing.allocator);
    // JSON growth/shrink may remap in place depending on allocator layout.
    // Deny that optimization so every allocation reaches fault injection.
    const vtable: std.mem.Allocator.VTable = .{
        .alloc = std.testing.allocator.vtable.alloc,
        .resize = std.mem.Allocator.noResize,
        .remap = std.mem.Allocator.noRemap,
        .free = std.testing.allocator.vtable.free,
    };
    const allocating: std.mem.Allocator = .{ .ptr = std.testing.allocator.ptr, .vtable = &vtable };
    try std.testing.checkAllAllocationFailures(allocating, candidateOwnershipProof, .{});
}
test "font catalogue and query bounds reject overlong paths without inventing a selection" {
    const a = std.testing.allocator;
    const chooser = try a.create(Chooser);
    defer a.destroy(chooser);
    chooser.* = .{ .original = config.Config.defaults(a) };
    defer chooser.original.deinit();
    var path: [512]u8 = @splat('x');
    path[0] = '/';
    chooser.add("Too long", "Regular", &path, c.FC_MONO);
    try std.testing.expectEqual(@as(u16, 0), chooser.count);
    for (0..family_limit) |number| {
        var name: [32]u8 = undefined;
        chooser.add(try std.fmt.bufPrint(&name, "Mono {d}", .{number}), "Regular", "/font.ttf", c.FC_MONO);
    }
    chooser.add("Overflow", "Regular", "/font.ttf", c.FC_MONO);
    try std.testing.expectEqual(@as(u16, family_limit), chooser.count);
    try std.testing.expect(chooser.truncated);
    chooser.add("Mono 0", "Bold", "/font-bold.ttf", c.FC_MONO);
    try std.testing.expectEqualStrings("/font-bold.ttf", chooser.families[0].path(2));
    chooser.refresh();
    try std.testing.expectEqual(@as(u16, family_limit), chooser.result_count);
    try chooser.append("No result");
    chooser.move(100);
    try std.testing.expectEqual(@as(u16, 0), chooser.list.selected);
    try std.testing.expectError(error.InvalidFontSelection, chooser.selectedPath());
}

test "face chooser lists only installed faces and changes one override" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const font = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_fonts").primary_font, a);
    defer a.free(font);
    const chooser = try a.create(Chooser);
    defer a.destroy(chooser);
    chooser.* = .{ .original = config.Config.defaults(a), .mode = .{ .face = 2 } };
    defer chooser.original.deinit();
    chooser.add("No Bold", "Regular", font, c.FC_MONO);
    chooser.add("Bold Present", "Regular", font, c.FC_MONO);
    chooser.add("Bold Present", "Bold", font, c.FC_MONO);
    chooser.refresh();
    try std.testing.expectEqualStrings("Installed bold fonts", chooser.title());
    try std.testing.expectEqual(@as(u16, 1), chooser.result_count);
    try std.testing.expectEqualStrings("Bold Present", try chooser.label(0));
    try std.testing.expectEqualStrings(font, try chooser.selectedPath());
    var candidate = try chooser.candidate(a, io);
    defer candidate.deinit();
    try std.testing.expectEqualStrings(font, candidate.value.font.bold);
    try std.testing.expectEqualStrings("", candidate.value.font.regular);
    try std.testing.expectEqualStrings("", candidate.value.font.italic);
    try std.testing.expectEqualStrings("", candidate.value.font.bold_italic);
    try std.testing.expectEqualStrings("", candidate.value.font.fallback);
    try std.testing.expectEqualStrings("", candidate.value.font.secondary_fallback);
    try std.testing.expectEqualStrings("", chooser.original.value.font.bold);
    chooser.mode = .{ .face = 1 };
    chooser.refresh();
    try std.testing.expectEqual(@as(u16, 0), chooser.result_count);
    try std.testing.expectError(error.InvalidFontSelection, chooser.candidate(a, io));
}

/// One selected-face preview; no catalogue data is owned by the painter.
pub const SampleKey = struct { index: u16, scale: f32 };

/// Shared coverage sample in the exact selected face.
pub const sample_lines = [_][]const u8{
    "abcdefghijklmnopqrstuvwxyz",
    "ABCDEFGHIJKLMNOPQRSTUVWXYZ",
    "0123456789   Il1|  O0  rn m",
    "() [] {} <> /\\\\ @#$%&",
    "-> => != == <= >= := ::",
    "─━│┃┌┬┐╔╦╗╭╮ └┴┘╚╩╝╰╯",
    "▀▄█▓▒░ ▖▗▘▝ ◀▶▲▼ ●○",
    "     󰆍 󰘳",
    "éèêë ñøå ß œ  café naïve",
    "Ελληνικά  Русский",
    "العربية  עברית",
    "日本語  中文  한글",
};

const app_allocator = std.heap.smp_allocator;
const layout = @import("layout.zig");
const chrome = @import("chrome.zig");
const keybindings = @import("keybindings.zig");
const VT = @import("howl_vt").Terminal;

/// Shared chooser behavior, selected sample painter only at the host boundary.
pub fn ForHost(comptime Host: type) type {
    return struct {
        const InputUI = @import("settings_input.zig").ForHost(Host);
        const PaintUI = @import("settings_paint.zig").ForHost(Host);
        /// Open the app-owned font picker for one Settings field.
        pub fn openFontChooser(self: *Host, mode: Mode, current_path: []const u8) !void {
            if (self.chooser != null) return error.FontChooserActive;
            var original_live: ?config.Config = if (self.settings_editor != null) try config.Config.fromValue(app_allocator, self.init.io, self.configuration.value) else null;
            errdefer if (original_live) |*value| value.deinit();
            self.chooser = try Chooser.create(app_allocator, self.init.io, self.settingsConfiguration(), mode, current_path);
            self.chooser_preview_base = original_live;
            self.notice_len = 0;
            self.settingsFieldBoundary();
        }
        /// Preview or stage the exact selected recipe through the shared transaction.
        pub fn chooserApply(self: *Host, persist: bool) !void {
            const chooser = self.chooser.?;
            // The Settings draft may contain unrelated edits. A preview starts
            // from the original live base and changes only the selected faces.
            var candidate = if (persist) try chooser.candidate(app_allocator, self.init.io) else blk: {
                const original = if (self.chooser_preview_base) |*base| base else &chooser.original;
                var value = original.value;
                value.font = try chooser.selectedFont(value.font);
                break :blk try config.Config.fromValue(app_allocator, self.init.io, value);
            };
            defer candidate.deinit();
            if (persist and self.settings_editor != null) {
                // Font selection joins the global Settings transaction; the chooser
                // never writes a file while that transaction is open.
                if (chooser.previewed) try chooserRestore(self);
                if (self.settings_draft) |*draft| draft.deinit();
                self.settings_draft = candidate;
                candidate = config.Config.defaults(app_allocator); // transferred into the draft
            } else if (persist) {
                try self.applyConfiguration(&candidate);
            } else try self.updateConfiguration(&candidate, .cwd(), "", false);
            chooser.previewed = !persist;
            self.settingsFieldBoundary();
            if (persist) {
                const notice = if (self.settings_editor != null) "Font pending — Save settings to apply" else if (chooser.mode == .family) "Font family saved" else "Font face saved";
                releaseChooser(self);
                self.setNotice(notice);
            } else self.setNotice(if (self.settings_editor != null) "Font preview — Enter stages; Esc restores" else "Font preview — Enter saves; Esc restores");
        }
        /// Restore the exact live base before dropping a preview.
        pub fn chooserRestore(self: *Host) !void {
            const chooser = self.chooser.?;
            if (chooser.previewed) {
                const original = if (self.chooser_preview_base) |*live| live else &chooser.original;
                var candidate = try config.Config.fromValue(app_allocator, self.init.io, original.value);
                defer candidate.deinit();
                try self.updateConfiguration(&candidate, .cwd(), "", false);
                chooser.previewed = false;
            }
            self.settingsFieldBoundary();
            self.setNotice("Original font restored");
        }
        /// Cancel only after restoring any admitted preview.
        pub fn chooserCancel(self: *Host) !void {
            try chooserRestore(self);
            releaseChooser(self);
        }
        /// Retire the sample, catalogue and preview base without a file write.
        pub fn releaseChooser(self: *Host) void {
            self.retireChooserSample();
            if (self.chooser) |chooser| chooser.destroy(app_allocator);
            self.chooser = null;
            if (self.chooser_preview_base) |*original| original.deinit();
            self.chooser_preview_base = null;
            self.settingsFieldBoundary();
        }
        /// Handle logical keys and committed text in the chooser's own modal occurrence.
        pub fn chooserKey(self: *Host, shortcut: ?keybindings.Key, mods: VT.InputModifier, bytes: ?[]const u8) !void {
            const chooser = self.chooser.?;
            const named = if (shortcut) |value| if (value == .named) value.named else null else null;
            if (named == .escape) return chooserCancel(self);
            if (named == .tab) {
                const position: u8 = if (chooser.button) |button| button + 1 else 0;
                const next = (position + @as(u8, if (mods.shift) 3 else 1)) % 4;
                chooser.button = if (next == 0) null else next - 1;
                self.settingsFieldBoundary();
                return;
            }
            if (named == .enter) {
                if (chooser.button == 2) return chooserCancel(self);
                return chooserApply(self, chooser.button != 0);
            }
            if (named) |value| switch (value) {
                .up => chooser.move(-1),
                .down => chooser.move(1),
                .page_up => chooser.move(-@as(i16, @intCast(chooserVisible(self)))),
                .page_down => chooser.move(@intCast(chooserVisible(self))),
                else => if (chooser.button == null and try self.settingsTextKey(&chooser.edit, chooser.query[0 .. chooser.query.len - 1], &chooser.query_len, shortcut, mods, bytes)) {
                    chooser.list = .{};
                    chooser.refresh();
                },
            } else if (chooser.button == null and try self.settingsTextKey(&chooser.edit, chooser.query[0 .. chooser.query.len - 1], &chooser.query_len, shortcut, mods, bytes)) {
                chooser.list = .{};
                chooser.refresh();
            }
        }
        /// Exact shared chooser text field.
        pub fn chooserField(self: *const Host) layout.Rect {
            const box = InputUI.settingsRect(self);
            return .{ .x = box.x + 12, .y = box.y + 44, .width = @max(1, box.width - 24), .height = 32 };
        }
        /// Resolve the catalogue viewport.
        pub fn chooserList(self: *const Host) layout.Rect {
            const box = InputUI.settingsRect(self);
            return .{ .x = box.x + 12, .y = box.y + 86, .width = @max(1, (box.width - 36) * 0.45), .height = @max(1, box.height - 142) };
        }
        /// Resolve the catalogue row lattice.
        pub fn chooserRows(self: *const Host) widgets.Rows {
            return .{ .rect = chooserList(self), .stride = 36, .gap = 4 };
        }
        /// Count complete visible rows.
        pub fn chooserVisible(self: *const Host) usize {
            return chooserRows(self).visible();
        }
        /// Reconcile the current result viewport.
        pub fn chooserStart(self: *Host) usize {
            self.chooser.?.list.reveal(self.chooser.?.result_count, chooserVisible(self));
            return self.chooser.?.list.first;
        }
        /// Route pointer hits to the exact chooser controls.
        pub fn chooserClick(self: *Host, x: f32, y: f32) !void {
            const box = InputUI.settingsRect(self);
            if (!box.contains(x, y)) return chooserCancel(self);
            if (chooserField(self).contains(x, y)) {
                if (self.chooser.?.button != null) self.settingsFieldBoundary();
                self.chooser.?.button = null;
                return;
            }
            const list = chooserList(self);
            for (0..3) |index| {
                if (!chooserButton(self, index).contains(x, y)) continue;
                if (index == 2) return chooserCancel(self);
                return chooserApply(self, index == 1);
            }
            if (list.contains(x, y)) {
                const row = chooserRows(self).hit(x, y) orelse return;
                const chosen = row + chooserStart(self);
                if (chosen < self.chooser.?.result_count) {
                    self.chooser.?.list.selected = chosen;
                    if (self.chooser.?.button != null) self.settingsFieldBoundary();
                    self.chooser.?.button = null;
                }
            }
        }
        /// Exact action geometry shared by hit testing and painting.
        pub fn chooserButton(self: *const Host, index: usize) layout.Rect {
            const box = InputUI.settingsRect(self);
            const width = @max(1, (box.width - 24) / 3);
            return .{ .x = box.x + 12 + @as(f32, @floatFromInt(index)) * width, .y = box.y + box.height - 38, .width = @max(1, width - 4), .height = 30 };
        }
        /// Select a visible catalogue hover without changing the query or recipe.
        pub fn chooserHover(self: *Host, x: f32, y: f32) void {
            const chooser = self.chooser.?;
            const start = chooserStart(self);
            chooser.list.hovered = if (chooserRows(self).hit(x, y)) |row| if (start + row < chooser.result_count) start + row else null else null;
        }
        /// Scroll only the chooser's catalogue.
        pub fn chooserScroll(self: *Host, delta: f32) void {
            self.wheel.reset();
            const chooser = self.chooser.?;
            if (std.math.isFinite(delta)) chooser.list.scroll(@intFromFloat(std.math.clamp(-delta * 3, -256, 256)), chooser.result_count, chooserVisible(self));
        }
        /// Compose the same chooser geometry, catalogue and rounded controls on either host.
        pub fn drawChooser(self: *Host, sink: *Host.SettingsSink) !void {
            const chooser = self.chooser.?;
            const colors = try self.uiPalette();
            const box = InputUI.settingsRect(self);
            const list = chooserList(self);
            const field = chooserField(self);
            try sink.rounded(box, colors.border, chrome.Geometry.chip_radius);
            try sink.rounded(.{ .x = box.x + 1, .y = box.y + 1, .width = @max(1, box.width - 2), .height = @max(1, box.height - 2) }, colors.title, chrome.Geometry.chip_radius - 1);
            const heading: layout.Rect = .{ .x = box.x + 12, .y = box.y + 7, .width = @max(1, box.width - 24), .height = 32 };
            try sink.plainLabel(if (self.notice_len != 0) self.notice[0..self.notice_len] else if (chooser.truncated) "Installed fonts — first 256 families" else chooser.title(), heading, heading.x);
            try sink.fieldStyled(field, &chooser.edit, chooser.query[0..chooser.query_len], "Search installed fonts", chooser.button == null, true);
            const start = chooserStart(self);
            for (start..@min(chooser.result_count, start + chooserVisible(self))) |index| {
                const row = chooserRows(self).row(index - start);
                try sink.listRow(row, index == chooser.list.selected, chooser.list.hovered == index, chooser.button == null);
                try sink.plainLabel(try chooser.label(index), row, row.x + 8);
            }
            try sink.listScroll(chooserRows(self), start, chooser.result_count);
            const sample: layout.Rect = .{ .x = list.x + list.width + 12, .y = list.y, .width = @max(1, box.x + box.width - 12 - list.x - list.width - 12), .height = list.height };
            if (chooser.result_count == 0) {
                self.retireChooserSample();
                try sink.plainLabel("No matching terminal font families", sample, sample.x);
            } else {
                try sink.plainLabel(try chooser.label(chooser.list.selected), .{ .x = sample.x, .y = sample.y, .width = sample.width, .height = 30 }, sample.x);
                try sink.menuLabel(try chooser.selectedPath(), .{ .x = sample.x, .y = sample.y + 32, .width = sample.width, .height = 30 }, sample.x, colors.muted);
                const ink: layout.Rect = .{ .x = sample.x, .y = sample.y + 68, .width = sample.width, .height = @max(1, sample.height - 68) };
                if (sample.height > 68) self.drawChooserSample(sink, ink) catch |failure| {
                    // An invalid or unsupported sample must not close the chooser.
                    self.retireChooserSample();
                    try sink.menuLabel(@errorName(failure), ink, ink.x, colors.muted);
                };
            }
            const labels: [3][]const u8 = .{ "Preview", if (self.settings_editor != null) "Choose · Enter" else "Save · Enter", "Cancel · Esc" };
            for (labels, 0..) |label, index| {
                const button = chooserButton(self, index);
                try PaintUI.drawSettingsControl(self, sink, button, chooser.button == @as(u8, @intCast(index)));
                try sink.menuLabel(label, button, button.x + 8, if (index == 2 or chooser.result_count != 0) colors.text else colors.muted);
            }
        }
    };
}

test "font choice merges selected faces into live preview without inheriting pending fallback edits" {
    const a = std.testing.allocator;
    const chooser = try a.create(Chooser);
    defer chooser.destroy(a);
    chooser.* = .{ .original = config.Config.defaults(a), .mode = .{ .face = 2 } };
    chooser.original.value.font.fallback = "/draft-fallback.ttf";
    chooser.add("Chosen Mono", "Regular", "/chosen-regular.ttf", c.FC_MONO);
    chooser.add("Chosen Mono", "Bold", "/chosen-bold.ttf", c.FC_MONO);
    chooser.refresh();
    const live: config.Font = .{ .regular = "/live-regular.ttf", .bold = "/live-bold.ttf", .fallback = "/live-fallback.ttf" };
    const preview = try chooser.selectedFont(live);
    try std.testing.expectEqualStrings(live.regular, preview.regular);
    try std.testing.expectEqualStrings("/chosen-bold.ttf", preview.bold);
    try std.testing.expectEqualStrings(live.fallback, preview.fallback);
    const draft = try chooser.selectedFont(chooser.original.value.font);
    try std.testing.expectEqualStrings("/draft-fallback.ttf", draft.fallback);
    try std.testing.expectEqualStrings("/chosen-bold.ttf", draft.bold);
    const identity = try chooser.sampleKey(1);
    try std.testing.expect(!std.meta.eql(identity, try chooser.sampleKey(1.5)));
    try chooser.append("no such family");
    try std.testing.expectError(error.InvalidFontSelection, chooser.sampleKey(1));
    try std.testing.expectError(error.InvalidFontSelection, chooser.selectedFont(live));
}
