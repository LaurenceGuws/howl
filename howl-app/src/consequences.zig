//! Terminal-originated requests and replies. The sole terminal worker drains
//! these consequences without granting the window mutable VT access.
const std = @import("std");
const vt = @import("howl_vt");
const pty_vt = @import("pty_vt.zig");
const host_status = @import("program_status.zig");
const clipboard_broker = @import("clipboard_broker.zig");

const clipboard_limit = 1024 * 1024;

/// Only the exact VT reply/consume failures and a bounded clipboard allocation may escape.
pub const Error = vt.Terminal.ConsumeConsequenceError || vt.Terminal.KittyReadReplyError ||
    vt.Terminal.PointerShapeReplyError || vt.Terminal.ColorPreferenceReplyError ||
    vt.Terminal.ContainerReplyError || error{ OutOfMemory, StaleClipboardRequest, StaleContainerRequest, ContainerReplyMismatch };

/// Latest text per selection. A newer primary write cannot evict a clipboard write.
pub const ClipboardSet = struct {
    bytes: []u8,
    ticket: ?u64,
};

/// Copied host facts, never borrowed from the mutable VT or returned to the GUI as references.
pub const Applied = struct {
    worked: bool = false,
    attention: bool = false,
    /// A copied status summary changed; this worker may notify its GUI.
    status_changed: bool = false,
    /// A retained consequence needs a bounded allocation retry.
    status_blocked: bool = false,
    clipboard: ?ClipboardSet = null,
    primary: ?ClipboardSet = null,
    /// A clipboard exchange waits for the host, reply capacity or allocation retry.
    clipboard_waiting: bool = false,

    // Preserve effects already drained this turn. Reply pressure waits for
    // PTY progress, while allocation failure needs the worker retry timer.
    fn waitForClipboard(self: *Applied, failure: vt.Terminal.KittyReadReplyError) Error!void {
        switch (failure) {
            error.ReplyLimit => {},
            error.OutOfMemory => self.status_blocked = true,
            else => return failure,
        }
        self.clipboard_waiting = true;
    }

    /// Releases the latest accepted clipboard payload.
    pub fn deinit(self: *Applied, allocator: std.mem.Allocator) void {
        if (self.clipboard) |set| allocator.free(set.bytes);
        if (self.primary) |set| allocator.free(set.bytes);
        self.* = undefined;
    }
};

/// Applies the existing app's bounded FIFO desktop policy directly to its VT.
/// The canonical service collects serialized reply bytes on its next turn.
pub fn drain(
    terminal: *vt.Terminal,
    allocator: std.mem.Allocator,
    preference: vt.Terminal.ColorSchemePreference,
    statuses: *host_status.Index,
) Error!Applied {
    return drainSelected(terminal, allocator, preference, statuses, null, 0, null);
}

/// Selects an explicitly supplied host broker. Unselected requests retain
/// the ordinary refusal path; actual access follows the broker policy.
pub fn drainSelected(
    terminal: *vt.Terminal,
    allocator: std.mem.Allocator,
    preference: vt.Terminal.ColorSchemePreference,
    statuses: *host_status.Index,
    broker: ?*clipboard_broker.Broker,
    now: u64,
    destination: ?*?*clipboard_broker.Batch,
) Error!Applied {
    var result: Applied = .{};
    errdefer result.deinit(allocator);
    // Host owns the reset boundary. Ignore events from earlier VT epochs.
    result.status_changed = statuses.syncReset(terminal.resetSequence());
    const current_reset = terminal.resetSequence();
    while (true) {
        if (broker) |selected| {
            const service = selected.serviceInto(terminal, now, destination) catch |failure| {
                try result.waitForClipboard(failure);
                return result;
            };
            switch (service) {
                .progressed => {
                    result.worked = true;
                    continue;
                },
                .waiting => {
                    result.clipboard_waiting = true;
                    return result;
                },
                .unhandled => {},
            }
        }
        const head = terminal.consequenceHead() orelse break;
        const id = head.id();
        const previously_worked = result.worked;
        result.worked = true;
        switch (head) {
            .clipboard => |request| switch (request.kind) {
                .query => {
                    const replied = try terminal.replyClipboard(id, "");
                    std.debug.assert(replied);
                    continue;
                },
                .set => if (request.protocol == .osc52) {
                    const selected = broker orelse {
                        try terminal.consumeConsequence(id);
                        continue;
                    };
                    const ticket = selected.writeTicket(terminal.observation().occurrenceIdentity());
                    const targets = request.selection;
                    const ordinary = ticket == null or targets.len == 0 or std.mem.indexOfAny(u8, targets, "cs") != null;
                    const primary = ticket != null and std.mem.indexOfScalar(u8, targets, 'p') != null;
                    if (ticket == 0 or (!ordinary and !primary)) {
                        try terminal.consumeConsequence(id);
                        continue;
                    }
                    const copied = terminal.copyClipboard(id, allocator, clipboard_limit) catch |failure| switch (failure) {
                        error.ClipboardLimit => {
                            try terminal.consumeConsequence(id);
                            continue;
                        },
                        else => |err| return err,
                    };
                    if (copied) |bytes| {
                        errdefer allocator.free(bytes);
                        const second = if (ordinary and primary) try allocator.dupe(u8, bytes) else null;
                        errdefer if (second) |extra| allocator.free(extra);
                        try terminal.consumeConsequence(id);
                        if (ordinary) {
                            if (result.clipboard) |previous| allocator.free(previous.bytes);
                            result.clipboard = .{ .bytes = bytes, .ticket = ticket };
                        }
                        if (primary) {
                            if (result.primary) |previous| allocator.free(previous.bytes);
                            result.primary = .{ .bytes = second orelse bytes, .ticket = ticket };
                        }
                        continue;
                    }
                },
                .packet => {
                    // The host has not granted MIME clipboard access.
                    // Refusal is a protocol effect, not an OS clipboard call.
                    terminal.declineKittyClipboard(id) catch |failure| {
                        result.worked = previously_worked;
                        try result.waitForClipboard(failure);
                        return result;
                    };
                    continue;
                },
            },
            .pointer_shape => |request| if (request.payload.len != 0 and request.payload[0] == '?') {
                try terminal.replyPointerShape(id, "default");
                continue;
            },
            .color_preference_query => {
                terminal.replyColorPreference(id, preference) catch |failure| switch (failure) {
                    error.ReplyLimit => {
                        // The exact query remains at the head. Wait for PTY
                        // write progress rather than fabricating a reply or
                        // stopping canonical service.
                        result.worked = previously_worked;
                        return result;
                    },
                    else => return failure,
                };
                continue;
            },
            .container => |request| switch (request.request) {
                .report_screen_cells => {
                    const view = terminal.semanticView(0);
                    try terminal.replyContainer(id, .{ .screen_cells = .{ .rows = view.rows, .cols = view.cols } });
                    continue;
                },
                .report_state, .report_position, .report_icon_title => {
                    try terminal.declineContainerQuery(id);
                    continue;
                },
                else => {},
            },
            .bell => result.attention = true,
            .program_status => |request| {
                if (request.reset_generation == current_reset) {
                    const changed = statuses.apply(request.action) catch {
                        result.worked = previously_worked;
                        result.status_blocked = true;
                        return result;
                    };
                    result.status_changed = result.status_changed or changed;
                }
            },
            .notification => |request| if (request.kind != .message) {
                result.attention = true;
            },
            else => {},
        }
        try terminal.consumeConsequence(id);
    }
    return result;
}

test "real host OSC7501 consumes and publishes status instead of an inert VT event" {
    const allocator = std.testing.allocator;
    var terminal = try vt.Terminal.init(allocator, 2, 8);
    defer terminal.deinit();
    var statuses = host_status.Index.init(std.testing.allocator);
    defer statuses.deinit();
    terminal.setProgramStatusConsumer(true);
    try std.testing.expect((try terminal.feed("\x1b]7501;state=working:id=sync:progress=40\x1b\\")).stateChanged());
    var first = try drain(&terminal, allocator, .dark, &statuses);
    defer first.deinit(allocator);
    try std.testing.expect(first.worked and first.status_changed);
    try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
    try std.testing.expect(statuses.summary().state.? == .working);
    try std.testing.expectEqual(@as(?u8, 40), statuses.summary().progress);
    try std.testing.expectEqualStrings("", terminal.replyBytes());

    try std.testing.expect((try terminal.feed("\x1b]7501;state=blocked:kind=auth:id=sync\x1b\\")).stateChanged());
    var blocked = try drain(&terminal, allocator, .dark, &statuses);
    defer blocked.deinit(allocator);
    try std.testing.expect(blocked.status_changed);
    try std.testing.expect(statuses.summary().kind.? == .auth);

    try std.testing.expect((try terminal.feed("\x1b]7501;?\x07")).stateChanged());
    try std.testing.expectEqualStrings(
        "\x1b]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\x07",
        terminal.replyBytes(),
    );
    try terminal.consumeReplyBytes(terminal.replyBytes().len);

    try std.testing.expect((try terminal.feed("\x1b]7501;state=done:id=sync\x1b\\")).stateChanged());
    var done = try drain(&terminal, allocator, .dark, &statuses);
    defer done.deinit(allocator);
    try std.testing.expect(done.status_changed);
    try std.testing.expect(statuses.summary().state.? == .done);
    try std.testing.expect(statuses.seenByUser());
    try std.testing.expect(statuses.summary().state == null);
    try std.testing.expect((try terminal.feed("\x1b]7501;state=working:id=other\x1b\\")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1bc")).stateChanged());
    var reset = try drain(&terminal, allocator, .dark, &statuses);
    defer reset.deinit(allocator);
    try std.testing.expect(statuses.summary().state == null);
    try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
    try std.testing.expect(!statuses.syncReset(terminal.resetSequence()));
}

test "terminal consequences own latest clipboard, attention and typed reply FIFO" {
    var statuses = host_status.Index.init(std.testing.allocator);
    defer statuses.deinit();
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var broker = clipboard_broker.Broker.init(threaded.io());
    defer broker.deinit();
    var terminal: vt.Terminal = undefined;
    try vt.Terminal.initWithHistoryInto(&terminal, allocator, 4, 20, 8);
    defer terminal.deinit();
    try std.testing.expect((try terminal.feed("\x1b]52;c;T25l\x07\x1b]52;c;VHdv\x07\x1b]52;c;?\x07\x1b]22;?\x07\x1b[?996n\x1b[19t\x1b[11t\x1b[13t\x1b[20t\x1b[5t\x1b]9;message\x07\x07")).stateChanged());
    var result = try drainSelected(&terminal, allocator, .dark, &statuses, &broker, 0, null);
    defer result.deinit(allocator);
    try std.testing.expect(result.worked);
    try std.testing.expect(result.attention);
    try std.testing.expectEqualStrings("Two", result.clipboard.?.bytes);
    try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
    try std.testing.expectEqualStrings("\x1b]52;c;\x1b\\\x1b]22;default\x1b\\\x1b[?997;1n\x1b[9;4;20t", terminal.replyBytes());
    var idle = try drainSelected(&terminal, allocator, .light, &statuses, &broker, 0, null);
    defer idle.deinit(allocator);
    try std.testing.expect(!idle.worked);
    try std.testing.expectEqual(@as(?ClipboardSet, null), idle.clipboard);
}

test "unselected OSC 52 writes consume without allocating a host payload" {
    const allocator = std.testing.allocator;
    var terminal = try vt.Terminal.init(allocator, 3, 8);
    defer terminal.deinit();
    var statuses = host_status.Index.init(allocator);
    defer statuses.deinit();
    try std.testing.expect((try terminal.feed("\x1b]52;c;T25l\x07\x1b]52;p;VHdv\x07\x1b]52;c;?\x07")).stateChanged());
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var refused = try drain(&terminal, failing.allocator(), .dark, &statuses);
    defer refused.deinit(failing.allocator());
    try std.testing.expect(refused.worked and refused.clipboard == null and refused.primary == null);
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
    try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
    try std.testing.expectEqualStrings("\x1b]52;c;\x1b\\", terminal.replyBytes());
}

test "OSC 52 focused writes retain exact input and coalesce independently of clipboard reads" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var broker = clipboard_broker.Broker.initFocusedWrites(threaded.io());
    defer broker.deinit();
    var statuses = host_status.Index.init(allocator);
    defer statuses.deinit();
    var terminal = try vt.Terminal.init(allocator, 3, 8);
    defer terminal.deinit();
    const owner = terminal.observation().occurrenceIdentity();
    broker.setFocus(owner, 0);
    const both = "\x1b]52;cp;T25l\x07";
    try std.testing.expect((try terminal.feed(both)).stateChanged());
    var denied = try drainSelected(&terminal, allocator, .dark, &statuses, &broker, 1, null);
    defer denied.deinit(allocator);
    try std.testing.expect(denied.clipboard == null and denied.primary == null);
    try std.testing.expectEqual(0, terminal.consequenceCount());

    broker.setWriteTicket(7);
    try std.testing.expect((try terminal.feed(both ++ "\x1b]52;s;VHdv\x07\x1b]52;q07;T25l\x07\x1b]52;c;?\x07")).stateChanged());
    var sets = try drainSelected(&terminal, allocator, .dark, &statuses, &broker, 2, null);
    defer sets.deinit(allocator);
    try std.testing.expectEqualStrings("Two", sets.clipboard.?.bytes);
    try std.testing.expectEqualStrings("One", sets.primary.?.bytes);
    try std.testing.expectEqual(7, sets.primary.?.ticket.?);
    try std.testing.expectEqual(sets.primary.?.ticket, sets.clipboard.?.ticket);
    try std.testing.expectEqualStrings("\x1b]52;c;\x1b\\", terminal.replyBytes());
    try std.testing.expect(broker.prompt(2) == null);

    broker.setFocus(null, 3);
    broker.setFocus(owner, 4);
    try std.testing.expectEqual(0, broker.writeTicket(owner).?);
    broker.setWriteTicket(8);
    try std.testing.expectEqual(0, broker.writeTicket(owner +% 1).?);
    try std.testing.expect((try terminal.feed("\x1b]52;;\x07")).stateChanged());
    var clear = try drainSelected(&terminal, allocator, .dark, &statuses, &broker, 5, null);
    defer clear.deinit(allocator);
    try std.testing.expectEqualStrings("", clear.clipboard.?.bytes);
    try std.testing.expect(clear.primary == null);
    try std.testing.expect(broker.supersede(.clipboard));
    try std.testing.expectEqual(0, broker.writeTicket(owner).?);
}

test "terminal consequences decline container geometry and window mutation without changing VT" {
    var statuses = host_status.Index.init(std.testing.allocator);
    defer statuses.deinit();
    const allocator = std.testing.allocator;
    var terminal: vt.Terminal = undefined;
    try vt.Terminal.initWithHistoryInto(&terminal, allocator, 4, 20, 8);
    defer terminal.deinit();
    try terminal.setCellPixelSize(8, 16);

    const cases = [_]struct { sequence: []const u8, request: vt.Terminal.ContainerRequest }{
        .{ .sequence = "\x1b[1t", .request = .deiconify },
        .{ .sequence = "\x1b[2t", .request = .iconify },
        .{ .sequence = "\x1b[3;10;20t", .request = .{ .move = .{ .x = 10, .y = 20 } } },
        .{ .sequence = "\x1b[4;80;160t", .request = .{ .resize_pixels = .{ .height = 80, .width = 160 } } },
        .{ .sequence = "\x1b[5t", .request = .raise },
        .{ .sequence = "\x1b[6t", .request = .lower },
        .{ .sequence = "\x1b[8;12;34t", .request = .{ .resize_cells = .{ .rows = 12, .cols = 34 } } },
        .{ .sequence = "\x1b[12*|", .request = .{ .resize_rows = 12 } },
        .{ .sequence = "\x1b[132$|", .request = .{ .resize_columns = .columns_132 } },
    };
    for (cases) |case| {
        try std.testing.expect((try terminal.feed(case.sequence)).stateChanged());
        const pending = terminal.consequenceHead().?.container;
        try std.testing.expectEqualDeep(case.request, pending.request);
        try std.testing.expectEqual(@as(u16, 1), terminal.consequenceCount());

        var applied = try drain(&terminal, allocator, .dark, &statuses);
        defer applied.deinit(allocator);
        try std.testing.expect(applied.worked);
        try std.testing.expect(!applied.attention);
        try std.testing.expect(applied.clipboard == null);
        try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
        try std.testing.expectEqualStrings("", terminal.replyBytes());
        const view = terminal.semanticView(0);
        try std.testing.expectEqual(@as(u16, 4), view.rows);
        try std.testing.expectEqual(@as(u16, 20), view.cols);
        const pixels = terminal.cellPixelSize().?;
        try std.testing.expectEqual(@as(u32, 8), pixels.width);
        try std.testing.expectEqual(@as(u32, 16), pixels.height);
    }
}

test "terminal consequences only request attention for focus and attention notifications" {
    var statuses = host_status.Index.init(std.testing.allocator);
    defer statuses.deinit();
    const allocator = std.testing.allocator;
    var terminal: vt.Terminal = undefined;
    try vt.Terminal.initWithHistoryInto(&terminal, allocator, 4, 20, 8);
    defer terminal.deinit();

    const cases = [_]struct { sequence: []const u8, kind: vt.Terminal.NotificationKind, attention: bool }{
        .{ .sequence = "\x1b]9;message\x07", .kind = .message, .attention = false },
        .{ .sequence = "\x1b]99;i=one:d=0;body\x1b\\", .kind = .message, .attention = false },
        .{ .sequence = "\x1b]777;notify;title;body\x07", .kind = .message, .attention = false },
        .{ .sequence = "\x1b]1337;Notification=rich body\x07", .kind = .message, .attention = false },
        .{ .sequence = "\x1b]1337;StealFocus\x07", .kind = .steal_focus, .attention = true },
        .{ .sequence = "\x1b]1337;RequestAttention=fireworks\x07", .kind = .request_attention, .attention = true },
    };
    for (cases) |case| {
        try std.testing.expect((try terminal.feed(case.sequence)).stateChanged());
        try std.testing.expectEqual(@as(u16, 1), terminal.consequenceCount());
        const before = terminal.consequenceHead().?.notification;
        try std.testing.expectEqual(case.kind, before.kind);
        var applied = try drain(&terminal, allocator, .dark, &statuses);
        defer applied.deinit(allocator);
        try std.testing.expect(applied.worked);
        try std.testing.expectEqual(case.attention, applied.attention);
        try std.testing.expect(applied.clipboard == null);
        try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
        try std.testing.expectEqualStrings("", terminal.replyBytes());
    }
}

test "terminal consequence replies pass through PTY before subsequent input" {
    var statuses = host_status.Index.init(std.testing.allocator);
    defer statuses.deinit();
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const pty_vt_state = try allocator.create(pty_vt.PtyVt);
    defer allocator.destroy(pty_vt_state);
    try pty_vt_state.initInto(allocator, std.testing.environ, .{
        .shell = "/bin/sh",
        .command = "stty raw -echo; printf '\\033]52;c;?\\007\\033]22;?\\007\\033[?996n\\033[19t\\033]0;WAITING\\007'; actual=$(dd bs=1 count=45 2>/dev/null | od -An -v -tx1 | tr -d ' \\n'); if [ \"$actual\" = '1b5d35323b633b1b5c1b5d32323b64656661756c741b5c1b5b3f3939373b316e1b5b393b343b3230744c415445' ]; then printf '\\033]0;REPLIED\\007'; else printf '\\033]0;WRONG\\007'; fi; sleep 2",
        .rows = 4,
        .columns = 20,
        .history_rows = 8,
    }, .{ .width = 8, .height = 16 });
    defer pty_vt_state.deinit();
    var success = false;
    var sent_later_input = false;
    for (0..5000) |_| {
        const now: u64 = @intCast(std.Io.Clock.awake.now(threaded.io()).toNanoseconds());
        const result = try pty_vt_state.service(true, true, now);
        var desktop = try drain(&pty_vt_state.terminal, allocator, .dark, &statuses);
        desktop.deinit(allocator);
        if (pty_vt_state.terminal.title()) |title| {
            if (std.mem.eql(u8, title, "WAITING") and !sent_later_input) {
                try pty_vt_state.input(.{ .bytes = "LATE" });
                sent_later_input = true;
            }
            if (std.mem.eql(u8, title, "REPLIED")) {
                success = true;
                break;
            }
            if (std.mem.eql(u8, title, "WRONG")) return error.WrongReply;
        }
        if (result.stream_closed and result.child_exit != null) break;
        try std.Io.sleep(threaded.io(), .fromMilliseconds(1), .awake);
    }
    try std.testing.expect(success);
    try std.testing.expect(sent_later_input);
    try std.testing.expectEqual(@as(u16, 0), pty_vt_state.terminal.consequenceCount());
}

test "clipboard allocation pressure retains the exact FIFO head until successful direct retry" {
    var statuses = host_status.Index.init(std.testing.allocator);
    defer statuses.deinit();
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var broker = clipboard_broker.Broker.init(threaded.io());
    defer broker.deinit();
    var terminal: vt.Terminal = undefined;
    try vt.Terminal.initWithHistoryInto(&terminal, allocator, 4, 20, 8);
    defer terminal.deinit();
    try std.testing.expect((try terminal.feed("\x1b]52;c;T25l\x07")).stateChanged());
    const original = terminal.consequenceHead().?.id();
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, drainSelected(&terminal, failing.allocator(), .dark, &statuses, &broker, 0, null));
    try std.testing.expectEqual(original, terminal.consequenceHead().?.id());
    var recovered = try drainSelected(&terminal, allocator, .dark, &statuses, &broker, 0, null);
    defer recovered.deinit(allocator);
    try std.testing.expectEqualStrings("One", recovered.clipboard.?.bytes);
    try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
}

test "host OSC7501 per-pane index remains compact with sparse text storage" {
    try std.testing.expect(@sizeOf(host_status.Index) <= 16 * 1024);
    try std.testing.expect(@sizeOf(host_status.Summary) <= 64);
    try std.testing.expectEqual(@as(usize, 64), host_status.max_records);
}

test "host status snapshot includes only validated app name for toast" {
    var index = host_status.Index.init(std.testing.allocator);
    defer index.deinit();
    const parse = vt.Terminal.ProgramStatus.parse;
    try std.testing.expect(try index.apply(parse("state=working:id=compile:app=zig:progress=32").?));
    const current = index.summary();
    try std.testing.expectEqualStrings("zig", current.appText());
    try std.testing.expectEqual(@as(?u8, 32), current.progress);
    try std.testing.expect(try index.apply(parse("state=working:id=compile:app=cargo:progress=32").?));
    try std.testing.expectEqualStrings("cargo", index.summary().appText());
    try std.testing.expect(@sizeOf(host_status.Index) <= 16 * 1024);
    try std.testing.expect(@sizeOf(host_status.Summary) <= 64);
}

test "host OSC7501 index preserves most urgent program, ties and count" {
    var index = host_status.Index.init(std.testing.allocator);
    defer index.deinit();
    const parse = vt.Terminal.ProgramStatus.parse;
    try std.testing.expect(try index.apply(parse("state=working:id=compile:progress=40").?));
    try std.testing.expect(try index.apply(parse("state=blocked:kind=permission:id=install").?));
    try std.testing.expect(index.summary().state.? == .blocked);
    try std.testing.expect(index.summary().kind.? == .permission);
    try std.testing.expectEqual(@as(u8, 1), index.summary().count);
    try std.testing.expect(try index.apply(parse("state=blocked:kind=question:id=download").?));
    try std.testing.expect(index.summary().kind.? == .question);
    try std.testing.expectEqual(@as(u8, 2), index.summary().count);
    try std.testing.expect(try index.apply(parse("state=done:id=compile").?));
    try std.testing.expect(index.summary().state.? == .blocked);
    try std.testing.expect(!(try index.apply(parse("state=blocked:kind=question:id=download").?)));
    try std.testing.expect(index.summary().state.? == .blocked);
    try std.testing.expectEqual(@as(u8, 2), index.summary().count);
    try std.testing.expectEqual(@as(usize, 3), index.len);
}

test "host OSC7501 clear only exact ID descendants and retains neighboring records" {
    var index = host_status.Index.init(std.testing.allocator);
    defer index.deinit();
    const parse = vt.Terminal.ProgramStatus.parse;
    for ([_][]const u8{
        "state=working:id=sync",
        "state=blocked:id=sync/setup:kind=auth",
        "state=done:id=sync/setup/key",
        "state=error:id=synchronize",
        "state=idle:id=other",
    }) |body| try std.testing.expect(try index.apply(parse(body).?));
    try std.testing.expectEqual(@as(usize, 5), index.len);
    try std.testing.expect(try index.apply(parse("state=clear:id=sync/setup").?));
    try std.testing.expectEqual(@as(usize, 3), index.len);
    try std.testing.expect(try index.apply(parse("state=clear:id=sync").?));
    try std.testing.expectEqual(@as(usize, 2), index.len);
    try std.testing.expect(index.summary().state.? == .@"error");
    try std.testing.expect(!(try index.apply(parse("state=clear:id=sync").?)));
    try std.testing.expect(try index.apply(parse("state=clear").?));
    try std.testing.expectEqual(@as(usize, 0), index.len);
    try std.testing.expect(index.summary().state == null);
}

test "host OSC7501 process exit, user-seen and reset lifetimes are independent" {
    var index = host_status.Index.init(std.testing.allocator);
    defer index.deinit();
    const parse = vt.Terminal.ProgramStatus.parse;
    try std.testing.expect(!index.syncReset(1));
    try std.testing.expect(try index.apply(parse("state=working:id=active:progress=25").?));
    try std.testing.expect(try index.apply(parse("state=blocked:id=waiting:kind=question").?));
    try std.testing.expect(try index.apply(parse("state=done:id=finished").?));
    try std.testing.expect(try index.apply(parse("state=error:id=failed").?));
    try std.testing.expect(index.processExited());
    try std.testing.expectEqual(@as(usize, 2), index.len);
    try std.testing.expect(index.summary().state.? == .@"error");
    try std.testing.expect(index.seenByUser());
    try std.testing.expect(index.summary().state == null);
    try std.testing.expect(try index.apply(parse("state=working:id=new").?));
    try std.testing.expect(index.syncReset(2));
    try std.testing.expect(!index.syncReset(2));
    try std.testing.expectEqual(@as(usize, 0), index.len);
}

test "host OSC7501 fixed index evicts least recently reported records" {
    var index = host_status.Index.init(std.testing.allocator);
    defer index.deinit();
    for (0..host_status.max_records) |i| {
        var buffer: [70]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "state=working:id=job{d}", .{i});
        try std.testing.expect(try index.apply(vt.Terminal.ProgramStatus.parse(text).?));
    }
    try std.testing.expectEqual(host_status.max_records, index.len);
    // Re-report unchanged job0, refreshing its eviction recency only.
    try std.testing.expect(!(try index.apply(vt.Terminal.ProgramStatus.parse("state=working:id=job0").?)));
    try std.testing.expect(try index.apply(vt.Terminal.ProgramStatus.parse("state=blocked:id=new:kind=auth").?));
    try std.testing.expectEqual(host_status.max_records, index.len);
    try std.testing.expect(!(try index.apply(vt.Terminal.ProgramStatus.parse("state=clear:id=job1").?)));
    try std.testing.expect(try index.apply(vt.Terminal.ProgramStatus.parse("state=clear:id=job0").?));
    try std.testing.expectEqual(host_status.max_records - 1, index.len);
}

test "Rex retains at least 64 independent records and refreshes eviction recency" {
    var index = host_status.Index.init(std.testing.allocator);
    defer index.deinit();
    const parse = vt.Terminal.ProgramStatus.parse;
    for (0..64) |i| {
        var buffer: [64]u8 = undefined;
        const body = try std.fmt.bufPrint(&buffer, "state=working:id=job{d}", .{i});
        try std.testing.expect(try index.apply(parse(body).?));
    }
    try std.testing.expectEqual(@as(usize, 64), index.len);
    try std.testing.expectEqual(@as(u8, 64), index.summary().count);
    try std.testing.expect(!(try index.apply(parse("state=working:id=job0").?)));
    try std.testing.expect(try index.apply(parse("state=working:id=job64").?));
    try std.testing.expectEqual(@as(usize, 64), index.len);
    try std.testing.expect(!(try index.apply(parse("state=clear:id=job1").?)));
    try std.testing.expect(try index.apply(parse("state=clear:id=job0").?));
    try std.testing.expect(try index.apply(parse("state=clear:id=job63").?));
}

test "Rex app replacement and nearest ancestor inheritance are live" {
    var index = host_status.Index.init(std.testing.allocator);
    defer index.deinit();
    const parse = vt.Terminal.ProgramStatus.parse;
    try std.testing.expect(try index.apply(parse("state=blocked:id=build/test/child:app=local:kind=permission:progress=42").?));
    try std.testing.expectEqualStrings("local", index.summary().appText());
    try std.testing.expect(try index.apply(parse("state=blocked:id=build/test/child:kind=permission:progress=42").?));
    try std.testing.expectEqualStrings("", index.summary().appText());
    try std.testing.expect(try index.apply(parse("state=idle:app=root").?));
    try std.testing.expectEqualStrings("root", index.summary().appText());
    try std.testing.expect(try index.apply(parse("state=idle:id=build:app=build").?));
    try std.testing.expectEqualStrings("build", index.summary().appText());
    try std.testing.expect(try index.apply(parse("state=idle:id=build/test:app=nearest").?));
    try std.testing.expectEqualStrings("nearest", index.summary().appText());
    try std.testing.expect(try index.apply(parse("state=idle:id=build/test").?));
    try std.testing.expectEqualStrings("build", index.summary().appText());
    try std.testing.expect(try index.apply(parse("state=idle:id=build:app=other").?));
    try std.testing.expectEqualStrings("other", index.summary().appText());
    try std.testing.expect(try index.apply(parse("state=blocked:id=build/test/child:app=override").?));
    try std.testing.expectEqualStrings("override", index.summary().appText());
    try std.testing.expect(index.summary().kind == null and index.summary().progress == null);
    try std.testing.expect(try index.apply(parse("state=blocked:id=build/test/child:app=invalid/name").?));
    try std.testing.expectEqualStrings("other", index.summary().appText());
}

test "Rex fragmented rejected reports preserve the real host index and reply lane" {
    const allocator = std.testing.allocator;
    const segment = "abcdefghijklmnopqrstuvwxyz123456";
    const id = segment ++ "/" ++ segment ++ "/" ++ segment ++ "/abcdefghijklmnopqrstuvwxyz123";
    comptime std.debug.assert(id.len == 128);
    for ([_][]const u8{ "\x07", "\x1b\\" }) |term| {
        const invalid_bodies = [_][]const u8{
            "state=clear:id=" ++ id ++ "4",
            "state=clear:title=AA==:title=QQ==",
            "state=done:id=" ++ id ++ ":msg=////:msg=QQ==",
        };
        for (invalid_bodies) |body| {
            var wire_buffer: [512]u8 = undefined;
            const wire = try std.fmt.bufPrint(&wire_buffer, "\x1b]7501;{s}{s}", .{ body, term });
            for (0..wire.len + 1) |split| {
                var terminal = try vt.Terminal.init(allocator, 2, 8);
                defer terminal.deinit();
                var index = host_status.Index.init(std.testing.allocator);
                defer index.deinit();
                terminal.setProgramStatusConsumer(true);
                const seed = "\x1b]7501;state=working:app=root\x07" ++
                    "\x1b]7501;state=blocked:id=" ++ id ++ ":kind=auth\x1b\\";
                try std.testing.expect((try terminal.feed(seed)).stateChanged());
                var initial = try drain(&terminal, allocator, .dark, &index);
                defer initial.deinit(allocator);
                const before = index.summary();
                try std.testing.expectEqual(@as(usize, 2), index.len);
                try std.testing.expectEqualStrings("root", before.appText());
                try std.testing.expect(before.state.? == .blocked and before.kind.? == .auth);
                const identity = terminal.semanticSequence();
                try std.testing.expect(!(try terminal.feed(wire[0..split])).stateChanged());
                try std.testing.expect(!(try terminal.feed(wire[split..])).stateChanged());
                var rejected = try drain(&terminal, allocator, .dark, &index);
                defer rejected.deinit(allocator);
                try std.testing.expect(!rejected.worked and !rejected.status_changed);
                try std.testing.expectEqual(@as(usize, 2), index.len);
                try std.testing.expectEqualDeep(before, index.summary());
                try std.testing.expectEqual(identity, terminal.semanticSequence());
                try std.testing.expectEqualStrings("", terminal.replyBytes());
                try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
            }
        }
    }
}

test "Rex prompt ordering preserves fresh reports and cannot be hidden by later shell marks" {
    const allocator = std.testing.allocator;
    const seed = "\x1b]7501;state=working:id=old\x07" ++
        "\x1b]7501;state=blocked:id=waiting\x07" ++
        "\x1b]7501;state=done:id=done\x07" ++
        "\x1b]7501;state=error:id=failed\x07";
    const wire = "\x1b]133;A\x07\x1b]133;B\x07" ++
        "\x1b]7501;state=blocked:id=new:kind=auth\x1b\\\x1b]133;C\x07";
    for (0..wire.len + 1) |split| {
        var terminal = try vt.Terminal.init(allocator, 2, 8);
        defer terminal.deinit();
        var index = host_status.Index.init(std.testing.allocator);
        defer index.deinit();
        terminal.setProgramStatusConsumer(true);
        try std.testing.expect((try terminal.feed(seed)).stateChanged());
        var initial = try drain(&terminal, allocator, .dark, &index);
        defer initial.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 4), index.len);
        for ([_][]const u8{ wire[0..split], wire[split..] }) |part| {
            const fed = try terminal.feed(part);
            std.debug.assert(!fed.titleChanged());
            var applied = try drain(&terminal, allocator, .dark, &index);
            defer applied.deinit(allocator);
        }
        try std.testing.expectEqual(@as(usize, 3), index.len);
        try std.testing.expectEqual(@as(?vt.Terminal.ProgramStatus.Kind, .auth), index.summary().kind);
        try std.testing.expectEqual(@as(u8, 'C'), terminal.shellMark().kind);
        try std.testing.expect(!(try index.apply(vt.Terminal.ProgramStatus.parse("state=clear:id=old").?)));
        try std.testing.expect(!(try index.apply(vt.Terminal.ProgramStatus.parse("state=clear:id=waiting").?)));
        try std.testing.expect(try index.apply(vt.Terminal.ProgramStatus.parse("state=clear:id=new").?));
        try std.testing.expect(try index.apply(vt.Terminal.ProgramStatus.parse("state=clear:id=done").?));
        try std.testing.expect(try index.apply(vt.Terminal.ProgramStatus.parse("state=clear:id=failed").?));
        try std.testing.expectEqual(@as(usize, 0), index.len);
    }
}

test "Rex host text allocation failure retains the exact FIFO head for retry" {
    const allocator = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(allocator, .{});
    var index = host_status.Index.init(failing.allocator());
    defer index.deinit();
    var terminal = try vt.Terminal.init(allocator, 2, 8);
    defer terminal.deinit();
    terminal.setProgramStatusConsumer(true);
    try std.testing.expect((try terminal.feed("\x1b]7501;state=working:id=job:title=T2xk\x07")).stateChanged());
    var initial = try drain(&terminal, allocator, .dark, &index);
    defer initial.deinit(allocator);
    const before = index.summary();
    try std.testing.expect((try terminal.feed("\x1b]7501;state=done:id=job:msg=TmV3\x07")).stateChanged());
    const id = terminal.consequenceHead().?.id();
    failing.fail_index = failing.alloc_index;
    var blocked = try drain(&terminal, allocator, .dark, &index);
    defer blocked.deinit(allocator);
    try std.testing.expect(blocked.status_blocked and !blocked.worked and !blocked.status_changed);
    try std.testing.expectEqualDeep(before, index.summary());
    try std.testing.expectEqual(id, terminal.consequenceHead().?.id());
    try std.testing.expectEqualStrings("", terminal.replyBytes());
    failing.fail_index = std.math.maxInt(usize);
    var retried = try drain(&terminal, allocator, .dark, &index);
    defer retried.deinit(allocator);
    try std.testing.expect(retried.status_changed and retried.worked and !retried.status_blocked);
    try std.testing.expect(index.summary().state.? == .done);
    try std.testing.expect(terminal.consequenceHead() == null);
}

test "Rex reset generation and bank changes preserve only the appropriate records" {
    const allocator = std.testing.allocator;
    var index = host_status.Index.init(allocator);
    defer index.deinit();
    var terminal = try vt.Terminal.init(allocator, 2, 8);
    defer terminal.deinit();
    terminal.setProgramStatusConsumer(true);
    try std.testing.expect((try terminal.feed("\x1b]7501;state=working:id=old:title=T2xk\x07")).stateChanged());
    var initial = try drain(&terminal, allocator, .dark, &index);
    defer initial.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), index.len);
    try std.testing.expect((try terminal.feed("\x1b[?1049h\x1b[!p\x1b[?1049l")).stateChanged());
    var unchanged = try drain(&terminal, allocator, .dark, &index);
    defer unchanged.deinit(allocator);
    try std.testing.expect(!unchanged.status_changed);
    try std.testing.expectEqual(@as(usize, 1), index.len);
    try std.testing.expect((try terminal.feed("\x1b]133;A\x07\x1b]7501;state=error:id=stale\x07\x1bc\x1b]7501;state=working:id=fresh:msg=TmV3\x07")).stateChanged());
    var reset = try drain(&terminal, allocator, .dark, &index);
    defer reset.deinit(allocator);
    try std.testing.expect(reset.status_changed);
    try std.testing.expectEqual(@as(usize, 1), index.len);
    try std.testing.expect(index.summary().state.? == .working);
    try std.testing.expect(!(try index.apply(vt.Terminal.ProgramStatus.parse("state=clear:id=old").?)));
    try std.testing.expect(!(try index.apply(vt.Terminal.ProgramStatus.parse("state=clear:id=stale").?)));
    try std.testing.expect(try index.apply(vt.Terminal.ProgramStatus.parse("state=clear:id=fresh").?));
    try std.testing.expectEqual(@as(usize, 0), index.len);
}

test "Rex blocked host allocation preserves earlier clipboard attention and report results" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var broker = clipboard_broker.Broker.init(threaded.io());
    defer broker.deinit();
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    var index = host_status.Index.init(failing.allocator());
    defer index.deinit();
    var terminal = try vt.Terminal.init(allocator, 2, 8);
    defer terminal.deinit();
    terminal.setProgramStatusConsumer(true);
    try std.testing.expect((try terminal.feed("\x1b]52;c;T25l\x07\x07" ++
        "\x1b]7501;state=working:id=first\x07" ++
        "\x1b]7501;state=done:id=second:msg=TmV3\x07" ++
        "\x1b]7501;state=clear:id=first\x07")).stateChanged());
    var blocked = try drainSelected(&terminal, allocator, .dark, &index, &broker, 0, null);
    defer blocked.deinit(allocator);
    try std.testing.expect(blocked.status_blocked and blocked.worked and blocked.status_changed and blocked.attention);
    try std.testing.expectEqualStrings("One", blocked.clipboard.?.bytes);
    try std.testing.expectEqual(@as(usize, 1), index.len);
    try std.testing.expectEqualStrings("second", terminal.consequenceHead().?.program_status.action.report.id);
    try std.testing.expectEqual(@as(u16, 2), terminal.consequenceCount());
    failing.fail_index = std.math.maxInt(usize);
    var retried = try drainSelected(&terminal, allocator, .dark, &index, &broker, 0, null);
    defer retried.deinit(allocator);
    try std.testing.expect(retried.status_changed and !retried.status_blocked and !retried.attention and retried.clipboard == null);
    try std.testing.expectEqual(@as(usize, 1), index.len);
    try std.testing.expect(index.summary().state.? == .done);
    try std.testing.expect(terminal.consequenceHead() == null);
    try std.testing.expectEqualStrings("", terminal.replyBytes());
}

test "color preference host query retains exact identity under reply saturation" {
    const allocator = std.testing.allocator;
    var terminal = try vt.Terminal.init(allocator, 2, 8);
    defer terminal.deinit();
    var statuses = host_status.Index.init(allocator);
    defer statuses.deinit();
    for (0..16384) |_| try std.testing.expect((try terminal.feed("\x1b[5n")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?996n")).stateChanged());
    const id = terminal.consequenceHead().?.id();
    const revision = terminal.semanticSequence();
    var blocked = try drain(&terminal, allocator, .light, &statuses);
    defer blocked.deinit(allocator);
    try std.testing.expect(!blocked.worked);
    try std.testing.expectEqual(id, terminal.consequenceHead().?.id());
    try std.testing.expectEqual(revision, terminal.semanticSequence());
    try std.testing.expectEqual(@as(usize, 65536), terminal.replyBytes().len);
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    var recovered = try drain(&terminal, allocator, .light, &statuses);
    defer recovered.deinit(allocator);
    try std.testing.expect(recovered.worked);
    try std.testing.expect(terminal.consequenceHead() == null);
    try std.testing.expectEqualStrings("\x1b[?997;2n", terminal.replyBytes());
}

test "fallback MIME refusal retries without losing or replaying earlier host effects" {
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    var broker = clipboard_broker.Broker.init(threaded.io());
    defer broker.deinit();
    for ([_]bool{ false, true }) |full| {
        var failing = std.testing.FailingAllocator.init(a, .{});
        var terminal = try vt.Terminal.init(failing.allocator(), 3, 8);
        defer terminal.deinit();
        var statuses = host_status.Index.init(a);
        defer statuses.deinit();
        if (full) for (0..16384) |_| {
            try std.testing.expect((try terminal.feed("\x1b[5n")).stateChanged());
        };
        try std.testing.expect((try terminal.feed("\x1b]52;c;T25l\x07\x07\x1b]5522;type=write:id=x:name=!!!!\x07\x1b]5522;type=wdata\x07")).stateChanged());
        failing.fail_index = failing.alloc_index;
        failing.resize_fail_index = failing.resize_index;
        var blocked = try drainSelected(&terminal, a, .dark, &statuses, &broker, 0, null);
        defer blocked.deinit(a);
        try std.testing.expect(blocked.worked and blocked.attention and blocked.clipboard_waiting);
        try std.testing.expectEqual(!full, blocked.status_blocked);
        try std.testing.expectEqualStrings("One", blocked.clipboard.?.bytes);
        try std.testing.expectEqual(@as(u16, 2), terminal.consequenceCount());
        const head = terminal.consequenceHead().?.id();
        const revision = terminal.semanticSequence();
        var idle = try drainSelected(&terminal, a, .dark, &statuses, &broker, 0, null);
        defer idle.deinit(a);
        try std.testing.expect(!idle.worked and !idle.attention and idle.clipboard == null and idle.clipboard_waiting);
        try std.testing.expectEqual(!full, idle.status_blocked);
        try std.testing.expectEqual(head, terminal.consequenceHead().?.id());
        try std.testing.expectEqual(revision, terminal.semanticSequence());
        try std.testing.expectEqual(@as(usize, if (full) 65536 else 0), terminal.replyBytes().len);
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        if (full) try terminal.consumeReplyBytes(65536);
        var done = try drainSelected(&terminal, a, .dark, &statuses, &broker, 0, null);
        defer done.deinit(a);
        try std.testing.expect(done.worked and !done.status_blocked and !done.clipboard_waiting);
        try std.testing.expect(!done.attention and done.clipboard == null and done.primary == null);
        try std.testing.expect(terminal.consequenceHead() == null);
        try std.testing.expectEqualStrings("\x1b]5522;type=write:status=EINVAL:id=x\x1b\\", terminal.replyBytes());
    }
}

test "unsupported MIME clipboard policy returns routed errors without granting host access" {
    var terminal = try vt.Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    var statuses = host_status.Index.init(std.testing.allocator);
    defer statuses.deinit();
    const packets =
        "\x1b]5522;type=read:id=a/b!+._-;dGV4dC9wbGFpbg==\x07" ++
        "\x1b]5522;type=read:id=list;Lg==\x1b\\" ++
        "\x1b]5522;type=read:id=bad;Q\x01Q==\x07" ++
        "\x1b]5522;type=write:id=bad-write:name=!!!!\x07" ++
        "\x1b]5522;type=write:id=write:pw=QQ==:name=QQ==\x1b\\" ++
        "\x1b]5522;type=wdata:mime=dGV4dC9wbGFpbg==;QQ==\x07" ++
        "\x1b]5522;type=walias:mime=dGV4dC9wbGFpbg==;dGV4dC9odG1s\x07" ++
        "\x1b]5522;type=wdata\x07";
    try std.testing.expect((try terminal.feed(packets)).stateChanged());
    var applied = try drain(&terminal, std.testing.allocator, .dark, &statuses);
    defer applied.deinit(std.testing.allocator);
    try std.testing.expect(applied.worked and applied.clipboard == null);
    try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
    try std.testing.expectEqualStrings(
        "\x1b]5522;type=read:status=EPERM:id=ab+._-\x1b\\" ++
            "\x1b]5522;type=read:status=EPERM:id=list\x1b\\" ++
            "\x1b]5522;type=write:status=EINVAL:id=bad-write\x1b\\" ++
            "\x1b]5522;type=write:status=EPERM:id=write\x1b\\",
        terminal.replyBytes(),
    );
}

test "selected clipboard broker drains ordinary consequences without replaying provider publication" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var broker = clipboard_broker.Broker.init(threaded.io());
    defer broker.deinit();
    var statuses = host_status.Index.init(allocator);
    defer statuses.deinit();
    var terminal = try vt.Terminal.init(allocator, 3, 8);
    defer terminal.deinit();
    broker.setFocus(terminal.observation().occurrenceIdentity(), 1);
    try std.testing.expect((try terminal.feed("\x1b]52;c;T25l\x07\x1b]5522;type=write:id=route\x07")).stateChanged());
    {
        var applied = try drainSelected(&terminal, allocator, .dark, &statuses, &broker, 1, null);
        defer applied.deinit(allocator);
        try std.testing.expect(applied.worked and applied.clipboard_waiting);
        try std.testing.expectEqualStrings("One", applied.clipboard.?.bytes);
    }
    const prompt = broker.prompt(1).?;
    {
        var idle = try drainSelected(&terminal, allocator, .dark, &statuses, &broker, 2, null);
        defer idle.deinit(allocator);
        try std.testing.expect(!idle.worked and idle.clipboard_waiting);
        try std.testing.expect(idle.clipboard == null);
        try std.testing.expectEqual(prompt.ticket.start, terminal.consequenceHead().?.id());
    }
    try std.testing.expect(broker.decide(prompt.ticket, .once, 3));
    {
        var accepted = try drainSelected(&terminal, allocator, .dark, &statuses, &broker, 3, null);
        defer accepted.deinit(allocator);
        try std.testing.expect(accepted.worked and !accepted.clipboard_waiting);
    }
    try std.testing.expect((try terminal.feed("\x1b]5522;type=wdata:mime=YQ==;QQ==\x07\x1b]52;c;VHdv\x07\x1b]5522;type=wdata\x07")).stateChanged());
    {
        var prepared = try drainSelected(&terminal, allocator, .dark, &statuses, &broker, 4, null);
        defer prepared.deinit(allocator);
        try std.testing.expect(prepared.worked and prepared.clipboard_waiting);
        try std.testing.expectEqualStrings("Two", prepared.clipboard.?.bytes);
    }
    var publication = broker.takePublication(prompt.ticket, 4).?;
    defer publication.data.deinit();
    try std.testing.expectEqualStrings("A", publication.data.view().get("a").?);
    try std.testing.expectEqualStrings("", terminal.replyBytes());
    try std.testing.expect(broker.recordOutcome(publication.completion, .DONE));
    {
        var acknowledged = try drainSelected(&terminal, allocator, .dark, &statuses, &broker, 5, null);
        defer acknowledged.deinit(allocator);
        try std.testing.expect(acknowledged.worked and !acknowledged.clipboard_waiting);
        try std.testing.expect(acknowledged.clipboard == null);
    }
    try std.testing.expectEqualStrings("\x1b]5522;type=write:status=DONE:id=route\x1b\\", terminal.replyBytes());
    try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
    try std.testing.expect(broker.takePublication(prompt.ticket, 5) == null);
}

test "selected clipboard broker refuses malformed replacement and retires the prior grant" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var broker = clipboard_broker.Broker.init(threaded.io());
    defer broker.deinit();
    var statuses = host_status.Index.init(allocator);
    defer statuses.deinit();
    var terminal = try vt.Terminal.init(allocator, 3, 8);
    defer terminal.deinit();
    broker.setFocus(terminal.observation().occurrenceIdentity(), 1);
    try std.testing.expect((try terminal.feed("\x1b]5522;type=write:id=old\x07")).stateChanged());
    {
        var pending = try drainSelected(&terminal, allocator, .dark, &statuses, &broker, 1, null);
        defer pending.deinit(allocator);
        try std.testing.expect(pending.clipboard_waiting);
    }
    const ticket = broker.prompt(1).?.ticket;
    try std.testing.expect(broker.decide(ticket, .once, 1));
    {
        var accepted = try drainSelected(&terminal, allocator, .dark, &statuses, &broker, 1, null);
        defer accepted.deinit(allocator);
        try std.testing.expect(accepted.worked);
    }
    try std.testing.expect((try terminal.feed("\x1b]5522;type=wdata:mime=YQ==;QQ==\x07\x1b]5522;type=write:id=bad:name=!!!!\x07\x1b]5522;type=wdata\x07")).stateChanged());
    {
        var refused = try drainSelected(&terminal, allocator, .dark, &statuses, &broker, 2, null);
        defer refused.deinit(allocator);
        try std.testing.expect(refused.worked and !refused.clipboard_waiting);
    }
    try std.testing.expectEqualStrings("\x1b]5522;type=write:status=EINVAL:id=bad\x1b\\", terminal.replyBytes());
    try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
    try std.testing.expect(broker.deadline() == null);
    try std.testing.expect(broker.takePublication(ticket, 2) == null);
}

test "selected inventory retries reply allocation without repeating provider access" {
    const allocator = std.testing.allocator;
    var failing = std.testing.FailingAllocator.init(allocator, .{});
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var broker = clipboard_broker.Broker.init(threaded.io());
    defer broker.deinit();
    var statuses = host_status.Index.init(allocator);
    defer statuses.deinit();
    var terminal = try vt.Terminal.init(failing.allocator(), 3, 8);
    defer terminal.deinit();
    broker.setFocus(terminal.observation().occurrenceIdentity(), 1);
    try std.testing.expect((try terminal.feed("\x1b]5522;type=read:id=meta;Lg==\x07")).stateChanged());
    {
        var pending = try drainSelected(&terminal, allocator, .dark, &statuses, &broker, 1, null);
        defer pending.deinit(allocator);
        try std.testing.expect(!pending.worked and pending.clipboard_waiting and !pending.status_blocked);
    }
    const notice = broker.noticeFor(terminal.observation().occurrenceIdentity()).?;
    try std.testing.expect(notice == .inventory);
    try std.testing.expect(broker.takeInventory(notice.inventory, 1));
    var inventory: clipboard_broker.Inventory = .{};
    try inventory.append("text/plain");
    try std.testing.expect(broker.recordInventory(notice.inventory, .{ .available = inventory }, 1));
    const sequence = terminal.semanticSequence();
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    {
        var blocked = try drainSelected(&terminal, allocator, .dark, &statuses, &broker, 2, null);
        defer blocked.deinit(allocator);
        try std.testing.expect(!blocked.worked and blocked.clipboard_waiting and blocked.status_blocked);
    }
    try std.testing.expectEqualStrings("", terminal.replyBytes());
    try std.testing.expectEqual(sequence, terminal.semanticSequence());
    try std.testing.expectEqual(notice.inventory.start, terminal.consequenceHead().?.id());
    try std.testing.expect(!broker.takeInventory(notice.inventory, 2));
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    {
        var applied = try drainSelected(&terminal, allocator, .dark, &statuses, &broker, 3, null);
        defer applied.deinit(allocator);
        try std.testing.expect(applied.worked and !applied.clipboard_waiting and !applied.status_blocked);
    }
    try std.testing.expectEqualStrings("\x1b]5522;type=read:status=OK:id=meta\x1b\\\x1b]5522;type=read:status=DATA:id=meta:mime=Lg==;dGV4dC9wbGFpbgo=\x1b\\\x1b]5522;type=read:status=DONE:id=meta\x1b\\", terminal.replyBytes());
    try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
}

test "maximum inventory survives blocked worker turns only while its exact selection remains authorized" {
    const allocator = std.testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    var inventory: clipboard_broker.Inventory = .{};
    var wire: [4096]u8 = undefined;
    for (0..256) |index| {
        const token = wire[index * 16 ..][0..16];
        try inventory.append(try std.fmt.bufPrint(token, "application/x{x:0>2}", .{index}));
        token[15] = if (index == 255) '\n' else ' ';
    }
    try std.testing.expectEqual(256, inventory.count);
    try std.testing.expectEqual(4096, inventory.len);
    var encoded: [5464]u8 = undefined;
    try std.testing.expectEqual(encoded.len, std.base64.standard.Encoder.encode(&encoded, &wire).len);
    const Action = enum { retry, other, replace, refocus, withdraw, expiry, reset, stop };
    const ready = clipboard_broker.Broker.Selections{ .primary = .ready };
    const route: [8192]u8 = @splat('R');
    const osc = "\x1b]5522;type=read";
    for (std.enums.values(vt.Terminal.KittyLocation)) |location| {
        const loc = if (location == .primary) ":loc=primary" else "";
        const id = route[0 .. 8192 - "type=read:id=;Lg==".len - loc.len];
        const request = try std.fmt.allocPrint(allocator, osc ++ "{s}:id={s};Lg==\x07", .{ loc, id });
        defer allocator.free(request);
        const success = try std.fmt.allocPrint(allocator, osc ++ ":status=OK{s}:id={s}\x1b\\" ++
            osc ++ ":status=DATA:id={s}:mime=Lg==;{s}\x1b\\" ++ osc ++ ":status=DONE:id={s}\x1b\\", .{ loc, id, id, &encoded, id });
        defer allocator.free(success);
        const denied = try std.fmt.allocPrint(allocator, osc ++ ":status=EPERM:id={s}\x1b\\", .{id});
        defer allocator.free(denied);
        for ([_]bool{ false, true }) |pressure| for (std.enums.values(Action)) |action| {
            var failing = std.testing.FailingAllocator.init(allocator, .{});
            var terminal = try vt.Terminal.init(failing.allocator(), 3, 8);
            defer terminal.deinit();
            var statuses = host_status.Index.init(allocator);
            defer statuses.deinit();
            var broker = clipboard_broker.Broker.init(threaded.io());
            defer broker.deinit();
            const owner = terminal.observation().occurrenceIdentity();
            try std.testing.expect(broker.updateFocus(owner, ready, 0));
            if (pressure) {
                // A real retained OSC 52 reply leaves room for OK and DATA but not DONE.
                const bytes: [27000]u8 = @splat(0);
                try std.testing.expect((try terminal.feed("\x1b]52;;?\x07")).stateChanged());
                try std.testing.expect(try terminal.replyClipboard(terminal.consequenceHead().?.id(), &bytes));
                try std.testing.expectEqual(36008, terminal.replyBytes().len);
            }
            try std.testing.expect((try terminal.feed(request)).stateChanged());
            try std.testing.expect((try terminal.feed(osc ++ ":id=next;Lg==\x07")).stateChanged());
            try std.testing.expectEqual(clipboard_broker.Service.waiting, try broker.service(&terminal, 1));
            const ticket = broker.noticeFor(owner).?.inventory;
            try std.testing.expectEqual(location, ticket.location);
            try std.testing.expect(broker.takeInventory(ticket, 1));
            try std.testing.expect(broker.recordInventory(ticket, .{ .available = inventory }, 1));
            const prefix = try allocator.dupe(u8, terminal.replyBytes());
            defer allocator.free(prefix);
            const sequence = terminal.semanticSequence();
            failing.fail_index = failing.alloc_index;
            failing.resize_fail_index = failing.resize_index;
            for (0..if (pressure) @as(usize, 2) else 1) |turn| {
                var blocked = try drainSelected(&terminal, allocator, .dark, &statuses, &broker, 2, null);
                defer blocked.deinit(allocator);
                try std.testing.expect(!blocked.worked and blocked.clipboard_waiting);
                try std.testing.expectEqual(turn == 0, blocked.status_blocked);
                try std.testing.expect(failing.has_induced_failure);
                try std.testing.expectEqualStrings(prefix, terminal.replyBytes());
                try std.testing.expectEqual(sequence, terminal.semanticSequence());
                try std.testing.expectEqual(ticket.start, terminal.consequenceHead().?.id());
                try std.testing.expect(!broker.takeInventory(ticket, 2));
                if (pressure) {
                    failing.fail_index = std.math.maxInt(usize);
                    failing.resize_fail_index = std.math.maxInt(usize);
                }
            }
            var now: u64 = 3;
            switch (action) {
                .retry => {},
                .other => try std.testing.expect(!broker.supersede(if (location == .primary) .clipboard else .primary)),
                .replace => try std.testing.expect(broker.supersede(location)),
                .refocus => {
                    try std.testing.expect(broker.updateFocus(null, ready, now));
                    try std.testing.expect(broker.updateFocus(owner, ready, now));
                },
                .withdraw => {
                    const unavailable = clipboard_broker.Broker.Selections{ .clipboard = .unknown };
                    try std.testing.expect(broker.updateFocus(owner, unavailable, now));
                    try std.testing.expect(!broker.updateFocus(owner, ready, now));
                },
                .expiry => now = broker.deadlineFor(owner).?,
                .reset => try std.testing.expect((try terminal.feed("\x1bc")).stateChanged()),
                .stop => {
                    broker.retireOwner(owner);
                    try std.testing.expect(broker.deadlineFor(owner) == null);
                    try std.testing.expect(!broker.recordInventory(ticket, .busy, now));
                    try std.testing.expectEqualStrings(prefix, terminal.replyBytes());
                    continue;
                },
            }
            const expected = if (action == .retry or action == .other) success else denied;
            if (pressure) {
                // Leave even the shorter denial exactly one byte short.
                while (terminal.replyBytes().len < 65536) {
                    const before = terminal.replyBytes().len;
                    try std.testing.expect(!(try terminal.feed("\x1b[5n")).titleChanged());
                    try std.testing.expectEqual(before + 4, terminal.replyBytes().len);
                }
                try terminal.consumeReplyBytes(expected.len - 1);
            }
            const retained = try allocator.dupe(u8, terminal.replyBytes());
            defer allocator.free(retained);
            try std.testing.expectError(if (pressure) error.ReplyLimit else error.OutOfMemory, broker.service(&terminal, now));
            try std.testing.expectEqualStrings(retained, terminal.replyBytes());
            try std.testing.expectEqual(ticket.start, terminal.consequenceHead().?.id());
            try std.testing.expect(!broker.recordInventory(ticket, .busy, now));
            try std.testing.expect(broker.noticeFor(owner) == null);
            failing.fail_index = std.math.maxInt(usize);
            failing.resize_fail_index = std.math.maxInt(usize);
            const released = @intFromBool(pressure);
            try terminal.consumeReplyBytes(released);
            try std.testing.expectEqual(clipboard_broker.Service.progressed, try broker.service(&terminal, now));
            const split = retained.len - released;
            try std.testing.expectEqualStrings(retained[released..], terminal.replyBytes()[0..split]);
            try std.testing.expectEqualStrings(expected, terminal.replyBytes()[split..]);
            try std.testing.expectEqual(clipboard_broker.Service.waiting, try broker.service(&terminal, now));
            const next = broker.noticeFor(owner).?.inventory;
            try std.testing.expect(next.start != ticket.start);
            try std.testing.expect(!broker.takeInventory(ticket, now));
            try std.testing.expect(broker.takeInventory(next, now));
        };
    }
}
