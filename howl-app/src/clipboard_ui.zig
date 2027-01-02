//! Shared graphical clipboard consent policy. The host supplies only
//! the provider, presented-frame freshness, input retirement and authority.
const std = @import("std");
const broker_module = @import("clipboard_broker.zig");
const layout = @import("layout.zig");
const chrome = @import("chrome.zig");

const Choice = broker_module.Decision;

/// A repeat grant can only originate inside its separate painted row.
pub const Buttons = struct {
    allow: layout.Rect,
    deny: layout.Rect,
    timed: ?layout.Rect = null,

    fn hit(self: Buttons, x: f32, y: f32) ?Choice {
        if (self.allow.contains(x, y)) return .once;
        if (self.deny.contains(x, y)) return .deny;
        if (self.timed) |rect| if (rect.contains(x, y)) return .timed;
        return null;
    }
};
/// One successfully painted prompt occurrence.
pub const Consent = struct { ticket: broker_module.Ticket, buttons: Buttons };
/// A press can complete only on the same painted control occurrence.
pub const Press = struct { consent: Consent, choice: Choice };

const Host = @import("main.zig").App;
const Chrome = @import("main.zig").Chrome;
const Paint = @import("settings_paint.zig");
// Main owns pane lifetimes. Waking existing descriptors never exposes
// a worker's canonical VT or retains a pointer beyond this turn.
/// Wake existing workers after a broker transition.
pub fn wakeClipboardWorkers(self: *Host) void {
    for (self.workspace.tabs[0..self.workspace.tab_count]) |maybe| {
        for (maybe.?.panes) |pane_value| {
            if (pane_value) |p| if (p.owner) |owner| owner.wakeClipboard();
        }
    }
}

/// Bind or revoke the exact broker focus occurrence.
pub fn setClipboardFocus(self: *Host, owner: ?u64) void {
    const broker = self.broker orelse return;
    if (owner == null) {
        self.wayland.clipboard_repeat = .initFill(null);
        self.wayland.paste_offers = .initFill(null);
    }
    if (!broker.updateFocus(owner, .{ .clipboard = self.wayland.clipboard_selection.availability(), .primary = self.wayland.primary_selection.availability() }, self.clipboardNow())) return;
    reset(self);
    self.retireClipboardApproval();
    wakeClipboardWorkers(self);
}

// A newer local copy or observed external selection invalidates consent
// for an earlier uncommitted write, even if the pane remains focused.
/// A newer selection revokes uncommitted clipboard work.
pub fn clipboardSuperseded(self: *Host, location: @import("howl_vt").Terminal.KittyLocation) void {
    const broker = self.broker orelse return;
    self.wayland.clipboard_repeat.set(location, null);
    self.wayland.paste_offers.set(location, null);
    if (!broker.supersede(location)) return;
    reset(self);
    self.retireClipboardApproval();
    wakeClipboardWorkers(self);
}

fn reset(self: *Host) void {
    self.retireClipboardPresentation();
    self.wayland.clipboard_input_prompt = null;
    self.wayland.clipboard_displayed = null;
    self.wayland.clipboard_press = null;
}

/// Reconcile broker focus with the exact live terminal occurrence,
/// never granting the broker authority over another app editor.
pub fn syncClipboardFocus(self: *Host) void {
    if (@import("builtin").os.tag == .windows) return;
    if (self.broker == null) return;
    const owner: ?u64 = blk: {
        if (!self.workspace.running or !self.focused or self.windowClosed() or self.workspace.tab_count == 0 or
            self.rename_editor != null or self.palette != null or self.settings_editor != null or
            self.chooser != null or self.pane().finder != null) break :blk null;
        const worker = self.pane().owner orelse break :blk null;
        const status = worker.snapshot();
        if (status.closed or status.child_exit != null or status.failure != null) break :blk null;
        break :blk worker.occurrenceIdentity();
    };
    setClipboardFocus(self, owner);
}

/// Read the exact currently pending prompt without expiring its worker.
pub fn prompt(self: *Host) ?broker_module.Prompt {
    const broker = self.broker orelse return null;
    return broker.prompt(self.clipboardNow());
}

/// Retire held terminal input before the modal owns subsequent gestures.
pub fn admitPrompt(self: *Host, value: broker_module.Prompt) void {
    const broker = self.broker orelse return;
    if (std.meta.eql(self.wayland.clipboard_input_prompt, @as(?broker_module.Ticket, value.ticket))) return;
    reset(self);
    self.retireClipboardApproval();
    self.wayland.clipboard_repeat.set(value.ticket.location, null);
    self.wayland.clipboard_input_prompt = value.ticket;
    self.retireClipboardInput() catch |failure| {
        self.report(failure);
        if (broker.decide(value.ticket, .deny, self.clipboardNow())) wakeClipboardWorkers(self);
    };
}

/// Service the existing broker without a frame dependency. Provider
/// acceptance happens once, synchronously after exact publication admission.
pub fn turn(self: *Host) void {
    const broker = self.broker orelse return;
    syncClipboardFocus(self);
    const owner = broker.focusedOwner() orelse return;
    const notice = broker.noticeFor(owner) orelse {
        reset(self);
        return;
    };
    switch (notice) {
        .prompt => |value| {
            if (prompt(self) != null) admitPrompt(self, value) else reset(self);
        },
        .read => |ticket| {
            reset(self);
            const admission = broker.takeRead(ticket, self.clipboardNow()) orelse return;
            defer if (admission.authority == .gesture) self.retireClipboardApproval();
            const result = self.beginKittyRead(ticket, admission) catch {
                if (broker.recordRead(ticket, null, self.clipboardNow())) wakeClipboardWorkers(self);
                return;
            };
            if (result) |complete| {
                if (broker.recordRead(ticket, complete, self.clipboardNow())) wakeClipboardWorkers(self);
            }
        },
        .inventory => |ticket| {
            reset(self);
            if (!broker.takeInventory(ticket, self.clipboardNow())) return;
            const result = self.clipboardInventory(ticket.location);
            const recorded = broker.recordInventory(ticket, result, self.clipboardNow());
            std.debug.assert(recorded);
            wakeClipboardWorkers(self);
        },
        .prepared => |ticket| {
            reset(self);
            var publication = broker.takePublication(ticket, self.clipboardNow()) orelse return;
            defer publication.data.deinit();
            const status = self.clipboardPublish(ticket, &publication.data);
            self.retireClipboardApproval();
            const recorded = broker.recordOutcome(publication.completion, status);
            std.debug.assert(recorded);
            wakeClipboardWorkers(self);
        },
    }
}

/// A fresh press on the actual painted prompt starts one exact gesture.
pub fn press(self: *Host, x: f32, y: f32, fresh: bool) bool {
    const value = prompt(self) orelse {
        self.wayland.clipboard_consume_release = false;
        self.wayland.clipboard_press = null;
        return false;
    };
    admitPrompt(self, value);
    self.wayland.clipboard_consume_release = true;
    self.wayland.clipboard_press = null;
    const shown = self.wayland.clipboard_displayed orelse return true;
    if (!fresh or !std.meta.eql(shown.ticket, value.ticket)) return true;
    if (shown.buttons.hit(x, y)) |choice| self.wayland.clipboard_press = .{ .consent = shown, .choice = choice };
    return true;
}

/// Only a matching fresh release can decide the exact displayed prompt.
/// The concrete host may additionally require a real publication ticket.
pub fn release(self: *Host, x: f32, y: f32, fresh: bool) bool {
    if (!self.wayland.clipboard_consume_release) return prompt(self) != null;
    self.wayland.clipboard_consume_release = false;
    const pressed = self.wayland.clipboard_press orelse return true;
    self.wayland.clipboard_press = null;
    const shown = self.wayland.clipboard_displayed orelse return true;
    if (!fresh or !std.meta.eql(shown, pressed.consent)) return true;
    if (shown.buttons.hit(x, y) != pressed.choice) return true;
    const broker = self.broker orelse return true;
    syncClipboardFocus(self);
    var decision: Choice = .deny;
    if (pressed.choice != .deny and self.admitClipboardApproval(shown.ticket)) {
        if (pressed.choice == .once or self.wayland.clipboard_approval.?.offer != null) decision = pressed.choice;
    }
    if (decision == .deny) self.retireClipboardApproval();
    if (broker.decide(shown.ticket, decision, self.clipboardNow())) {
        if (decision == .timed) {
            self.wayland.clipboard_repeat.set(shown.ticket.location, .{ .ticket = shown.ticket, .offer = self.wayland.clipboard_approval.?.offer.? });
        }
        reset(self);
        wakeClipboardWorkers(self);
    } else self.retireClipboardApproval();
    return true;
}

/// Exact consent dialog bounds.
pub fn clipboardBox(self: *const Host) layout.Rect {
    const width = @max(1, @min(460, self.width - 24));
    const height = @max(1, @min(164, self.height - 24));
    return .{ .x = (self.width - width) / 2, .y = (self.height - height) / 2, .width = width, .height = height };
}

/// Shared decision controls for painting and hit testing.
pub fn clipboardButtons(box: layout.Rect) Buttons {
    const width = @max(1, (box.width - 42) / 2);
    const y = box.y + box.height - 46;
    return .{
        .allow = .{ .x = box.x + 14, .y = y, .width = width, .height = 32 },
        .deny = .{ .x = box.x + 28 + width, .y = y, .width = width, .height = 32 },
    };
}

/// Paint one trusted prompt, without program-supplied text.
pub fn draw(self: *Host, sink: *Chrome) !?Consent {
    const broker = self.broker orelse return null;
    const prompt_value = broker.prompt(self.clipboardNow()) orelse return null;
    // No invisible or too-small affirmative control.
    if (self.width < 300 or self.height < 188 or self.workspace.tab_count == 0) {
        if (broker.decide(prompt_value.ticket, .deny, self.clipboardNow())) wakeClipboardWorkers(self);
        return null;
    }
    var box = clipboardBox(self);
    var buttons = clipboardButtons(box);
    // Keep both ordinary targets fixed. Omit the extra decision when
    // its full text or hit area would not fit.
    const selection = self.clipboardSelection(prompt_value.ticket.location);
    if (prompt_value.named_read and selection == .known and selection.known != null and
        box.width >= 450 and box.y + box.height + 54 <= self.height)
    {
        buttons.timed = .{ .x = box.x + 14, .y = box.y + box.height - 4, .width = box.width - 28, .height = 32 };
        box.height += 42;
    }
    const colors = try self.uiPalette();
    try sink.rounded(box, colors.border, chrome.Geometry.chip_radius);
    try sink.rounded(.{ .x = box.x + 1, .y = box.y + 1, .width = box.width - 2, .height = box.height - 2 }, colors.title, chrome.Geometry.chip_radius - 1);
    const inner = box.x + 14;
    const line_width = box.width - 28;
    const primary = prompt_value.ticket.location == .primary;
    const heading = if (buttons.timed != null)
        (if (primary) "Allow primary selection reads?" else "Allow clipboard reads?")
    else if (primary)
        (if (prompt_value.read_count != 0) "Allow one primary read?" else "Allow one primary write?")
    else if (prompt_value.read_count != 0) "Allow one clipboard read?" else "Allow one clipboard write?";
    try sink.plainLabel(heading, .{ .x = inner, .y = box.y + 8, .width = line_width, .height = 25 }, inner);
    var identity: [96]u8 = undefined;
    const label = try std.fmt.bufPrint(&identity, "Tab {d}, pane {d} · {s}", .{ self.workspace.active + 1, self.tab().tree.active + 1, if (primary) "primary selection" else "ordinary clipboard" });
    try sink.menuLabel(label, .{ .x = inner, .y = box.y + 38, .width = line_width, .height = 24 }, inner, colors.muted);
    const detail = if (buttons.timed != null)
        try std.fmt.bufPrint(&identity, "Current offer only · {d} format{s}", .{ prompt_value.read_count, if (prompt_value.read_count == 1) "" else "s" })
    else switch (prompt_value.read_count) {
        0 => if (primary) "This terminal may replace the selection once." else "This terminal may replace the clipboard once.",
        1 => if (primary) "Send selected data to this terminal once." else "Send clipboard data to this terminal once.",
        else => try std.fmt.bufPrint(&identity, "Send up to {d} {s} formats once.", .{ prompt_value.read_count, if (primary) "selected" else "clipboard" }),
    };
    try sink.menuLabel(detail, .{ .x = inner, .y = box.y + 65, .width = line_width, .height = 24 }, inner, colors.text);
    try Paint.drawSettingsControl(self, sink, buttons.allow, false);
    try sink.plainLabel("Allow once", buttons.allow, buttons.allow.x + 10);
    try Paint.drawSettingsControl(self, sink, buttons.deny, true);
    try sink.plainLabel("Deny", buttons.deny, buttons.deny.x + 10);
    if (buttons.timed) |rect| {
        try Paint.drawSettingsControl(self, sink, rect, false);
        try sink.plainLabel("Allow same request for 30s", rect, rect.x + 10);
    }
    return .{ .ticket = prompt_value.ticket, .buttons = buttons };
}
