//! Native Win32 desktop owner over independently owned Howl workspaces.
//! The UI thread owns HWNDs, GDI targets, input and wait; workers own PTY/VT.
const std = @import("std");
const api = @import("wattle_window");
const win32_abi = @import("win32_window_abi");
const shared = @import("main.zig");
const App = shared.App;
const d3d12 = shared.d3d12_window;
const gpu = if (d3d12) @import("win32_present.zig") else void;
const Gestures = shared.Gestures;
const W = api;

const config = @import("config.zig");
const cli = @import("cli.zig");
const fonts_module = @import("fonts.zig");
const wake = @import("host_wake.zig");
const workspace = @import("workspace.zig");
const key_input = @import("input.zig");
const bindings_module = @import("keybindings.zig");
const VT = @import("howl_vt").Terminal;
const allocator = std.heap.smp_allocator;
const ms = std.time.ns_per_ms;

const Key = @FieldType(api.InputEvent, "key");
const Modifiers = @FieldType(Key, "modifiers");
const repeat_limit = 256;
const window_limit = shared.window_limit;
const message_budget = 128;
comptime {
    std.debug.assert(window_limit * 2 <= W.wait_handle_limit);
}

/// Clipboard consent requires the OS foreground window as well as thread focus.
/// Thread focus can remain stale during a synchronous clipboard provider call.
pub fn clipboardFocused(surface: *W.Surface) !bool {
    // zig-audit: acknowledge ptr_cast
    // reason: The SDK and native Window module represent the same borrowed HWND.
    const hwnd: win32_abi.HWND = @ptrCast(try surface.windowHandle());
    return win32_abi.GetForegroundWindow() == hwnd and win32_abi.GetFocus() == hwnd;
}

fn modifiers(value: Modifiers) key_input.ModifierState {
    return .{
        .effective = .{ .shift = value.shift, .control = value.control, .alt = value.alt, .super = value.logo, .caps_lock = value.caps_lock, .num_lock = value.num_lock },
        .sides = .{
            .left_shift = @intFromBool(value.left_shift),
            .right_shift = @intFromBool(value.right_shift),
            .left_control = @intFromBool(value.left_control),
            .right_control = @intFromBool(value.right_control),
            .left_alt = @intFromBool(value.left_alt),
            .right_alt = @intFromBool(value.right_alt),
            .left_super = @intFromBool(value.left_super),
            .right_super = @intFromBool(value.right_super),
        },
        .unattributed = .{
            .shift = value.shift and !value.left_shift and !value.right_shift,
            .control = value.control and !value.left_control and !value.right_control,
            .alt = value.alt and !value.left_alt and !value.right_alt,
            .super = value.logo and !value.left_super and !value.right_super,
        },
    };
}

fn namedKey(value: Key) ?VT.NamedKey {
    return switch (value.virtual_key) {
        win32_abi.VK_NUMPAD0...win32_abi.VK_NUMPAD9 => @fromBackingInt(@intCast(@backingInt(VT.NamedKey.keypad_0) + value.virtual_key - win32_abi.VK_NUMPAD0)),
        win32_abi.VK_DECIMAL => .keypad_decimal,
        win32_abi.VK_ADD => .keypad_add,
        win32_abi.VK_SUBTRACT => .keypad_subtract,
        win32_abi.VK_MULTIPLY => .keypad_multiply,
        win32_abi.VK_DIVIDE => .keypad_divide,
        win32_abi.VK_SEPARATOR => .keypad_separator,
        win32_abi.VK_RETURN => if (value.extended) .keypad_enter else .enter,
        win32_abi.VK_TAB => .tab,
        win32_abi.VK_BACK => .backspace,
        win32_abi.VK_ESCAPE => .escape,
        win32_abi.VK_UP => if (!value.extended and value.scan_code == 0x48) .keypad_up else .up,
        win32_abi.VK_DOWN => if (!value.extended and value.scan_code == 0x50) .keypad_down else .down,
        win32_abi.VK_LEFT => if (!value.extended and value.scan_code == 0x4b) .keypad_left else .left,
        win32_abi.VK_RIGHT => if (!value.extended and value.scan_code == 0x4d) .keypad_right else .right,
        win32_abi.VK_HOME => if (!value.extended and value.scan_code == 0x47) .keypad_home else .home,
        win32_abi.VK_END => if (!value.extended and value.scan_code == 0x4f) .keypad_end else .end,
        win32_abi.VK_PRIOR => if (!value.extended and value.scan_code == 0x49) .keypad_page_up else .page_up,
        win32_abi.VK_NEXT => if (!value.extended and value.scan_code == 0x51) .keypad_page_down else .page_down,
        win32_abi.VK_INSERT => if (!value.extended and value.scan_code == 0x52) .keypad_insert else .insert,
        win32_abi.VK_DELETE => if (!value.extended and value.scan_code == 0x53) .keypad_delete else .delete,
        win32_abi.VK_CLEAR => if (!value.extended and value.scan_code == 0x4c) .keypad_begin else null,
        win32_abi.VK_SHIFT => switch (value.scan_code) {
            0x2a => .left_shift,
            0x36 => .right_shift,
            else => null,
        },
        win32_abi.VK_LSHIFT => .left_shift,
        win32_abi.VK_RSHIFT => .right_shift,
        win32_abi.VK_CONTROL => if (value.extended) .right_control else .left_control,
        win32_abi.VK_MENU => if (value.extended) .right_alt else .left_alt,
        win32_abi.VK_LCONTROL => .left_control,
        win32_abi.VK_RCONTROL => .right_control,
        win32_abi.VK_LMENU => .left_alt,
        win32_abi.VK_RMENU => .right_alt,
        win32_abi.VK_LWIN => .left_super,
        win32_abi.VK_RWIN => .right_super,
        win32_abi.VK_CAPITAL => .caps_lock,
        win32_abi.VK_NUMLOCK => .num_lock,
        win32_abi.VK_SCROLL => .scroll_lock,
        win32_abi.VK_F1...win32_abi.VK_F12 => @fromBackingInt(@intCast(@backingInt(VT.NamedKey.f1) + value.virtual_key - win32_abi.VK_F1)),
        win32_abi.VK_F13...win32_abi.VK_F24 => @fromBackingInt(@intCast(@backingInt(VT.NamedKey.f13) + value.virtual_key - win32_abi.VK_F13)),
        else => null,
    };
}

fn keyFact(value: Key) key_input.Fact {
    const state = modifiers(value.modifiers);
    const mods = state.effective;
    // AltGr's native committed text belongs to the text occurrence, without
    // interpreting the compatibility Control+Alt mask as an app chord.
    const composed = value.compose_consumed or (mods.control and mods.alt and value.text_len != 0);
    const named = if (composed) null else namedKey(value);
    const alternate = if (!value.extended) key_input.pc101(value.scan_code) else null;
    const ascii: ?u7 = if (composed or named != null or (mods.control and mods.alt)) null else if (value.layout) |layout|
        key_input.normalizedAscii(layout.primary, layout.shifted, alternate)
    else if (mods.control != mods.alt)
        key_input.normalizedAscii(value.unshifted, null, null)
    else
        null;
    const identity = if (composed or named != null or (mods.control and mods.alt)) null else if (value.layout) |layout|
        if (layout.primary) |scalar| key_input.Identity.printable(scalar, layout.shifted, alternate) else null
    else if (ascii) |scalar|
        key_input.Identity.printable(scalar, null, null)
    else
        null;
    const shortcut: ?bindings_module.Key = if (named) |n| .{ .named = n } else if (ascii) |c| .{ .ascii = c } else null;
    const physical_key: u32 = if (value.scan_code == 0) 512 + @as(u32, value.virtual_key) else @as(u32, value.scan_code) + (if (value.extended) @as(u32, 256) else 0);
    return .{
        .transition = .{
            .physical = physical_key,
            .action = if (!value.pressed) .release else if (value.previously_down) .repeat else .press,
            .mods = state,
            .named = named,
            .layout = identity,
            .legacy_ascii = ascii,
        },
        .shortcut = if (mods.control and mods.alt) null else shortcut,
        .text_bytes = value.text,
        .text_len = value.text_len,
        .compose_consumed = composed,
    };
}

const ModifierSide = enum { left_shift, right_shift, left_control, right_control, left_alt, right_alt, left_super, right_super };

/// Physical occurrences explicitly received during this native focus/layout.
/// Win32 can collapse the first of two same-group releases and set bit 30
/// on the second side's initial press. The queued side snapshot supplies
/// the missing release evidence before the next key is routed.
pub const ModifierHolds = struct {
    physical: std.EnumArray(ModifierSide, ?u32) = .initFill(null),

    fn release(self: *ModifierHolds, side: ModifierSide, down: bool) ?u32 {
        if (down) return null;
        const held = self.physical.get(side);
        self.physical.set(side, null);
        return held;
    }

    fn press(self: *ModifierHolds, side: ModifierSide, physical: u32) VT.KeyAction {
        if (self.physical.get(side) != null) return .repeat;
        self.physical.set(side, physical);
        return .press;
    }
};

fn keyInput(app: *App, value: Key) !void {
    if (value.repeat_count > repeat_limit) return error.InputRepeatLimit;
    var fact = keyFact(value);
    const holds = &app.win32_state.modifier_holds;
    inline for (std.enums.values(ModifierSide)) |side| {
        if (holds.release(side, @field(value.modifiers, @tagName(side)))) |physical| {
            const release: key_input.Fact = .{ .transition = .{
                .physical = physical,
                .action = .release,
                .mods = fact.transition.mods,
                .named = @field(VT.NamedKey, @tagName(side)),
            } };
            // zig-audit: acknowledge discard
            // reason: A native snapshot release has no repeat admission.
            _ = try app.route(&release);
        }
    }
    // VK_PROCESSKEY is a native IME-owned transition, without an app key identity.
    if (value.virtual_key == win32_abi.VK_PROCESSKEY or (value.system_owned and value.pressed)) {
        app.keyboard.observeModifiers(fact.transition.mods);
        return;
    }
    inline for (std.enums.values(ModifierSide)) |side| {
        if (fact.transition.named == @as(?VT.NamedKey, @field(VT.NamedKey, @tagName(side)))) {
            if (!value.pressed or !@field(value.modifiers, @tagName(side))) {
                app.keyboard.observeModifiers(fact.transition.mods);
                return;
            }
            fact.transition.action = holds.press(side, fact.transition.physical);
        }
    }
    for (0..value.repeat_count) |index| {
        if (index != 0 and value.pressed) fact.transition.action = .repeat;
        // The operating system owns repeat timing and text messages.
        // zig-audit: acknowledge discard
        // reason: The shared route's repeat admission is for Wayland's explicit repeat timer.
        _ = try app.route(&fact);
    }
}

// Coalesce consecutive native character messages before the next physical
// transition or focus/field boundary. The worker receives one bounded commit
// instead of a queue entry per UTF-16-derived scalar.
const TextBatch = struct {
    bytes: [@import("pty_vt.zig").input_event_limit]u8 = undefined,
    len: usize = 0,

    fn append(self: *TextBatch, value: @FieldType(api.InputEvent, "text")) !void {
        // Named and control keys supply their own semantic events.
        if (value.scalar < 32 or (value.scalar >= 127 and value.scalar <= 159)) return;
        if (value.repeat_count > repeat_limit) return error.InputRepeatLimit;
        var scalar: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(value.scalar, &scalar);
        const total = @as(usize, value.repeat_count) * len;
        if (total > self.bytes.len - self.len) return error.TextBatchFull;
        for (0..value.repeat_count) |index| @memcpy(self.bytes[self.len + index * len ..][0..len], scalar[0..len]);
        self.len += total;
    }

    fn flush(self: *TextBatch, app: *App) void {
        if (self.len == 0) return;
        defer self.len = 0;
        app.cancelClipboardRead();
        const committed = self.bytes[0..self.len];
        // An independent native text commit ends any outstanding provider preedit.
        if (app.preedit.len != 0) app.retireFieldPresentation();
        if (app.overlay()) {
            app.fieldKey(null, null, .{}, committed) catch |failure| app.report(failure);
            return;
        }
        if (app.pane().owner) |owner| {
            const status = owner.snapshot();
            if (status.failure == null and !status.closed) owner.submit(.{ .input = .{ .committed_text = committed } }) catch |failure| app.report(failure);
        }
    }
};

fn pointerButton(app: *App, event: @FieldType(api.InputEvent, "pointer_button")) !void {
    const button: VT.MouseButton = switch (event.button) {
        .left => .left,
        .right => .right,
        .middle => .middle,
        .x1, .x2 => return,
    };
    const bit: u8 = @as(u8, 1) << @intCast(@backingInt(event.button));
    const point = event.pointer.position;
    const x = @as(f32, @floatFromInt(point.x)) / app.scale;
    const y = @as(f32, @floatFromInt(point.y)) / app.scale;
    const mods: VT.InputModifier = .{ .shift = event.pointer.keys.shift, .control = event.pointer.keys.control };
    app.hover_point = .{ .x = x, .y = y };
    if (event.pressed) {
        if (app.win32_state.pointer_buttons & bit != 0) return;
        app.cancelClipboardRead();
        if (app.win32_state.pointer_buttons == 0) try app.window.capturePointer();
        app.win32_state.pointer_buttons |= bit;
        if (try app.fieldPointer(x, y, button, mods, event.clicks)) return;
        if (try Gestures.continueCapture(app, x, y, button, mods)) return;
        try Gestures.pointerBodyDown(app, x, y, button, mods, event.clicks);
    } else {
        if (app.win32_state.pointer_buttons & bit == 0) return;
        app.win32_state.pointer_buttons &= ~bit;
        defer if (app.win32_state.pointer_buttons == 0) app.window.releasePointer() catch |failure| switch (failure) {
            error.PointerNotCaptured => {},
            else => app.report(failure),
        };
        try app.pointerRelease(x, y, button, mods);
    }
}

fn pointerMove(app: *App, event: @FieldType(api.InputEvent, "pointer_move")) !void {
    try app.pointerMotion(@as(f32, @floatFromInt(event.position.x)) / app.scale, @as(f32, @floatFromInt(event.position.y)) / app.scale, .{ .shift = event.keys.shift, .control = event.keys.control });
}

fn wheelInput(app: *App, event: @FieldType(api.InputEvent, "wheel")) !void {
    if (event.horizontal) return;
    try app.pointerScroll(.{ .x = @as(f32, @floatFromInt(event.pointer.position.x)) / app.scale, .y = @as(f32, @floatFromInt(event.pointer.position.y)) / app.scale, .units = @floatFromInt(event.delta), .mods = .{ .shift = event.pointer.keys.shift, .control = event.pointer.keys.control } });
}

fn focus(app: *App, focused: bool) !void {
    if (focused == app.focused) return;
    if (!focused) {
        try app.loseKeyboard();
        app.keyboard = .{};
        app.win32_state.modifier_holds = .{};
        app.win32_state.pointer_buttons = 0;
        app.window.releasePointer() catch |failure| switch (failure) {
            error.PointerNotCaptured => {},
            else => return failure,
        };
        try app.pointerLeave();
    }
    app.focused = focused;
    if (focused) try app.gainKeyboard();
}

fn takeIme(app: *App, marker: api.ImeMarker) !void {
    const held = app.win32_state.ime_field orelse {
        try app.window.takeIme(marker, null);
        return;
    };
    if (!std.meta.eql(marker.field, held.field) or held.anchor.epoch != app.field_epoch or !app.focused or !app.windowVisible()) {
        try app.window.takeIme(marker, null);
        return;
    }
    var transaction: api.ImeTransaction = undefined;
    try app.window.takeIme(marker, &transaction);
    app.applyWin32Composition(held.anchor.epoch, held.anchor.worker, &transaction) catch |failure| {
        // The delivered transaction is retired exactly once. A refused edit
        // invalidates the old field before any further result can be applied.
        app.retireFieldPresentation();
        app.report(failure);
    };
}

fn layoutChanged(app: *App) !void {
    // A layout occurrence ends physical identities without changing OS focus.
    try app.keyboard.releaseTerminal();
    app.keyboard.retireOverlay();
    app.keyboard = .{};
    app.win32_state.modifier_holds = .{};
    app.retireFieldPresentation();
}

fn reconcileIme(app: *App, input_drained: bool) !void {
    const worker: ?u64 = if (app.terminalImeOwner()) |owner| owner.occurrenceIdentity() else null;
    const eligible = app.focused and app.windowVisible() and (app.overlay() or worker != null) and try app.window.imeSelected();
    const painted = app.win32_state.painted_ime;
    const ready = input_drained and !app.win32_state.dirty;
    if (app.win32_state.ime_field) |held| {
        const stale = !eligible or held.anchor.epoch != app.field_epoch or held.anchor.worker != worker or (ready and painted == null);
        if (stale) {
            if (held.anchor.epoch == app.field_epoch) {
                app.retireFieldPresentation();
                app.invalidate();
            }
            app.window.endIme(held.field) catch |failure| switch (failure) {
                error.ImePending => return,
                else => return failure,
            };
            app.win32_state.ime_field = null;
        }
    }
    if (!eligible or !ready or app.win32_state.dirty) return;
    const anchor = painted orelse return;
    if (anchor.epoch != app.field_epoch or anchor.worker != worker or app.win32_state.ime_refused_epoch == anchor.epoch) return;
    if (app.win32_state.ime_field) |*held| {
        if (std.meta.eql(held.anchor, anchor)) return;
        app.window.updateImeCaret(held.field, anchor.caret) catch |failure| switch (failure) {
            error.ImeFocus, error.ImeInvalidated => return,
            else => {
                app.retireFieldPresentation();
                app.win32_state.ime_refused_epoch = app.field_epoch;
                app.report(failure);
                return;
            },
        };
        held.anchor = anchor;
    } else {
        const field = app.window.beginIme(anchor.caret) catch |failure| switch (failure) {
            error.ImePending, error.ImeFocus, error.ImeInvalidated => return,
            else => {
                app.win32_state.ime_refused_epoch = anchor.epoch;
                app.report(failure);
                return;
            },
        };
        app.win32_state.ime_field = .{ .field = field, .anchor = anchor };
    }
}

fn fileDrop(app: *App, marker: W.FileDropMarker) !void {
    const paths = try allocator.alloc(u8, @import("clipboard.zig").paste_limit);
    defer allocator.free(paths);
    const received = app.window.takeFileDrop(marker, paths) catch |failure| return switch (failure) {
        error.InvalidFileDrop => error.InvalidDrop,
        error.FileDropLimit => error.DropLimit,
        error.StaleFileDrop => error.StaleDrop,
        else => failure,
    };
    const status = try app.window.status();
    const extent = status.extent orelse return error.StaleDrop;
    if (status.close_requested or !std.meta.eql(extent, received.extent) or status.dpi != received.dpi) return error.StaleDrop;
    const density = @as(f32, @floatFromInt(status.dpi)) / 96;
    if (app.scale != density or app.width != @as(f32, @floatFromInt(extent.width)) / density or
        app.height != @as(f32, @floatFromInt(extent.height)) / density) return error.StaleDrop;
    const x = @as(f32, @floatFromInt(received.files.x)) / density;
    const y = @as(f32, @floatFromInt(received.files.y)) / density;
    const p = app.dropPaneAt(x, y) orelse return error.StaleDrop;
    const quoted = try allocator.alloc(u8, @import("clipboard.zig").paste_limit);
    defer allocator.free(quoted);
    const bytes = try @import("desktop.zig").quoteWindowsFiles(received.files.paths, quoted);
    app.cancelClipboardRead();
    try p.submit(.{ .input = .{ .paste = bytes } });
}

fn input(app: *App, text: *TextBatch) !bool {
    for (0..api.input_capacity) |_| {
        const event = app.window.nextInput() catch |failure| {
            text.flush(app);
            try focus(app, false);
            const snapshot = try app.window.inputSnapshot();
            try focus(app, snapshot.focused);
            if (snapshot.focused) app.keyboard.observeModifiers(modifiers(snapshot.modifiers));
            app.report(failure);
            return false;
        } orelse return false;
        if (event == .text and app.focused and event.text.source != .ime) {
            text.append(event.text) catch |failure| switch (failure) {
                error.TextBatchFull => {
                    text.flush(app);
                    text.append(event.text) catch |retry_failure| app.report(retry_failure);
                },
                else => app.report(failure),
            };
            app.invalidate();
            continue;
        }
        text.flush(app);
        switch (event) {
            .ime => |marker| try takeIme(app, marker),
            .text => if (app.focused and event.text.source == .ime) app.report(error.ImeField),
            .focus => |focused| try focus(app, focused),
            .layout_changed => try layoutChanged(app),
            .file_drop => |marker| fileDrop(app, marker) catch |failure| app.reportClipboardTransfer(failure),
            else => if (app.focused) switch (event) {
                .key => |value| keyInput(app, value) catch |failure| app.report(failure),
                .pointer_button => |event_button| pointerButton(app, event_button) catch |failure| app.report(failure),
                .pointer_move => |motion| pointerMove(app, motion) catch |failure| app.report(failure),
                .pointer_leave => if (app.win32_state.pointer_buttons == 0) try app.pointerLeave(),
                .capture_lost => {
                    if (!(try app.window.inputSnapshot()).captured) {
                        app.win32_state.pointer_buttons = 0;
                        try app.pointerLeave();
                    }
                },
                .wheel => |scroll| wheelInput(app, scroll) catch |failure| app.report(failure),
                .focus, .layout_changed, .text, .system_character, .ime, .file_drop => {},
            },
        }
        app.invalidate();
        if (!app.workspace.running) return false;
    }
    return true;
}

fn reconcileKeyboardComposition(app: *App, epoch: *u64) void {
    if (epoch.* == app.field_epoch) return;
    epoch.* = app.field_epoch;
    app.window.cancelKeyComposition() catch |failure| app.report(failure);
}

fn waitTimeout(deadline: u64, now: u64) ?u32 {
    if (deadline == std.math.maxInt(u64)) return null;
    return @intCast(@min(@as(u64, std.math.maxInt(u32) - 1), (deadline -| now +| (ms - 1)) / ms));
}

const Window = struct {
    configuration: config.Config,
    fonts: fonts_module.Fonts,
    notification: wake.Descriptor,
    app: App,
    presentation: if (d3d12) gpu.Presentation else void,
    text: TextBatch = .{},
    composition_epoch: u64,
    deadline: u64 = std.math.maxInt(u64),
    scheduled: bool = true,
    shown: bool = false,

    fn destroy(self: *Window) void {
        self.app.deinit();
        if (comptime d3d12) self.presentation.deinit(self.app.window);
        self.app.window.destroy() catch |failure| std.debug.panic("surface retirement: {t}", .{failure});
        wake.close(self.notification);
        self.fonts.deinit();
        self.configuration.deinit();
        allocator.destroy(self);
    }

    fn flushInput(self: *Window) void {
        self.text.flush(&self.app);
        reconcileKeyboardComposition(&self.app, &self.composition_epoch);
    }

    fn turn(self: *Window, input_drained: bool) !void {
        const app = &self.app;
        const surface = app.window;
        const status = try surface.status();
        app.win32_state.closed = status.close_requested;
        if (app.win32_state.closed or !app.workspace.running) return;
        app.now = app.clipboardNow();
        // A continuous message or sibling wake stream must not starve this
        // window's coalesced worker notification or due paint clock.
        if (try wake.drain(self.notification) != 0 or self.deadline <= app.now) {
            self.scheduled = true;
            app.invalidate();
        }
        if (app.win32_state.clipboard_transfer != null) self.scheduled = true;
        if (comptime d3d12) if (self.presentation.retry_at) |due| {
            if (due <= app.now) self.scheduled = true;
        };
        const drawable = status.extent != null;
        if (app.win32_state.drawable != drawable) {
            app.win32_state.drawable = drawable;
            workspace.syncVisible(app);
            app.invalidate();
            self.scheduled = true;
        }
        const density = @as(f32, @floatFromInt(status.dpi)) / 96;
        if (status.extent) |size| {
            const width = @as(f32, @floatFromInt(size.width)) / density;
            const height = @as(f32, @floatFromInt(size.height)) / density;
            const pending = if (d3d12) self.presentation.pending else false;
            if ((status.needs_frame and !pending) or app.scale != density or app.width != width or app.height != height) app.invalidate();
        }
        if (!self.scheduled and !(drawable and app.win32_state.dirty)) return;
        self.scheduled = false;
        if (app.visibility_retry_pending) workspace.syncVisible(app);
        try app.consequences();
        try workspace.reapExited(app);
        if (!app.workspace.running) return;
        app.clipboardWin32Turn(input_drained and !try surface.inputPending()) catch |failure| app.reportClipboardTransfer(failure);
        try Gestures.selectionTick(app);
        if (comptime d3d12) try app.retainOnly(null);
        if (status.extent) |size| {
            if (comptime d3d12) {
                if (app.win32_state.dirty or self.presentation.pending) {
                    if (!self.shown) {
                        try surface.show();
                        self.shown = true;
                    }
                    if (try self.presentation.draw(app, size, density)) app.presented();
                }
            } else if (app.win32_state.dirty) {
                const width = @as(f32, @floatFromInt(size.width)) / density;
                const height = @as(f32, @floatFromInt(size.height)) / density;
                try app.prepare(width, height, density);
                app.hover_divider = (try Gestures.hover(app)).preview;
                const frame = try surface.begin();
                var borrowed = true;
                errdefer if (borrowed) surface.cancel(frame) catch |failure| std.debug.panic("frame retirement: {t}", .{failure});
                const buffer = try frame.buffer(surface);
                try app.paint(try shared.target(buffer.pixels, buffer.layout.extent.width, buffer.layout.extent.height, buffer.layout.stride));
                borrowed = false;
                try surface.present(frame);
                app.win32_state.dirty = false;
                app.presented();
                if (!self.shown) {
                    try surface.show();
                    self.shown = true;
                }
            }
        } else if (comptime d3d12) try self.presentation.suspendOutput(app.now);
        const pending = if (d3d12) self.presentation.pending else false;
        try reconcileIme(app, input_drained and !pending and !try surface.inputPending());
        reconcileKeyboardComposition(app, &self.composition_epoch);
        const blocked = if (d3d12) self.presentation.retry_at != null else false;
        self.deadline = app.deadline(std.math.maxInt(u64), drawable and !blocked);
    }
};

const Host = struct {
    init: std.process.Init,
    display: ?*W.Display = null,
    renderer: ?*shared.Renderer = null,
    windows: [window_limit]?*Window = @splat(null),
    count: usize = 0,

    fn deinit(self: *Host) void {
        for (&self.windows) |*entry| if (entry.* != null) self.close(entry);
        std.debug.assert(self.count == 0);
        if (self.renderer) |renderer| {
            if (comptime d3d12) {
                std.debug.assert(renderer.targetBytes() == 0);
                renderer.deinit() catch |failure| std.debug.panic("renderer retirement: {t}", .{failure});
            } else {
                const usage = renderer.usage();
                std.debug.assert(usage.textures == 0);
                std.debug.assert(usage.texture_bytes == 0);
                renderer.deinit();
            }
        }
        if (self.display) |display| display.destroy() catch |failure| std.debug.panic("display retirement: {t}", .{failure});
    }

    fn open(self: *Host, request: cli.Launch, requester: ?*Window) !void {
        const slot = for (&self.windows) |*entry| {
            if (entry.* == null) break entry;
        } else return error.WindowLimit;
        const window = try allocator.create(Window);
        errdefer allocator.destroy(window);
        window.configuration = try config.Config.load(allocator, self.init.io, self.init.environ_map);
        errdefer window.configuration.deinit();
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const selected = try cli.select(scratch.allocator(), self.init.io, self.init.environ_map, &window.configuration, request);
        window.fonts = try fonts_module.Fonts.discover(allocator, self.init.environ_map, window.configuration.value.font.paths());
        errdefer window.fonts.deinit();
        window.notification = try wake.open();
        errdefer wake.close(window.notification);
        if (self.display == null) {
            std.debug.assert(self.count == 0 and self.renderer == null);
            const display = try W.Display.create(allocator, .{ .windows = window_limit, .max_side = 8192, .max_surface_bytes = 128 * 1024 * 1024, .max_mapped_bytes = if (d3d12) 0 else 256 * 1024 * 1024 });
            errdefer display.destroy() catch |failure| std.debug.panic("display retirement: {t}", .{failure});
            self.renderer = if (d3d12) try gpu.openRenderer(allocator) else try shared.openCpuRenderer();
            self.display = display;
        }
        const createSurface = if (d3d12) W.Surface.createExternal else W.Surface.create;
        const surface = try createSurface(self.display.?, .{ .width = 1000, .height = 650 }, "Howl");
        errdefer surface.destroy() catch |failure| std.debug.panic("surface retirement: {t}", .{failure});
        try surface.acceptFileDrops();
        window.presentation = if (d3d12) try gpu.Presentation.init(surface) else {};
        errdefer if (d3d12) window.presentation.deinit(surface);
        const initial = try surface.status();
        const scale = @as(f32, @floatFromInt(initial.dpi)) / 96;
        window.app = try App.create(self.init, &window.configuration, &window.fonts, self.display.?, surface, self.renderer.?, window.notification, scale);
        errdefer window.app.deinit();
        window.app.now = window.app.clipboardNow();
        try workspace.createTab(&window.app, selected.profile, null, selected.origin);
        window.composition_epoch = window.app.field_epoch;
        window.text = .{};
        window.deadline = std.math.maxInt(u64);
        window.scheduled = true;
        window.shown = false;
        try window.turn(false);
        // A user-requested window may take foreground only while its exact
        // requesting window still owns it, after the new HWND is visible.
        if (requester) |source| if (window.shown and try clipboardFocused(source.app.window)) {
            // zig-audit: acknowledge discard
            // reason: Foreground is a system grant; ordered focus messages establish actual focus.
            // zig-audit: acknowledge ptr_cast
            // reason: Window lends the exact native HWND for this synchronous request.
            _ = win32_abi.SetForegroundWindow(@ptrCast(try surface.windowHandle()));
        };
        slot.* = window;
        self.count += 1;
    }

    fn close(self: *Host, entry: *?*Window) void {
        std.debug.assert(self.count > 0);
        entry.*.?.destroy();
        entry.* = null;
        self.count -= 1;
    }

    // Each dispatched message can synchronously deliver focus or IME facts
    // to more than one HWND. Retire those facts before translating another key.
    fn inputs(self: *Host) !bool {
        var exhausted = false;
        for (&self.windows) |*entry| {
            const window = entry.* orelse continue;
            const app = &window.app;
            if (!app.workspace.running or !try app.window.inputPending()) continue;
            window.scheduled = true;
            app.now = app.clipboardNow();
            const more = input(app, &window.text) catch |failure| {
                if (self.count == 1) return failure;
                std.log.err("window input: {t}", .{failure});
                self.close(entry);
                continue;
            };
            exhausted = more or exhausted;
            reconcileKeyboardComposition(app, &window.composition_epoch);
        }
        // Native effects routed for a later slot can enqueue synchronous
        // facts on an earlier slot. Finish those before pumping another key.
        if (self.count > 1) for (self.windows) |entry| if (entry) |window| {
            if (window.app.workspace.running and try window.app.window.inputPending()) return true;
        };
        return exhausted;
    }

    fn wait(self: *Host) !void {
        var handles: [window_limit * 2]wake.Descriptor = undefined;
        var owners: [window_limit * 2]*Window = undefined;
        var count: usize = 0;
        var deadline: u64 = std.math.maxInt(u64);
        for (self.windows) |entry| {
            const window = entry orelse continue;
            handles[count] = window.notification;
            owners[count] = window;
            count += 1;
            if (window.app.win32_state.clipboard_transfer) |pending| {
                handles[count] = pending.transfer.handle();
                owners[count] = window;
                count += 1;
            }
            deadline = @min(deadline, window.deadline);
            if (comptime d3d12) if (window.presentation.retry_at) |due| {
                deadline = @min(deadline, due);
            };
        }
        std.debug.assert(count > 0 and count <= handles.len);
        const now = owners[0].app.clipboardNow();
        switch (try self.display.?.wait(handles[0..count], waitTimeout(deadline, now))) {
            .messages => for (self.windows) |entry| {
                if (entry) |window| window.scheduled = true;
            },
            .handle => |index| {
                owners[index].scheduled = true;
                owners[index].app.invalidate();
            },
            .timeout => {},
        }
    }

    fn serve(self: *Host) !void {
        while (self.count != 0) {
            var exhausted = try self.inputs();
            var messages: u16 = 0;
            while (messages < message_budget and !exhausted) {
                const next = try self.display.?.pump(1);
                if (next.quit) return;
                messages += next.messages;
                exhausted = try self.inputs();
                if (next.messages == 0) break;
            }
            const drained = messages < message_budget and !exhausted;
            var immediate = !drained;
            for (&self.windows) |*entry| {
                const window = entry.* orelse continue;
                window.flushInput();
                if (messages != 0) window.scheduled = true;
                window.turn(drained) catch |failure| {
                    if (self.count == 1) return failure;
                    std.log.err("window turn: {t}", .{failure});
                    self.close(entry);
                    immediate = true;
                    continue;
                };
                while (window.app.new_windows != 0) {
                    window.app.new_windows -= 1;
                    self.open(.{}, window) catch |failure| {
                        window.app.new_windows = 0;
                        window.app.report(failure);
                    };
                    immediate = true;
                }
                if (window.app.win32_state.closed or !window.app.workspace.running) {
                    self.close(entry);
                    immediate = true;
                    continue;
                }
            }
            for (self.windows) |entry| if (entry) |window| {
                const blocked = if (d3d12) window.presentation.retry_at != null else false;
                const pending = if (d3d12) window.presentation.pending else false;
                if (window.scheduled or try window.app.window.inputPending() or (!blocked and window.app.win32_state.drawable and (window.app.win32_state.dirty or pending))) immediate = true;
            };
            if (self.count != 0 and !immediate) try self.wait();
        }
    }
};

/// One native UI thread and CPU renderer, with bounded independent workspaces.
pub fn serve(init: std.process.Init, request: cli.Launch) !u8 {
    var host: Host = .{ .init = init };
    defer host.deinit();
    try host.open(request, null);
    try host.serve();
    return 0;
}

test "Win32 app host deadline waits round up and never alias the infinite sentinel" {
    const never = std.math.maxInt(u64);
    try std.testing.expectEqual(@as(?u32, null), waitTimeout(never, 0));
    try std.testing.expectEqual(@as(?u32, 0), waitTimeout(9, 10));
    try std.testing.expectEqual(@as(?u32, 1), waitTimeout(11, 10));
    try std.testing.expectEqual(@as(?u32, 2), waitTimeout(ms + 11, 10));
    try std.testing.expectEqual(@as(?u32, std.math.maxInt(u32) - 1), waitTimeout(never - 1, 0));
}

test "Win32 app host preserves extended key identity and bounds repeats" {
    var value: Key = .{ .virtual_key = win32_abi.VK_RETURN, .unshifted = 13, .scan_code = 0x1c, .extended = false, .pressed = true, .previously_down = false, .system = false, .alt_context = false, .repeat_count = 1, .modifiers = .{} };
    try std.testing.expectEqual(@as(?VT.NamedKey, .enter), namedKey(value));
    value.extended = true;
    try std.testing.expectEqual(@as(?VT.NamedKey, .keypad_enter), namedKey(value));
    value.virtual_key = win32_abi.VK_CONTROL;
    try std.testing.expectEqual(@as(?VT.NamedKey, .right_control), namedKey(value));
    value.extended = false;
    try std.testing.expectEqual(@as(?VT.NamedKey, .left_control), namedKey(value));
    value.virtual_key = win32_abi.VK_UP;
    value.scan_code = 0x48;
    try std.testing.expectEqual(@as(?VT.NamedKey, .keypad_up), namedKey(value));
    value.extended = true;
    try std.testing.expectEqual(@as(?VT.NamedKey, .up), namedKey(value));
    value.extended = false;
    value.scan_code = 0;
    try std.testing.expectEqual(@as(?VT.NamedKey, .up), namedKey(value));
    value.virtual_key = win32_abi.VK_SHIFT;
    try std.testing.expectEqual(@as(?VT.NamedKey, null), namedKey(value));
    value.repeat_count = repeat_limit + 1;
    var app: App = undefined;
    try std.testing.expectError(error.InputRepeatLimit, keyInput(&app, value));
}

test "Win32 app host batches exact Unicode repeats without crossing the byte bound" {
    var batch: TextBatch = .{};
    try batch.append(.{ .scalar = 'A', .repeat_count = 2 });
    try batch.append(.{ .scalar = 0x1f642, .repeat_count = 2 });
    try batch.append(.{ .scalar = 13, .repeat_count = 1 });
    try std.testing.expectEqualStrings("AA🙂🙂", batch.bytes[0..batch.len]);
    try std.testing.expectError(error.InputRepeatLimit, batch.append(.{ .scalar = 'A', .repeat_count = repeat_limit + 1 }));
    batch.len = batch.bytes.len - 3;
    try std.testing.expectError(error.TextBatchFull, batch.append(.{ .scalar = 0x1f642, .repeat_count = 1 }));
    try std.testing.expectEqual(batch.bytes.len - 3, batch.len);
}

test "Win32 app host composition is scoped to the exact editable occurrence" {
    var configuration = config.Config.defaults(std.testing.allocator);
    defer configuration.deinit();
    var tab: workspace.Tab = .{ .recipe = undefined };
    var app: App = .{ .init = undefined, .configuration = &configuration, .fonts = undefined, .display = undefined, .window = undefined, .renderer = undefined, .ui_painter = undefined, .wake_descriptor = undefined, .bindings = try bindings_module.Bindings.init(), .focused = true };
    app.workspace.tab_count = 1;
    app.workspace.tabs[0] = &tab;
    app.rename_editor = .{ .tab = &tab };
    const epoch = app.field_epoch;
    var transaction: api.ImeTransaction = .{ .marker = .{ .field = .{ .identity = 1 }, .serial = 1 }, .kind = .update, .preedit = .{ .text = .{ .length = 3 }, .cursor = 3 } };
    @memcpy(transaction.preedit.?.text.bytes[0..3], "あ");
    try app.applyWin32Composition(epoch, null, &transaction);
    try std.testing.expectEqualStrings("あ", app.preedit.bytes[0..app.preedit.len]);
    try std.testing.expectEqual(@as(usize, 0), app.rename_editor.?.len);
    transaction.commit = transaction.preedit.?.text;
    transaction.preedit = .{};
    try app.applyWin32Composition(epoch, null, &transaction);
    try std.testing.expectEqualStrings("あ", app.rename_editor.?.bytes[0..app.rename_editor.?.len]);
    try std.testing.expectEqual(epoch, app.field_epoch);
    try std.testing.expectEqual(@as(usize, 0), app.preedit.len);
    app.retireFieldPresentation();
    try app.applyWin32Composition(epoch, null, &transaction);
    try std.testing.expectEqualStrings("あ", app.rename_editor.?.bytes[0..app.rename_editor.?.len]);
    transaction.preedit = .{ .text = .{ .length = 3 }, .cursor = 1 };
    @memcpy(transaction.preedit.?.text.bytes[0..3], "あ");
    try std.testing.expectError(error.InvalidSelection, app.applyWin32Composition(app.field_epoch, null, &transaction));
    try std.testing.expectEqualStrings("あ", app.rename_editor.?.bytes[0..app.rename_editor.?.len]);

    const next_epoch = app.field_epoch;
    transaction.commit = null;
    transaction.preedit.?.cursor = 3;
    try app.applyWin32Composition(next_epoch, null, &transaction);
    var batch: TextBatch = .{};
    try batch.append(.{ .scalar = 'b', .repeat_count = 1 });
    batch.flush(&app);
    try std.testing.expect(app.field_epoch != next_epoch);
    try std.testing.expectEqual(@as(usize, 0), app.preedit.len);
    try std.testing.expectEqualStrings("あb", app.rename_editor.?.bytes[0..app.rename_editor.?.len]);
    transaction.commit = transaction.preedit.?.text;
    transaction.preedit = .{};
    try app.applyWin32Composition(next_epoch, null, &transaction);
    try std.testing.expectEqualStrings("あb", app.rename_editor.?.bytes[0..app.rename_editor.?.len]);
}

test "Win32 app host modifier attribution preserves inherited and opposite sides" {
    const state = modifiers(.{ .shift = true, .left_shift = true, .right_shift = true, .control = true, .caps_lock = true });
    try std.testing.expect(state.effective.shift and state.effective.control and state.effective.caps_lock);
    try std.testing.expectEqual(@as(u16, 1), state.sides.left_shift);
    try std.testing.expectEqual(@as(u16, 1), state.sides.right_shift);
    try std.testing.expect(!state.unattributed.shift and state.unattributed.control);
}

test "Win32 app host control chords retain the normalized key identity without fabricating text" {
    var value: Key = .{ .virtual_key = 'A', .unshifted = 'A', .scan_code = 0x1e, .extended = false, .pressed = true, .previously_down = false, .system = false, .alt_context = false, .repeat_count = 1, .modifiers = .{ .control = true, .left_control = true } };
    const fact = keyFact(value);
    try std.testing.expectEqual(@as(?u7, 'a'), fact.transition.legacy_ascii);
    try std.testing.expectEqual(key_input.Identity.printable('a', null, null), fact.transition.layout);
    try std.testing.expectEqual(@as(u32, 0x1e), fact.transition.physical);
    try std.testing.expectEqual(@as(u8, 0), fact.text_len);
    value.modifiers.alt = true;
    value.modifiers.right_alt = true;
    const altgr = keyFact(value);
    try std.testing.expect(altgr.transition.layout == null and altgr.transition.legacy_ascii == null and altgr.shortcut == null);
    value.modifiers = .{};
    const independent = keyFact(value);
    try std.testing.expect(independent.transition.layout == null and independent.transition.legacy_ascii == null);
    value.layout = .{ .primary = 0x444, .shifted = 0x424 };
    value.text[0..2].* = .{ 0xd1, 0x84 };
    value.text_len = 2;
    const printable = keyFact(value);
    try std.testing.expectEqual(key_input.Identity.printable(0x444, 0x424, 'a'), printable.transition.layout);
    try std.testing.expectEqualStrings("ф", printable.text());
    value.compose_consumed = true;
    const composed = keyFact(value);
    try std.testing.expect(composed.transition.layout == null and composed.shortcut == null and composed.compose_consumed);
    try std.testing.expectEqualStrings("ф", composed.text());
    value.compose_consumed = false;
    value.virtual_key = win32_abi.VK_ADD;
    value.layout = .{ .primary = '+', .shifted = '+' };
    value.text[0] = '+';
    value.text_len = 1;
    const keypad = keyFact(value);
    try std.testing.expect(keypad.transition.layout == null and keypad.shortcut.?.named == .keypad_add);
    try std.testing.expectEqual(@as(?VT.NamedKey, .keypad_add), keypad.transition.named);
    try std.testing.expectEqualStrings("+", keypad.text());
}

test "Win32 app host grouped modifier messages retain each observed side until snapshot release" {
    var holds: ModifierHolds = .{};
    try std.testing.expectEqual(VT.KeyAction.press, holds.press(.left_shift, 0x2a));
    try std.testing.expectEqual(VT.KeyAction.press, holds.press(.right_shift, 0x36));
    try std.testing.expectEqual(VT.KeyAction.repeat, holds.press(.right_shift, 0x36));
    try std.testing.expectEqual(@as(?u32, 0x2a), holds.release(.left_shift, false));
    try std.testing.expectEqual(@as(?u32, null), holds.release(.right_shift, true));
    try std.testing.expectEqual(@as(?u32, null), holds.release(.left_shift, false));
    try std.testing.expectEqual(@as(?u32, 0x36), holds.release(.right_shift, false));
    try std.testing.expectEqual(@as(?u32, null), holds.release(.left_control, false));
}
