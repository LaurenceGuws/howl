const std = @import("std");
const terminal_mod = @import("../../src/howl_vt.zig");
const reply_fill = @import("../support/reply_fill.zig");

const Terminal = terminal_mod.Terminal;
const MouseEvent = @FieldType(Terminal.InputEvent, "mouse");
const Modifier = @FieldType(MouseEvent, "mod");

fn feed(terminal: *Terminal, bytes: []const u8) Terminal.FeedError!void {
    const summary = try terminal.feed(bytes);
    std.debug.assert(!summary.historyLost() or summary.stateChanged());
}

const expected_color_preference_query_capacity: u8 = 16;
const expected_container_request_capacity: u8 = 32;
const expected_metadata_bytes: usize = 1024;
// Exact bounded payload ceiling for ordinary string controls in the parser.
const expected_string_control_bytes: usize = 2 * 1024;
const expected_reply_bytes: usize = 64 * 1024;

var encode_scratch: Terminal.InputScratch = .{};

fn encodeKey(terminal: *Terminal, key: Terminal.Key, mod: Modifier) []const u8 {
    // zig-audit: acknowledge catch_unreachable
    // reason: These fixed test key/mouse/focus inputs must encode successfully; a setup failure aborts the proof and is not an impossible production error.
    var encoded = terminal.encodeInput(std.testing.allocator, &encode_scratch, .{ .key = .{ .key = key, .mods = mod } }) catch unreachable;
    defer encoded.deinit();
    return encoded.bytes;
}

fn encodeMouse(terminal: *Terminal, event: MouseEvent) []const u8 {
    // zig-audit: acknowledge catch_unreachable
    // reason: These fixed test key/mouse/focus inputs must encode successfully; a setup failure aborts the proof and is not an impossible production error.
    var encoded = terminal.encodeInput(std.testing.allocator, &encode_scratch, .{ .mouse = event }) catch unreachable;
    defer encoded.deinit();
    return encoded.bytes;
}

fn encodeFocusIn(terminal: *Terminal) []const u8 {
    // zig-audit: acknowledge catch_unreachable
    // reason: These fixed test key/mouse/focus inputs must encode successfully; a setup failure aborts the proof and is not an impossible production error.
    var encoded = terminal.encodeInput(std.testing.allocator, &encode_scratch, .{ .focus = .in }) catch unreachable;
    defer encoded.deinit();
    return encoded.bytes;
}

fn encodeFocusOut(terminal: *Terminal) []const u8 {
    // zig-audit: acknowledge catch_unreachable
    // reason: These fixed test key/mouse/focus inputs must encode successfully; a setup failure aborts the proof and is not an impossible production error.
    var encoded = terminal.encodeInput(std.testing.allocator, &encode_scratch, .{ .focus = .out }) catch unreachable;
    defer encoded.deinit();
    return encoded.bytes;
}

fn visibleView(terminal: *const Terminal, history_offset: u32) Terminal.SemanticView {
    return terminal.semanticView(history_offset);
}

fn write(terminal: *Terminal, bytes: []const u8) void {
    // zig-audit: acknowledge catch_unreachable
    // reason: This fixture must feed its complete bytes before assertions; a feed failure aborts the proof rather than accepting partial setup.
    feed(terminal, bytes) catch unreachable;
}

fn pendingOutput(terminal: *const Terminal) []const u8 {
    return terminal.replyBytes();
}

fn consumeReplies(terminal: *Terminal) !void {
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
}

fn dcsPayloadKind(terminal: *Terminal) ?Terminal.DcsPayloadKind {
    if (terminal.consequenceHead()) |consequence| return consequence.dcs.kind;
    return null;
}

fn dcsPayload(terminal: *Terminal) ?[]const u8 {
    if (terminal.consequenceHead()) |consequence| return consequence.dcs.payload;
    return null;
}

test "encodeMouse returns empty output and does not mutate state" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 5, 10);
    defer terminal.deinit();

    write(&terminal, "HELLO");

    const view_before = terminal.semanticView(0);
    const cursor_row_before = view_before.cursor_row;
    const cursor_col_before = view_before.cursor_col;
    const history_count_before = view_before.history_count;

    const mouse_event = MouseEvent{
        .kind = .press,
        .button = .left,
        .row = 2,
        .col = 3,
        .pixel_x = null,
        .pixel_y = null,
        .mod = .{},
        .buttons_down = 1,
    };

    const output = encodeMouse(&terminal, mouse_event);
    try std.testing.expectEqual(@as(usize, 0), output.len);
    try std.testing.expectEqualSlices(u8, "", output);

    const view_after = terminal.semanticView(0);
    try std.testing.expectEqual(cursor_row_before, view_after.cursor_row);
    try std.testing.expectEqual(cursor_col_before, view_after.cursor_col);
    try std.testing.expectEqual(history_count_before, view_after.history_count);
}

test "mouse reporting is gated by DECSET mouse modes and SGR protocol" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 5, 10);
    defer terminal.deinit();

    const mouse_event = MouseEvent{
        .kind = .press,
        .button = .left,
        .row = 2,
        .col = 3,
        .pixel_x = null,
        .pixel_y = null,
        .mod = .{},
        .buttons_down = 1,
    };

    try std.testing.expectEqualStrings("", encodeMouse(&terminal, mouse_event));
    write(&terminal, "\x1b[?1000h\x1b[?1006h");
    try std.testing.expectEqualStrings("\x1b[<0;4;3M", encodeMouse(&terminal, mouse_event));

    const move_event = MouseEvent{
        .kind = .move,
        .button = .left,
        .row = 2,
        .col = 3,
        .pixel_x = null,
        .pixel_y = null,
        .mod = .{},
        .buttons_down = 1,
    };
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, move_event));
    write(&terminal, "\x1b[?1002h");
    try std.testing.expectEqualStrings("\x1b[<32;4;3M", encodeMouse(&terminal, move_event));
    write(&terminal, "\x1b[?1003h");
    const hover_event = MouseEvent{
        .kind = .move,
        .button = .none,
        .row = 1,
        .col = 1,
        .pixel_x = null,
        .pixel_y = null,
        .mod = .{},
        .buttons_down = 0,
    };
    try std.testing.expectEqualStrings("\x1b[<35;2;2M", encodeMouse(&terminal, hover_event));
}

test "libvterm mouse property callback may veto tracking while Howl owns exact mode" {
    // Pinned libvterm src/state.c set_dec_mode 1002/1003 changes mouse
    // flags only through vterm_state_set_termprop(VTERM_PROP_MOUSE).
    // A registered host callback returning false vetoes all mouse
    // movement reporting. Howl owns tracking directly and has no veto.
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    const drag: MouseEvent = .{ .kind = .move, .button = .left, .row = 1, .col = 2, .mod = .{}, .buttons_down = 1 };
    const hover: MouseEvent = .{ .kind = .move, .button = .none, .row = 1, .col = 2, .mod = .{}, .buttons_down = 0 };
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, drag));
    try std.testing.expect((try terminal.feed("\x1b[?1006h\x1b[?1002h")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[<32;3;2M", encodeMouse(&terminal, drag));
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, hover));
    try std.testing.expect(!(try terminal.feed("\x1b[?1002h")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?1003h")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[<35;3;2M", encodeMouse(&terminal, hover));
    try std.testing.expect(!(try terminal.feed("\x1b[?1003h")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?1003l")).stateChanged());
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, hover));
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, drag));
    // Focus 1004 is different: pinned libvterm assigns report_focus
    // unconditionally AFTER its callback, even on callback veto.
    // It matches Howl's directly owned focus-report mode.
    try std.testing.expect((try terminal.feed("\x1b[?1004h")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[I", encodeFocusIn(&terminal));
    try std.testing.expect((try terminal.feed("\x1b[?1004l")).stateChanged());
    try std.testing.expectEqualStrings("", encodeFocusIn(&terminal));
}

test "mouse reporting supports legacy x10 normal utf8 and urxvt encodings" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 5, 10);
    defer terminal.deinit();

    const press = MouseEvent{ .kind = .press, .button = .left, .row = 2, .col = 3, .mod = .{ .shift = true, .alt = true }, .buttons_down = 1 };
    const release = MouseEvent{ .kind = .release, .button = .left, .row = 2, .col = 3, .mod = .{}, .buttons_down = 0 };
    const wheel = MouseEvent{ .kind = .wheel, .button = .wheel_down, .row = 2, .col = 3, .mod = .{}, .buttons_down = 0 };

    write(&terminal, "\x1b[?9h");
    try std.testing.expectEqualStrings("\x1b[M $#", encodeMouse(&terminal, press));
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, release));

    write(&terminal, "\x1b[?1000h");
    try std.testing.expectEqualStrings("\x1b[M,$#", encodeMouse(&terminal, press));
    try std.testing.expectEqualStrings("\x1b[M#$#", encodeMouse(&terminal, release));
    try std.testing.expectEqualStrings("\x1b[Ma$#", encodeMouse(&terminal, wheel));

    write(&terminal, "\x1b[?1005h");
    const far_press = MouseEvent{ .kind = .press, .button = .left, .row = 240, .col = 240, .mod = .{}, .buttons_down = 1 };
    try std.testing.expectEqualStrings("\x1b[M \xc4\x91\xc4\x91", encodeMouse(&terminal, far_press));

    write(&terminal, "\x1b[?1015h");
    try std.testing.expectEqualStrings("\x1b[32;241;241M", encodeMouse(&terminal, far_press));
}

test "libvterm UTF8 mouse encoding admits non-scalars that Howl rejects" {
    // Pinned libvterm src/mouse.c:output_mouse(MOUSE_UTF8) forwards
    // row+0x21 to src/utf8.h:fill_utf8 without a Unicode scalar check.
    // For row = 0xD800-0x21 the reference emits ED A0 80 (a surrogate),
    // while Howl declines the entire ESC [ M report transaction.
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();
    try feed(&terminal, "\x1b[?1000h\x1b[?1005h");
    const first = MouseEvent{
        .kind = .press,
        .button = .left,
        .row = 0xD800 - 0x21,
        .col = 0,
        .mod = .{},
        .buttons_down = 1,
    };
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, first));
    // 0x110000 is above Unicode's ceiling, but pinned libvterm's
    // historical 4-byte fill_utf8 encodes it as F4 90 80 80.
    var outside = first;
    outside.row = 0x110000 - 0x21;
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, outside));

    // Admitted nearby UTF-8 mouse fields still work in the same mode.
    var valid = first;
    valid.row = 240;
    valid.col = 240;
    try std.testing.expectEqualStrings("\x1b[M \xc4\x91\xc4\x91", encodeMouse(&terminal, valid));
    // SGR mode admits large decimal coordinates without Unicode encoding.
    try feed(&terminal, "\x1b[?1006h");
    try std.testing.expectEqualStrings("\x1b[<0;1;55264M", encodeMouse(&terminal, first));
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));
}

test "libvterm legacy X10 clamps out-of-range pointer while Howl drops it" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    write(&terminal, "\x1b[?1000h");
    for ([_]struct { row: u16, expected: []const u8 }{
        .{ .row = 222, .expected = "" },
        .{ .row = 223, .expected = "" },
        .{ .row = 240, .expected = "" },
    }) |case| {
        const report = encodeMouse(&terminal, .{ .kind = .press, .button = .left, .row = case.row, .col = 0, .mod = .{}, .buttons_down = 1 });
        if (case.row == 222) {
            try std.testing.expectEqual(@as(usize, 6), report.len);
            try std.testing.expectEqual(@as(u8, 0xff), report[5]);
        } else {
            try std.testing.expectEqualStrings(case.expected, report);
        }
    }
}

test "legacy X10 mouse mode owns exact input query save and reset lifetime" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 5, 10);
    defer terminal.deinit();

    const press = MouseEvent{
        .kind = .press,
        .button = .left,
        .row = 2,
        .col = 3,
        .mod = .{ .shift = true, .alt = true },
        .buttons_down = 1,
    };
    const release = MouseEvent{
        .kind = .release,
        .button = .left,
        .row = 2,
        .col = 3,
        .mod = .{},
        .buttons_down = 0,
    };

    try std.testing.expect(!(try terminal.feed("\x1b[?9")).stateChanged());
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, press));
    try std.testing.expect((try terminal.feed("h")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[M $#", encodeMouse(&terminal, press));
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, release));
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, .{
        .kind = .press,
        .button = .left,
        .row = 223,
        .col = 0,
        .mod = .{},
        .buttons_down = 1,
    }));
    try std.testing.expect(!(try terminal.feed("\x1b[?9h")).stateChanged());

    try feed(&terminal, "\x1b[?9$p");
    try std.testing.expectEqualStrings("\x1b[?9;1$y", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b[?9s\x1b[?1000h\x1b[?9r\x1b[?9$p\x1b[?1000$p");
    try std.testing.expectEqualStrings("\x1b[?9;1$y\x1b[?1000;2$y", pendingOutput(&terminal));
    try consumeReplies(&terminal);

    try feed(&terminal, "\x1b[?1049h\x1b[?1049l");
    try terminal.resize(7, 12);
    try std.testing.expectEqualStrings("\x1b[M $#", encodeMouse(&terminal, press));
    try feed(&terminal, "\x1bc\x1b[?9$p");
    try std.testing.expectEqualStrings("\x1b[?9;2$y", pendingOutput(&terminal));
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, press));
}

test "mouse mode queries and save restore include extended protocols" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    write(&terminal, "\x1b[?1003h\x1b[?1016h\x1b[?1003;1016s");
    write(&terminal, "\x1b[?1000h\x1b[?1006h");
    write(&terminal, "\x1b[?1003;1016r");
    write(&terminal, "\x1b[?9$p\x1b[?1000$p\x1b[?1003$p\x1b[?1005$p\x1b[?1006$p\x1b[?1015$p\x1b[?1016$p");

    try std.testing.expectEqualStrings(
        "\x1b[?9;2$y\x1b[?1000;2$y\x1b[?1003;1$y\x1b[?1005;2$y" ++
            "\x1b[?1006;2$y\x1b[?1015;2$y\x1b[?1016;1$y",
        pendingOutput(&terminal),
    );
}

test "mouse and focus modes own exact protocol selection mutation and pixel reports" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    try std.testing.expect((try terminal.feed("\x1b[?1000h\x1b[?1006h")).stateChanged());
    try std.testing.expect((try terminal.feed("12345678")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?1000h\x1b[?1006h")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?1000h\x1b[?1006h")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?1002h\x1b[?1016")).stateChanged());
    try std.testing.expect((try terminal.feed("h")).stateChanged());

    const pixel_press = MouseEvent{
        .kind = .press,
        .button = .left,
        .row = 1,
        .col = 2,
        .pixel_x = 319,
        .pixel_y = 239,
        .mod = .{ .control = true },
        .buttons_down = 1,
    };
    try std.testing.expectEqualStrings("\x1b[<16;320;240M", encodeMouse(&terminal, pixel_press));

    const missing_pixel = MouseEvent{
        .kind = .press,
        .button = .left,
        .row = 1,
        .col = 2,
        .pixel_x = 319,
        .mod = .{},
        .buttons_down = 1,
    };
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, missing_pixel));

    try std.testing.expect((try terminal.feed("\x1b[?1016l")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?1016l")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?1004h")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?1004h")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[I", encodeFocusIn(&terminal));
    try std.testing.expect((try terminal.feed("\x1b[?1004l")).stateChanged());
    try std.testing.expectEqualStrings("", encodeFocusIn(&terminal));
}

test "libvterm ANSI SM RM first argument differs from Howl grouped mode admission" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    const cases = [_]struct { control: []const u8, state: u8 }{
        .{ .control = "\x1b[4;20h", .state = 1 },
        .{ .control = "\x1b[20;4l", .state = 2 },
        .{ .control = "\x1b[20;4h", .state = 1 },
        .{ .control = "\x1b[4;20l", .state = 2 },
    };
    for (cases) |case| {
        write(&terminal, case.control);
        write(&terminal, "\x1b[4$p\x1b[20$p");
        const expected = if (case.state == 1) "\x1b[4;1$y\x1b[20;1$y" else "\x1b[4;2$y\x1b[20;2$y";
        try std.testing.expectEqualStrings(expected, terminal.replyBytes());
        try consumeReplies(&terminal);
    }
}

test "libvterm global DEC modes retain bank-local differences in Howl" {
    const cases = [_]struct { initial: []const u8, query: []const u8, primary: []const u8, alternate: []const u8 }{
        .{ .initial = "\x1b[?6h", .query = "\x1b[?6$p", .primary = "\x1b[?6;1$y", .alternate = "\x1b[?6;2$y" },
        .{ .initial = "\x1b[?7l", .query = "\x1b[?7$p", .primary = "\x1b[?7;2$y", .alternate = "\x1b[?7;1$y" },
        .{ .initial = "\x1b[?12l", .query = "\x1b[?12$p", .primary = "\x1b[?12;2$y", .alternate = "\x1b[?12;1$y" },
    };
    for (cases) |case| {
        var terminal = try Terminal.init(std.testing.allocator, 3, 8);
        defer terminal.deinit();
        write(&terminal, case.initial);
        write(&terminal, case.query);
        try std.testing.expectEqualStrings(case.primary, terminal.replyBytes());
        try consumeReplies(&terminal);
        write(&terminal, "\x1b[?47h");
        write(&terminal, case.query);
        try std.testing.expectEqualStrings(case.alternate, terminal.replyBytes());
        try consumeReplies(&terminal);
    }
}

test "libvterm DEC passive mode setters preserve pending wrap and complete line" {
    for ([_][]const u8{ "\x1b[?1h", "\x1b[?5h", "\x1b[?25l", "\x1b[?1000h" }) |mode| {
        var terminal = try Terminal.init(std.testing.allocator, 2, 2);
        defer terminal.deinit();
        write(&terminal, "AB");
        write(&terminal, mode);
        write(&terminal, "C");
        const view = terminal.semanticView(0);
        try std.testing.expectEqual(@as(u21, 'A'), view.cellAt(0, 0));
        try std.testing.expectEqual(@as(u21, 'B'), view.cellAt(0, 1));
        try std.testing.expectEqual(@as(u21, 'C'), view.cellAt(1, 0));
    }
}

test "libvterm hidden DECSLRM lifetime differs from Howl active-only margin retention" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    write(&terminal, "\x1b[3;6s\x1b[?69h\x1bP$qs\x1b\\");
    try std.testing.expectEqualStrings("\x1bP1$r1;8s\x1b\\", terminal.replyBytes());
    try consumeReplies(&terminal);
    write(&terminal, "\x1b[3;6s\x1b[?69l\x1b[?69h\x1bP$qs\x1b\\");
    try std.testing.expectEqualStrings("\x1bP1$r1;8s\x1b\\", terminal.replyBytes());
    try consumeReplies(&terminal);
}

test "application cursor mode changes arrow key encoding" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 3, 8);
    defer terminal.deinit();

    try std.testing.expectEqualStrings("\x1b[A", encodeKey(&terminal, .{ .named = .up }, .{}));
    write(&terminal, "\x1b[?1h");
    try std.testing.expectEqualStrings("\x1bOA", encodeKey(&terminal, .{ .named = .up }, .{}));
    try std.testing.expectEqualStrings("\x1b[1;5A", encodeKey(&terminal, .{ .named = .up }, .{ .control = true }));
    write(&terminal, "\x1b[?1l");
    try std.testing.expectEqualStrings("\x1b[A", encodeKey(&terminal, .{ .named = .up }, .{}));
}

test "kitty keyboard stack has exact flags depth mutation and replies" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 3, 8);
    defer terminal.deinit();

    try std.testing.expect(!(try terminal.feed("\x1b[=128u")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?u")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?0u", pendingOutput(&terminal));
    try consumeReplies(&terminal);

    try std.testing.expect(!(try terminal.feed("\x1b[=127;1")).stateChanged());
    try std.testing.expect((try terminal.feed("u")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[=127u")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?")).stateChanged());
    try std.testing.expect((try terminal.feed("u")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?127u", pendingOutput(&terminal));
    try consumeReplies(&terminal);

    try std.testing.expect((try terminal.feed("\x1b[=8;3u\x1b[=3;2u\x1b[?u")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?119u", pendingOutput(&terminal));
    try consumeReplies(&terminal);

    try std.testing.expect((try terminal.feed(
        "\x1b[>1u\x1b[>2u\x1b[>3u\x1b[>4u\x1b[>5u\x1b[>6u\x1b[>7u\x1b[>8u",
    )).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[<7u\x1b[?u")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?1u", pendingOutput(&terminal));
    try consumeReplies(&terminal);

    try std.testing.expect((try terminal.feed("\x1b[<u\x1b[?u")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?0u", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try std.testing.expect(!(try terminal.feed("\x1b[<u")).stateChanged());
}

test "pinned Kitty keyboard CSI u rejects excess operands and pop zero" {
    // Pinned Kitty vt-parser.c CALL_CSI_HANDLER2 for =u, and
    // CALL_CSI_HANDLER1 for >u / <u, reject any trailing extra operand.
    // An explicit pop count of zero does not change the current stack.
    {
        var terminal = try Terminal.init(std.testing.allocator, 2, 8);
        defer terminal.deinit();
        try std.testing.expect(!(try terminal.feed("\x1b[=3;1;")).stateChanged());
        try std.testing.expect(!(try terminal.feed("99u")).stateChanged());
        write(&terminal, "\x1b[?u");
        try std.testing.expectEqualStrings("\x1b[?0u", pendingOutput(&terminal));
        try consumeReplies(&terminal);
        write(&terminal, "\x1b[=3u");
        try std.testing.expect(!(try terminal.feed("\x1b[=1;2;99u")).stateChanged());
        write(&terminal, "\x1b[?u");
        try std.testing.expectEqualStrings("\x1b[?3u", pendingOutput(&terminal));
        try consumeReplies(&terminal);
        write(&terminal, "\x1b[=7;2u\x1b[?u");
        try std.testing.expectEqualStrings("\x1b[?7u", pendingOutput(&terminal));
    }
    {
        var terminal = try Terminal.init(std.testing.allocator, 2, 8);
        defer terminal.deinit();
        write(&terminal, "\x1b[=3u");
        try std.testing.expect(!(try terminal.feed("\x1b[>8;99u")).stateChanged());
        write(&terminal, "\x1b[?u");
        try std.testing.expectEqualStrings("\x1b[?3u", pendingOutput(&terminal));
        try consumeReplies(&terminal);
        write(&terminal, "\x1b[>8u\x1b[?u");
        try std.testing.expectEqualStrings("\x1b[?8u", pendingOutput(&terminal));
        try consumeReplies(&terminal);
        write(&terminal, "\x1b[<1u\x1b[?u");
        try std.testing.expectEqualStrings("\x1b[?3u", pendingOutput(&terminal));
        try consumeReplies(&terminal);
    }
    {
        var terminal = try Terminal.init(std.testing.allocator, 2, 8);
        defer terminal.deinit();
        write(&terminal, "\x1b[=3u\x1b[>8u");
        try std.testing.expect(!(try terminal.feed("\x1b[<1;99u")).stateChanged());
        try std.testing.expect(!(try terminal.feed("\x1b[<0u")).stateChanged());
        write(&terminal, "\x1b[?u");
        try std.testing.expectEqualStrings("\x1b[?8u", pendingOutput(&terminal));
        try consumeReplies(&terminal);
        write(&terminal, "\x1b[<1u\x1b[?u");
        try std.testing.expectEqualStrings("\x1b[?3u", pendingOutput(&terminal));
        try consumeReplies(&terminal);
        try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
    }
}

test "CSI keyboard and version leader commands reject unexpected intermediates" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();
    write(&terminal, "\x1b[=3u");
    for ([_][]const u8{
        "\x1b[>8#u", "\x1b[=5#u", "\x1b[<1#u", "\x1b[>4;2#m", "\x1b[>0#q",
    }) |rejected| {
        try std.testing.expect(!(try terminal.feed(rejected)).stateChanged());
        try std.testing.expectEqualStrings("", pendingOutput(&terminal));
    }
    write(&terminal, "\x1b[?u\x1b[?4m");
    try std.testing.expectEqualStrings("\x1b[?3u\x1b[>4;0m", pendingOutput(&terminal));
    try consumeReplies(&terminal);

    // The unmodified leader-qualified paths still accept exact CSI bytes.
    write(&terminal, "\x1b[>4;2m\x1b[>8u\x1b[?u\x1b[?4m");
    try std.testing.expectEqualStrings("\x1b[?8u\x1b[>4;2m", pendingOutput(&terminal));
}

test "pinned Kitty keyboard CSI rejects signed i32 overflow without losing subsequent commands" {
    // Pinned Kitty vt-parser.c narrows the parsed long value to a signed
    // C int and CALL_CSI_HANDLER1/2 rejects negative operands. The first
    // value outside signed i32 therefore cannot silently become flags 127
    // or a saturated positive stack-pop count.
    {
        var terminal = try Terminal.init(std.testing.allocator, 2, 8);
        defer terminal.deinit();
        write(&terminal, "\x1b[=3u");
        try std.testing.expect(!(try terminal.feed("\x1b[=2147483")).stateChanged());
        try std.testing.expect(!(try terminal.feed("648u")).stateChanged());
        try std.testing.expect(!(try terminal.feed("\x1b[=4294967295u")).stateChanged());
        write(&terminal, "\x1b[?u");
        try std.testing.expectEqualStrings("\x1b[?3u", pendingOutput(&terminal));
        try consumeReplies(&terminal);
        write(&terminal, "\x1b[=2147483647u\x1b[?u");
        try std.testing.expectEqualStrings("\x1b[?127u", pendingOutput(&terminal));
    }
    {
        var terminal = try Terminal.init(std.testing.allocator, 2, 8);
        defer terminal.deinit();
        write(&terminal, "\x1b[=3u\x1b[>8u");
        try std.testing.expect(!(try terminal.feed("\x1b[>2147483648u")).stateChanged());
        try std.testing.expect(!(try terminal.feed("\x1b[<2147483648u")).stateChanged());
        write(&terminal, "\x1b[?u");
        try std.testing.expectEqualStrings("\x1b[?8u", pendingOutput(&terminal));
        try consumeReplies(&terminal);
        write(&terminal, "\x1b[<1u\x1b[?u");
        try std.testing.expectEqualStrings("\x1b[?3u", pendingOutput(&terminal));
    }
}

test "ordinary CSI geometry still saturates while Kitty rejects overflow" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();
    // The new overflow witness does not turn a common saturated cursor move
    // into a Kitty-only protocol rejection or create a shadow CSI parser.
    write(&terminal, "\x1b[999999999999C");
    try std.testing.expectEqual(@as(u16, 7), terminal.semanticView(0).cursor_col);
    write(&terminal, "\x1b[=3u");
    try std.testing.expect(!(try terminal.feed("\x1b[=2147483648u")).stateChanged());
    write(&terminal, "\x1b[?u");
    try std.testing.expectEqualStrings("\x1b[?3u", pendingOutput(&terminal));
    try std.testing.expectEqual(@as(u16, 7), terminal.semanticView(0).cursor_col);
    try consumeReplies(&terminal);
    write(&terminal, "\x1b[1G\x1b[?u");
    try std.testing.expectEqualStrings("\x1b[?3u", pendingOutput(&terminal));
    try std.testing.expectEqual(@as(u16, 0), terminal.semanticView(0).cursor_col);
}

test "invalid Kitty keyboard set mode preserves state" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    write(&terminal, "\x1b[=5u\x1b[=8;4u\x1b[?u");
    try std.testing.expectEqualStrings("\x1b[?5u", pendingOutput(&terminal));
}

test "kitty keyboard flags stay separate across alternate screen" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 3, 8);
    defer terminal.deinit();

    write(&terminal, "\x1b[=1u\x1b[?1049h\x1b[=8u");
    try std.testing.expect(visibleView(&terminal, 0).is_alternate_screen);
    write(&terminal, "\x1b[?u");
    try std.testing.expectEqualStrings("\x1b[?8u", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    write(&terminal, "\x1b[?1049l");
    write(&terminal, "\x1b[?u");
    try std.testing.expectEqualStrings("\x1b[?1u", pendingOutput(&terminal));
    try consumeReplies(&terminal);

    write(&terminal, "\x1b[?1049h\x1b[=7u\x1bc\x1b[?u");
    try std.testing.expectEqualStrings("\x1b[?0u", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    write(&terminal, "\x1b[?1049h\x1b[?u");
    try std.testing.expectEqualStrings("\x1b[?0u", pendingOutput(&terminal));
}

test "DECSTR clears both Kitty stacks without erasing moving or switching banks" {
    for ([_]bool{ false, true }) |reset_on_alt| {
        var terminal = try Terminal.init(std.testing.allocator, 3, 8);
        defer terminal.deinit();
        write(&terminal, "\x1b[=1u\x1b[>9u\x1b[?u\x1b[?47h\x1b[=3u\x1b[>8u\x1b[?u");
        try std.testing.expectEqualStrings("\x1b[?9u\x1b[?8u", pendingOutput(&terminal));
        try consumeReplies(&terminal);
        if (!reset_on_alt) write(&terminal, "\x1b[?47l");
        write(&terminal, "\x1b[1mX\x1b[2;3H");
        try std.testing.expectEqualStrings("\x1b[27u", encodeKey(&terminal, .{ .named = .escape }, .{}));
        try std.testing.expectEqualStrings("\x1b[233u", encodeKey(&terminal, try Terminal.Key.initUnicode('é'), .{}));

        try std.testing.expect((try terminal.feed("\x1b[!p")).stateChanged());
        const view = terminal.semanticView(0);
        try std.testing.expectEqual(reset_on_alt, view.is_alternate_screen);
        try std.testing.expectEqual(@as(u16, 1), view.cursor_row);
        try std.testing.expectEqual(@as(u16, 2), view.cursor_col);
        try std.testing.expectEqual(@as(u21, 'X'), view.cellAt(0, 0));
        try std.testing.expect(view.cellInfoAt(0, 0).attrs.bold);
        try std.testing.expectEqualStrings("\x1b", encodeKey(&terminal, .{ .named = .escape }, .{}));
        try std.testing.expectEqualStrings("é", encodeKey(&terminal, try Terminal.Key.initUnicode('é'), .{}));
        write(&terminal, "Y");
        try std.testing.expect(!terminal.semanticView(0).cellInfoAt(1, 2).attrs.bold);

        write(&terminal, "\x1b[?47l\x1b[?u");
        try std.testing.expect(!(try terminal.feed("\x1b[<u")).stateChanged());
        write(&terminal, "\x1b[?u\x1b[?47h\x1b[?u");
        try std.testing.expect(!(try terminal.feed("\x1b[<u")).stateChanged());
        write(&terminal, "\x1b[?u");
        try std.testing.expectEqualStrings("\x1b[?0u\x1b[?0u\x1b[?0u\x1b[?0u", pendingOutput(&terminal));
    }
}

test "DECSTR counts live Kitty predecessors but not popped tail bytes" {
    const cases = [_]struct { setup: []const u8, changed: bool }{
        .{ .setup = "", .changed = false },
        .{ .setup = "\x1b[=5u\x1b[>0u", .changed = true },
        .{ .setup = "\x1b[>0u", .changed = true },
        .{ .setup = "\x1b[?47h\x1b[=3u\x1b[?47l", .changed = true },
        .{ .setup = "\x1b[?47h\x1b[=3u\x1b[>0u\x1b[?47l", .changed = true },
        .{ .setup = "\x1b[=5u\x1b[>0u\x1b[<u\x1b[=0u", .changed = false },
    };
    for (cases) |case| {
        var terminal = try Terminal.init(std.testing.allocator, 3, 8);
        defer terminal.deinit();
        write(&terminal, case.setup);
        const before = terminal.semanticSequence();
        try std.testing.expectEqual(case.changed, (try terminal.feed("\x1b[!p")).stateChanged());
        try std.testing.expectEqual(before + @intFromBool(case.changed), terminal.semanticSequence());
        const after = terminal.semanticSequence();
        try std.testing.expect(!(try terminal.feed("\x1b[!p\x1b[!p")).stateChanged());
        try std.testing.expectEqual(after, terminal.semanticSequence());
        try std.testing.expect(!(try terminal.feed("\x1b[<u")).stateChanged());
        write(&terminal, "\x1b[?u\x1b[?47h");
        try std.testing.expect(!(try terminal.feed("\x1b[<u")).stateChanged());
        write(&terminal, "\x1b[?u");
        try std.testing.expectEqualStrings("\x1b[?0u\x1b[?0u", pendingOutput(&terminal));
    }
}

test "kitty keyboard query preserves full pending output on failure" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 3, 8);
    defer terminal.deinit();

    const fill_len = expected_reply_bytes - 4;
    const fill = try reply_fill.fill(&terminal, allocator, fill_len, false);
    defer allocator.free(fill);

    try std.testing.expectError(error.ReplyLimit, terminal.feed("\x1b[?u"));
    try std.testing.expectEqual(fill_len, pendingOutput(&terminal).len);
    try std.testing.expectEqualSlices(u8, fill, pendingOutput(&terminal));
}

test "kitty keyboard mode switches existing keys to CSI-u family" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 3, 8);
    defer terminal.deinit();

    write(&terminal, "\x1b[=1u");
    try std.testing.expectEqualStrings("\x1b[27u", encodeKey(&terminal, .{ .named = .escape }, .{}));
    try std.testing.expectEqualStrings("\x1b[127;5u", encodeKey(&terminal, .{ .named = .backspace }, .{ .control = true }));
    try std.testing.expectEqualStrings("\x1b[1;5A", encodeKey(&terminal, .{ .named = .up }, .{ .control = true }));
    try std.testing.expectEqualStrings("\x1b[15~", encodeKey(&terminal, .{ .named = .f5 }, .{}));

    write(&terminal, "\x1b[=8u");
    try std.testing.expectEqualStrings("\x1b[127;5u", encodeKey(&terminal, .{ .named = .backspace }, .{ .control = true }));
}

test "Kitty all-key mode encodes committed Unicode key identity" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    var scratch: Terminal.InputScratch = .{};

    var legacy = try terminal.encodeInput(std.testing.allocator, &scratch, .{
        .key = .{
            .key = try Terminal.Key.initUnicode('a'),
            .legacy_text = "A",
            .text = "A",
        },
    });
    defer legacy.deinit();
    try std.testing.expectEqualStrings("A", legacy.bytes);

    write(&terminal, "\x1b[=31u\x1b[?u");
    try std.testing.expectEqualStrings("\x1b[?31u", pendingOutput(&terminal));
    var encoded = try terminal.encodeInput(std.testing.allocator, &scratch, .{
        .key = .{ .key = try Terminal.Key.initUnicode('a'), .text = "A" },
    });
    defer encoded.deinit();
    try std.testing.expectEqualStrings("\x1b[97;;65u", encoded.bytes);
}

test "Kitty key events retain action alternates and bounded associated text" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    var scratch: Terminal.InputScratch = .{};
    write(&terminal, "\x1b[=31u");

    var repeated = try terminal.encodeInput(std.testing.allocator, &scratch, .{
        .key = .{
            .key = try Terminal.Key.initUnicode('a'),
            .mods = .{ .shift = true },
            .action = .repeat,
            .shifted = 'A',
            .alternate = 'q',
            .text = "A",
        },
    });
    defer repeated.deinit();
    try std.testing.expectEqualStrings("\x1b[97:65:113;2:2;65u", repeated.bytes);

    var released = try terminal.encodeInput(std.testing.allocator, &scratch, .{
        .key = .{
            .key = try Terminal.Key.initUnicode('a'),
            .action = .release,
        },
    });
    defer released.deinit();
    try std.testing.expectEqualStrings("\x1b[97;1:3u", released.bytes);

    try std.testing.expectError(error.InvalidUtf8, terminal.encodeInput(
        std.testing.allocator,
        &scratch,
        .{ .key = .{ .key = try Terminal.Key.initUnicode('a'), .text = "\xff" } },
    ));
    const oversized = @as([(64 + 1)]u8, @splat('a'));
    try std.testing.expectError(error.KeyTextLimit, terminal.encodeInput(
        std.testing.allocator,
        &scratch,
        .{ .key = .{ .key = try Terminal.Key.initUnicode('a'), .text = &oversized } },
    ));
}

test "DECARM owns repeat encoding query save and reset lifetime" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 4);
    defer terminal.deinit();
    var scratch: Terminal.InputScratch = .{};

    var default_repeat = try terminal.encodeInput(std.testing.allocator, &scratch, .{
        .key = .{
            .key = try Terminal.Key.initUnicode('a'),
            .action = .repeat,
            .legacy_text = "a",
        },
    });
    defer default_repeat.deinit();
    try std.testing.expectEqualStrings("a", default_repeat.bytes);

    try std.testing.expect(!(try terminal.feed("\x1b[?8")).stateChanged());
    try std.testing.expect((try terminal.feed("l")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?8l")).stateChanged());
    var suppressed = try terminal.encodeInput(std.testing.allocator, &scratch, .{
        .key = .{
            .key = try Terminal.Key.initUnicode('a'),
            .action = .repeat,
            .text = "\xff",
        },
    });
    defer suppressed.deinit();
    try std.testing.expectEqualStrings("", suppressed.bytes);

    try std.testing.expect((try terminal.feed("xxxx\x1b[?8l")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?8l")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[=31u")).stateChanged());
    var press = try terminal.encodeInput(std.testing.allocator, &scratch, .{
        .key = .{ .key = try Terminal.Key.initUnicode('a') },
    });
    defer press.deinit();
    try std.testing.expectEqualStrings("\x1b[97u", press.bytes);
    var release = try terminal.encodeInput(std.testing.allocator, &scratch, .{
        .key = .{
            .key = try Terminal.Key.initUnicode('a'),
            .action = .release,
        },
    });
    defer release.deinit();
    try std.testing.expectEqualStrings("\x1b[97;1:3u", release.bytes);

    try std.testing.expect((try terminal.feed("\x1b[?8s\x1b[?8h")).stateChanged());
    var enabled_repeat = try terminal.encodeInput(std.testing.allocator, &scratch, .{
        .key = .{ .key = try Terminal.Key.initUnicode('a'), .action = .repeat },
    });
    defer enabled_repeat.deinit();
    try std.testing.expectEqualStrings("\x1b[97;1:2u", enabled_repeat.bytes);
    try std.testing.expect((try terminal.feed("\x1b[?8r")).stateChanged());
    // DECSTR clears Kitty flags, but preserves DECARM's restored repeat policy.
    try std.testing.expect((try terminal.feed("\x1b[!p")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[!p")).stateChanged());

    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b[?8$p")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?8;2$y", pendingOutput(&terminal));
    try std.testing.expect((try terminal.feed("\x1bc")).stateChanged());
    var reset_repeat = try terminal.encodeInput(std.testing.allocator, &scratch, .{
        .key = .{
            .key = try Terminal.Key.initUnicode('a'),
            .action = .repeat,
            .legacy_text = "a",
        },
    });
    defer reset_repeat.deinit();
    try std.testing.expectEqualStrings("a", reset_repeat.bytes);
    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b[?8$p")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?8;1$y", pendingOutput(&terminal));
}

test "Kitty parameterless mode save restores the exact curated mode set" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 4);
    defer terminal.deinit();

    const enable =
        "\x1b[20h\x1b[4h" ++
        "\x1b[?8l\x1b[?2004h\x1b[?1004h\x1b[?2031h\x1b[?5522h\x1b[?2048h" ++
        "\x1b[?1h\x1b[?25l\x1b[?7l\x1b[?1003h\x1b[?1006h\x1b[?5h";
    try std.testing.expect((try terminal.feed(enable)).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?")).stateChanged());
    try std.testing.expect((try terminal.feed("s")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?s")).stateChanged());

    const invert =
        "\x1b[20l\x1b[4l" ++
        "\x1b[?8h\x1b[?2004l\x1b[?1004l\x1b[?2031l\x1b[?5522l\x1b[?2048l" ++
        "\x1b[?1l\x1b[?25h\x1b[?7h\x1b[?1003l\x1b[?1006l\x1b[?5l";
    try std.testing.expect((try terminal.feed(invert)).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?")).stateChanged());
    try std.testing.expect((try terminal.feed("r")).stateChanged());

    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed(
        "\x1b[20$p\x1b[4$p" ++
            "\x1b[?8$p\x1b[?2004$p\x1b[?1004$p\x1b[?2031$p\x1b[?5522$p\x1b[?2048$p" ++
            "\x1b[?1$p\x1b[?25$p\x1b[?7$p\x1b[?1003$p\x1b[?1006$p\x1b[?5$p",
    )).stateChanged());
    try std.testing.expectEqualStrings(
        "\x1b[20;1$y\x1b[4;1$y" ++
            "\x1b[?8;2$y\x1b[?2004;1$y\x1b[?1004;1$y\x1b[?2031;1$y" ++
            "\x1b[?5522;0$y\x1b[?2048;1$y\x1b[?1;1$y\x1b[?25;2$y" ++
            "\x1b[?7;2$y\x1b[?1003;1$y\x1b[?1006;1$y\x1b[?5;1$y",
        pendingOutput(&terminal),
    );
    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b[?r")).stateChanged());
    // Restoring an enabled mode2048 repeats its mandatory current-size report.
    try std.testing.expect(std.mem.startsWith(u8, pendingOutput(&terminal), "\x1b[48;"));
    try consumeReplies(&terminal);

    try std.testing.expect((try terminal.feed("\x1bc")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?r")).stateChanged());
    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b[?8$p\x1b[?25$p\x1b[?7$p")).stateChanged());
    try std.testing.expectEqualStrings(
        "\x1b[?8;2$y\x1b[?25;2$y\x1b[?7;2$y",
        pendingOutput(&terminal),
    );
}

test "individual DEC mode saves retain every implemented mode without saturation" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 4);
    defer terminal.deinit();

    const modes = [_]u16{
        1,    3,    5,    6,    7,    8,    9,    12,   25,   45,
        47,   66,   69,   1045, 1047, 1049, 1000, 1002, 1003, 1004,
        1005, 1006, 1015, 1016, 2004, 2026, 2031, 2048, 5522,
    };
    var changed_count: usize = 0;
    for (modes) |mode| {
        var bytes: [24]u8 = undefined;
        const command = try std.fmt.bufPrint(&bytes, "\x1b[?{d}s", .{mode});
        const first = try terminal.feed(command);
        changed_count += @intFromBool(first.stateChanged());
        const second = try terminal.feed(command);
        try std.testing.expect(!second.stateChanged());
    }
    try std.testing.expectEqual(@as(usize, 4), changed_count);
    try std.testing.expect(!(try terminal.feed("\x1b[?9999s\x1b[?9999r")).stateChanged());

    try std.testing.expect((try terminal.feed("\x1b[?5522h\x1b[?5522r")).stateChanged());
    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b[?5522$p")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?5522;0$y", pendingOutput(&terminal));

    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b[?1;7;25h")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?1;7;25h")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?1;7;25l")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?1;7;25l")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?1$p\x1b[?7$p\x1b[?25$p")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?1;2$y\x1b[?7;2$y\x1b[?25;2$y", pendingOutput(&terminal));
}

test "Kitty key fields preserve empty alternates locks and committed text" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    var scratch: Terminal.InputScratch = .{};
    write(&terminal, "\x1b[=31u");

    var encoded = try terminal.encodeInput(std.testing.allocator, &scratch, .{
        .key = .{
            .key = try Terminal.Key.initUnicode('a'),
            .mods = .{ .super = true, .caps_lock = true, .num_lock = true },
            .alternate = 'q',
            .legacy_text = "\x1b\x01",
            .text = "éx",
        },
    });
    defer encoded.deinit();
    try std.testing.expectEqualStrings("\x1b[97::113;201;233:120u", encoded.bytes);
    try std.testing.expectError(error.InvalidText, terminal.encodeInput(
        std.testing.allocator,
        &scratch,
        .{ .key = .{
            .key = try Terminal.Key.initUnicode('a'),
            .legacy_text = "\x01",
            .text = "\x01",
        } },
    ));

    write(&terminal, "\x1b[=16u");
    var undefined_text_only = try terminal.encodeInput(
        std.testing.allocator,
        &scratch,
        .{ .key = .{
            .key = try Terminal.Key.initUnicode('a'),
            .legacy_text = "legacy",
            .text = "committed",
        } },
    );
    defer undefined_text_only.deinit();
    try std.testing.expectEqualStrings("legacy", undefined_text_only.bytes);
}

test "Kitty event reporting preserves legacy controls until all-key mode" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    var scratch: Terminal.InputScratch = .{};
    write(&terminal, "\x1b[=2u");

    var enter_press = try terminal.encodeInput(std.testing.allocator, &scratch, .{
        .key = .{ .key = .{ .named = .enter } },
    });
    defer enter_press.deinit();
    try std.testing.expectEqualStrings("\r", enter_press.bytes);
    var enter_release = try terminal.encodeInput(std.testing.allocator, &scratch, .{
        .key = .{ .key = .{ .named = .enter }, .action = .release },
    });
    defer enter_release.deinit();
    try std.testing.expectEqualStrings("", enter_release.bytes);
    var shift = try terminal.encodeInput(std.testing.allocator, &scratch, .{
        .key = .{ .key = .{ .named = .left_shift } },
    });
    defer shift.deinit();
    try std.testing.expectEqualStrings("", shift.bytes);

    write(&terminal, "\x1b[=10u");
    var reported_shift = try terminal.encodeInput(std.testing.allocator, &scratch, .{
        .key = .{ .key = .{ .named = .left_shift }, .mods = .{ .shift = true } },
    });
    defer reported_shift.deinit();
    try std.testing.expectEqualStrings("\x1b[57441;2u", reported_shift.bytes);
}

test "focus reports are gated by DECSET 1004" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 3, 8);
    defer terminal.deinit();

    try std.testing.expectEqualStrings("", encodeFocusIn(&terminal));
    try std.testing.expectEqualStrings("", encodeFocusOut(&terminal));
    write(&terminal, "\x1b[?1004h");
    try std.testing.expectEqualStrings("\x1b[I", encodeFocusIn(&terminal));
    try std.testing.expectEqualStrings("\x1b[O", encodeFocusOut(&terminal));
    write(&terminal, "\x1b[?1004l");
    try std.testing.expectEqualStrings("", encodeFocusIn(&terminal));
}

test "terminal paste encoding is gated by DECSET 2004" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 3, 8);
    defer terminal.deinit();

    var plain = try terminal.encodeInput(allocator, &encode_scratch, .{ .paste = "paste" });
    defer plain.deinit();
    try std.testing.expectEqualStrings("paste", plain.bytes);
    write(&terminal, "\x1b[?2004h");
    var bracketed = try terminal.encodeInput(allocator, &encode_scratch, .{ .paste = "paste" });
    defer bracketed.deinit();
    try std.testing.expectEqualStrings("\x1b[200~paste\x1b[201~", bracketed.bytes);
    write(&terminal, "\x1b[?2004l");
    var plain_again = try terminal.encodeInput(allocator, &encode_scratch, .{ .paste = "paste" });
    defer plain_again.deinit();
    try std.testing.expectEqualStrings("paste", plain_again.bytes);
}

test "Kitty caller-coordinated modes retain exact state reports and color notifications" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 3, 8);
    defer terminal.deinit();

    try std.testing.expect(!(try terminal.reportColorSchemePreference(.dark)));
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));

    try std.testing.expect((try terminal.feed("\x1b[?2031h\x1b[?5522h")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?199")).stateChanged());
    try std.testing.expect((try terminal.feed("97h")).stateChanged());
    try std.testing.expect(terminal.colorPreferenceNotifications());
    try std.testing.expect(terminal.pasteEvents());
    try std.testing.expect(terminal.termiosSignals());
    try std.testing.expect(!(try terminal.feed("\x1b[?2031h\x1b[?5522h\x1b[?19997h")).stateChanged());

    try std.testing.expect((try terminal.feed("\x1b[?2031$p\x1b[?5522$p\x1b[?19997$p")).stateChanged());
    try std.testing.expectEqualStrings(
        "\x1b[?2031;1$y\x1b[?5522;0$y\x1b[?19997;0$y",
        pendingOutput(&terminal),
    );
    try consumeReplies(&terminal);

    try std.testing.expect((try terminal.feed("\x1b G")).stateChanged());
    try std.testing.expect(try terminal.reportColorSchemePreference(.dark));
    try std.testing.expect(try terminal.reportColorSchemePreference(.light));
    try std.testing.expectEqualStrings("\x1b[?997;1n\x1b[?997;2n", pendingOutput(&terminal));
    try consumeReplies(&terminal);

    try std.testing.expect((try terminal.feed("\x1b[?2031;5522;19997s")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?2031l\x1b[?5522l\x1b[?19997l")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?2031;5522;19997r")).stateChanged());
    try std.testing.expect(terminal.colorPreferenceNotifications());
    try std.testing.expect(terminal.pasteEvents());
    try std.testing.expect(!terminal.termiosSignals());

    const fill = try reply_fill.fill(&terminal, allocator, expected_reply_bytes, false);
    defer allocator.free(fill);
    try std.testing.expectError(error.ReplyLimit, terminal.reportColorSchemePreference(.dark));
    try std.testing.expectEqual(fill.len, pendingOutput(&terminal).len);
    try std.testing.expect(terminal.colorPreferenceNotifications());

    try std.testing.expect((try terminal.feed("\x1bc")).stateChanged());
    try std.testing.expect(!terminal.colorPreferenceNotifications());
    try std.testing.expect(!terminal.pasteEvents());
    try std.testing.expect(!terminal.termiosSignals());
}

test "Kitty color-preference queries retain ordered intent and transactional replies" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 3, 8);
    defer terminal.deinit();

    try std.testing.expect(!(try terminal.feed("\x1b[?99")).stateChanged());
    try std.testing.expect((try terminal.feed("6n\x9b?996n")).stateChanged());
    try std.testing.expectEqual(@as(u8, 2), terminal.consequenceCount());
    try std.testing.expectEqual(@as(u64, 1), terminal.consequenceHead().?.color_preference_query.id);
    try std.testing.expectError(
        error.StaleColorPreferenceQuery,
        terminal.replyColorPreference(2, .dark),
    );

    const fill = try reply_fill.fill(&terminal, allocator, expected_reply_bytes, false);
    defer allocator.free(fill);
    try std.testing.expectError(
        error.ReplyLimit,
        terminal.replyColorPreference(1, .dark),
    );
    try std.testing.expectEqualSlices(u8, fill, pendingOutput(&terminal));
    try std.testing.expectEqual(@as(u64, 1), terminal.consequenceHead().?.color_preference_query.id);

    try consumeReplies(&terminal);
    try terminal.replyColorPreference(1, .dark);
    try std.testing.expectEqualStrings("\x1b[?997;1n", pendingOutput(&terminal));
    try std.testing.expectEqual(@as(u64, 2), terminal.consequenceHead().?.color_preference_query.id);
    try std.testing.expectEqual(@as(u8, 1), terminal.consequenceCount());

    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1bc\x1b G\x1b[?1049h\x1b[?1049l")).stateChanged());
    try terminal.resize(4, 10);
    try terminal.replyColorPreference(2, .light);
    try std.testing.expectEqualStrings("\x1b[?997;2n", pendingOutput(&terminal));
    try std.testing.expect(terminal.consequenceHead() == null);

    try consumeReplies(&terminal);
    for (0..expected_color_preference_query_capacity) |_| {
        try std.testing.expect((try terminal.feed("\x1b[?996n")).stateChanged());
    }
    try std.testing.expectEqual(expected_color_preference_query_capacity, terminal.consequenceCount());
    const head_before_full = terminal.consequenceHead().?.color_preference_query.id;
    try std.testing.expectError(error.ConsequencePressure, terminal.feed("\x1b[?996n"));
    try std.testing.expectEqual(head_before_full, terminal.consequenceHead().?.color_preference_query.id);
    try std.testing.expectEqual(expected_color_preference_query_capacity, terminal.consequenceCount());

    for (0..expected_color_preference_query_capacity) |offset| {
        const generation = terminal.consequenceHead().?.color_preference_query.id;
        try std.testing.expectEqual(head_before_full + @as(u64, @intCast(offset)), generation);
        try terminal.replyColorPreference(generation, .dark);
        try consumeReplies(&terminal);
    }
    try std.testing.expect(terminal.consequenceHead() == null);
    try std.testing.expect(!(try terminal.feed("\x1b[?996;1n")).stateChanged());
    try std.testing.expect(terminal.consequenceHead() == null);
    try std.testing.expectError(
        error.StaleColorPreferenceQuery,
        terminal.replyColorPreference(head_before_full - 1, .dark),
    );
}

test "iTerm2 caller-coordinated input modes retain reports and terminal lifetime" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 3, 8);
    defer terminal.deinit();

    try std.testing.expect(!terminal.alternateScroll());
    try std.testing.expect(!terminal.metaSendsEscape());
    try std.testing.expect(!terminal.reportKeyUp());

    try std.testing.expect(!(try terminal.feed("\x1b[?100")).stateChanged());
    try std.testing.expect((try terminal.feed("7h\x1b[?1036h\x1b[?1337h")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?1007h\x1b[?1036h\x1b[?1337h")).stateChanged());
    try std.testing.expect(terminal.alternateScroll());
    try std.testing.expect(terminal.metaSendsEscape());
    try std.testing.expect(terminal.reportKeyUp());

    var scratch: Terminal.InputScratch = .{};
    var meta = try terminal.encodeInput(allocator, &scratch, .{ .key = .{
        .key = try Terminal.Key.initUnicode('é'),
        .mods = .{ .alt = true },
        .legacy_text = "é",
    } });
    defer meta.deinit();
    try std.testing.expectEqualStrings("\x1bé", meta.bytes);
    var plain = try terminal.encodeInput(allocator, &scratch, .{ .key = .{
        .key = try Terminal.Key.initUnicode('é'),
        .legacy_text = "é",
    } });
    defer plain.deinit();
    try std.testing.expectEqualStrings("é", plain.bytes);
    const oversized = @as([@sizeOf(Terminal.InputScratch)]u8, @splat('x'));
    try std.testing.expectError(error.KeyTextLimit, terminal.encodeInput(
        allocator,
        &scratch,
        .{ .key = .{
            .key = try Terminal.Key.initUnicode('x'),
            .mods = .{ .alt = true },
            .legacy_text = &oversized,
        } },
    ));

    try std.testing.expect((try terminal.feed("\x1b[?1007$p\x1b[?1036$p\x1b[?1337$p")).stateChanged());
    try std.testing.expectEqualStrings(
        "\x1b[?1007;1$y\x1b[?1036;1$y\x1b[?1337;1$y",
        pendingOutput(&terminal),
    );
    try consumeReplies(&terminal);

    try std.testing.expect((try terminal.feed("\x1b[?1047h")).stateChanged());
    try terminal.resize(4, 10);
    try std.testing.expect(terminal.alternateScroll());
    try std.testing.expect(terminal.metaSendsEscape());
    try std.testing.expect(terminal.reportKeyUp());

    try std.testing.expect((try terminal.feed("\x1b[?1036l\x1b[?1036$p")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?1036;2$y", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    var disabled = try terminal.encodeInput(allocator, &scratch, .{ .key = .{
        .key = try Terminal.Key.initUnicode('a'),
        .mods = .{ .alt = true },
        .legacy_text = "a",
    } });
    defer disabled.deinit();
    try std.testing.expectEqualStrings("a", disabled.bytes);

    try std.testing.expect((try terminal.feed("\x1bc")).stateChanged());
    try std.testing.expect(!terminal.alternateScroll());
    try std.testing.expect(!terminal.metaSendsEscape());
    try std.testing.expect(!terminal.reportKeyUp());
}

test "input mode category preserves encoding gates screen stacks and reset lifetime" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 3, 8);
    defer terminal.deinit();
    var scratch: Terminal.InputScratch = .{};

    try std.testing.expect(!(try terminal.feed("\x1b[?1")).stateChanged());
    try std.testing.expect((try terminal.feed("h\x1b=\x1b[?1004h\x1b[?1003h\x1b[?1016h\x1b[?2004h\x1b[?8l")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?1h\x1b=\x1b[?1004h\x1b[?1003h\x1b[?1016h\x1b[?2004h\x1b[?8l")).stateChanged());
    try std.testing.expectEqualStrings("\x1bOA", encodeKey(&terminal, .{ .named = .up }, .{}));
    try std.testing.expectEqualStrings("\x1bOk", encodeKey(&terminal, .{ .named = .keypad_add }, .{}));
    try std.testing.expectEqualStrings("\x1b[I", encodeFocusIn(&terminal));
    try std.testing.expectEqualStrings("\x1b[O", encodeFocusOut(&terminal));
    try std.testing.expectEqualStrings("\x1b[<16;320;240M", encodeMouse(&terminal, .{
        .kind = .press,
        .button = .left,
        .row = 1,
        .col = 2,
        .pixel_x = 319,
        .pixel_y = 239,
        .mod = .{ .control = true },
        .buttons_down = 1,
    }));

    var paste = try terminal.encodeInput(allocator, &scratch, .{ .paste = "x\x00y" });
    defer paste.deinit();
    try std.testing.expectEqualStrings("\x1b[200~x\x00y\x1b[201~", paste.bytes);
    var repeat = try terminal.encodeInput(allocator, &scratch, .{ .key = .{
        .key = try Terminal.Key.initUnicode('a'),
        .action = .repeat,
        .legacy_text = "a",
    } });
    defer repeat.deinit();
    try std.testing.expectEqualStrings("", repeat.bytes);

    try std.testing.expect(!(try terminal.feed("\x1b[=3")).stateChanged());
    try std.testing.expect((try terminal.feed("u")).stateChanged());
    var release = try terminal.encodeInput(allocator, &scratch, .{ .key = .{
        .key = .{ .named = .up },
        .action = .release,
    } });
    defer release.deinit();
    try std.testing.expectEqualStrings("\x1b[1;1:3A", release.bytes);

    try std.testing.expect((try terminal.feed("\x1b[?1049h")).stateChanged());
    var alternate_release = try terminal.encodeInput(allocator, &scratch, .{ .key = .{
        .key = .{ .named = .up },
        .action = .release,
    } });
    defer alternate_release.deinit();
    try std.testing.expectEqualStrings("", alternate_release.bytes);
    try std.testing.expect((try terminal.feed("\x1b[?1049l\x1bc")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[A", encodeKey(&terminal, .{ .named = .up }, .{}));
    try std.testing.expectEqualStrings("+", encodeKey(&terminal, .{ .named = .keypad_add }, .{}));
    try std.testing.expectEqualStrings("", encodeFocusIn(&terminal));
}

test "report queries append pending caller output" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    write(&terminal, "\x1b[2;3H\x1b[5n\x1b[6n\x1b[c\x1b[>c\x1b[>0q\x1b[#S");
    try std.testing.expectEqualStrings("\x1b[0n\x1b[2;3R\x1b[?62;22c\x1b[>1;10;0c\x1bP>|howl-vt dev\x1b\\\x1b[0;0#S", pendingOutput(&terminal));

    try consumeReplies(&terminal);
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));
}

test "pinned Kitty XTVERSION rejects excess operands without replying or changing graphics" {
    // Frozen Kitty vt-parser.c:1366-1368 uses CALL_CSI_HANDLER1 on CSI > Ps q;
    // pinned libvterm and iTerm2 instead ignore supplied extra parameters.
    const image = "\x1b_Ga=T,f=32,s=1,v=1,i=95,C=1;AQIDBA==\x1b\\";
    for ([_][]const u8{
        "\x1b[>0;9q", "\x1b[>0;0q", "\x1b[>0;;q",   "\x1b[>0:9q",
        "\x9b>0;9q",  "\x1b[>;0q",  "\x1b[>0;9;1q", "\x1b[>0;9;q",
    }) |invalid| {
        var terminal = try Terminal.initWithHistory(std.testing.allocator, 4, 20, 4);
        defer terminal.deinit();
        try terminal.setCellPixelSize(1, 1);
        try feed(&terminal, "\x1b[1;1HABCDEFGHIJKLMNOPQRST\x1b[2;1HBBBBBBBB\x1b[3;6H" ++ image ++ "\x1b[2;3H");
        // Consume the Kitty graphics upload acknowledgement, then use a
        // known status reply as an exact retained FIFO sentinel.
        try consumeReplies(&terminal);
        try feed(&terminal, "\x1b[5n");
        try std.testing.expectEqualStrings("\x1b[0n", pendingOutput(&terminal));
        const before = terminal.semanticView(0);
        const sequence = terminal.semanticSequence();
        const edit = terminal.observation().structuralEditGeneration();
        const cells = [_]@TypeOf(before.cellInfoAt(0, 0)){
            before.cellInfoAt(0, 0), before.cellInfoAt(1, 2), before.cellInfoAt(2, 0), before.cellInfoAt(3, 0),
        };
        const graphics = terminal.images(0);
        try std.testing.expectEqual(@as(usize, 1), graphics.placementCount());
        const placement = graphics.placement(0).?;
        const images_before = graphics.imageCount();
        const generation = graphics.generation;
        const content_generation = graphics.content_generation;

        try std.testing.expect(!(try terminal.feed(invalid[0 .. invalid.len - 1])).stateChanged());
        try std.testing.expect(!(try terminal.feed(invalid[invalid.len - 1 ..])).stateChanged());
        const after = terminal.semanticView(0);
        try std.testing.expectEqual(sequence, terminal.semanticSequence());
        try std.testing.expectEqual(before.cursor_row, after.cursor_row);
        try std.testing.expectEqual(before.cursor_col, after.cursor_col);
        try std.testing.expectEqual(before.history_count, after.history_count);
        try std.testing.expectEqual(edit, terminal.observation().structuralEditGeneration());
        try std.testing.expectEqualDeep(cells[0], after.cellInfoAt(0, 0));
        try std.testing.expectEqualDeep(cells[1], after.cellInfoAt(1, 2));
        try std.testing.expectEqualDeep(cells[2], after.cellInfoAt(2, 0));
        try std.testing.expectEqualDeep(cells[3], after.cellInfoAt(3, 0));
        try std.testing.expectEqual(images_before, terminal.images(0).imageCount());
        try std.testing.expectEqual(@as(usize, 1), terminal.images(0).placementCount());
        try std.testing.expectEqual(placement.row, terminal.images(0).placement(0).?.row);
        try std.testing.expectEqual(placement.col, terminal.images(0).placement(0).?.col);
        try std.testing.expectEqual(generation, terminal.images(0).generation);
        try std.testing.expectEqual(content_generation, terminal.images(0).content_generation);
        try std.testing.expectEqualStrings("\x1b[0n", pendingOutput(&terminal));

        // One legal XTVERSION still appends behind the existing reply;
        // malformed query admission must not poison future input.
        try std.testing.expect((try terminal.feed("\x1b[>0q")).stateChanged());
        try std.testing.expectEqualStrings("\x1b[0n\x1bP>|howl-vt dev\x1b\\", pendingOutput(&terminal));
        try consumeReplies(&terminal);
    }

    for ([_][]const u8{
        "\x1b[>q", "\x1b[>0q", "\x1b[>0;q", "\x1b[>;q", "\x9b>q", "\x9b>0q",
    }) |valid| {
        var terminal = try Terminal.init(std.testing.allocator, 2, 8);
        defer terminal.deinit();
        try std.testing.expect((try terminal.feed(valid)).stateChanged());
        try std.testing.expectEqualStrings("\x1bP>|howl-vt dev\x1b\\", pendingOutput(&terminal));
    }

    // A syntactically valid but nonzero version request stays silent.
    for ([_][]const u8{ "\x1b[>7q", "\x1b[>7;q", "\x9b>7q" }) |unsupported| {
        var terminal = try Terminal.init(std.testing.allocator, 2, 8);
        defer terminal.deinit();
        try std.testing.expect(!(try terminal.feed(unsupported)).stateChanged());
        try std.testing.expectEqualStrings("", pendingOutput(&terminal));
    }

    // A rejected query cannot eat last-column deferred wrap.
    for ([_][]const u8{ "\x1b[>0;9q", "\x9b>0;9q" }) |invalid| {
        var terminal = try Terminal.init(std.testing.allocator, 2, 8);
        defer terminal.deinit();
        try feed(&terminal, "\x1b[1;8H!");
        const sequence = terminal.semanticSequence();
        try std.testing.expect(!(try terminal.feed(invalid)).stateChanged());
        try std.testing.expectEqual(sequence, terminal.semanticSequence());
        try feed(&terminal, "X");
        try std.testing.expectEqual(@as(u21, '!'), terminal.semanticView(0).cellAt(0, 7));
        try std.testing.expectEqual(@as(u21, 'X'), terminal.semanticView(0).cellAt(1, 0));
    }
}

test "device and status queries retain exact scalar transcripts and origin coordinates" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 6, 10);
    defer terminal.deinit();

    try feed(&terminal, "\x1b[");
    try feed(&terminal, "c\x1b[>0");
    try feed(&terminal, "c\x1b[=c\x1b[5n");
    try std.testing.expectEqualStrings(
        "\x1b[?62;22c\x1b[>1;10;0c\x1bP!|00000000\x1b\\\x1b[0n",
        pendingOutput(&terminal),
    );

    try consumeReplies(&terminal);
    write(&terminal, "\x1b[2;5r\x1b[?69h\x1b[3;8s\x1b[?6h\x1b[2;3H\x1b[6n\x1b[?5n\x1b[?6n");
    try std.testing.expectEqualStrings("\x1b[2;3R\x1b[0n\x1b[?2;3;1R", pendingOutput(&terminal));
    const view = visibleView(&terminal, 0);
    try std.testing.expectEqual(@as(u16, 2), view.cursor_row);
    try std.testing.expectEqual(@as(u16, 4), view.cursor_col);

    try consumeReplies(&terminal);
    const malformed = try terminal.feed(
        "\x1b[1c\x1b[>1c\x1b[=1c\x1b[5;6n\x1b[?6;7n\x1b[6;7$p\x1b[?6;7$p\x1b[0;1x\x1b[?9999n" ++
            "\x1b[0$c\x1b[>0$c\x1b[=0$c\x1b[5$n\x1b[?6$n\x1b[?6$#p\x1b[0$x",
    );
    try std.testing.expect(!malformed.stateChanged());
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));

    const unknown = try terminal.feed("\x1b[?9999$p\x1b[0x\x1b[1x\x1b[2x");
    try std.testing.expect(unknown.stateChanged());
    try std.testing.expectEqualStrings(
        "\x1b[?9999;0$y\x1b[2;1;1;128;128;1;0x\x1b[3;1;1;128;128;1;0x",
        pendingOutput(&terminal),
    );
}

test "cursor reports bound restored positions against changed origin margins" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 8, 12);
    defer terminal.deinit();

    write(&terminal, "\x1b[?69h\x1b[2;6r\x1b[2;8s\x1b[?6h\x1b[2;2H\x1b7");
    write(&terminal, "\x1b[5;8r\x1b[7;12s\x1b8\x1b[6n\x1b[?6n");

    const view = visibleView(&terminal, 0);
    try std.testing.expectEqual(@as(u16, 4), view.cursor_row);
    try std.testing.expectEqual(@as(u16, 2), view.cursor_col);
    try std.testing.expectEqualStrings("\x1b[1;1R\x1b[?1;1;1R", pendingOutput(&terminal));
}

test "report query limit fails without partial pending output" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    const fill_len = expected_reply_bytes - 3;
    const fill = try reply_fill.fill(&terminal, allocator, fill_len, false);
    defer allocator.free(fill);

    try std.testing.expectError(error.ReplyLimit, feed(&terminal, "\x1b[5n"));
    try std.testing.expectEqual(fill_len, pendingOutput(&terminal).len);

    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b[");
    try feed(&terminal, "5n");
    try std.testing.expectEqualStrings("\x1b[0n", pendingOutput(&terminal));

    try consumeReplies(&terminal);
    const refill = try reply_fill.fill(&terminal, allocator, fill_len, false);
    defer allocator.free(refill);
    try std.testing.expectError(error.ReplyLimit, feed(&terminal, "\x1bP$qr\x1b\\"));
    try std.testing.expectEqual(fill_len, pendingOutput(&terminal).len);

    try consumeReplies(&terminal);
    try feed(&terminal, "\x1bP$q");
    try feed(&terminal, "r\x1b\\");
    try std.testing.expectEqualStrings("\x1bP1$r1;4r\x1b\\", pendingOutput(&terminal));
}

test "S7C1T and S8C1T serialize mixed replies through one bounded owner" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 3, 8);
    defer terminal.deinit();
    try terminal.setCellPixelSize(9, 18);

    write(&terminal, "\x1b]4;1;#010203\x1b\\");
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b ");
    try feed(&terminal, "G\x1b[5n\x1bP$qr\x1b\\\x1b]4;1;?\x1b\\\x1b[?u\x1b]1337;ReportCellSize\x07");
    try std.testing.expectEqualStrings(
        "\x9b0n\x901$r1;3r\x9c\x9d4;1;rgb:0101/0202/0303\x9c" ++
            "\x1b[?0u\x1b]1337;ReportCellSize=18;9;1\x1b\\",
        pendingOutput(&terminal),
    );

    try consumeReplies(&terminal);
    write(&terminal, "\x1b7");
    try feed(&terminal, "\x1b ");
    try feed(&terminal, "F\x1b8\x1b[5n");
    try std.testing.expectEqualStrings("\x1b[0n", pendingOutput(&terminal));

    try consumeReplies(&terminal);
    write(&terminal, "\x1b G\x1bc\x1b[5n");
    try std.testing.expectEqualStrings("\x1b[0n", pendingOutput(&terminal));
}

test "fragmented mixed report families preserve order and per-query rollback" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();
    try terminal.setCellPixelSize(9, 18);

    write(&terminal, "\x1b[2;3H\x1b G");
    try consumeReplies(&terminal);
    const request =
        "\x1bZ\x9b?c\x9b=c\x9b5n\x9b6n\x9b?6n\x9b?7$p\x9b4$p" ++
        "\x90$qr\x9c\x90+q436f\x9c\x9b>0q\x9b18t" ++
        "\x9d1337;ReportCellSize\x9c";
    var offset: usize = 0;
    var completed_queries: usize = 0;
    while (offset < request.len) : (offset += 1) {
        const summary = try terminal.feed(request[offset .. offset + 1]);
        if (summary.stateChanged()) completed_queries += 1;
    }
    try std.testing.expectEqual(@as(usize, 12), completed_queries);
    try std.testing.expectEqualStrings(
        "\x9b?62;22c\x90!|00000000\x9c" ++
            "\x9b0n\x9b2;3R\x9b?2;3;1R\x9b?7;1$y\x9b4;2$y" ++
            "\x901$r1;4r\x9c\x901+r436f=323536\x9c" ++
            "\x90>|howl-vt dev\x9c\x9b8;4;8t" ++
            "\x1b]1337;ReportCellSize=18;9;1\x1b\\",
        pendingOutput(&terminal),
    );

    try consumeReplies(&terminal);
    const fill = try reply_fill.fill(&terminal, allocator, expected_reply_bytes - 6, true);
    defer allocator.free(fill);
    try std.testing.expectError(error.ReplyLimit, terminal.feed("\x9b5n\x9b6n"));
    try std.testing.expectEqual(fill.len + 3, pendingOutput(&terminal).len);
    try std.testing.expectEqualSlices(u8, fill, pendingOutput(&terminal)[0..fill.len]);
    try std.testing.expectEqualStrings("\x9b0n", pendingOutput(&terminal)[fill.len..]);
}

test "terminal size reports use exact current cell and pixel dimensions" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 3, 5);
    defer terminal.deinit();

    try feed(&terminal, "\x1b[1");
    try feed(&terminal, "8t");
    try std.testing.expectEqualStrings("\x1b[8;3;5t", pendingOutput(&terminal));

    try consumeReplies(&terminal);
    try std.testing.expect(!(try terminal.feed("\x1b[14t\x1b[16t")).stateChanged());
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));

    try terminal.setCellPixelSize(9, 17);
    try terminal.resize(4, 7);
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b G\x9b14");
    try feed(&terminal, ";0t\x9b16;0t\x9b18;0t");
    try std.testing.expectEqualStrings(
        "\x9b4;68;63t\x9b6;17;9t\x9b8;4;7t",
        pendingOutput(&terminal),
    );

    try consumeReplies(&terminal);
    try feed(&terminal, "\x1bc");
    try feed(&terminal, "\x1b[14;2t\x1b[16t\x1b[18t");
    try std.testing.expectEqualStrings(
        "\x1b[4;68;63t\x1b[6;17;9t\x1b[8;4;7t",
        pendingOutput(&terminal),
    );

    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b[14;0;0t\x1b[16;-1t\x1b[19t");
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));

    const fill = try reply_fill.fill(&terminal, allocator, expected_reply_bytes - 1, false);
    defer allocator.free(fill);
    try std.testing.expectError(error.ReplyLimit, feed(&terminal, "\x1b[18t"));
    try std.testing.expectEqualSlices(u8, fill, pendingOutput(&terminal));
}

test "container controls retain ordered bounded caller requests and lifetime" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 3, 5);
    defer terminal.deinit();

    try std.testing.expect((try terminal.feed(
        "\x1b[3;2147483647;42t\x1b[8;80;132t\x1b[11t\x1b[13t",
    )).stateChanged());
    try std.testing.expectEqual(@as(u8, 4), terminal.consequenceCount());
    var occurrence = terminal.consequenceHead().?.container;
    try std.testing.expectEqual(@as(u64, 1), occurrence.generation);
    switch (occurrence.request) {
        .move => |position| {
            try std.testing.expectEqual(@as(u32, 2147483647), position.x);
            try std.testing.expectEqual(@as(u32, 42), position.y);
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectError(error.StaleConsequence, terminal.consumeConsequence(2));
    try std.testing.expectError(
        error.ContainerReplyMismatch,
        terminal.replyContainer(1, .{ .position = .{ .x = 1, .y = 2 } }),
    );
    try terminal.consumeConsequence(1);

    occurrence = terminal.consequenceHead().?.container;
    try std.testing.expectEqual(@as(u64, 2), occurrence.generation);
    switch (occurrence.request) {
        .resize_cells => |size| {
            try std.testing.expectEqual(@as(u32, 80), size.rows);
            try std.testing.expectEqual(@as(u32, 132), size.cols);
        },
        else => return error.TestUnexpectedResult,
    }
    try terminal.consumeConsequence(2);
    try std.testing.expectError(error.ReplyRequired, terminal.consumeConsequence(3));
    try terminal.replyContainer(3, .{ .state = .normal });
    try consumeReplies(&terminal);
    occurrence = terminal.consequenceHead().?.container;
    try std.testing.expectEqual(@as(u64, 4), occurrence.generation);
    try std.testing.expectEqual(.report_position, std.meta.activeTag(occurrence.request));
    try std.testing.expectEqual(@as(u8, 1), terminal.consequenceCount());
    try terminal.replyContainer(4, .{ .position = .{ .x = 9, .y = 7 } });
    try consumeReplies(&terminal);
    try std.testing.expect(terminal.consequenceHead() == null);

    // Consume enough entries to wrap the fixed ring, then fill it exactly.
    for (0..20) |_| {
        try std.testing.expect((try terminal.feed("\x1b[1t")).stateChanged());
        try terminal.consumeConsequence(terminal.consequenceHead().?.container.generation);
    }
    for (0..expected_container_request_capacity) |index| {
        const x: u32 = @intCast(index + 1);
        var bytes: [32]u8 = undefined;
        const request = try std.fmt.bufPrint(&bytes, "\x1b[3;{d};{d}t", .{ x, x + 100 });
        try std.testing.expect((try terminal.feed(request)).stateChanged());
    }
    try std.testing.expectEqual(expected_container_request_capacity, terminal.consequenceCount());
    const head_before_full = terminal.consequenceHead().?.container;
    try std.testing.expectError(error.ConsequencePressure, terminal.feed("\x1b[2t"));
    try std.testing.expectEqual(
        head_before_full.generation,
        terminal.consequenceHead().?.container.generation,
    );
    for (0..expected_container_request_capacity) |index| {
        occurrence = terminal.consequenceHead().?.container;
        const x: u32 = @intCast(index + 1);
        switch (occurrence.request) {
            .move => |position| {
                try std.testing.expectEqual(x, position.x);
                try std.testing.expectEqual(x + 100, position.y);
            },
            else => return error.TestUnexpectedResult,
        }
        try terminal.consumeConsequence(occurrence.generation);
    }
    try std.testing.expect(terminal.consequenceHead() == null);

    try std.testing.expect(
        !(try terminal.feed("\x1b[4;10t\x1b[8;10;20;30t\x1b[3;-1;2t")).stateChanged(),
    );
    try std.testing.expect(!(try terminal.feed("\x1b[4;10")).stateChanged());
    try std.testing.expect((try terminal.feed("\x18;20t")).stateChanged());
    try std.testing.expect(terminal.consequenceHead() == null);

    try std.testing.expect((try terminal.feed("\x1b[2t")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1bc\x1b[?1049h\x1b[?1049l")).stateChanged());
    try terminal.resize(4, 7);
    occurrence = terminal.consequenceHead().?.container;
    try std.testing.expectEqual(.iconify, std.meta.activeTag(occurrence.request));
}

test "iTerm2 container operations retain exact bounded caller intent" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 3, 5);
    defer terminal.deinit();

    const first = "\x1b[1t\x9b2t\x1b[3;2147483647;";
    const second = "0t\x1b[4;42;84t\x1b[5t\x9b6t\x1b[8;100;200t\x1b[3t";
    try feed(&terminal, first);
    try std.testing.expectEqual(@as(u8, 2), terminal.consequenceCount());
    try feed(&terminal, second);

    const expected = [_]Terminal.ContainerRequest{
        .deiconify,
        .iconify,
        .{ .move = .{ .x = 2147483647, .y = 0 } },
        .{ .resize_pixels = .{ .height = 42, .width = 84 } },
        .raise,
        .lower,
        .{ .resize_cells = .{ .rows = 100, .cols = 200 } },
        .{ .move = .{ .x = 0, .y = 0 } },
    };
    try std.testing.expectEqual(@as(u8, expected.len), terminal.consequenceCount());

    // Repetition creates new ordered occurrences; terminal-state lifetime never consumes caller intent.
    try feed(&terminal, first);
    try feed(&terminal, second);
    try std.testing.expectEqual(@as(u8, expected.len * 2), terminal.consequenceCount());
    try std.testing.expect((try terminal.feed("\x1bc\x1b[?1049h\x1b[?1049l")).stateChanged());
    try terminal.resize(4, 7);
    for (0..2) |repetition| {
        for (expected, 1..) |request, offset| {
            const occurrence = terminal.consequenceHead().?.container;
            const generation = repetition * expected.len + offset;
            try std.testing.expectEqual(@as(u64, @intCast(generation)), occurrence.generation);
            try std.testing.expectEqualDeep(request, occurrence.request);
            try terminal.consumeConsequence(occurrence.generation);
        }
    }

    // The shared FIFO bound rejects the whole next occurrence without changing identity or queue state.
    for (0..expected_container_request_capacity) |_| try feed(&terminal, "\x1b[1t");
    const count_before_rejection = terminal.consequenceCount();
    const head_before_rejection = terminal.consequenceHead().?.container;
    const sequence_before_rejection = terminal.semanticSequence();
    try std.testing.expectError(error.ConsequencePressure, terminal.feed("\x1b[6t"));
    try std.testing.expectEqual(count_before_rejection, terminal.consequenceCount());
    try std.testing.expectEqualDeep(head_before_rejection, terminal.consequenceHead().?.container);
    try std.testing.expectEqual(sequence_before_rejection, terminal.semanticSequence());
    for (0..expected_container_request_capacity) |_| {
        const occurrence = terminal.consequenceHead().?.container;
        try std.testing.expectEqual(.deiconify, std.meta.activeTag(occurrence.request));
        try terminal.consumeConsequence(occurrence.generation);
    }

    try std.testing.expect(!(try terminal.feed(
        "\x1b[1;0t\x1b[2;0t\x1b[3;-1;2t\x1b[5;0t\x1b[6;0t\x1b[8;1t",
    )).stateChanged());
    try std.testing.expect(terminal.consequenceHead() == null);
}

test "application resize requests retain exact ordered caller intent" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 24, 80);
    defer terminal.deinit();

    try feed(&terminal, "\x1b[4;2147483647;");
    try std.testing.expect(terminal.consequenceHead() == null);
    try feed(&terminal, "0t\x9b8;0;2147483647t\x1b[4;7;9t");
    try std.testing.expectEqual(@as(u8, 3), terminal.consequenceCount());

    const expected = [_]Terminal.ContainerRequest{
        .{ .resize_pixels = .{ .height = 2147483647, .width = 0 } },
        .{ .resize_cells = .{ .rows = 0, .cols = 2147483647 } },
        .{ .resize_pixels = .{ .height = 7, .width = 9 } },
    };
    for (expected, 1..) |request, generation| {
        const occurrence = terminal.consequenceHead().?.container;
        try std.testing.expectEqual(@as(u64, @intCast(generation)), occurrence.generation);
        try std.testing.expectEqualDeep(request, occurrence.request);
        try terminal.consumeConsequence(occurrence.generation);
    }
    try std.testing.expect(terminal.consequenceHead() == null);

    // Repeated occurrences remain distinct, and terminal state lifetime does not consume caller intent.
    try feed(&terminal, "\x1b[8;12;34t\x1b[8;12;34t");
    try std.testing.expectEqual(@as(u8, 2), terminal.consequenceCount());
    try std.testing.expect((try terminal.feed("\x1bc\x1b[?1049h\x1b[?1049l")).stateChanged());
    try terminal.resize(30, 100);
    for (4..6) |generation| {
        const occurrence = terminal.consequenceHead().?.container;
        try std.testing.expectEqual(@as(u64, @intCast(generation)), occurrence.generation);
        try std.testing.expectEqual(@as(u32, 12), occurrence.request.resize_cells.rows);
        try std.testing.expectEqual(@as(u32, 34), occurrence.request.resize_cells.cols);
        try terminal.consumeConsequence(occurrence.generation);
    }

    try std.testing.expect(!(try terminal.feed(
        "\x1b[4;1t\x1b[4;-1;2t\x1b[4;1;2;3t\x1b[8;1t\x1b[8;1;-2t\x1b[8;1;2;3t",
    )).stateChanged());
    try std.testing.expect(terminal.consequenceHead() == null);
}

test "DEC cell dimension requests retain exact ordered caller intent" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 24, 80);
    defer terminal.deinit();

    try feed(&terminal, "\x1b[40*");
    try feed(&terminal, "|\x9b132$|\x1b[$|\x1b[0$|\x1b[80$|\x1b[255*|");
    try std.testing.expectEqual(@as(u8, 6), terminal.consequenceCount());

    const expected = [_]Terminal.ContainerRequest{
        .{ .resize_rows = 40 },
        .{ .resize_columns = .columns_132 },
        .{ .resize_columns = .columns_80 },
        .{ .resize_columns = .columns_80 },
        .{ .resize_columns = .columns_80 },
        .{ .resize_rows = 255 },
    };
    for (expected, 1..) |wanted, generation| {
        const occurrence = terminal.consequenceHead().?.container;
        try std.testing.expectEqual(@as(u64, @intCast(generation)), occurrence.generation);
        try std.testing.expectEqualDeep(wanted, occurrence.request);
        try terminal.consumeConsequence(occurrence.generation);
    }
    try std.testing.expect(terminal.consequenceHead() == null);

    try std.testing.expect(!(try terminal.feed(
        "\x1b[*|\x1b[0*|\x1b[256*|\x1b[42;1*|\x1b[81$|\x1b[80;1$|",
    )).stateChanged());
    try std.testing.expect(terminal.consequenceHead() == null);
}

test "container query replies require matching live intent and serialize transactionally" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 3, 5);
    defer terminal.deinit();

    try std.testing.expect((try terminal.feed("\x1b[11t\x1b[13t")).stateChanged());
    try std.testing.expectEqual(@as(u8, 2), terminal.consequenceCount());
    try std.testing.expectError(
        error.StaleContainerRequest,
        terminal.replyContainer(2, .{ .state = .normal }),
    );
    try std.testing.expectError(
        error.ContainerReplyMismatch,
        terminal.replyContainer(1, .{ .position = .{ .x = 1, .y = 2 } }),
    );
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));
    const sequence_before_reply = terminal.semanticSequence();
    try terminal.replyContainer(1, .{ .state = .iconified });
    try std.testing.expectEqualStrings("\x1b[2t", pendingOutput(&terminal));
    try std.testing.expect(terminal.semanticSequence() != sequence_before_reply);
    try std.testing.expectEqual(@as(u64, 2), terminal.consequenceHead().?.container.generation);
    try std.testing.expectEqual(@as(u8, 1), terminal.consequenceCount());
    try std.testing.expectError(
        error.StaleContainerRequest,
        terminal.replyContainer(1, .{ .state = .normal }),
    );

    try consumeReplies(&terminal);
    try terminal.replyContainer(2, .{ .position = .{ .x = std.math.maxInt(u32), .y = 42 } });
    try std.testing.expectEqualStrings("\x1b[3;4294967295;42t", pendingOutput(&terminal));

    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b G\x1b[19t")).stateChanged());
    try terminal.replyContainer(3, .{ .screen_cells = .{ .rows = 2160, .cols = 3840 } });
    try std.testing.expectEqualStrings("\x1b[9;2160;3840t", pendingOutput(&terminal));

    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b[20t")).stateChanged());
    try terminal.replyContainer(4, .{ .icon_title = "build" });
    try std.testing.expectEqualStrings("\x1b]Lbuild\x1b\\", pendingOutput(&terminal));

    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b[19t")).stateChanged());
    const fill = try reply_fill.fill(&terminal, allocator, expected_reply_bytes - 1, false);
    defer allocator.free(fill);
    try std.testing.expectError(
        error.ReplyLimit,
        terminal.replyContainer(5, .{ .screen_cells = .{ .rows = 1, .cols = 1 } }),
    );
    try std.testing.expectEqualSlices(u8, fill, pendingOutput(&terminal));
    try std.testing.expectEqual(@as(u64, 5), terminal.consequenceHead().?.container.generation);

    try consumeReplies(&terminal);
    try terminal.replyContainer(5, .{ .screen_cells = .{ .rows = 1, .cols = 1 } });
    try consumeReplies(&terminal);
    const oversized = try allocator.alloc(u8, expected_metadata_bytes + 1);
    defer allocator.free(oversized);
    @memset(oversized, 'x');
    try std.testing.expect((try terminal.feed("\x1b[20t")).stateChanged());
    try std.testing.expectError(
        error.ConsequenceLimit,
        terminal.replyContainer(6, .{ .icon_title = oversized }),
    );
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));
    try std.testing.expectEqual(@as(u64, 6), terminal.consequenceHead().?.container.generation);

    try terminal.replyContainer(6, .{ .icon_title = "ok" });
}

test "in-band resize mode emits transactional iTerm2 and Kitty reports" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 3, 5);
    defer terminal.deinit();

    try std.testing.expect((try terminal.feed("\x1b[?20")).stateChanged() == false);
    try std.testing.expect((try terminal.feed("48h")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[48;3;5;0;0t", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b[?2048h")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[48;3;5;0;0t", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b[?2048$p")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?2048;1$y", pendingOutput(&terminal));
    try consumeReplies(&terminal);

    try terminal.setCellPixelSize(9, 17);
    try terminal.resize(4, 7);
    try std.testing.expectEqualStrings("\x1b[48;4;7;68;63t", pendingOutput(&terminal));

    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b G")).stateChanged());
    try terminal.resize(2, 3);
    try std.testing.expectEqualStrings("\x9b48;2;3;34;27t", pendingOutput(&terminal));

    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b[?2048s\x1b[?2048l")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?2048r")).stateChanged());
    try std.testing.expectEqualStrings("\x9b48;2;3;34;27t", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try terminal.resize(3, 4);
    try std.testing.expectEqualStrings("\x9b48;3;4;51;36t", pendingOutput(&terminal));

    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b[!p")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?2048$p")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?2048;2$y", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try terminal.resize(4, 5);
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));
}

test "in-band resize report saturation preserves dimensions and pending output" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 3, 5);
    defer terminal.deinit();
    try terminal.setCellPixelSize(std.math.maxInt(u32), std.math.maxInt(u32));
    try std.testing.expect((try terminal.feed("\x1b[?2048h")).stateChanged());
    try consumeReplies(&terminal);

    const fill = try reply_fill.fill(&terminal, allocator, expected_reply_bytes - 1, false);
    defer allocator.free(fill);
    try std.testing.expectError(error.ReplyLimit, terminal.resize(std.math.maxInt(u16), std.math.maxInt(u16)));
    const view = terminal.semanticView(0);
    try std.testing.expectEqual(@as(u16, 3), view.rows);
    try std.testing.expectEqual(@as(u16, 5), view.cols);
    try std.testing.expectEqualSlices(u8, fill, pendingOutput(&terminal));
}

test "title stack retains exact bounded title lifecycle and report bytes" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 3, 5);
    defer terminal.deinit();

    try std.testing.expect(!(try terminal.feed("\x1b[22t")).stateChanged());
    try feed(&terminal, "\x1b]2;on");
    const first = try terminal.feed("e\x1b\\");
    try std.testing.expect(first.stateChanged() and first.titleChanged());

    const push_first = try terminal.feed("\x1b[22t");
    try std.testing.expect(push_first.stateChanged() and !push_first.titleChanged());
    try feed(&terminal, "\x1b]2;two\x07\x1b[22;2;0t\x1b]2;three\x1b\\");
    try std.testing.expect(!(try terminal.feed("\x1b[22;1t\x1b[23;1t")).stateChanged());

    const pop_second = try terminal.feed("\x1b[23;2;0t");
    try std.testing.expect(pop_second.stateChanged() and pop_second.titleChanged());
    try std.testing.expectEqualStrings("two", terminal.title().?);

    try feed(&terminal, "\x1bc");
    const pop_first = try terminal.feed("\x1b[23t");
    try std.testing.expect(pop_first.stateChanged() and pop_first.titleChanged());
    try std.testing.expectEqualStrings("one", terminal.title().?);
    try std.testing.expect(!(try terminal.feed("\x1b[23t")).stateChanged());

    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b G\x9b2");
    try feed(&terminal, "1t");
    try std.testing.expectEqualStrings("\x1b]lone\x1b\\", pendingOutput(&terminal));

    try consumeReplies(&terminal);
    const fill = try reply_fill.fill(&terminal, allocator, expected_reply_bytes - 2, false);
    defer allocator.free(fill);
    try std.testing.expectError(error.ReplyLimit, feed(&terminal, "\x9b21t"));
    try std.testing.expectEqualSlices(u8, fill, pendingOutput(&terminal));
}

test "eight-bit multipart reply limit rolls back every framing byte" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 3, 8);
    defer terminal.deinit();
    write(&terminal, "\x1b G\x1b[1;3;38;5;200m");

    const fill_len = expected_reply_bytes - 2;
    const fill = try reply_fill.fill(&terminal, allocator, fill_len, true);
    defer allocator.free(fill);

    try std.testing.expectError(error.ReplyLimit, feed(&terminal, "\x1bP$qm\x1b\\"));
    try std.testing.expectEqual(fill_len, pendingOutput(&terminal).len);
    try std.testing.expectEqualSlices(u8, fill, pendingOutput(&terminal));
}

test "ENQ default answerback is empty and printable space remains text" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 2, 8);
    defer terminal.deinit();

    write(&terminal, "A \x05B");

    try std.testing.expectEqualStrings("", pendingOutput(&terminal));
    const view = visibleView(&terminal, 0);
    try std.testing.expectEqual(@as(u16, 0), view.cursor_row);
    try std.testing.expectEqual(@as(u16, 3), view.cursor_col);
    try std.testing.expectEqual(@as(u21, 'A'), view.cellAt(0, 0));
    try std.testing.expectEqual(@as(u21, ' '), view.cellAt(0, 1));
    try std.testing.expectEqual(@as(u21, 'B'), view.cellAt(0, 2));
}

test "extended report queries append caller output" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 18);
    defer terminal.deinit();

    write(&terminal, "\x1bH\x1b[=c\x1b[\"v\x1b[0x\x1b[1x");

    try std.testing.expectEqualStrings("\x1bP!|00000000\x1b\\\x1b[4;18;1;1;1\"w\x1b[2;1;1;128;128;1;0x\x1b[3;1;1;128;128;1;0x", pendingOutput(&terminal));
}

test "ANSI mode queries and XTREPORTCOLORS append caller output" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    write(&terminal, "\x1b[2h\x1b[4h\x1b[12h\x1b[20h\x1b]30001\x1b\\\x1b[2$p\x1b[4$p\x1b[12$p\x1b[20$p\x1b[#R");
    try std.testing.expectEqualStrings("\x1b[2;1$y\x1b[4;1$y\x1b[12;1$y\x1b[20;1$y\x1b[0;1#Q", pendingOutput(&terminal));
}

test "terminal: pinned libvterm ignores DEC 1007 1016 and 5522 requests" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 10);
    defer terminal.deinit();

    // Pinned libvterm state.c::set_dec_mode has no case for these numbers,
    // while Howl implements alternate-wheel and SGR-pixel mouse, and
    // retains paste-event intent without advertising the incomplete exchange.
    write(&terminal, "\x1b[?1007$p\x1b[?1016$p\x1b[?5522$p");
    try std.testing.expectEqualStrings(
        "\x1b[?1007;2$y\x1b[?1016;2$y\x1b[?5522;0$y",
        pendingOutput(&terminal),
    );
    try consumeReplies(&terminal);
    try std.testing.expect(!terminal.alternateScroll());
    try std.testing.expect(!terminal.pasteEvents());

    try std.testing.expect(!(try terminal.feed("\x1b[?1007;1016;")).stateChanged());
    try std.testing.expect((try terminal.feed("5522h")).stateChanged());
    try std.testing.expect(terminal.alternateScroll());
    try std.testing.expect(terminal.pasteEvents());
    write(&terminal, "\x1b[?1007$p\x1b[?1016$p\x1b[?5522$p");
    try std.testing.expectEqualStrings(
        "\x1b[?1007;1$y\x1b[?1016;1$y\x1b[?5522;0$y",
        pendingOutput(&terminal),
    );
    try consumeReplies(&terminal);

    write(&terminal, "\x1b[?1007;1016;5522l\x1b[?1007$p\x1b[?1016$p\x1b[?5522$p");
    try std.testing.expectEqualStrings(
        "\x1b[?1007;2$y\x1b[?1016;2$y\x1b[?5522;0$y",
        pendingOutput(&terminal),
    );
    try std.testing.expect(!terminal.alternateScroll());
    try std.testing.expect(!terminal.pasteEvents());
}

test "terminal: DEC 69 95 1004 and 1007 retain explicit unprofiled mode values" {
    var terminal = try Terminal.init(std.testing.allocator, 5, 12);
    defer terminal.deinit();

    // Pinned iTerm2 gates mode 69 on VT level 400, mode 95 on level 500,
    // focus reporting on host consent, and alternate wheel on a host gate.
    // Howl has no hidden vendor emulation level or host admission callback.
    write(&terminal, "\x1b[?69$p\x1b[?95$p\x1b[?1004$p\x1b[?1007$p");
    try std.testing.expectEqualStrings(
        "\x1b[?69;2$y\x1b[?95;2$y\x1b[?1004;2$y\x1b[?1007;2$y",
        pendingOutput(&terminal),
    );
    try consumeReplies(&terminal);

    // A fragmented group commits each supported mode to its one owner.
    try std.testing.expect(!(try terminal.feed("\x1b[?69;95;1004;")).stateChanged());
    try std.testing.expect((try terminal.feed("1007h")).stateChanged());
    write(&terminal, "\x1b[?69$p\x1b[?95$p\x1b[?1004$p\x1b[?1007$p");
    try std.testing.expectEqualStrings(
        "\x1b[?69;1$y\x1b[?95;1$y\x1b[?1004;1$y\x1b[?1007;1$y",
        pendingOutput(&terminal),
    );
    try std.testing.expectEqualStrings("\x1b[I", encodeFocusIn(&terminal));
    try std.testing.expect(terminal.alternateScroll());
    try consumeReplies(&terminal);

    write(&terminal, "\x1b[?69;95;1004;1007l");
    write(&terminal, "\x1b[?69$p\x1b[?95$p\x1b[?1004$p\x1b[?1007$p");
    try std.testing.expectEqualStrings(
        "\x1b[?69;2$y\x1b[?95;2$y\x1b[?1004;2$y\x1b[?1007;2$y",
        pendingOutput(&terminal),
    );
    try std.testing.expectEqualStrings("", encodeFocusIn(&terminal));
    try std.testing.expect(!terminal.alternateScroll());
}

test "XTREPORTSGR reports common rectangle attrs conservatively" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 2, 4);
    defer terminal.deinit();

    write(&terminal, "\x1b[31mAB\x1b[0mCD\x1b[1;1;1;2#|\x1b[1;1;1;4#|");
    try std.testing.expectEqualStrings("\x1b[0;31m\x1b[0m", pendingOutput(&terminal));
}

test "XTREPORTSGR reports extended style attrs" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 1, 2);
    defer terminal.deinit();

    write(&terminal, "\x1b[1;2;3;8;9mAB\x1b[1;1;1;2#|");
    try std.testing.expectEqualStrings("\x1b[0;1;2;3;8;9m", pendingOutput(&terminal));
}

test "ANSI modes affect key encoding and insert writes" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 2, 4);
    defer terminal.deinit();

    try std.testing.expectEqualStrings("\r", encodeKey(&terminal, .{ .named = .enter }, .{}));
    write(&terminal, "\x1b[20h\x1b[2h");
    try std.testing.expectEqualStrings("", encodeKey(&terminal, try Terminal.Key.initUnicode('a'), .{}));

    write(&terminal, "\x1b[2l");
    try std.testing.expectEqualStrings("\r\n", encodeKey(&terminal, .{ .named = .enter }, .{}));

    write(&terminal, "ABCD\x1b[4h\x1b[1;2H!\x1b[4$p");
    const view = visibleView(&terminal, 0);
    try std.testing.expectEqual(@as(u21, 'A'), view.cellAt(0, 0));
    try std.testing.expectEqual(@as(u21, '!'), view.cellAt(0, 1));
    try std.testing.expectEqual(@as(u21, 'B'), view.cellAt(0, 2));
    try std.testing.expectEqual(@as(u21, 'C'), view.cellAt(0, 3));
    try std.testing.expectEqualStrings("\x1b[4;1$y", pendingOutput(&terminal));
}

test "checksum extension affects rectangular checksum reply" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 2, 2);
    defer terminal.deinit();

    write(&terminal, "ABCD\x1b[0#y\x1b[7;1;1;1;1;2*y");
    try std.testing.expectEqualStrings("\x1bP7!~FF7D\x1b\\", pendingOutput(&terminal));

    try consumeReplies(&terminal);
    write(&terminal, "\x1b[1#y\x1b[8;1;1;1;1;2*y");
    try std.testing.expectEqualStrings("\x1bP8!~0083\x1b\\", pendingOutput(&terminal));
}

test "checksum flags distinguish undrawn space admission and combining totals" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 4);
    defer terminal.deinit();
    try feed(&terminal, "\x1b[1;2HA\xcc\x81\x1b[1;4H ");
    // The rectangle is [unwritten, A+U+0301, unwritten, written SPACE].
    // Positive, no-attributes sums are independent arithmetic oracles.
    const cases = [_]struct { wire: []const u8, reply: []const u8 }{
        .{ .wire = "\x1b[3#y", .reply = "\x1bP9!~0061\x1b\\" },
        .{ .wire = "\x1b[11#y", .reply = "\x1bP9!~0081\x1b\\" },
        .{ .wire = "\x1b[7#y", .reply = "\x1bP9!~03A2\x1b\\" },
        .{ .wire = "\x1b[15#y", .reply = "\x1bP9!~03A2\x1b\\" },
        .{ .wire = "\x1b[23#y", .reply = "\x1bP9!~00A1\x1b\\" },
        .{ .wire = "\x1b[19#y", .reply = "\x1bP9!~0061\x1b\\" },
    };
    for (cases) |case| {
        try feed(&terminal, case.wire);
        try std.testing.expectEqualStrings("", pendingOutput(&terminal));
        try feed(&terminal, "\x1b[9;1;1;1;1;4*y");
        try std.testing.expectEqualStrings(case.reply, pendingOutput(&terminal));
        try consumeReplies(&terminal);
    }
    // Full-codepoint mode retains the Unicode value, not its low byte.
    try feed(&terminal, "\x1b[2;1H\xce\xa9\xcc\x81\x1b[23#y\x1b[10;1;2;1;2;1*y");
    try std.testing.expectEqualStrings("\x1bP10!~03A9\x1b\\", pendingOutput(&terminal));
}

test "checksum combining overflow storage and wide tails are counted only once" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 4);
    defer terminal.deinit();
    try feed(&terminal, "A\xcc\x81\xcc\x81\xcc\x81\xcc\x81");
    try feed(&terminal, "\x1b[7#y\x1b[1;1;1;1;1;1*y");
    // Four combining scalars include the first scalar beyond inline storage.
    try std.testing.expectEqualStrings("\x1bP1!~0C45\x1b\\", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b[23#y\x1b[2;1;1;1;1;1*y");
    try std.testing.expectEqualStrings("\x1bP2!~0041\x1b\\", pendingOutput(&terminal));
    try consumeReplies(&terminal);

    try feed(&terminal, "\x1b[2;1H\xf0\x9f\x98\x80\x1b[23#y\x1b[3;1;2;1;2;2*y");
    try std.testing.expectEqualStrings("\x1bP3!~F600\x1b\\", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b[7#y\x1b[4;1;2;2;2;2*y");
    try std.testing.expectEqualStrings("\x1bP4!~001B\x1b\\", pendingOutput(&terminal));
}

test "checksum arithmetic uses source video weights and modular negation" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 4);
    defer terminal.deinit();
    // All six contributing VT100 attribute weights on A, plus ordinary B.
    try feed(&terminal, "\x1b[1;4;5;7;8m\x1b[1\"qA\x1b[0m\x1b[0\"qB");
    try feed(&terminal, "\x1b[1#y\x1b[1;1;1;1;1;2*y");
    // 65+66+4+8+16+32+64+128 = 383 = 0x017f.
    try std.testing.expectEqualStrings("\x1bP1!~017F\x1b\\", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b[0#y\x1b[2;1;1;1;1;2*y");
    try std.testing.expectEqualStrings("\x1bP2!~FE81\x1b\\", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b[3#y\x1b[3;1;1;1;1;2*y");
    try std.testing.expectEqualStrings("\x1bP3!~0083\x1b\\", pendingOutput(&terminal));
}

test "checksum resolves nonzero page selectors and zero rectangle defaults" {
    const cases = [_]struct { request: []const u8, reply: []const u8 }{
        .{ .request = "\x1b[7;1;1;2;2;3*y", .reply = "\x1bP7!~0110\x1b\\" },
        .{ .request = "\x1b[7;2;1;2;2;3*y", .reply = "\x1bP7!~0110\x1b\\" },
        .{ .request = "\x9b7;65535;1;2;2;3*y", .reply = "\x1bP7!~0110\x1b\\" },
        .{ .request = "\x1b[8;1;2;2;0;0*y", .reply = "\x1bP8!~008B\x1b\\" },
        .{ .request = "\x1b[8;1;2;2*y", .reply = "\x1bP8!~008B\x1b\\" },
    };
    for (cases) |case| {
        for (0..case.request.len + 1) |split| {
            var terminal = try Terminal.init(std.testing.allocator, 2, 3);
            defer terminal.deinit();
            try feed(&terminal, "ABCDEF\x1b[3#y");
            try feed(&terminal, case.request[0..split]);
            try feed(&terminal, case.request[split..]);
            try std.testing.expectEqualStrings(case.reply, pendingOutput(&terminal));
        }
    }
}

test "checksum page zero and omitted page preserve requested rectangle" {
    const cases = [_]struct { request: []const u8, reply: []const u8 }{
        .{ .request = "\x1b[7;0;1;2;2;3*y", .reply = "\x1bP7!~0110\x1b\\" },
        .{ .request = "\x1b[7;;1;2;2;3*y", .reply = "\x1bP7!~0110\x1b\\" },
        .{ .request = "\x9b7;0;1;2;2;3*y", .reply = "\x1bP7!~0110\x1b\\" },
        .{ .request = "\x9b7;;1;2;2;3*y", .reply = "\x1bP7!~0110\x1b\\" },
        .{ .request = "\x1b[8;0*y", .reply = "\x1bP8!~0195\x1b\\" },
        .{ .request = "\x1b[8*y", .reply = "\x1bP8!~0195\x1b\\" },
    };
    for (cases) |case| {
        for (0..case.request.len + 1) |split| {
            var terminal = try Terminal.init(std.testing.allocator, 2, 3);
            defer terminal.deinit();
            try feed(&terminal, "ABCDEF\x1b[3#y\x1b[5n");
            try feed(&terminal, case.request[0..split]);
            try feed(&terminal, case.request[split..]);
            try std.testing.expectEqualStrings("\x1b[0n", pendingOutput(&terminal)[0..4]);
            try std.testing.expectEqualStrings(case.reply, pendingOutput(&terminal)[4..]);
            try consumeReplies(&terminal);
            try feed(&terminal, "\x1b[?47hXYZ\x1b[9;0;1;2;1;2*y");
            try std.testing.expectEqualStrings("\x1bP9!~0059\x1b\\", pendingOutput(&terminal));
        }
    }
}

test "checksum legacy projection uses translated character without provenance" {
    const cases = [_]struct {
        text: []const u8,
        legacy: []const u8,
        full: []const u8,
    }{
        .{ .text = "A", .legacy = "0041", .full = "0041" },
        .{ .text = "~", .legacy = "007E", .full = "007E" },
        .{ .text = "\xc2\xa0", .legacy = "001B", .full = "00A0" },
        .{ .text = "\xc2\xa1", .legacy = "0021", .full = "00A1" },
        .{ .text = "\xc3\xa9", .legacy = "0069", .full = "00E9" },
        .{ .text = "\xc3\xbe", .legacy = "007E", .full = "00FE" },
        .{ .text = "\xc3\xbf", .legacy = "0000", .full = "00FF" },
        .{ .text = "\xce\xa9", .legacy = "001B", .full = "03A9" },
        .{ .text = "\x1b(0q\x1b(B", .legacy = "001B", .full = "2500" },
        .{ .text = "\xe2\x94\x80", .legacy = "001B", .full = "2500" },
    };
    for (cases) |case| {
        for (0..case.text.len + 1) |split| {
            var terminal = try Terminal.init(std.testing.allocator, 2, 4);
            defer terminal.deinit();
            try feed(&terminal, case.text[0..split]);
            try feed(&terminal, case.text[split..]);
            try feed(&terminal, "\x1b[3#y\x1b[1;1;1;1;1;1*y");
            try std.testing.expectEqualStrings("\x1bP1!~", pendingOutput(&terminal)[0..5]);
            try std.testing.expectEqualStrings(case.legacy, pendingOutput(&terminal)[5..9]);
            try std.testing.expectEqualStrings("\x1b\\", pendingOutput(&terminal)[9..]);
            try consumeReplies(&terminal);
            try feed(&terminal, "\x1b[19#y\x1b[2;1;1;1;1;1*y");
            try std.testing.expectEqualStrings("\x1bP2!~", pendingOutput(&terminal)[0..5]);
            try std.testing.expectEqualStrings(case.full, pendingOutput(&terminal)[5..9]);
            try std.testing.expectEqualStrings("\x1b\\", pendingOutput(&terminal)[9..]);
        }
    }
}

test "over-capacity CSI headers cannot execute a truncated mutation" {
    const full = "1" ++ ";1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1";
    const invalid = [_][]const u8{
        "\x1b[" ++ full ++ ";22m",
        "\x9b" ++ full ++ ";22m",
        "\x1b[" ++ full ++ ";;m",
        "\x1b[?25" ++ ";25;25;25;25;25;25;25;25;25;25;25;25;25;25;25;25;25;25;25;25;25;25;25" ++ ";25l",
    };
    for (invalid) |wire| {
        for (0..wire.len + 1) |split| {
            var terminal = try Terminal.init(std.testing.allocator, 2, 8);
            defer terminal.deinit();
            try feed(&terminal, "\x1b[5n");
            try std.testing.expect(!(try terminal.feed(wire[0..split])).stateChanged());
            try std.testing.expect(!(try terminal.feed(wire[split..])).stateChanged());
            try std.testing.expectEqualStrings("\x1b[0n", pendingOutput(&terminal));
            try feed(&terminal, "A\x1b[1mB");
            try std.testing.expect(!terminal.semanticView(0).cellInfoAt(0, 0).attrs.bold);
            try std.testing.expect(terminal.semanticView(0).cellInfoAt(0, 1).attrs.bold);
        }
    }

    // The exact existing capacity is still accepted; ordinary numeric
    // saturation and the current trailing omission convention are unchanged.
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();
    try feed(&terminal, "\x1b[" ++ full ++ "mA\x1b[0m");
    try std.testing.expect(terminal.semanticView(0).cellInfoAt(0, 0).attrs.bold);
    try feed(&terminal, "\x1b[" ++ full ++ ";mB");
    try std.testing.expect(terminal.semanticView(0).cellInfoAt(0, 1).attrs.bold);
}

test "over-capacity DCS headers consume their payload without reply or text leakage" {
    const full = "1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1";
    const cases = [_][]const u8{
        "\x1bP" ++ full ++ ";2$qm\x1b\\",
        "\x90" ++ full ++ ";2$qm\x9c",
        "\x1bP !#$%qTEXT\x1b\\",
        "\x1bP !#$%qTEXT\x18",
    };
    for (cases) |wire| {
        for (0..wire.len + 1) |split| {
            var terminal = try Terminal.init(std.testing.allocator, 2, 8);
            defer terminal.deinit();
            try feed(&terminal, "\x1b[5n");
            try std.testing.expect(!(try terminal.feed(wire[0..split])).stateChanged());
            try std.testing.expect(!(try terminal.feed(wire[split..])).stateChanged());
            try std.testing.expectEqualStrings("\x1b[0n", pendingOutput(&terminal));
            try feed(&terminal, "Z\x1bP$qm\x1b\\");
            try std.testing.expectEqual(@as(u21, 'Z'), terminal.semanticView(0).cellAt(0, 0));
            try std.testing.expectEqualStrings("\x1b[0n\x1bP1$r0m\x1b\\", pendingOutput(&terminal));
        }
    }
}

test "checksum mode resets to its default on RIS and DECSTR" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 4);
    defer terminal.deinit();
    try feed(&terminal, "AB\x1b[1#y\x1b[1;1;1;1;1;2*y");
    try std.testing.expectEqualStrings("\x1bP1!~0083\x1b\\", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b[!p\x1b[2;1;1;1;1;2*y");
    try std.testing.expectEqualStrings("\x1bP2!~FF7D\x1b\\", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b[1#y\x1bcAB\x1b[3;1;1;1;1;2*y");
    try std.testing.expectEqualStrings("\x1bP3!~FF7D\x1b\\", pendingOutput(&terminal));
}

test "locator requests reply unavailable, then current position, then disable one-shot" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    write(&terminal, "\x1b[0'|");
    try std.testing.expectEqualStrings("\x1b[0&w", pendingOutput(&terminal));

    try consumeReplies(&terminal);
    write(&terminal, "\x1b[1;0'z");
    try std.testing.expectEqual(@as(usize, 0), encodeMouse(&terminal, .{ .kind = .move, .button = .none, .row = 2, .col = 3, .mod = .{}, .buttons_down = 1 }).len);
    write(&terminal, "\x1b[0'|");
    try std.testing.expectEqualStrings("\x1b[1;4;3;4;1&w", pendingOutput(&terminal));

    try consumeReplies(&terminal);
    write(&terminal, "\x1b[2;0'z\x1b[0'|");
    try std.testing.expectEqualStrings("\x1b[1;4;3;4;1&w", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    write(&terminal, "\x1b[0'|");
    try std.testing.expectEqualStrings("\x1b[0&w", pendingOutput(&terminal));
}

test "locator query distinguishes active undefined and inactive without consuming a filter" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();
    // Single caller-owned session starts active, but has no pointer sample.
    try feed(&terminal, "\x1b[1'z\x1b['|");
    try std.testing.expectEqualStrings("\x1b[1;0&w", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, .{ .kind = .move, .button = .none, .row = 1, .col = 1, .mod = .{}, .buttons_down = 0 }));
    try feed(&terminal, "\x1b[2;2;2;2'w\x1b[1'|");
    try std.testing.expectEqualStrings("\x1b[1;0;2;2;1&w", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, .{ .kind = .move, .button = .none, .row = 2, .col = 2, .mod = .{}, .buttons_down = 0 }));
    try std.testing.expectEqualStrings("\x1b[10;0;3;3;1&w", pendingOutput(&terminal));
    try consumeReplies(&terminal);

    // Focus state is meaningful even when xterm focus reports are disabled.
    try std.testing.expectEqualStrings("", encodeFocusOut(&terminal));
    try feed(&terminal, "\x1b['|");
    try std.testing.expectEqualStrings("\x1b[0&w", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, .{ .kind = .move, .button = .none, .row = 3, .col = 3, .mod = .{}, .buttons_down = 1 }));
    try std.testing.expectEqualStrings("", encodeFocusIn(&terminal));
    try feed(&terminal, "\x1b[0'|");
    try std.testing.expectEqualStrings("\x1b[1;0&w", pendingOutput(&terminal));
    try consumeReplies(&terminal);

    // Pixel mode must not mislabel a cell-only sample as physical pixels.
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, .{ .kind = .move, .button = .none, .row = 2, .col = 3, .mod = .{}, .buttons_down = 1 }));
    try feed(&terminal, "\x1b[1;1'z\x1b['|");
    try std.testing.expectEqualStrings("\x1b[1;4&w", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, .{ .kind = .move, .button = .none, .row = -1, .col = 0, .mod = .{}, .buttons_down = 0 }));
    try feed(&terminal, "\x1b[2;0'z\x1b[1'|\x1b[1'|");
    try std.testing.expectEqualStrings("\x1b[1;0&w\x1b[0&w", pendingOutput(&terminal));
}

test "locator event selection admits only the originating single intermediate" {
    for ([_][]const u8{ "\x1b[1;3'{", "\x9b1;3'{" }) |command| {
        for (0..command.len + 1) |split| {
            var terminal = try Terminal.init(std.testing.allocator, 4, 8);
            defer terminal.deinit();
            try feed(&terminal, "\x1b[1'z");
            const press: MouseEvent = .{ .kind = .press, .button = .left, .row = 1, .col = 2, .mod = .{}, .buttons_down = 1 };
            const release: MouseEvent = .{ .kind = .release, .button = .left, .row = 1, .col = 2, .mod = .{}, .buttons_down = 0 };
            try std.testing.expect(!(try terminal.feed("\x1b[1;3'*{")).stateChanged());
            try std.testing.expectEqualStrings("", encodeMouse(&terminal, press));
            try std.testing.expectEqualStrings("", pendingOutput(&terminal));

            try feed(&terminal, command[0..split]);
            try feed(&terminal, command[split..]);
            try std.testing.expectEqualStrings("", encodeMouse(&terminal, press));
            try std.testing.expectEqualStrings("", encodeMouse(&terminal, release));
            try std.testing.expectEqualStrings("\x1b[2;4;2;3;1&w\x1b[3;0;2;3;1&w", pendingOutput(&terminal));
            try consumeReplies(&terminal);
            try feed(&terminal, "\x1b[2;4'{");
            try std.testing.expectEqualStrings("", encodeMouse(&terminal, press));
            try std.testing.expectEqualStrings("", encodeMouse(&terminal, release));
            try std.testing.expectEqualStrings("", pendingOutput(&terminal));

            try feed(&terminal, "\x1b[1;3'{\x1b['{");
            try std.testing.expectEqualStrings("", encodeMouse(&terminal, press));
            try std.testing.expectEqualStrings("", encodeMouse(&terminal, release));
            try std.testing.expect(!(try terminal.feed("\x1b[2'|\x1b[1;1'|")).stateChanged());
            try std.testing.expectEqualStrings("", pendingOutput(&terminal));
        }
    }
}

test "locator button and filter events append DECLRP" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    write(&terminal, "\x1b[1;0'z\x1b[1;3'{");

    try std.testing.expectEqual(@as(usize, 0), encodeMouse(&terminal, .{ .kind = .press, .button = .left, .row = 1, .col = 2, .mod = .{}, .buttons_down = 1 }).len);
    try std.testing.expectEqualStrings("\x1b[2;4;2;3;1&w", pendingOutput(&terminal));

    try consumeReplies(&terminal);
    try std.testing.expectEqual(@as(usize, 0), encodeMouse(&terminal, .{ .kind = .release, .button = .left, .row = 1, .col = 2, .mod = .{}, .buttons_down = 0 }).len);
    try std.testing.expectEqualStrings("\x1b[3;0;2;3;1&w", pendingOutput(&terminal));

    try consumeReplies(&terminal);
    write(&terminal, "\x1b[2;2;2;2'w");
    try std.testing.expectEqualStrings("\x1b[10;0;2;3;1&w", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try std.testing.expectEqual(@as(usize, 0), encodeMouse(&terminal, .{ .kind = .move, .button = .none, .row = 3, .col = 3, .mod = .{}, .buttons_down = 0 }).len);
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));
}

test "locator filters trigger immediately or on selected coordinate movement" {
    for ([_][]const u8{ "\x1b['w", "\x9b'w" }) |command| {
        for (0..command.len + 1) |split| {
            var terminal = try Terminal.init(std.testing.allocator, 4, 8);
            defer terminal.deinit();
            try feed(&terminal, "\x1b[1;1'z");
            const point: MouseEvent = .{ .kind = .move, .button = .none, .row = 1, .col = 2, .mod = .{}, .buttons_down = 0, .pixel_x = 70000, .pixel_y = 80000 };
            try std.testing.expectEqualStrings("", encodeMouse(&terminal, point));
            try feed(&terminal, "\x1b[1;1;1;1'w");
            try std.testing.expectEqualStrings("\x1b[10;0;80001;70001;1&w", pendingOutput(&terminal));
            try consumeReplies(&terminal);
            try feed(&terminal, command[0..split]);
            try feed(&terminal, command[split..]);
            try std.testing.expectEqualStrings("", encodeMouse(&terminal, point));
            try std.testing.expectEqualStrings("", pendingOutput(&terminal));
            var moved = point;
            moved.pixel_x = 70001;
            try std.testing.expectEqualStrings("", encodeMouse(&terminal, moved));
            try std.testing.expectEqualStrings("\x1b[10;0;80001;70002;1&w", pendingOutput(&terminal));
            try consumeReplies(&terminal);
            try std.testing.expectEqualStrings("", encodeMouse(&terminal, point));
            try std.testing.expectEqualStrings("", pendingOutput(&terminal));

            // Explicit physical bounds beyond u16 are not truncated.
            try feed(&terminal, "\x1b[80001;70001;80001;70002'w");
            try std.testing.expectEqualStrings("", pendingOutput(&terminal));
            try std.testing.expectEqualStrings("", encodeMouse(&terminal, moved));
            try std.testing.expectEqualStrings("", pendingOutput(&terminal));
            moved.pixel_x = 70002;
            try std.testing.expectEqualStrings("", encodeMouse(&terminal, moved));
            try std.testing.expectEqualStrings("\x1b[10;0;80001;70003;1&w", pendingOutput(&terminal));
        }
    }
}

test "locator filter and button reports are ordered within a sample" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();
    const inside: MouseEvent = .{ .kind = .move, .button = .none, .row = 1, .col = 1, .mod = .{}, .buttons_down = 0 };
    const outside: MouseEvent = .{ .kind = .press, .button = .left, .row = 2, .col = 2, .mod = .{}, .buttons_down = 1 };
    try feed(&terminal, "\x1b[1'z\x1b[1'{");
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, inside));
    try feed(&terminal, "\x1b[2;2;2;2'w");
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, outside));
    try std.testing.expectEqualStrings("\x1b[2;4;3;3;1&w\x1b[10;4;3;3;1&w", pendingOutput(&terminal));
    try consumeReplies(&terminal);

    try feed(&terminal, "\x1b[2'z");
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, inside));
    try feed(&terminal, "\x1b[2;2;2;2'w");
    try std.testing.expectEqualStrings("", encodeMouse(&terminal, outside));
    try std.testing.expectEqualStrings("\x1b[2;4;3;3;1&w", pendingOutput(&terminal));
}

test "locator ignores rows outside its retained coordinate domain" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();
    write(&terminal, "\x1b[1;0'z\x1b[1'{");

    const rows = [_]i32{ -1, @as(i32, std.math.maxInt(u16)) + 1 };
    for (rows) |row| {
        var encoded = try terminal.encodeInput(allocator, &encode_scratch, .{ .mouse = .{
            .kind = .press,
            .button = .left,
            .row = row,
            .col = 2,
            .mod = .{},
            .buttons_down = 1,
        } });
        encoded.deinit();
        try std.testing.expectEqualStrings("", pendingOutput(&terminal));
    }

    var encoded = try terminal.encodeInput(allocator, &encode_scratch, .{ .mouse = .{
        .kind = .press,
        .button = .left,
        .row = std.math.maxInt(u16),
        .col = 2,
        .mod = .{},
        .buttons_down = 1,
    } });
    defer encoded.deinit();
    try std.testing.expectEqualStrings("\x1b[2;4;65536;3;1&w", pendingOutput(&terminal));
}

test "locator mouse allocation failure is exact and preserves one-shot reporting" {
    const setup = "\x1b[2;0'z\x1b[1'{";
    const event: MouseEvent = .{
        .kind = .press,
        .button = .left,
        .row = 1,
        .col = 2,
        .mod = .{},
        .buttons_down = 1,
    };

    var probe_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    {
        var terminal = try Terminal.init(probe_allocator.allocator(), 4, 8);
        defer terminal.deinit();
        try feed(&terminal, setup);
    }

    var failing_allocator = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{ .fail_index = probe_allocator.alloc_index },
    );
    var terminal = try Terminal.init(failing_allocator.allocator(), 4, 8);
    defer terminal.deinit();
    try feed(&terminal, setup);

    try std.testing.expectError(
        error.OutOfMemory,
        terminal.encodeInput(failing_allocator.allocator(), &encode_scratch, .{ .mouse = event }),
    );
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));

    failing_allocator.fail_index = std.math.maxInt(usize);
    var encoded = try terminal.encodeInput(failing_allocator.allocator(), &encode_scratch, .{ .mouse = event });
    encoded.deinit();
    try std.testing.expectEqualStrings("\x1b[2;4;2;3;1&w", pendingOutput(&terminal));

    try consumeReplies(&terminal);
    encoded = try terminal.encodeInput(failing_allocator.allocator(), &encode_scratch, .{ .mouse = event });
    encoded.deinit();
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));
}

test "locator mouse output limit is exact and preserves pending output" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();
    try feed(&terminal, "\x1b[1;0'z\x1b[1'{");

    const fill = try reply_fill.fill(&terminal, allocator, expected_reply_bytes, false);
    defer allocator.free(fill);

    const event: MouseEvent = .{
        .kind = .press,
        .button = .left,
        .row = 1,
        .col = 2,
        .mod = .{},
        .buttons_down = 1,
    };
    try std.testing.expectError(
        error.ReplyLimit,
        terminal.encodeInput(allocator, &encode_scratch, .{ .mouse = event }),
    );
    try std.testing.expectEqual(@as(usize, expected_reply_bytes), pendingOutput(&terminal).len);

    try consumeReplies(&terminal);
    var encoded = try terminal.encodeInput(allocator, &encode_scratch, .{ .mouse = event });
    defer encoded.deinit();
    try std.testing.expectEqualStrings("\x1b[2;4;2;3;1&w", pendingOutput(&terminal));
}

test "DECCIR cursor information request is not supported" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 3, 10);
    defer terminal.deinit();

    write(&terminal, "\x1b[1$w");
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));
}

test "DECRSPS restores bounded cursor rendition wrap origin and line drawing" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 12);
    defer terminal.deinit();

    try std.testing.expect((try terminal.feed("\x1b[2;3H\x1b[2;3m")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1bP1$t3;12;1;")).stateChanged());
    const restored = try terminal.feed("O;@;I;0;2;O;0BBB\x1b\\");
    try std.testing.expect(restored.stateChanged());

    const restored_view = terminal.semanticView(0);
    try std.testing.expectEqual(@as(u16, 2), restored_view.cursor_row);
    try std.testing.expectEqual(@as(u16, 11), restored_view.cursor_col);

    const repeated = try terminal.feed("\x1bP1$t3;12;1;O;@;I;0;2;O;0BBB\x1b\\");
    try std.testing.expect(!repeated.stateChanged());
    const malformed = try terminal.feed("\x1bP1$tbad;12;1;O;@;I;0;2;O;0BBB\x1b\\");
    try std.testing.expect(!malformed.stateChanged());
    const sequence_before = terminal.semanticSequence();
    const trailing_field = try terminal.feed("\x1bP1$t1;1;1;@;@;@;0;2;O;BBBB;extra\x1b\\");
    try std.testing.expect(!trailing_field.stateChanged());
    const trailing_designation = try terminal.feed("\x1bP1$t1;1;1;@;@;@;0;2;O;BBBBx\x1b\\");
    try std.testing.expect(!trailing_designation.stateChanged());
    try std.testing.expectEqual(sequence_before, terminal.semanticSequence());
    try std.testing.expectEqual(@as(u16, 2), terminal.semanticView(0).cursor_row);
    try std.testing.expect((try terminal.feed("q")).stateChanged());
    const restored_cell = terminal.semanticView(0).cellInfoAt(3, 0);
    try std.testing.expectEqual(@as(u21, 0x2500), restored_cell.codepoint);
    try std.testing.expect(restored_cell.attrs.reverse);
    try std.testing.expect(restored_cell.attrs.blink);
    try std.testing.expect(restored_cell.attrs.underline);
    try std.testing.expect(restored_cell.attrs.bold);
    const clamped = try terminal.feed("\x1bP1$t999999;999999;1;O;@;A;0;2;O;0BBB\x1b\\");
    try std.testing.expect(clamped.stateChanged());
    try std.testing.expectEqual(@as(u16, 3), terminal.semanticView(0).cursor_row);
    try std.testing.expectEqual(@as(u16, 11), terminal.semanticView(0).cursor_col);
    try std.testing.expect((try terminal.feed("x")).stateChanged());
    try std.testing.expectEqual(@as(u21, 0x2502), terminal.semanticView(0).cellAt(3, 11));

    try std.testing.expect((try terminal.feed("\x1b)A\x0e")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[4;12H#")).stateChanged());
    try std.testing.expectEqual(@as(u21, 0x00a3), terminal.semanticView(0).cellAt(3, 11));
    const restore_g0 = try terminal.feed("\x1bP1$t4;12;1;O;@;A;0;2;O;BBBB\x1b\\");
    try std.testing.expect(restore_g0.stateChanged());
    try std.testing.expect((try terminal.feed("\x0f\x1b[4;11H#\x0e\x1b[4;12H#")).stateChanged());
    try std.testing.expectEqual(@as(u21, '#'), terminal.semanticView(0).cellAt(3, 10));
    try std.testing.expectEqual(@as(u21, 0x00a3), terminal.semanticView(0).cellAt(3, 11));
}

test "DECRSPS replaces active bounded tab stops transactionally" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 18);
    defer terminal.deinit();

    try std.testing.expect((try terminal.feed("\t")).stateChanged());
    try std.testing.expectEqual(@as(u16, 8), terminal.semanticView(0).cursor_col);
    try std.testing.expect((try terminal.feed("\r")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1bP2$t3/11/999/bad")).stateChanged());
    try std.testing.expect((try terminal.feed("/0/3\x1b\\")).stateChanged());
    try std.testing.expect((try terminal.feed("\t")).stateChanged());
    try std.testing.expectEqual(@as(u16, 2), terminal.semanticView(0).cursor_col);
    try std.testing.expect((try terminal.feed("\t")).stateChanged());
    try std.testing.expectEqual(@as(u16, 10), terminal.semanticView(0).cursor_col);

    try terminal.resize(2, 6);
    try std.testing.expect((try terminal.feed("\r\t")).stateChanged());
    try std.testing.expectEqual(@as(u16, 2), terminal.semanticView(0).cursor_col);
    try terminal.resize(2, 18);
    try std.testing.expect((try terminal.feed("\r\t")).stateChanged());
    try std.testing.expectEqual(@as(u16, 2), terminal.semanticView(0).cursor_col);
    try std.testing.expect((try terminal.feed("\t")).stateChanged());
    try std.testing.expectEqual(@as(u16, 8), terminal.semanticView(0).cursor_col);

    try std.testing.expect((try terminal.feed("\x1bP2$t3/11/999/bad/0/3\x1b\\")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1bP2$t3/11/999/bad/0/3\x1b\\")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1bP2$t\x1b\\")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1bP2$t\x1b\\")).stateChanged());
    try std.testing.expect((try terminal.feed("\r\t")).stateChanged());
    try std.testing.expectEqual(@as(u16, 17), terminal.semanticView(0).cursor_col);
}

test "DECXCPR appends DEC cursor position report" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    write(&terminal, "\x1b[3;4H\x1b[?6n");
    try std.testing.expectEqualStrings("\x1b[?3;4;1R", pendingOutput(&terminal));
}

test "DEC locator DSR replies status and type" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    write(&terminal, "\x1b[?55n\x1b[?56n");
    try std.testing.expectEqualStrings("\x1b[?50n\x1b[?57;1n", pendingOutput(&terminal));
}

test "DEC mode queries append DECRPM replies" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    write(&terminal, "\x1b[?1004h\x1b[?2004h\x1b[?1002h\x1b[?1006h\x1b[?1004$p\x1b[?2004$p\x1b[?1002$p\x1b[?1006$p\x1b[?25$p\x1b[?9999$p");
    try std.testing.expectEqualStrings("\x1b[?1004;1$y\x1b[?2004;1$y\x1b[?1002;1$y\x1b[?1006;1$y\x1b[?25;1$y\x1b[?9999;0$y", pendingOutput(&terminal));
}

test "iTerm2 pinned DECRQM 1048 and 10016 report existing cursor and SGR pixel support" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();

    // A query for cursor-save capability is always set; pixel mode is reset
    // until the standard 1016 setter selects the SGR-pixel protocol.
    write(&terminal, "\x1b[?1048$p\x1b[?10016$p\x1b[?1016$p\x1b[?9999$p");
    try std.testing.expectEqualStrings(
        "\x1b[?1048;1$y\x1b[?10016;2$y\x1b[?1016;2$y\x1b[?9999;0$y",
        pendingOutput(&terminal),
    );
    try consumeReplies(&terminal);

    write(&terminal, "\x1b[?1016h\x1b[?10016$p\x1b[?1016$p\x1b[?1048$p");
    try std.testing.expectEqualStrings(
        "\x1b[?10016;1$y\x1b[?1016;1$y\x1b[?1048;1$y",
        pendingOutput(&terminal),
    );
    try consumeReplies(&terminal);

    // 10016 is query-only in the pinned iTerm2 revision. Its setter is 1016.
    try std.testing.expect(!(try terminal.feed("\x1b[?10016l")).stateChanged());
    write(&terminal, "\x1b G\x9b?10016$p\x9b?1048$p");
    try std.testing.expectEqualStrings("\x9b?10016;1$y\x9b?1048;1$y", pendingOutput(&terminal));
    try consumeReplies(&terminal);

    write(&terminal, "\x1b[?1016l\x9b?10016$p\x9b?1016$p");
    try std.testing.expectEqualStrings("\x9b?10016;2$y\x9b?1016;2$y", pendingOutput(&terminal));
}

test "Windows Terminal conditional DA1 clipboard advertisement differs from fixed Howl identity" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 4);
    defer terminal.deinit();
    write(&terminal, "\x1b[c");
    try std.testing.expectEqualStrings("\x1b[?62;22c", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    // Clipboard set is implemented behind a caller-owned consequence, but
    // the fixed DA1 identity does not invent a conditional capability 52.
    write(&terminal, "\x1b]52;c;Zm9v\x07\x1b[c");
    try std.testing.expectEqualStrings("\x1b[?62;22c", pendingOutput(&terminal));
    try std.testing.expectEqual(@as(u16, 1), terminal.consequenceCount());
}

test "Windows Terminal OSC 9 progress clamps while Howl retains a strict percentage" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 4);
    defer terminal.deinit();
    write(&terminal, "\x1b]9;4;1;40\x07");
    try std.testing.expectEqualDeep(Terminal.Progress{ .kind = .normal, .value = 40 }, terminal.taskProgress());
    try std.testing.expect(!(try terminal.feed("\x1b]9;4;1;101\x07")).stateChanged());
    try std.testing.expectEqualDeep(Terminal.Progress{ .kind = .normal, .value = 40 }, terminal.taskProgress());
    try std.testing.expect(!(try terminal.feed("\x1b]9;4;1\x1b\\")).stateChanged());
    try std.testing.expectEqualDeep(Terminal.Progress{ .kind = .normal, .value = 40 }, terminal.taskProgress());
    try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
    write(&terminal, "\x1b]9;4;1;100\x1b\\");
    try std.testing.expectEqualDeep(Terminal.Progress{ .kind = .normal, .value = 100 }, terminal.taskProgress());
}

test "libvterm device identity and status query grammar is deliberately nonparity" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();
    // Pinned libvterm DA1 replies ?1;2c and DA2 >0;100;0c. Howl
    // replies its own host-neutral identity, including a DA3 which Kitty
    // intentionally accepts without any reply.
    write(&terminal, "\x1b[c\x1b[>0c\x1b[=c");
    try std.testing.expectEqualStrings(
        "\x1b[?62;22c\x1b[>1;10;0c\x1bP!|00000000\x1b\\",
        pendingOutput(&terminal),
    );
    try consumeReplies(&terminal);
    // Howl gates nonzero DA2 and XTVERSION where libvterm's pinned
    // handler returns an identity even with nonzero arguments.
    try std.testing.expect(!(try terminal.feed("\x1b[>7c\x1b[>7q\x1b[=1c")).stateChanged());
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));
    write(&terminal, "\x1b[>q");
    try std.testing.expectEqualStrings("\x1bP>|howl-vt dev\x1b\\", pendingOutput(&terminal));
    try consumeReplies(&terminal);
}

test "libvterm DECRQSS status reports retain different invalid margins and bank protection" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();
    write(&terminal, "\x1bP$qm\x1b\\");
    try std.testing.expectEqualStrings("\x1bP1$r0m\x1b\\", pendingOutput(&terminal));
    try consumeReplies(&terminal);

    // Pinned libvterm resets scroll region to full height for invalid
    // 4;2r, while Howl ignores it and keeps 2;3r.
    write(&terminal, "\x1b[2;3r\x1b[4;2r\x1bP$qr\x1b\\");
    try std.testing.expectEqualStrings("\x1bP1$r2;3r\x1b\\", pendingOutput(&terminal));
    try consumeReplies(&terminal);

    // Pinned libvterm stores DEC protected state globally across banks;
    // Howl projects the active Screen's character protection instead.
    write(&terminal, "\x1b[1\"q\x1bP$q\"q\x1b\\");
    try std.testing.expectEqualStrings("\x1bP1$r1\"q\x1b\\", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    write(&terminal, "\x1b[?47h\x1bP$q\"q\x1b\\");
    try std.testing.expectEqualStrings("\x1bP1$r2\"q\x1b\\", pendingOutput(&terminal));
    try consumeReplies(&terminal);

    // The rejected family differs: Howl supports DECSCL and DECSACE
    // style replies where pinned libvterm returns 0$r for those keys.
    write(&terminal, "\x1bP$qbad\x1b\\\x1bP$q\"p\x1b\\");
    try std.testing.expectEqualStrings("\x1bP0$r\x1b\\\x1bP1$r62\"p\x1b\\", pendingOutput(&terminal));
    try consumeReplies(&terminal);
}

test "DECRQSS replies for owned state and invalid requests" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    write(&terminal, "\x1bP$qr\x1b\\\x1bP$qs\x1b\\\x1bP$q q\x1b\\\x1bP$q\"q\x1b\\\x1bP$qm\x1b\\\x1bP$qbad\x1b\\");
    try std.testing.expectEqualStrings(
        "\x1bP1$r1;4r\x1b\\\x1bP1$r1;8s\x1b\\\x1bP1$r1 q\x1b\\" ++
            "\x1bP1$r2\"q\x1b\\\x1bP1$r0m\x1b\\\x1bP0$r\x1b\\",
        pendingOutput(&terminal),
    );

    try consumeReplies(&terminal);
    write(
        &terminal,
        "\x1b[2;3r\x1b[?69h\x1b[2;7s\x1b[3 q\x1b[1\"q" ++
            "\x1b[2*x\x1b[19;1;3;4:3;5;7;8;9;38;5;200;48;2;1;2;3;58;2;4;5;6;73m\x1b7" ++
            "\x1b[0m\x1b[0\"q\x1b[6 q\x1b8\x1b G",
    );
    try feed(&terminal, "\x90$q");
    try feed(&terminal, "r\x9c\x90$qs\x9c\x90$q q\x9c\x90$q\"q\x9c\x90$q*x\x9c\x90$qm\x9c");
    try std.testing.expectEqualStrings(
        "\x901$r2;3r\x9c\x901$r2;7s\x9c\x901$r3 q\x9c\x901$r1\"q\x9c\x901$r2*x\x9c" ++
            "\x901$r0;1;3;4:3;5;7;8;9;19;38;5;200;48;2;1;2;3;58;2;4;5;6;73m\x9c",
        pendingOutput(&terminal),
    );

    try consumeReplies(&terminal);
    write(
        &terminal,
        "\x1b[1 q\x90$q q\x9c\x1b[2 q\x90$q q\x9c\x1b[3 q\x90$q q\x9c" ++
            "\x1b[4 q\x90$q q\x9c\x1b[5 q\x90$q q\x9c\x1b[6 q\x90$q q\x9c",
    );
    try std.testing.expectEqualStrings(
        "\x901$r1 q\x9c\x901$r2 q\x9c\x901$r3 q\x9c\x901$r4 q\x9c\x901$r5 q\x9c\x901$r6 q\x9c",
        pendingOutput(&terminal),
    );

    try consumeReplies(&terminal);
    write(&terminal, "\x1bc\x1bP$qr\x1b\\\x1bP$qs\x1b\\\x1bP$q q\x1b\\\x1bP$q\"q\x1b\\\x1bP$qm\x1b\\");
    try std.testing.expectEqualStrings(
        "\x1bP1$r1;4r\x1b\\\x1bP1$r1;8s\x1b\\\x1bP1$r1 q\x1b\\" ++
            "\x1bP1$r2\"q\x1b\\\x1bP1$r0m\x1b\\",
        pendingOutput(&terminal),
    );
}

test "DECRQSS reports conformance and page length across framing modes" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    // DECSCL shares DA1's VT220 identity. DECSLPP follows iTerm2's minimum
    // page length of 24 while retaining larger owned screen dimensions.
    try std.testing.expect(!(try terminal.feed("\x1bP$q\"")).stateChanged());
    try std.testing.expect((try terminal.feed("p\x1b\\\x1bP$qt\x1b\\\x1b[c")).stateChanged());
    try std.testing.expectEqualStrings(
        "\x1bP1$r62\"p\x1b\\\x1bP1$r24t\x1b\\\x1b[?62;22c",
        pendingOutput(&terminal),
    );

    try consumeReplies(&terminal);
    try terminal.resize(30, 8);
    write(&terminal, "\x1b G\x90$q\"p\x9c\x90$qt\x9c");
    try std.testing.expectEqualStrings("\x901$r62\"p\x9c\x901$r30t\x9c", pendingOutput(&terminal));
}

test "XTGETTCAP replies preserve ordered names values failures and C1 serialization" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    try std.testing.expect(!(try terminal.feed("\x1bP+q436F;636f6c6f")).stateChanged());
    try std.testing.expect((try terminal.feed("7273;524742;5463;5375;626f677573;4;zz\x1b\\")).stateChanged());
    try std.testing.expectEqualStrings(
        "\x1bP1+r436F=323536\x1b\\" ++
            "\x1bP1+r636f6c6f7273=323536\x1b\\" ++
            "\x1bP1+r524742=38\x1b\\" ++
            "\x1bP1+r5463\x1b\\" ++
            "\x1bP1+r5375\x1b\\" ++
            "\x1bP0+r626f677573\x1b\\" ++
            "\x1bP0+r4\x1b\\" ++
            "\x1bP0+rzz\x1b\\",
        pendingOutput(&terminal),
    );

    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1bP+Q6E616D65\x1b\\")).stateChanged());
    try std.testing.expectEqualStrings("\x1bP0+R6E616D65\x1b\\", pendingOutput(&terminal));

    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b G\x90+q436f;5463\x9c")).stateChanged());
    try std.testing.expectEqualStrings("\x901+r436f=323536\x9c\x901+r5463\x9c", pendingOutput(&terminal));
}

test "XTGETTCAP answers pinned Kitty owned wrap palette focus and bracketed paste capabilities" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();

    // These are fixed capability descriptions, not current mode-state
    // queries. TN and arbitrary terminfo keys remain outside VT ownership.
    try std.testing.expect(!(try terminal.feed("\x1bP+q616d;636363;5846;4245")).stateChanged());
    try std.testing.expect((try terminal.feed(";4244;544e;626f677573\x1b\\")).stateChanged());
    try std.testing.expectEqualStrings(
        "\x1bP1+r616d\x1b\\" ++
            "\x1bP1+r636363\x1b\\" ++
            "\x1bP1+r5846\x1b\\" ++
            "\x1bP1+r4245=1b5b3f3230303468\x1b\\" ++
            "\x1bP1+r4244=1b5b3f323030346c\x1b\\" ++
            "\x1bP0+r544e\x1b\\" ++
            "\x1bP0+r626f677573\x1b\\",
        pendingOutput(&terminal),
    );
    try consumeReplies(&terminal);

    // Disabling autowrap does not revoke the capability to enable it.
    // Focus and bracketed paste modes already have their own VT owners.
    write(&terminal, "\x1b[?7l\x1b[?1004h\x1b[?2004h\x1b G");
    try std.testing.expect((try terminal.feed("\x90+q616D;636363;5846;4245;4244\x9c")).stateChanged());
    try std.testing.expectEqualStrings(
        "\x901+r616D\x9c" ++
            "\x901+r636363\x9c" ++
            "\x901+r5846\x9c" ++
            "\x901+r4245=1b5b3f3230303468\x9c" ++
            "\x901+r4244=1b5b3f323030346c\x9c",
        pendingOutput(&terminal),
    );
    try consumeReplies(&terminal);
    write(&terminal, "\x9b?7$p\x9b?1004$p\x9b?2004$p");
    try std.testing.expectEqualStrings(
        "\x9b?7;2$y\x9b?1004;1$y\x9b?2004;1$y",
        pendingOutput(&terminal),
    );
}

test "XTGETTCAP reports pinned style and cursor controls already owned by VT" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 12);
    defer terminal.deinit();

    // Exact replies from the immutable pinned Kitty get_capabilities oracle.
    // An unfinished DCS cannot publish partial replies or alter terminal state.
    try std.testing.expect(!(try terminal.feed("\x1bP+q736d756c;726d756c;7369746d")).stateChanged());
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));
    try std.testing.expect((try terminal.feed(
        ";7269746d;6369766973;636e6f726d;6376766973;626f677573\x1b\\",
    )).stateChanged());
    try std.testing.expectEqualStrings(
        "\x1bP1+r736d756c=1b5b346d\x1b\\" ++
            "\x1bP1+r726d756c=1b5b32346d\x1b\\" ++
            "\x1bP1+r7369746d=1b5b336d\x1b\\" ++
            "\x1bP1+r7269746d=1b5b32336d\x1b\\" ++
            "\x1bP1+r6369766973=1b5b3f32356c\x1b\\" ++
            "\x1bP1+r636e6f726d=1b5b3f3132681b5b3f323568\x1b\\" ++
            "\x1bP1+r6376766973=1b5b3f31323b323568\x1b\\" ++
            "\x1bP0+r626f677573\x1b\\",
        pendingOutput(&terminal),
    );
    try consumeReplies(&terminal);

    // Every reported value has a concrete existing terminal behavior.
    write(&terminal, "\x1b[4mU\x1b[24mN\x1b[3mI\x1b[23mR");
    const view = terminal.semanticView(0);
    try std.testing.expect(view.cellInfoAt(0, 0).attrs.underline);
    try std.testing.expect(!view.cellInfoAt(0, 1).attrs.underline);
    try std.testing.expect(view.cellInfoAt(0, 2).attrs.italic);
    try std.testing.expect(!view.cellInfoAt(0, 3).attrs.italic);
    write(&terminal, "\x1b[?25l");
    try std.testing.expect(!terminal.semanticView(0).cursor_visible);
    write(&terminal, "\x1b[?12h\x1b[?25h");
    try std.testing.expect(terminal.semanticView(0).cursor_visible);
    try std.testing.expect(terminal.semanticView(0).cursor_blink);
    write(&terminal, "\x1b[?12;25h");
    try std.testing.expect(terminal.semanticView(0).cursor_visible);
    try std.testing.expect(terminal.semanticView(0).cursor_blink);

    // The borrowed spelling of each query name and C1 framing are retained.
    write(&terminal, "\x1b G\x90+q736D756C;6369766973\x9c");
    try std.testing.expectEqualStrings(
        "\x901+r736D756C=1b5b346d\x9c" ++
            "\x901+r6369766973=1b5b3f32356c\x9c",
        pendingOutput(&terminal),
    );
}

test "XTGETTCAP reports pinned alternate screen cursor save and erase controls" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 10);
    defer terminal.deinit();

    // Pinned Kitty terminfo.py get_capabilities supplies these fixed bytes.
    // Caller-selected theme, geometry and TERM identity remain unrepresented.
    try std.testing.expect(!(try terminal.feed("\x1bP+q736d637570;726d637570;7363")).stateChanged());
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));
    try std.testing.expect((try terminal.feed(
        ";7263;636c656172;686f6d65;656c;6564;626f677573\x1b\\",
    )).stateChanged());
    try std.testing.expectEqualStrings(
        "\x1bP1+r736d637570=1b5b3f3130343968\x1b\\" ++
            "\x1bP1+r726d637570=1b5b3f313034396c\x1b\\" ++
            "\x1bP1+r7363=1b37\x1b\\" ++
            "\x1bP1+r7263=1b38\x1b\\" ++
            "\x1bP1+r636c656172=1b5b481b5b324a\x1b\\" ++
            "\x1bP1+r686f6d65=1b5b48\x1b\\" ++
            "\x1bP1+r656c=1b5b4b\x1b\\" ++
            "\x1bP1+r6564=1b5b4a\x1b\\" ++
            "\x1bP0+r626f677573\x1b\\",
        pendingOutput(&terminal),
    );
    try consumeReplies(&terminal);

    write(&terminal, "MAIN\x1b[?1049hALT");
    try std.testing.expectEqual(@as(u21, 'A'), terminal.semanticView(0).cellAt(0, 0));
    write(&terminal, "\x1b[?1049l");
    try std.testing.expectEqual(@as(u21, 'M'), terminal.semanticView(0).cellAt(0, 0));

    write(&terminal, "\x1b[2;4H\x1b7\x1b[H\x1b8");
    try std.testing.expectEqual(@as(u16, 1), terminal.semanticView(0).cursor_row);
    try std.testing.expectEqual(@as(u16, 3), terminal.semanticView(0).cursor_col);
    write(&terminal, "\x1b[H\x1b[2J");
    try std.testing.expectEqual(@as(u21, 0), terminal.semanticView(0).cellAt(0, 0));
    try std.testing.expectEqual(@as(u16, 0), terminal.semanticView(0).cursor_row);
    write(&terminal, "ABCD\x1b[1;2H\x1b[K");
    try std.testing.expectEqual(@as(u21, 'A'), terminal.semanticView(0).cellAt(0, 0));
    try std.testing.expectEqual(@as(u21, 0), terminal.semanticView(0).cellAt(0, 1));
    write(&terminal, "\x1b[2;1HBELOW\x1b[1;2H\x1b[J");
    try std.testing.expectEqual(@as(u21, 'A'), terminal.semanticView(0).cellAt(0, 0));
    try std.testing.expectEqual(@as(u21, 0), terminal.semanticView(0).cellAt(1, 0));

    // Preserve the caller's exact hex spelling and active C1 control form.
    write(&terminal, "\x1b G\x90+q736D637570;636C656172\x9c");
    try std.testing.expectEqualStrings(
        "\x901+r736D637570=1b5b3f3130343968\x9c" ++
            "\x901+r636C656172=1b5b481b5b324a\x9c",
        pendingOutput(&terminal),
    );
}

test "XTGETTCAP reports pinned rendition controls through native SGR state" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 12);
    defer terminal.deinit();

    // Execute the immutable pinned Kitty terminfo.py get_capabilities source
    // independently. The response values must match actual retained VT state.
    try std.testing.expect(!(try terminal.feed("\x1bP+q73677230;6f70;626f6c64;")).stateChanged());
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));
    try std.testing.expect((try terminal.feed(
        "736d736f;726d736f;64696d;726576;626c696e6b;696e766973\x1b\\",
    )).stateChanged());
    try std.testing.expectEqualStrings(
        "\x1bP1+r73677230=1b28421b5b6d\x1b\\" ++
            "\x1bP1+r6f70=1b5b33393b34396d\x1b\\" ++
            "\x1bP1+r626f6c64=1b5b316d\x1b\\" ++
            "\x1bP1+r736d736f=1b5b376d\x1b\\" ++
            "\x1bP1+r726d736f=1b5b32376d\x1b\\" ++
            "\x1bP1+r64696d=1b5b326d\x1b\\" ++
            "\x1bP1+r726576=1b5b376d\x1b\\" ++
            "\x1bP1+r626c696e6b=1b5b356d\x1b\\" ++
            "\x1bP0+r696e766973\x1b\\",
        pendingOutput(&terminal),
    );
    try consumeReplies(&terminal);

    write(&terminal, "\x1b[31;44;1;2;5;7mX\x1b[39;49mY\x1b[27mZ\x1b[mQ");
    const view = terminal.semanticView(0);
    const first = view.cellInfoAt(0, 0).attrs;
    try std.testing.expect(first.bold and first.dim and first.blink and first.reverse);
    try std.testing.expectEqual(Terminal.Color.indexed(1), first.fg);
    try std.testing.expectEqual(Terminal.Color.indexed(4), first.bg);
    const after_op = view.cellInfoAt(0, 1).attrs;
    try std.testing.expect(after_op.bold and after_op.reverse);
    try std.testing.expectEqual(Terminal.default_cell_attrs.fg, after_op.fg);
    try std.testing.expectEqual(Terminal.default_cell_attrs.bg, after_op.bg);
    try std.testing.expect(!view.cellInfoAt(0, 2).attrs.reverse);
    const reset = view.cellInfoAt(0, 3).attrs;
    try std.testing.expect(!reset.bold and !reset.dim and !reset.blink and !reset.reverse);
    try std.testing.expectEqual(Terminal.default_cell_attrs.fg, reset.fg);

    // The pinned sgr0 sequence includes ESC ( B, not only a bare CSI m.
    write(&terminal, "\x1b(0q\x1b(B\x1b[mq");
    try std.testing.expectEqual(@as(u21, 0x2500), terminal.semanticView(0).cellAt(0, 4));
    try std.testing.expectEqual(@as(u21, 'q'), terminal.semanticView(0).cellAt(0, 5));
    write(&terminal, "\x1b G\x90+q73677230;6F70\x9c");
    try std.testing.expectEqualStrings(
        "\x901+r73677230=1b28421b5b6d\x9c" ++
            "\x901+r6F70=1b5b33393b34396d\x9c",
        pendingOutput(&terminal),
    );
}

test "XTGETTCAP advertises pinned fixed input, tab and cursor controls" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 16);
    defer terminal.deinit();
    // Pinned Kitty terminfo.py:get_capabilities, not a guessed terminfo
    // database or a reference-dependent runtime profile.
    try std.testing.expect(!(try terminal.feed("\x1bP+q736d6b78;726d6b78;736d6972;")).stateChanged());
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));
    try std.testing.expect((try terminal.feed(
        "726d6972;736d616d;726d616d;687473;636274;6b636274;63757531;63756631;626f677573\x1b\\",
    )).stateChanged());
    try std.testing.expectEqualStrings(
        "\x1bP1+r736d6b78=1b5b3f3168\x1b\\" ++
            "\x1bP1+r726d6b78=1b5b3f316c\x1b\\" ++
            "\x1bP1+r736d6972=1b5b3468\x1b\\" ++
            "\x1bP1+r726d6972=1b5b346c\x1b\\" ++
            "\x1bP1+r736d616d=1b5b3f3768\x1b\\" ++
            "\x1bP1+r726d616d=1b5b3f376c\x1b\\" ++
            "\x1bP1+r687473=1b48\x1b\\" ++
            "\x1bP1+r636274=1b5b5a\x1b\\" ++
            "\x1bP1+r6b636274=1b5b5a\x1b\\" ++
            "\x1bP1+r63757531=1b5b41\x1b\\" ++
            "\x1bP1+r63756631=1b5b43\x1b\\" ++
            "\x1bP0+r626f677573\x1b\\",
        pendingOutput(&terminal),
    );
    try consumeReplies(&terminal);

    // In the same native terminal, the two DECCKM values select different
    // encoding for a real Up key. This is fixed capability, not mode query.
    try std.testing.expectEqualStrings("\x1b[A", encodeKey(&terminal, .{ .named = .up }, .{}));
    write(&terminal, "\x1b[?1h");
    try std.testing.expectEqualStrings("\x1bOA", encodeKey(&terminal, .{ .named = .up }, .{}));
    write(&terminal, "\x1b[?1l\x1b[?7l\x1b[?7$p");
    try std.testing.expectEqualStrings("\x1b[A", encodeKey(&terminal, .{ .named = .up }, .{}));
    try std.testing.expectEqualStrings("\x1b[?7;2$y", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    write(&terminal, "\x1b[?7h\x1b[?7$p");
    try std.testing.expectEqualStrings("\x1b[?7;1$y", pendingOutput(&terminal));
    try consumeReplies(&terminal);

    // IRM owns actual character insertion rather than just a mode bit.
    write(&terminal, "\x1b[HABC\x1b[1;2H\x1b[4hX\x1b[4lY");
    const view = terminal.semanticView(0);
    try std.testing.expectEqual(@as(u21, 'A'), view.cellAt(0, 0));
    try std.testing.expectEqual(@as(u21, 'X'), view.cellAt(0, 1));
    try std.testing.expectEqual(@as(u21, 'Y'), view.cellAt(0, 2));
    try std.testing.expectEqual(@as(u21, 'C'), view.cellAt(0, 3));

    // An exact HTS creates the only stop after all defaults are cleared;
    // both pinned back-tab aliases then land on the same owned stop.
    write(&terminal, "\x1b[3g\x1b[1;5H\x1bH\x1b[1;1H\t");
    try std.testing.expectEqual(@as(u16, 4), terminal.semanticView(0).cursor_col);
    write(&terminal, "\x1b[1;14H\x1b[Z");
    try std.testing.expectEqual(@as(u16, 4), terminal.semanticView(0).cursor_col);
    write(&terminal, "\x1b[1;14H\x1b[Z");
    try std.testing.expectEqual(@as(u16, 4), terminal.semanticView(0).cursor_col);
    write(&terminal, "\x1b[3;5H\x1b[A\x1b[C");
    try std.testing.expectEqual(@as(u16, 1), terminal.semanticView(0).cursor_row);
    try std.testing.expectEqual(@as(u16, 5), terminal.semanticView(0).cursor_col);

    // Preserve the spelling of the query and honor selected C1 framing.
    write(&terminal, "\x1b G\x90+q736D6B78;6B636274\x9c");
    try std.testing.expectEqualStrings(
        "\x901+r736D6B78=1b5b3f3168\x9c" ++
            "\x901+r6B636274=1b5b5a\x9c",
        pendingOutput(&terminal),
    );
}

test "XTGETTCAP response capacity failure rolls back every requested reply" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();
    const fill = try reply_fill.fill(&terminal, allocator, expected_reply_bytes - 8, false);
    defer allocator.free(fill);

    try std.testing.expectError(
        error.ReplyLimit,
        terminal.feed("\x1bP+q436F;5463\x1b\\"),
    );
    try std.testing.expectEqualSlices(u8, fill, pendingOutput(&terminal));
}

test "DCS configuration commands retain bounded cross-family order" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    try feed(&terminal, "\x1bP+p436F=");
    try feed(&terminal, "7661\x1b\\\x90" ++ "0;1|keys\x9c\x1bP0!uA\x1b\\");
    const expected = [_]struct { kind: Terminal.DcsPayloadKind, payload: []const u8 }{
        .{ .kind = .xtsettcap, .payload = "436F=7661" },
        .{ .kind = .decudk, .payload = "0;1|keys" },
        .{ .kind = .decaupss, .payload = "0!uA" },
    };
    try std.testing.expectEqual(@as(u8, expected.len), terminal.consequenceCount());
    for (expected, 1..) |wanted, generation| {
        const occurrence = terminal.consequenceHead().?.dcs;
        try std.testing.expectEqual(@as(u64, @intCast(generation)), occurrence.generation);
        try std.testing.expectEqual(wanted.kind, occurrence.kind);
        try std.testing.expectEqualStrings(wanted.payload, occurrence.payload);
        try terminal.consumeConsequence(occurrence.generation);
    }
    try std.testing.expect(terminal.consequenceHead() == null);
}

test "iTerm2 DCS payloads retain bounded unescaped occurrences in order" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();

    try std.testing.expect(!(try terminal.feed("\x1bP1000pdiscard\x18")).stateChanged());

    const commands = [_]struct {
        introducer: []const u8,
        payload: []const u8,
        terminator: []const u8,
    }{
        .{ .introducer = "\x1bP1000p", .payload = "tmux-client", .terminator = "\x1b\\" },
        .{ .introducer = "\x90" ++ "2000p", .payload = "ssh-client", .terminator = "\x9c" },
        .{ .introducer = "\x1bPt", .payload = "tmux;wrapped\x1b\x1b[31m", .terminator = "\x1b\\" },
    };
    for (commands) |command| {
        try std.testing.expect(!(try terminal.feed(command.introducer)).stateChanged());
        const split = command.payload.len / 2;
        try std.testing.expect(!(try terminal.feed(command.payload[0..split])).stateChanged());
        try std.testing.expect(!(try terminal.feed(command.payload[split..])).stateChanged());
        try std.testing.expect((try terminal.feed(command.terminator)).stateChanged());
    }

    const expected = [_]struct { kind: Terminal.DcsPayloadKind, payload: []const u8 }{
        .{ .kind = .iterm_tmux_hook, .payload = "tmux-client" },
        .{ .kind = .iterm_ssh_hook, .payload = "ssh-client" },
        .{ .kind = .iterm_tmux_wrap, .payload = "wrapped\x1b[31m" },
    };
    for (expected, 1..) |wanted, generation| {
        const occurrence = terminal.consequenceHead().?.dcs;
        try std.testing.expectEqual(@as(u64, @intCast(generation)), occurrence.generation);
        try std.testing.expectEqual(wanted.kind, occurrence.kind);
        try std.testing.expectEqualStrings(wanted.payload, occurrence.payload);
        try terminal.consumeConsequence(occurrence.generation);
    }

    const ignored = [_][]const u8{
        "\x1bP999punknown\x1b\\",
        "\x1bP1000;1ptrailing-param\x1b\\",
        "\x1bPtother;payload\x1b\\",
    };
    for (ignored) |bytes| try std.testing.expect(!(try terminal.feed(bytes)).stateChanged());
    try std.testing.expect(terminal.consequenceHead() == null);
}

test "newer Kitty color scheme DCS remains unclaimed host policy" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();

    // Kitty a79f376 accepts DCS @kitty-color-scheme|base64-json ST and
    // delegates to the host only after an existing pushed color stack.
    // Howl does not interpret untrusted session color schemes as VT state.
    try std.testing.expect(!(try terminal.feed("\x1bP@kitty-color-scheme|e30=\x1b\\")).stateChanged());
    try std.testing.expect(terminal.consequenceHead() == null);
    try std.testing.expectEqualStrings("", terminal.replyBytes());

    // Unrelated existing Kitty DCS payloads still reach their typed owner.
    try std.testing.expect((try terminal.feed("\x1bP@kitty-echo|hello\x1b\\")).stateChanged());
    const received = terminal.consequenceHead().?.dcs;
    try std.testing.expectEqual(Terminal.DcsPayloadKind.kitty_echo, received.kind);
    try std.testing.expectEqualStrings("hello", received.payload);
}

test "Kitty caller-directed DCS commands retain exact handler payloads in order" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();

    const commands = [_]struct {
        bytes: []const u8,
        kind: Terminal.DcsPayloadKind,
        payload: []const u8,
    }{
        .{ .bytes = "kitty-cmd{\"cmd\":\"ls\"}", .kind = .kitty_remote_command, .payload = "{\"cmd\":\"ls\"}" },
        .{ .bytes = "kitty-overlay-ready|ready", .kind = .kitty_overlay_ready, .payload = "ready" },
        .{ .bytes = "kitty-kitten-result|result", .kind = .kitty_result, .payload = "result" },
        .{ .bytes = "kitty-print|cHJpbnQ=", .kind = .kitty_print, .payload = "cHJpbnQ=" },
        .{ .bytes = "kitty-echo|echo", .kind = .kitty_echo, .payload = "echo" },
        .{ .bytes = "kitty-ssh|ssh", .kind = .kitty_ssh, .payload = "ssh" },
        .{ .bytes = "kitty-ask|ask", .kind = .kitty_askpass, .payload = "ask" },
        .{ .bytes = "kitty-clone|clone", .kind = .kitty_clone, .payload = "clone" },
        .{ .bytes = "kitty-edit|edit", .kind = .kitty_edit, .payload = "edit" },
    };
    for (commands) |command| {
        try std.testing.expect(!(try terminal.feed("\x1bP@")).stateChanged());
        try std.testing.expect(!(try terminal.feed(command.bytes[0 .. command.bytes.len / 2])).stateChanged());
        try std.testing.expect(!(try terminal.feed(command.bytes[command.bytes.len / 2 ..])).stateChanged());
        try std.testing.expect((try terminal.feed("\x1b\\")).stateChanged());
    }
    try std.testing.expectEqual(@as(u8, commands.len), terminal.consequenceCount());
    for (commands, 1..) |wanted, generation| {
        const occurrence = terminal.consequenceHead().?.dcs;
        try std.testing.expectEqual(@as(u64, @intCast(generation)), occurrence.generation);
        try std.testing.expectEqual(wanted.kind, occurrence.kind);
        try std.testing.expectEqualStrings(wanted.payload, occurrence.payload);
        try terminal.consumeConsequence(occurrence.generation);
    }

    try std.testing.expect(!(try terminal.feed("\x1bP@kitty-unknown|drop\x1b\\")).stateChanged());
    try std.testing.expect(terminal.consequenceHead() == null);
}

test "canceled DCS discards its partial consequence before the next complete DCS" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    try feed(&terminal, "\x1bP+p436F=drop\x18");
    try std.testing.expectEqual(@as(?Terminal.DcsPayloadKind, null), dcsPayloadKind(&terminal));
    try std.testing.expectEqual(@as(?[]const u8, null), dcsPayload(&terminal));

    try feed(&terminal, "\x1bP+p436F=keep\x1b\\");
    try std.testing.expectEqual(Terminal.DcsPayloadKind.xtsettcap, dcsPayloadKind(&terminal).?);
    try std.testing.expectEqualStrings("436F=keep", dcsPayload(&terminal).?);
}

test "DCS consequence queue proves sixteen-entry saturation and preserves identity" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    for (0..5) |_| {
        try std.testing.expect((try terminal.feed("\x1bP+pA\x1b\\")).stateChanged());
        try terminal.consumeConsequence(terminal.consequenceHead().?.dcs.generation);
    }
    for (0..16) |_| try std.testing.expect((try terminal.feed("\x1bP+pA\x1b\\")).stateChanged());
    try std.testing.expectEqual(@as(u8, 16), terminal.consequenceCount());
    const head = terminal.consequenceHead().?.dcs;
    try std.testing.expectError(error.ConsequencePressure, terminal.feed("\x1bP+pB\x1b\\"));
    try std.testing.expectEqual(head.generation, terminal.consequenceHead().?.dcs.generation);
    try std.testing.expectEqualStrings("A", terminal.consequenceHead().?.dcs.payload);
    try std.testing.expectError(error.StaleConsequence, terminal.consumeConsequence(head.generation + 1));
}

test "DCS payload bound reports overflow and remains restartable" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    const header = "\x1bP+p436F=";
    const half = (expected_string_control_bytes - 5) / 2;
    const remainder = expected_string_control_bytes - 5 - half;
    try std.testing.expect(!(try terminal.feed(header)).historyLost());
    try std.testing.expect(!(try terminal.feed(&@as([half]u8, @splat('x')))).historyLost());
    try std.testing.expect(!(try terminal.feed(&@as([remainder]u8, @splat('x')))).historyLost());
    try std.testing.expect(!(try terminal.feed("\x1b\\")).historyLost());
    try std.testing.expectEqual(expected_string_control_bytes, dcsPayload(&terminal).?.len);

    try std.testing.expect(!(try terminal.feed(header)).historyLost());
    try std.testing.expect(!(try terminal.feed(&@as([half]u8, @splat('y')))).historyLost());
    try std.testing.expect(!(try terminal.feed(&@as([remainder]u8, @splat('y')))).historyLost());
    try std.testing.expect(!(try terminal.feed("y\x1b\\")).stateChanged());
    try std.testing.expectEqual(expected_string_control_bytes, dcsPayload(&terminal).?.len);
    try std.testing.expectEqual(@as(u8, 'x'), dcsPayload(&terminal).?[5]);

    try terminal.consumeConsequence(terminal.consequenceHead().?.dcs.generation);
    try std.testing.expect(!(try terminal.feed("\x1bP+pkeep\x1b\\")).historyLost());
    try std.testing.expectEqualStrings("keep", dcsPayload(&terminal).?);

    try std.testing.expect((try terminal.feed("\x1bc\x1b[?1049h\x1b[?1049l")).stateChanged());
    try terminal.resize(5, 9);
    try std.testing.expectEqualStrings("keep", dcsPayload(&terminal).?);
}

test "APC PM and SOS retain bounded ordered fallback payloads" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();

    try std.testing.expect(!(try terminal.feed("\x1b_drop\x18")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b_A")).stateChanged());
    try std.testing.expect((try terminal.feed("P\x1b\x1bC\x1b\\\x9ePM\x9c\x1bXSOS\x1b\\")).stateChanged());
    const expected = [_]struct { kind: Terminal.StringPayloadKind, payload: []const u8 }{
        .{ .kind = .apc, .payload = "AP\x1bC" },
        .{ .kind = .pm, .payload = "PM" },
        .{ .kind = .sos, .payload = "SOS" },
    };
    try terminal.resize(5, 9);
    try std.testing.expect((try terminal.feed("\x1b[?1049h\x1b[?1049l\x1bc")).stateChanged());
    try std.testing.expectEqual(@as(u8, expected.len), terminal.consequenceCount());
    for (expected, 1..) |wanted, generation| {
        const occurrence = terminal.consequenceHead().?.string_control;
        try std.testing.expectEqual(@as(u64, @intCast(generation)), occurrence.generation);
        try std.testing.expectEqual(wanted.kind, occurrence.kind);
        try std.testing.expectEqualStrings(wanted.payload, occurrence.payload);
        try terminal.consumeConsequence(occurrence.generation);
    }
    try std.testing.expectEqual(@as(u8, 0), terminal.consequenceCount());
}

test "generic string fallback cancellation overflow and queue saturation preserve identity" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();

    try std.testing.expect(!(try terminal.feed("\x1b_drop\x18")).stateChanged());
    try std.testing.expect(terminal.consequenceHead() == null);
    try std.testing.expect(!(try terminal.feed(
        "\x1b_" ++ @as([2049]u8, @splat('x')) ++ "\x1b\\",
    )).stateChanged());
    try std.testing.expect(terminal.consequenceHead() == null);

    for (0..5) |_| {
        try std.testing.expect((try terminal.feed("\x1b_A\x1b\\")).stateChanged());
        try terminal.consumeConsequence(terminal.consequenceHead().?.string_control.generation);
    }
    for (0..32) |_| try std.testing.expect((try terminal.feed("\x1b^P\x1b\\")).stateChanged());
    const head = terminal.consequenceHead().?.string_control;
    try std.testing.expectError(error.ConsequencePressure, terminal.feed("\x1bXS\x1b\\"));
    try std.testing.expectEqual(head.generation, terminal.consequenceHead().?.string_control.generation);
    try std.testing.expectError(error.StaleConsequence, terminal.consumeConsequence(head.generation + 1));
}

test "generic string aggregate budget rolls back and is reclaimed by consumption" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();
    var sequence = std.ArrayList(u8).empty;
    defer sequence.deinit(allocator);

    try sequence.appendSlice(allocator, "\x1b_");
    try sequence.appendNTimes(allocator, 'a', 1200);
    try sequence.appendSlice(allocator, "\x1b\\");
    try std.testing.expect((try terminal.feed(sequence.items)).stateChanged());
    const first = terminal.consequenceHead().?.string_control;
    try std.testing.expectEqual(@as(u64, 1), first.generation);
    try std.testing.expectEqual(@as(usize, 1200), first.payload.len);

    sequence.clearRetainingCapacity();
    try sequence.appendSlice(allocator, "\x1b^");
    try sequence.appendNTimes(allocator, 'b', 900);
    try sequence.appendSlice(allocator, "\x1b\\");
    try std.testing.expectError(error.ConsequencePressure, terminal.feed(sequence.items));
    try std.testing.expectEqual(@as(u8, 1), terminal.consequenceCount());
    try std.testing.expectEqual(first.generation, terminal.consequenceHead().?.string_control.generation);
    try std.testing.expectEqualStrings(first.payload, terminal.consequenceHead().?.string_control.payload);

    try terminal.consumeConsequence(first.generation);
    try std.testing.expect((try terminal.feed(sequence.items)).stateChanged());
    sequence.clearRetainingCapacity();
    try sequence.appendSlice(allocator, "\x1bX");
    try sequence.appendNTimes(allocator, 'c', 1000);
    try sequence.appendSlice(allocator, "\x1b\\");
    try std.testing.expect((try terminal.feed(sequence.items)).stateChanged());

    const second = terminal.consequenceHead().?.string_control;
    try std.testing.expectEqual(@as(u64, 2), second.generation);
    try std.testing.expectEqual(Terminal.StringPayloadKind.pm, second.kind);
    try std.testing.expectEqual(@as(usize, 900), second.payload.len);
    try terminal.consumeConsequence(second.generation);
    const third = terminal.consequenceHead().?.string_control;
    try std.testing.expectEqual(@as(u64, 3), third.generation);
    try std.testing.expectEqual(Terminal.StringPayloadKind.sos, third.kind);
    try std.testing.expectEqual(@as(usize, 1000), third.payload.len);
}

test "legacy Tektronix C0 and ESC controls retain ordered consequences" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    try std.testing.expect((try terminal.feed(
        "\x1c\x1d\x1e\x1f\x1b\x17\x1b\x1c\x1bl\x1bs",
    )).stateChanged());
    const expected = [_]Terminal.LegacyControlKind{
        .tek_point_plot,
        .tek_graph,
        .tek_incremental_plot,
        .tek_alpha,
        .tek_point_plot,
        .hp_memory_lock,
        .tek_write_thru_short_dashed,
    };
    try std.testing.expectEqual(@as(u16, expected.len), terminal.consequenceCount());
    for (expected, 1..) |kind, id| {
        const occurrence = terminal.consequenceHead().?.legacy_control;
        try std.testing.expectEqual(@as(u64, @intCast(id)), occurrence.generation);
        try std.testing.expectEqual(kind, occurrence.kind);
        try terminal.consumeConsequence(occurrence.generation);
    }
    try std.testing.expect(terminal.consequenceHead() == null);
}

test "XTSAVE and XTRESTORE restore supported DEC private modes" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    write(&terminal, "\x1b[?1h\x1b[?7l\x1b[?25l\x1b[?1004h\x1b[?2004h");
    write(&terminal, "\x1b[?1;7;25;1004;2004s");
    write(&terminal, "\x1b[?1l\x1b[?7h\x1b[?25h\x1b[?1004l\x1b[?2004l");
    write(&terminal, "\x1b[?1;7;25;1004;2004r");
    write(&terminal, "\x1b[?1$p\x1b[?7$p\x1b[?25$p\x1b[?1004$p\x1b[?2004$p");

    const view = visibleView(&terminal, 0);
    try std.testing.expectEqualStrings("\x1bOA", encodeKey(&terminal, .{ .named = .up }, .{}));
    try std.testing.expect(!view.cursor_visible);
    try std.testing.expectEqualStrings("\x1b[I", encodeFocusIn(&terminal));
    var paste = try terminal.encodeInput(allocator, &encode_scratch, .{ .paste = "x" });
    defer paste.deinit();
    try std.testing.expectEqualStrings("\x1b[200~x\x1b[201~", paste.bytes);
    try std.testing.expectEqualStrings("\x1b[?1;1$y\x1b[?7;2$y\x1b[?25;2$y\x1b[?1004;1$y\x1b[?2004;1$y", pendingOutput(&terminal));
}

test "DEC cursor and alternate modes preserve bounded lifecycle truth" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    try std.testing.expect((try terminal.feed(
        "\x1b[?5h\x1b[?6h\x1b[?7l\x1b[?25l\x1b[3;4H\x1b[4 q\x1b[1m\x1b)0\x0e\x1b[?1048h",
    )).stateChanged());
    try std.testing.expect((try terminal.feed(
        "\x1b[?5l\x1b[?6l\x1b[?7h\x1b[?25h\x1b[1;1H\x1b[1 q\x1b[0m\x1b)B\x0f\x1b[?1048l",
    )).stateChanged());
    const restored = terminal.semanticView(0);
    try std.testing.expectEqual(@as(u16, 2), restored.cursor_row);
    try std.testing.expectEqual(@as(u16, 3), restored.cursor_col);
    try std.testing.expectEqual(.underline, restored.cursor_shape);
    try std.testing.expect(!restored.cursor_blink);
    try std.testing.expect(!restored.cursor_visible);
    try std.testing.expect(terminal.presentation().reverse_screen);
    try std.testing.expect((try terminal.feed("q")).stateChanged());
    const restored_cell = terminal.semanticView(0).cellInfoAt(2, 3);
    try std.testing.expectEqual(@as(u21, 0x2500), restored_cell.codepoint);
    try std.testing.expect(restored_cell.attrs.bold);

    try consumeReplies(&terminal);
    const query = try terminal.feed("\x1b[?6$p\x1b[?7$p");
    try std.testing.expect(!query.titleChanged() and !query.iconChanged());
    try std.testing.expectEqualStrings("\x1b[?6;1$y\x1b[?7;2$y", pendingOutput(&terminal));

    try std.testing.expect((try terminal.feed("\x1b[?25h\x1b[?1049h\x1b[?25l")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?1049h")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?1049l")).stateChanged());
    try std.testing.expect(terminal.semanticView(0).cursor_visible);
    try std.testing.expect(!(try terminal.feed("\x1b[?1049l")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?9999h\x1b[?1049x")).stateChanged());

    try std.testing.expect((try terminal.feed("\x1b[?1047hALT")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?1047l")).stateChanged());
    try terminal.resize(5, 10);
    try std.testing.expect((try terminal.feed("\x1b[?1047h")).stateChanged());
    const alternate = terminal.semanticView(0);
    try std.testing.expect(alternate.is_alternate_screen);
    try std.testing.expectEqual(@as(u16, 5), alternate.rows);
    try std.testing.expectEqual(@as(u16, 10), alternate.cols);
    try std.testing.expectEqual(@as(u21, 0), alternate.cellAt(0, 0));
    try std.testing.expectEqual(@as(u16, 0), alternate.cursor_row);
    try std.testing.expectEqual(@as(u16, 0), alternate.cursor_col);
}

test "Kitty alternate-screen modes preserve banks and apply transition effects once" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 6);
    defer terminal.deinit();

    try std.testing.expect((try terminal.feed("MAIN\x1b[?47hALT\x1b[31m")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?47l")).stateChanged());
    try std.testing.expectEqual(@as(u21, 'M'), terminal.semanticView(0).cellAt(0, 0));

    try std.testing.expect((try terminal.feed("\x1b[?47h")).stateChanged());
    var alternate = terminal.semanticView(0);
    try std.testing.expectEqual(@as(u21, 'A'), alternate.cellAt(0, 0));
    try std.testing.expectEqual(@as(u16, 0), alternate.cursor_row);
    try std.testing.expectEqual(@as(u16, 0), alternate.cursor_col);
    try std.testing.expectEqual(Terminal.default_cell_attrs, alternate.cellInfoAt(0, 0).attrs);
    try std.testing.expect(!(try terminal.feed("\x1b[?47h")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?47l")).stateChanged());

    try std.testing.expect((try terminal.feed("\x1b[?1047h")).stateChanged());
    alternate = terminal.semanticView(0);
    try std.testing.expectEqual(@as(u21, 'A'), alternate.cellAt(0, 0));
    try std.testing.expectEqual(@as(u16, 0), alternate.cursor_row);
    try std.testing.expectEqual(@as(u16, 0), alternate.cursor_col);
    try std.testing.expect(!(try terminal.feed("\x1b[?1047h")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?1047l")).stateChanged());

    try std.testing.expect((try terminal.feed("\x1b[2;3H\x1b[?1049hX")).stateChanged());
    try std.testing.expectEqual(@as(u21, 'X'), terminal.semanticView(0).cellAt(0, 0));
    try std.testing.expect(!(try terminal.feed("\x1b[?1049h")).stateChanged());
    try std.testing.expectEqual(@as(u21, 'X'), terminal.semanticView(0).cellAt(0, 0));
    try std.testing.expect((try terminal.feed("\x1b[?1049l")).stateChanged());
    try std.testing.expectEqual(@as(u16, 1), terminal.semanticView(0).cursor_row);
    try std.testing.expectEqual(@as(u16, 2), terminal.semanticView(0).cursor_col);
    try std.testing.expect(!(try terminal.feed("\x1b[?1049l")).stateChanged());

    try std.testing.expect((try terminal.feed("\x1b[?1049h")).stateChanged());
    try std.testing.expectEqual(@as(u21, 0), terminal.semanticView(0).cellAt(0, 0));
}

test "mode 1047 clears only alternate cells and placements on exit" {
    for ([_][]const u8{ "\x1b[?1047l", "\x9b?1047l" }) |command| {
        for (0..command.len + 1) |split| {
            var terminal = try Terminal.init(std.testing.allocator, 4, 8);
            defer terminal.deinit();
            try terminal.setCellPixelSize(1, 6);
            try feed(&terminal, "MAIN\x1b[2;3H\x1b7\x1b[?80h\x1bP7;1q~\x1b\\");
            const primary_placement = terminal.images(0).placement(0).?;
            try feed(&terminal, "\x1b[?47hALT\x1bP7;1q~\x1b\\");
            try std.testing.expectEqual(@as(usize, 2), terminal.images(0).placementCount());
            try std.testing.expect(terminal.images(0).placement(1) != null);
            try feed(&terminal, "\x1b[?47l");
            // Resetting 1047 while primary is selected must not clear the
            // retained alternate bank or change the primary savepoint.
            try std.testing.expect(!(try terminal.feed(command)).stateChanged());
            try feed(&terminal, "\x1b[?1047h");
            try std.testing.expectEqual(@as(u21, 'A'), terminal.semanticView(0).cellAt(0, 0));
            try std.testing.expect(terminal.images(0).placement(1) != null);
            try std.testing.expect(!(try terminal.feed("\x1b[?1047h")).stateChanged());

            const content_generation = terminal.images(0).content_generation;
            try feed(&terminal, command[0..split]);
            try feed(&terminal, command[split..]);
            try std.testing.expect(!terminal.semanticView(0).is_alternate_screen);
            try std.testing.expectEqual(@as(u21, 'M'), terminal.semanticView(0).cellAt(0, 0));
            try std.testing.expectEqual(@as(usize, 1), terminal.images(0).placementCount());
            try std.testing.expectEqualDeep(primary_placement, terminal.images(0).placement(0).?);
            try std.testing.expectEqual(@as(usize, 1), terminal.images(0).imageCount());
            try std.testing.expectEqual(primary_placement.image_id, terminal.images(0).image(0).?.id);
            try std.testing.expect(terminal.images(0).content_generation > content_generation);
            try std.testing.expect(!(try terminal.feed(command)).stateChanged());
            try feed(&terminal, "\x1b[1;1H\x1b8");
            try std.testing.expectEqual(@as(u16, 1), terminal.semanticView(0).cursor_row);
            try std.testing.expectEqual(@as(u16, 2), terminal.semanticView(0).cursor_col);

            try feed(&terminal, "\x1b[?47h");
            const alt = terminal.semanticView(0);
            for (0..alt.rows) |row| {
                for (0..alt.cols) |col| {
                    try std.testing.expectEqual(@as(u21, 0), alt.cellAt(@intCast(row), @intCast(col)));
                }
            }
            try std.testing.expectEqual(@as(u32, 0), alt.history_count);
            try std.testing.expect(terminal.images(0).placement(0) == null);
        }
    }
}

test "DEC screen origin and autowrap modes own exact repeated command effects" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();

    try std.testing.expect((try terminal.feed("\x1b[1;8HX")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?7")).stateChanged());
    // Repeating the already-enabled autowrap mode must not erase a pending
    // exact-fill wrap. Nothing in the cursor owner changed.
    try std.testing.expect(!(try terminal.feed("h")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?7h")).stateChanged());

    try std.testing.expect((try terminal.feed("\x1b[?5h")).stateChanged());
    try std.testing.expect(terminal.presentation().reverse_screen);
    try std.testing.expect(!(try terminal.feed("\x1b[?5h")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?5l")).stateChanged());
    try std.testing.expect(!terminal.presentation().reverse_screen);
    try std.testing.expect(!(try terminal.feed("\x1b[?5l")).stateChanged());

    try std.testing.expect((try terminal.feed("\x1b[2;4r\x1b[?69h\x1b[3;6s\x1b[4;7H")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?6h")).stateChanged());
    try std.testing.expectEqual(@as(u16, 1), terminal.semanticView(0).cursor_row);
    try std.testing.expectEqual(@as(u16, 2), terminal.semanticView(0).cursor_col);
    try std.testing.expect(!(try terminal.feed("\x1b[?6h")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[2;2H\x1b[?6h")).stateChanged());
    try std.testing.expectEqual(@as(u16, 1), terminal.semanticView(0).cursor_row);
    try std.testing.expectEqual(@as(u16, 2), terminal.semanticView(0).cursor_col);
    try std.testing.expect((try terminal.feed("\x1b[?6l")).stateChanged());
    try std.testing.expectEqual(@as(u16, 0), terminal.semanticView(0).cursor_row);
    try std.testing.expectEqual(@as(u16, 0), terminal.semanticView(0).cursor_col);
    try std.testing.expect(!(try terminal.feed("\x1b[?6l")).stateChanged());

    try std.testing.expect((try terminal.feed("\x1b[?69l\x1b[?47h\x1b#6\x1b[?47l\x1b[?69h\x1b[?47h")).stateChanged());
    try std.testing.expectEqual(.double_width, terminal.semanticView(0).lineGeometry(0));
    try std.testing.expect((try terminal.feed("\x1b[?69h")).stateChanged());
    try std.testing.expectEqual(.single_width, terminal.semanticView(0).lineGeometry(0));
    try std.testing.expect(!(try terminal.feed("\x1b[?69h")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?47l\x1b[?69l")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?69l")).stateChanged());

    try std.testing.expect((try terminal.feed("\x1b[1;8HA\x1b[?7l")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?7l")).stateChanged());
    try std.testing.expect((try terminal.feed("B")).stateChanged());
    try std.testing.expectEqual(@as(u21, 'B'), terminal.semanticView(0).cellAt(0, 7));
    try std.testing.expect((try terminal.feed("\x1b[?7h")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?7h")).stateChanged());
}

test "pinned iTerm2 passive mode setters mark dirty on repeat unlike Howl" {
    // Pinned VT100Terminal.m setReverseVideo, setAutorepeatMode, and
    // setSendUnsolicitedDarkModeDSR always set dirty, even on identical
    // values. Howl owns only observable state transitions, preserving
    // pending exact-fill wrap across those passive commands.
    for ([_][]const u8{ "\x1b[?5h", "\x1b[?8h", "\x1b[?2031h" }) |command| {
        var terminal = try Terminal.init(std.testing.allocator, 2, 4);
        defer terminal.deinit();
        try std.testing.expect((try terminal.feed("ABCD")).stateChanged());
        const first = try terminal.feed(command);
        try std.testing.expect(first.stateChanged() or std.mem.eql(u8, command, "\x1b[?8h"));
        const before = terminal.semanticSequence();
        try std.testing.expect(!(try terminal.feed(command)).stateChanged());
        try std.testing.expectEqual(before, terminal.semanticSequence());
        try std.testing.expect((try terminal.feed("Z")).stateChanged());
        try std.testing.expectEqual(@as(u21, 'Z'), terminal.semanticView(0).cellAt(1, 0));
    }
}

test "Kitty DECSCNM toggles global reverse screen without consuming pending wrap" {
    // Pinned kitty/screen.c:set_mode_from_const marks presentation dirty
    // on a transition, but it neither moves the cursor nor changes its
    // phantom column. The same screen mode applies to either text bank.
    for ([_]struct { enable: bool, command: []const u8, reply: []const u8 }{
        .{ .enable = true, .command = "\x1b[?5h", .reply = "\x1b[?5;1$y" },
        .{ .enable = false, .command = "\x1b[?5l", .reply = "\x1b[?5;2$y" },
    }) |case| {
        var terminal = try Terminal.init(std.testing.allocator, 2, 3);
        defer terminal.deinit();
        if (!case.enable) write(&terminal, "\x1b[?5h");
        write(&terminal, "ABC");
        try std.testing.expect((try terminal.feed(case.command)).stateChanged());
        try std.testing.expectEqual(case.enable, terminal.presentation().reverse_screen);
        try std.testing.expect(!(try terminal.feed(case.command)).stateChanged());
        write(&terminal, "\x1b[?5$p");
        try std.testing.expectEqualStrings(case.reply, pendingOutput(&terminal));
        try consumeReplies(&terminal);
        write(&terminal, "\x1b[?47h");
        try std.testing.expectEqual(case.enable, terminal.presentation().reverse_screen);
        write(&terminal, "\x1b[?5$p");
        try std.testing.expectEqualStrings(case.reply, pendingOutput(&terminal));
        try consumeReplies(&terminal);
        write(&terminal, "\x1b[?47l");
        try std.testing.expectEqual(case.enable, terminal.presentation().reverse_screen);
        write(&terminal, "D");
        const view = terminal.semanticView(0);
        try std.testing.expectEqual(@as(u21, 'A'), view.cellAt(0, 0));
        try std.testing.expectEqual(@as(u21, 'B'), view.cellAt(0, 1));
        try std.testing.expectEqual(@as(u21, 'C'), view.cellAt(0, 2));
        try std.testing.expectEqual(@as(u21, 'D'), view.cellAt(1, 0));
        try std.testing.expectEqualStrings("", pendingOutput(&terminal));
    }
}

test "libvterm DECCKM keeps global key mode and exact phantom across both banks" {
    // Pinned libvterm src/state.c:set_dec_mode(1) only assigns mode.cursor.
    // There is no host property callback, cursor motion or bank-local copy.
    for ([_]struct { toggle: []const u8, key: []const u8, report: []const u8 }{
        .{ .toggle = "\x1b[?1h", .key = "\x1bOA", .report = "\x1b[?1;1$y" },
        .{ .toggle = "\x1b[?1l", .key = "\x1b[A", .report = "\x1b[?1;2$y" },
    }) |case| {
        var terminal = try Terminal.init(std.testing.allocator, 3, 3);
        defer terminal.deinit();
        try std.testing.expect((try terminal.feed("ABC")).stateChanged());
        const split = case.toggle.len - 1;
        try std.testing.expect(!(try terminal.feed(case.toggle[0..split])).stateChanged());
        const transitioned = try terminal.feed(case.toggle[split..]);
        try std.testing.expectEqual(case.toggle[case.toggle.len - 1] == 'h', transitioned.stateChanged());
        try std.testing.expectEqualStrings(case.key, encodeKey(&terminal, .{ .named = .up }, .{}));
        write(&terminal, "\x1b[?1$p");
        try std.testing.expectEqualStrings(case.report, pendingOutput(&terminal));
        try consumeReplies(&terminal);
        // The same global cursor-key setting survives a screen switch.
        write(&terminal, "\x1b[?47h");
        try std.testing.expectEqualStrings(case.key, encodeKey(&terminal, .{ .named = .up }, .{}));
        write(&terminal, "\x1b[?1$p");
        try std.testing.expectEqualStrings(case.report, pendingOutput(&terminal));
        try consumeReplies(&terminal);
        write(&terminal, "\x1b[?47l");
        try std.testing.expectEqualStrings(case.key, encodeKey(&terminal, .{ .named = .up }, .{}));
        // Passive repeated assignment remains a no-op, not an implicit
        // cursor motion that discharges the exact-fill pending autowrap.
        try std.testing.expect(!(try terminal.feed(case.toggle)).stateChanged());
        try std.testing.expect((try terminal.feed("D")).stateChanged());
        const view = terminal.semanticView(0);
        try std.testing.expectEqual(@as(u21, 'C'), view.cellAt(0, 2));
        try std.testing.expectEqual(@as(u21, 'D'), view.cellAt(1, 0));
    }
}

test "libvterm screen and cursor property changes have no host veto in native mode policy" {
    // Pinned libvterm src/state.c:vterm_state_set_termprop calls a
    // registered settermprop callback and rejects the property if it vetoes
    // it. Howl deliberately owns its host-neutral state without such a
    // per-mode external permission callback. Both keep the cursor phantom.
    for ([_]struct {
        command: []const u8,
        query: []const u8,
        expected: []const u8,
        visibility: bool,
        reverse: bool,
    }{
        .{ .command = "\x1b[?5h", .query = "\x1b[?5$p", .expected = "\x1b[?5;1$y", .visibility = true, .reverse = true },
        .{ .command = "\x1b[?25l", .query = "\x1b[?25$p", .expected = "\x1b[?25;2$y", .visibility = false, .reverse = false },
    }) |case| {
        var terminal = try Terminal.init(std.testing.allocator, 2, 3);
        defer terminal.deinit();
        write(&terminal, "ABC");
        try std.testing.expect((try terminal.feed(case.command)).stateChanged());
        try std.testing.expectEqual(case.reverse, terminal.presentation().reverse_screen);
        try std.testing.expectEqual(case.visibility, terminal.semanticView(0).cursor_visible);
        write(&terminal, case.query);
        try std.testing.expectEqualStrings(case.expected, pendingOutput(&terminal));
        try consumeReplies(&terminal);
        try std.testing.expect(!(try terminal.feed(case.command)).stateChanged());
        write(&terminal, "D");
        const view = terminal.semanticView(0);
        try std.testing.expectEqual(@as(u21, 'C'), view.cellAt(0, 2));
        try std.testing.expectEqual(@as(u21, 'D'), view.cellAt(1, 0));
    }
}

test "DEC 1048 restores saved pending autowrap through the screen owner" {
    // The cursor savepoint captures wrap_pending. A mode dispatcher must
    // not immediately erase the state restored by that same owner.
    var terminal = try Terminal.init(std.testing.allocator, 2, 3);
    defer terminal.deinit();
    try std.testing.expect((try terminal.feed("ABC")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?1048h")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[1;1H")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?1048l")).stateChanged());
    try std.testing.expect((try terminal.feed("D")).stateChanged());
    const view = terminal.semanticView(0);
    try std.testing.expectEqual(@as(u21, 'A'), view.cellAt(0, 0));
    try std.testing.expectEqual(@as(u21, 'B'), view.cellAt(0, 1));
    try std.testing.expectEqual(@as(u21, 'C'), view.cellAt(0, 2));
    try std.testing.expectEqual(@as(u21, 'D'), view.cellAt(1, 0));
    try std.testing.expectEqual(@as(u16, 1), view.cursor_row);
    try std.testing.expectEqual(@as(u16, 1), view.cursor_col);
}

test "noncursor DEC mode assignments do not destroy pending autowrap" {
    // Pinned Kitty screen.c:set_mode_from_const changes these mode flags
    // without moving the cursor. The exact-fill phantom survives such a
    // control transition and causes the next printable to wrap normally.
    for ([_][]const u8{
        "\x1b[?1000h", "\x1b[?1000l",
        "\x1b[?1004h", "\x1b[?1004l",
        "\x1b[?1006h", "\x1b[?1006l",
        "\x1b[?2004h", "\x1b[?2004l",
    }) |mode_command| {
        var terminal = try Terminal.init(std.testing.allocator, 2, 3);
        defer terminal.deinit();
        try std.testing.expect((try terminal.feed("ABC")).stateChanged());
        const split = mode_command.len - 1;
        try std.testing.expect(!(try terminal.feed(mode_command[0..split])).stateChanged());
        const toggled = try terminal.feed(mode_command[split..]);
        try std.testing.expectEqual(mode_command[mode_command.len - 1] == 'h', toggled.stateChanged());
        try std.testing.expect((try terminal.feed("D")).stateChanged());
        const view = terminal.semanticView(0);
        try std.testing.expectEqual(@as(u21, 'A'), view.cellAt(0, 0));
        try std.testing.expectEqual(@as(u21, 'B'), view.cellAt(0, 1));
        try std.testing.expectEqual(@as(u21, 'C'), view.cellAt(0, 2));
        try std.testing.expectEqual(@as(u21, 'D'), view.cellAt(1, 0));
        try std.testing.expectEqual(@as(u16, 1), view.cursor_row);
        try std.testing.expectEqual(@as(u16, 1), view.cursor_col);
    }
}

test "pinned Kitty passive DEC input modes preserve pending wrap in native VT" {
    // Frozen Kitty screen.c::set_mode_from_const applies SIMPLE_MODE to
    // DECARM(8), COLOR_PREFERENCE_NOTIFICATION(2031), and
    // HANDLE_TERMIOS_SIGNALS(19997), never touching the cursor. Howl
    // likewise preserves exact-fill wrap across the typed mode toggles,
    // unlike stale historical coverage descriptions.
    for ([_]u16{ 8, 2031, 19997 }) |mode| {
        var terminal = try Terminal.init(std.testing.allocator, 2, 4);
        defer terminal.deinit();
        try std.testing.expect((try terminal.feed("ABCD")).stateChanged());
        var command: [32]u8 = undefined;
        const enable = try std.fmt.bufPrint(&command, "\x1b[?{d}h", .{mode});
        try std.testing.expectEqual(mode != 8, (try terminal.feed(enable)).stateChanged());
        const disable = try std.fmt.bufPrint(&command, "\x1b[?{d}l", .{mode});
        try std.testing.expect((try terminal.feed(disable)).stateChanged());
        try std.testing.expect((try terminal.feed("Z")).stateChanged());
        const view = terminal.semanticView(0);
        try std.testing.expectEqual(@as(u21, 'D'), view.cellAt(0, 3));
        try std.testing.expectEqual(@as(u21, 'Z'), view.cellAt(1, 0));
        try std.testing.expectEqual(@as(u16, 1), view.cursor_row);
        try std.testing.expectEqual(@as(u16, 1), view.cursor_col);
    }
}

test "ignored and unknown DEC modes preserve pending wrap and grid state" {
    const modes = [_]u16{ 2, 4, 20, 42, 7727, std.math.maxInt(u16) };
    const finals = [_]u8{ 'h', 'l' };

    for (modes) |mode| for (finals) |final| {
        var terminal = try Terminal.init(std.testing.allocator, 2, 2);
        defer terminal.deinit();
        try std.testing.expect((try terminal.feed("AB")).stateChanged());

        var bytes: [16]u8 = undefined;
        const prefix = try std.fmt.bufPrint(bytes[0..], "\x1b[?{d}", .{mode});
        try std.testing.expect(!(try terminal.feed(prefix)).stateChanged());
        try std.testing.expect(!(try terminal.feed(&.{final})).stateChanged());
        try std.testing.expectEqual(@as(u21, 'A'), terminal.semanticView(0).cellAt(0, 0));
        try std.testing.expectEqual(@as(u21, 'B'), terminal.semanticView(0).cellAt(0, 1));

        try std.testing.expect((try terminal.feed("C")).stateChanged());
        try std.testing.expectEqual(@as(u21, 'C'), terminal.semanticView(0).cellAt(1, 0));
    };
}

test "Kitty application escape mode rejection is an exact no-op for both toggle values" {
    // Frozen Kitty's 7727 branch logs a diagnostic and returns without
    // changing state. Diagnostic logging is not terminal protocol output.
    for ([_][]const u8{ "\x1b[?7727h", "\x1b[?7727l", "\x9b?7727h", "\x9b?7727l" }) |command| {
        var terminal = try Terminal.init(std.testing.allocator, 2, 2);
        defer terminal.deinit();
        try std.testing.expect((try terminal.feed("AB")).stateChanged());
        const semantic_before = terminal.semanticSequence();
        const content_before = terminal.contentSequence();
        const split = command.len - 1;
        try std.testing.expect(!(try terminal.feed(command[0..split])).stateChanged());
        try std.testing.expect(!(try terminal.feed(command[split..])).stateChanged());
        try std.testing.expectEqual(semantic_before, terminal.semanticSequence());
        try std.testing.expectEqual(content_before, terminal.contentSequence());
        try std.testing.expectEqual(@as(u21, 'A'), terminal.semanticView(0).cellAt(0, 0));
        try std.testing.expectEqual(@as(u21, 'B'), terminal.semanticView(0).cellAt(0, 1));
        try std.testing.expectEqual(@as(usize, 0), pendingOutput(&terminal).len);
        try std.testing.expectEqual(@as(u8, 0), terminal.consequenceCount());
        // The ignored mode neither consumes pending wrap nor poisons the
        // next input sequence. Its mode query is correctly unknown (0).
        try std.testing.expect((try terminal.feed("C\x1b[?7727$p")).stateChanged());
        try std.testing.expectEqual(@as(u21, 'C'), terminal.semanticView(0).cellAt(1, 0));
        try std.testing.expectEqualStrings("\x1b[?7727;0$y", pendingOutput(&terminal));
    }
}

test "application keypad modes affect keypad encoding and DECRQM" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    try std.testing.expectEqualStrings("1", encodeKey(&terminal, .{ .named = .keypad_1 }, .{}));
    try std.testing.expectEqualStrings("\r", encodeKey(&terminal, .{ .named = .keypad_enter }, .{}));

    write(&terminal, "\x1b=\x1b[?66$p");
    try std.testing.expectEqualStrings("\x1b[?66;1$y", pendingOutput(&terminal));
    try std.testing.expectEqualStrings("\x1bOq", encodeKey(&terminal, .{ .named = .keypad_1 }, .{}));
    try std.testing.expectEqualStrings("\x1bOM", encodeKey(&terminal, .{ .named = .keypad_enter }, .{}));

    write(&terminal, "\x1b>");
    try std.testing.expectEqualStrings("1", encodeKey(&terminal, .{ .named = .keypad_1 }, .{}));
}

test "pinned Kitty rejects application resize CSI while Howl retains host intent" {
    // Frozen kitty/vt-parser.c::dispatch_csi case 't' explicitly rejects
    // selectors 4 and 8 with no screen call or window request. Native
    // Howl keeps caller-neutral requests for app policy to decline.
    for ([_]struct { bytes: []const u8, expected: Terminal.ContainerRequest }{
        .{ .bytes = "\x1b[4;80;160t", .expected = .{ .resize_pixels = .{ .height = 80, .width = 160 } } },
        .{ .bytes = "\x1b[8;12;34t", .expected = .{ .resize_cells = .{ .rows = 12, .cols = 34 } } },
    }) |case| {
        var terminal = try Terminal.init(std.testing.allocator, 4, 20);
        defer terminal.deinit();
        try std.testing.expect((try terminal.feed("X")).stateChanged());
        const initial = terminal.semanticView(0);
        const data = case.bytes;
        try std.testing.expect(!(try terminal.feed(data[0 .. data.len - 1])).stateChanged());
        try std.testing.expect((try terminal.feed(data[data.len - 1 ..])).stateChanged());
        const occurrence = terminal.consequenceHead().?.container;
        try std.testing.expectEqualDeep(case.expected, occurrence.request);
        try std.testing.expectEqual(@as(u16, 1), terminal.consequenceCount());
        try std.testing.expectEqual(initial.rows, terminal.semanticView(0).rows);
        try std.testing.expectEqual(initial.cols, terminal.semanticView(0).cols);
        try std.testing.expectEqual(@as(u21, 'X'), terminal.semanticView(0).cellAt(0, 0));
        try std.testing.expectEqualStrings("", pendingOutput(&terminal));
        try terminal.consumeConsequence(occurrence.generation);
        try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
    }
}

test "pinned Kitty ESC keypad handlers are GUI-owned while Howl changes VT mode" {
    // Frozen Kitty screen.c::screen_normal_keypad_mode and
    // ::screen_alternate_keypad_mode are explicitly empty C handlers;
    // its comment delegates keypad interpretation to the GUI. Howl
    // escProcess owns mode 66 and typed keypad encoding directly.
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();
    try std.testing.expect((try terminal.feed("\x1b=")).stateChanged());
    try std.testing.expectEqualStrings("\x1bOq", encodeKey(&terminal, .{ .named = .keypad_1 }, .{}));
    try std.testing.expect((try terminal.feed("\x1b[?66$p")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?66;1$y", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b>")).stateChanged());
    try std.testing.expectEqualStrings("1", encodeKey(&terminal, .{ .named = .keypad_1 }, .{}));
    try std.testing.expect((try terminal.feed("\x1b[?66$p")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?66;2$y", pendingOutput(&terminal));
}

test "terminal: iTerm2 two-operand graphics and host controls remain unsupported" {
    // Pinned iTerm2 accepts two-operand XTSMGRAPHICS read queries, host
    // Sixel geometry, set/reset, ReGIS and unknown-property status reports.
    // Howl answers only common xterm-origin three-operand register reads
    // from its actual Sixel capacity, without introducing a host interface.
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    try std.testing.expect((try terminal.feed("AB")).stateChanged());
    const before = terminal.semanticSequence();
    for ([_][]const u8{
        "\x1b[?1;1S", // read sixel palette register count
        "\x1b[?1;3;32S", // request set of register count
        "\x1b[?2;1S", // request sixel geometry
        "\x1b[?3;1S", // ReGIS unsupported reply
        "\x1b[?9;1S", // unknown-property status reply
    }) |sequence| {
        const split = sequence.len - 1;
        try std.testing.expect(!(try terminal.feed(sequence[0..split])).stateChanged());
        try std.testing.expect(!(try terminal.feed(sequence[split..])).stateChanged());
        try std.testing.expectEqual(before, terminal.semanticSequence());
        try std.testing.expectEqualStrings("", terminal.replyBytes());
        try std.testing.expectEqual(@as(u8, 0), terminal.consequenceCount());
        try std.testing.expectEqual(@as(u21, 'A'), terminal.semanticView(0).cellAt(0, 0));
        try std.testing.expectEqual(@as(u21, 'B'), terminal.semanticView(0).cellAt(0, 1));
    }
    // A subsequent ordinary text/rendition command must still work.
    try std.testing.expect((try terminal.feed("\x1b[31mC")).stateChanged());
    const cell = terminal.semanticView(0).cellInfoAt(0, 2);
    try std.testing.expectEqual(@as(u21, 'C'), cell.codepoint);
    try std.testing.expectEqual(Terminal.Color.indexed(1), cell.attrs.fg);
}

test "terminal: XTSMGRAPHICS reads only its owned Sixel register count" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();

    // The xterm-origin three-operand grammar shares a register count with
    // iTerm2, but not its permissive two-operand admission or host geometry.
    try std.testing.expect(!(try terminal.feed("\x1b[?1;1")).stateChanged());
    try std.testing.expectEqualStrings("", terminal.replyBytes());
    try std.testing.expect((try terminal.feed(";0S")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?1;0;256S", terminal.replyBytes());
    try consumeReplies(&terminal);

    try std.testing.expect((try terminal.feed("\x1b[?1;4;0S")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?1;0;256S", terminal.replyBytes());
    try consumeReplies(&terminal);

    // No false promise of mutable palette size, ReGIS, or host pixel size.
    for ([_][]const u8{
        "\x1b[?1;1S",   "\x1b[?1;3;32S", "\x1b[?2;1;0S",
        "\x1b[?3;1;0S", "\x1b[?1;5;0S",  "\x1b[?1;1;0;0S",
    }) |unsupported| {
        try std.testing.expect(!(try terminal.feed(unsupported)).stateChanged());
        try std.testing.expectEqualStrings("", terminal.replyBytes());
    }

    // The host-selected C1 framing applies to this reply like every other
    // fixed terminal status; the query never mutates screen or image state.
    const before_cell = terminal.semanticView(0).cellInfoAt(0, 0);
    const before_colors = terminal.presentation();
    write(&terminal, "\x1b G\x9b?1;1;0S");
    try std.testing.expectEqualStrings("\x9b?1;0;256S", terminal.replyBytes());
    try std.testing.expectEqualDeep(before_cell, terminal.semanticView(0).cellInfoAt(0, 0));
    try std.testing.expectEqualDeep(before_colors, terminal.presentation());
}

test "terminal: XTSMGRAPHICS full reply queue rolls back without mutation" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 2, 8);
    defer terminal.deinit();
    const fill = try reply_fill.fill(&terminal, allocator, expected_reply_bytes, false);
    defer allocator.free(fill);
    const before = terminal.semanticSequence();
    try std.testing.expectError(error.ReplyLimit, terminal.feed("\x1b[?1;1;0S"));
    try std.testing.expectEqualSlices(u8, fill, terminal.replyBytes());
    try std.testing.expectEqual(before, terminal.semanticSequence());
}

test "xterm XTQMODKEYS wins the DEC printer CSI question-mark 4 m collision" {
    // Indexed ruling: protocol_coverage.yml, libvterm.csi.decsgr.
    // xterm owns XTQMODKEYS (CSI ?4m -> CSI >4;level m). Pinned
    // libvterm/DEC printer DECSGR instead changes small/superscript
    // baseline without a reply. One deterministic parser chooses xterm.
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();

    // Set xterm modifyOtherKeys to 2 and query across fragmented input.
    try std.testing.expect((try terminal.feed("\x1b[>4;2m")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b[?")).stateChanged());
    try std.testing.expect((try terminal.feed("4m")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[>4;2m", pendingOutput(&terminal));
    try consumeReplies(&terminal);

    // The C1-CSI alias must take the same singular owner, exactly once.
    try std.testing.expect((try terminal.feed("\x9b?4m")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[>4;2m", pendingOutput(&terminal));
    try consumeReplies(&terminal);

    // Historical printer subscript/baseline requests do not create a
    // second retained rendering model or emit unsolicited replies.
    try std.testing.expect(!(try terminal.feed("\x1b[?5m\x1b[?24m")).stateChanged());
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));
    try std.testing.expect((try terminal.feed("\x1b[1mQ")).stateChanged());
    const cell = terminal.semanticView(0).cellInfoAt(0, 0);
    try std.testing.expectEqual(@as(u21, 'Q'), cell.codepoint);
    try std.testing.expect(cell.attrs.bold);
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));
}

test "libvterm private DECSGR baseline collides with native modifyOtherKeys query" {
    // Pinned libvterm src/state.c:on_csi LEADER('?',0x6d) interprets
    // 4,5,24 as superscript, subscript and baseline reset, updating
    // src/pen.c SMALL/BASELINE without any reply bytes. Howl reserves
    // CSI ?4m for xterm modifyOtherKeys query; 5/24 do nothing.
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();
    try std.testing.expect(!(try terminal.feed("\x1b[?")).stateChanged());
    try std.testing.expect((try terminal.feed("4m")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[>4;0m", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try std.testing.expect(!(try terminal.feed("\x1b[?5m\x1b[?24m")).stateChanged());
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));
    // Xterm specifies exactly one Pp resource; trailing DEClaser operands
    // must neither mutate rendition nor accidentally trigger an XTQ reply.
    const sequence = terminal.semanticSequence();
    try std.testing.expect(!(try terminal.feed("\x1b[?4;5;24m")).stateChanged());
    try std.testing.expectEqual(sequence, terminal.semanticSequence());
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));
    try std.testing.expect((try terminal.feed("\x1b[?4m")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[>4;0m", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    // Ordinary rendition remains independent, with no unsolicited
    // private baseline state leaking into canonical cell attributes.
    try std.testing.expect((try terminal.feed("\x1b[1mA")).stateChanged());
    const cell = terminal.semanticView(0).cellInfoAt(0, 0);
    try std.testing.expect(cell.attrs.bold);
    try std.testing.expectEqual(@as(u21, 'A'), cell.codepoint);
    try std.testing.expectEqualStrings("", pendingOutput(&terminal));
}

test "modifyOtherKeys set query disable and encoding" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    try std.testing.expectEqualStrings("\x1ba", encodeKey(
        &terminal,
        try Terminal.Key.initUnicode('a'),
        .{ .alt = true },
    ));
    write(&terminal, "\x1b[>4;2m\x1b[?4m");
    try std.testing.expectEqualStrings("\x1b[>4;2m", pendingOutput(&terminal));
    try std.testing.expectEqualStrings("\x1b[27;3;97~", encodeKey(&terminal, try Terminal.Key.initUnicode('a'), .{ .alt = true }));
    try std.testing.expectEqualStrings("a", encodeKey(&terminal, try Terminal.Key.initUnicode('a'), .{}));

    write(&terminal, "\x1b[>4;3m");
    try std.testing.expectEqualStrings("\x1b[27;1;97~", encodeKey(&terminal, try Terminal.Key.initUnicode('a'), .{}));

    write(&terminal, "\x1b[>4n");
    try std.testing.expectEqualStrings("\x1ba", encodeKey(
        &terminal,
        try Terminal.Key.initUnicode('a'),
        .{ .alt = true },
    ));
}

test "XTQMODKEYS reports every retained resource-four value across framing and splits" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();
    // The selected query is resource four, not the author's wider set
    // of modifier resources. Exercise every existing representable
    // nonnegative value and the separately admitted disable sentinel.
    for ([_]bool{ false, true }) |eight_bit| {
        const csi = if (eight_bit) "\x9b" else "\x1b[";
        try feed(&terminal, if (eight_bit) "\x1b G" else "\x1b F");
        try feed(&terminal, "\x1b[1;31mA\x1b[>4;1f\x1b[>8u");
        for (0..129) |index| {
            const disabled = index == 128;
            var set_buf: [32]u8 = undefined;
            const set = if (disabled) "\x1b[>4n" else try std.fmt.bufPrint(&set_buf, "\x1b[>4;{d}m", .{index});
            try feed(&terminal, set);
            const expected_value: i8 = if (disabled) -1 else @intCast(index);
            const modes = terminal.interactionState();
            try std.testing.expectEqual(expected_value, modes.modify_other_keys);
            var reply_buf: [32]u8 = undefined;
            const expected = try std.fmt.bufPrint(&reply_buf, "{s}>4;{d}m", .{ csi, if (disabled) @as(usize, 65535) else index });
            for ([_][]const u8{ "\x1b[", "\x9b" }) |input_csi| for ([_][]const u8{ "?4m", "?0004m" }) |body| {
                var query_buf: [16]u8 = undefined;
                const query = try std.fmt.bufPrint(&query_buf, "{s}{s}", .{ input_csi, body });
                for (0..query.len + 1) |split| {
                    const view = terminal.semanticView(0);
                    const cell = view.cellInfoAt(0, 0);
                    const before = terminal.semanticSequence();
                    const first = try terminal.feed(query[0..split]);
                    try std.testing.expectEqual(split == query.len, first.stateChanged());
                    if (split != query.len) {
                        try std.testing.expectEqualStrings("", terminal.replyBytes());
                        try std.testing.expectEqual(before, terminal.semanticSequence());
                    }
                    const second = try terminal.feed(query[split..]);
                    try std.testing.expectEqual(split != query.len, second.stateChanged());
                    try std.testing.expectEqualStrings(expected, terminal.replyBytes());
                    try std.testing.expectEqualDeep(modes, terminal.interactionState());
                    const after = terminal.semanticView(0);
                    try std.testing.expectEqual(view.cursor_row, after.cursor_row);
                    try std.testing.expectEqual(view.cursor_col, after.cursor_col);
                    try std.testing.expectEqualDeep(cell, after.cellInfoAt(0, 0));
                    try consumeReplies(&terminal);
                }
            };
        }
    }
}

test "XTQMODKEYS refuses foreign resources operands and every CSI intermediate" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();
    try feed(&terminal, "\x1b[>4;3m\x1b[1;21;32mA\x1b[5n");
    const initial = terminal.interactionState();
    const prefix = "\x1b[0n";
    const bodies = [_][]const u8{
        "?m",      "?0m",          "?1m",          "?2m", "?3m",  "?5m",  "?6m",   "?7m",   "?24m",
        "?65535m", "?2147483647m", "?2147483648m", "?;m", "?;4m", "?4;m", "?4;0m", "?4;4m", "?4;5;24m",
        "?4:m",    "?4:0m",        "?4:4m",
    };
    for ([_][]const u8{ "\x1b[", "\x9b" }) |csi| {
        for (0..bodies.len + 16) |case| {
            var intermediate: [4]u8 = .{ '?', '4', ' ', 'm' };
            const body = if (case < bodies.len) bodies[case] else value: {
                intermediate[2] += @intCast(case - bodies.len);
                break :value &intermediate;
            };
            var raw: [40]u8 = undefined;
            const query = try std.fmt.bufPrint(&raw, "{s}{s}", .{ csi, body });
            for (0..query.len + 1) |split| {
                const before = terminal.semanticSequence();
                const content = terminal.contentSequence();
                const view = terminal.semanticView(0);
                const cell = view.cellInfoAt(0, 0);
                try std.testing.expect(!(try terminal.feed(query[0..split])).stateChanged());
                if ((try terminal.feed(query[split..])).stateChanged()) {
                    std.debug.print("Unexpected private query mutation: {any}, split={d}\n", .{ query, split });
                    return error.TestUnexpectedResult;
                }
                try std.testing.expectEqualDeep(initial, terminal.interactionState());
                try std.testing.expectEqual(before, terminal.semanticSequence());
                try std.testing.expectEqual(content, terminal.contentSequence());
                try std.testing.expectEqualStrings(prefix, terminal.replyBytes());
                try std.testing.expectEqualDeep(cell, terminal.semanticView(0).cellInfoAt(0, 0));
                try std.testing.expectEqual(view.cursor_row, terminal.semanticView(0).cursor_row);
                try std.testing.expectEqual(view.cursor_col, terminal.semanticView(0).cursor_col);
            }
        }
    }
    try feed(&terminal, "\x1b[?4mZ");
    try std.testing.expectEqualStrings(prefix ++ "\x1b[>4;3m", terminal.replyBytes());
    try std.testing.expectEqual(@as(u21, 'Z'), terminal.semanticView(0).cellAt(0, 1));
}

test "XTQMODKEYS preserves global resource identity through bank save restore and reset" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();
    // Global resource, independent of cursor savepoints and screen-local
    // Kitty keyboard negotiation. DECSTR retains this existing resource;
    // RIS resets it along with global terminal modes and reply framing.
    try feed(&terminal, "\x1b[>4;2m\x1b7\x1b[>4;3m\x1b8\x1b[?4m");
    try std.testing.expectEqualStrings("\x1b[>4;3m", terminal.replyBytes());
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b[?1049h\x1b[>8u\x1b[?4m\x1b[>4n\x1b[?1049l\x1b[?4m");
    try std.testing.expectEqualStrings("\x1b[>4;3m\x1b[>4;65535m", terminal.replyBytes());
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b G\x1b[!p\x1b[?4m");
    try std.testing.expectEqualStrings("\x1b[>4;65535m", terminal.replyBytes());
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b[>4m\x1b[?4m\x1b[>4;2m\x1b G\x1bc\x1b[?4m");
    try std.testing.expectEqualStrings("\x1b[>4;0m\x1b[>4;0m", terminal.replyBytes());
    try std.testing.expectEqual(@as(i8, 0), terminal.interactionState().modify_other_keys);
}

test "modifyOtherKeys rejects unrepresentable values across every split" {
    const invalid = [_][]const u8{
        "\x1b[>4;128m",
        "\x1b[>4;255m",
        "\x1b[>4;2147483647m",
        "\x9b>4;128m",
    };
    for (invalid) |command| {
        for (0..command.len + 1) |split| {
            var terminal = try Terminal.init(std.testing.allocator, 4, 8);
            defer terminal.deinit();
            try feed(&terminal, "\x1b[>4;2m\x1b[5n");
            try std.testing.expectEqualStrings("\x1b[0n", pendingOutput(&terminal));

            try std.testing.expect(!(try terminal.feed(command[0..split])).stateChanged());
            try std.testing.expect(!(try terminal.feed(command[split..])).stateChanged());
            try std.testing.expectEqualStrings("\x1b[0n", pendingOutput(&terminal));
            try std.testing.expectEqualStrings("\x1b[27;3;97~", encodeKey(
                &terminal,
                try Terminal.Key.initUnicode('a'),
                .{ .alt = true },
            ));
            try feed(&terminal, "\x1b[?4m\x1b[>4;3mX");
            try std.testing.expectEqualStrings("\x1b[0n\x1b[>4;2m", pendingOutput(&terminal));
            try std.testing.expectEqual(@as(u21, 'X'), terminal.semanticView(0).cellAt(0, 0));
            try std.testing.expectEqualStrings("\x1b[27;1;97~", encodeKey(
                &terminal,
                try Terminal.Key.initUnicode('a'),
                .{},
            ));
        }
    }
}

test "xterm key format query reset and other-key encoding" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    write(&terminal, "\x1b[>4;1f\x1b[?4g\x1b[>4;1m");
    try std.testing.expectEqualStrings("\x1b[>4;1f", pendingOutput(&terminal));
    try std.testing.expectEqualStrings("\x1b[97;3u", encodeKey(&terminal, try Terminal.Key.initUnicode('a'), .{ .alt = true }));

    write(&terminal, "\x1b[>4f\x1b[?4g");
    try std.testing.expectEqualStrings("\x1b[>4;1f\x1b[>4;0f", pendingOutput(&terminal));
}

test "low priority private modes and media copy retain caller-neutral state" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    write(&terminal, "\x1b[?45h\x1b[?1045h\x1b[?45$p\x1b[?1045$p\x1b[?5i");
    try std.testing.expectEqualStrings("\x1b[?45;1$y\x1b[?1045;1$y", pendingOutput(&terminal));
    try std.testing.expectEqualDeep(
        Terminal.MediaCopyRequest{ .private = true, .parameter = 5 },
        terminal.consequenceHead().?.media_copy.request,
    );

    try consumeReplies(&terminal);
    write(&terminal, "\x1b[?45l\x1b[?1045l\x1b[?45$p\x1b[?1045$p");
    try std.testing.expectEqualStrings("\x1b[?45;2$y\x1b[?1045;2$y", pendingOutput(&terminal));
}

test "media-copy commands retain bounded ordered caller intent" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 8);
    defer terminal.deinit();

    try feed(&terminal, "\x1b[");
    try feed(&terminal, "i\x9b4i\x1b[5i\x1b[99i\x1b[?5i");
    const expected = [_]Terminal.MediaCopyRequest{
        .{ .private = false, .parameter = 0 },
        .{ .private = false, .parameter = 4 },
        .{ .private = false, .parameter = 5 },
        .{ .private = false, .parameter = 99 },
        .{ .private = true, .parameter = 5 },
    };
    try std.testing.expectEqual(@as(u8, expected.len), terminal.consequenceCount());
    for (expected, 1..) |request, generation| {
        const occurrence = terminal.consequenceHead().?.media_copy;
        try std.testing.expectEqual(@as(u64, @intCast(generation)), occurrence.generation);
        try std.testing.expectEqualDeep(request, occurrence.request);
        try terminal.consumeConsequence(occurrence.generation);
    }
    try std.testing.expect(terminal.consequenceHead() == null);

    // Exercise ring wrap before filling the fixed burst bound.
    for (0..5) |_| {
        try std.testing.expect((try terminal.feed("\x1b[5i")).stateChanged());
        try terminal.consumeConsequence(terminal.consequenceHead().?.media_copy.generation);
    }
    for (0..8) |parameter| {
        var bytes: [16]u8 = undefined;
        const command = try std.fmt.bufPrint(&bytes, "\x1b[{d}i", .{parameter});
        try std.testing.expect((try terminal.feed(command)).stateChanged());
    }
    try std.testing.expectEqual(@as(u8, 8), terminal.consequenceCount());
    const head_before = terminal.consequenceHead().?.media_copy;
    try std.testing.expectError(error.ConsequencePressure, terminal.feed("\x1b[5i"));
    try std.testing.expectEqualDeep(head_before, terminal.consequenceHead().?.media_copy);

    try std.testing.expectError(error.StaleConsequence, terminal.consumeConsequence(head_before.generation + 1));
    try terminal.consumeConsequence(head_before.generation);
    try std.testing.expect((try terminal.feed("\x1b[?4i")).stateChanged());
    while (terminal.consequenceHead()) |occurrence| {
        try terminal.consumeConsequence(occurrence.id());
    }

    try std.testing.expect(!(try terminal.feed("\x1b[1;2i\x1b[-1i\x1b[?1;2i")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[5i\x1bc\x1b[?1049h\x1b[?1049l")).stateChanged());
    try terminal.resize(5, 9);
    try std.testing.expectEqualDeep(
        Terminal.MediaCopyRequest{ .private = false, .parameter = 5 },
        terminal.consequenceHead().?.media_copy.request,
    );
}

test "reverse wrap owns backspace margins phantom state query save and reset" {
    const allocator = std.testing.allocator;
    var terminal = try Terminal.init(allocator, 4, 5);
    defer terminal.deinit();

    try std.testing.expect(!(try terminal.feed("\x08")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?45h\x1b[?1045h")).stateChanged());
    try std.testing.expect((try terminal.feed("abcde")).stateChanged());
    try std.testing.expect((try terminal.feed("\x08")).stateChanged());
    try std.testing.expectEqual(@as(u16, 0), terminal.semanticView(0).cursor_row);
    try std.testing.expectEqual(@as(u16, 4), terminal.semanticView(0).cursor_col);
    try std.testing.expect((try terminal.feed("\x08")).stateChanged());
    try std.testing.expectEqual(@as(u16, 3), terminal.semanticView(0).cursor_col);

    terminal.hardReset();
    try std.testing.expect((try terminal.feed("abcdef\r")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x08")).stateChanged());
    try std.testing.expectEqual(@as(u16, 1), terminal.semanticView(0).cursor_row);
    try std.testing.expectEqual(@as(u16, 0), terminal.semanticView(0).cursor_col);
    try feed(&terminal, "\x1b[?45h\x08");
    try std.testing.expectEqual(@as(u16, 0), terminal.semanticView(0).cursor_row);
    try std.testing.expectEqual(@as(u16, 4), terminal.semanticView(0).cursor_col);

    terminal.hardReset();
    try std.testing.expect((try terminal.feed("\x1b[?69h\x1b[2;4s\x1b[?45h\x1b[2;2H")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x08")).stateChanged());
    try std.testing.expectEqual(@as(u16, 1), terminal.semanticView(0).cursor_row);
    try std.testing.expectEqual(@as(u16, 1), terminal.semanticView(0).cursor_col);
    try feed(&terminal, "\x1b[?1045h\x08");
    try std.testing.expectEqual(@as(u16, 0), terminal.semanticView(0).cursor_row);
    try std.testing.expectEqual(@as(u16, 3), terminal.semanticView(0).cursor_col);
    try std.testing.expect((try terminal.feed("\x1b[?1045l\x1b[2;4r\x1b[2;2H")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x08")).stateChanged());
    try std.testing.expectEqual(@as(u16, 1), terminal.semanticView(0).cursor_row);
    try std.testing.expectEqual(@as(u16, 1), terminal.semanticView(0).cursor_col);

    terminal.hardReset();
    try std.testing.expect((try terminal.feed("abcdef\r\x1b[?69h\x1b[2;4s\x1b[2;2H")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x08")).stateChanged());
    terminal.hardReset();
    try std.testing.expect((try terminal.feed("\x1b[?45h\x1b[?7l\x1b[2;1H")).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x08")).stateChanged());

    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b[?45h\x1b[?1045h\x1b[?45;1045s")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?45l\x1b[?1045l")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?45$p\x1b[?1045$p")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?45;1045r\x1b[?45$p\x1b[?1045$p")).stateChanged());
    try std.testing.expectEqualStrings(
        "\x1b[?45;2$y\x1b[?1045;2$y\x1b[?45;1$y\x1b[?1045;1$y",
        pendingOutput(&terminal),
    );

    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b[!p\x1b[?45$p\x1b[?1045$p")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?45;2$y\x1b[?1045;2$y", pendingOutput(&terminal));
    try std.testing.expect(!(try terminal.feed("\x1b[!p")).stateChanged());
}

test "ordinary and extended reverse wrap share bounded BS and CUB movement" {
    const cases = [_]struct { setup: []const u8, row: u16, col: u16 }{
        // Ordinary wrapping is gated by both mode 45 and autowrap, and
        // crosses only a row which actually continues into the current row.
        .{ .setup = "abcdef\r", .row = 1, .col = 0 },
        .{ .setup = "\x1b[?45habcdef\r", .row = 0, .col = 4 },
        .{ .setup = "\x1b[?45h\x1b[2;1H", .row = 1, .col = 0 },
        .{ .setup = "\x1b[?45habcdef\r\x1b[?7l", .row = 1, .col = 0 },
        .{ .setup = "\x1b[?45h", .row = 0, .col = 0 },
        // Extended wrapping is independent of ordinary mode 45.
        .{ .setup = "\x1b[?1045h\x1b[2;1H", .row = 0, .col = 4 },
        .{ .setup = "\x1b[?1045h", .row = 3, .col = 4 },
        .{ .setup = "\x1b[?1045h\x1b[?7l\x1b[2;1H", .row = 1, .col = 0 },
        .{ .setup = "\x1b[?69h\x1b[2;4s\x1b[2;3r\x1b[?1045h\x1b[2;2H", .row = 2, .col = 3 },
        // Consume a latent wrap before spending a backward step.
        .{ .setup = "\x1b[?45habcde", .row = 0, .col = 4 },
        .{ .setup = "\x1b[?1045habcde", .row = 0, .col = 4 },
        .{ .setup = "abcde", .row = 0, .col = 3 },
        // A double-width predecessor has a smaller logical right edge.
        .{ .setup = "\x1b#6\x1b[?1045h\x1b[2;1H", .row = 0, .col = 1 },
    };
    for (cases) |case| {
        for ([_][]const u8{ "\x08", "\x1b[D", "\x9b1D" }) |command| {
            for (0..command.len + 1) |split| {
                var terminal = try Terminal.init(std.testing.allocator, 4, 5);
                defer terminal.deinit();
                try feed(&terminal, case.setup);
                try feed(&terminal, command[0..split]);
                try feed(&terminal, command[split..]);
                try std.testing.expectEqual(case.row, terminal.semanticView(0).cursor_row);
                try std.testing.expectEqual(case.col, terminal.semanticView(0).cursor_col);
            }
        }
    }

    var terminal = try Terminal.init(std.testing.allocator, 4, 5);
    defer terminal.deinit();
    try feed(&terminal, "\x1b[?45habcdefghijk\r\x1b[7D");
    try std.testing.expectEqual(@as(u16, 0), terminal.semanticView(0).cursor_row);
    try std.testing.expectEqual(@as(u16, 3), terminal.semanticView(0).cursor_col);
    try feed(&terminal, "\x1b[?45l\x1b[?1045h\x1b[1;1H\x1b[7D");
    try std.testing.expectEqual(@as(u16, 2), terminal.semanticView(0).cursor_row);
    try std.testing.expectEqual(@as(u16, 3), terminal.semanticView(0).cursor_col);
    // HPB remains its existing non-wrapping position operation.
    try feed(&terminal, "\x1b[2;1H\x1b[j");
    try std.testing.expectEqual(@as(u16, 1), terminal.semanticView(0).cursor_row);
    try std.testing.expectEqual(@as(u16, 0), terminal.semanticView(0).cursor_col);
}

test "DEC column modes own permission preservation query save and reset lifetime" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();

    try std.testing.expect((try terminal.feed("kept\x1b[2;3H\x1b[?40l")).stateChanged());
    const cursor_row_before_denied = terminal.semanticView(0).cursor_row;
    const cursor_col_before_denied = terminal.semanticView(0).cursor_col;
    try std.testing.expect(!(try terminal.feed("\x1b[?3h")).stateChanged());
    try std.testing.expectEqual(cursor_row_before_denied, terminal.semanticView(0).cursor_row);
    try std.testing.expectEqual(cursor_col_before_denied, terminal.semanticView(0).cursor_col);
    try std.testing.expectEqual(@as(u21, 'k'), terminal.semanticView(0).cellAt(0, 0));
    try std.testing.expect((try terminal.feed("\x1b[?3$p\x1b[?40$p\x1b[?95$p")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?3;2$y\x1b[?40;2$y\x1b[?95;2$y", pendingOutput(&terminal));
    try consumeReplies(&terminal);

    try std.testing.expect((try terminal.feed("\x1b[?40h\x1b[?95")).stateChanged());
    try std.testing.expect((try terminal.feed("h\x1b[?3h")).stateChanged());
    try std.testing.expectEqual(@as(u16, 8), terminal.semanticView(0).cols);
    try std.testing.expectEqual(cursor_row_before_denied, terminal.semanticView(0).cursor_row);
    try std.testing.expectEqual(cursor_col_before_denied, terminal.semanticView(0).cursor_col);
    try std.testing.expectEqual(@as(u21, 'k'), terminal.semanticView(0).cellAt(0, 0));
    try std.testing.expect(!(try terminal.feed("\x1b[?3h")).stateChanged());
    try terminal.resize(4, 10);
    try std.testing.expectEqual(@as(u16, 10), terminal.semanticView(0).cols);
    try std.testing.expectEqual(@as(u21, 'k'), terminal.semanticView(0).cellAt(0, 0));

    try std.testing.expect((try terminal.feed("\x1b[?1049h")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?3$p\x1b[?40$p\x1b[?95$p")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?3;1$y\x1b[?40;1$y\x1b[?95;1$y", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b[?40;95s\x1b[?40;95l\x1b[?3$p")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?3;2$y", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b[?40;95r")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?1049l")).stateChanged());

    try std.testing.expect((try terminal.feed("\x1b[?95l\x1b[?3l")).stateChanged());
    try std.testing.expectEqual(@as(u16, 0), terminal.semanticView(0).cursor_row);
    try std.testing.expectEqual(@as(u16, 0), terminal.semanticView(0).cursor_col);
    try std.testing.expectEqual(@as(u21, 0), terminal.semanticView(0).cellAt(0, 0));
    try std.testing.expect(!(try terminal.feed("\x1b[?3l")).stateChanged());

    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b[?95h\x1b[!p\x1b[?40$p\x1b[?95$p")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?40;1$y\x1b[?95;2$y", pendingOutput(&terminal));
    try std.testing.expect(!(try terminal.feed("\x1b[!p")).stateChanged());
    try consumeReplies(&terminal);
    terminal.hardReset();
    try std.testing.expect((try terminal.feed("\x1b[?40$p\x1b[?95$p")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?40;1$y\x1b[?95;2$y", pendingOutput(&terminal));
}

test "DEC more-fix owns pending-wrap tab query save and reset lifetime" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 10);
    defer terminal.deinit();

    try std.testing.expect((try terminal.feed("0123456789")).stateChanged());
    try std.testing.expect((try terminal.feed("\t")).stateChanged());
    try std.testing.expectEqual(@as(u16, 0), terminal.semanticView(0).cursor_row);
    try std.testing.expectEqual(@as(u16, 9), terminal.semanticView(0).cursor_col);

    try std.testing.expect((try terminal.feed("\r\x1b[?41")).stateChanged());
    try std.testing.expect((try terminal.feed("h0123456789")).stateChanged());
    try std.testing.expect((try terminal.feed("\t")).stateChanged());
    try std.testing.expectEqual(@as(u16, 1), terminal.semanticView(0).cursor_row);
    try std.testing.expectEqual(@as(u16, 8), terminal.semanticView(0).cursor_col);
    try std.testing.expectEqual(@as(u21, '0'), terminal.semanticView(0).cellAt(0, 0));
    try std.testing.expect(!(try terminal.feed("\x1b[?41h")).stateChanged());

    try std.testing.expect((try terminal.feed("\x1b[?41$p")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?41;1$y", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b[?1002h\x1b[?41;1002s\x1b[?41l\x1b[?1000h")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?41$p\x1b[?1002$p")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?41;2$y\x1b[?1002;2$y", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b[?41;1002r\x1b[?1049h\x1b[?41$p\x1b[?1002$p")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?41;1$y\x1b[?1002;1$y", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b[!p\x1b[?41$p")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?41;2$y", pendingOutput(&terminal));
    try std.testing.expect(!(try terminal.feed("\x1b[!p")).stateChanged());

    terminal.hardReset();
    try consumeReplies(&terminal);
    try std.testing.expect((try terminal.feed("\x1b[?41$p")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?41;2$y", pendingOutput(&terminal));
}

test "iTerm2 MoreFix mode assignments preserve phantom wrap before following tab or text" {
    // iTerm2's setMoreFix changes only a boolean and marks its UI dirty.
    // Its HT path observes cursorX > width, so the mode assignment itself
    // cannot consume the phantom cursor at the preceding line's edge.
    for ([_][]const u8{ "\x1b[?41h", "\x1b[?41l" }) |command| {
        var terminal = try Terminal.init(std.testing.allocator, 3, 10);
        defer terminal.deinit();
        if (command[5] == 'l')
            try std.testing.expect((try terminal.feed("\x1b[?41h")).stateChanged());
        try std.testing.expect((try terminal.feed("0123456789")).stateChanged());
        try std.testing.expectEqual(@as(u16, 0), terminal.semanticView(0).cursor_row);
        try std.testing.expectEqual(@as(u16, 9), terminal.semanticView(0).cursor_col);

        try std.testing.expect((try terminal.feed(command)).stateChanged());
        if (command[5] == 'h') {
            try std.testing.expect((try terminal.feed("\t")).stateChanged());
            try std.testing.expectEqual(@as(u16, 1), terminal.semanticView(0).cursor_row);
            try std.testing.expectEqual(@as(u16, 8), terminal.semanticView(0).cursor_col);
        } else {
            try std.testing.expect((try terminal.feed("X")).stateChanged());
            try std.testing.expectEqual(@as(u16, 1), terminal.semanticView(0).cursor_row);
            try std.testing.expectEqual(@as(u16, 1), terminal.semanticView(0).cursor_col);
            try std.testing.expectEqual(@as(u21, '9'), terminal.semanticView(0).cellAt(0, 9));
            try std.testing.expectEqual(@as(u21, 'X'), terminal.semanticView(0).cellAt(1, 0));
        }
    }

    var repeated = try Terminal.init(std.testing.allocator, 3, 10);
    defer repeated.deinit();
    try std.testing.expect((try repeated.feed("\x1b[?41h0123456789")).stateChanged());
    const semantic_before = repeated.semanticSequence();
    const content_before = repeated.contentSequence();
    try std.testing.expect(!(try repeated.feed("\x1b[?41h")).stateChanged());
    try std.testing.expectEqual(semantic_before, repeated.semanticSequence());
    try std.testing.expectEqual(content_before, repeated.contentSequence());
    try std.testing.expect((try repeated.feed("\t")).stateChanged());
    try std.testing.expectEqual(@as(u16, 1), repeated.semanticView(0).cursor_row);
    try std.testing.expectEqual(@as(u16, 8), repeated.semanticView(0).cursor_col);
}

test "pointer reporting interest includes DEC locator and leaves one-shot consumption canonical" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();
    const observation = terminal.observation();
    try std.testing.expect(!observation.pointerReportingRequested());
    write(&terminal, "\x1b[?1000h");
    try std.testing.expect(observation.pointerReportingRequested());
    write(&terminal, "\x1b[?1000l\x1b[2;0'z\x1b[1'{");
    try std.testing.expect(observation.pointerReportingRequested());
    try std.testing.expect(observation.pointerReportingRequested());
    try std.testing.expectEqual(@as(usize, 0), encodeMouse(&terminal, .{ .kind = .press, .button = .left, .row = 1, .col = 2, .mod = .{}, .buttons_down = 1 }).len);
    try std.testing.expectEqualStrings("\x1b[2;4;2;3;1&w", pendingOutput(&terminal));
    try std.testing.expect(!observation.pointerReportingRequested());
    write(&terminal, "\x1b[1;0'z");
    try std.testing.expect(observation.pointerReportingRequested());
    write(&terminal, "\x1bc");
    try std.testing.expect(!observation.pointerReportingRequested());
}

test "Kitty LazyGit negotiation omits default cursor key number without losing lock modifiers" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    // Observed in both Captain's failing and successful asciinema exchanges.
    try feed(&terminal, "\x1b[?u");
    try std.testing.expectEqualStrings("\x1b[?0u", terminal.replyBytes());
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b[?1049h\x1b[=1u\x1b[?1h");
    try std.testing.expectEqualStrings("\x1b[B", encodeKey(&terminal, .{ .named = .down }, .{}));
    try std.testing.expectEqualStrings("\x1b[A", encodeKey(&terminal, .{ .named = .up }, .{}));
    try std.testing.expectEqualStrings("\x1b[1;129B", encodeKey(&terminal, .{ .named = .down }, .{ .num_lock = true }));
    try std.testing.expectEqualStrings("\x1b[1;129A", encodeKey(&terminal, .{ .named = .up }, .{ .num_lock = true }));
    try feed(&terminal, "\x1b[?1l\x1b[=0u\x1b[?1049l");
    try std.testing.expectEqualStrings("\x1b[A", encodeKey(&terminal, .{ .named = .up }, .{}));
    try std.testing.expectEqualStrings("\x1b[B", encodeKey(&terminal, .{ .named = .down }, .{ .num_lock = true }));
}

test "Kitty functional letter keys omit default first field only without additional fields" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    var scratch: Terminal.InputScratch = .{};
    const cases = [_]struct { key: Terminal.Key, final: u8 }{
        .{ .key = .{ .named = .up }, .final = 'A' },
        .{ .key = .{ .named = .down }, .final = 'B' },
        .{ .key = .{ .named = .right }, .final = 'C' },
        .{ .key = .{ .named = .left }, .final = 'D' },
        .{ .key = .{ .named = .home }, .final = 'H' },
        .{ .key = .{ .named = .end }, .final = 'F' },
        .{ .key = .{ .named = .f1 }, .final = 'P' },
        .{ .key = .{ .named = .f2 }, .final = 'Q' },
        .{ .key = .{ .named = .f4 }, .final = 'S' },
    };
    for ([_][]const u8{ "\x1b[=1u", "\x1b[=2u", "\x1b[=8u", "\x1b[=31u" }) |mode| {
        try feed(&terminal, mode);
        for (cases) |case| {
            try std.testing.expectEqualStrings(&.{ 0x1b, '[', case.final }, encodeKey(&terminal, case.key, .{}));
            var expected: [32]u8 = undefined;
            const modified = try std.fmt.bufPrint(&expected, "\x1b[1;129{c}", .{case.final});
            try std.testing.expectEqualStrings(modified, encodeKey(&terminal, case.key, .{ .num_lock = true }));
            const ctrl = try std.fmt.bufPrint(&expected, "\x1b[1;5{c}", .{case.final});
            try std.testing.expectEqualStrings(ctrl, encodeKey(&terminal, case.key, .{ .control = true }));
        }
        try std.testing.expectEqualStrings("\x1b[13~", encodeKey(&terminal, .{ .named = .f3 }, .{}));
        try std.testing.expectEqualStrings("\x1b[2~", encodeKey(&terminal, .{ .named = .insert }, .{}));
    }
    for (cases) |case| {
        var expected: [32]u8 = undefined;
        var repeated = try terminal.encodeInput(std.testing.allocator, &scratch, .{ .key = .{ .key = case.key, .action = .repeat } });
        defer repeated.deinit();
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "\x1b[1;1:2{c}", .{case.final}), repeated.bytes);
        var released = try terminal.encodeInput(std.testing.allocator, &scratch, .{ .key = .{ .key = case.key, .action = .release } });
        defer released.deinit();
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "\x1b[1;1:3{c}", .{case.final}), released.bytes);
    }
}

test "Kitty negotiation exhausts documented flag algebra without mutating the other bank" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();
    // The dormant alternate bank is a canary for every primary mutation.
    try feed(&terminal, "\x1b[?47h\x1b[=19u\x1b[>27u\x1b[?47l");
    for (0..32) |before| {
        for (0..32) |requested| {
            for (1..4) |mode| {
                var storage: [48]u8 = undefined;
                try feed(&terminal, try std.fmt.bufPrint(&storage, "\x1b[={d}u", .{before}));
                const expected: u8 = @intCast(switch (mode) {
                    1 => requested,
                    2 => before | requested,
                    3 => before & ~requested,
                    else => return error.BadFixture,
                });
                const sequence = terminal.semanticSequence();
                const result = try terminal.feed(try std.fmt.bufPrint(&storage, "\x1b[={d};{d}u", .{ requested, mode }));
                try std.testing.expectEqual(expected != before, result.stateChanged());
                try std.testing.expect(!result.mutations.text);
                try std.testing.expectEqual(sequence + @intFromBool(expected != before), terminal.semanticSequence());
                try feed(&terminal, "\x1b[?u");
                try std.testing.expectEqualStrings(try std.fmt.bufPrint(&storage, "\x1b[?{d}u", .{expected}), terminal.replyBytes());
                try consumeReplies(&terminal);
            }
        }
    }
    try feed(&terminal, "\x1b[?47h\x1b[?u\x1b[<u\x1b[?u");
    try std.testing.expectEqualStrings("\x1b[?27u\x1b[?19u", terminal.replyBytes());
}

test "Kitty bank stacks preserve eight live slots through defaults eviction and large pops" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();
    try feed(&terminal, "\x1b[=5u\x1b[>u\x1b[?u\x1b[<u\x1b[?u");
    try std.testing.expectEqualStrings("\x1b[?0u\x1b[?5u", terminal.replyBytes());
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b[=u\x1b[?u");
    try std.testing.expectEqualStrings("\x1b[?0u", terminal.replyBytes());
    try consumeReplies(&terminal);
    for (0..10) |i| {
        var storage: [80]u8 = undefined;
        try feed(&terminal, try std.fmt.bufPrint(&storage, "\x1b[>{d}u\x1b[?47h\x1b[>{d}u\x1b[?47l", .{ i + 1, i + 17 }));
    }
    try feed(&terminal, "\x1b[?u\x1b[?47h\x1b[?u\x1b[<7u\x1b[?u\x1b[?47l\x1b[?u\x1b[<7u\x1b[?u");
    try std.testing.expectEqualStrings("\x1b[?10u\x1b[?26u\x1b[?19u\x1b[?10u\x1b[?3u", terminal.replyBytes());
    try consumeReplies(&terminal);
    try std.testing.expect(!(try terminal.feed("\x1b[<0u")).stateChanged());
    try feed(&terminal, "\x1b[<2147483647u\x1b[?u\x1b[?47h\x1b[?u\x1b[<u\x1b[?u");
    try std.testing.expectEqualStrings("\x1b[?0u\x1b[?19u\x1b[?0u", terminal.replyBytes());
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b[>31u\x1b[?47l\x1b[>16u\x1b[!p\x1b[?u\x1b[?47h\x1b[?u");
    try std.testing.expectEqualStrings("\x1b[?0u\x1b[?0u", terminal.replyBytes());
}

test "Kitty feature detection replies before DA1 across every input split and C1 profile" {
    for ([_]bool{ false, true }) |eight_bit| {
        const wire = if (eight_bit) "\x9b?u\x9bc" else "\x1b[?u\x1b[c";
        for (0..wire.len + 1) |split| {
            var terminal = try Terminal.init(std.testing.allocator, 2, 8);
            defer terminal.deinit();
            try feed(&terminal, "\x1b[=31u");
            if (eight_bit) try feed(&terminal, "\x1b G");
            try feed(&terminal, wire[0..split]);
            try feed(&terminal, wire[split..]);
            try std.testing.expectEqualStrings(if (eight_bit) "\x1b[?31u\x9b?62;22c" else "\x1b[?31u\x1b[?62;22c", terminal.replyBytes());
            try std.testing.expectEqual(@as(u8, 31), terminal.interactionState().kitty_keyboard_flags);
            try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
        }
    }
}

test "Kitty alternate identity is shifted only with Shift and never decorates named keys" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();
    var scratch: Terminal.InputScratch = .{};
    try feed(&terminal, "\x1b[=31u");
    const key = try Terminal.Key.initUnicode('a');
    const KeyEvent = @FieldType(Terminal.InputEvent, "key");
    const cases = [_]struct { event: KeyEvent, bytes: []const u8 }{
        .{ .event = .{ .key = key, .mods = .{ .control = true }, .shifted = 'A' }, .bytes = "\x1b[97;5u" },
        .{ .event = .{ .key = key, .mods = .{ .control = true }, .shifted = 'A', .alternate = 'q' }, .bytes = "\x1b[97::113;5u" },
        .{ .event = .{ .key = key, .mods = .{ .shift = true, .control = true }, .shifted = 'A', .alternate = 'q' }, .bytes = "\x1b[97:65:113;6u" },
        .{ .event = .{ .key = key, .mods = .{ .caps_lock = true }, .shifted = 'A', .text = "A" }, .bytes = "\x1b[97;65;65u" },
        .{ .event = .{ .key = key, .mods = .{ .shift = true }, .shifted = 0, .alternate = 0 }, .bytes = "\x1b[97;2u" },
        .{ .event = .{ .key = .{ .named = .up }, .shifted = 'A', .alternate = 'q' }, .bytes = "\x1b[A" },
        .{ .event = .{ .key = .{ .named = .up }, .mods = .{ .shift = true }, .shifted = 'A', .alternate = 'q' }, .bytes = "\x1b[1;2A" },
    };
    for (cases) |case| {
        var encoded = try terminal.encodeInput(std.testing.allocator, &scratch, .{ .key = case.event });
        defer encoded.deinit();
        try std.testing.expectEqualStrings(case.bytes, encoded.bytes);
    }
}

test "Kitty typed committed text preserves multiple scalars and unknown key identity" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();
    var scratch: Terminal.InputScratch = .{};
    const KeyEvent = @FieldType(Terminal.InputEvent, "key");
    const cases = [_]struct { mode: []const u8, event: KeyEvent, bytes: []const u8 }{
        .{ .mode = "\x1b[=0u", .event = .{ .key = try Terminal.Key.initUnicode('e'), .text = "éx" }, .bytes = "éx" },
        .{ .mode = "\x1b[=1u", .event = .{ .key = try Terminal.Key.initUnicode('e'), .mods = .{ .num_lock = true }, .text = "éx" }, .bytes = "éx" },
        .{ .mode = "\x1b[=2u", .event = .{ .key = try Terminal.Key.initUnicode(0), .text = "éx", .action = .repeat }, .bytes = "éx" },
        .{ .mode = "\x1b[=31u", .event = .{ .key = try Terminal.Key.initUnicode(0), .text = "éx" }, .bytes = "\x1b[0;;233:120u" },
        .{ .mode = "\x1b[=8u", .event = .{ .key = try Terminal.Key.initUnicode('e'), .text = "éx" }, .bytes = "\x1b[101u" },
        .{ .mode = "\x1b[=1u", .event = .{ .key = try Terminal.Key.initUnicode('e'), .legacy_text = "legacy", .text = "éx" }, .bytes = "legacy" },
        .{ .mode = "\x1b[=3u", .event = .{ .key = try Terminal.Key.initUnicode('e'), .text = "éx", .action = .release }, .bytes = "" },
    };
    for (cases) |case| {
        try feed(&terminal, case.mode);
        var encoded = try terminal.encodeInput(std.testing.allocator, &scratch, .{ .key = case.event });
        defer encoded.deinit();
        try std.testing.expectEqualStrings(case.bytes, encoded.bytes);
    }
}

test "Kitty pure committed text obeys canonical negotiated mode without inventing a key" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();
    var scratch: Terminal.InputScratch = .{};
    const text = "é界😀";
    for (0..32) |flags| {
        var wire: [24]u8 = undefined;
        try feed(&terminal, try std.fmt.bufPrint(&wire, "\x1b[={d}u", .{flags}));
        var encoded = try terminal.encodeInput(std.testing.allocator, &scratch, .{ .committed_text = text });
        defer encoded.deinit();
        const expected = if (flags & 8 == 0) text else if (flags & 16 == 0) "\x1b[0u" else "\x1b[0;;233:30028:128512u";
        try std.testing.expectEqualStrings(expected, encoded.bytes);
        try std.testing.expectEqual(flags & 24 == 24, encoded.allocator != null);
        var empty = try terminal.encodeInput(std.testing.allocator, &scratch, .{ .committed_text = "" });
        defer empty.deinit();
        try std.testing.expectEqualStrings("", empty.bytes);
    }
    try feed(&terminal, "\x1b[?47h");
    var legacy = try terminal.encodeInput(std.testing.allocator, &scratch, .{ .committed_text = text });
    defer legacy.deinit();
    try std.testing.expectEqualStrings(text, legacy.bytes);
    try feed(&terminal, "\x1b[?47l\x1b[2h");
    var locked = try terminal.encodeInput(std.testing.allocator, &scratch, .{ .committed_text = text });
    defer locked.deinit();
    try std.testing.expectEqualStrings("", locked.bytes);
    var raw = try terminal.encodeInput(std.testing.allocator, &scratch, .{ .bytes = "raw\n" });
    defer raw.deinit();
    try std.testing.expectEqualStrings("raw\n", raw.bytes);
}

test "Kitty committed text validates exact expanded extent and allocation failure" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();
    var scratch: Terminal.InputScratch = .{};
    try feed(&terminal, "\x1b[=31u");
    const maximum = Terminal.maximum_committed_text_bytes;
    const text = try std.testing.allocator.alloc(u8, maximum + 1);
    defer std.testing.allocator.free(text);
    @memset(text, 'z');
    try std.testing.expectError(error.KeyTextLimit, Terminal.committedTextCapacity(text));
    try std.testing.expectEqual(4 * maximum + 5, try Terminal.committedTextCapacity(text[0..maximum]));
    var no_storage: [0]u8 = .{};
    var fixed = std.heap.FixedBufferAllocator.init(&no_storage);
    try std.testing.expectError(error.OutOfMemory, terminal.encodeInput(fixed.allocator(), &scratch, .{ .committed_text = text[0..maximum] }));
    var encoded = try terminal.encodeInput(std.testing.allocator, &scratch, .{ .committed_text = text[0..maximum] });
    defer encoded.deinit();
    try std.testing.expectEqual(4 * maximum + 5, encoded.bytes.len);
    try std.testing.expectEqualStrings("\x1b[0;;122", encoded.bytes[0..8]);
    for (1..maximum) |i| try std.testing.expectEqualStrings(":122", encoded.bytes[4 + i * 4 ..][0..4]);
    try std.testing.expectEqual(@as(u8, 'u'), encoded.bytes[encoded.bytes.len - 1]);
    try std.testing.expectError(error.InvalidUtf8, Terminal.committedTextCapacity("\xc0\x80"));
    for (0..160) |scalar| {
        if (scalar >= 32 and scalar < 127) continue;
        var bytes: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(@intCast(scalar), &bytes);
        try std.testing.expectError(error.InvalidText, Terminal.committedTextCapacity(bytes[0..len]));
    }
    try std.testing.expectEqual(@as(usize, 12), try Terminal.committedTextCapacity("😀"));
}

test "Kitty author functional repertoire encodes every named identity and event kind" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();
    var scratch: Terminal.InputScratch = .{};
    const cases = [_]struct { key: Terminal.NamedKey, code: u32, final: u8 }{
        .{ .key = .escape, .code = 27, .final = 'u' },
        .{ .key = .enter, .code = 13, .final = 'u' },
        .{ .key = .tab, .code = 9, .final = 'u' },
        .{ .key = .backspace, .code = 127, .final = 'u' },
        .{ .key = .insert, .code = 2, .final = '~' },
        .{ .key = .delete, .code = 3, .final = '~' },
        .{ .key = .left, .code = 1, .final = 'D' },
        .{ .key = .right, .code = 1, .final = 'C' },
        .{ .key = .up, .code = 1, .final = 'A' },
        .{ .key = .down, .code = 1, .final = 'B' },
        .{ .key = .page_up, .code = 5, .final = '~' },
        .{ .key = .page_down, .code = 6, .final = '~' },
        .{ .key = .home, .code = 1, .final = 'H' },
        .{ .key = .end, .code = 1, .final = 'F' },
        .{ .key = .caps_lock, .code = 57358, .final = 'u' },
        .{ .key = .scroll_lock, .code = 57359, .final = 'u' },
        .{ .key = .num_lock, .code = 57360, .final = 'u' },
        .{ .key = .print_screen, .code = 57361, .final = 'u' },
        .{ .key = .pause, .code = 57362, .final = 'u' },
        .{ .key = .menu, .code = 57363, .final = 'u' },
        .{ .key = .f1, .code = 1, .final = 'P' },
        .{ .key = .f2, .code = 1, .final = 'Q' },
        .{ .key = .f3, .code = 13, .final = '~' },
        .{ .key = .f4, .code = 1, .final = 'S' },
        .{ .key = .f5, .code = 15, .final = '~' },
        .{ .key = .f6, .code = 17, .final = '~' },
        .{ .key = .f7, .code = 18, .final = '~' },
        .{ .key = .f8, .code = 19, .final = '~' },
        .{ .key = .f9, .code = 20, .final = '~' },
        .{ .key = .f10, .code = 21, .final = '~' },
        .{ .key = .f11, .code = 23, .final = '~' },
        .{ .key = .f12, .code = 24, .final = '~' },
        .{ .key = .f13, .code = 57376, .final = 'u' },
        .{ .key = .f14, .code = 57377, .final = 'u' },
        .{ .key = .f15, .code = 57378, .final = 'u' },
        .{ .key = .f16, .code = 57379, .final = 'u' },
        .{ .key = .f17, .code = 57380, .final = 'u' },
        .{ .key = .f18, .code = 57381, .final = 'u' },
        .{ .key = .f19, .code = 57382, .final = 'u' },
        .{ .key = .f20, .code = 57383, .final = 'u' },
        .{ .key = .f21, .code = 57384, .final = 'u' },
        .{ .key = .f22, .code = 57385, .final = 'u' },
        .{ .key = .f23, .code = 57386, .final = 'u' },
        .{ .key = .f24, .code = 57387, .final = 'u' },
        .{ .key = .f25, .code = 57388, .final = 'u' },
        .{ .key = .f26, .code = 57389, .final = 'u' },
        .{ .key = .f27, .code = 57390, .final = 'u' },
        .{ .key = .f28, .code = 57391, .final = 'u' },
        .{ .key = .f29, .code = 57392, .final = 'u' },
        .{ .key = .f30, .code = 57393, .final = 'u' },
        .{ .key = .f31, .code = 57394, .final = 'u' },
        .{ .key = .f32, .code = 57395, .final = 'u' },
        .{ .key = .f33, .code = 57396, .final = 'u' },
        .{ .key = .f34, .code = 57397, .final = 'u' },
        .{ .key = .f35, .code = 57398, .final = 'u' },
        .{ .key = .keypad_0, .code = 57399, .final = 'u' },
        .{ .key = .keypad_1, .code = 57400, .final = 'u' },
        .{ .key = .keypad_2, .code = 57401, .final = 'u' },
        .{ .key = .keypad_3, .code = 57402, .final = 'u' },
        .{ .key = .keypad_4, .code = 57403, .final = 'u' },
        .{ .key = .keypad_5, .code = 57404, .final = 'u' },
        .{ .key = .keypad_6, .code = 57405, .final = 'u' },
        .{ .key = .keypad_7, .code = 57406, .final = 'u' },
        .{ .key = .keypad_8, .code = 57407, .final = 'u' },
        .{ .key = .keypad_9, .code = 57408, .final = 'u' },
        .{ .key = .keypad_decimal, .code = 57409, .final = 'u' },
        .{ .key = .keypad_divide, .code = 57410, .final = 'u' },
        .{ .key = .keypad_multiply, .code = 57411, .final = 'u' },
        .{ .key = .keypad_subtract, .code = 57412, .final = 'u' },
        .{ .key = .keypad_add, .code = 57413, .final = 'u' },
        .{ .key = .keypad_enter, .code = 57414, .final = 'u' },
        .{ .key = .keypad_equal, .code = 57415, .final = 'u' },
        .{ .key = .keypad_separator, .code = 57416, .final = 'u' },
        .{ .key = .keypad_left, .code = 57417, .final = 'u' },
        .{ .key = .keypad_right, .code = 57418, .final = 'u' },
        .{ .key = .keypad_up, .code = 57419, .final = 'u' },
        .{ .key = .keypad_down, .code = 57420, .final = 'u' },
        .{ .key = .keypad_page_up, .code = 57421, .final = 'u' },
        .{ .key = .keypad_page_down, .code = 57422, .final = 'u' },
        .{ .key = .keypad_home, .code = 57423, .final = 'u' },
        .{ .key = .keypad_end, .code = 57424, .final = 'u' },
        .{ .key = .keypad_insert, .code = 57425, .final = 'u' },
        .{ .key = .keypad_delete, .code = 57426, .final = 'u' },
        .{ .key = .keypad_begin, .code = 1, .final = 'E' },
        .{ .key = .media_play, .code = 57428, .final = 'u' },
        .{ .key = .media_pause, .code = 57429, .final = 'u' },
        .{ .key = .media_play_pause, .code = 57430, .final = 'u' },
        .{ .key = .media_reverse, .code = 57431, .final = 'u' },
        .{ .key = .media_stop, .code = 57432, .final = 'u' },
        .{ .key = .media_fast_forward, .code = 57433, .final = 'u' },
        .{ .key = .media_rewind, .code = 57434, .final = 'u' },
        .{ .key = .media_track_next, .code = 57435, .final = 'u' },
        .{ .key = .media_track_previous, .code = 57436, .final = 'u' },
        .{ .key = .media_record, .code = 57437, .final = 'u' },
        .{ .key = .lower_volume, .code = 57438, .final = 'u' },
        .{ .key = .raise_volume, .code = 57439, .final = 'u' },
        .{ .key = .mute_volume, .code = 57440, .final = 'u' },
        .{ .key = .left_shift, .code = 57441, .final = 'u' },
        .{ .key = .left_control, .code = 57442, .final = 'u' },
        .{ .key = .left_alt, .code = 57443, .final = 'u' },
        .{ .key = .left_super, .code = 57444, .final = 'u' },
        .{ .key = .left_hyper, .code = 57445, .final = 'u' },
        .{ .key = .left_meta, .code = 57446, .final = 'u' },
        .{ .key = .right_shift, .code = 57447, .final = 'u' },
        .{ .key = .right_control, .code = 57448, .final = 'u' },
        .{ .key = .right_alt, .code = 57449, .final = 'u' },
        .{ .key = .right_super, .code = 57450, .final = 'u' },
        .{ .key = .right_hyper, .code = 57451, .final = 'u' },
        .{ .key = .right_meta, .code = 57452, .final = 'u' },
        .{ .key = .iso_level3_shift, .code = 57453, .final = 'u' },
        .{ .key = .iso_level5_shift, .code = 57454, .final = 'u' },
    };
    try std.testing.expectEqual(@as(usize, 111), cases.len);
    try std.testing.expectEqual(@typeInfo(Terminal.NamedKey).@"enum".field_names.len, cases.len);
    try feed(&terminal, "\x1b[=31u");
    for (cases, 0..) |case, index| {
        for (cases[index + 1 ..]) |later| {
            try std.testing.expect(case.key != later.key);
            try std.testing.expect(case.code != later.code or case.final != later.final);
        }
        for ([_]Terminal.InputModifier{ .{}, .{ .control = true, .num_lock = true } }) |mods| {
            const parameter: u16 = if (mods.control) 133 else 1;
            for ([_]Terminal.KeyAction{ .press, .repeat, .release }) |action| {
                var storage: [48]u8 = undefined;
                const expected = if (action == .press and parameter == 1)
                    if (case.code == 1)
                        try std.fmt.bufPrint(&storage, "\x1b[{c}", .{case.final})
                    else
                        try std.fmt.bufPrint(&storage, "\x1b[{d}{c}", .{ case.code, case.final })
                else if (action == .press)
                    try std.fmt.bufPrint(&storage, "\x1b[{d};{d}{c}", .{ case.code, parameter, case.final })
                else
                    try std.fmt.bufPrint(&storage, "\x1b[{d};{d}:{d}{c}", .{ case.code, parameter, @backingInt(action), case.final });
                var encoded = try terminal.encodeInput(std.testing.allocator, &scratch, .{ .key = .{ .key = .{ .named = case.key }, .mods = mods, .action = action } });
                defer encoded.deinit();
                try std.testing.expectEqualStrings(expected, encoded.bytes);
            }
        }
    }
    try feed(&terminal, "\x1b[=8u");
    for (cases) |case| {
        var released = try terminal.encodeInput(std.testing.allocator, &scratch, .{ .key = .{ .key = .{ .named = case.key }, .action = .release } });
        defer released.deinit();
        try std.testing.expectEqualStrings("", released.bytes);
    }
}

test "Kitty additional functional keys preserve legacy navigation and modifier silence" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();
    const cases = [_]struct { key: Terminal.NamedKey, bytes: []const u8 }{
        .{ .key = .f13, .bytes = "\x1b[57376u" },
        .{ .key = .f35, .bytes = "\x1b[57398u" },
        .{ .key = .media_play_pause, .bytes = "\x1b[57430u" },
        .{ .key = .menu, .bytes = "\x1b[29~" },
        .{ .key = .print_screen, .bytes = "\x1b[57361u" },
        .{ .key = .keypad_left, .bytes = "\x1b[D" },
        .{ .key = .keypad_page_up, .bytes = "\x1b[5~" },
        .{ .key = .keypad_begin, .bytes = "\x1b[E" },
        .{ .key = .scroll_lock, .bytes = "" },
        .{ .key = .iso_level3_shift, .bytes = "" },
        .{ .key = .iso_level5_shift, .bytes = "" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.bytes, encodeKey(&terminal, .{ .named = case.key }, .{}));
    try feed(&terminal, "\x1b[?1h");
    try std.testing.expectEqualStrings("\x1bOD", encodeKey(&terminal, .{ .named = .keypad_left }, .{}));
    try std.testing.expectEqualStrings("\x1bOE", encodeKey(&terminal, .{ .named = .keypad_begin }, .{}));
    try feed(&terminal, "\x1b[=3u");
    try std.testing.expectEqualStrings("\x1b[57417u", encodeKey(&terminal, .{ .named = .keypad_left }, .{}));
    try std.testing.expectEqualStrings("\x1b[E", encodeKey(&terminal, .{ .named = .keypad_begin }, .{}));
    try std.testing.expectEqualStrings("", encodeKey(&terminal, .{ .named = .scroll_lock }, .{}));
    try std.testing.expectEqualStrings("", encodeKey(&terminal, .{ .named = .iso_level5_shift }, .{}));
}

test "Kitty platform text intent follows current bank without fabricating legacy characters" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();
    var scratch: Terminal.InputScratch = .{};
    const key = try Terminal.Key.initUnicode('a');
    for (0..32) |flags| {
        var wire: [24]u8 = undefined;
        try feed(&terminal, try std.fmt.bufPrint(&wire, "\x1b[={d}u", .{flags}));
        for ([_]Terminal.KeyAction{ .press, .repeat, .release }) |action| {
            var event: @FieldType(Terminal.InputEvent, "key") = .{
                .key = key,
                .action = action,
                .mods = .{ .shift = true },
                .shifted = 'A',
                .platform_text = true,
            };
            const report_all = flags & 8 != 0;
            const report_events = flags & 2 != 0;
            const alternate = flags & 4 != 0;
            var bare = try terminal.encodeInput(std.testing.allocator, &scratch, .{ .key = event });
            defer bare.deinit();
            var expected_buf: [48]u8 = undefined;
            const identity = if (alternate) "97:65" else "97";
            const expected_bare = if (!report_all or (action == .release and !report_events))
                ""
            else if (action == .press or !report_events)
                try std.fmt.bufPrint(&expected_buf, "\x1b[{s};2u", .{identity})
            else
                try std.fmt.bufPrint(&expected_buf, "\x1b[{s};2:{d}u", .{ identity, @backingInt(action) });
            try std.testing.expectEqualStrings(expected_bare, bare.bytes);
            if (action == .release) continue;
            event.text = "é界";
            var committed = try terminal.encodeInput(std.testing.allocator, &scratch, .{ .key = event });
            defer committed.deinit();
            const expected_text = if (!report_all)
                "é界"
            else if (flags & 16 == 0)
                expected_bare
            else if (action == .press or !report_events)
                try std.fmt.bufPrint(&expected_buf, "\x1b[{s};2;233:30028u", .{identity})
            else
                try std.fmt.bufPrint(&expected_buf, "\x1b[{s};2:2;233:30028u", .{identity});
            try std.testing.expectEqualStrings(expected_text, committed.bytes);
        }
    }
    const pending: Terminal.InputEvent = .{ .key = .{ .key = key, .platform_text = true } };
    try feed(&terminal, "\x1b[=31u\x1b[?47h");
    var legacy = try terminal.encodeInput(std.testing.allocator, &scratch, pending);
    defer legacy.deinit();
    try std.testing.expectEqualStrings("", legacy.bytes);
    try feed(&terminal, "\x1b[?47l");
    var enhanced = try terminal.encodeInput(std.testing.allocator, &scratch, pending);
    defer enhanced.deinit();
    try std.testing.expectEqualStrings("\x1b[97u", enhanced.bytes);
    try feed(&terminal, "\x1b[2h");
    var locked = try terminal.encodeInput(std.testing.allocator, &scratch, pending);
    defer locked.deinit();
    try std.testing.expectEqualStrings("", locked.bytes);
}

test "platform key text admission rejects controls and invalid scalars without changing raw input" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();
    var scratch: Terminal.InputScratch = .{};
    const key = try Terminal.Key.initUnicode('a');
    const oversized: [Terminal.maximum_key_text_bytes + 1]u8 = @splat('x');
    for ([_][]const u8{ "\x1b[=0u", "\x1b[=8u", "\x1b[=31u" }) |mode| {
        try feed(&terminal, mode);
        try std.testing.expectError(error.InvalidText, terminal.encodeInput(std.testing.allocator, &scratch, .{ .key = .{ .key = key, .platform_text = true, .text = "\n" } }));
        try std.testing.expectError(error.InvalidUtf8, terminal.encodeInput(std.testing.allocator, &scratch, .{ .key = .{ .key = key, .platform_text = true, .text = "\xff" } }));
        try std.testing.expectError(error.KeyTextLimit, terminal.encodeInput(std.testing.allocator, &scratch, .{ .key = .{ .key = key, .platform_text = true, .text = &oversized } }));
        try std.testing.expectError(error.InvalidText, terminal.encodeInput(std.testing.allocator, &scratch, .{ .key = .{ .key = .{ .named = .enter }, .platform_text = true } }));
        var raw = try terminal.encodeInput(std.testing.allocator, &scratch, .{ .bytes = "\n" });
        defer raw.deinit();
        try std.testing.expectEqualStrings("\n", raw.bytes);
    }
}

test "visibility mode query and repeated enable preserve grouped report order" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 4);
    defer terminal.deinit();
    try feed(&terminal, "\x1b[?2033$p\x1b[?998n\x1b[?2033;2048;2033h\x1b[?2033$p");
    try std.testing.expectEqualStrings(
        "\x1b[?2033;2$y\x1b[?999;1n\x1b[?999;1n\x1b[48;2;4;0;0t\x1b[?999;1n\x1b[?2033;1$y",
        terminal.replyBytes(),
    );
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b[?2033h\x1b[?2033s\x1b[?2033l\x1b[?998n\x1b[?2033$p\x1b[?2033r");
    try std.testing.expectEqualStrings("\x1b[?999;1n\x1b[?999;1n\x1b[?2033;2$y\x1b[?999;1n", terminal.replyBytes());
}

test "visibility follows host fact across disabled queries focus and resets" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 4);
    defer terminal.deinit();
    const content_before = terminal.contentSequence();
    try std.testing.expect(try terminal.setVisibility(.not_visible));
    try std.testing.expectEqualStrings("", terminal.replyBytes());
    try std.testing.expectEqual(content_before, terminal.contentSequence());
    try feed(&terminal, "\x1b[?998n\x1b[?2033h\x1b[?2033h");
    try std.testing.expectEqualStrings("\x1b[?999;2n\x1b[?999;2n\x1b[?999;2n", terminal.replyBytes());
    try consumeReplies(&terminal);
    const before_reveal = terminal.contentSequence();
    try std.testing.expect(!(try terminal.setVisibility(.not_visible)));
    try std.testing.expect(try terminal.setVisibility(.potentially_visible));
    try std.testing.expectEqual(before_reveal, terminal.contentSequence());
    try std.testing.expect(!(try terminal.setVisibility(.potentially_visible)));
    try std.testing.expectEqualStrings("\x1b[?999;1n", terminal.replyBytes());
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b[?1004h");
    var scratch: Terminal.InputScratch = .{};
    var focus = try terminal.encodeInput(std.testing.allocator, &scratch, .{ .focus = .out });
    defer focus.deinit();
    try std.testing.expectEqualStrings("\x1b[O", focus.bytes);
    try feed(&terminal, "\x1b[?998n");
    try std.testing.expectEqualStrings("\x1b[?999;1n", terminal.replyBytes());
    try consumeReplies(&terminal);
    try std.testing.expect(try terminal.setVisibility(.not_visible));
    try feed(&terminal, "\x1b[!p\x1b[?2033$p\x1b[?998n\x1bc\x1b[?2033$p\x1b[?998n");
    try std.testing.expectEqualStrings("\x1b[?999;2n\x1b[?2033;2$y\x1b[?999;2n\x1b[?2033;2$y\x1b[?999;2n", terminal.replyBytes());
    try consumeReplies(&terminal);
    try std.testing.expect(try terminal.setVisibility(.potentially_visible));
    try std.testing.expectEqualStrings("", terminal.replyBytes());
}

test "visibility query and enable decode across every split in both reply profiles" {
    for ([_]bool{ false, true }) |eight_bit| {
        const wire = if (eight_bit) "\x9b?998n\x9b?2033h\x9b?2033$p" else "\x1b[?998n\x1b[?2033h\x1b[?2033$p";
        for (0..wire.len + 1) |split| {
            var terminal = try Terminal.init(std.testing.allocator, 2, 4);
            defer terminal.deinit();
            if (eight_bit) try feed(&terminal, "\x1b G");
            try feed(&terminal, wire[0..split]);
            try feed(&terminal, wire[split..]);
            try std.testing.expectEqualStrings(if (eight_bit) "\x9b?999;1n\x9b?999;1n\x9b?2033;1$y" else "\x1b[?999;1n\x1b[?999;1n\x1b[?2033;1$y", terminal.replyBytes());
        }
    }
}

test "visibility report saturation preserves previous fact and grouped mode transaction" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 4);
    defer terminal.deinit();
    try feed(&terminal, "\x1b[?2033h");
    try consumeReplies(&terminal);
    const fill = try reply_fill.fill(&terminal, std.testing.allocator, expected_reply_bytes - 1, false);
    defer std.testing.allocator.free(fill);
    const before = terminal.semanticSequence();
    try std.testing.expectError(error.ReplyLimit, terminal.setVisibility(.not_visible));
    try std.testing.expectEqual(before, terminal.semanticSequence());
    try std.testing.expectEqualStrings(fill, terminal.replyBytes());
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b[?998n");
    try std.testing.expectEqualStrings("\x1b[?999;1n", terminal.replyBytes());
    try consumeReplies(&terminal);
    try std.testing.expect(try terminal.setVisibility(.not_visible));
    try std.testing.expectEqualStrings("\x1b[?999;2n", terminal.replyBytes());
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b[?2033l\x1b[?25l");
    const second = try reply_fill.fill(&terminal, std.testing.allocator, expected_reply_bytes - 10, false);
    defer std.testing.allocator.free(second);
    const sequence = terminal.semanticSequence();
    try std.testing.expectError(error.ReplyLimit, terminal.feed("\x1b[?25;2033;2048h"));
    try std.testing.expectEqual(sequence, terminal.semanticSequence());
    try std.testing.expect(!terminal.semanticView(0).cursor_visible);
    try std.testing.expectEqualStrings(second, terminal.replyBytes());
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b[?2033$p\x1b[?2048$p");
    try std.testing.expectEqualStrings("\x1b[?2033;2$y\x1b[?2048;2$y", terminal.replyBytes());
}

test "Kitty MIME paste mode request is not an advertisement of unsupported clipboard exchange" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    try feed(&terminal, "\x1b[?5522$p");
    try std.testing.expectEqualStrings("\x1b[?5522;0$y", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b[?5522h\x1b[?2004h\x1b[?5522$p");
    try std.testing.expect(terminal.pasteEvents());
    try std.testing.expectEqualStrings("\x1b[?5522;0$y", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    var paste = try terminal.encodeInput(std.testing.allocator, &encode_scratch, .{ .paste = "text" });
    defer paste.deinit();
    try std.testing.expectEqualStrings("\x1b[200~text\x1b[201~", paste.bytes);
    try feed(&terminal, "\x1b[?5522s\x1b[?5522l\x1b[?5522r");
    try std.testing.expect(terminal.pasteEvents());
    try feed(&terminal, "\x1b G\x1b[?5522$p");
    try std.testing.expectEqualStrings("\x9b?5522;0$y", pendingOutput(&terminal));
}

test "Kitty paste reporting requires a consumer and each active mode has a fresh identity" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    terminal.setPasteEventConsumer(true);
    try feed(&terminal, "\x1b[?5522$p\x1b[?2004;5522h\x1b[?5522$p\x1b[?5522s");
    try std.testing.expectEqualStrings("\x1b[?5522;2$y\x1b[?5522;1$y", pendingOutput(&terminal));
    const first = terminal.pasteEventGeneration().?;
    try consumeReplies(&terminal);
    try feed(&terminal, "\x1b[?5522h");
    try std.testing.expectEqual(first, terminal.pasteEventGeneration().?);
    try feed(&terminal, "\x1b[?5522l\x1b[?5522$p");
    try std.testing.expect(terminal.pasteEventGeneration() == null);
    try feed(&terminal, "\x1b[?5522r\x1b[?5522$p");
    const restored = terminal.pasteEventGeneration().?;
    try std.testing.expect(first != restored);
    try std.testing.expectEqualStrings("\x1b[?5522;2$y\x1b[?5522;1$y", pendingOutput(&terminal));
    try consumeReplies(&terminal);
    terminal.hardReset();
    try feed(&terminal, "\x1b[?5522$p\x1b[?5522h");
    try std.testing.expect(restored != terminal.pasteEventGeneration().?);
    terminal.setPasteEventConsumer(false);
    try feed(&terminal, "\x1b[?5522$p");
    try std.testing.expectEqualStrings("\x1b[?5522;2$y\x1b[?5522;0$y", pendingOutput(&terminal));
    try std.testing.expect(terminal.pasteEventGeneration() == null);
}
