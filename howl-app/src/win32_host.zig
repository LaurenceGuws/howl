//! Native Win32 desktop owner over the single shared Howl app.
//! The UI thread owns HWNDs, GDI targets, input and wait; workers own PTY/VT.
const std = @import("std");
const api = @import("wattle_window");
const win32_abi = @import("win32_window_abi");
const shared = @import("main.zig");
const App = shared.App;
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

fn modifiers(value: Modifiers) VT.InputModifier {
    return .{ .shift = value.shift, .control = value.control, .alt = value.alt, .super = value.logo, .caps_lock = value.caps_lock, .num_lock = value.num_lock };
}

fn namedKey(value: Key) ?VT.NamedKey {
    return switch (value.virtual_key) {
        win32_abi.VK_RETURN => if (value.extended) .keypad_enter else .enter,
        win32_abi.VK_TAB => .tab,
        win32_abi.VK_BACK => .backspace,
        win32_abi.VK_ESCAPE => .escape,
        win32_abi.VK_UP => .up,
        win32_abi.VK_DOWN => .down,
        win32_abi.VK_LEFT => .left,
        win32_abi.VK_RIGHT => .right,
        win32_abi.VK_HOME => .home,
        win32_abi.VK_END => .end,
        win32_abi.VK_PRIOR => .page_up,
        win32_abi.VK_NEXT => .page_down,
        win32_abi.VK_INSERT => .insert,
        win32_abi.VK_DELETE => .delete,
        win32_abi.VK_SHIFT => if (value.scan_code == 0x36) .right_shift else .left_shift,
        win32_abi.VK_CONTROL => if (value.extended) .right_control else .left_control,
        win32_abi.VK_MENU => if (value.extended) .right_alt else .left_alt,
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

fn keyInput(app: *App, value: Key) !void {
    // VK_PROCESSKEY is a native IME-owned transition, without an app key identity.
    if (value.virtual_key == win32_abi.VK_PROCESSKEY) return;
    if (value.repeat_count > repeat_limit) return error.InputRepeatLimit;
    const mods = modifiers(value.modifiers);
    const named = namedKey(value);
    // Window captured the virtual-key mapping when receiving the actual key.
    // Dead keys and non-ASCII characters are delivered as native text.
    const ascii: ?u7 = if (value.unshifted) |scalar| if (scalar >= 32 and scalar < 127) @intCast(std.ascii.toLower(@intCast(scalar))) else null else null;
    const shortcut: ?bindings_module.Key = if (named) |n| .{ .named = n } else if (ascii) |c| .{ .ascii = c } else null;
    const physical_key: u32 = if (value.scan_code == 0) 512 + @as(u32, value.virtual_key) else @as(u32, value.scan_code) + (if (value.extended) @as(u32, 256) else 0);
    for (0..value.repeat_count) |index| {
        const action: VT.KeyAction = if (!value.pressed) .release else if (value.previously_down or index != 0) .repeat else .press;
        const fact: key_input.Fact = .{
            .transition = .{
                .physical = physical_key,
                .action = action,
                .mods = .{ .effective = mods, .unattributed = mods },
                .named = named,
                .legacy_ascii = if (mods.control and !mods.alt) ascii else null,
            },
            .shortcut = if (mods.control and mods.alt or (named == null and !mods.control)) null else shortcut,
        };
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

fn input(app: *App) !bool {
    var text: TextBatch = .{};
    defer text.flush(app);
    for (0..api.input_capacity) |_| {
        const event = app.window.nextInput() catch |failure| {
            text.flush(app);
            try focus(app, false);
            const snapshot = try app.window.inputSnapshot();
            try focus(app, snapshot.focused);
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
                .focus, .layout_changed, .text, .system_character, .ime => {},
            },
        }
        app.invalidate();
        if (!app.workspace.running) return false;
    }
    return true;
}

fn waitTimeout(deadline: u64, now: u64) ?u32 {
    if (deadline == std.math.maxInt(u64)) return null;
    return @intCast(@min(@as(u64, std.math.maxInt(u32) - 1), (deadline -| now +| (ms - 1)) / ms));
}

/// Own one native CPU toplevel and its worker notification through close.
pub fn serve(init: std.process.Init, request: cli.Launch) !u8 {
    var configuration = try config.Config.load(allocator, init.io, init.environ_map);
    defer configuration.deinit();
    const selected = try cli.select(init.arena.allocator(), init.io, init.environ_map, &configuration, request);
    var fonts = try fonts_module.Fonts.discover(allocator, init.environ_map, configuration.value.font.paths());
    defer fonts.deinit();
    const notification = try wake.open();
    defer wake.close(notification);
    const display = try W.Display.create(allocator, .{ .windows = 1, .max_side = 8192, .max_surface_bytes = 128 * 1024 * 1024, .max_mapped_bytes = 128 * 1024 * 1024 });
    defer display.destroy() catch |failure| std.debug.panic("display retirement: {t}", .{failure});
    const surface = try W.Surface.create(display, .{ .width = 1000, .height = 650 }, "Howl");
    defer surface.destroy() catch |failure| std.debug.panic("surface retirement: {t}", .{failure});
    const renderer = try shared.openCpuRenderer();
    defer renderer.deinit();
    const initial = try surface.status();
    const scale = @as(f32, @floatFromInt(initial.dpi)) / 96;
    var app = try App.create(init, &configuration, &fonts, display, surface, renderer, notification, scale);
    defer app.deinit();
    app.now = app.clipboardNow();
    try workspace.createTab(&app, selected.profile, null, selected.origin);
    var shown = false;
    while (app.workspace.running) {
        const pumped = try display.pump(128);
        if (pumped.quit) break;
        const status = try surface.status();
        app.win32_state.closed = status.close_requested;
        if (app.win32_state.closed) break;
        const drawable = status.extent != null;
        if (app.win32_state.drawable != drawable) {
            app.win32_state.drawable = drawable;
            workspace.syncVisible(&app);
            app.invalidate();
        }
        app.now = app.clipboardNow();
        const input_budget_exhausted = try input(&app);
        if (!app.workspace.running) break;
        if (app.visibility_retry_pending) workspace.syncVisible(&app);
        try app.consequences();
        try workspace.reapExited(&app);
        if (!app.workspace.running) break;
        try Gestures.selectionTick(&app);
        if (status.extent) |size| {
            const density = @as(f32, @floatFromInt(status.dpi)) / 96;
            const width = @as(f32, @floatFromInt(size.width)) / density;
            const height = @as(f32, @floatFromInt(size.height)) / density;
            if (status.needs_frame or app.win32_state.dirty or app.scale != density or app.width != width or app.height != height) {
                try app.prepare(width, height, density);
                app.hover_divider = (try Gestures.hover(&app)).preview;
                const frame = try surface.begin();
                var borrowed = true;
                errdefer if (borrowed) surface.cancel(frame) catch |failure| std.debug.panic("frame retirement: {t}", .{failure});
                const buffer = try frame.buffer(surface);
                try app.paint(try shared.target(buffer.pixels, buffer.layout.extent.width, buffer.layout.extent.height, buffer.layout.stride));
                borrowed = false;
                try surface.present(frame);
                app.win32_state.dirty = false;
                app.presented();
                if (!shown) {
                    try surface.show();
                    shown = true;
                }
            }
        }
        try reconcileIme(&app, pumped.messages < 128 and !input_budget_exhausted);
        if (pumped.messages == 128 or input_budget_exhausted or try surface.inputPending() or (app.win32_state.dirty and status.extent != null)) continue;
        const deadline = app.deadline(std.math.maxInt(u64), status.extent != null);
        const now = app.clipboardNow();
        switch (try display.wait(&.{notification}, waitTimeout(deadline, now))) {
            .messages => {},
            .handle, .timeout => app.invalidate(),
        }
    }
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
