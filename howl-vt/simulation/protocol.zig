const std = @import("std");
const owned_actions = @import("../src/parser.zig");
const parser_mod = @import("../src/parser.zig");
const terminal_mod = @import("../src/howl_vt.zig");

const Terminal = terminal_mod.Terminal;
const Cell = Terminal.Cell;
const Color = Terminal.Color;

const OscTerminator = parser_mod.OscTerminator;
const xterm_ctlseqs = @embedFile("assets/xterm-ctlseqs.ms");

const IterationCount = u32;
const OpCount = u32;
const ChunkLen = u16;
const CaseOffset = u32;
const AssetOffset = u32;
const TextLen = u8;

fn byteCount(bytes: []const u8) CaseOffset {
    std.debug.assert(bytes.len <= std.math.maxInt(CaseOffset));
    return @intCast(bytes.len);
}

fn assetByteCount() AssetOffset {
    std.debug.assert(xterm_ctlseqs.len <= std.math.maxInt(AssetOffset));
    return @intCast(xterm_ctlseqs.len);
}

fn chunkLen(rand: std.Random, remaining: CaseOffset, max_chunk_len: ChunkLen) CaseOffset {
    return 1 + rand.uintLessThan(CaseOffset, @min(remaining, @as(CaseOffset, max_chunk_len)));
}

/// Bounds the deterministic protocol simulation workload.
pub const DeterminismOptions = struct {
    iterations: IterationCount = 32,
    ops_per_case: OpCount = 64,
    max_chunk_len: ChunkLen = 32,
};

const FeedMode = enum {
    whole_slice,
    bytewise,
    chunked,
};

const OpKind = enum {
    prose,
    csi,
    osc,
    dcs,
    apc,
    pm,
    esc_dispatch,
    utf8,
    control,
};

const Event = union(enum) {
    print: u21,
    execute: u8,
    invalid,
    csi: struct {
        final: u8,
        leader: u8,
        private: bool,
        params: [parser_mod.max_params]i32,
        count: u8,
        intermediates: [parser_mod.max_intermediates]u8,
        intermediates_len: u8,
    },
    osc: parser_mod.OscAction,
    iterm_multipart_cancel,
    kitty_clipboard_cancel,
    screen_title: []u8,
    apc_start,
    apc_put: u8,
    apc_end,
    apc_cancel,
    dcs_hook: struct {
        final: u8,
        params: [parser_mod.max_params]i32,
        count: u8,
        intermediates: [parser_mod.max_intermediates]u8,
        intermediates_len: u8,
    },
    dcs_put: u8,
    dcs_unhook,
    dcs_cancel,
    pm_start,
    pm_put: u8,
    pm_end,
    pm_cancel,
    sos_start,
    sos_put: u8,
    sos_end,
    sos_cancel,
    esc_dispatch: parser_mod.EscAction,
};

const Harness = struct {
    allocator: std.mem.Allocator,
    events: std.ArrayList(Event),

    fn init(allocator: std.mem.Allocator) Harness {
        return .{
            .allocator = allocator,
            .events = std.ArrayList(Event).empty,
        };
    }

    fn deinit(self: *Harness) void {
        for (self.events.items) |event| {
            switch (event) {
                .osc => |osc| self.allocator.free(osc.payload()),
                .screen_title => |title| self.allocator.free(title),
                else => {},
            }
        }
        self.events.deinit(self.allocator);
    }

    fn appendActions(self: *Harness, actions: []const parser_mod.Action) error{OutOfMemory}!void {
        for (actions) |parser_action| switch (parser_action) {
            .print => |cp| try self.events.append(self.allocator, Event{ .print = cp }),
            .execute => |ctrl| try self.events.append(self.allocator, Event{ .execute = ctrl }),
            .invalid => try self.events.append(self.allocator, .invalid),
            .csi_dispatch => |csi| try self.events.append(self.allocator, Event{ .csi = .{
                .final = csi.final,
                .leader = csi.leader,
                .private = csi.private,
                .params = copyFixedI32(csi.params),
                .count = csi.count,
                .intermediates = copyFixedU8(csi.intermediates),
                .intermediates_len = csi.intermediates_len,
            } }),
            .osc_dispatch => |osc| {
                const owned = try self.allocator.dupe(u8, osc.payload());
                errdefer self.allocator.free(owned);
                try self.events.append(self.allocator, Event{ .osc = cloneOscAction(osc, owned) });
            },
            .iterm_multipart_cancel => try self.events.append(self.allocator, .iterm_multipart_cancel),
            .kitty_clipboard_cancel => try self.events.append(self.allocator, .kitty_clipboard_cancel),
            .screen_title => |title| {
                const owned = try self.allocator.dupe(u8, title);
                errdefer self.allocator.free(owned);
                try self.events.append(self.allocator, .{ .screen_title = owned });
            },
            .apc_start => try self.events.append(self.allocator, .apc_start),
            .apc_put => |byte| try self.events.append(self.allocator, Event{ .apc_put = byte }),
            .apc_end => try self.events.append(self.allocator, .apc_end),
            .apc_cancel => try self.events.append(self.allocator, .apc_cancel),
            .dcs_hook => |hook| try self.events.append(self.allocator, Event{ .dcs_hook = .{
                .final = hook.final,
                .params = copyFixedI32(hook.params),
                .count = hook.count,
                .intermediates = copyFixedU8(hook.intermediates),
                .intermediates_len = hook.intermediates_len,
            } }),
            .dcs_put => |byte| try self.events.append(self.allocator, Event{ .dcs_put = byte }),
            .dcs_unhook => try self.events.append(self.allocator, .dcs_unhook),
            .dcs_cancel => try self.events.append(self.allocator, .dcs_cancel),
            .pm_start => try self.events.append(self.allocator, .pm_start),
            .pm_put => |byte| try self.events.append(self.allocator, Event{ .pm_put = byte }),
            .pm_end => try self.events.append(self.allocator, .pm_end),
            .pm_cancel => try self.events.append(self.allocator, .pm_cancel),
            .sos_start => try self.events.append(self.allocator, .sos_start),
            .sos_put => |byte| try self.events.append(self.allocator, Event{ .sos_put = byte }),
            .sos_end => try self.events.append(self.allocator, .sos_end),
            .sos_cancel => try self.events.append(self.allocator, .sos_cancel),
            .esc_dispatch => |esc| try self.events.append(self.allocator, Event{ .esc_dispatch = esc }),
        };
    }
};

const VtDigest = struct {
    hash: u64,
    rows: u16,
    cols: u16,
    history_count: u32,
    alt_active: bool,
    cursor_row: u16,
    cursor_col: u16,
};

// A replay compares host-visible consequences and replies as well as the screen.
// JSON lines encode the typed values, including borrowed binary payloads as byte
// arrays, before the next terminal mutation invalidates those borrows.
const TerminalRun = struct {
    digest: VtDigest,
    effects: std.Io.Writer.Allocating,

    fn deinit(self: *TerminalRun) void {
        self.effects.deinit();
    }
};

const ParserOutput = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    actions: std.ArrayList(parser_mod.Action),

    fn init(allocator: std.mem.Allocator) !ParserOutput {
        return .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .actions = try std.ArrayList(parser_mod.Action).initCapacity(allocator, 16),
        };
    }

    fn deinit(self: *ParserOutput) void {
        self.actions.deinit(self.allocator);
        self.arena.deinit();
    }

    fn clear(self: *ParserOutput) void {
        self.actions.clearRetainingCapacity();
        self.arena.deinit();
        self.arena = std.heap.ArenaAllocator.init(self.allocator);
    }

    fn appendPhases(self: *ParserOutput, phases: parser_mod.PhaseActions) error{OutOfMemory}!void {
        try owned_actions.appendOwnedPhases(self.allocator, self.arena.allocator(), &self.actions, phases);
    }
};

/// Returns bounded protocol simulation options with an optional event limit.
pub fn defaultOptions(events_max: ?OpCount) DeterminismOptions {
    return .{
        .iterations = 32,
        .ops_per_case = events_max orelse 64,
        .max_chunk_len = 32,
    };
}

/// Runs the deterministic protocol smoke corpus.
pub fn runSmoke(gpa: std.mem.Allocator) !void {
    try verifyCursorObservation(gpa);
    const seeds = [_]u64{
        0x70726f746f3031,
        0x70726f746f3032,
        0x70726f746f3033,
    };
    for (seeds) |seed| {
        try runDeterminism(gpa, seed, defaultOptions(null));
    }
}

fn copyFixedI32(data: []const i32) [parser_mod.max_params]i32 {
    std.debug.assert(data.len <= parser_mod.max_params);
    var out = @as([parser_mod.max_params]i32, @splat(0));
    std.mem.copyForwards(i32, out[0..data.len], data);
    return out;
}

fn copyFixedU8(data: []const u8) [parser_mod.max_intermediates]u8 {
    std.debug.assert(data.len <= parser_mod.max_intermediates);
    var out = @as([parser_mod.max_intermediates]u8, @splat(0));
    std.mem.copyForwards(u8, out[0..data.len], data);
    return out;
}

/// Runs a seeded protocol simulation and proves equivalent terminal results.
pub fn runDeterminism(gpa: std.mem.Allocator, seed: u64, options: DeterminismOptions) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();

    var case_index: IterationCount = 0;
    while (case_index < options.iterations) : (case_index += 1) {
        var bytes = std.ArrayList(u8).empty;
        defer bytes.deinit(gpa);
        var phase: enum { build, parser, terminal } = .build;
        errdefer std.debug.print(
            "protocol simulation failed seed={d} phase={t} case={d} bytes={d} options={any}\nreplay: zig build sim -- protocol {d} --events-max {d}\n",
            .{ seed, phase, case_index, bytes.items.len, options, seed, options.ops_per_case },
        );

        try buildCase(gpa, &bytes, rand, options.ops_per_case);
        phase = .parser;
        try assertParserDeterminism(gpa, bytes.items, rand, options.max_chunk_len);
        phase = .terminal;
        try assertTerminalDeterminism(gpa, bytes.items, rand, options.max_chunk_len);
    }
}

fn buildCase(allocator: std.mem.Allocator, bytes: *std.ArrayList(u8), rand: std.Random, ops_per_case: OpCount) !void {
    try bytes.ensureTotalCapacityPrecise(allocator, @intCast(@as(u64, ops_per_case) * 16));

    var op_index: OpCount = 0;
    while (op_index < ops_per_case) : (op_index += 1) {
        const op: OpKind = rand.enumValue(OpKind);
        errdefer std.debug.print("protocol case generation failed op={d} kind={t}\n", .{ op_index, op });
        switch (op) {
            .prose => try appendAssetText(allocator, bytes, rand, 1 + rand.uintLessThan(TextLen, 48)),
            .csi => try appendCsi(allocator, bytes, rand),
            .osc => try appendStringCommand(allocator, bytes, rand, ']'),
            .dcs => try appendStringCommand(allocator, bytes, rand, 'P'),
            .apc => try appendStringCommand(allocator, bytes, rand, '_'),
            .pm => try appendStringCommand(allocator, bytes, rand, '^'),
            .esc_dispatch => try appendEscFinal(allocator, bytes, rand),
            .utf8 => try appendUtf8Burst(allocator, bytes, rand),
            .control => try appendControlBurst(allocator, bytes, rand),
        }
    }
}

fn assertParserDeterminism(gpa: std.mem.Allocator, bytes: []const u8, rand: std.Random, max_chunk_len: ChunkLen) !void {
    var whole = try runParser(gpa, bytes, .whole_slice, rand, max_chunk_len);
    defer whole.deinit();
    var bytewise = try runParser(gpa, bytes, .bytewise, rand, max_chunk_len);
    defer bytewise.deinit();
    var chunked = try runParser(gpa, bytes, .chunked, rand, max_chunk_len);
    defer chunked.deinit();

    if (!eventsEqual(whole.events.items, bytewise.events.items) or
        !eventsEqual(whole.events.items, chunked.events.items))
    {
        std.log.err("protocol parser mismatch whole_events={d} bytewise_events={d} chunked_events={d}", .{
            whole.events.items.len,
            bytewise.events.items.len,
            chunked.events.items.len,
        });
        return error.ParserDeterminismMismatch;
    }
}

fn eventsEqual(a: []const Event, b: []const Event) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
        if (left == .osc) {
            const left_osc = left.osc;
            const right_osc = right.osc;
            if (std.meta.activeTag(left_osc) != std.meta.activeTag(right_osc))
                return false;
            if (left_osc.command() != right_osc.command() or
                left_osc.term() != right_osc.term() or
                !std.mem.eql(u8, left_osc.payload(), right_osc.payload()))
            {
                return false;
            }
            continue;
        }
        if (left == .screen_title) {
            if (!std.mem.eql(u8, left.screen_title, right.screen_title)) return false;
            continue;
        }
        if (!std.meta.eql(left, right)) return false;
    }
    return true;
}

fn assertTerminalDeterminism(gpa: std.mem.Allocator, bytes: []const u8, rand: std.Random, max_chunk_len: ChunkLen) !void {
    var whole = try runTerminal(gpa, bytes, .whole_slice, rand, max_chunk_len);
    defer whole.deinit();
    var bytewise = try runTerminal(gpa, bytes, .bytewise, rand, max_chunk_len);
    defer bytewise.deinit();
    var chunked = try runTerminal(gpa, bytes, .chunked, rand, max_chunk_len);
    defer chunked.deinit();

    if (!std.meta.eql(whole.digest, bytewise.digest) or !std.meta.eql(whole.digest, chunked.digest)) {
        std.log.err("protocol terminal mismatch whole_hash={} bytewise_hash={} chunked_hash={} whole_cursor={d},{d} bytewise_cursor={d},{d} chunked_cursor={d},{d}", .{
            whole.digest.hash,
            bytewise.digest.hash,
            chunked.digest.hash,
            whole.digest.cursor_row,
            whole.digest.cursor_col,
            bytewise.digest.cursor_row,
            bytewise.digest.cursor_col,
            chunked.digest.cursor_row,
            chunked.digest.cursor_col,
        });
        return error.TerminalDeterminismMismatch;
    }
    const effects = whole.effects.written();
    for ([_]FeedMode{ .bytewise, .chunked }, [_][]const u8{ bytewise.effects.written(), chunked.effects.written() }) |mode, actual| {
        if (std.mem.findDiff(u8, effects, actual)) |offset| {
            std.log.err("protocol host-effect mismatch feed_mode={t} first_difference={d} whole_bytes={d} actual_bytes={d}", .{
                mode, offset, effects.len, actual.len,
            });
            return error.HostEffectDeterminismMismatch;
        }
    }
}

fn runParser(gpa: std.mem.Allocator, bytes: []const u8, mode: FeedMode, rand: std.Random, max_chunk_len: ChunkLen) !Harness {
    errdefer std.debug.print("protocol parser replay failed feed_mode={t}\n", .{mode});
    var harness = Harness.init(gpa);
    errdefer harness.deinit();

    var parser = try parser_mod.Parser.init(gpa);
    defer parser.deinit();
    var output = try ParserOutput.init(gpa);
    defer output.deinit();

    try feedBytesToParser(&parser, &output, &harness, bytes, mode, rand, max_chunk_len);
    return harness;
}

fn runTerminal(gpa: std.mem.Allocator, bytes: []const u8, mode: FeedMode, rand: std.Random, max_chunk_len: ChunkLen) !TerminalRun {
    errdefer std.debug.print("protocol terminal replay failed feed_mode={t}\n", .{mode});
    var terminal = try Terminal.initWithHistory(gpa, 24, 80, 256);
    defer terminal.deinit();

    var effects: std.Io.Writer.Allocating = .init(gpa);
    errdefer effects.deinit();

    try feedBytesToTerminal(&terminal, &effects.writer, bytes, mode, rand, max_chunk_len);
    return .{ .digest = digestTerminal(&terminal), .effects = effects };
}

fn feedBytesToParser(
    parser: *parser_mod.Parser,
    output: *ParserOutput,
    harness: *Harness,
    bytes: []const u8,
    mode: FeedMode,
    rand: std.Random,
    max_chunk_len: ChunkLen,
) error{OutOfMemory}!void {
    switch (mode) {
        .whole_slice => {
            output.clear();
            for (bytes) |byte| try output.appendPhases(parser.next(byte));
            try harness.appendActions(output.actions.items);
        },
        .bytewise => for (bytes) |byte| {
            output.clear();
            try output.appendPhases(parser.next(byte));
            try harness.appendActions(output.actions.items);
        },
        .chunked => {
            const bytes_len = byteCount(bytes);
            var offset: CaseOffset = 0;
            while (offset < bytes_len) {
                const remaining = bytes_len - offset;
                const count = chunkLen(rand, remaining, max_chunk_len);
                output.clear();
                for (bytes[@intCast(offset)..][0..@intCast(count)]) |byte|
                    try output.appendPhases(parser.next(byte));
                try harness.appendActions(output.actions.items);
                offset += count;
            }
        },
    }
}

fn feedBytesToTerminal(
    terminal: *Terminal,
    effects: *std.Io.Writer,
    bytes: []const u8,
    mode: FeedMode,
    rand: std.Random,
    max_chunk_len: ChunkLen,
) !void {
    switch (mode) {
        .whole_slice => try feedServiced(terminal, effects, bytes),
        .bytewise => {
            for (bytes) |byte| try feedServiced(terminal, effects, &.{byte});
        },
        .chunked => {
            const bytes_len = byteCount(bytes);
            var offset: CaseOffset = 0;
            while (offset < bytes_len) {
                const remaining = bytes_len - offset;
                const count = chunkLen(rand, remaining, max_chunk_len);
                try feedServiced(terminal, effects, bytes[@intCast(offset)..][0..@intCast(count)]);
                offset += count;
            }
        },
    }
}

// Service at protocol-defined cuts, not the caller's arbitrary read boundaries.
fn feedServiced(terminal: *Terminal, effects: *std.Io.Writer, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const progress = try terminal.feedAtServiceBoundary(bytes[offset..], 0);
        if (progress.input_blocked) |failure| return failure;
        if (progress.consumed == 0) return error.TerminalFeedStalled;
        std.debug.assert(progress.consumed <= bytes.len - offset);
        std.debug.assert(!progress.summary.historyLost() or progress.summary.stateChanged());
        offset += progress.consumed;
        if (progress.summary.synchronized_output.ended)
            try recordEffect(effects, .{ .synchronized_release = true });
        try serviceEffects(terminal, effects);
    }
}

const HostEffect = union(enum) {
    synchronized_release: bool,
    reply: []const u8,
    consequence: Terminal.Consequence,
};

fn recordEffect(effects: *std.Io.Writer, value: HostEffect) !void {
    try std.json.Stringify.value(value, .{ .emit_strings_as_arrays = true }, effects);
    try effects.writeByte('\n');
}

// The simulation has no real host. Answer queries deterministically using the
// public typed VT operations; record all requests but perform no external work.
fn serviceEffects(terminal: *Terminal, effects: *std.Io.Writer) !void {
    while (true) {
        const replies = terminal.replyBytes();
        if (replies.len != 0) {
            try recordEffect(effects, .{ .reply = replies });
            try terminal.consumeReplyBytes(replies.len);
        }
        const head = terminal.consequenceHead() orelse break;
        const id = head.id();
        try recordEffect(effects, .{ .consequence = head });
        switch (head) {
            .clipboard => |request| switch (request.kind) {
                .query => {
                    if (!try terminal.replyClipboard(id, "")) return error.UnhandledClipboardQuery;
                    continue;
                },
                .packet => {
                    try terminal.declineKittyClipboard(id);
                    continue;
                },
                .set => {},
            },
            .pointer_shape => |request| if (request.payload.len != 0 and request.payload[0] == '?') {
                try terminal.replyPointerShape(id, "default");
                continue;
            },
            .color_preference_query => {
                try terminal.replyColorPreference(id, .dark);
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
            else => {},
        }
        try terminal.consumeConsequence(id);
    }
}

fn digestTerminal(terminal: *Terminal) VtDigest {
    var hasher = std.hash.Fnv1a_64.init();
    const view = terminal.semanticView(0);

    hashU16(&hasher, view.rows);
    hashU16(&hasher, view.cols);
    hashBool(&hasher, view.is_alternate_screen);

    var row: u16 = 0;
    while (row < view.rows) : (row += 1) {
        var col: u16 = 0;
        while (col < view.cols) : (col += 1) {
            hashCell(&hasher, view.cellInfoAt(row, col));
        }
    }

    const history_count = view.history_count;
    hashU32(&hasher, history_count);
    var history_idx: u32 = 0;
    while (history_idx < history_count) : (history_idx += 1) {
        // Rebase a copied view to each history row without exposing terminal storage.
        var history_view = view;
        history_view.start = history_count - 1 - history_idx;
        for (0..history_view.cols) |col|
            hashCell(&hasher, history_view.cellInfoAt(0, @intCast(col)));
    }

    return .{
        .hash = hasher.final(),
        .rows = view.rows,
        .cols = view.cols,
        .history_count = history_count,
        .alt_active = view.is_alternate_screen,
        .cursor_row = view.cursor_row,
        .cursor_col = view.cursor_col,
    };
}

fn verifyCursorObservation(gpa: std.mem.Allocator) !void {
    var terminal = try Terminal.initWithHistory(gpa, 24, 80, 256);
    defer terminal.deinit();
    const before = digestTerminal(&terminal);
    if (before.cursor_row != 0 or before.cursor_col != 0) return error.CursorOracleInvalidInitialPosition;
    const summary = try terminal.feed("\x1b[2;3H");
    std.debug.assert(!summary.historyLost() or summary.stateChanged());
    const after = digestTerminal(&terminal);
    if (after.cursor_row != 1 or after.cursor_col != 2 or after.hash != before.hash or std.meta.eql(before, after))
        return error.CursorOracleMissedMovement;
}

fn hashCell(hasher: *std.hash.Fnv1a_64, cell: Cell) void {
    hashU32(hasher, cell.codepoint);
    hashU8(hasher, cell.combining_len);
    for (cell.combining) |cp| hashU32(hasher, cp);
    hashU8(hasher, cell.width);
    hashU8(hasher, cell.height);
    hashU8(hasher, cell.x);
    hashU8(hasher, cell.y);
    hashColor(hasher, cell.attrs.fg);
    hashColor(hasher, cell.attrs.bg);
    hashBool(hasher, cell.attrs.bold);
    hashBool(hasher, cell.attrs.blink);
    hashBool(hasher, cell.attrs.blink_fast);
    hashBool(hasher, cell.attrs.reverse);
    hashBool(hasher, cell.attrs.underline);
    hashU8(hasher, @backingInt(cell.attrs.underline_style));
    hashColor(hasher, cell.attrs.underline_color);
    hashU32(hasher, cell.attrs.link_id);
}

fn hashColor(hasher: *std.hash.Fnv1a_64, color: Color) void {
    hashU8(hasher, @backingInt(color.kind));
    hashU32(hasher, color.value);
}

fn hashScalar(hasher: *std.hash.Fnv1a_64, bytes: []const u8) void {
    hasher.update(bytes);
}

fn hashU8(hasher: *std.hash.Fnv1a_64, value: u8) void {
    hashScalar(hasher, std.mem.asBytes(&value));
}

fn hashU16(hasher: *std.hash.Fnv1a_64, value: u16) void {
    hashScalar(hasher, std.mem.asBytes(&value));
}

fn hashU32(hasher: *std.hash.Fnv1a_64, value: u32) void {
    hashScalar(hasher, std.mem.asBytes(&value));
}

fn hashBool(hasher: *std.hash.Fnv1a_64, value: bool) void {
    const bytes = std.mem.asBytes(&value);
    hashScalar(hasher, bytes);
}

fn appendCsi(allocator: std.mem.Allocator, bytes: *std.ArrayList(u8), rand: std.Random) !void {
    try bytes.appendSlice(allocator, "\x1b[");

    if (rand.boolean()) {
        const leaders = [_]u8{ '?', '>', '<', '=' };
        try bytes.append(allocator, leaders[@intCast(rand.uintLessThan(u8, @intCast(leaders.len)))]);
    }

    const param_count: u8 = 1 + rand.uintLessThan(u8, 4);
    var param_idx: u8 = 0;
    while (param_idx < param_count) : (param_idx += 1) {
        const value = rand.uintLessThan(u16, 1000);
        var buf: [16]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "{d}", .{value});
        try bytes.appendSlice(allocator, text);
        if (param_idx + 1 < param_count) {
            try bytes.append(allocator, if (rand.boolean()) ';' else ':');
        }
    }

    if (rand.boolean()) {
        const intermediates = [_]u8{ ' ', '!', '"', '#', '$', '%', '&', '\'', '(', ')', '*', '+' };
        const count: u8 = 1 + rand.uintLessThan(u8, 2);
        var inter_idx: u8 = 0;
        while (inter_idx < count) : (inter_idx += 1) {
            try bytes.append(allocator, intermediates[@intCast(rand.uintLessThan(u8, @intCast(intermediates.len)))]);
        }
    }

    const finals = "@ABCDEFGHJKLMPSTX`abcdefghlmnprsuxt";
    try bytes.append(allocator, finals[@intCast(rand.uintLessThan(u8, @intCast(finals.len)))]);
}

fn appendStringCommand(allocator: std.mem.Allocator, bytes: *std.ArrayList(u8), rand: std.Random, introducer: u8) !void {
    try bytes.append(allocator, 0x1B);
    try bytes.append(allocator, introducer);
    try appendAssetPayload(allocator, bytes, rand, 1 + rand.uintLessThan(TextLen, 48));
    if (rand.boolean()) {
        try bytes.append(allocator, 0x07);
    } else {
        try bytes.appendSlice(allocator, "\x1b\\");
    }
}

fn appendEscFinal(allocator: std.mem.Allocator, bytes: *std.ArrayList(u8), rand: std.Random) !void {
    const finals = "78DEHM=>cnop";
    try bytes.append(allocator, 0x1B);
    try bytes.append(allocator, finals[@intCast(rand.uintLessThan(u8, @intCast(finals.len)))]);
}

fn appendUtf8Burst(allocator: std.mem.Allocator, bytes: *std.ArrayList(u8), rand: std.Random) !void {
    const codepoints = [_]u21{ 0x00A9, 0x03BB, 0x2500, 0x2603, 0x20AC, 0x1F600 };
    const count: u8 = 1 + rand.uintLessThan(u8, 6);
    var idx: u8 = 0;
    while (idx < count) : (idx += 1) {
        var buf: [4]u8 = undefined;
        const cp = codepoints[@intCast(rand.uintLessThan(u8, @intCast(codepoints.len)))];
        const len = try std.unicode.utf8Encode(cp, &buf);
        try bytes.appendSlice(allocator, buf[0..len]);
    }
}

fn appendControlBurst(allocator: std.mem.Allocator, bytes: *std.ArrayList(u8), rand: std.Random) !void {
    const controls = [_]u8{ 0x00, 0x07, 0x08, 0x09, 0x0A, 0x0D, 0x7F };
    const count: u8 = 1 + rand.uintLessThan(u8, 4);
    var idx: u8 = 0;
    while (idx < count) : (idx += 1) {
        try bytes.append(allocator, controls[@intCast(rand.uintLessThan(u8, @intCast(controls.len)))]);
    }
}

fn appendAssetText(allocator: std.mem.Allocator, bytes: *std.ArrayList(u8), rand: std.Random, desired_len: TextLen) !void {
    try appendAssetSample(allocator, bytes, rand, desired_len, sanitizeTextByte);
}

fn appendAssetPayload(allocator: std.mem.Allocator, bytes: *std.ArrayList(u8), rand: std.Random, desired_len: TextLen) !void {
    try appendAssetSample(allocator, bytes, rand, desired_len, sanitizePayloadByte);
}

fn appendAssetSample(allocator: std.mem.Allocator, bytes: *std.ArrayList(u8), rand: std.Random, desired_len: TextLen, sanitize: *const fn (u8) u8) !void {
    var idx = pickAssetStart(rand);
    const asset_len = assetByteCount();
    var written: TextLen = 0;
    while (idx < asset_len and written < desired_len) : (idx += 1) {
        try bytes.append(allocator, sanitize(xterm_ctlseqs[@intCast(idx)]));
        written += 1;
    }
}

fn sanitizeTextByte(byte: u8) u8 {
    return switch (byte) {
        0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F, 0x7F => ' ',
        else => byte,
    };
}

fn sanitizePayloadByte(byte: u8) u8 {
    return switch (byte) {
        0x1B => '.',
        0x00...0x1A, 0x1C...0x1F, 0x7F => ' ',
        else => byte,
    };
}

fn pickAssetStart(rand: std.Random) AssetOffset {
    const len = assetByteCount();
    if (len == 0) return 0;
    return rand.uintLessThan(AssetOffset, len);
}

fn cloneOscAction(osc: parser_mod.OscAction, payload: []u8) parser_mod.OscAction {
    return switch (osc) {
        .raw_title => .{ .raw_title = .{ .payload = payload, .term = osc.term() } },
        .raw_other => .{ .raw_other = .{ .payload = payload, .term = osc.term() } },
        .linux_palette => .{ .linux_palette = .{ .payload = payload, .term = osc.term() } },
        .title => |v| .{ .title = .{ .command = v.command, .payload = payload, .term = v.term } },
        .icon => .{ .icon = .{ .payload = payload, .term = osc.term() } },
        .palette_control => |v| .{ .palette_control = .{ .command = v.command, .payload = payload, .term = v.term } },
        .palette_reset => |v| .{ .palette_reset = .{ .command = v.command, .payload = payload, .term = v.term } },
        .dynamic_color => |v| .{ .dynamic_color = .{ .command = v.command, .payload = payload, .term = v.term } },
        .dynamic_reset => |v| .{ .dynamic_reset = .{ .command = v.command, .payload = payload, .term = v.term } },
        .report_pwd => .{ .report_pwd = .{ .payload = payload, .term = osc.term() } },
        .hyperlink => .{ .hyperlink = .{ .payload = payload, .term = osc.term() } },
        .notification => |v| .{ .notification = .{ .command = v.command, .payload = payload, .term = v.term } },
        .pointer_shape => .{ .pointer_shape = .{ .payload = payload, .term = osc.term() } },
        .clipboard => |v| .{ .clipboard = .{ .command = v.command, .payload = payload, .term = v.term } },
        .kitty_color => |v| .{ .kitty_color = .{ .command = v.command, .payload = payload, .term = v.term } },
        .kitty_text_size => .{ .kitty_text_size = .{ .payload = payload, .term = osc.term() } },
        .kitty_drag_drop => .{ .kitty_drag_drop = .{ .payload = payload, .term = osc.term() } },
        .shell_mark => .{ .shell_mark = .{ .payload = payload, .term = osc.term() } },
        .rxvt_extension => .{ .rxvt_extension = .{ .payload = payload, .term = osc.term() } },
        .iterm2 => |v| .{ .iterm2 = .{
            .command = v.command,
            .payload = payload,
            .term = v.term,
        } },
        .context_signal => .{ .context_signal = .{ .payload = payload, .term = osc.term() } },
        .program_status => .{ .program_status = .{ .payload = payload, .term = osc.term() } },
        .kitty_color_stack_push => .{ .kitty_color_stack_push = osc.term() },
        .kitty_color_stack_pop => .{ .kitty_color_stack_pop = osc.term() },
        .kitty_file_transfer => .{ .kitty_file_transfer = .{ .payload = payload, .term = osc.term() } },
        .kitty_clipboard => .{ .kitty_clipboard = .{ .payload = payload, .term = osc.term() } },
    };
}

test "terminal replay preserves a serviced burst beyond the retained queue capacity" {
    const allocator = std.testing.allocator;
    const packet = "\x1b^opaque\x1b\\";
    const queries = "\x1b]52;c;?\x07\x1b]22;?\x07\x1b[?996n\x1b[19t\x1b[6n";
    const tail = queries ++ "\x1b[?2026hA\x1b[?2026l";
    var bytes: [40 * packet.len + tail.len]u8 = undefined;
    for (0..40) |index| @memcpy(bytes[index * packet.len ..][0..packet.len], packet);
    @memcpy(bytes[40 * packet.len ..], tail);

    var prng = std.Random.DefaultPrng.init(42);
    const rand = prng.random();

    var unserviced = try Terminal.initWithHistory(allocator, 24, 80, 256);
    defer unserviced.deinit();
    try std.testing.expectError(error.ConsequencePressure, unserviced.feed(bytes[0 .. 40 * packet.len]));

    try assertTerminalDeterminism(allocator, &bytes, rand, 32);
    var whole = try runTerminal(allocator, &bytes, .whole_slice, rand, 32);
    defer whole.deinit();
    const effects = whole.effects.written();
    try std.testing.expectEqual(40, std.mem.count(u8, effects, "\"string_control\""));
    try std.testing.expectEqual(40, std.mem.count(u8, effects, "\"payload\":[111,112,97,113,117,101]"));
    try std.testing.expectEqual(5, std.mem.count(u8, effects, "\"reply\""));
    try std.testing.expectEqual(1, std.mem.count(u8, effects, "\"synchronized_release\""));

    // The transcript detects a changed host payload even with unchanged cells.
    bytes[2] = 'q';
    var distinct = try runTerminal(allocator, &bytes, .whole_slice, rand, 32);
    defer distinct.deinit();
    try std.testing.expectEqualDeep(whole.digest, distinct.digest);
    try std.testing.expectEqual(effects.len, distinct.effects.written().len);
    try std.testing.expect(std.mem.findDiff(u8, effects, distinct.effects.written()) != null);
}
