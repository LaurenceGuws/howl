//! Shared application field lifecycle and logical key policy.
const std = @import("std");
const workspace = @import("workspace.zig");
const vt = @import("howl_vt").Terminal;
const bindings = @import("keybindings.zig");
const widgets = @import("widgets.zig");
const find = @import("find.zig");
const layout = @import("layout.zig");
const tab_title = @import("tab_title.zig");

/// Result distinguishes movement, mutation and the host's clipboard effects.
pub const KeyEdit = enum { ignored, navigated, select_all, changed, copy, cut, paste };

/// An admitted clipboard publication may delete only this exact retained selection.
pub const ConfirmedCut = struct {
    range: @import("wattle_ui_editor").Range,
    bytes: []const u8,
};

/// Physical/logical field inputs retain their existing key and text vocabulary.
pub const KeyInput = struct {
    named: ?vt.NamedKey = null,
    shortcut: ?bindings.Key = null,
    mods: vt.InputModifier = .{},
    bytes: ?[]const u8 = null,
};

/// An editor action is ordinary input or the successful publication receipt.
pub const EditInput = union(enum) {
    key: KeyInput,
    confirmed_cut: ConfirmedCut,

    /// Modal key handling is ineligible for a confirmed cut.
    pub fn keyFacts(self: EditInput) KeyInput {
        return switch (self) {
            .key => |value| value,
            .confirmed_cut => .{},
        };
    }
};

/// Admit removal only when the current checked selection matches both the
/// range and the immutable UTF-8 payload confirmed by the clipboard owner.
pub fn completeCut(edit: *widgets.Text, buffer: []u8, len: *usize, cut: ConfirmedCut) !KeyEdit {
    const selected = (try edit.editor.selected(buffer[0..len.*])) orelse return error.StaleSelection;
    if (!std.meta.eql(selected, cut.range) or !std.mem.eql(u8, buffer[selected.start..selected.end], cut.bytes)) return error.StaleSelection;
    try edit.erase(buffer, len, false);
    return .changed;
}

test "confirmed cut requires exact selected bytes and range before mutation" {
    const initial = "aéz";
    var buffer: [16]u8 = @splat(0);
    @memcpy(buffer[0..initial.len], initial);
    var len: usize = initial.len;
    var field: widgets.Text = .{ .editor = try @import("wattle_ui_editor").Editor.init(initial, 3, 1) };
    const original = field;
    try std.testing.expectError(error.StaleSelection, completeCut(&field, &buffer, &len, .{ .range = .{ .start = 0, .end = 2 }, .bytes = "é" }));
    try std.testing.expectError(error.StaleSelection, completeCut(&field, &buffer, &len, .{ .range = .{ .start = 1, .end = 3 }, .bytes = "xx" }));
    try std.testing.expectEqualStrings(initial, buffer[0..len]);
    try std.testing.expectEqualDeep(original, field);
    try std.testing.expectEqual(KeyEdit.changed, try completeCut(&field, &buffer, &len, .{ .range = .{ .start = 1, .end = 3 }, .bytes = "é" }));
    try std.testing.expectEqualStrings("az", buffer[0..len]);
    try std.testing.expectError(error.StaleSelection, completeCut(&field, &buffer, &len, .{ .range = .{ .start = 1, .end = 3 }, .bytes = "é" }));
    try std.testing.expectEqualStrings("az", buffer[0..len]);
}

/// Apply the same logical editor shortcuts on either graphical host.
pub fn keyEdit(edit: *widgets.Text, buffer: []u8, len: *usize, key: ?bindings.Key, mods: vt.InputModifier) !KeyEdit {
    const k = key orelse return .ignored;
    if (k == .ascii) {
        if (mods.control) switch (k.ascii) {
            'a' => {
                try edit.editor.selectAll(buffer[0..len.*]);
                edit.affinity = .upstream;
                return .select_all;
            },
            'c' => return .copy,
            'x' => return .cut,
            'v' => return .paste,
            else => {},
        };
        return .ignored;
    }
    switch (k.named) {
        .left, .right => {
            try edit.navigate(buffer[0..len.*], if (k.named == .left) -1 else 1, mods.shift);
            return .navigated;
        },
        .home, .end => {
            try edit.editor.jump(buffer[0..len.*], if (k.named == .home) 0 else len.*, mods.shift);
            edit.affinity = if (k.named == .home) .downstream else .upstream;
            return .navigated;
        },
        .backspace, .delete => {
            if (mods.control and k.named == .backspace) try edit.editor.selectAll(buffer[0..len.*]);
            try edit.erase(buffer, len, k.named == .delete);
            return .changed;
        },
        else => return .ignored,
    }
}

/// The query editor occupies the existing left part of the Find bar.
pub fn findQuery(field: layout.Rect) layout.Rect {
    return .{ .x = field.x + 6, .y = field.y, .width = @max(1, field.width * 0.55 - 12), .height = field.height };
}

/// The independent worker progress label.
pub fn findInfo(field: layout.Rect) layout.Rect {
    return .{ .x = field.x + field.width * 0.55, .y = field.y, .width = @max(1, field.width * 0.45 - 6), .height = field.height };
}

/// Format only the exact current worker search occurrence.
pub fn findLabel(progress: find.Status, serial: u64, buffer: []u8) ![]const u8 {
    return if (progress.serial != serial) "Waiting…" else if (progress.failure) |failure| @errorName(failure) else switch (progress.phase) {
        .idle => "Enter next · Shift+Enter previous · Esc",
        .scanning => try std.fmt.bufPrint(buffer, "{d} matches · searching {d}/{d}", .{ progress.count, progress.scanned, progress.total }),
        .complete, .incomplete => try std.fmt.bufPrint(buffer, "{d}/{d}{s} · Enter next · Esc", .{ if (progress.current) |index| index + 1 else @as(u16, 0), progress.count, if (progress.phase == .incomplete) " · capped" else "" }),
        .stale => "Changed — Enter refreshes · Esc",
        .failed => "Search failed · Enter retries",
    };
}

const Host = @import("main.zig").App;
const RenameEditor = workspace.RenameEditor;
const Pane = workspace.Pane;

/// Open the shared tab-title editor.
pub fn beginRename(self: *Host) !void {
    if (self.rename_editor != null) return;
    var editor: RenameEditor = .{ .tab = self.tab() };
    const status = self.pane().snapshot();
    const current = self.tab().title.resolve(status.title[0..status.title_len]);
    // An oversized or malformed application title must not prevent a manual name.
    if (current.len <= editor.bytes.len and tab_title.valid(current))
        try editor.edit.insert(&editor.bytes, &editor.len, current);
    try editor.edit.editor.selectAll(editor.bytes[0..editor.len]);
    try self.loseKeyboard();
    self.keyboard.retireOverlay();
    try self.closeOtherEditors();
    self.rename_editor = editor;
    self.setNotice("Rename tab: Enter saves · Esc cancels · empty restores automatic title");
}

/// Retire the shared title editor.
pub fn clearRename(self: *Host) void {
    if (self.rename_editor == null) return;
    self.retireFieldPresentation();
    self.rename_editor = null;
    self.keyboard.retireOverlay();
    self.keyboard.suppress_text = true;
    self.notice_len = 0;
}

/// Commit or cancel the exact live tab-title draft.
pub fn finishRename(self: *Host, commit: bool) !void {
    const editor = self.rename_editor orelse return;
    if (commit) {
        var owned = false;
        for (self.workspace.tabs[0..self.workspace.tab_count]) |value| if (value == editor.tab) {
            owned = true;
            break;
        };
        if (!owned) return error.TabClosed;
        try editor.tab.title.set(editor.bytes[0..editor.len]);
    }
    clearRename(self);
    try self.gainKeyboard();
}

/// Resolve shared title editor geometry.
pub fn renameField(self: *const Host) !layout.Rect {
    const editor = self.rename_editor orelse return error.TabClosed;
    for (self.workspace.tabs[0..self.workspace.tab_count], 0..) |value, index| if (value == editor.tab) {
        // A hidden one-tab header stays hidden: editing floats above the pane
        // rather than resizing the canonical terminal for a transient field.
        if (self.headerHeight() == 0) return .{
            .x = 8,
            .y = 8,
            .width = @max(1, @min(400, self.width - 16)),
            .height = 30,
        };
        const rect = workspace.headerTabs(self, self.width).body(@intCast(index));
        return .{ .x = rect.x + 3, .y = rect.y + 2, .width = @max(1, rect.width - 6), .height = @max(1, rect.height - 4) };
    };
    return error.TabClosed;
}

/// Admit a canonical worker Find request.
pub fn findRequest(self: *Host, p: *Pane, request: find.Request) !void {
    if (p.selection_serial == std.math.maxInt(u64)) return error.SelectionSerialLimit;
    var admitted = request;
    admitted.serial = p.selection_serial + 1;
    try p.submit(.{ .find = admitted });
    p.selection_serial = admitted.serial;
    if (p.finder) |*editor| editor.serial = admitted.serial;
    p.selection_hit = null;
    self.notice_len = 0;
    self.cancelComposition();
}

/// Toggle the shared pane Find owner.
pub fn toggleFind(self: *Host) !void {
    const p = self.pane();
    try self.loseKeyboard();
    if (p.finder != null) {
        try findRequest(self, p, .{ .serial = 0, .kind = .close });
        p.finder = null;
    } else {
        try findRequest(self, p, try find.Request.query(0, ""));
        p.finder = .{ .serial = p.selection_serial };
    }
    try self.gainKeyboard();
}
