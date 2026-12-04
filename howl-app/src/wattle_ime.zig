//! App-owned admission of complete Wattle text-input-v3 transactions.
//! The live host supplies the exact enabled field and existing editor;
//! this module owns no transport, focus, preedit paint or clipboard.
const std = @import("std");
const window = @import("wattle_window");
const shared = @import("wattle_ui_editor");
const widgets = @import("widgets.zig");
const keyboard = @import("wattle_input.zig");
const terminal = @import("terminal.zig");

/// Current transaction's presentation-only bytes and exact scalar
/// boundaries; null cursor means hidden. Borrows the admitted batch.
pub const Preedit = struct {
    bytes: []const u8,
    cursor: ?[2]u32,
};

/// Borrowed receipt of an admitted transaction. It is not edit authority;
/// apply functions always validate the original transaction and field.
/// Mismatched done serials still apply edits; Window blocks context
/// publication until a matching done. No context is sent here.
pub const Prepared = struct {
    field: window.ime.Field,
    commit: ?[]const u8,
    preedit: Preedit,
    before: u32,
    after: u32,
    matched: bool,
};

fn bytesOf(value: *const window.ime.Text) ![]const u8 {
    if (value.length > value.bytes.len or (value.kind != .value and value.length != 0)) return error.InvalidImeText;
    const bytes = value.utf8();
    if (!std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfScalar(u8, bytes, 0) != null) return error.InvalidImeText;
    return bytes;
}

/// Copy only a scalar-aligned context containing the entire selection.
/// Offsets on the wire are relative to the copied window, not the field.
/// An oversized selection intentionally disables surrounding text; commit
/// and preedit remain possible, but provider deletion is not authorized.
pub const Surrounding = struct {
    source_len: usize,
    start: usize = 0,
    len: usize = 0,
    cursor: usize,
    anchor: usize,
    available: bool = false,
    bytes: [window.ime.max_text_bytes + 1]u8 = @splat(0),

    /// Build a bounded immutable snapshot from the actual committed editor.
    pub fn capture(text: []const u8, edit: widgets.Text) !Surrounding {
        try edit.editor.validate(text);
        if (std.mem.indexOfScalar(u8, text, 0) != null) return error.InvalidImeText;
        const cursor = edit.editor.cursor;
        const anchor = edit.editor.anchor orelse cursor;
        var result: Surrounding = .{ .source_len = text.len, .cursor = cursor, .anchor = anchor };
        const lo = @min(cursor, anchor);
        const hi = @max(cursor, anchor);
        const limit = window.ime.max_text_bytes;
        if (hi - lo > limit) return result;
        const slack = limit - (hi - lo);
        var start = @max(hi -| limit, @min(lo -| (slack / 2), text.len -| limit));
        while (!boundary(text, start)) start += 1;
        var end = @min(text.len, start + limit);
        while (!boundary(text, end)) end -= 1;
        std.debug.assert(start <= lo and hi <= end);
        result.start = start;
        result.len = end - start;
        result.available = true;
        @memcpy(result.bytes[0..result.len], text[start..end]);
        return result;
    }

    /// Borrow only this immutable copied snapshot during synchronous send.
    pub fn wire(self: *const Surrounding) ?window.ime.Surrounding {
        if (!self.available) return null;
        return .{ .text = self.bytes[0..self.len :0], .cursor = @intCast(self.cursor - self.start), .anchor = @intCast(self.anchor - self.start) };
    }

    /// A cropped snapshot cannot authorize deletion beyond what the provider
    /// saw. Refuse stale cropped context rather than guess offsets after local
    /// or earlier provider edits. Complete contexts retain the existing
    /// current-editor semantics, including mismatched done serials.
    pub fn guardDeletion(self: *const Surrounding, text: []const u8, edit: widgets.Text, batch: *const window.ime.Batch) !void {
        if (batch.before == 0 and batch.after == 0) return;
        if (!self.available) return error.NoImeSurroundingText;
        if (self.start == 0 and self.len == self.source_len and text.len <= window.ime.max_text_bytes) return;
        try edit.editor.validate(text);
        if (text.len != self.source_len or edit.editor.cursor != self.cursor or (edit.editor.anchor orelse edit.editor.cursor) != self.anchor or
            !std.mem.eql(u8, self.bytes[0..self.len], text[self.start..][0..self.len])) return error.StaleImeSurroundingText;
        const lo = @min(self.cursor, self.anchor);
        const hi = @max(self.cursor, self.anchor);
        if (batch.before > lo - self.start or batch.after > self.start + self.len - hi) return error.ImeSurroundingRange;
    }
};

fn boundary(bytes: []const u8, index: usize) bool {
    return index <= bytes.len and (index == bytes.len or bytes[index] & 0xc0 != 0x80);
}

/// Admit the complete batch before any edit or preedit change. A retired
/// occurrence returns null, even if its surface and serial look current.
fn prepare(current: ?window.ime.Field, transaction: *const window.ime.Transaction) !?Prepared {
    if (current == null or !std.meta.eql(current.?, transaction.field)) return null;
    const batch = &transaction.batch;
    const commit = try bytesOf(&batch.commit);
    const preedit = try bytesOf(&batch.preedit.text);
    // Preserve the current Howl application preedit capacity.
    if (preedit.len > 1024) return error.PreeditLimit;
    const begin = batch.preedit.begin;
    const end = batch.preedit.end;
    const cursor: ?[2]u32 = if (begin == -1 and end == -1) null else blk: {
        if (begin < 0 or end < 0 or !boundary(preedit, @intCast(begin)) or !boundary(preedit, @intCast(end))) return error.InvalidPreeditCursor;
        break :blk .{ @intCast(begin), @intCast(end) };
    };
    return .{
        .field = transaction.field,
        .commit = if (batch.commit.kind == .value) commit else null,
        .preedit = .{ .bytes = preedit, .cursor = cursor },
        .before = batch.before,
        .after = batch.after,
        .matched = transaction.matched,
    };
}

fn overlap(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const x = @intFromPtr(a.ptr);
    const y = @intFromPtr(b.ptr);
    return if (x <= y) y - x < a.len else x - y < b.len;
}

/// Apply exact scalar deletion/commit atomically through the existing
/// field/editor. Delete lengths exclude the selection. A commit replaces
/// it; deletion alone preserves it and its active end. Preedit is never
/// inserted into committed storage. Caller publishes context only after
/// the returned transaction is accepted by the actual field owner.
pub fn applyEditor(current: ?window.ime.Field, transaction: *const window.ime.Transaction, edit: *widgets.Text, buffer: []u8, length: *usize) !?Prepared {
    const value = (try prepare(current, transaction)) orelse return null;
    const incoming = std.mem.asBytes(transaction);
    if (overlap(incoming, buffer) or overlap(incoming, std.mem.asBytes(edit)) or overlap(incoming, std.mem.asBytes(length))) return error.AliasedStorage;
    if (length.* > buffer.len) return error.InvalidLength;
    const text = buffer[0..length.*];
    const selected = try edit.editor.selected(text);
    const selection = selected orelse shared.Range{ .start = edit.editor.cursor, .end = edit.editor.cursor };
    if (value.before > selection.start or value.after > text.len - selection.end) return error.InvalidRange;
    const range: shared.Range = .{ .start = selection.start - value.before, .end = selection.end + value.after };
    if (!boundary(text, range.start) or !boundary(text, range.end)) return error.InvalidRange;
    if (value.commit) |commit| {
        try edit.replaceIme(buffer, length, range, commit, true);
    } else if (value.before != 0 or value.after != 0) {
        if (selected != null) {
            // One checked splice retains the selection without an
            // aliased insertion or two partially committed deletions.
            var retained: [window.ime.max_text_bytes]u8 = undefined;
            const count = selection.end - selection.start;
            if (count > retained.len) return error.ImeSelectionLimit;
            @memcpy(retained[0..count], text[selection.start..selection.end]);
            const forward = edit.editor.cursor == selection.end;
            try edit.replaceIme(buffer, length, range, retained[0..count], false);
            edit.editor = .{
                .cursor = if (forward) range.start + count else range.start,
                .anchor = if (forward) range.start else range.start + count,
            };
        } else try edit.replaceIme(buffer, length, range, "", false);
    }
    return value;
}

/// Terminal provider input has no editable surrounding buffer. Never
/// reinterpret provider byte deletions as PTY backspaces. A current
/// commit uses the canonical text-only event, independent of any earlier
/// physical key or stale shortcut text suppression.
pub fn applyTerminal(current: ?window.ime.Field, transaction: *const window.ime.Transaction, router: *keyboard.Keyboard, owner: *terminal.Terminal) !?Prepared {
    const value = (try prepare(current, transaction)) orelse return null;
    if (value.before != 0 or value.after != 0) return error.NoTerminalSurroundingText;
    if (value.commit) |commit| {
        if (commit.len != 0) try owner.submit(.{ .input = .{ .committed_text = commit } });
    }
    if (value.preedit.bytes.len != 0 or (value.commit != null and value.commit.?.len != 0)) router.beginComposition();
    return value;
}

fn fixtureField(occurrence: u64) window.ime.Field {
    return .{ .focus = .{ .surface = .{ .id = @fromBackingInt(10), .stamp = 3 }, .occurrence = 5 }, .occurrence = occurrence };
}

fn fixtureText(text: []const u8) window.ime.Text {
    var result: window.ime.Text = .{ .kind = .value, .length = @intCast(text.len) };
    @memcpy(result.bytes[0..text.len], text);
    return result;
}

test "provider edit uses exact field and scalar deletion, while mismatched done still applies" {
    const current = fixtureField(7);
    var tx: window.ime.Transaction = .{ .field = current, .serial = 9, .matched = false, .batch = .{
        .before = 2,
        .after = 3,
        .commit = fixtureText("a"),
        .preedit = .{ .text = fixtureText("漢"), .begin = 3, .end = 0 },
    } };
    var buffer: [32]u8 = @splat(0x55);
    const initial = "e\xcc\x81界z";
    @memcpy(buffer[0..initial.len], initial);
    var len: usize = initial.len;
    var edit: widgets.Text = .{ .editor = try shared.Editor.init(initial, 3, null) };
    const value = (try prepare(current, &tx)).?;
    try std.testing.expect(!value.matched);
    try std.testing.expectEqualStrings("漢", value.preedit.bytes);
    try std.testing.expectEqual([2]u32{ 3, 0 }, value.preedit.cursor.?);
    const before = buffer;
    try std.testing.expect((try applyEditor(fixtureField(8), &tx, &edit, &buffer, &len)) == null);
    try std.testing.expectEqual(before, buffer);
    try std.testing.expect((try applyEditor(current, &tx, &edit, &buffer, &len)) != null);
    try std.testing.expectEqualStrings("eaz", buffer[0..len]);
    try std.testing.expectEqual(@as(usize, 2), edit.editor.cursor);
    try std.testing.expect((try prepare(fixtureField(8), &tx)) == null);
    tx.batch.preedit.begin = 1;
    try std.testing.expectError(error.InvalidPreeditCursor, prepare(current, &tx));
}

test "deletion-only preserves selected bytes and direction, hostile batch refuses atomically" {
    const current = fixtureField(7);
    var tx: window.ime.Transaction = .{ .field = current, .serial = 10, .matched = true, .batch = .{ .before = 1, .after = 1 } };
    var buffer: [16]u8 = @splat(0x55);
    @memcpy(buffer[0..5], "aébz");
    var len: usize = 5;
    var edit: widgets.Text = .{ .editor = try shared.Editor.init(buffer[0..len], 1, 3) };
    try std.testing.expect((try applyEditor(current, &tx, &edit, &buffer, &len)) != null);
    try std.testing.expectEqualStrings("éz", buffer[0..len]);
    try std.testing.expectEqual(@as(usize, 0), edit.editor.cursor);
    try std.testing.expectEqual(@as(?usize, 2), edit.editor.anchor);
    const saved = buffer;
    const old = edit;
    const old_len = len;
    tx.batch.before = 1;
    try std.testing.expectError(error.InvalidRange, applyEditor(current, &tx, &edit, &buffer, &len));
    try std.testing.expectEqual(saved, buffer);
    try std.testing.expectEqual(old, edit);
    try std.testing.expectEqual(old_len, len);
    tx.batch = .{ .commit = fixtureText("123456789012345678") };
    try std.testing.expectError(error.TextLimit, applyEditor(current, &tx, &edit, &buffer, &len));
    try std.testing.expectEqual(saved, buffer);
    edit.kind = .number;
    tx.batch.commit = fixtureText("x");
    try std.testing.expectError(error.RejectedText, applyEditor(current, &tx, &edit, &buffer, &len));
    try std.testing.expectEqual(saved, buffer);
    tx.batch = .{ .preedit = .{ .text = fixtureText("x"), .begin = -1, .end = -1 } };
    try std.testing.expect((try prepare(current, &tx)).?.preedit.cursor == null);
    try std.testing.expect((try applyEditor(current, &tx, &edit, &buffer, &len)) != null);
    try std.testing.expectEqual(saved, buffer);
}

test "bounded surrounding windows retain entire directional selections and scalar edges" {
    const limit = window.ime.max_text_bytes;
    var text: [4095]u8 = @splat('a');
    // Make the potential crop boundary land inside a multibyte scalar.
    @memcpy(text[94..97], "界");
    const edit: widgets.Text = .{ .editor = try shared.Editor.init(&text, text.len, 100) };
    const context = try Surrounding.capture(&text, edit);
    const wire = context.wire().?;
    try std.testing.expectEqual(@as(usize, 97), context.start);
    try std.testing.expectEqual(@as(usize, 3998), context.len);
    try std.testing.expectEqual(@as(i32, 3998), wire.cursor);
    try std.testing.expectEqual(@as(i32, 3), wire.anchor);
    try std.testing.expectEqualStrings(text[97..], wire.text);
    try std.testing.expect(std.unicode.utf8ValidateSlice(wire.text));
    try std.testing.expectError(error.ImeSurroundingRange, context.guardDeletion(&text, edit, &.{ .before = 4 }));
    try context.guardDeletion(&text, edit, &.{ .before = 3 });
    try std.testing.expectError(error.ImeSurroundingRange, context.guardDeletion(&text, edit, &.{ .after = 1 }));
    var moved = edit;
    moved.editor.cursor = text.len - 1;
    try std.testing.expectError(error.StaleImeSurroundingText, context.guardDeletion(&text, moved, &.{ .before = 1 }));
    text[100] = 'b';
    try std.testing.expectError(error.StaleImeSurroundingText, context.guardDeletion(&text, edit, &.{ .before = 1 }));

    const reverse: widgets.Text = .{ .editor = try shared.Editor.init(&text, 100, text.len) };
    const reverse_context = try Surrounding.capture(&text, reverse);
    const reversed = reverse_context.wire().?;
    try std.testing.expectEqual(@as(i32, 3), reversed.cursor);
    try std.testing.expectEqual(@as(i32, 3998), reversed.anchor);

    // An entire selection larger than the protocol bound cannot be clipped.
    const all: widgets.Text = .{ .editor = try shared.Editor.init(&text, text.len, 0) };
    const omitted = try Surrounding.capture(&text, all);
    try std.testing.expect(omitted.wire() == null);
    try std.testing.expectError(error.NoImeSurroundingText, omitted.guardDeletion(&text, all, &.{ .before = 1 }));
    try omitted.guardDeletion(&text, all, &.{});
    const small = text[0..limit];
    const exact: widgets.Text = .{ .editor = try shared.Editor.init(small, small.len, 0) };
    const complete = try Surrounding.capture(small, exact);
    try std.testing.expectEqualStrings(small, complete.wire().?.text);
    try std.testing.expectEqual(@as(i32, limit), complete.wire().?.cursor);
    try std.testing.expectError(error.InvalidImeText, Surrounding.capture("a\x00", .{}));
}

test "cropped contexts keep both ends of a selection and do not expand an admitted delete" {
    var text: [4095]u8 = @splat('z');
    @memcpy(text[3998..4001], "界");
    const edit: widgets.Text = .{ .editor = try shared.Editor.init(&text, 0, 3998) };
    const context = try Surrounding.capture(&text, edit);
    try std.testing.expectEqual(@as(usize, 0), context.start);
    try std.testing.expectEqual(@as(usize, 3998), context.len);
    try std.testing.expectEqual(@as(i32, 3998), context.wire().?.anchor);
    try std.testing.expectError(error.ImeSurroundingRange, context.guardDeletion(&text, edit, &.{ .after = 3 }));
    const all: widgets.Text = .{ .editor = try shared.Editor.init(&text, text.len, 0) };
    const omitted = try Surrounding.capture(&text, all);
    const current = fixtureField(7);
    var tx: window.ime.Transaction = .{ .field = current, .serial = 10, .matched = false, .batch = .{ .commit = fixtureText("ok") } };
    var len: usize = text.len;
    var editable = all;
    try omitted.guardDeletion(&text, editable, &tx.batch);
    try std.testing.expect((try applyEditor(current, &tx, &editable, &text, &len)) != null);
    try std.testing.expectEqualStrings("ok", text[0..len]);
}
