//! Owns terminal semantic state, byte application, replies, and ordered consequences.

const std = @import("std");

// Core parser, state, and protocol owners.
const parser_mod = @import("parser.zig");
const graphics_mod = @import("graphics.zig");
const progress_mod = @import("progress.zig");
const program_status_mod = @import("program_status.zig");
const kitty_placeholders = @import("kitty_placeholders.zig");
const sixel = @import("sixel.zig");
const png = @import("png.zig");
const replies = @import("replies.zig");
const properties = @import("properties.zig");
const color_control = @import("color_control.zig");
const consequences = @import("consequences.zig");
const input = @import("input.zig");
const modes_mod = @import("modes.zig");
const charset_mod = @import("charset.zig");
const screen_mod = @import("screen.zig");
const Rgb = properties.Rgb;

// Focused owners composed by Terminal.
const clipboard_mod = @import("clipboard.zig");
const fixed_report_mod = @import("fixed_report.zig");
const iterm_control = @import("iterm_control.zig");
const locator_mod = @import("locator.zig");
const mode_report_mod = @import("mode_report.zig");
const stream_state_mod = @import("stream_state.zig");

// Screen-owned vocabulary used by terminal composition.
const Screen = screen_mod.Screen;
const copyOpenOutputLine = screen_mod.copyOpenOutputLine;
const CursorStyleCommand = screen_mod.CursorStyleCommand;
const OutputLossReason = screen_mod.OutputLossReason;
const RectArea = screen_mod.RectArea;
const RectCopy = screen_mod.RectCopy;
const ScreenCellAttrs = screen_mod.ScreenCellAttrs;
const ScreenCursorShape = screen_mod.ScreenCursorShape;
const ScreenEraseMode = screen_mod.ScreenEraseMode;
const ScreenProtection = screen_mod.ScreenProtection;

// File map:
//   - shared composition and semantic-event vocabulary
//   - C0/CSI/DCS/ESC/OSC parser narrowing
//   - screen-bank projection and text selection
//   - semantic application, reports, and terminal colors
//   - mutation routing and fragmented stream ingestion
//   - public Terminal lifecycle, observation, input, and replies
//   - Terminal-owner, routing, and integration proofs

comptime {
    if (parser_mod.max_params > Screen.SgrOperands.capacity) {
        @compileError("parser SGR parameter bound exceeds Screen.SgrOperands capacity");
    }
    if (consequences.retained_packet_bytes_max != parser_mod.max_chunk_control_bytes) {
        @compileError("retained packet bound must match parser chunk-control bound");
    }
}

// =============================================================================
// Shared terminal composition vocabulary
// =============================================================================

const sgr_stack_capacity = 10;
const sgr_stack_default_selection: u16 = 0b11_1111_1111_1111;

// Retains one bounded selective rendition snapshot for XTPUSHSGR.
const SgrStackEntry = struct {
    attrs: ScreenCellAttrs = Screen.default_cell_attrs,
    selection: u16 = 0,
};

// Each constructed owner has a distinct lifetime, including address reuse.
var next_occurrence_identity: std.atomic.Value(u64) = .init(1);

fn allocateOccurrenceIdentity() u64 {
    var value = next_occurrence_identity.load(.monotonic);
    while (true) {
        // zig-audit: acknowledge panic
        // reason: Lifetime identities never wrap or alias; exhaustion is an unrecoverable invariant breach, matching semantic identities.
        if (value == std.math.maxInt(u64)) @panic("terminal occurrence identity exhausted");
        value = next_occurrence_identity.cmpxchgWeak(value, value + 1, .monotonic, .monotonic) orelse return value;
    }
}

fn advanceIdentity(value: *u64) void {
    // zig-audit: acknowledge panic
    // reason: This process-lifetime identity/revision space is deliberately non-wrapping; exhaustion is an unrecoverable invariant breach.
    value.* = std.math.add(u64, value.*, 1) catch @panic("monotonic identity exhausted");
}

// Carries Kitty keyboard flags and the set, add, or remove operation mode.
const KeyFormatChange = struct {
    resource: ?u8,
    value: ?u16,
};

// Retains the exact mode set selected by Kitty's parameterless XTSAVE extension.
const SavedAllModes = struct {
    newline_mode: bool = false,
    insert_mode: bool = false,
    auto_repeat: bool = false,
    bracketed_paste: bool = false,
    focus_reporting: bool = false,
    color_preference_notifications: bool = false,
    paste_events: bool = false,
    inband_resize_notifications: bool = false,
    application_cursor_keys: bool = false,
    cursor_visible: bool = false,
    auto_wrap: bool = false,
    mouse_tracking: input.MouseTrackingMode = .off,
    mouse_protocol: input.MouseProtocol = .none,
    reverse_screen_mode: bool = false,
};

fn replaceBool(target: *bool, value: bool) bool {
    if (target.* == value) return false;
    target.* = value;
    return true;
}

const ClipboardRequestKind = consequences.ClipboardRequestKind;
const ClipboardProtocol = consequences.ClipboardProtocol;
const ClipboardRequestView = consequences.ClipboardRequestView;

const SemanticEventError = consequences.Error || properties.PropertyError || replies.AppendError;
const ContainerSerializationError = error{ OutOfMemory, ReplyLimit, ConsequenceLimit };
const GraphicsEventError = error{ OutOfMemory, ReplyLimit, ReplyPressure };
const ConsequencePressureRelief = *const fn (*Terminal) TerminalFeedError!void;

/// Bounds one retained consequence payload owned by this composition state.
const consequence_payload_max_bytes: u32 = 1024;
const pointer_shape_reply_max_bytes: u32 = (consequence_payload_max_bytes / 12) * 14 - 1;
// Internal composition alias for the consequence-owned notification classification.
const NotificationKind = consequences.NotificationKind;
// Internal composition alias for the consequence-owned notification view.
const Notification = consequences.Notification;

// Internal composition alias for the consequence-owned pointer-shape request.
const PointerShapeRequest = consequences.PointerShapeRequest;

// Internal composition alias for the consequence-owned file-transfer protocol.
const FileTransferProtocol = consequences.FileTransferProtocol;
// Internal composition alias for the consequence-owned file-transfer packet.
const FileTransferPacket = consequences.FileTransferPacket;

const drag_drop_capacity: u8 = 16;
const drag_drop_packet_max_bytes: u32 = 4096;
const drag_drop_aggregate_max_bytes: u32 = 32 * 1024;
const drag_drop_data_max_bytes: u32 = 3072;

// Internal composition alias for the consequence-owned drag-and-drop classification.
const DragDropCommandKind = consequences.DragDropCommandKind;
// Internal composition alias for the consequence-owned drag-and-drop command.
const DragDropCommandView = consequences.DragDropCommandView;

/// Supplies one caller value serialized through Kitty OSC 72 framing.
const DragDropEventValue = union(enum) {
    query: struct { client_id: ?u32 },
    move: struct {
        client_id: ?u32,
        cell_x: u16,
        cell_y: u16,
        pixel_x: i32,
        pixel_y: i32,
        operation: u2,
        mimes: []const u8,
        drop: bool,
    },
    leave: struct { client_id: ?u32 },
    data: struct { client_id: ?u32, index: u32, more: bool, bytes: []const u8 },
    failure: struct { client_id: ?u32, index: ?u32, reason: Terminal.DragDropError },
};

// Internal composition alias for the consequence-owned container-request vocabulary.
const ContainerRequestValue = consequences.ContainerRequest;

// Internal composition alias for the consequence-owned media-copy request.
const MediaCopyRequest = consequences.MediaCopyRequest;

// Internal composition alias for the consequence-owned media-copy occurrence.
const MediaCopyOccurrence = consequences.MediaCopyOccurrence;

// Internal composition value for one caller-supplied container-query reply.
const ContainerReplyValue = union(enum) {
    state: enum { normal, iconified },
    position: struct { x: u32, y: u32 },
    screen_cells: struct { rows: u32, cols: u32 },
    icon_title: []const u8,
};

// Owns validated shell-integration identity until replacement or deinit.
const ShellIntegration = properties.ShellIntegration;

// Borrows one child-reported directory and preserves whether its bytes are a URI or path.
const WorkingDirectoryReport = properties.WorkingDirectory;

const TitleStackEffect = properties.TitleStackEffect;

// Converts a slice length after asserting it fits the protocol-owned u32 domain.
fn byteCount(bytes: []const u8) u32 {
    std.debug.assert(bytes.len <= std.math.maxInt(u32));
    return @intCast(bytes.len);
}

// Borrows one parsed OSC 8 hyperlink until the parser dispatch returns.
const HyperlinkSpec = properties.HyperlinkSpec;
const HyperlinkTarget = properties.HyperlinkTarget;

fn ensureRetainedBound(len: u32, max_len: u32) error{ConsequenceLimit}!void {
    if (len > max_len) return error.ConsequenceLimit;
}

fn optionalBytesEqual(current: ?[]const u8, replacement: []const u8) bool {
    return if (current) |bytes| std.mem.eql(u8, bytes, replacement) else false;
}

// Internal composition aliases for borrowed iTerm protocol values.
const ItermShellMark = iterm_control.ShellMark;
const ItermShellIntegration = iterm_control.ShellIntegration;

// Selects one terminal-owned Kitty color-stack operation and its zero-based stack convention.
const KittyColorCommand = union(enum) {
    push: u16,
    pop: u16,
};

// Stores Kitty's ten bounded color slots, sequential depth, and initialized slot extent.
const KittyColorStack = properties.ColorStack;

const key_report_max_bytes = 16;

// Internal composition alias for the consequence-owned DCS classification.
const DcsPayloadKind = consequences.DcsPayloadKind;
// Internal composition alias for the consequence-owned DCS occurrence.
const DcsPayloadOccurrence = consequences.DcsPayloadOccurrence;
// Internal composition alias for the consequence-owned string-control classification.
const StringPayloadKind = consequences.StringPayloadKind;
// Internal composition alias for the consequence-owned string-control occurrence.
const StringPayloadOccurrence = consequences.StringPayloadOccurrence;
// Internal composition alias for the consequence-owned legacy-control classification.
const LegacyControlKind = consequences.LegacyControlKind;
// Internal composition alias for the consequence-owned legacy-control occurrence.
const LegacyControlOccurrence = consequences.LegacyControlOccurrence;

// Borrows one terminal color key and optional replacement value.
const TerminalColorControlCommand = color_control.Command;

// Borrows one complete OSC 66 metadata and text payload for synchronous application.
const TextSizeCommand = struct {
    payload: []const u8,
};

// =============================================================================
// Semantic event vocabulary
// =============================================================================

/// Canonical parser-to-domain event consumed synchronously by terminal state owners.
const SemanticEvent = union(enum) {
    cursor_up: u16,
    cursor_down: u16,
    cursor_forward: u16,
    cursor_back: struct { count: u16, reverse_wrap: bool },
    cursor_next_line: u16,
    cursor_prev_line: u16,
    cursor_horizontal_absolute: u16,
    cursor_vertical_absolute: u16,
    cursor_position: struct { row: u16, col: u16 },
    write_text: []const u8,
    write_codepoint: u21,
    repeat_preceding: u16,
    bell,
    line_feed,
    index,
    next_line,
    reverse_index,
    forward_index,
    back_index,
    carriage_return,
    backspace,
    horizontal_tab,
    horizontal_tab_forward: u16,
    horizontal_tab_back: u16,
    horizontal_tab_set,
    tab_clear_current,
    tab_clear_all,
    cursor_visible: bool,
    cursor_blink: bool,
    cursor_style: CursorStyleCommand,
    cursor_shape: ScreenCursorShape,
    cursor_color: ?Screen.Rgb,
    cursor_text_color: ?Screen.Rgb,
    reverse_screen_mode: bool,
    eight_bit_controls: bool,
    auto_wrap: bool,
    auto_repeat: bool,
    origin_mode: bool,
    insert_mode: bool,
    application_cursor_keys: bool,
    application_keypad: bool,
    column_mode_132: bool,
    allow_column_mode: bool,
    preserve_screen_on_column_mode: bool,
    more_fix: bool,
    ansi_mode_set: ModeParams,
    ansi_mode_reset: ModeParams,
    ansi_mode_query: u16,
    modify_other_keys_set: i8,
    modify_other_keys_query,
    modify_other_keys_disable,
    key_format_change: KeyFormatChange,
    key_format_query: u8,
    pointer_mode: u2,
    reverse_wraparound_mode: bool,
    extended_reverse_wraparound_mode: bool,
    focus_reporting: bool,
    alternate_scroll: bool,
    meta_sends_escape: bool,
    report_key_up: bool,
    bracketed_paste: bool,
    synchronized_output: bool,
    inband_resize_notifications: bool,
    color_preference_notifications: bool,
    paste_events: bool,
    termios_signals: bool,
    mouse_tracking_off,
    mouse_tracking_x10,
    mouse_tracking_normal,
    mouse_tracking_button_event,
    mouse_tracking_any_event,
    mouse_protocol_utf8: bool,
    mouse_protocol_sgr: bool,
    mouse_protocol_urxvt: bool,
    mouse_protocol_sgr_pixel: bool,
    kitty_keyboard_set: struct { flags: u8, mode: u8 },
    kitty_keyboard_query,
    kitty_keyboard_push: u8,
    kitty_keyboard_pop: u16,
    shell_mark: ItermShellMark,
    task_progress: progress_mod.Update,
    program_status: struct { payload: []const u8, term: parser_mod.OscTerminator },
    notification: struct { kind: NotificationKind, command: u16, payload: []const u8 },
    pointer_shape: []const u8,
    text_size: TextSizeCommand,
    container_request: ContainerRequestValue,
    color_preference_query,
    kitty_color_stack: KittyColorCommand,
    sgr_stack_push: ModeParams,
    sgr_stack_pop,
    title_and_icon_set: []const u8,
    title_set: []const u8,
    icon_set: []const u8,
    shell_integration_set: ItermShellIntegration,
    working_directory_report: WorkingDirectoryReport,
    remote_host_report: []const u8,
    clear_buffer,
    iterm_report_cell_size,
    iterm_set_colors: []const u8,
    color_control: TerminalColorControlCommand,
    hyperlink_set: HyperlinkSpec,
    hyperlink_clear,
    clipboard_set: []const u8,
    kitty_clipboard_packet: []const u8,
    file_transfer_packet: struct { protocol: FileTransferProtocol, payload: []const u8 },
    iterm_inline_png: iterm_control.InlinePng,
    drag_drop: ParsedDragDrop,
    dec_mode_query: u16,
    sixel_register_count_query,
    dec_mode_set: ModeParams,
    dec_mode_reset: ModeParams,
    dec_mode_save: ModeParams,
    dec_mode_restore: ModeParams,
    dcs_request_status: []const u8,
    dcs_request_termcap: []const u8,
    dcs_request_resource: []const u8,
    restore_cursor_information: []const u8,
    restore_tab_stops: []const u8,
    restore_cursor_appearance,
    dcs_payload: consequences.DcsInput,
    string_payload: consequences.StringInput,
    device_status_report,
    dec_device_status_report: u16,
    visibility_query,
    cursor_position_report,
    dec_cursor_position_report,
    primary_device_attributes,
    secondary_device_attributes,
    tertiary_device_attributes,
    xtversion,
    xttitlepos,
    xtchecksum: u16,
    rect_checksum_request: struct { request_id: u16, area: RectArea },
    selected_graphic_rendition_report: RectArea,
    screen_extent_report,
    parameters_report: u16,
    size_report: SizeReport,
    title_report,
    title_stack: struct { command: TitleStackCommand, option: u16 },
    xtreportcolors,
    locator_reporting: struct { mode: u16, unit: u16 },
    locator_filter: locator_mod.FilterArea,
    locator_events: ModeParams,
    locator_request: u16,
    media_copy_request: MediaCopyRequest,
    legacy_control: LegacyControlKind,
    sgr: Screen.SgrOperands,
    enter_alt_screen: struct { clear: bool, save_cursor: bool },
    exit_alt_screen: struct { restore_cursor: bool },
    save_cursor,
    save_cursor_or_default_margins,
    restore_cursor,
    insert_lines: u16,
    delete_lines: u16,
    insert_chars: u16,
    delete_chars: u16,
    scroll_up_lines: u16,
    scroll_down_lines: u16,
    scroll_down_from_history: u16,
    set_scroll_region: struct {
        top: u16,
        bottom: ?u16,
    },
    hard_reset,
    soft_reset,
    erase_display_below: bool,
    erase_display_above: bool,
    erase_display_complete: bool,
    erase_display_scrollback: bool,
    erase_display_scroll_complete: bool,
    erase_line: ScreenEraseMode,
    selective_erase_line: ScreenEraseMode,
    erase_chars: u16,
    shift_left_columns: u16,
    shift_right_columns: u16,
    character_protection: ScreenProtection,
    rect_erase: RectArea,
    rect_selective_erase: RectArea,
    rect_fill: struct { area: RectArea, ch: u21 },
    rect_copy: RectCopy,
    rect_attrs_change: struct { area: RectArea, operands: Screen.SgrOperands, reverse: bool },
    insert_columns: u16,
    delete_columns: u16,
    attr_change_extent_rect: bool,
    left_right_margin_mode: bool,
    set_left_right_margins: struct { left: u16, right: ?u16 },
    reset_default_tab_stops,
};

// Narrows terminal-wide semantic routing to the finite mutations owned by Screen.
fn screenAction(event: SemanticEvent) ?Screen.Action {
    return switch (event) {
        .cursor_up => |value| .{ .cursor_up = value },
        .cursor_down => |value| .{ .cursor_down = value },
        .cursor_forward => |value| .{ .cursor_forward = value },
        .cursor_next_line => |value| .{ .cursor_next_line = value },
        .cursor_prev_line => |value| .{ .cursor_prev_line = value },
        .cursor_horizontal_absolute => |value| .{ .cursor_horizontal_absolute = value },
        .cursor_vertical_absolute => |value| .{ .cursor_vertical_absolute = value },
        .cursor_position => |value| .{ .cursor_position = .{ .row = value.row, .col = value.col } },
        .write_text => |value| .{ .write_text = value },
        .write_codepoint => |value| .{ .write_codepoint = value },
        .line_feed => .line_feed,
        .next_line => .next_line,
        .carriage_return => .carriage_return,
        .horizontal_tab => .horizontal_tab,
        .horizontal_tab_forward => |value| .{ .horizontal_tab_forward = value },
        .horizontal_tab_back => |value| .{ .horizontal_tab_back = value },
        .horizontal_tab_set => .horizontal_tab_set,
        .tab_clear_current => .tab_clear_current,
        .tab_clear_all => .tab_clear_all,
        .reset_default_tab_stops => .reset_default_tab_stops,
        .cursor_visible => |value| .{ .cursor_visible = value },
        .cursor_style => |value| .{ .cursor_style = value },
        .cursor_shape => |value| .{ .cursor_shape = value },
        .cursor_color => |value| .{ .cursor_color = value },
        .cursor_text_color => |value| .{ .cursor_text_color = value },
        .auto_wrap => |value| .{ .auto_wrap = value },
        .origin_mode => |value| .{ .origin_mode = value },
        .insert_mode => |value| .{ .insert_mode = value },
        .left_right_margin_mode => |value| .{ .left_right_margin_mode = value },
        .hard_reset => .hard_reset,
        else => null,
    };
}

fn screenSgrOperands(
    values: []const i32,
    separators: parser_mod.CsiSeparatorList,
    omitted: u32,
) Screen.SgrOperands {
    std.debug.assert(values.len <= parser_mod.max_params);
    var colon_after: u32 = 0;
    for (0..values.len) |index| {
        if (separators.isSet(index)) colon_after |= @as(u32, 1) << @intCast(index);
    }
    return .{ .values = values, .colon_after = colon_after, .omitted = omitted };
}

// Selects one terminal-owned cell or caller-supplied pixel size report.
const SizeReport = enum {
    pixel_size_report,
    cell_pixels,
    text_cells,
};

const TitleStackCommand = enum {
    push,
    pop,
};

// =============================================================================
// C0 and single-byte control decoding
// =============================================================================

const C0Action = enum {
    bell,
    line_feed,
    carriage_return,
    backspace,
    horizontal_tab,
};

const C0 = enum(u8) {
    bell = 0x07,
    backspace = 0x08,
    horizontal_tab = 0x09,
    line_feed = 0x0A,
    vertical_tab = 0x0B,
    form_feed = 0x0C,
    carriage_return = 0x0D,
    file_separator = 0x1C,
    group_separator = 0x1D,
    record_separator = 0x1E,
    unit_separator = 0x1F,
    _,
};

// Classifies one byte as its exact C0 code without rejecting unknown values.
fn fromByte(byte: u8) C0 {
    return @fromBackingInt(@intCast(byte));
}

fn c0Action(control: C0) ?C0Action {
    return switch (control) {
        .bell => .bell,
        .line_feed, .vertical_tab, .form_feed => .line_feed,
        .carriage_return => .carriage_return,
        .backspace => .backspace,
        .horizontal_tab => .horizontal_tab,
        else => null,
    };
}

// Converts a C0 code into its terminal mutation, or null when it is ignored.
fn c0Process(control: C0) ?SemanticEvent {
    switch (control) {
        .file_separator => return SemanticEvent{ .legacy_control = .tek_point_plot },
        .group_separator => return SemanticEvent{ .legacy_control = .tek_graph },
        .record_separator => return SemanticEvent{ .legacy_control = .tek_incremental_plot },
        .unit_separator => return SemanticEvent{ .legacy_control = .tek_alpha },
        else => {},
    }
    const mapped = c0Action(control) orelse return null;
    return switch (mapped) {
        .bell => SemanticEvent.bell,
        .line_feed => SemanticEvent.line_feed,
        .carriage_return => SemanticEvent.carriage_return,
        .backspace => SemanticEvent.backspace,
        .horizontal_tab => SemanticEvent.horizontal_tab,
    };
}

// Selects the 7-bit ESC alias for implemented C1 bytes; all other bytes retain C0 handling.
fn controlProcess(control: u8) ?SemanticEvent {
    return switch (control) {
        0x84 => escProcess('D'),
        0x85 => escProcess('E'),
        0x88 => escProcess('H'),
        0x8D => escProcess('M'),
        0x96 => escProcess('V'),
        0x97 => escProcess('W'),
        else => c0Process(fromByte(control)),
    };
}

test "c0 handled controls keep protocol values" {
    try std.testing.expectEqual(@as(u8, 0x07), @backingInt(C0.bell));
    try std.testing.expectEqual(@as(u8, 0x08), @backingInt(C0.backspace));
    try std.testing.expectEqual(@as(u8, 0x09), @backingInt(C0.horizontal_tab));
    try std.testing.expectEqual(@as(u8, 0x0A), @backingInt(C0.line_feed));
    try std.testing.expectEqual(@as(u8, 0x0B), @backingInt(C0.vertical_tab));
    try std.testing.expectEqual(@as(u8, 0x0C), @backingInt(C0.form_feed));
    try std.testing.expectEqual(@as(u8, 0x0D), @backingInt(C0.carriage_return));
}

test "c0 maps line and cursor stream controls" {
    try std.testing.expect(c0Process(.bell).? == .bell);
    try std.testing.expect(c0Process(.line_feed).? == .line_feed);
    try std.testing.expect(c0Process(.vertical_tab).? == .line_feed);
    try std.testing.expect(c0Process(.form_feed).? == .line_feed);
    try std.testing.expect(c0Process(.carriage_return).? == .carriage_return);
    try std.testing.expect(c0Process(.backspace).? == .backspace);
    try std.testing.expect(c0Process(.horizontal_tab).? == .horizontal_tab);
}

test "c0 legacy controls map caller-neutral state" {
    try std.testing.expectEqual(LegacyControlKind.tek_point_plot, c0Process(.file_separator).?.legacy_control);
    try std.testing.expectEqual(LegacyControlKind.tek_graph, c0Process(.group_separator).?.legacy_control);
    try std.testing.expectEqual(LegacyControlKind.tek_incremental_plot, c0Process(.record_separator).?.legacy_control);
    try std.testing.expectEqual(LegacyControlKind.tek_alpha, c0Process(.unit_separator).?.legacy_control);
}

test "c0 ignores unsupported controls" {
    try std.testing.expectEqual(@as(?SemanticEvent, null), c0Process(fromByte(0x00)));
}

// =============================================================================
// CSI decoding
// =============================================================================

// Routes one completed borrowed CSI sequence; unsupported combinations return null.
fn csiProcess(
    final: u8,
    params: []const i32,
    separators: parser_mod.CsiSeparatorList,
    leader_byte: u8,
    is_private: bool,
    intermediates: []const u8,
    omitted: u32,
) ?SemanticEvent {
    // Pinned Kitty dispatch_csi uses one-parameter guards for J/K erasure
    // and L/M line editing. Reject excess operands before either Screen or
    // image placement owners can be mutated.
    if (params.len > 1 and (final == 'J' or final == 'K' or final == 'L' or final == 'M')) return null;
    // ED/EL have scalar operands. Even a trailing empty colon operand
    // must not turn a malformed ordinary or selective erase into a mutation.
    if ((final == 'J' or final == 'K') and !separators.eql(parser_mod.CsiSeparatorList.empty)) return null;
    if (is_private) return decodePrivateCsi(final, params, leader_byte, intermediates);
    if (leader_byte != 0) return decodeCsiLeader(final, params, leader_byte, intermediates);
    if (intermediates.len != 0) {
        if (decodeCsiIntermediate(final, params, separators, intermediates, omitted)) |event| return event;
        // An unsupported intermediate does not turn its final byte into an
        // ordinary CSI operation. DECSTR (CSI ! p) remains its own exact route.
        if (intermediates.len != 1 or intermediates[0] != '!' or final != 'p') return null;
    }
    return decodeCsi(final, params, separators, intermediates, omitted);
}

// Decodes one CSI sequence with intermediates; unsupported forms return null.
fn decodeCsiIntermediate(final: u8, params: []const i32, separators: parser_mod.CsiSeparatorList, intermediates: []const u8, omitted: u32) ?SemanticEvent {
    if (intermediates.len != 1) return null;
    return switch (intermediates[0]) {
        '"' => processQuote(final, params),
        '$' => processDollar(final, params, separators, omitted),
        '*' => processStar(final, params),
        '+' => processPlus(final, params),
        '#' => processHash(final, params),
        '\'' => processTick(final, params),
        ' ' => processSpace(final, params),
        else => null,
    };
}

fn processQuote(final: u8, params: []const i32) ?SemanticEvent {
    if (final == 'q') {
        return switch (paramAtOrDefault0(params, 0)) {
            0, 2 => SemanticEvent{ .character_protection = .none },
            1 => SemanticEvent{ .character_protection = .dec },
            else => null,
        };
    }
    if (final == 'v') return SemanticEvent.screen_extent_report;
    return null;
}

fn processDollar(final: u8, params: []const i32, separators: parser_mod.CsiSeparatorList, omitted: u32) ?SemanticEvent {
    return switch (final) {
        'p' => if (queryParam(params)) |mode| SemanticEvent{ .ansi_mode_query = mode } else null,
        'r' => rectAttrsChange(params, separators, false, omitted),
        't' => rectAttrsChange(params, separators, true, omitted),
        'v' => rectCopy(params),
        'x' => rectFill(params),
        'z' => rectErase(params, false),
        '{' => rectErase(params, true),
        '|' => if (params.len <= 1) switch (paramAtOrDefault0(params, 0)) {
            0, 80 => SemanticEvent{ .container_request = .{ .resize_columns = .columns_80 } },
            132 => SemanticEvent{ .container_request = .{ .resize_columns = .columns_132 } },
            else => null,
        } else null,
        else => null,
    };
}

fn processStar(final: u8, params: []const i32) ?SemanticEvent {
    if (final == 'x') {
        return switch (paramAtOrDefault0(params, 0)) {
            0, 1 => SemanticEvent{ .attr_change_extent_rect = false },
            2 => SemanticEvent{ .attr_change_extent_rect = true },
            else => null,
        };
    }
    if (final == '|') {
        if (params.len != 1 or params[0] <= 0 or params[0] >= 256) return null;
        return SemanticEvent{ .container_request = .{ .resize_rows = @intCast(params[0]) } };
    }
    if (final != 'y') return null;
    // Every page selector resolves to the active page and preserves the
    // requested rectangle, including zero/omitted (selected single-page
    // profile rather than original DEC all-pages behavior).
    const area = rectArea(params, 2, .zero_or_omitted) orelse return null;
    return SemanticEvent{ .rect_checksum_request = .{
        .request_id = paramAtOrDefault0(params, 0),
        .area = area,
    } };
}

fn scrollCount(params: []const i32) ?u16 {
    // Pinned Kitty's S/T and +T each admit one nonnegative operand.
    // Missing means one; explicit zero is a no-op, not a default.
    if (params.len > 1) return null;
    if (params.len == 0) return 1;
    if (params[0] <= 0) return null;
    return paramAtOrDefault0(params, 0);
}

fn processPlus(final: u8, params: []const i32) ?SemanticEvent {
    if (final != 'T') return null;
    return .{ .scroll_down_from_history = scrollCount(params) orelse return null };
}

fn processHash(final: u8, params: []const i32) ?SemanticEvent {
    return switch (final) {
        'p', '{' => SemanticEvent{ .sgr_stack_push = collectParams(params) },
        'q', '}' => SemanticEvent.sgr_stack_pop,
        'P' => SemanticEvent{ .kitty_color_stack = .{ .push = queryParam(params) orelse return null } },
        'Q' => SemanticEvent{ .kitty_color_stack = .{ .pop = queryParam(params) orelse return null } },
        'S' => SemanticEvent.xttitlepos,
        'y' => SemanticEvent{ .xtchecksum = paramAtOrDefault0(params, 0) },
        'R' => SemanticEvent.xtreportcolors,
        '|' => if (rectArea(params, 0, .omitted_only)) |area|
            SemanticEvent{ .selected_graphic_rendition_report = area }
        else
            null,
        else => null,
    };
}

fn processTick(final: u8, params: []const i32) ?SemanticEvent {
    return switch (final) {
        'w' => if (locatorFilterArea(params)) |area| SemanticEvent{ .locator_filter = area } else null,
        '}' => SemanticEvent{ .insert_columns = paramAtOrDefault1(params, 0) },
        'z' => SemanticEvent{ .locator_reporting = .{
            .mode = paramAtOrDefault0(params, 0),
            .unit = paramAtOrDefault0(params, 1),
        } },
        '{' => SemanticEvent{ .locator_events = collectParams(params) },
        '|' => if (queryParam(params)) |param|
            if (param <= 1) SemanticEvent{ .locator_request = param } else null
        else
            null,
        '~' => SemanticEvent{ .delete_columns = paramAtOrDefault1(params, 0) },
        else => null,
    };
}

fn processSpace(final: u8, params: []const i32) ?SemanticEvent {
    return switch (final) {
        // Pinned Kitty admits one DECSCUSR operand, independently of the
        // unsupported multi-cursor leader and other space intermediates.
        'q' => if (params.len <= 1) SemanticEvent{
            .cursor_style = cursorStyle(paramAtOrDefault0(params, 0)) orelse return null,
        } else null,
        '@' => SemanticEvent{ .shift_left_columns = paramAtOrDefault1(params, 0) },
        'A' => SemanticEvent{ .shift_right_columns = paramAtOrDefault1(params, 0) },
        else => null,
    };
}

fn rectAttrsChange(params: []const i32, separators: parser_mod.CsiSeparatorList, reverse: bool, omitted: u32) ?SemanticEvent {
    // Bare DECCARA defaults to SGR reset; supplied coordinates without
    // an SGR selector do not change rendition. DECRARA has no omitted selector.
    if (params.len < 5 and (reverse or params.len != 0)) return null;
    const area = (if (reverse) rectArea(params, 0, .zero_or_omitted) else rectArea(params, 0, .deccara)) orelse return null;
    const start = @min(params.len, 4);
    for (0..start) |i| if (separators.isSet(i)) return null;
    const sgr = screenSgrOperands(params, separators, omitted);
    const operands: Screen.SgrOperands = .{
        .values = params[start..],
        .colon_after = sgr.colon_after >> @as(u5, @intCast(start)),
        .omitted = sgr.omitted >> @as(u5, @intCast(start)),
    };
    // Reverse selectors are not SGR subparameter groups.
    if (reverse and operands.colon_after != 0) return null;
    return .{ .rect_attrs_change = .{
        .area = area,
        .operands = operands,
        .reverse = reverse,
    } };
}

fn rectCopy(params: []const i32) ?SemanticEvent {
    const area = rectArea(params, 0, .omitted_only) orelse return null;
    return .{ .rect_copy = .{
        .area = area,
        .source_page = paramAtOrDefault1(params, 4),
        .dest_top = paramAtOrDefault1(params, 5) - 1,
        .dest_left = paramAtOrDefault1(params, 6) - 1,
        .dest_page = paramAtOrDefault1(params, 7),
    } };
}

fn rectFill(params: []const i32) ?SemanticEvent {
    const ch = paramAtOrDefault0(params, 0);
    if (!isValidRectFillChar(ch)) return null;
    const area = rectArea(params, 1, .omitted_only) orelse return null;
    return .{ .rect_fill = .{ .area = area, .ch = ch } };
}

fn rectErase(params: []const i32, selective: bool) ?SemanticEvent {
    const area = rectArea(params, 0, .omitted_only) orelse return null;
    return if (selective)
        SemanticEvent{ .rect_selective_erase = area }
    else
        SemanticEvent{ .rect_erase = area };
}

// Decodes one leader-qualified CSI sequence; unsupported forms return null.
fn decodeCsiLeader(final: u8, params: []const i32, leader: u8, intermediates: []const u8) ?SemanticEvent {
    // None of the supported leader-qualified controls admits an intermediate.
    // A stray byte must not enable keyboard modes or generate a false reply.
    if (intermediates.len != 0) return null;
    return switch (leader) {
        '>' => switch (final) {
            'c' => if (zeroQuery(params)) SemanticEvent.secondary_device_attributes else null,
            'f' => keyFormatChange(params),
            // Frozen Kitty rejects extra XTVERSION parameters before the
            // report owner; share the same bounded zero-query grammar as DA.
            'q' => if (zeroQuery(params)) SemanticEvent.xtversion else null,
            'm' => if (paramAtOrDefault0(params, 0) == 4)
                SemanticEvent{ .modify_other_keys_set = std.math.cast(
                    i8,
                    @max(if (params.len >= 2) params[1] else 0, 0),
                ) orelse return null }
            else
                null,
            'n' => if (paramAtOrDefault0(params, 0) == 4) SemanticEvent.modify_other_keys_disable else null,
            'p' => pointerMode(params),
            'u' => if (params.len <= 1 and (params.len == 0 or params[0] >= 0))
                SemanticEvent{ .kitty_keyboard_push = keyboardFlags(params) }
            else
                null,
            else => null,
        },
        '=' => switch (final) {
            'c' => if (zeroQuery(params)) SemanticEvent.tertiary_device_attributes else null,
            'u' => decodeKittyKeyboardSet(params),
            else => null,
        },
        '<' => switch (final) {
            'u' => if (params.len <= 1 and (params.len == 0 or params[0] >= 0))
                SemanticEvent{ .kitty_keyboard_pop = if (params.len == 0) 1 else paramAtOrDefault0(params, 0) }
            else
                null,
            else => null,
        },
        else => null,
    };
}

fn decodeKittyKeyboardSet(params: []const i32) ?SemanticEvent {
    if (params.len > 2 or (params.len != 0 and params[0] < 0)) return null;
    const raw_mode = if (params.len >= 2) params[1] else 1;
    if (raw_mode < 1 or raw_mode > 3) return null;
    return SemanticEvent{ .kitty_keyboard_set = .{
        .flags = keyboardFlags(params),
        .mode = @intCast(raw_mode),
    } };
}

fn keyboardFlags(params: []const i32) u8 {
    const raw: u32 = @intCast(@max(if (params.len != 0) params[0] else 0, 0));
    return @intCast(raw & modes_mod.kitty_keyboard_flag_mask);
}

fn keyFormatChange(params: []const i32) SemanticEvent {
    if (params.len == 0) return SemanticEvent{ .key_format_change = .{ .resource = null, .value = null } };
    const resource = keyFormatParamAtOrDefault0(params, 0);
    if (params.len == 1) return SemanticEvent{ .key_format_change = .{ .resource = resource, .value = null } };
    return SemanticEvent{ .key_format_change = .{ .resource = resource, .value = paramAtOrDefault0(params, 1) } };
}

fn pointerMode(params: []const i32) SemanticEvent {
    const value = if (params.len == 0) 1 else paramAtOrDefault0(params, 0);
    return SemanticEvent{ .pointer_mode = @intCast(@min(value, 3)) };
}

// Stores one parser-bounded parameter list as clamped u16 values.
const ModeParams = struct {
    params: [parser_mod.max_params]u16,
    param_count: u8,
};

fn sgrSelection(params: ModeParams) u16 {
    if (params.param_count == 0) return sgr_stack_default_selection;
    var selection: u16 = 0;
    for (params.params[0..params.param_count]) |param| {
        const bit: ?u4 = switch (param) {
            1 => 0,
            2 => 1,
            3 => 2,
            4 => 3,
            5 => 4,
            7 => 5,
            8 => 6,
            9 => 7,
            21 => 8,
            30 => 9,
            31 => 10,
            // Originating Mintty independently selects the script bits.
            73 => 11,
            74 => 12,
            else => null,
        };
        if (bit) |value| selection |= @as(u16, 1) << value;
    }
    return selection;
}

fn restoreSelectedSgr(current: *ScreenCellAttrs, entry: SgrStackEntry) void {
    if (entry.selection & (1 << 0) != 0) {
        current.bold = entry.attrs.bold;
        // Mintty's intensity selector 1 saves both bold and shadow.
        current.shadow = entry.attrs.shadow;
    }
    if (entry.selection & (1 << 1) != 0) current.dim = entry.attrs.dim;
    if (entry.selection & (1 << 2) != 0) current.italic = entry.attrs.italic;
    if (entry.selection & (1 << 3) != 0) {
        current.underline = entry.attrs.underline;
        current.underline_style = entry.attrs.underline_style;
    } else if (entry.selection & (1 << 8) != 0) {
        if (!entry.attrs.underline) {
            current.underline = false;
            current.underline_style = .straight;
        } else if (entry.attrs.underline_style == .double) {
            current.underline = true;
            current.underline_style = .double;
        }
    }
    if (entry.selection & (1 << 4) != 0) {
        current.blink = entry.attrs.blink;
        current.blink_fast = entry.attrs.blink_fast;
    }
    if (entry.selection & (1 << 5) != 0) current.reverse = entry.attrs.reverse;
    if (entry.selection & (1 << 6) != 0) current.invisible = entry.attrs.invisible;
    if (entry.selection & (1 << 7) != 0) current.strikethrough = entry.attrs.strikethrough;
    if (entry.selection & (1 << 9) != 0) current.fg = entry.attrs.fg;
    if (entry.selection & (1 << 10) != 0) current.bg = entry.attrs.bg;
    // The whole-rendition save includes enclosure. Do not invent
    // new explicit xterm subset selectors for this standard attribute.
    if (entry.selection & (1 << 13) != 0) current.enclosure = entry.attrs.enclosure;
    const script_mask: u2 = @truncate(entry.selection >> 11);
    current.baseline = @fromBackingInt((@backingInt(current.baseline) & ~script_mask) | (@backingInt(entry.attrs.baseline) & script_mask));
}

fn paramCount32(items: []const i32) u32 {
    std.debug.assert(items.len <= std.math.maxInt(u32));
    return @intCast(items.len);
}

// Projects positive one-based parameters into optional zero-based rectangle edges.
fn locatorFilterArea(params: []const i32) ?locator_mod.FilterArea {
    if (params.len > 4) return null;
    return .{
        .top = if (params.len >= 1 and params[0] > 0) @intCast(params[0] - 1) else null,
        .left = if (params.len >= 2 and params[1] > 0) @intCast(params[1] - 1) else null,
        .bottom = if (params.len >= 3 and params[2] > 0) @intCast(params[2] - 1) else null,
        .right = if (params.len >= 4 and params[3] > 0) @intCast(params[3] - 1) else null,
    };
}

// Projects a parameter suffix into an ordered zero-based rectangle with open lower defaults.
fn rectArea(params: []const i32, start_idx: u8, comptime edge_defaults: enum { omitted_only, zero_or_omitted, deccara }) ?RectArea {
    const start = @as(u32, start_idx);
    const param_len = paramCount32(params);
    const area: RectArea = .{
        .top = if (param_len > start) paramOrDefault1(params[@intCast(start)]) - 1 else 0,
        .left = if (param_len > start + 1) paramOrDefault1(params[@intCast(start + 1)]) - 1 else 0,
        .bottom = if (param_len > start + 2 and
            (edge_defaults == .omitted_only or params[@intCast(start + 2)] != 0))
            paramOrDefault1(params[@intCast(start + 2)]) - 1
        else
            null,
        .right = if (param_len > start + 3 and
            (edge_defaults == .omitted_only or params[@intCast(start + 3)] != 0))
            paramOrDefault1(params[@intCast(start + 3)]) - 1
        else
            null,
    };
    if (area.bottom) |bottom| if (area.top > bottom) return null;
    // Extended DECCARA can select a multi-row stream whose end
    // column precedes its start. Its extent owner decides that case.
    if (edge_defaults != .deccara) if (area.right) |right| if (area.left > right) return null;
    return area;
}

// Accepts the ECMA-48 graphic ranges permitted by DECFRA.
fn isValidRectFillChar(ch: u16) bool {
    return (ch >= 32 and ch <= 126) or (ch >= 160 and ch <= 255);
}

// Returns one for absent or nonpositive parameters and clamps positive values to u16.
fn paramAtOrDefault1(params: []const i32, idx: u8) u16 {
    return if (paramCount32(params) > idx) paramOrDefault1(params[idx]) else 1;
}

// Returns zero for absent or nonpositive parameters and clamps positive values to u16.
fn paramAtOrDefault0(params: []const i32, idx: u8) u16 {
    return if (paramCount32(params) > idx) paramOrDefault0(params[idx]) else 0;
}

// Returns an absent-zero key-format parameter clamped to u8.
fn keyFormatParamAtOrDefault0(params: []const i32, idx: u8) u8 {
    return @intCast(@min(paramAtOrDefault0(params, idx), std.math.maxInt(u8)));
}

// Maps a numeric erase parameter to the terminal erase domain.
fn eraseMode(v: i32) ?ScreenEraseMode {
    return switch (v) {
        0 => .cursor_to_end,
        1 => .start_to_cursor,
        2 => .all,
        3 => .scrollback,
        else => null,
    };
}

fn lineEraseMode(v: i32) ?ScreenEraseMode {
    const mode = eraseMode(v) orelse return null;
    return if (mode == .scrollback) null else mode;
}

// Maps DECSCUSR parameters to an explicit cursor-style command.
fn cursorStyle(param: u16) ?CursorStyleCommand {
    return switch (param) {
        0 => .restore_default,
        1 => .{ .program_override = .{ .shape = .block, .blink = true } },
        2 => .{ .program_override = .{ .shape = .block, .blink = false } },
        3 => .{ .program_override = .{ .shape = .underline, .blink = true } },
        4 => .{ .program_override = .{ .shape = .underline, .blink = false } },
        5 => .{ .program_override = .{ .shape = .bar, .blink = true } },
        6 => .{ .program_override = .{ .shape = .bar, .blink = false } },
        else => null,
    };
}

// Copies parser-bounded mode parameters into clamped u16 storage.
fn collectParams(params: []const i32) ModeParams {
    var out = @as([parser_mod.max_params]u16, @splat(0));
    const n = @min(paramCount32(params), parser_mod.max_params);
    var idx: u8 = 0;
    while (idx < n) : (idx += 1) out[@intCast(idx)] = paramOrDefault0(params[@intCast(idx)]);
    return .{ .params = out, .param_count = @intCast(n) };
}

fn paramOrDefault1(v: i32) u16 {
    if (v <= 0) return 1;
    if (v > std.math.maxInt(u16)) return std.math.maxInt(u16);
    return @intCast(v);
}

fn paramOrDefault0(v: i32) u16 {
    if (v <= 0) return 0;
    if (v > std.math.maxInt(u16)) return std.math.maxInt(u16);
    return @intCast(v);
}

const CursorCoordinates = struct { row: u16, col: u16 };

fn csiCursorCoordinates(params: []const i32) ?CursorCoordinates {
    // Frozen Kitty admits at most two CUP/HVP operands. This decoder is
    // shared by the direct stream path and generic semantic routing.
    if (params.len > 2) return null;
    return .{
        .row = paramAtOrDefault1(params, 0) - 1,
        .col = paramAtOrDefault1(params, 1) - 1,
    };
}

// Decodes one ordinary CSI sequence; unsupported forms return null.
fn decodeCsi(
    final: u8,
    params: []const i32,
    separators: parser_mod.CsiSeparatorList,
    intermediates: []const u8,
    omitted: u32,
) ?SemanticEvent {
    // Frozen Kitty's one-parameter cursor, repeat, tab and cell-edit
    // controls reject extras before mutation. #P and SP @ remain separate;
    // TBC selects the DEC/xterm 0/current and 3/all subset only.
    if (params.len > 1) switch (final) {
        '@', 'A', 'B', 'C', 'D', 'E', 'F', 'G', 'I', 'P', 'X', 'Z', '`', 'a', 'b', 'd', 'e', 'g' => return null,
        else => {},
    };
    switch (final) {
        '@' => return SemanticEvent{ .insert_chars = paramAtOrDefault1(params, 0) },
        'A' => return SemanticEvent{ .cursor_up = paramAtOrDefault1(params, 0) },
        'B', 'e' => return SemanticEvent{ .cursor_down = paramAtOrDefault1(params, 0) },
        'C', 'a' => return SemanticEvent{ .cursor_forward = paramAtOrDefault1(params, 0) },
        'b' => return SemanticEvent{ .repeat_preceding = paramAtOrDefault1(params, 0) },
        'D' => return SemanticEvent{ .cursor_back = .{ .count = paramAtOrDefault1(params, 0), .reverse_wrap = true } },
        'j' => return SemanticEvent{ .cursor_back = .{ .count = paramAtOrDefault1(params, 0), .reverse_wrap = false } },
        'k' => return SemanticEvent{ .cursor_up = paramAtOrDefault1(params, 0) },
        'E' => return SemanticEvent{ .cursor_next_line = paramAtOrDefault1(params, 0) },
        'F' => return SemanticEvent{ .cursor_prev_line = paramAtOrDefault1(params, 0) },
        'G', '`' => return SemanticEvent{ .cursor_horizontal_absolute = paramAtOrDefault1(params, 0) - 1 },
        'd' => return SemanticEvent{ .cursor_vertical_absolute = paramAtOrDefault1(params, 0) - 1 },
        'I' => return SemanticEvent{ .horizontal_tab_forward = paramAtOrDefault1(params, 0) },
        'g' => {
            if (!separators.eql(parser_mod.CsiSeparatorList.empty)) return null;
            return switch (paramAtOrDefault0(params, 0)) {
                0 => .tab_clear_current,
                3 => .tab_clear_all,
                else => null,
            };
        },
        'Z' => return SemanticEvent{ .horizontal_tab_back = paramAtOrDefault1(params, 0) },
        'L' => return SemanticEvent{ .insert_lines = paramAtOrDefault1(params, 0) },
        'M' => return SemanticEvent{ .delete_lines = paramAtOrDefault1(params, 0) },
        'P' => return SemanticEvent{ .delete_chars = paramAtOrDefault1(params, 0) },
        'S' => return SemanticEvent{ .scroll_up_lines = scrollCount(params) orelse return null },
        'T' => return SemanticEvent{ .scroll_down_lines = scrollCount(params) orelse return null },
        '^' => {
            // Xterm CASE_SD defaults zero to one; CASE_TRACK_MOUSE ('T')
            // has a different zero boundary. Preserve the selected Kitty
            // count policy for S/T/+T and share the existing scroll owner.
            if (params.len > 1 or !separators.eql(parser_mod.CsiSeparatorList.empty)) return null;
            return .{ .scroll_down_lines = paramAtOrDefault1(params, 0) };
        },
        'h' => return SemanticEvent{ .ansi_mode_set = collectParams(params) },
        'l' => return SemanticEvent{ .ansi_mode_reset = collectParams(params) },
        'm' => return SemanticEvent{ .sgr = screenSgrOperands(params, separators, omitted) },
        's' => if (params.len == 0)
            return SemanticEvent.save_cursor_or_default_margins
        else
            return SemanticEvent{ .set_left_right_margins = .{
                .left = paramAtOrDefault1(params, 0) - 1,
                .right = if (params.len >= 2 and params[1] > 0)
                    paramAtOrDefault1(params, 1) - 1
                else
                    null,
            } },
        'u' => return SemanticEvent.restore_cursor,
        'H', 'f' => {
            const pos = csiCursorCoordinates(params) orelse return null;
            return SemanticEvent{ .cursor_position = .{ .row = pos.row, .col = pos.col } };
        },
        'r' => {
            // Kitty DECSTBM is a two-operand control. Private mode
            // restoration and $r rendition retain their own grammar.
            if (params.len > 2) return null;
            return SemanticEvent{ .set_scroll_region = .{
                .top = paramAtOrDefault1(params, 0) - 1,
                .bottom = if (params.len >= 2 and params[1] > 0) paramAtOrDefault1(params, 1) - 1 else null,
            } };
        },
        'J' => return if (params.len == 1 and params[0] == 22)
            SemanticEvent{ .erase_display_scroll_complete = false }
        else
            decodeEraseDisplay(eraseMode(paramAtOrDefault0(params, 0)) orelse return null, false),
        'K' => return SemanticEvent{
            .erase_line = lineEraseMode(paramAtOrDefault0(params, 0)) orelse return null,
        },
        'X' => return SemanticEvent{ .erase_chars = paramAtOrDefault1(params, 0) },
        'i' => {
            if (intermediates.len != 0) return null;
            return SemanticEvent{ .media_copy_request = .{
                .private = false,
                .parameter = queryParam(params) orelse return null,
            } };
        },
        'x' => {
            if (intermediates.len != 0) return null;
            const kind = queryParam(params) orelse return null;
            return SemanticEvent{ .parameters_report = kind };
        },
        't' => {
            if (intermediates.len != 0 or params.len == 0) return null;
            if (params[0] == 22 or params[0] == 23) {
                if (params.len > 3 or (params.len == 3 and params[2] != 0)) return null;
                if (params.len >= 2 and params[1] < 0) return null;
                const command: TitleStackCommand = if (params[0] == 22) .push else .pop;
                return SemanticEvent{ .title_stack = .{
                    .command = command,
                    .option = paramAtOrDefault0(params, 1),
                } };
            }
            if (decodeContainerRequest(params)) |request| return .{ .container_request = request };
            if (params.len > 2) return null;
            if (params.len == 2 and params[1] < 0) return null;
            return switch (params[0]) {
                14 => SemanticEvent{ .size_report = .pixel_size_report },
                16 => SemanticEvent{ .size_report = .cell_pixels },
                18 => SemanticEvent{ .size_report = .text_cells },
                21 => if (params.len == 1) SemanticEvent.title_report else null,
                else => null,
            };
        },
        'n' => {
            if (intermediates.len != 0) return null;
            return switch (queryParam(params) orelse return null) {
                5 => SemanticEvent.device_status_report,
                6 => SemanticEvent.cursor_position_report,
                else => null,
            };
        },
        'c' => {
            if (intermediates.len != 0 or !zeroQuery(params)) return null;
            return SemanticEvent.primary_device_attributes;
        },
        'p' => {
            if (params.len == 0 and intermediates.len == 1 and intermediates[0] == '!') {
                return SemanticEvent.soft_reset;
            }
            return null;
        },
        else => return null,
    }
}

// Decodes only caller-directed xterm container operations with complete nonnegative arguments.
fn decodeContainerRequest(params: []const i32) ?ContainerRequestValue {
    if (params.len == 0) return null;
    return switch (params[0]) {
        1 => if (params.len == 1) .deiconify else null,
        2 => if (params.len == 1) .iconify else null,
        3 => blk: {
            if (params.len > 3) break :blk null;
            const x = if (params.len > 1) nonnegativeParam(params[1]) orelse break :blk null else 0;
            const y = if (params.len > 2) nonnegativeParam(params[2]) orelse break :blk null else 0;
            break :blk .{ .move = .{ .x = x, .y = y } };
        },
        4 => if (params.len == 3) .{ .resize_pixels = .{
            .height = nonnegativeParam(params[1]) orelse return null,
            .width = nonnegativeParam(params[2]) orelse return null,
        } } else null,
        5 => if (params.len == 1) .raise else null,
        6 => if (params.len == 1) .lower else null,
        8 => if (params.len == 3) .{ .resize_cells = .{
            .rows = nonnegativeParam(params[1]) orelse return null,
            .cols = nonnegativeParam(params[2]) orelse return null,
        } } else null,
        11 => if (params.len == 1) .report_state else null,
        13 => if (params.len == 1) .report_position else null,
        19 => if (params.len == 1) .report_screen_cells else null,
        20 => if (params.len == 1) .report_icon_title else null,
        else => null,
    };
}

fn nonnegativeParam(param: i32) ?u32 {
    if (param < 0) return null;
    return @intCast(param);
}

fn decodeEraseDisplay(mode: ScreenEraseMode, protected: bool) SemanticEvent {
    return switch (mode) {
        .cursor_to_end => SemanticEvent{ .erase_display_below = protected },
        .start_to_cursor => SemanticEvent{ .erase_display_above = protected },
        .all => SemanticEvent{ .erase_display_complete = protected },
        .scrollback => SemanticEvent{ .erase_display_scrollback = protected },
    };
}

// Decodes one private CSI sequence; unsupported forms return null.
fn decodePrivateCsi(final: u8, params: []const i32, leader: u8, intermediates: []const u8) ?SemanticEvent {
    if (leader != '?') return null;
    if (directQuery(final, params, intermediates)) |event| return event;
    if (saveRestore(final, params, intermediates)) |event| return event;
    if (params.len == 0) return null;
    if (modeReport(final, params, intermediates)) |event| return event;
    if (report(final, params, intermediates)) |event| return event;
    if (intermediates.len != 0) return null;
    if (final == 'h') return SemanticEvent{ .dec_mode_set = collectParams(params) };
    if (final == 'l') return SemanticEvent{ .dec_mode_reset = collectParams(params) };
    return null;
}

fn directQuery(final: u8, params: []const i32, intermediates: []const u8) ?SemanticEvent {
    if (intermediates.len != 0) return null;
    switch (final) {
        'u' => return SemanticEvent.kitty_keyboard_query,
        'g' => return SemanticEvent{ .key_format_query = keyFormatParamAtOrDefault0(params, 0) },
        'J' => return decodePrivateEraseDisplay(
            eraseMode(paramAtOrDefault0(params, 0)) orelse return null,
            true,
        ),
        'K' => return SemanticEvent{
            .selective_erase_line = lineEraseMode(paramAtOrDefault0(params, 0)) orelse return null,
        },
        'W' => if (params.len == 1 and params[0] == 5) return SemanticEvent.reset_default_tab_stops,
        // xterm-origin XTSMGRAPHICS requires exactly three operands; only
        // read/current and read/maximum of our 256-register Sixel palette
        // can be answered without inventing host geometry or mutable policy.
        'S' => if (params.len == 3 and params[0] == 1 and (params[1] == 1 or params[1] == 4))
            return SemanticEvent.sixel_register_count_query,
        else => {},
    }
    return null;
}

fn decodePrivateEraseDisplay(mode: ScreenEraseMode, protected: bool) SemanticEvent {
    return switch (mode) {
        .cursor_to_end => SemanticEvent{ .erase_display_below = protected },
        .start_to_cursor => SemanticEvent{ .erase_display_above = protected },
        .all => SemanticEvent{ .erase_display_complete = protected },
        .scrollback => SemanticEvent{ .erase_display_scrollback = protected },
    };
}

fn modeReport(final: u8, params: []const i32, intermediates: []const u8) ?SemanticEvent {
    // Accepted protocol_specs.yml collision: CSI ?4m is xterm XTQMODKEYS,
    // not old DEC printer superscript. The selected scope names one Pp
    // resource; never reinterpret trailing operands as query or rendition.
    if (final == 'm' and intermediates.len == 0 and params.len == 1 and params[0] == 4) return SemanticEvent.modify_other_keys_query;
    if (final == 'p' and intermediates.len == 1 and intermediates[0] == '$') {
        const mode = queryParam(params) orelse return null;
        return SemanticEvent{ .dec_mode_query = mode };
    }
    return null;
}

fn saveRestore(final: u8, params: []const i32, intermediates: []const u8) ?SemanticEvent {
    if (intermediates.len != 0) return null;
    return switch (final) {
        's' => SemanticEvent{ .dec_mode_save = collectParams(params) },
        'r' => SemanticEvent{ .dec_mode_restore = collectParams(params) },
        else => null,
    };
}

fn report(final: u8, params: []const i32, intermediates: []const u8) ?SemanticEvent {
    if (intermediates.len != 0) return null;
    const param = queryParam(params) orelse return null;
    return switch (final) {
        'i' => SemanticEvent{ .media_copy_request = .{ .private = true, .parameter = param } },
        'n' => switch (param) {
            5 => SemanticEvent.device_status_report,
            6 => SemanticEvent.dec_cursor_position_report,
            55, 56 => |status| SemanticEvent{ .dec_device_status_report = status },
            996 => SemanticEvent.color_preference_query,
            998 => SemanticEvent.visibility_query,
            else => null,
        },
        else => null,
    };
}

// Returns one default-zero scalar and rejects trailing query parameters.
fn queryParam(params: []const i32) ?u16 {
    if (params.len > 1) return null;
    return paramAtOrDefault0(params, 0);
}

fn zeroQuery(params: []const i32) bool {
    return (queryParam(params) orelse return false) == 0;
}

// =============================================================================
// DCS and ESC decoding
// =============================================================================

const DcsEvent = @FieldType(parser_mod.Event, "dcs");

// The legacy synchronized-update dialect reserves its entire payload.
// Use the same header recognition for capture policy and completed dispatch.
fn synchronizedDcsMode(final: u8, params: []const i32, intermediates: []const u8) ?bool {
    if (final != 's' or !std.mem.eql(u8, intermediates, "=") or params.len != 1) return null;
    return switch (params[0]) {
        1 => true,
        2 => false,
        else => null,
    };
}

// Decodes one completed borrowed DCS payload; unsupported commands return null.
fn dcsProcess(dcs: DcsEvent) ?SemanticEvent {
    if (synchronizedDcsMode(dcs.final, dcs.params[0..dcs.param_count], dcs.intermediates[0..dcs.intermediates_len])) |enabled|
        return .{ .synchronized_output = enabled };
    if (dcs.intermediates_len == 1 and dcs.intermediates[0] == '$' and dcs.final == 'q')
        return SemanticEvent{ .dcs_request_status = dcs.payload };
    if (dcs.intermediates_len == 1 and dcs.intermediates[0] == '+' and dcs.final == 'q')
        return SemanticEvent{ .dcs_request_termcap = dcs.payload };
    if (dcs.intermediates_len == 1 and dcs.intermediates[0] == '+' and dcs.final == 'Q')
        return SemanticEvent{ .dcs_request_resource = dcs.payload };
    if (dcs.intermediates_len == 1 and dcs.intermediates[0] == '+' and dcs.final == 'p')
        return SemanticEvent{ .dcs_payload = .{ .kind = .xtsettcap, .payload = dcs.payload } };
    if (dcs.intermediates_len == 1 and dcs.intermediates[0] == '$' and dcs.final == 't') {
        if (dcs.param_count != 1) return null;
        return switch (dcs.params[0]) {
            1 => SemanticEvent{ .restore_cursor_information = dcs.payload },
            2 => SemanticEvent{ .restore_tab_stops = dcs.payload },
            else => null,
        };
    }
    if (dcs.final == '|') return SemanticEvent{ .dcs_payload = .{ .kind = .decudk, .payload = dcs.body } };
    if (dcs.intermediates_len == 1 and dcs.intermediates[0] == '!' and dcs.final == 'u')
        return SemanticEvent{ .dcs_payload = .{ .kind = .decaupss, .payload = dcs.body } };
    if (dcs.intermediates_len == 0) {
        if (dcs.final == 'p' and dcs.param_count == 1) {
            const kind: DcsPayloadKind = switch (dcs.params[0]) {
                1000 => .iterm_tmux_hook,
                2000 => .iterm_ssh_hook,
                else => return null,
            };
            return SemanticEvent{ .dcs_payload = .{ .kind = kind, .payload = dcs.payload } };
        }
        if (dcs.final == 't' and dcs.param_count == 0 and std.mem.startsWith(u8, dcs.payload, "tmux;"))
            return SemanticEvent{ .dcs_payload = .{ .kind = .iterm_tmux_wrap, .payload = dcs.payload[5..] } };
    }
    if (dcs.intermediates_len == 0 and dcs.param_count == 0 and dcs.final == '@' and
        std.mem.startsWith(u8, dcs.payload, "kitty-"))
    {
        if (std.mem.startsWith(u8, dcs.payload, "kitty-restore-cursor-appearance|"))
            return .restore_cursor_appearance;
        if (kittyDcsPayload(dcs.payload)) |payload|
            return SemanticEvent{ .dcs_payload = payload };
    }
    return null;
}

// Classifies Kitty's caller-directed DCS prefixes and borrows exactly the bytes
// delivered to its handler, including the remote-command opening brace.
fn kittyDcsPayload(payload: []const u8) ?consequences.DcsInput {
    const commands = [_]struct { prefix: []const u8, kind: DcsPayloadKind, include_last: bool = false }{
        .{ .prefix = "kitty-cmd{", .kind = .kitty_remote_command, .include_last = true },
        .{ .prefix = "kitty-overlay-ready|", .kind = .kitty_overlay_ready },
        .{ .prefix = "kitty-kitten-result|", .kind = .kitty_result },
        .{ .prefix = "kitty-print|", .kind = .kitty_print },
        .{ .prefix = "kitty-echo|", .kind = .kitty_echo },
        .{ .prefix = "kitty-ssh|", .kind = .kitty_ssh },
        .{ .prefix = "kitty-ask|", .kind = .kitty_askpass },
        .{ .prefix = "kitty-clone|", .kind = .kitty_clone },
        .{ .prefix = "kitty-edit|", .kind = .kitty_edit },
    };
    for (commands) |command| {
        if (!std.mem.startsWith(u8, payload, command.prefix)) continue;
        const start = command.prefix.len - @as(usize, if (command.include_last) 1 else 0);
        return .{ .kind = command.kind, .payload = payload[start..] };
    }
    return null;
}

const TestIntermediate = enum {
    dollar,
    plus,
    bang,
};

fn dcsEvent(
    body: []const u8,
    payload: []const u8,
    final: u8,
    params: []const i32,
    param_count: u8,
    intermediate: ?TestIntermediate,
) DcsEvent {
    const intermediates: []const u8 = if (intermediate) |value|
        switch (value) {
            .dollar => "$",
            .plus => "+",
            .bang => "!",
        }
    else
        "";
    return .{
        .body = body,
        .payload = payload,
        .final = final,
        .params = params,
        .param_count = param_count,
        .intermediates = intermediates,
        .intermediates_len = @intCast(intermediates.len),
    };
}

test "dcs request payloads map to semantic events" {
    const empty = @as([24]i32, @splat(0));
    const status = dcsProcess(dcsEvent("$q q", " q", 'q', empty[0..], 0, .dollar)).?;
    try std.testing.expectEqualStrings(" q", status.dcs_request_status);

    const termcap = dcsProcess(dcsEvent("+q436F", "436F", 'q', empty[0..], 0, .plus)).?;
    try std.testing.expectEqualStrings("436F", termcap.dcs_request_termcap);

    const resource = dcsProcess(dcsEvent(
        "+Q6E616D65",
        "6E616D65",
        'Q',
        empty[0..],
        0,
        .plus,
    )).?;
    try std.testing.expectEqualStrings("6E616D65", resource.dcs_request_resource);
}

test "dcs legacy payload protocols classify caller-neutral payloads" {
    const empty = @as([24]i32, @splat(0));

    const termcap = dcsProcess(dcsEvent(
        "+p436F=7661",
        "436F=7661",
        'p',
        empty[0..],
        0,
        .plus,
    )).?;
    try std.testing.expect(termcap.dcs_payload.kind == .xtsettcap);
    try std.testing.expectEqualStrings("436F=7661", termcap.dcs_payload.payload);

    try std.testing.expect(dcsProcess(dcsEvent(
        "1$tstate",
        "state",
        't',
        &.{1},
        1,
        .dollar,
    )).? == .restore_cursor_information);
    try std.testing.expect(dcsProcess(dcsEvent(
        "2$t8/16",
        "8/16",
        't',
        &.{2},
        1,
        .dollar,
    )).? == .restore_tab_stops);
    try std.testing.expect(dcsProcess(dcsEvent(
        "0;1|keys",
        "keys",
        '|',
        empty[0..],
        0,
        null,
    )).?.dcs_payload.kind == .decudk);
    try std.testing.expect(dcsProcess(dcsEvent(
        "0!uA",
        "A",
        'u',
        empty[0..],
        0,
        .bang,
    )).?.dcs_payload.kind == .decaupss);
}

const EscAction = union(enum) {
    index,
    next_line,
    reverse_index,
    forward_index,
    back_index,
    primary_device_attributes,
    horizontal_tab_set,
    hard_reset,
    save_cursor,
    restore_cursor,
    application_keypad: bool,
    character_protection: ScreenProtection,
};

fn escAction(final: u8) ?EscAction {
    return switch (final) {
        'D' => .index,
        'E' => .next_line,
        'M' => .reverse_index,
        '9' => .forward_index,
        '6' => .back_index,
        'Z' => .primary_device_attributes,
        'H' => .horizontal_tab_set,
        'c' => .hard_reset,
        '7' => .save_cursor,
        '8' => .restore_cursor,
        'V' => .{ .character_protection = .iso },
        'W' => .{ .character_protection = .none },
        '=' => EscAction{ .application_keypad = true },
        '>' => EscAction{ .application_keypad = false },
        else => null,
    };
}

// Decodes one completed ESC event; unsupported combinations return null.
fn escProcess(final: u8) ?SemanticEvent {
    switch (final) {
        0x17 => return SemanticEvent{ .legacy_control = .tek_copy },
        0x1C => return SemanticEvent{ .legacy_control = .tek_special_point_plot },
        'l' => return SemanticEvent{ .legacy_control = .hp_memory_lock },
        's' => return SemanticEvent{ .legacy_control = .tek_write_thru_short_dashed },
        else => {},
    }
    const mapped = escAction(final) orelse return null;
    return switch (mapped) {
        .index => SemanticEvent.index,
        .next_line => SemanticEvent.next_line,
        .reverse_index => SemanticEvent.reverse_index,
        .forward_index => SemanticEvent.forward_index,
        .back_index => SemanticEvent.back_index,
        .primary_device_attributes => SemanticEvent.primary_device_attributes,
        .horizontal_tab_set => SemanticEvent.horizontal_tab_set,
        .hard_reset => SemanticEvent.hard_reset,
        .save_cursor => SemanticEvent.save_cursor,
        .restore_cursor => SemanticEvent.restore_cursor,
        .application_keypad => |enabled| SemanticEvent{ .application_keypad = enabled },
        .character_protection => |protection| SemanticEvent{ .character_protection = protection },
    };
}

test "esc maps C1 7-bit aliases and cursor save restore" {
    try std.testing.expect(escProcess('D').? == .index);
    try std.testing.expect(escProcess('E').? == .next_line);
    try std.testing.expect(escProcess('M').? == .reverse_index);
    try std.testing.expect(escProcess('7').? == .save_cursor);
    try std.testing.expect(escProcess('8').? == .restore_cursor);
}

test "esc maps DECID RIS and application keypad" {
    try std.testing.expect(escProcess('Z').? == .primary_device_attributes);
    try std.testing.expect(escProcess('c').? == .hard_reset);
    try std.testing.expect(escProcess('=').?.application_keypad);
    try std.testing.expect(!escProcess('>').?.application_keypad);
}

test "esc maps low legacy controls and ignores unsupported finals" {
    try std.testing.expect(escProcess(0x17).?.legacy_control == .tek_copy);
    try std.testing.expect(escProcess(0x1C).?.legacy_control == .tek_special_point_plot);
    try std.testing.expect(escProcess('l').?.legacy_control == .hp_memory_lock);
    try std.testing.expect(escProcess('s').?.legacy_control == .tek_write_thru_short_dashed);
    try std.testing.expectEqual(@as(?SemanticEvent, null), escProcess('z'));
}

// =============================================================================
// OSC decoding and borrowed protocol payloads
// =============================================================================

// Interprets ConEmu OSC 9;9 without allowing the embedded path to become
// an unrelated OSC 9 desktop notification. Kitty strips one enclosing quote
// pair and admits only nonempty absolute paths. Keep the existing host-neutral
// path owner rather than manufacturing a Kitty-specific URI scheme.
fn conEmuCwd(raw: []const u8) ?SemanticEvent {
    const path = if (raw.len > 1 and raw[0] == '"' and raw[raw.len - 1] == '"')
        raw[1 .. raw.len - 1]
    else
        raw;
    if (path.len == 0 or path[0] != '/') return null;
    return .{ .working_directory_report = .{ .kind = .path, .value = path } };
}

// OSC 9 has two source namespaces. Reserve exact decimal subcommand
// tokens, including unsupported ones, before the plain notification lane.
fn oscNotification(command: u16, payload: []const u8) ?SemanticEvent {
    if (command == 9) {
        const end = std.mem.indexOfScalar(u8, payload, ';') orelse payload.len;
        const token = payload[0..end];
        if (token.len == 1) switch (token[0]) {
            '4' => return if (progress_mod.parse(payload)) |value| .{ .task_progress = value } else null,
            '9' => return if (end < payload.len) conEmuCwd(payload[end + 1 ..]) else null,
            '1'...'3', '5'...'8' => return null,
            else => {},
        } else if (token.len == 2 and token[0] == '1' and token[1] >= '0' and token[1] <= '2') return null;
    }
    return .{ .notification = .{ .kind = .message, .command = command, .payload = payload } };
}

// Decodes one complete borrowed OSC action into a canonical semantic event.
fn oscProcess(osc: parser_mod.OscAction) ?SemanticEvent {
    return switch (osc) {
        // A commandless OSC is the parser's legacy title form, not OSC 0.
        .raw_title => |v| SemanticEvent{ .title_set = v.payload },
        .raw_other => null,
        .program_status => |v| if (v.term == .bel or v.payload.len <= program_status_mod.max_st_body_bytes)
            SemanticEvent{ .program_status = .{ .payload = v.payload, .term = v.term } }
        else
            null,
        .linux_palette => |v| SemanticEvent{ .color_control = .{ .linux_palette = v.payload } },
        .title => |v| switch (v.command) {
            0 => SemanticEvent{ .title_and_icon_set = v.payload },
            2 => SemanticEvent{ .title_set = v.payload },
            else => null,
        },
        .icon => |v| SemanticEvent{ .icon_set = v.payload },
        .palette_control => |v| SemanticEvent{ .color_control = .{ .osc = .{ .command = v.command, .payload = v.payload, .reply_bel = v.term == .bel } } },
        .palette_reset => |v| SemanticEvent{ .color_control = .{ .osc = .{ .command = v.command, .payload = v.payload, .reply_bel = v.term == .bel } } },
        .dynamic_color => |v| SemanticEvent{ .color_control = .{ .osc = .{ .command = v.command, .payload = v.payload, .reply_bel = v.term == .bel } } },
        .dynamic_reset => |v| SemanticEvent{ .color_control = .{ .osc = .{ .command = v.command, .payload = v.payload, .reply_bel = v.term == .bel } } },
        .kitty_color => |v| SemanticEvent{ .color_control = .{ .osc = .{ .command = v.command, .payload = v.payload, .reply_bel = v.term == .bel } } },
        .report_pwd => |v| SemanticEvent{ .working_directory_report = .{ .kind = .uri, .value = v.payload } },
        .shell_mark => |v| if (iterm_control.parseShellMark(v.payload)) |mark| SemanticEvent{ .shell_mark = mark } else null,
        .notification => |v| oscNotification(v.command, v.payload),
        .pointer_shape => |v| SemanticEvent{ .pointer_shape = v.payload },
        .rxvt_extension => |v| SemanticEvent{ .notification = .{
            .kind = .message,
            .command = 777,
            .payload = v.payload,
        } },
        .iterm2 => |v| if (iterm_control.parse(v.command, v.payload)) |command| switch (command) {
            .cursor_shape => |shape| SemanticEvent{ .cursor_shape = switch (shape) {
                .block => .block,
                .bar => .bar,
                .underline => .underline,
            } },
            .report_cell_size => SemanticEvent.iterm_report_cell_size,
            .set_colors => |payload| SemanticEvent{ .iterm_set_colors = payload },
            .current_directory => |value| SemanticEvent{
                .working_directory_report = .{ .kind = .path, .value = value },
            },
            .remote_host => |value| SemanticEvent{ .remote_host_report = value },
            .clear_scrollback => SemanticEvent.clear_buffer,
            .shell_integration => |integration| SemanticEvent{
                .shell_integration_set = integration,
            },
            .notification => |payload| SemanticEvent{ .notification = .{
                .kind = .message,
                .command = 1337,
                .payload = payload,
            } },
            .steal_focus => SemanticEvent{ .notification = .{
                .kind = .steal_focus,
                .command = 1337,
                .payload = "",
            } },
            .request_attention => |payload| SemanticEvent{ .notification = .{
                .kind = .request_attention,
                .command = 1337,
                .payload = payload,
            } },
            .inline_png => |payload| SemanticEvent{ .iterm_inline_png = payload },
            .file_transfer => |payload| SemanticEvent{ .file_transfer_packet = .{
                .protocol = .iterm2_1337,
                .payload = payload,
            } },
        } else null,
        .kitty_color_stack_push => SemanticEvent{ .kitty_color_stack = .{ .push = 0 } },
        .kitty_color_stack_pop => SemanticEvent{ .kitty_color_stack = .{ .pop = 0 } },
        .hyperlink => |v| parseHyperlink(v.payload),
        .clipboard => |v| SemanticEvent{ .clipboard_set = v.payload },
        .kitty_clipboard => |v| SemanticEvent{ .kitty_clipboard_packet = v.payload },
        .kitty_file_transfer => |v| SemanticEvent{ .file_transfer_packet = .{
            .protocol = .kitty_5113,
            .payload = v.payload,
        } },
        .kitty_text_size => |v| SemanticEvent{ .text_size = .{ .payload = v.payload } },
        .kitty_drag_drop => |v| if (parseDragDrop(v.payload)) |command|
            SemanticEvent{ .drag_drop = command }
        else
            null,
        else => null,
    };
}

const ParsedDragDrop = struct {
    kind: DragDropCommandKind,
    command: u8,
    client_id: ?u32 = null,
    more: bool = false,
    operation: ?u2 = null,
    index: ?u32 = null,
    remote: bool = false,
    payload: []const u8,
};

fn parseDragDrop(bytes: []const u8) ?ParsedDragDrop {
    const separator = std.mem.indexOfScalar(u8, bytes, ';');
    const metadata = if (separator) |index| bytes[0..index] else bytes;
    const payload = if (separator) |index| bytes[index + 1 ..] else "";
    if (payload.len > drag_drop_packet_max_bytes) return null;
    var command: ?u8 = null;
    var client_id: ?u32 = null;
    var more = false;
    var operation: ?u2 = null;
    var x: ?i32 = null;
    var y: ?i32 = null;
    var pixel_x: ?i32 = null;
    var pixel_y: ?i32 = null;
    var seen: u8 = 0;
    var fields = std.mem.splitScalar(u8, metadata, ':');
    while (fields.next()) |field| {
        const equals = std.mem.indexOfScalar(u8, field, '=') orelse return null;
        if (equals != 1 or equals + 1 == field.len) return null;
        const key = field[0];
        const value = field[equals + 1 ..];
        const bit: u8 = switch (key) {
            't' => 1 << 0,
            'm' => 1 << 1,
            'i' => 1 << 2,
            'o' => 1 << 3,
            'x' => 1 << 4,
            'y' => 1 << 5,
            'X' => 1 << 6,
            'Y' => 1 << 7,
            else => return null,
        };
        if (seen & bit != 0) return null;
        seen |= bit;
        switch (key) {
            't' => {
                if (value.len != 1) return null;
                command = value[0];
            },
            'm' => {
                const parsed = std.fmt.parseInt(u32, value, 10) catch return null;
                if (parsed > 1) return null;
                more = parsed == 1;
            },
            'i' => client_id = std.fmt.parseInt(u32, value, 10) catch return null,
            'o' => {
                const parsed = std.fmt.parseInt(u32, value, 10) catch return null;
                if (parsed > 3) return null;
                operation = @intCast(parsed);
            },
            'x' => x = std.fmt.parseInt(i32, value, 10) catch return null,
            'y' => y = std.fmt.parseInt(i32, value, 10) catch return null,
            'X' => pixel_x = std.fmt.parseInt(i32, value, 10) catch return null,
            'Y' => pixel_y = std.fmt.parseInt(i32, value, 10) catch return null,
            // zig-audit: acknowledge unreachable
            // reason: The surrounding validation and exhaustive state machine exclude this branch; reaching it would prove an internal invariant violation.
            else => unreachable,
        }
    }
    const kind: DragDropCommandKind = if (command == null) continuation: {
        if (seen & ~(@as(u8, (1 << 1) | (1 << 2))) != 0) return null;
        break :continuation .continuation;
    } else switch (command.?) {
        'a' => if (x == null and y == null and pixel_x == null and pixel_y == null and operation == null)
            .enable
        else
            .unsupported,
        'A' => if (x == null and y == null and pixel_x == null and pixel_y == null and operation == null)
            .disable
        else
            .unsupported,
        'm' => if (operation != null and x == null and y == null and pixel_x == null and pixel_y == null)
            .accept
        else
            .unsupported,
        'r' => if (x != null and x.? > 0 and y == null and pixel_x == null and pixel_y == null and operation == null)
            .request
        else if (operation != null and x == null and y == null and pixel_x == null and pixel_y == null)
            .complete
        else
            .unsupported,
        'q' => if (x == null and y == null and pixel_x == null and pixel_y == null and operation == null)
            .query
        else
            .unsupported,
        else => .unsupported,
    };
    return .{
        .kind = kind,
        .command = command orelse 0,
        .client_id = client_id,
        .more = more,
        .operation = operation,
        .index = if (x != null and x.? > 0) @intCast(x.?) else null,
        .remote = kind == .unsupported and (y != null or pixel_x != null or pixel_y != null or
            (command.? == 'a' and x != null)),
        .payload = payload,
    };
}

// Parses one OSC 8 URI and its first nonempty `id=` parameter without retaining parser memory.
fn parseHyperlink(payload: []const u8) ?SemanticEvent {
    const separator = std.mem.indexOfScalar(u8, payload, ';') orelse return null;
    const uri = payload[separator + 1 ..];
    if (uri.len == 0) return SemanticEvent.hyperlink_clear;
    var id: ?[]const u8 = null;
    var params = std.mem.splitScalar(u8, payload[0..separator], ':');
    while (params.next()) |param| {
        if (param.len > 3 and std.mem.startsWith(u8, param, "id=")) {
            id = param[3..];
            break;
        }
    }
    return SemanticEvent{ .hyperlink_set = .{ .uri = uri, .id = id } };
}

test "OSC title commands retain exact title and icon semantics" {
    try std.testing.expectEqualStrings(
        "Both",
        oscProcess(.{ .title = .{
            .command = 0,
            .payload = "Both",
            .term = .bel,
        } }).?.title_and_icon_set,
    );
    try std.testing.expectEqualStrings(
        "Title",
        oscProcess(.{ .title = .{
            .command = 2,
            .payload = "Title",
            .term = .bel,
        } }).?.title_set,
    );
    try std.testing.expectEqualStrings(
        "Raw Title",
        oscProcess(.{ .raw_title = .{
            .payload = "Raw Title",
            .term = .bel,
        } }).?.title_set,
    );
    try std.testing.expectEqualStrings(
        "Icon",
        oscProcess(.{ .icon = .{
            .payload = "Icon",
            .term = .bel,
        } }).?.icon_set,
    );
}

test "OSC hyperlink actions map to semantic events" {
    const explicit = oscProcess(.{ .hyperlink = .{
        .payload = "target=_blank:id=build;https://example.com",
        .term = .bel,
    } }).?.hyperlink_set;
    try std.testing.expectEqualStrings("https://example.com", explicit.uri);
    try std.testing.expectEqualStrings("build", explicit.id.?);
    try std.testing.expect(oscProcess(.{ .hyperlink = .{ .payload = ";", .term = .bel } }).? == .hyperlink_clear);
}

test "OSC clipboard and color controls preserve payloads" {
    try std.testing.expectEqualStrings(
        "c;Zm9v",
        oscProcess(.{ .clipboard = .{
            .command = 52,
            .payload = "c;Zm9v",
            .term = .bel,
        } }).?.clipboard_set,
    );

    const kitty_color = oscProcess(.{ .kitty_color = .{ .command = 21, .payload = "foreground=?", .term = .st } }).?;
    try std.testing.expectEqual(@as(u16, 21), kitty_color.color_control.osc.command);
    try std.testing.expectEqualStrings("foreground=?", kitty_color.color_control.osc.payload);

    const xterm_palette = oscProcess(.{ .palette_control = .{ .command = 4, .payload = "1;#ff0000", .term = .st } }).?;
    try std.testing.expectEqual(@as(u16, 4), xterm_palette.color_control.osc.command);
    try std.testing.expectEqualStrings("1;#ff0000", xterm_palette.color_control.osc.payload);
}

test "OSC shell mark maps to neutral semantic metadata" {
    const shell_mark = oscProcess(.{ .shell_mark = .{ .payload = "D;7", .term = .bel } }).?;
    try std.testing.expectEqual(@as(u8, 'D'), shell_mark.shell_mark.kind);
    try std.testing.expectEqual(@as(?i32, 7), shell_mark.shell_mark.status);
}

test "OSC Kitty caller-policy payloads expose only retained terminal state" {
    const notification = oscProcess(.{ .notification = .{
        .command = 99,
        .payload = "i=1:p=body;Hello",
        .term = .st,
    } }).?;
    try std.testing.expectEqual(NotificationKind.message, notification.notification.kind);
    try std.testing.expectEqual(@as(u16, 99), notification.notification.command);
    try std.testing.expectEqualStrings("i=1:p=body;Hello", notification.notification.payload);
    const pointer = oscProcess(.{ .pointer_shape = .{
        .payload = ">wait,pointer",
        .term = .st,
    } }).?;
    try std.testing.expectEqualStrings(">wait,pointer", pointer.pointer_shape);
    const push = oscProcess(.{ .kitty_color_stack_push = .st }).?;
    const pop = oscProcess(.{ .kitty_color_stack_pop = .st }).?;
    try std.testing.expectEqual(@as(u16, 0), push.kitty_color_stack.push);
    try std.testing.expectEqual(@as(u16, 0), pop.kitty_color_stack.pop);
    try std.testing.expectEqualStrings("type=write", oscProcess(.{ .kitty_clipboard = .{
        .payload = "type=write",
        .term = .st,
    } }).?.kitty_clipboard_packet);
    const transfer = oscProcess(.{ .kitty_file_transfer = .{
        .payload = "cmd=data",
        .term = .st,
    } }).?.file_transfer_packet;
    try std.testing.expect(transfer.protocol == .kitty_5113);
    try std.testing.expectEqualStrings("cmd=data", transfer.payload);
    try std.testing.expectEqualStrings("s=2;Big", oscProcess(.{ .kitty_text_size = .{
        .payload = "s=2;Big",
        .term = .st,
    } }).?.text_size.payload);
}

// =============================================================================
// Screen-bank projection and text selection
// =============================================================================

// Identifies whether a visible row comes from history or the active screen.
const RowSource = union(enum) {
    history: u32,
    screen: u16,
};

// Owns primary and alternate terminal screens.
const ScreenSet = struct {
    primary: Screen,
    alternate: Screen,
    alt_active: bool = false,

    /// Takes primary and alternate screen values into one screen set.
    fn init(primary: Screen, alternate: Screen) ScreenSet {
        return .{ .primary = primary, .alternate = alternate };
    }

    /// Returns the mutable screen selected by alternate-screen state.
    fn active(self: *ScreenSet) *Screen {
        return if (self.alt_active) &self.alternate else &self.primary;
    }

    /// Returns the borrowed screen selected by alternate-screen state.
    fn activeConst(self: *const ScreenSet) *const Screen {
        return if (self.alt_active) &self.alternate else &self.primary;
    }

    /// Resets both screen banks and selects the canonical primary screen.
    ///
    /// This is a direct identity change rather than an alternate-screen mode
    /// transition: RIS must not restore a pre-reset 1049 cursor savepoint.
    fn reset(self: *ScreenSet) void {
        self.alt_active = false;
        self.primary.reset();
        self.alternate.reset();
    }

    /// Atomically resize primary and alternate screens.
    ///
    /// Allocation failure leaves both screens unchanged and at matching
    /// dimensions.
    fn resize(self: *ScreenSet, allocator: std.mem.Allocator, rows: u16, cols: u16) std.mem.Allocator.Error!void {
        var primary = try self.primary.prepareResize(allocator, rows, cols);
        errdefer primary.deinit(allocator);
        var alternate = try self.alternate.prepareResize(allocator, rows, cols);
        errdefer alternate.deinit(allocator);

        std.mem.swap(Screen, &self.primary, &primary);
        std.mem.swap(Screen, &self.alternate, &alternate);
        primary.deinit(allocator);
        alternate.deinit(allocator);
    }

    /// Copies one nonzero caller cell-pixel size to both screen identities.
    fn setCellPixelSize(self: *ScreenSet, width: u32, height: u32) void {
        self.primary.setCellPixelSize(width, height);
        self.alternate.setCellPixelSize(width, height);
    }

    /// Supplies the monotonic timestamp available to an absolute-position
    /// command in the next parser turn on either screen bank.
    fn setCursorMovementTimestamp(self: *ScreenSet, timestamp_ns: u64) void {
        self.primary.setCursorMovementTimestamp(timestamp_ns);
        self.alternate.setCursorMovementTimestamp(timestamp_ns);
    }

    /// Releases both screens through their shared terminal allocator.
    fn deinit(self: *ScreenSet, allocator: std.mem.Allocator) void {
        self.primary.deinit(allocator);
        self.alternate.deinit(allocator);
    }
};

/// Builds a borrowed terminal view at a clamped scrollback offset.
fn visibleView(screen_state: *const ScreenSet, history_offset: u32) Terminal.SemanticView {
    const active = screen_state.activeConst();
    const history_count: u32 = if (screen_state.alt_active) 0 else active.historyCount();
    const offset = @min(history_offset, history_count);
    const rows_count: u32 = active.rows;
    const total_rows = history_count + rows_count;
    const start = if (total_rows >= rows_count + offset) total_rows - rows_count - offset else 0;
    const cursor_visible = active.cursor.visible and offset == 0;
    std.debug.assert(offset <= history_count);
    std.debug.assert(total_rows >= rows_count);
    std.debug.assert(start + rows_count <= total_rows);
    std.debug.assert(total_rows - (start + rows_count) == offset);
    return .{
        .rows = active.rows,
        .cols = active.cols,
        .cursor_row = active.cursor.row,
        .cursor_col = active.cursor.col,
        .cursor_visible = cursor_visible,
        .cursor_shape = active.cursor.effective_shape,
        .cursor_blink = active.cursor.blink_intent,
        .cursor_movement_timestamp_ns = active.cursorMovementTimestamp(),
        .is_alternate_screen = screen_state.alt_active,
        .history_offset = offset,
        .history_count = history_count,
        .history_row_base = active.historyRowBase(),
        .start = start,
        // zig-audit: acknowledge ptr_cast
        // reason: This boundary owns or proves the concrete pointee layout; the cast only adapts it to the C/opaque ABI without changing address or lifetime.
        .screen = @ptrCast(active),
    };
}

/// Returns one history codepoint by recency.
fn historyCellAt(screen_state: *const ScreenSet, history_idx: u32, col: u16) Screen.Cell {
    if (screen_state.alt_active) return Screen.default_cell;
    return screen_state.primary.historyCellAt(history_idx, col);
}

/// Returns the configured active-screen history row capacity.
fn rowIndex(row: u16) u32 {
    return row;
}

fn orderedTextRange(range: Terminal.TextRange) Terminal.TextRange {
    if (range.start.row < range.end.row) return range;
    if (range.start.row > range.end.row) return .{ .start = range.end, .end = range.start };
    if (range.start.col <= range.end.col) return range;
    return .{ .start = range.end, .end = range.start };
}

// Failures produced while copying terminal cells into UTF-8 caller storage.
const CopyError = error{
    CodepointTooLarge,
    InvalidRange,
    OutOfMemory,
    TextLimit,
    Utf8CannotEncodeSurrogateHalf,
};

fn rowSource(screen_state: *const ScreenSet, row: i32) ?RowSource {
    if (row < 0) return null;
    const active = screen_state.activeConst();
    const absolute: u32 = std.math.cast(u32, row) orelse return null;
    const history_base = if (screen_state.alt_active) 0 else screen_state.primary.historyRowBase();
    if (absolute < history_base) return null;
    const logical_row = absolute - history_base;
    const history_count = if (screen_state.alt_active) 0 else screen_state.primary.historyCount();
    if (logical_row < history_count) return .{ .history = history_count - 1 - logical_row };
    const screen_row = logical_row - history_count;
    if (screen_row >= active.rows) return null;
    return .{ .screen = @intCast(screen_row) };
}

fn contentEndExclusive(screen_state: *const ScreenSet, row: i32) u16 {
    const source = rowSource(screen_state, row) orelse return 0;
    const active = screen_state.activeConst();
    var scan = active.cols;
    while (scan > 0) {
        const idx = scan - 1;
        const cell = switch (source) {
            .history => |recency| active.historyCellAt(recency, idx),
            .screen => |screen_row| active.cellInfoAt(screen_row, idx),
        };
        if (cell.codepoint != 0 and cell.codepoint != ' ') return scan;
        scan -= 1;
    }
    return if (active.cols > 0) 1 else 0;
}

fn sourceRowWrapped(screen: *const Screen, source: RowSource) bool {
    return switch (source) {
        .history => |recency| screen.historyRowWrapped(recency),
        .screen => |row| screen.rowWrapped(row),
    };
}

fn normalizeTextPoint(screen_state: *const ScreenSet, point: Terminal.TextPoint) error{InvalidRange}!Terminal.TextPoint {
    const active = screen_state.activeConst();
    if (active.cols == 0 or point.col >= active.cols) return error.InvalidRange;
    const source = rowSource(screen_state, point.row) orelse return error.InvalidRange;
    const cell = switch (source) {
        .history => |recency| screen_state.primary.historyCellAt(recency, point.col),
        .screen => |screen_row| active.cellInfoAt(screen_row, point.col),
    };
    if (cell.x > point.col or @as(i64, point.row) < cell.y) return error.InvalidRange;
    const normalized = Terminal.TextPoint{
        .row = point.row - @as(i32, cell.y),
        .col = point.col - cell.x,
    };
    if (rowSource(screen_state, normalized.row) == null) return error.InvalidRange;
    return normalized;
}

fn normalizedTextRange(screen_state: *const ScreenSet, range: Terminal.TextRange) error{InvalidRange}!Terminal.TextRange {
    return orderedTextRange(.{
        .start = try normalizeTextPoint(screen_state, range.start),
        .end = try normalizeTextPoint(screen_state, range.end),
    });
}

// Copy one caller-selected semantic range into caller-owned UTF-8 memory.
//
// The caller owns a successful non-empty result. Invalid stored codepoints
// are reported exactly instead of trapping during integer narrowing.
fn copyTextRange(
    allocator: std.mem.Allocator,
    screen_state: *const ScreenSet,
    range: Terminal.TextRange,
    max_bytes: usize,
) CopyError![]const u8 {
    const ordered_selection = try normalizedTextRange(screen_state, range);
    const active = screen_state.activeConst();
    if (active.cols == 0 or
        ordered_selection.start.col >= active.cols or ordered_selection.end.col >= active.cols or
        rowSource(screen_state, ordered_selection.start.row) == null or
        rowSource(screen_state, ordered_selection.end.row) == null)
        return error.InvalidRange;
    // A copy is a cold user operation. Count through the same canonical traversal
    // first, then allocate exactly once. No geometric spare or moving old+new
    // payload allocation can escape the caller's explicit byte limit.
    const count = try visitTextRange(screen_state, ordered_selection, max_bytes, null);
    if (count == 0) return &.{};
    const output = try allocator.alloc(u8, count);
    errdefer allocator.free(output);
    const written = try visitTextRange(screen_state, ordered_selection, count, output);
    std.debug.assert(written == count);
    return output;
}

fn visitTextRange(
    screen_state: *const ScreenSet,
    ordered_selection: Terminal.TextRange,
    max_bytes: usize,
    output: ?[]u8,
) CopyError!usize {
    var used: usize = 0;
    var row = ordered_selection.start.row;
    while (true) : (row += 1) {
        const source = rowSource(screen_state, row) orelse return error.InvalidRange;
        const row_start = if (row == ordered_selection.start.row) ordered_selection.start.col else 0;
        const row_end = if (row == ordered_selection.end.row)
            @as(u16, @intCast(@min(@as(u32, ordered_selection.end.col) + 1, @as(u32, screen_state.activeConst().cols))))
        else
            contentEndExclusive(screen_state, row);
        if (row_end > row_start) {
            var col = row_start;
            while (col < row_end) : (col += 1) {
                const cell = switch (source) {
                    .history => |recency| screen_state.primary.historyCellAt(recency, col),
                    .screen => |screen_row| screen_state.activeConst().cellInfoAt(screen_row, col),
                };
                if (cell.x != 0 or cell.y != 0 or cell.codepoint == 0) continue;
                if (cell.attrs.invisible) {
                    if (used == max_bytes) return error.TextLimit;
                    if (output) |bytes| bytes[used] = ' ';
                    used += 1;
                    continue;
                }
                var retained: [24]u32 = undefined;
                const scalars = switch (source) {
                    .history => |recency| screen_state.primary.historyCellScalarsAt(recency, col, &retained),
                    .screen => |screen_row| screen_state.activeConst().cellScalarsAt(screen_row, col, &retained),
                };
                for (scalars) |scalar| {
                    var utf8: [4]u8 = undefined;
                    const codepoint = std.math.cast(u21, scalar) orelse return error.CodepointTooLarge;
                    const len = try std.unicode.utf8Encode(codepoint, &utf8);
                    if (len > max_bytes -| used) return error.TextLimit;
                    if (output) |bytes| @memcpy(bytes[used..][0..len], utf8[0..len]);
                    used += len;
                }
            }
        }
        if (row == ordered_selection.end.row) break;
        if (!sourceRowWrapped(screen_state.activeConst(), source)) {
            if (used == max_bytes) return error.TextLimit;
            if (output) |bytes| bytes[used] = '\n';
            used += 1;
        }
    }
    return used;
}

// =============================================================================
// Semantic application and child-directed reports
// =============================================================================

// -- Caller-directed semantic application ------------------------------------

// Apply one caller-directed semantic event and retain its bounded consequence.
fn applySemanticEvent(vt: *Terminal, event: SemanticEvent) SemanticEventError!bool {
    var scratch: input.Scratch = .{};
    switch (event) {
        .bell => try vt.consequences.ringBell(),
        .title_and_icon_set => |value| return vt.properties.replaceTitleAndIcon(value),
        .title_set => |title| return vt.properties.replaceTitle(title),
        .icon_set => |icon| return vt.properties.replaceIcon(icon),
        .shell_integration_set => |integration| return vt.properties.replaceShellIntegration(integration.version, integration.shell),
        .working_directory_report => |directory| return vt.properties.replaceWorkingDirectory(directory.kind, directory.value),
        .remote_host_report => |remote_host| return vt.properties.replaceRemoteHost(remote_host),
        .shell_mark => |mark| {
            if (mark.kind == 'A' and vt.program_status_consumer) {
                const id = try vt.consequences.prepareProgramStatus();
                try vt.properties.replaceShellMark(mark.kind, mark.status, mark.metadata);
                vt.consequences.commitProgramStatus(id, null);
            } else {
                try vt.properties.replaceShellMark(mark.kind, mark.status, mark.metadata);
            }
        },
        .task_progress => |value| return vt.properties.replaceProgress(value),
        .program_status => |value| {
            // A terminal with no registered host consumer must not claim
            // support, leak status messages into desktop notifications or
            // retain a caller-visible record database on its own.
            if (!vt.program_status_consumer) return false;
            const action = program_status_mod.parse(value.payload) orelse return false;
            switch (action) {
                .query => {
                    const response = "\x1b]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth";
                    const terminator: []const u8 = if (value.term == .bel) "\x07" else "\x1b\\";
                    const before = vt.reply_buffer.len();
                    errdefer vt.reply_buffer.truncate(before);
                    try vt.reply_buffer.ensureUnusedCapacity(@intCast(response.len + terminator.len));
                    try vt.reply_buffer.append(response);
                    try vt.reply_buffer.append(terminator);
                    return true;
                },
                else => {
                    try vt.consequences.retainProgramStatus(value.payload);
                    return true;
                },
            }
        },
        .notification => |notification| try vt.consequences.retainNotification(
            notification.kind,
            notification.command,
            notification.payload,
        ),
        .pointer_shape => |payload| try vt.consequences.retainPointerShape(
            payload,
            vt.screen_state.alt_active,
        ),
        .container_request => |request| try vt.consequences.retainContainerRequest(request),
        .color_preference_query => try vt.consequences.retainColorPreferenceQuery(),
        .color_control => |cmd| return color_control.apply(
            &vt.properties.colors,
            &vt.properties.color_defaults,
            &vt.reply_buffer,
            scratch.buf[0..],
            cmd,
        ),
        .hyperlink_set => |spec| return vt.screen_state.active().setCurrentLinkId(try vt.properties.internHyperlink(spec)),
        .hyperlink_clear => return vt.screen_state.active().setCurrentLinkId(0),
        .clipboard_set => |payload| {
            const parsed = clipboard_mod.parse(payload) orelse return false;
            try vt.consequences.admitClipboard(payload, @intCast(parsed.selection.len), parsed.kind, .osc52);
            return true;
        },
        .kitty_clipboard_packet => |payload| try vt.consequences.retainKittyClipboard(payload),
        .file_transfer_packet => |packet| {
            if (packet.protocol == .iterm2_1337) return applyItermFileTransfer(vt, packet.payload);
            try vt.consequences.retainFileTransfer(packet.protocol, packet.payload);
        },
        .iterm_inline_png => |payload| {
            vt.stream_state.abortMultipart(vt.allocator);
            return applyItermInlinePng(vt, payload);
        },
        .drag_drop => |command| try vt.consequences.retainDragDrop(.{
            .kind = command.kind,
            .command = command.command,
            .client_id = command.client_id,
            .more = command.more,
            .operation = command.operation,
            .index = command.index,
            .remote = command.remote,
            .payload = command.payload,
        }),
        .locator_reporting => |cfg| vt.locator.setReporting(cfg.mode, cfg.unit),
        .locator_filter => |area| return try vt.locator.setFilter(&vt.reply_buffer, scratch.buf[0..], area),
        .locator_events => |modes| vt.locator.setEvents(modes.params[0..modes.param_count]),
        .locator_request => |param| try vt.locator.appendReportForRequest(
            &vt.reply_buffer,
            scratch.buf[0..],
            param,
        ),
        .media_copy_request => |request| try vt.consequences.retainMediaCopy(request),
        .dcs_payload => |payload| try vt.consequences.retainDcsPayload(payload),
        .string_payload => |payload| try vt.consequences.retainStringPayload(payload),
        .legacy_control => |kind| try vt.consequences.retainLegacyControl(kind),
        // zig-audit: acknowledge unreachable
        // reason: The surrounding validation and exhaustive state machine exclude this branch; reaching it would prove an internal invariant violation.
        else => unreachable,
    }
    return true;
}

// -- Child-directed report projection ----------------------------------------

const xtversion_text = "howl-vt dev";
const terminal_report_max_bytes = 64;

// Projects live terminal owners into the complete DEC query view.
fn decModeReportView(vt: *const Terminal) mode_report_mod.DecView {
    const active = vt.screen_state.activeConst();
    return .{
        .application_cursor_keys = vt.modes.application_cursor_keys,
        .application_keypad = vt.modes.application_keypad,
        .column_mode_132 = vt.modes.column_mode_132,
        .allow_column_mode = vt.modes.allow_column_mode,
        .preserve_screen_on_column_mode = vt.modes.preserve_screen_on_column_mode,
        .more_fix = vt.modes.more_fix,
        .auto_repeat = vt.modes.auto_repeat,
        .reverse_screen_mode = vt.modes.reverse_screen_mode,
        .origin_mode = active.origin_mode,
        .auto_wrap = active.auto_wrap,
        .left_right_margin_mode = active.left_right_margin_mode,
        .cursor_blink = active.cursor.blink_intent,
        .cursor_visible = active.cursor.visible,
        .alt_active = vt.screen_state.alt_active,
        .mouse_tracking = vt.modes.mouse_tracking,
        .mouse_protocol = vt.modes.mouse_protocol,
        .focus_reporting = vt.modes.focus_reporting,
        .alternate_scroll = vt.modes.alternate_scroll,
        .meta_sends_escape = vt.modes.meta_sends_escape,
        .report_key_up = vt.modes.report_key_up,
        .bracketed_paste = vt.modes.bracketed_paste,
        .synchronized_output = vt.modes.synchronized_output,
        .grapheme_clustering = active.grapheme_clustering,
        .inband_resize_notifications = vt.modes.inband_resize_notifications,
        .visibility_reporting = vt.modes.visibility_reporting,
        .color_preference_notifications = vt.modes.color_preference_notifications,
        .paste_events = vt.modes.paste_events,
        .reverse_wraparound = vt.modes.reverse_wraparound_mode,
        .extended_reverse_wraparound = vt.modes.extended_reverse_wraparound_mode,
        .sixel_display_mode = vt.modes.sixel_display_mode,
    };
}

// Apply one report-directed semantic event to bounded caller output.
fn applyReportEvent(vt: *Terminal, event: SemanticEvent) replies.AppendError!void {
    var scratch: input.Scratch = .{};
    const reply_buffer = &vt.reply_buffer;
    const encode_buf = scratch.buf[0..];
    const active = vt.screen_state.activeConst();
    const report_view = fixed_report_mod.CursorView{
        .rows = active.rows,
        .cols = active.cols,
        .cursor_row = active.cursor.row,
        .cursor_col = active.cursor.col,
        .origin_mode = active.origin_mode,
        .origin_top = active.scroll_top,
        .origin_left = if (active.left_right_margin_mode) active.left_margin else 0,
    };
    const ansi_modes = mode_report_mod.AnsiView{
        .keyboard_action_mode = vt.modes.keyboard_action_mode,
        .insert_mode = active.insert_mode,
        .send_receive_mode = vt.modes.send_receive_mode,
        .newline_mode = vt.modes.newline_mode,
    };
    const dec_modes = decModeReportView(vt);
    switch (event) {
        .ansi_mode_query => |mode| try mode_report_mod.appendAnsi(
            reply_buffer,
            encode_buf,
            mode,
            mode_report_mod.ansiState(ansi_modes, mode),
        ),
        .modify_other_keys_query => try appendModifyOtherKeysReport(
            reply_buffer,
            encode_buf,
            vt.modes.modify_other_keys,
        ),
        .key_format_query => |resource| if (isKeyFormatResource(resource))
            try appendKeyFormatReport(
                reply_buffer,
                encode_buf,
                resource,
                vt.modes.key_format[resource],
            ),
        .dec_mode_query => |mode| try mode_report_mod.appendDec(
            reply_buffer,
            encode_buf,
            mode,
            if (mode == 5522 and !vt.paste_event_consumer) 0 else mode_report_mod.decState(dec_modes, mode),
        ),
        .sixel_register_count_query => try fixed_report_mod.appendSixelRegisterCount(
            reply_buffer,
            encode_buf,
            sixel.color_register_count,
        ),
        .dcs_request_status => |request| try appendDecrqssReply(reply_buffer, encode_buf, active, request),
        .dcs_request_termcap => |request| try appendTermcapReports(reply_buffer, request),
        .dcs_request_resource => |request| try appendResourceInvalidReport(reply_buffer, request),
        .device_status_report => try fixed_report_mod.appendDeviceStatus(reply_buffer),
        .dec_device_status_report => |param| try locator_mod.appendDeviceStatusReport(reply_buffer, encode_buf, param),
        .visibility_query => try reply_buffer.appendCsi(.terminal, Terminal.visibilityPayload(vt.view_visibility)),
        .cursor_position_report => try fixed_report_mod.appendCursorPosition(
            reply_buffer,
            encode_buf,
            report_view,
        ),
        .dec_cursor_position_report => try fixed_report_mod.appendDecCursorPosition(
            reply_buffer,
            encode_buf,
            report_view,
        ),
        .primary_device_attributes => try fixed_report_mod.appendPrimaryDeviceAttributes(
            reply_buffer,
            encode_buf,
        ),
        .secondary_device_attributes => try fixed_report_mod.appendSecondaryDeviceAttributes(reply_buffer),
        .tertiary_device_attributes => try fixed_report_mod.appendTertiaryDeviceAttributes(reply_buffer),
        .xtversion => try appendXtVersionReport(reply_buffer),
        .xttitlepos => try fixed_report_mod.appendTitleStackPosition(reply_buffer, encode_buf, 0, 0),
        .xtchecksum => |flags| vt.xtchecksum_flags = flags,
        .rect_checksum_request => |req| try fixed_report_mod.appendRectChecksum(
            reply_buffer,
            encode_buf,
            req.request_id,
            computeRectChecksum(active, vt.xtchecksum_flags, req.area),
        ),
        .selected_graphic_rendition_report => |area| try appendSelectedGraphicRenditionReport(
            reply_buffer,
            encode_buf,
            active,
            area,
        ),
        .screen_extent_report => try fixed_report_mod.appendScreenExtent(reply_buffer, encode_buf, report_view),
        .parameters_report => |kind| try fixed_report_mod.appendTerminalParameters(reply_buffer, encode_buf, kind),
        .title_report => try appendTitleReport(vt),
        .xtreportcolors => try appendColorStackReport(reply_buffer, encode_buf, &vt.properties.color_stack),
        .iterm_report_cell_size => try appendItermCellSizeReport(vt, encode_buf),
        // zig-audit: acknowledge unreachable
        // reason: The surrounding validation and exhaustive state machine exclude this branch; reaching it would prove an internal invariant violation.
        else => unreachable,
    }
}

fn applyTitleStack(properties_state: *properties.State, command: @FieldType(SemanticEvent, "title_stack")) properties.PropertyError!properties.TitleStackEffect {
    if (command.option != 0 and command.option != 2) return .{};
    return switch (command.command) {
        .push => .{ .changed = try properties_state.pushTitle() },
        .pop => properties_state.popTitle(),
    };
}

fn appendTitleReport(vt: *Terminal) replies.AppendError!void {
    const output = &vt.reply_buffer;
    const start = byteCount(output.bytes());
    errdefer output.truncate(start);
    try output.appendControl(.iterm, .osc);
    try output.append("l");
    if (vt.properties.current_title) |title| try output.append(title);
    try output.appendControl(.iterm, .st);
}

fn appendSizeReport(vt: *Terminal, scratch: []u8, kind: SizeReport) replies.AppendError!bool {
    const active = vt.screen_state.activeConst();
    const payload = switch (kind) {
        .text_cells => std.fmt.bufPrint(scratch, "8;{d};{d}t", .{ active.rows, active.cols }) catch
            return error.ReplyLimit,
        .cell_pixels => blk: {
            const cell = active.cellPixelSize() orelse return false;
            break :blk std.fmt.bufPrint(scratch, "6;{d};{d}t", .{ cell.height, cell.width }) catch
                return error.ReplyLimit;
        },
        .pixel_size_report => blk: {
            // Without distinct caller frame dimensions, Ps=2 retains the text-area fallback.
            const cell = active.cellPixelSize() orelse return false;
            const height = @as(u64, cell.height) * @as(u64, active.rows);
            const width = @as(u64, cell.width) * @as(u64, active.cols);
            break :blk std.fmt.bufPrint(scratch, "4;{d};{d}t", .{ height, width }) catch
                return error.ReplyLimit;
        },
    };
    try vt.reply_buffer.appendCsi(.terminal, payload);
    return true;
}

fn appendItermCellSizeReport(vt: *Terminal, scratch: []u8) replies.AppendError!void {
    const cell = vt.cellPixelSize() orelse return;
    // The current caller supplies logical pixel metrics and owns no output-scale
    // protocol, so points equal pixels and the reported scale is exactly one.
    const payload = std.fmt.bufPrint(
        scratch,
        "1337;ReportCellSize={d};{d};1",
        .{ cell.height, cell.width },
    ) catch return error.ReplyLimit;
    try vt.reply_buffer.appendString(.iterm, .osc, payload);
}

test "size reports reject short borrowed scratch without touching queued output" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 3);
    defer terminal.deinit();
    try terminal.setCellPixelSize(9, 18);
    try terminal.reply_buffer.append("held");
    var tiny: [0]u8 = .{};
    for ([_]SizeReport{ .text_cells, .cell_pixels, .pixel_size_report }) |kind| {
        try std.testing.expectError(error.ReplyLimit, appendSizeReport(&terminal, &tiny, kind));
        try std.testing.expectEqualStrings("held", terminal.reply_buffer.bytes());
    }
    try std.testing.expectError(error.ReplyLimit, appendItermCellSizeReport(&terminal, &tiny));
    try std.testing.expectEqualStrings("held", terminal.reply_buffer.bytes());

    var enough: [64]u8 = undefined;
    try std.testing.expect(try appendSizeReport(&terminal, &enough, .text_cells));
    try std.testing.expect(try appendSizeReport(&terminal, &enough, .cell_pixels));
    try std.testing.expect(try appendSizeReport(&terminal, &enough, .pixel_size_report));
    try appendItermCellSizeReport(&terminal, &enough);
    try std.testing.expectEqualStrings(
        "held\x1b[8;2;3t\x1b[6;18;9t\x1b[4;36;27t\x1b]1337;ReportCellSize=18;9;1\x1b\\",
        terminal.reply_buffer.bytes(),
    );
}

fn appendDecrqssReply(
    output: *replies.Buffer,
    encode_buf: []u8,
    screen: *const Screen,
    request: []const u8,
) replies.AppendError!void {
    const start = byteCount(output.bytes());
    errdefer output.truncate(start);
    try output.appendControl(.terminal, .dcs);
    if (std.mem.eql(u8, request, "m")) {
        try output.append("1$r");
        try appendSgrAttrs(output, encode_buf, sgrReportAttrs(screen.current_attrs));
        try output.appendControl(.terminal, .st);
        return;
    }
    if (decrqssPayload(encode_buf, screen, request)) |payload| {
        try output.append("1$r");
        try output.append(payload);
        try output.appendControl(.terminal, .st);
        return;
    }
    try output.append("0$r");
    try output.appendControl(.terminal, .st);
}

fn decrqssPayload(encode_buf: []u8, screen: *const Screen, request: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, request, "\"p")) {
        return std.fmt.bufPrint(encode_buf, "{d}\"p", .{fixed_report_mod.dec_conformance_level}) catch null;
    }
    if (std.mem.eql(u8, request, "r")) {
        const bottom = if (screen.rows == 0) @as(u16, 0) else @min(screen.scroll_bottom, screen.rows - 1);
        return std.fmt.bufPrint(encode_buf, "{d};{d}r", .{ screen.scroll_top + 1, bottom + 1 }) catch null;
    }
    if (std.mem.eql(u8, request, "s")) {
        const left = if (screen.left_right_margin_mode) screen.left_margin else 0;
        const right = if (screen.left_right_margin_mode) screen.right_margin else screen.cols -| 1;
        return std.fmt.bufPrint(encode_buf, "{d};{d}s", .{ left + 1, right + 1 }) catch null;
    }
    if (std.mem.eql(u8, request, " q")) {
        const style = screen.cursor.effectiveStyle();
        const value: u8 = switch (style.shape) {
            .none => 1,
            .block => if (style.blink) 1 else 2,
            .underline => if (style.blink) 3 else 4,
            .bar => if (style.blink) 5 else 6,
        };
        return std.fmt.bufPrint(encode_buf, "{d} q", .{value}) catch null;
    }
    if (std.mem.eql(u8, request, "\"q")) {
        const value: u8 = if (screen.current_attrs.protected == .dec) 1 else 2;
        return std.fmt.bufPrint(encode_buf, "{d}\"q", .{value}) catch null;
    }
    if (std.mem.eql(u8, request, "*x")) {
        const value: u8 = if (screen.attr_change_extent_rect) 2 else 0;
        return std.fmt.bufPrint(encode_buf, "{d}*x", .{value}) catch null;
    }
    if (std.mem.eql(u8, request, "t")) {
        return std.fmt.bufPrint(encode_buf, "{d}t", .{@max(@as(u16, 24), screen.rows)}) catch null;
    }
    return null;
}

fn appendModifyOtherKeysReport(
    output: *replies.Buffer,
    encode_buf: []u8,
    value: i8,
) replies.AppendError!void {
    // Xterm report_mod_fkeys stores the resource in ParmType, and
    // unparseseq emits UParmOf (unsigned short). Disabled -1 is 65535,
    // not a minus-sign intermediate in a CSI parameter field.
    const wire_value: u16 = @bitCast(@as(i16, value));
    const payload = std.fmt.bufPrint(encode_buf, ">4;{d}m", .{wire_value}) catch return error.ReplyLimit;
    try output.appendCsi(.terminal, payload);
}

fn appendKeyFormatReport(
    output: *replies.Buffer,
    encode_buf: []u8,
    resource: u8,
    value: u16,
) replies.AppendError!void {
    const payload = std.fmt.bufPrint(encode_buf, ">{d};{d}f", .{ resource, value }) catch return error.ReplyLimit;
    try output.appendCsi(.terminal, payload);
}

fn appendXtVersionReport(output: *replies.Buffer) replies.AppendError!void {
    try output.appendString(.terminal, .dcs, ">|" ++ xtversion_text);
}

const TermcapValue = union(enum) {
    flag,
    encoded: []const u8,
};

const TermcapEntry = struct { name: []const u8, value: TermcapValue };
const max_fixed_termcap_name_bytes: usize = 6;

// Fixed Kitty capabilities only when VT already owns the exact behavior.
// Values are pre-encoded hex reply bytes; there is no host/TERM discovery here.
const fixed_termcaps = [_]TermcapEntry{
    .{ .name = "BD", .value = .{ .encoded = "1b5b3f323030346c" } },
    .{ .name = "BE", .value = .{ .encoded = "1b5b3f3230303468" } },
    .{ .name = "Co", .value = .{ .encoded = "323536" } },
    .{ .name = "RGB", .value = .{ .encoded = "38" } },
    .{ .name = "Su", .value = .flag },
    .{ .name = "Tc", .value = .flag },
    .{ .name = "XF", .value = .flag },
    .{ .name = "am", .value = .flag },
    .{ .name = "blink", .value = .{ .encoded = "1b5b356d" } },
    .{ .name = "bold", .value = .{ .encoded = "1b5b316d" } },
    .{ .name = "cbt", .value = .{ .encoded = "1b5b5a" } },
    .{ .name = "ccc", .value = .flag },
    .{ .name = "civis", .value = .{ .encoded = "1b5b3f32356c" } },
    .{ .name = "clear", .value = .{ .encoded = "1b5b481b5b324a" } },
    .{ .name = "cnorm", .value = .{ .encoded = "1b5b3f3132681b5b3f323568" } },
    .{ .name = "colors", .value = .{ .encoded = "323536" } },
    .{ .name = "cuf1", .value = .{ .encoded = "1b5b43" } },
    .{ .name = "cuu1", .value = .{ .encoded = "1b5b41" } },
    .{ .name = "cvvis", .value = .{ .encoded = "1b5b3f31323b323568" } },
    .{ .name = "dim", .value = .{ .encoded = "1b5b326d" } },
    .{ .name = "ed", .value = .{ .encoded = "1b5b4a" } },
    .{ .name = "el", .value = .{ .encoded = "1b5b4b" } },
    .{ .name = "home", .value = .{ .encoded = "1b5b48" } },
    .{ .name = "hts", .value = .{ .encoded = "1b48" } },
    .{ .name = "kcbt", .value = .{ .encoded = "1b5b5a" } },
    .{ .name = "op", .value = .{ .encoded = "1b5b33393b34396d" } },
    .{ .name = "rc", .value = .{ .encoded = "1b38" } },
    .{ .name = "rev", .value = .{ .encoded = "1b5b376d" } },
    .{ .name = "ritm", .value = .{ .encoded = "1b5b32336d" } },
    .{ .name = "rmam", .value = .{ .encoded = "1b5b3f376c" } },
    .{ .name = "rmcup", .value = .{ .encoded = "1b5b3f313034396c" } },
    .{ .name = "rmir", .value = .{ .encoded = "1b5b346c" } },
    .{ .name = "rmkx", .value = .{ .encoded = "1b5b3f316c" } },
    .{ .name = "rmso", .value = .{ .encoded = "1b5b32376d" } },
    .{ .name = "rmul", .value = .{ .encoded = "1b5b32346d" } },
    .{ .name = "sc", .value = .{ .encoded = "1b37" } },
    .{ .name = "sgr0", .value = .{ .encoded = "1b28421b5b6d" } },
    .{ .name = "sitm", .value = .{ .encoded = "1b5b336d" } },
    .{ .name = "smam", .value = .{ .encoded = "1b5b3f3768" } },
    .{ .name = "smcup", .value = .{ .encoded = "1b5b3f3130343968" } },
    .{ .name = "smir", .value = .{ .encoded = "1b5b3468" } },
    .{ .name = "smkx", .value = .{ .encoded = "1b5b3f3168" } },
    .{ .name = "smso", .value = .{ .encoded = "1b5b376d" } },
    .{ .name = "smul", .value = .{ .encoded = "1b5b346d" } },
};

comptime {
    for (fixed_termcaps, 0..) |entry, index| {
        if (entry.name.len == 0 or entry.name.len > max_fixed_termcap_name_bytes)
            @compileError("fixed termcap name exceeds bounded lookup");
        if (index > 0 and std.mem.order(u8, fixed_termcaps[index - 1].name, entry.name) != .lt)
            @compileError("fixed termcaps must be strictly sorted and unique");
        switch (entry.value) {
            .flag => {},
            .encoded => |bytes| {
                if (bytes.len == 0 or bytes.len % 2 != 0)
                    @compileError("malformed fixed termcap value length");
                for (bytes) |byte| {
                    if (!((byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f')))
                        @compileError("non-hex fixed termcap value");
                }
            },
        }
    }
}

// Decode one bounded query exactly once; the immutable table preserves the
// caller-independent fixed response and case-sensitive capability names.
fn termcapValue(encoded_name: []const u8) ?TermcapValue {
    if (encoded_name.len % 2 != 0 or encoded_name.len > max_fixed_termcap_name_bytes * 2)
        return null;
    var name: [max_fixed_termcap_name_bytes]u8 = undefined;
    const count = encoded_name.len / 2;
    for (name[0..count], 0..) |*byte, index| {
        const high = std.fmt.charToDigit(encoded_name[index * 2], 16) catch return null;
        const low = std.fmt.charToDigit(encoded_name[index * 2 + 1], 16) catch return null;
        byte.* = (high << 4) | low;
    }
    inline for (fixed_termcaps) |entry| {
        if (std.mem.eql(u8, name[0..count], entry.name)) return entry.value;
    }
    return null;
}

test "fixed termcap name lookup preserves case and rejects malformed hex" {
    const hex = "0123456789abcdef";
    for (fixed_termcaps) |entry| {
        var encoded: [max_fixed_termcap_name_bytes * 2]u8 = undefined;
        for (entry.name, 0..) |byte, index| {
            encoded[index * 2] = hex[byte >> 4];
            encoded[index * 2 + 1] = hex[byte & 15];
        }
        const key = encoded[0 .. entry.name.len * 2];
        const lower = termcapValue(key) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualDeep(entry.value, lower);
        for (key) |*digit| {
            if (digit.* >= 'a' and digit.* <= 'f') digit.* -= 'a' - 'A';
        }
        const upper = termcapValue(key) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualDeep(entry.value, upper);
    }
    for ([_][]const u8{ "", "7", "zz", "736x", "0000", "73737373737373" }) |invalid|
        try std.testing.expectEqual(@as(?TermcapValue, null), termcapValue(invalid));
}

fn appendTermcapReports(
    output: *replies.Buffer,
    request: []const u8,
) replies.AppendError!void {
    const start = byteCount(output.bytes());
    errdefer output.truncate(start);
    var names = std.mem.splitScalar(u8, request, ';');
    while (names.next()) |encoded_name| {
        try output.appendControl(.terminal, .dcs);
        const value = termcapValue(encoded_name);
        try output.append(if (value == null) "0+r" else "1+r");
        try output.append(encoded_name);
        if (value) |known| switch (known) {
            .flag => {},
            .encoded => |encoded_value| {
                try output.append("=");
                try output.append(encoded_value);
            },
        };
        try output.appendControl(.terminal, .st);
    }
}

test "XTGETTCAP reply allocation failure rolls back the complete ordered response" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        appendTermcapReportsAllocation,
        .{},
    );
}

fn appendTermcapReportsAllocation(allocator: std.mem.Allocator) !void {
    var output = replies.Buffer.init(allocator);
    defer output.deinit();
    appendTermcapReports(&output, "436F;5463;4245;4244;5846;736d756c;6369766973;736d637570;636c656172;73677230;6f70;736d6b78;687473;6b636274;626F677573") catch |failure| {
        try std.testing.expectEqual(@as(usize, 0), output.bytes().len);
        return failure;
    };
    try std.testing.expectEqualStrings(
        "\x1bP1+r436F=323536\x1b\\\x1bP1+r5463\x1b\\" ++
            "\x1bP1+r4245=1b5b3f3230303468\x1b\\" ++
            "\x1bP1+r4244=1b5b3f323030346c\x1b\\" ++
            "\x1bP1+r5846\x1b\\" ++
            "\x1bP1+r736d756c=1b5b346d\x1b\\" ++
            "\x1bP1+r6369766973=1b5b3f32356c\x1b\\" ++
            "\x1bP1+r736d637570=1b5b3f3130343968\x1b\\" ++
            "\x1bP1+r636c656172=1b5b481b5b324a\x1b\\" ++
            "\x1bP1+r73677230=1b28421b5b6d\x1b\\" ++
            "\x1bP1+r6f70=1b5b33393b34396d\x1b\\" ++
            "\x1bP1+r736d6b78=1b5b3f3168\x1b\\" ++
            "\x1bP1+r687473=1b48\x1b\\" ++
            "\x1bP1+r6b636274=1b5b5a\x1b\\" ++
            "\x1bP0+r626F677573\x1b\\",
        output.bytes(),
    );
}

fn appendResourceInvalidReport(
    output: *replies.Buffer,
    request: []const u8,
) replies.AppendError!void {
    const start = byteCount(output.bytes());
    errdefer output.truncate(start);
    try output.appendControl(.terminal, .dcs);
    try output.append("0+R");
    try output.append(request);
    try output.appendControl(.terminal, .st);
}

fn appendColorStackReport(
    output: *replies.Buffer,
    encode_buf: []u8,
    stack: *const KittyColorStack,
) replies.AppendError!void {
    const index = if (stack.len == 0) 0 else stack.len - 1;
    const payload = std.fmt.bufPrint(encode_buf, "{d};{d}#Q", .{ index, stack.len }) catch return error.ReplyLimit;
    try output.appendCsi(.kitty, payload);
}

test "fixed keyboard and color-stack reports reject undersized scratch atomically" {
    var output = replies.Buffer.init(std.testing.allocator);
    defer output.deinit();
    try output.append("kept");
    var tiny: [0]u8 = .{};
    const stack = KittyColorStack{};
    try std.testing.expectError(error.ReplyLimit, appendModifyOtherKeysReport(&output, &tiny, 2));
    try std.testing.expectEqualStrings("kept", output.bytes());
    try std.testing.expectError(error.ReplyLimit, appendKeyFormatReport(&output, &tiny, 1, 9));
    try std.testing.expectEqualStrings("kept", output.bytes());
    try std.testing.expectError(error.ReplyLimit, appendColorStackReport(&output, &tiny, &stack));
    try std.testing.expectEqualStrings("kept", output.bytes());

    var enough: [32]u8 = undefined;
    try appendModifyOtherKeysReport(&output, &enough, 2);
    try appendKeyFormatReport(&output, &enough, 1, 9);
    try appendColorStackReport(&output, &enough, &stack);
    try std.testing.expectEqualStrings("kept\x1b[>4;2m\x1b[>1;9f\x1b[0;0#Q", output.bytes());
}

fn appendSelectedGraphicRenditionReport(
    output: *replies.Buffer,
    encode_buf: []u8,
    screen: *const Screen,
    area: RectArea,
) replies.AppendError!void {
    const common = commonAttrsForRect(screen, area) orelse {
        try output.appendCsi(.terminal, "0m");
        return;
    };

    const start = byteCount(output.bytes());
    errdefer output.truncate(start);
    try output.appendControl(.terminal, .csi);
    try appendSgrAttrs(output, encode_buf, common);
}

// Appends one complete SGR parameter payload for retained terminal attributes.
fn appendSgrAttrs(
    output: *replies.Buffer,
    encode_buf: []u8,
    attrs: CommonAttrs,
) replies.AppendError!void {
    var first = true;
    try appendSgrParam(output, &first, "0");
    if (attrs.bold) try appendSgrParam(output, &first, "1");
    if (attrs.shadow) try appendSgrParam(output, &first, "1:2");
    if (attrs.dim) try appendSgrParam(output, &first, "2");
    if (attrs.italic) try appendSgrParam(output, &first, "3");
    if (attrs.underline) try appendSgrParam(output, &first, underlineStyleParam(attrs.underline_style));
    if (attrs.blink) try appendSgrParam(output, &first, "5");
    if (attrs.reverse) try appendSgrParam(output, &first, "7");
    if (attrs.invisible) try appendSgrParam(output, &first, "8");
    if (attrs.strikethrough) try appendSgrParam(output, &first, "9");
    switch (attrs.enclosure) {
        .none => {},
        .framed => try appendSgrParam(output, &first, "51"),
        .encircled => try appendSgrParam(output, &first, "52"),
    }
    if (attrs.font != 0) {
        const font = std.fmt.bufPrint(encode_buf, "{d}", .{@as(u8, 10) + attrs.font}) catch return error.ReplyLimit;
        try appendSgrParam(output, &first, font);
    }
    try appendColorParam(output, encode_buf, &first, true, attrs.fg, Screen.default_cell_attrs.fg);
    try appendColorParam(output, encode_buf, &first, false, attrs.bg, Screen.default_cell_attrs.bg);
    if (attrs.underline and !colorEq(attrs.underline_color, Screen.default_underline_color)) {
        try appendExtendedColorParam(output, encode_buf, &first, 58, attrs.underline_color);
    }
    switch (attrs.baseline) {
        .normal => {},
        .raised => try appendSgrParam(output, &first, "73"),
        .lowered => try appendSgrParam(output, &first, "74"),
        .small => {
            try appendSgrParam(output, &first, "73");
            try appendSgrParam(output, &first, "74");
        },
    }
    try output.append("m");
}

// Selected translated-character projection: preserve the canonical Unicode
// cell model rather than retain the original DEC byte and charset identity.
// This deliberately differs from exact xterm legacy provenance.
fn checksumLegacyValue(cp: u32) u16 {
    return switch (cp) {
        0x7f, 0xff => 0,
        0x20...0x7e, 0x80...0x9f, 0xa1...0xfe => @intCast(cp & 0x7f),
        else => 0x1b,
    };
}

test "checksum legacy value covers exact byte-domain boundaries" {
    const cases = [_]struct { cp: u32, expected: u16 }{
        .{ .cp = 0, .expected = 0x1b },
        .{ .cp = 0x1f, .expected = 0x1b },
        .{ .cp = 0x20, .expected = 0x20 },
        .{ .cp = 0x7e, .expected = 0x7e },
        .{ .cp = 0x7f, .expected = 0 },
        .{ .cp = 0x80, .expected = 0 },
        .{ .cp = 0x9f, .expected = 0x1f },
        .{ .cp = 0xa0, .expected = 0x1b },
        .{ .cp = 0xa1, .expected = 0x21 },
        .{ .cp = 0xfe, .expected = 0x7e },
        .{ .cp = 0xff, .expected = 0 },
        .{ .cp = 0x100, .expected = 0x1b },
        .{ .cp = 0x2500, .expected = 0x1b },
        .{ .cp = 0x1f600, .expected = 0x1b },
        .{ .cp = 0x10ffff, .expected = 0x1b },
    };
    for (cases) |case| try std.testing.expectEqual(case.expected, checksumLegacyValue(case.cp));
}

fn computeRectChecksum(screen: *const Screen, xtchecksum_flags: u16, area: RectArea) u16 {
    const bounds = screen.rectBounds(area) orelse return 0;
    const no_trim = (xtchecksum_flags & (1 << 2)) != 0;
    const include_undrawn = no_trim or (xtchecksum_flags & (1 << 3)) != 0;
    const full_codepoint = (xtchecksum_flags & (1 << 4)) != 0;
    const include_attrs = (xtchecksum_flags & (1 << 1)) == 0;
    var sum: u16 = 0;
    var first = true;
    var scalars: [@import("scalar_storage.zig").maximum_scalars]u32 = undefined;
    var row = bounds.top;
    while (row <= bounds.bottom) : (row += 1) {
        var col = bounds.left;
        while (col <= bounds.right) : (col += 1) {
            const cell = screen.cellInfoAt(row, col);
            const continuation = cell.x != 0 or cell.y != 0;
            // Native sized-text continuation slots are not additional characters.
            // A normal wide tail is xterm's hidden-character slot in legacy mode.
            if (continuation and (full_codepoint or !cell.semantic_width)) continue;
            const undrawn = cell.codepoint == 0 and !continuation;
            if (undrawn and !include_undrawn) continue;
            var value: u16 = if (undrawn)
                ' '
            else if (continuation)
                0x1b
            else if (full_codepoint)
                @truncate(cell.codepoint)
            else
                checksumLegacyValue(cell.codepoint);
            if (include_attrs) {
                // Xterm's original checksum extension sums VT100 video bits.
                value +%= if (cell.attrs.protected != .none) 0x04 else 0;
                value +%= if (cell.attrs.invisible) 0x08 else 0;
                value +%= if (cell.attrs.underline) 0x10 else 0;
                value +%= if (cell.attrs.reverse) 0x20 else 0;
                value +%= if (cell.attrs.blink) 0x40 else 0;
                value +%= if (cell.attrs.bold) 0x80 else 0;
            }
            // The pinned xterm trim path includes the first admitted cell,
            // drawn spaces and non-default video attributes. Undrawn plain
            // spaces otherwise contribute only in the untrimmed total.
            const attrs = cell.attrs;
            const visible_attrs = attrs.bold or attrs.dim or attrs.italic or attrs.underline or
                attrs.blink or attrs.reverse or attrs.invisible or attrs.strikethrough or
                attrs.protected != .none or attrs.fg.kind != .default or attrs.bg.kind != .default;
            if (no_trim or first or value != ' ' or !undrawn or visible_attrs) sum +%= value;
            if (no_trim and !full_codepoint and !undrawn and !continuation and cell.combining_len != 0) {
                const cluster = screen.cellScalarsAt(row, col, &scalars);
                std.debug.assert(cluster.len > 1);
                for (cluster[1..]) |cp| sum +%= @truncate(cp);
            }
            first = false;
        }
        first = false;
    }
    return if ((xtchecksum_flags & (1 << 0)) != 0) sum else 0 -% sum;
}

const CommonAttrs = struct {
    font: u4,
    baseline: Screen.Baseline,
    bold: bool,
    shadow: bool,
    enclosure: Screen.Enclosure,
    dim: bool,
    italic: bool,
    underline: bool,
    underline_style: Screen.UnderlineStyle,
    underline_color: Screen.Color,
    blink: bool,
    reverse: bool,
    invisible: bool,
    strikethrough: bool,
    fg: Screen.Color,
    bg: Screen.Color,
};

// One projection from the canonical cell/pen attributes into the SGR
// report vocabulary. OSC links, DEC protection and fast-blink provenance
// deliberately remain outside a graphic-rendition reply.
fn sgrReportAttrs(attrs: Screen.CellAttrs) CommonAttrs {
    return .{
        .font = attrs.font,
        .baseline = attrs.baseline,
        .bold = attrs.bold,
        .shadow = attrs.shadow,
        .enclosure = attrs.enclosure,
        .dim = attrs.dim,
        .italic = attrs.italic,
        .underline = attrs.underline,
        .underline_style = attrs.underline_style,
        .underline_color = attrs.underline_color,
        .blink = attrs.blink,
        .reverse = attrs.reverse,
        .invisible = attrs.invisible,
        .strikethrough = attrs.strikethrough,
        .fg = attrs.fg,
        .bg = attrs.bg,
    };
}

test "SGR report projections agree for pen and single retained cell" {
    var screen = try Screen.initWithCells(std.testing.allocator, 2, 3);
    defer screen.deinit(std.testing.allocator);
    screen.current_attrs = .{
        .font = 3,
        .baseline = .raised,
        .bold = true,
        .dim = true,
        .italic = true,
        .blink = true,
        .blink_fast = true,
        .reverse = true,
        .invisible = true,
        .underline = true,
        .strikethrough = true,
        .underline_style = .curly,
        .underline_color = Screen.Color.rgbComponents(7, 8, 9),
        .fg = Screen.Color.indexed(11),
        .bg = Screen.Color.rgbComponents(2, 4, 6),
        .protected = .dec,
        .link_id = 17,
    };
    screen.writeText("X");
    const pen = sgrReportAttrs(screen.current_attrs);
    const cell = commonAttrsForRect(&screen, .{ .top = 0, .left = 0, .bottom = 0, .right = 0 }).?;
    try std.testing.expectEqualDeep(pen, cell);
    try std.testing.expectEqual(Screen.Color.indexed(11), cell.fg);
    try std.testing.expectEqual(Screen.Color.rgbComponents(7, 8, 9), cell.underline_color);
    // Mutation of non-rendition metadata cannot enter DECRQSS/XTREPORTSGR.
    screen.current_attrs.link_id = 37;
    screen.current_attrs.protected = .iso;
    screen.current_attrs.blink_fast = false;
    try std.testing.expectEqualDeep(pen, sgrReportAttrs(screen.current_attrs));
}

fn commonAttrsForRect(screen: *const Screen, area: RectArea) ?CommonAttrs {
    const bounds = screen.rectBounds(area) orelse return null;
    var common = sgrReportAttrs(screen.cellInfoAt(bounds.top, bounds.left).attrs);

    var row = bounds.top;
    while (row <= bounds.bottom) : (row += 1) {
        var col = bounds.left;
        while (col <= bounds.right) : (col += 1) {
            const attrs = screen.cellInfoAt(row, col).attrs;
            if (attrs.font != common.font) common.font = 0;
            common.baseline = common.baseline.common(attrs.baseline);
            if (attrs.bold != common.bold) common.bold = false;
            common.shadow = common.shadow and attrs.shadow;
            if (attrs.enclosure != common.enclosure) common.enclosure = .none;
            if (attrs.dim != common.dim) common.dim = false;
            if (attrs.italic != common.italic) common.italic = false;
            if (attrs.underline != common.underline) common.underline = false;
            if (attrs.blink != common.blink) common.blink = false;
            if (attrs.reverse != common.reverse) common.reverse = false;
            if (attrs.invisible != common.invisible) common.invisible = false;
            if (attrs.strikethrough != common.strikethrough) common.strikethrough = false;
            if (attrs.underline_style != common.underline_style) common.underline_style = .straight;
            if (!colorEq(attrs.fg, common.fg)) common.fg = Screen.default_cell_attrs.fg;
            if (!colorEq(attrs.bg, common.bg)) common.bg = Screen.default_cell_attrs.bg;
            if (!colorEq(attrs.underline_color, common.underline_color)) {
                common.underline_color = Screen.default_underline_color;
            }
        }
    }
    if (!common.underline) {
        common.underline_style = .straight;
        common.underline_color = Screen.default_underline_color;
    }
    return common;
}

fn appendSgrParam(
    output: *replies.Buffer,
    first: *bool,
    text: []const u8,
) replies.AppendError!void {
    if (!first.*) try output.append(";");
    first.* = false;
    try output.append(text);
}

fn underlineStyleParam(style: Screen.UnderlineStyle) []const u8 {
    return switch (style) {
        .straight => "4",
        .double => "4:2",
        .curly => "4:3",
        .dotted => "4:4",
        .dashed => "4:5",
    };
}

fn appendColorParam(
    output: *replies.Buffer,
    encode_buf: []u8,
    first: *bool,
    is_fg: bool,
    color: Screen.Color,
    default_color: Screen.Color,
) replies.AppendError!void {
    if (colorEq(color, default_color)) return;
    switch (color.kind) {
        .default => return,
        .indexed => {
            const idx: u8 = @truncate(color.value);
            if (idx < 16) {
                const code: u16 = if (is_fg)
                    (if (idx < 8) 30 + idx else 90 + (idx - 8))
                else
                    (if (idx < 8) 40 + idx else 100 + (idx - 8));
                const text = std.fmt.bufPrint(encode_buf, "{d}", .{code}) catch return error.ReplyLimit;
                try appendSgrParam(output, first, text);
                return;
            }
            try appendExtendedColorParam(output, encode_buf, first, if (is_fg) 38 else 48, color);
        },
        .rgb, .rgba => try appendExtendedColorParam(output, encode_buf, first, if (is_fg) 38 else 48, color),
    }
}

fn appendExtendedColorParam(
    output: *replies.Buffer,
    encode_buf: []u8,
    first: *bool,
    prefix: u8,
    color: Screen.Color,
) replies.AppendError!void {
    switch (color.kind) {
        .default => return,
        .indexed => {
            const text = std.fmt.bufPrint(encode_buf, "{d};5;{d}", .{ prefix, color.value }) catch return error.ReplyLimit;
            try appendSgrParam(output, first, text);
        },
        .rgba => {
            const text = std.fmt.bufPrint(encode_buf, "{d}:6::{d}:{d}:{d}:{d}", .{
                prefix,
                (color.value >> 16) & 0xff,
                (color.value >> 8) & 0xff,
                color.value & 0xff,
                color.value >> 24,
            }) catch return error.ReplyLimit;
            try appendSgrParam(output, first, text);
        },
        .rgb => {
            const text = std.fmt.bufPrint(encode_buf, "{d};2;{d};{d};{d}", .{
                prefix,
                (color.value >> 16) & 0xFF,
                (color.value >> 8) & 0xFF,
                color.value & 0xFF,
            }) catch return error.ReplyLimit;
            try appendSgrParam(output, first, text);
        },
    }
}

fn colorEq(a: Screen.Color, b: Screen.Color) bool {
    return a.kind == b.kind and a.value == b.value;
}

test "cursor style report payload reads semantic cursor owner" {
    var screen = Screen.init(2, 2);
    screen.setDefaultCursorStyle(.{ .shape = .underline, .blink = false });
    screen.applyScreen(.{ .cursor_style = .{ .program_override = .{ .shape = .bar, .blink = true } } });

    var encode_buf: [64]u8 = undefined;
    const overridden = decrqssPayload(encode_buf[0..], &screen, " q").?;
    try std.testing.expectEqualStrings("5 q", overridden);

    screen.applyScreen(.{ .cursor_style = .{ .program_override = .{ .shape = .block, .blink = true } } });
    const block_blink = decrqssPayload(encode_buf[0..], &screen, " q").?;
    try std.testing.expectEqualStrings("1 q", block_blink);

    screen.applyScreen(.{ .cursor_style = .{ .program_override = .{ .shape = .none, .blink = false } } });
    const no_shape = decrqssPayload(encode_buf[0..], &screen, " q").?;
    try std.testing.expectEqualStrings("1 q", no_shape);
}

test "SGR reports reject undersized formatting scratch without partial replies" {
    var output = replies.Buffer.init(std.testing.allocator);
    defer output.deinit();
    try output.append("held");
    var scratch: [0]u8 = .{};
    var screen = Screen.init(1, 1);

    // Every string-formatting branch is fallible independently of reply
    // ownership. Preserve the previously retained output on each failure.
    for ([_]Screen.Color{
        Screen.Color.indexed(1),                Screen.Color.indexed(42),
        Screen.Color.rgbComponents(11, 22, 33),
    }) |color| {
        screen.current_attrs = Screen.default_cell_attrs;
        screen.current_attrs.fg = color;
        try std.testing.expectError(error.ReplyLimit, appendDecrqssReply(&output, &scratch, &screen, "m"));
        try std.testing.expectEqualStrings("held", output.bytes());
    }
    screen.current_attrs = Screen.default_cell_attrs;
    screen.current_attrs.font = 3;
    try std.testing.expectError(error.ReplyLimit, appendDecrqssReply(&output, &scratch, &screen, "m"));
    try std.testing.expectEqualStrings("held", output.bytes());

    screen.current_attrs = Screen.default_cell_attrs;
    screen.current_attrs.underline = true;
    screen.current_attrs.underline_color = Screen.Color.rgbComponents(4, 5, 6);
    try std.testing.expectError(error.ReplyLimit, appendDecrqssReply(&output, &scratch, &screen, "m"));
    try std.testing.expectEqualStrings("held", output.bytes());

    // XTREPORTSGR shares the same formatting, but has a separate rollback
    // boundary after it selects concrete retained cell attributes.
    var retained = try Screen.initWithCells(std.testing.allocator, 1, 1);
    defer retained.deinit(std.testing.allocator);
    retained.current_attrs.fg = Screen.Color.rgbComponents(1, 2, 3);
    retained.writeText("X");
    try std.testing.expectError(error.ReplyLimit, appendSelectedGraphicRenditionReport(&output, &scratch, &retained, .{ .top = 0, .left = 0, .bottom = 0, .right = 0 }));
    try std.testing.expectEqualStrings("held", output.bytes());

    var enough: [64]u8 = undefined;
    try appendDecrqssReply(&output, &enough, &screen, "m");
    try std.testing.expectEqualStrings("held\x1bP1$r0;4;58;2;4;5;6m\x1b\\", output.bytes());
}

test "DECRQSS reply allocation failure preserves prior pending output" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        appendDecrqssReplyAllocation,
        .{},
    );
}

fn appendDecrqssReplyAllocation(allocator: std.mem.Allocator) !void {
    var output = replies.Buffer.init(allocator);
    defer output.deinit();
    try output.append("kept");

    const screen = Screen.init(30, 80);
    var encode_buf: [terminal_report_max_bytes]u8 = undefined;
    appendDecrqssReply(&output, encode_buf[0..], &screen, "t") catch |failure| {
        try std.testing.expectEqualStrings("kept", output.bytes());
        return failure;
    };
    try std.testing.expectEqualStrings("kept\x1bP1$r30t\x1b\\", output.bytes());
}

test "DECRQSS reply capacity failure preserves the complete prior output" {
    const allocator = std.testing.allocator;
    var output = replies.Buffer.init(allocator);
    defer output.deinit();
    const retained = try allocator.alloc(u8, replies.max_bytes - 1);
    defer allocator.free(retained);
    @memset(retained, 'k');
    try output.append(retained);

    const screen = Screen.init(30, 80);
    var encode_buf: [terminal_report_max_bytes]u8 = undefined;
    try std.testing.expectError(
        error.ReplyLimit,
        appendDecrqssReply(&output, encode_buf[0..], &screen, "t"),
    );
    try std.testing.expectEqualSlices(u8, retained, output.bytes());
}

// Apply one Kitty-directed semantic event and report exact state or output mutation.
fn applyKittyEvent(vt: *Terminal, event: SemanticEvent) replies.AppendError!bool {
    var scratch: input.Scratch = .{};
    const active_screen = vt.kitty.activeScreen(vt.screen_state.alt_active);
    const active_screen_const = vt.kitty.activeScreenConst(vt.screen_state.alt_active);
    switch (event) {
        .kitty_keyboard_set => |req| {
            return active_screen.keyboard.set(req.flags, req.mode);
        },
        .kitty_keyboard_query => {
            std.debug.assert(scratch.buf.len >= key_report_max_bytes);
            const payload = std.fmt.bufPrint(
                scratch.buf[0..],
                "?{d}u",
                .{active_screen_const.keyboard.flags},
                // zig-audit: acknowledge catch_unreachable
                // reason: The operation runs on state or storage already validated/reserved by this owner; failure would contradict the established invariant.
            ) catch unreachable;
            try vt.reply_buffer.appendCsi(.kitty, payload);
            return true;
        },
        .kitty_keyboard_push => |flags| {
            return active_screen.keyboard.push(flags);
        },
        .kitty_keyboard_pop => |count| {
            return active_screen.keyboard.pop(count);
        },
        // zig-audit: acknowledge unreachable
        // reason: The surrounding validation and exhaustive state machine exclude this branch; reaching it would prove an internal invariant violation.
        else => unreachable,
    }
}

// Applies one bounded color-stack mutation and reports rejected or empty operations as unchanged.
fn applyKittyColorStack(vt: *Terminal, command: KittyColorCommand) bool {
    return switch (command) {
        .push => |index| vt.properties.pushColor(index),
        .pop => |index| restored: {
            const previous_colors = vt.properties.colors;
            if (!vt.properties.popColor(index)) break :restored false;
            const colors = &vt.properties.colors;
            // zig-audit: acknowledge discard
            // reason: A successful color-stack pop already reports semantic mutation; the graphics owner advances its separate image generation if indexed pixels change.
            _ = vt.graphics.refreshIndexedColors(&previous_colors, colors);
            vt.screen_state.primary.cursor.cursor_color = colors.cursor;
            vt.screen_state.alternate.cursor.cursor_color = colors.cursor;
            vt.screen_state.primary.cursor.cursor_text_color = colors.cursor_text;
            vt.screen_state.alternate.cursor.cursor_text_color = colors.cursor_text;
            break :restored true;
        },
    };
}

// =============================================================================
// Mutation routing and parser application
// =============================================================================

/// Packs the semantic owners affected by one accepted feed.
///
/// This is the only mutation combination carried across the VT boundary. The
/// individual bits are derived while applying the event and are never kept as
/// a parallel summary representation.
pub const MutationSet = packed struct(u8) {
    /// Cursor position, visibility, style, color, or blink-intent mutation.
    cursor: bool = false,
    /// Cell, attribute, line, or grapheme mutation.
    text: bool = false,
    /// Scroll, history offset, or visible-row mutation.
    viewport: bool = false,
    /// Terminal image-plane mutation.
    images: bool = false,
    /// Terminal mode or alternate-screen mutation.
    mode: bool = false,
    /// Window title metadata mutation.
    title: bool = false,
    /// Window icon metadata mutation.
    icon: bool = false,
    /// Bounded history-loss mutation.
    history_loss: bool = false,

    /// Returns whether any semantic owner changed.
    pub fn stateChanged(self: MutationSet) bool {
        return @as(u8, @bitCast(self)) != 0;
    }

    /// Returns whether this feed changes only cursor-owned state.
    pub fn cursorOnly(self: MutationSet) bool {
        return self.cursor and
            !self.text and
            !self.viewport and
            !self.images and
            !self.mode and
            !self.title and
            !self.icon and
            !self.history_loss;
    }

    /// Merges one event's owner bits without retaining another representation.
    pub fn merge(self: *MutationSet, other: MutationSet) void {
        self.* = @bitCast(@as(u8, @bitCast(self.*)) | @as(u8, @bitCast(other)));
    }
};

/// Captures the accepted cursor and viewport owners before one feed mutates VT.
const MutationObservation = struct {
    cursor: CursorObservation,
    viewport: ViewportObservation,
    graphics_generation: u64,
    history_loss_generation: u64,

    const CursorObservation = struct {
        row: u16,
        col: u16,
        visible: bool,
        shape: Screen.CursorShape,
        blink: bool,
        default_shape: Screen.CursorShape,
        default_blink: bool,
        override_present: bool,
        override_shape: Screen.CursorShape,
        override_blink: bool,
        cursor_color: Screen.Rgb,
        text_color: Screen.Rgb,
        wrap_pending: bool,
        /// Kitty's client absolute-position timestamp; structural cursor
        /// movement and printing do not update this owner.
        position_changed_timestamp_ns: u64,
    };

    const ViewportObservation = struct {
        alternate: bool,
        history_count: u32,
        history_row_base: u32,
        row_origin: u16,
        view_padding_rows: u16,
        scroll_top: u16,
        scroll_bottom: u16,
        left_right_margin_mode: bool,
        left_margin: u16,
        right_margin: u16,
    };

    fn capture(terminal: *const Terminal) MutationObservation {
        const active = terminal.screen_state.activeConst();
        const colors = terminal.properties.colors;
        return .{
            .cursor = .{
                .row = active.cursor.row,
                .col = active.cursor.col,
                .visible = active.cursor.visible,
                .shape = active.cursor.effective_shape,
                .blink = active.cursor.blink_intent,
                .default_shape = active.cursor.default_style.shape,
                .default_blink = active.cursor.default_style.blink,
                .override_present = active.cursor.program_override_style != null,
                .override_shape = if (active.cursor.program_override_style) |style| style.shape else .block,
                .override_blink = if (active.cursor.program_override_style) |style| style.blink else false,
                .cursor_color = active.cursor.cursor_color orelse colors.cursor orelse colors.foreground,
                .text_color = active.cursor.cursor_text_color orelse colors.cursor_text orelse colors.background,
                .wrap_pending = active.wrap_pending,
                .position_changed_timestamp_ns = active.cursor.position_changed_timestamp_ns,
            },
            .viewport = .{
                .alternate = terminal.screen_state.alt_active,
                .history_count = active.historyCount(),
                .history_row_base = active.historyRowBase(),
                .row_origin = active.row_origin,
                .view_padding_rows = active.view_padding_rows,
                .scroll_top = active.scroll_top,
                .scroll_bottom = active.scroll_bottom,
                .left_right_margin_mode = active.left_right_margin_mode,
                .left_margin = active.left_margin,
                .right_margin = active.right_margin,
            },
            .graphics_generation = terminal.graphics.generation(),
            .history_loss_generation = terminal.screen_state.primary.history_loss_generation,
        };
    }

    /// Derives cursor, viewport, image, and history mutations from accepted state.
    fn mergeInto(self: MutationObservation, after: MutationObservation, mutations: *MutationSet) void {
        if (!std.meta.eql(self.cursor, after.cursor)) mutations.cursor = true;
        if (!std.meta.eql(self.viewport, after.viewport)) mutations.viewport = true;
        if (self.graphics_generation != after.graphics_generation) mutations.images = true;
        if (self.history_loss_generation != after.history_loss_generation) mutations.history_loss = true;
    }
};

// Observable terminal mutations produced while applying one parser event.
const EventEffect = struct {
    changed: bool,
    mutations: MutationSet = .{},
    suppress_owner_fallback: bool = false,
    cursor_or_bracket_only: bool = false,
    synchronized_begin: bool = false,
};

fn suppressOwnerFallback(event: SemanticEvent) bool {
    return switch (event) {
        .cursor_up,
        .cursor_down,
        .cursor_forward,
        .cursor_back,
        .cursor_next_line,
        .cursor_prev_line,
        .cursor_horizontal_absolute,
        .cursor_vertical_absolute,
        .cursor_position,
        .line_feed,
        .index,
        .next_line,
        .carriage_return,
        .backspace,
        .horizontal_tab,
        .horizontal_tab_forward,
        .horizontal_tab_back,
        .cursor_visible,
        .cursor_blink,
        .cursor_style,
        .cursor_shape,
        .cursor_color,
        .cursor_text_color,
        => true,
        else => false,
    };
}

fn semanticMutationSet(
    event: SemanticEvent,
    changed: bool,
    title_changed: bool,
    icon_changed: bool,
) MutationSet {
    var mutations: MutationSet = .{};
    if (title_changed) mutations.title = true;
    if (icon_changed) mutations.icon = true;
    switch (event) {
        .cursor_up,
        .cursor_down,
        .cursor_forward,
        .cursor_back,
        .cursor_next_line,
        .cursor_prev_line,
        .cursor_horizontal_absolute,
        .cursor_vertical_absolute,
        .cursor_position,
        .cursor_visible,
        .cursor_blink,
        .cursor_style,
        .cursor_shape,
        .cursor_color,
        .cursor_text_color,
        .restore_cursor,
        .restore_cursor_information,
        .restore_cursor_appearance,
        => {},
        // Cursor and pending-wrap consequences are derived from the accepted
        // screen state below; event names do not own cursor publication.
        .line_feed,
        .index,
        .next_line,
        .carriage_return,
        .backspace,
        .horizontal_tab,
        .horizontal_tab_forward,
        .horizontal_tab_back,
        .horizontal_tab_set,
        .tab_clear_current,
        .tab_clear_all,
        .reset_default_tab_stops,
        => {},
        .scroll_up_lines,
        .scroll_down_lines,
        .scroll_down_from_history,
        .reverse_index,
        .forward_index,
        .back_index,
        => {
            mutations.viewport = changed;
            mutations.text = changed;
        },
        // Payload consequences are not intrinsically image mutations.  The
        // complete feed compares the graphics generation and sets `images`
        // only when the image plane actually changed.
        .dcs_payload,
        .string_payload,
        .iterm_inline_png,
        => {},
        .title_and_icon_set,
        .title_set,
        .icon_set,
        .title_stack,
        => {},
        .enter_alt_screen => |options| {
            mutations.mode = changed;
            mutations.text = options.clear and changed;
        },
        .exit_alt_screen => {
            mutations.mode = changed;
            mutations.text = changed;
        },
        .hard_reset => {
            mutations.mode = changed;
            mutations.text = changed;
        },
        .soft_reset => {
            mutations.mode = changed;
        },
        .save_cursor, .save_cursor_or_default_margins => mutations.mode = changed,
        .auto_wrap,
        .origin_mode,
        .insert_mode,
        .reverse_screen_mode,
        .eight_bit_controls,
        .auto_repeat,
        .application_cursor_keys,
        .application_keypad,
        .column_mode_132,
        .allow_column_mode,
        .preserve_screen_on_column_mode,
        .more_fix,
        .ansi_mode_set,
        .ansi_mode_reset,
        .modify_other_keys_set,
        .modify_other_keys_disable,
        .key_format_change,
        .pointer_mode,
        .reverse_wraparound_mode,
        .extended_reverse_wraparound_mode,
        .focus_reporting,
        .alternate_scroll,
        .meta_sends_escape,
        .report_key_up,
        .bracketed_paste,
        .synchronized_output,
        .inband_resize_notifications,
        .color_preference_notifications,
        .paste_events,
        .termios_signals,
        .mouse_tracking_off,
        .mouse_tracking_x10,
        .mouse_tracking_normal,
        .mouse_tracking_button_event,
        .mouse_tracking_any_event,
        .mouse_protocol_utf8,
        .mouse_protocol_sgr,
        .mouse_protocol_urxvt,
        .mouse_protocol_sgr_pixel,
        .kitty_keyboard_set,
        .kitty_keyboard_push,
        .kitty_keyboard_pop,
        .dec_mode_set,
        .dec_mode_reset,
        .dec_mode_save,
        .dec_mode_restore,
        .shell_integration_set,
        .task_progress,
        .text_size,
        .set_scroll_region,
        => mutations.mode = changed,
        else => {
            if (changed) mutations.text = true;
        },
    }
    return mutations;
}

/// Classify one parsed event into the canonical parser-to-domain vocabulary.
fn routeParserEvent(event: parser_mod.Event) ?SemanticEvent {
    switch (event) {
        .style_change => |sc| {
            // Pinned Kitty CSI-u rejects signed-negative operands after C
            // integer narrowing. Keep that admission separate from the
            // shared saturated coordinate and count grammar.
            if (sc.numeric_overflow and sc.final == 'u' and
                (sc.leader == '=' or sc.leader == '>' or sc.leader == '<')) return null;
            // The legacy count omits a trailing empty parameter. Exact
            // resource-four query admission must not forget that syntax.
            if (sc.leader == '?' and sc.final == 'm' and
                (sc.trailing_separator or !sc.separators.eql(parser_mod.CsiSeparatorList.empty))) return null;
            // DSR has scalar operands, not subparameters. Preserve the
            // shared legacy count while refusing even an empty colon tail.
            if (sc.final == 'n' and (sc.leader == 0 or sc.leader == '?') and
                !sc.separators.eql(parser_mod.CsiSeparatorList.empty)) return null;
            const params = sc.params[0..sc.param_count];
            const intermediates = sc.intermediates[0..sc.intermediates_len];
            if (sc.final == 'w' and std.mem.eql(u8, intermediates, "'") and
                (sc.numeric_overflow or !sc.separators.eql(parser_mod.CsiSeparatorList.empty))) return null;
            return csiProcess(sc.final, params, sc.separators, sc.leader, sc.private, intermediates, sc.omitted);
        },
        .invoke_charset, .configure_charset => return null,
        .text => |s| return SemanticEvent{ .write_text = s },
        .codepoint => |cp| return SemanticEvent{ .write_codepoint = cp },
        .control => |c| return controlProcess(c),
        .osc => |osc_event| return oscProcess(osc_event),
        .screen_title => |title| return if (title.len == 0)
            null
        else
            SemanticEvent{ .title_and_icon_set = title },
        .esc_dispatch => |esc_dispatch| return escDispatchProcess(
            esc_dispatch.final,
            esc_dispatch.intermediates[0..esc_dispatch.intermediates_len],
        ),
        .apc => return null,
        .dcs => |dcs_data| return dcsProcess(dcs_data),
        .pm, .invalid_sequence => return null,
    }
}

fn escDispatchProcess(final: u8, intermediates: []const u8) ?SemanticEvent {
    if (std.mem.eql(u8, intermediates, " ")) return switch (final) {
        'F' => .{ .eight_bit_controls = false },
        'G' => .{ .eight_bit_controls = true },
        else => null,
    };
    if (intermediates.len != 0) return null;
    return escProcess(final);
}

/// Apply one parser event and report whether terminal or title state changed.
fn applyParserEvent(stream: *TerminalStream, event: parser_mod.Event) TerminalFeedError!EventEffect {
    const vt = stream.terminal;
    switch (event) {
        .invoke_charset => |slot| {
            const changed = vt.charset.selectGl(slot);
            return .{ .changed = changed };
        },
        .configure_charset => |cfg| {
            const changed = vt.charset.configureCharset(cfg.slot, cfg.designation);
            return .{ .changed = changed };
        },
        else => {},
    }

    const semantic = routeParserEvent(event) orelse return .{
        .changed = false,
    };
    if (semantic == .title_stack) {
        const effect = try applyTitleStack(&vt.properties, semantic.title_stack);
        return .{
            .changed = effect.changed,
            .mutations = semanticMutationSet(
                semantic,
                effect.changed,
                effect.title_changed,
                false,
            ),
            .suppress_owner_fallback = false,
        };
    }
    const title_changed = switch (semantic) {
        .title_and_icon_set => |value| !optionalBytesEqual(vt.properties.current_title, value),
        .title_set => |value| !optionalBytesEqual(vt.properties.current_title, value),
        else => false,
    };
    const icon_changed = switch (semantic) {
        .title_and_icon_set => |value| !optionalBytesEqual(vt.properties.current_icon, value),
        .icon_set => |value| !optionalBytesEqual(vt.properties.current_icon, value),
        else => false,
    };
    const file_graphics_before = if (semantic == .file_transfer_packet)
        vt.graphics.generation()
    else
        null;
    const changed = try applySemanticWithPressure(stream, semantic);
    var mutations = semanticMutationSet(
        semantic,
        changed,
        title_changed,
        icon_changed,
    );
    if (file_graphics_before) |generation| {
        // Selected multipart publication is image admission, not an opaque
        // file consequence. Its cursor/viewport and image observations
        // follow the same canonical owner as a single inline image.
        if (vt.graphics.generation() != generation) mutations.text = false;
    }
    if (changed and (semantic == .line_feed or semantic == .index or semantic == .next_line)) {
        const active = vt.screen_state.activeConst();
        if (active.cursor.row == active.scrollBottom()) mutations.text = true;
    }
    return .{
        .changed = changed,
        .mutations = mutations,
        .suppress_owner_fallback = suppressOwnerFallback(semantic),
        .cursor_or_bracket_only = cursorOrBracketOnly(semantic),
        // Repeated SET is a timing fact, even without a semantic mutation.
        .synchronized_begin = switch (semantic) {
            .synchronized_output => |enabled| enabled,
            .dec_mode_set => |modes| std.mem.indexOfScalar(u16, modes.params[0..modes.param_count], 2026) != null,
            else => false,
        },
    };
}

// Cursor visibility/blink and output bracketing cannot change terminal content.
// Grouped DEC commands qualify only when every operand belongs to those owners.
fn cursorOrBracketOnly(event: SemanticEvent) bool {
    switch (event) {
        .cursor_visible, .cursor_blink, .synchronized_output => return true,
        .dec_mode_set, .dec_mode_reset => |modes| {
            for (modes.params[0..modes.param_count]) |mode| {
                if (mode != 2026 and mode != 25 and mode != 12) return false;
            }
            return true;
        },
        else => return false,
    }
}

fn applySemanticWithPressure(stream: *TerminalStream, event: SemanticEvent) TerminalFeedError!bool {
    const vt = stream.terminal;
    while (true) {
        return applySemantic(vt, event) catch |failure| switch (failure) {
            error.OutOfMemory => {
                // Only packet retention can fail here, before FIFO commit.
                // Errors from a caller's relief callback still propagate.
                if (!stream.service_boundary or event != .kitty_clipboard_packet) return failure;
                std.debug.assert(vt.stream_state.pending_input == null);
                vt.stream_state.pending_input = .{
                    .work = .{ .clipboard_packet = event.kitty_clipboard_packet },
                    .failure = error.OutOfMemory,
                };
                return false;
            },
            error.ConsequencePressure => {
                const relieve = stream.consequence_pressure_relief orelse return failure;
                const retained_before = vt.consequences.count();
                try relieve(vt);
                if (vt.consequences.count() >= retained_before)
                    return error.ConsequencePressure;
                stream.consequence_pressure_relieved = true;
                continue;
            },
            else => return failure,
        };
    }
}

fn applySemantic(vt: *Terminal, event: SemanticEvent) SemanticEventError!bool {
    switch (event) {
        .hard_reset => vt.applyHardReset(),
        .soft_reset => return vt.softReset(),
        .save_cursor => return vt.saveCursor(),
        .save_cursor_or_default_margins => {
            const active = vt.screen_state.active();
            return if (active.left_right_margin_mode)
                active.setLeftRightMargins(0, null)
            else
                vt.saveCursor();
        },
        .restore_cursor => return vt.restoreCursor(),
        .enter_alt_screen => |opts| {
            return vt.switchScreenMode(true, if (opts.clear) .entry else .none, opts.save_cursor);
        },
        .exit_alt_screen => |opts| {
            return vt.switchScreenMode(false, .none, opts.restore_cursor);
        },
        .size_report => |kind| {
            var scratch: input.Scratch = .{};
            return try appendSizeReport(vt, scratch.buf[0..], kind);
        },
        // zig-audit: acknowledge unreachable
        // reason: The surrounding validation and exhaustive state machine exclude this branch; reaching it would prove an internal invariant violation.
        .title_stack => unreachable,
        .ansi_mode_query,
        .modify_other_keys_query,
        .key_format_query,
        .dec_mode_query,
        .sixel_register_count_query,
        .dcs_request_status,
        .dcs_request_termcap,
        .dcs_request_resource,
        .device_status_report,
        .dec_device_status_report,
        .visibility_query,
        .cursor_position_report,
        .dec_cursor_position_report,
        .primary_device_attributes,
        .secondary_device_attributes,
        .tertiary_device_attributes,
        .xtversion,
        .xttitlepos,
        .xtchecksum,
        .rect_checksum_request,
        .selected_graphic_rendition_report,
        .screen_extent_report,
        .parameters_report,
        .title_report,
        .xtreportcolors,
        .iterm_report_cell_size,
        => try applyReportEvent(vt, event),

        .kitty_keyboard_set,
        .kitty_keyboard_query,
        .kitty_keyboard_push,
        .kitty_keyboard_pop,
        => return try applyKittyEvent(vt, event),

        .kitty_color_stack => |command| {
            const changed = applyKittyColorStack(vt, command);
            return changed;
        },
        .text_size => |command| return vt.screen_state.active().writeSizedText(command.payload),
        .sgr_stack_push => |params| return vt.pushSgr(params),
        .sgr_stack_pop => return vt.popSgr(),
        .restore_cursor_information => |payload| return vt.restoreCursorInformation(payload),
        .restore_tab_stops => |payload| return vt.restoreTabStops(payload),
        .restore_cursor_appearance => return vt.restoreCursorAppearance(),

        .focus_reporting => |enabled| return vt.setDecMode(1004, enabled),
        .mouse_tracking_off => return vt.setMouseTracking(.off),
        .mouse_tracking_x10 => return vt.setDecMode(9, true),
        .mouse_tracking_normal => return vt.setDecMode(1000, true),
        .mouse_tracking_button_event => return vt.setDecMode(1002, true),
        .mouse_tracking_any_event => return vt.setDecMode(1003, true),
        .mouse_protocol_utf8 => |enabled| return vt.setDecMode(1005, enabled),
        .mouse_protocol_sgr => |enabled| return vt.setDecMode(1006, enabled),
        .mouse_protocol_urxvt => |enabled| return vt.setDecMode(1015, enabled),
        .mouse_protocol_sgr_pixel => |enabled| return vt.setDecMode(1016, enabled),

        .application_cursor_keys,
        .application_keypad,
        .column_mode_132,
        .allow_column_mode,
        .preserve_screen_on_column_mode,
        .more_fix,
        .auto_repeat,
        .reverse_screen_mode,
        .eight_bit_controls,
        .left_right_margin_mode,
        .cursor_visible,
        .cursor_blink,
        .ansi_mode_set,
        .ansi_mode_reset,
        .modify_other_keys_set,
        .modify_other_keys_disable,
        .key_format_change,
        .pointer_mode,
        .reverse_wraparound_mode,
        .extended_reverse_wraparound_mode,
        .alternate_scroll,
        .meta_sends_escape,
        .report_key_up,
        .bracketed_paste,
        .synchronized_output,
        .inband_resize_notifications,
        .color_preference_notifications,
        .paste_events,
        .termios_signals,
        .dec_mode_set,
        .dec_mode_reset,
        .dec_mode_save,
        .dec_mode_restore,
        => return vt.applyModeEvent(event),

        .sgr => |sgr| return vt.screen_state.active().applySgr(sgr),

        .cursor_style => |value| {
            const cursor = &vt.screen_state.active().cursor;
            const before = cursor.*;
            vt.screen_state.active().applyScreen(.{ .cursor_style = value });
            return !std.meta.eql(before, cursor.*);
        },
        .cursor_shape => |value| {
            const cursor = &vt.screen_state.active().cursor;
            const before = cursor.*;
            vt.screen_state.active().applyScreen(.{ .cursor_shape = value });
            return !std.meta.eql(before, cursor.*);
        },

        .color_control => {
            // The color owner parses every OSC 21 key once and commits
            // transactionally. Project only the committed cursor values;
            // independently parsing the first key here left stale per-bank
            // cursor overrides masking the new canonical color.
            const cursor_before = vt.properties.colors.cursor;
            const text_before = vt.properties.colors.cursor_text;
            const previous_colors = vt.properties.colors;
            const semantic_changed = try applySemanticEvent(vt, event);
            const colors = &vt.properties.colors;
            const image_changed = vt.graphics.refreshIndexedColors(&previous_colors, colors);
            if (!std.meta.eql(cursor_before, colors.cursor)) {
                vt.screen_state.primary.cursor.cursor_color = colors.cursor;
                vt.screen_state.alternate.cursor.cursor_color = colors.cursor;
            }
            if (!std.meta.eql(text_before, colors.cursor_text)) {
                vt.screen_state.primary.cursor.cursor_text_color = colors.cursor_text;
                vt.screen_state.alternate.cursor.cursor_text_color = colors.cursor_text;
            }
            return semantic_changed or image_changed;
        },
        .iterm_set_colors => |payload| {
            const previous_colors = vt.properties.colors;
            const changed = color_control.applyItermSetColors(
                &vt.properties.colors,
                &vt.properties.color_defaults,
                payload,
            );
            var image_changed = false;
            if (changed) {
                image_changed = vt.graphics.refreshIndexedColors(&previous_colors, &vt.properties.colors);
                // iTerm changes the shared color owner. Old OSC cursor shadows must not mask it.
                vt.screen_state.primary.cursor.cursor_color = vt.properties.colors.cursor;
                vt.screen_state.alternate.cursor.cursor_color = vt.properties.colors.cursor;
                vt.screen_state.primary.cursor.cursor_text_color = vt.properties.colors.cursor_text;
                vt.screen_state.alternate.cursor.cursor_text_color = vt.properties.colors.cursor_text;
            }
            return changed or image_changed;
        },
        .bell,
        .title_and_icon_set,
        .title_set,
        .icon_set,
        .shell_integration_set,
        .working_directory_report,
        .remote_host_report,
        .shell_mark,
        .task_progress,
        .program_status,
        .notification,
        .pointer_shape,
        .container_request,
        .color_preference_query,
        .hyperlink_set,
        .hyperlink_clear,
        .clipboard_set,
        .kitty_clipboard_packet,
        .file_transfer_packet,
        .iterm_inline_png,
        .drag_drop,
        .locator_reporting,
        .locator_filter,
        .locator_events,
        .locator_request,
        .media_copy_request,
        .dcs_payload,
        .string_payload,
        .legacy_control,
        => return applySemanticEvent(vt, event),

        .line_feed, .index, .next_line => {
            const operation: stream_state_mod.LineFeed = if (event == .next_line or
                (event == .line_feed and vt.modes.newline_mode)) .next_line else .index;
            applyInputLineFeed(vt, operation) catch |failure| {
                std.debug.assert(vt.stream_state.pending_input == null);
                vt.stream_state.pending_input = .{ .work = .{ .line_feed = operation }, .failure = failure };
                return false;
            };
        },
        .backspace, .cursor_back => {
            const count = if (event == .backspace) 1 else event.cursor_back.count;
            const wrap: Screen.ReverseWrap = if (event == .cursor_back and !event.cursor_back.reverse_wrap)
                .none
            else if (vt.modes.extended_reverse_wraparound_mode)
                .extended
            else if (vt.modes.reverse_wraparound_mode)
                .logical
            else
                .none;
            return vt.screen_state.active().moveCursorBack(count, wrap);
        },
        .clear_buffer => return vt.clearBuffer(),
        .horizontal_tab => {
            const active = vt.screen_state.active();
            if (vt.modes.more_fix and active.wrap_pending and active.auto_wrap) {
                applyInputLineFeed(vt, .next_line_tab) catch |failure| {
                    std.debug.assert(vt.stream_state.pending_input == null);
                    vt.stream_state.pending_input = .{ .work = .{ .line_feed = .next_line_tab }, .failure = failure };
                    return false;
                };
                return true;
            }
            active.applyScreen(.horizontal_tab);
            return true;
        },

        .erase_display_below => |protected| {
            const screen = vt.screen_state.active();
            const changed = screen.eraseDisplay(.cursor_to_end, protected);
            // DEC selective text erasure already removes projected placeholder
            // images through the canonical cells. Pinned Kitty's partial
            // private ED does not delete independent physical placements.
            if (protected) return changed;
            const origin = graphicsScreenOrigin(vt);
            var graphics_changed = vt.graphics.erase(
                graphicsBank(vt),
                origin + screen.cursor.row,
                origin + screen.cursor.row,
                screen.cursor.col,
                screen.lineRightBoundary(screen.cursor.row),
                .non_kitty,
            );
            if (screen.cursor.row + 1 < screen.rows) graphics_changed =
                vt.graphics.erase(
                    graphicsBank(vt),
                    origin + screen.cursor.row + 1,
                    origin + screen.rows - 1,
                    0,
                    screen.cols - 1,
                    .non_kitty,
                ) or graphics_changed;
            return graphics_changed or changed;
        },
        .erase_display_above => |protected| {
            const screen = vt.screen_state.active();
            const changed = screen.eraseDisplay(.start_to_cursor, protected);
            if (protected) return changed;
            const origin = graphicsScreenOrigin(vt);
            var graphics_changed = vt.graphics.erase(
                graphicsBank(vt),
                origin + screen.cursor.row,
                origin + screen.cursor.row,
                0,
                screen.cursor.col,
                .non_kitty,
            );
            if (screen.cursor.row != 0) graphics_changed = vt.graphics.erase(
                graphicsBank(vt),
                origin,
                origin + screen.cursor.row - 1,
                0,
                screen.cols - 1,
                .non_kitty,
            ) or graphics_changed;
            return graphics_changed or changed;
        },
        .erase_display_complete => |protected| return eraseCompleteDisplay(vt, protected),
        .erase_display_scroll_complete => {
            const screen = vt.screen_state.active();
            const count = if (vt.screen_state.alt_active) 0 else screen.displayArchiveRows();
            const progress = applyDisplayArchive(vt, count);
            if (progress.blocked) |failure| {
                std.debug.assert(vt.stream_state.pending_input == null);
                vt.stream_state.pending_input = .{
                    .work = .{ .archive_display = count - progress.completed },
                    .failure = failure,
                };
                return progress.completed != 0;
            }
            return eraseCompleteDisplay(vt, false) or progress.completed != 0;
        },
        .erase_display_scrollback => |protected| {
            return vt.screen_state.active().eraseDisplay(.scrollback, protected);
        },
        .erase_line => |mode| {
            const screen = vt.screen_state.active();
            const result = screen.eraseLine(mode, false);
            const range = result.range orelse return result.changed;
            return vt.graphics.erase(
                graphicsBank(vt),
                graphicsScreenOrigin(vt) + range.row,
                graphicsScreenOrigin(vt) + range.row,
                range.left,
                range.right,
                .non_kitty,
            ) or result.changed;
        },
        .selective_erase_line => |mode| {
            return vt.screen_state.active().eraseLine(mode, true).changed;
        },
        .erase_chars => |count| {
            const screen = vt.screen_state.active();
            const result = screen.eraseChars(count);
            const range = result.range orelse return result.changed;
            return vt.graphics.erase(
                graphicsBank(vt),
                graphicsScreenOrigin(vt) + range.row,
                graphicsScreenOrigin(vt) + range.row,
                range.left,
                range.right,
                .non_kitty,
            ) or result.changed;
        },
        .rect_erase => |area| {
            const screen = vt.screen_state.active();
            const changed = screen.eraseRect(area, false);
            return eraseGraphicsRect(vt, screen, area) or changed;
        },
        .rect_selective_erase => |area| {
            const screen = vt.screen_state.active();
            const changed = screen.eraseRect(area, true);
            return eraseGraphicsRect(vt, screen, area) or changed;
        },
        .rect_fill => |request| {
            const screen = vt.screen_state.active();
            const changed = screen.fillRect(request.area, request.ch);
            return eraseGraphicsRect(vt, screen, request.area) or changed;
        },
        .rect_copy => |request| return vt.screen_state.active().copyRect(request) catch |failure| {
            std.debug.assert(vt.stream_state.pending_input == null);
            vt.stream_state.pending_input = .{ .work = .{ .rect_copy = request }, .failure = failure };
            return false;
        },
        .rect_attrs_change => |request| return vt.screen_state.active().changeRectAttrs(
            request.area,
            request.operands,
            request.reverse,
        ),
        .attr_change_extent_rect => |enabled| {
            return vt.screen_state.active().setRectAttrExtent(enabled);
        },
        .character_protection => |protection| {
            return vt.screen_state.active().setCharacterProtection(protection);
        },
        .repeat_preceding => |count| {
            return vt.screen_state.active().repeatPreceding(count);
        },
        .insert_columns => |count| {
            return vt.screen_state.active().insertColumns(count);
        },
        .delete_columns => |count| {
            return vt.screen_state.active().deleteColumns(count);
        },
        .insert_chars => |count| return vt.screen_state.active().insertChars(count),
        .delete_chars => |count| return vt.screen_state.active().deleteChars(count),
        .insert_lines => |count| return applyLineEdit(vt, .insert, count),
        .delete_lines => |count| return applyLineEdit(vt, .delete, count),
        .scroll_up_lines => |count| {
            const screen = vt.screen_state.active();
            const full_width = !screen.left_right_margin_mode or
                (screen.left_margin == 0 and screen.right_margin + 1 == screen.cols);
            if (!vt.screen_state.alt_active and screen.history_capacity != 0 and
                screen.scroll_top == 0 and full_width)
            {
                const amount = @min(count, screen.scrollBottom() + 1);
                const progress = applyInputScrollUp(vt, amount);
                if (progress.blocked) |failure| {
                    std.debug.assert(vt.stream_state.pending_input == null);
                    vt.stream_state.pending_input = .{
                        .work = .{ .scroll_up = amount - progress.completed },
                        .failure = failure,
                    };
                }
                return progress.completed != 0;
            }
            const changed = screen.scrollUpRegion(screen.scroll_top, screen.scrollBottom(), count);
            return scrollGraphicsRegion(vt, screen, screen.scroll_top, screen.scrollBottom(), count, true) or changed;
        },
        .scroll_down_lines => |count| {
            const screen = vt.screen_state.active();
            const changed = screen.scrollDownRegion(screen.scroll_top, screen.scrollBottom(), count);
            return scrollGraphicsRegion(vt, screen, screen.scroll_top, screen.scrollBottom(), count, false) or changed;
        },
        .forward_index => return applyHorizontalIndex(vt, .forward),
        .back_index => return applyHorizontalIndex(vt, .backward),
        .shift_left_columns => |count| return applyColumnShift(vt, .left, count),
        .shift_right_columns => |count| return applyColumnShift(vt, .right, count),
        .reverse_index => {
            const screen = vt.screen_state.active();
            const scrolls = screen.cursor.row == screen.scroll_top;
            const changed = screen.reverseIndex();
            if (!scrolls) return changed;
            return scrollGraphicsRegion(vt, screen, screen.scroll_top, screen.scrollBottom(), 1, false) or changed;
        },
        .scroll_down_from_history => |count| {
            const screen = vt.screen_state.active();
            const result = screen.scrollDownFromHistory(count);
            // A restored history row moves the primary viewport origin: its
            // absolute image anchors are already correct. Only the admitted
            // steps after history is exhausted move physical placements.
            if (result.without_history == 0) return result.changed;
            return scrollGraphicsRegion(
                vt,
                screen,
                screen.scroll_top,
                screen.scrollBottom(),
                result.without_history,
                false,
            ) or result.changed;
        },
        .cursor_up,
        .cursor_down,
        .cursor_forward,
        .cursor_next_line,
        .cursor_prev_line,
        .cursor_horizontal_absolute,
        .cursor_vertical_absolute,
        .cursor_position,
        => {
            const action = screenAction(event);
            std.debug.assert(action != null);
            return if (action) |value| vt.screen_state.active().moveCursor(value) else false;
        },
        .set_scroll_region => |region| {
            return vt.screen_state.active().setScrollRegion(region.top, region.bottom);
        },
        .set_left_right_margins => |margins| {
            return vt.screen_state.active().setLeftRightMargins(margins.left, margins.right);
        },
        .auto_wrap => |enabled| return vt.setDecMode(7, enabled),
        .origin_mode => |enabled| return vt.setDecMode(6, enabled),

        .write_codepoint => |codepoint| {
            return vt.screen_state.active().writeCodepoint(codepoint);
        },
        .horizontal_tab_set,
        .tab_clear_current,
        .tab_clear_all,
        .reset_default_tab_stops,
        => {
            const action = screenAction(event);
            std.debug.assert(action != null);
            return if (action) |value| vt.screen_state.active().applyTabState(value) else false;
        },
        .write_text,
        .carriage_return,
        .horizontal_tab_forward,
        .horizontal_tab_back,
        .cursor_color,
        .cursor_text_color,
        .insert_mode,
        => {
            const action = screenAction(event);
            std.debug.assert(action != null);
            if (action) |value| vt.screen_state.active().applyScreen(value);
        },
    }
    return true;
}

const ScrollUpProgress = struct {
    completed: u16 = 0,
    blocked: ?stream_state_mod.InputBlock = null,
};

fn eraseCompleteDisplay(vt: *Terminal, protected: bool) bool {
    const screen = vt.screen_state.active();
    const changed = screen.eraseDisplay(.all, protected);
    const origin = graphicsScreenOrigin(vt);
    if (!protected) return vt.graphics.clearDisplay(
        graphicsBank(vt),
        origin,
        origin + screen.rows - 1,
        screen.cols - 1,
    ) or changed;
    return vt.graphics.erase(
        graphicsBank(vt),
        origin,
        origin + screen.rows - 1,
        0,
        screen.cols - 1,
        .all,
    ) or changed;
}

fn applyDisplayArchive(vt: *Terminal, count: u16) ScrollUpProgress {
    const screen = vt.screen_state.active();
    var progress: ScrollUpProgress = .{};
    while (progress.completed < count) {
        screen.archiveDisplayRow() catch |failure| {
            progress.blocked = switch (failure) {
                error.OutOfMemory => error.OutOfMemory,
                error.Capacity => error.HistoryCapacity,
            };
            return progress;
        };
        progress.completed += 1;
    }
    return progress;
}

// Primary top-anchored full-width rows are admitted one at a time. Contained
// image anchors remain in history coordinates; stationary Kitty crossings and
// fixed rows compensate for origin motion. Eviction occurs at the feed boundary.
fn applyInputScrollUp(vt: *Terminal, count: u16) ScrollUpProgress {
    const screen = vt.screen_state.active();
    var progress: ScrollUpProgress = .{};
    while (progress.completed < count) {
        const origin = graphicsScreenOrigin(vt);
        const changed = screen.tryScrollUpRegionOne(screen.scroll_top, screen.scrollBottom()) catch |failure| {
            progress.blocked = switch (failure) {
                error.OutOfMemory => error.OutOfMemory,
                error.Capacity => error.HistoryCapacity,
            };
            return progress;
        };
        std.debug.assert(changed);
        if (screen.scrollBottom() < screen.rows -| 1) {
            std.debug.assert(graphicsScreenOrigin(vt) == origin + 1);
            shiftFixedImages(vt, screen, origin, origin + 1);
        }
        progress.completed += 1;
    }
    return progress;
}

// History moves the viewport origin. Compensate stationary image roots using
// the actual admitted row count, not a second history-eligibility rule.
fn shiftFixedImages(vt: *Terminal, screen: *Screen, before: u64, after: u64) void {
    std.debug.assert(after >= before);
    var origin = before;
    while (origin < after) {
        const amount: u16 = @intCast(@min(after - origin, std.math.maxInt(u16)));
        // zig-audit: acknowledge discard
        // reason: The graphics generation records image mutation separately.
        _ = vt.graphics.compensateHistoryOrigin(graphicsBank(vt), origin, origin + screen.scrollBottom(), origin + screen.rows - 1, amount);
        origin += amount;
    }
}

// Sized text may scroll before it blocks. Preserve fixed-row image anchors
// for the history rows accepted in this attempt, including partial progress.
fn writeSizedTextGrowing(vt: *Terminal, payload: []const u8, offset: usize) Screen.SizedTextProgress {
    const screen = vt.screen_state.active();
    const before = graphicsScreenOrigin(vt);
    const progress = screen.writeSizedTextGrowing(payload, offset);
    const after = graphicsScreenOrigin(vt);
    if (after > before and screen.scrollBottom() < screen.rows -| 1)
        shiftFixedImages(vt, screen, before, after);
    return progress;
}

// A parsed LF/NEL is retried as one operation: history allocation happens
// before logical-line, cursor, wrap, graphics, or cell state can change.
fn applyInputLineFeed(vt: *Terminal, operation: stream_state_mod.LineFeed) error{ OutOfMemory, HistoryCapacity }!void {
    const active = vt.screen_state.active();
    var prepared = active.prepareLineFeed() catch |failure| switch (failure) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Capacity => return error.HistoryCapacity,
    };
    defer active.discardLineFeed(&prepared);
    const scrolls = prepared.scrolls;
    const before = graphicsScreenOrigin(vt);
    if (!vt.screen_state.alt_active) vt.screen_state.primary.finalizeOutputLine();
    active.commitLineFeed(&prepared, operation != .index);
    if (scrolls) {
        const changed = alignGraphicsAfterLineFeed(vt, active, before);
        std.debug.assert(!changed or vt.graphics.generation() != 0);
    }
    if (operation == .next_line_tab) active.applyScreen(.horizontal_tab);
}

fn graphicsBank(vt: *const Terminal) graphics_mod.Bank {
    return if (vt.screen_state.alt_active) .alternate else .primary;
}

// Screen already decided whether this line feed admitted a history row.
// Follow its committed origin: contained anchors keep history coordinates,
// while fixed rows and Kitty crossings shift with the origin.
// Without history motion, image placements must scroll with the visible cells.
fn alignGraphicsAfterLineFeed(vt: *Terminal, screen: *Screen, before: u64) bool {
    const after = graphicsScreenOrigin(vt);
    std.debug.assert(after >= before);
    if (after > before) {
        if (screen.scrollBottom() == screen.rows - 1) return false;
        const generation = vt.graphics.generation();
        shiftFixedImages(vt, screen, before, after);
        return vt.graphics.generation() != generation;
    }
    return scrollGraphicsRegion(vt, screen, screen.scroll_top, screen.scrollBottom(), 1, true);
}

fn scrollGraphicsRegion(
    vt: *Terminal,
    screen: *const Screen,
    top: u16,
    bottom: u16,
    count: u16,
    upward: bool,
) bool {
    const origin = graphicsScreenOrigin(vt);
    if (screen.left_right_margin_mode and (screen.left_margin != 0 or screen.right_margin + 1 != screen.cols))
        return vt.graphics.scrollColumns(
            graphicsBank(vt),
            origin + top,
            origin + bottom,
            screen.left_margin,
            screen.right_margin,
            screen.cols - 1,
            count,
            upward,
        );
    if (top != 0 or bottom != screen.rows -| 1)
        return vt.graphics.scrollWithinMargins(graphicsBank(vt), origin + top, origin + bottom, count, upward);
    return vt.graphics.scroll(graphicsBank(vt), origin + top, origin + bottom, count, upward);
}

// Screen alone decides whether IL/DL was admitted. The terminal applies its
// graphics and selection consequences only after receiving that decision.
fn applyLineEdit(vt: *Terminal, kind: Screen.LineEdit, count: u16) bool {
    const screen = vt.screen_state.active();
    const edit = screen.editLines(kind, count);
    if (!edit.admitted) return edit.changed;
    advanceIdentity(&vt.structural_edit_generation);
    return scrollGraphicsRegion(
        vt,
        screen,
        screen.cursor.row,
        screen.scrollBottom(),
        @max(count, 1),
        kind == .delete,
    ) or edit.changed;
}

fn applyHorizontalIndex(vt: *Terminal, direction: Screen.HorizontalIndex) bool {
    const screen = vt.screen_state.active();
    const result = screen.indexHorizontal(direction);
    const shift = result.shift orelse return result.changed;
    return vt.graphics.shiftColumns(
        graphicsBank(vt),
        graphicsScreenOrigin(vt) + screen.cursor.row,
        shift.left,
        shift.right,
        1,
        direction == .forward,
    ) or result.changed;
}

// A CSI column shift applies to every row in Screen's admitted region.
// Derive graphics motion from the actual result, even when blank text cells
// have no observable mutation but a placement still needs to move.
fn applyColumnShift(vt: *Terminal, direction: Screen.ColumnShift, count: u16) bool {
    const screen = vt.screen_state.active();
    const result = screen.shiftColumns(direction, count);
    const region = result.region orelse return result.changed;
    const origin = graphicsScreenOrigin(vt);
    return vt.graphics.shiftColumnRows(
        graphicsBank(vt),
        origin + region.top,
        origin + region.bottom,
        region.left,
        region.right,
        region.amount,
        direction == .left,
    ) or result.changed;
}

fn graphicsScreenOrigin(vt: *const Terminal) u64 {
    if (vt.screen_state.alt_active) return 0;
    const primary = &vt.screen_state.primary;
    return @as(u64, primary.historyRowBase()) + primary.historyCount();
}

fn eraseGraphicsRect(vt: *Terminal, screen: *const Screen, area: RectArea) bool {
    const bounds = screen.rectBounds(area) orelse return false;
    const origin = graphicsScreenOrigin(vt);
    return vt.graphics.erase(
        graphicsBank(vt),
        origin + bounds.top,
        origin + bounds.bottom,
        bounds.left,
        bounds.right,
        .non_kitty,
    );
}

// =============================================================================
// Fragmented stream ingestion
// =============================================================================

// Reports parser allocation or retained-state/consequence failure.
const TerminalFeedError = error{
    ConsequenceLimit,
    ConsequencePressure,
    OutOfMemory,
    ScalarCapacity,
    HistoryCapacity,
    PropertyLimit,
    ReplyLimit,
    ParsedEventLimit,
};

/// Ordered semantic facts from a feed, without retained state or publication policy.
pub const TerminalSynchronizedOutputProgress = struct {
    /// At least one real enabled-to-disabled transition occurred.
    ended: bool = false,
    /// An admitted begin (including repeated SET) or a real begin transition
    /// occurred after the last release in this prefix. Independent of mutation.
    began: bool = false,
    /// An effect followed the last release, or occurred without a release.
    /// Reply/consequence effects count conservatively, just like state changes.
    trailing_effect: bool = false,

    /// Appends a later feed prefix. A later release supersedes earlier effects.
    pub fn merge(self: *TerminalSynchronizedOutputProgress, later: TerminalSynchronizedOutputProgress) void {
        self.trailing_effect = if (later.ended)
            later.trailing_effect
        else
            self.trailing_effect or later.trailing_effect;
        self.began = if (later.ended) later.began else self.began or later.began;
        self.ended = self.ended or later.ended;
    }
};

/// Reports semantic mutations and transient protocol transitions from one feed.
pub const TerminalFeedSummary = struct {
    mutations: MutationSet,
    synchronized_output: TerminalSynchronizedOutputProgress = .{},

    /// Derives the legacy aggregate state-change question from `mutations`.
    pub fn stateChanged(self: TerminalFeedSummary) bool {
        return self.mutations.stateChanged();
    }

    /// Reports whether title metadata changed in this feed.
    pub fn titleChanged(self: TerminalFeedSummary) bool {
        return self.mutations.title;
    }

    /// Reports whether icon metadata changed in this feed.
    pub fn iconChanged(self: TerminalFeedSummary) bool {
        return self.mutations.icon;
    }

    /// Reports whether bounded history lost rows in this feed.
    pub fn historyLost(self: TerminalFeedSummary) bool {
        return self.mutations.history_loss;
    }
};

/// Reports one bounded feed prefix ending at caller-service work.
pub const TerminalFeedProgress = struct {
    summary: TerminalFeedSummary,
    consumed: usize,
    input_blocked: ?stream_state_mod.InputBlock = null,
    /// True when caller policy relieved already-retained consequence pressure
    /// while applying this exact parsed prefix.
    consequence_pressure_relieved: bool = false,
};

// Owns parser allocation and bounded fragmented-control capture for one terminal lifetime.
const TerminalStreamState = stream_state_mod.State;

// Borrows one terminal while translating input bytes into terminal mutation.
const TerminalStream = struct {
    terminal: *Terminal,
    consequence_pressure_relief: ?ConsequencePressureRelief = null,
    consequence_pressure_relieved: bool = false,
    service_boundary: bool = false,
    // Transient feed-local facts, never retained on Terminal or per-byte results.
    synchronized_output: TerminalSynchronizedOutputProgress = .{},
    synchronized_output_held: bool = false,
    content_mode_changed: bool = false,

    /// Creates a stream borrowing the terminal until the stream is discarded.
    fn init(terminal: *Terminal) TerminalStream {
        return .{ .terminal = terminal };
    }

    fn initRelievingConsequencePressure(
        terminal: *Terminal,
        relief: ConsequencePressureRelief,
    ) TerminalStream {
        return .{
            .terminal = terminal,
            .consequence_pressure_relief = relief,
        };
    }

    /// Feeds one byte and omits the optional mutation summary while preserving failures.
    fn next(self: *TerminalStream, byte: u8) TerminalFeedError!void {
        const summary = try self.nextSliceSummary(&.{byte});
        std.debug.assert(!summary.titleChanged() or summary.stateChanged());
        std.debug.assert(!summary.iconChanged() or summary.stateChanged());
    }

    /// Feeds a borrowed byte slice and omits the optional mutation summary.
    fn nextSlice(self: *TerminalStream, bytes: []const u8) TerminalFeedError!void {
        const summary = try self.nextSliceSummary(bytes);
        std.debug.assert(!summary.titleChanged() or summary.stateChanged());
        std.debug.assert(!summary.iconChanged() or summary.stateChanged());
    }

    fn nextGroundPrintableAsciiPrefix(self: *TerminalStream, bytes: []const u8) usize {
        std.debug.assert(bytes.len != 0 and self.terminal.stream_state.parser.groundPrintableAscii(bytes[0]));
        const charset = &self.terminal.charset;
        if (charset.single_shift != null or charset.designations[charset.gl_index] != 'B') return 0;
        const count = self.terminal.screen_state.active().writePlainAsciiPrefix(bytes);
        if (count != 0) self.synchronized_output.trailing_effect = true;
        return count;
    }

    fn nextGroundPrintableAscii(self: *TerminalStream, byte: u8) TerminalFeedError!MutationSet {
        std.debug.assert(self.terminal.stream_state.parser.groundPrintableAscii(byte));
        const effect = try self.applyPrint(byte);
        if (self.terminal.inputBlocked()) return effect.mutations;
        std.debug.assert(effect.changed);
        std.debug.assert(effect.mutations.text);
        std.debug.assert(!effect.suppress_owner_fallback);
        std.debug.assert(!effect.mutations.mode);
        self.synchronized_output.trailing_effect = true;
        return effect.mutations;
    }

    const SliceAction = struct {
        byte_count: usize,
        mutations: MutationSet,
    };

    // The canonical non-ASCII/control action owner can consume a complete
    // parser-proven ground UTF-8 scalar or advance one ordinary parser byte.
    // Keep that choice out of the already optimized ASCII row-prefix loop.
    fn nextSummary(self: *TerminalStream, bytes: []const u8) TerminalFeedError!SliceAction {
        std.debug.assert(bytes.len != 0);
        const byte = bytes[0];
        var mutations: MutationSet = .{};
        const state = &self.terminal.stream_state;

        errdefer {
            state.abortMultipart(self.terminal.allocator);
            if (self.terminal.kitty_write) |writer| writer.fail(.EIO);
            state.parser.reset();
            state.dcs.reset();
            state.string.reset();
        }

        if (byte >= 0xc2) {
            if (state.parser.groundUtf8Scalar(bytes)) |scalar| {
                const effect = try self.applyPrint(scalar.codepoint);
                if (effect.changed) self.synchronized_output.trailing_effect = true;
                return .{ .byte_count = scalar.byte_count, .mutations = effect.mutations };
            }
        }
        if (state.parser.consumeOrdinarySgrFinal(byte)) |sgr| {
            const changed = self.applyOrdinarySgr(sgr.params[0..sgr.count], sgr.separators, sgr.omitted);
            if (changed) self.synchronized_output.trailing_effect = true;
            return .{ .byte_count = 1, .mutations = .{ .text = changed } };
        }

        const phases = state.parser.next(byte);
        if (state.parser.takeStringControlFailed()) |err| {
            if (!self.service_boundary or !state.parser.clipboardCaptureActive()) return err;
            std.debug.assert(state.pending_input == null);
            state.pending_input = .{ .work = .{ .clipboard_byte = byte }, .failure = err };
            return .{ .byte_count = 1, .mutations = .{} };
        }

        for (phases) |phase| {
            if (phase) |action| {
                // Keep the parser's ordinary action path inline. Resuming
                // a completed packet still calls the same semantic owner.
                mutations.merge(try @call(.always_inline, TerminalStream.applyRecordedAction, .{ self, action }));
            }
        }

        return .{ .byte_count = 1, .mutations = mutations };
    }

    // Record an admitted parser action, including resumed APC and OSC packets,
    // through the same semantic and synchronized-output owner.
    fn applyRecordedAction(self: *TerminalStream, action: parser_mod.Action) TerminalFeedError!MutationSet {
        const graphics_before = self.terminal.graphics.generation();
        const effect = try @call(.always_inline, TerminalStream.applyAction, .{ self, action });
        var event_mutations = effect.mutations;
        if (self.terminal.graphics.generation() != graphics_before)
            event_mutations.images = true;
        if (effect.changed and
            !effect.suppress_owner_fallback and
            !event_mutations.stateChanged())
            event_mutations.mode = true;
        self.content_mode_changed = self.content_mode_changed or
            (event_mutations.mode and !effect.cursor_or_bracket_only);
        const held_before = self.synchronized_output_held;
        if (event_mutations.mode) self.synchronized_output_held = self.terminal.synchronizedOutput();
        std.debug.assert(self.synchronized_output_held == self.terminal.synchronizedOutput());
        if (held_before and !self.synchronized_output_held) {
            self.synchronized_output = .{ .ended = true };
        } else {
            if (self.synchronized_output_held and (!held_before or effect.synchronized_begin))
                self.synchronized_output.began = true;
            if (effect.changed or event_mutations.stateChanged())
                self.synchronized_output.trailing_effect = true;
        }
        return event_mutations;
    }

    // Consume only parser-proven inert scratch/payload. Mutations, replies and
    // consequences stay on nextSummary at their exact byte boundary.
    fn consumeParserPrefix(self: *TerminalStream, bytes: []const u8) TerminalFeedError!usize {
        const state = &self.terminal.stream_state;
        const param_bytes = state.parser.consumeCsiParamPrefix(bytes);
        if (param_bytes != 0) return param_bytes;
        const count = state.parser.plainApcPayloadPrefix(bytes);
        errdefer {
            state.abortMultipart(self.terminal.allocator);
            if (self.terminal.kitty_write) |writer| writer.fail(.EIO);
            state.parser.reset();
            state.dcs.reset();
            state.string.reset();
        }
        if (count != 0) try state.string.putSlice(bytes[0..count]);
        return count;
    }

    /// Feeds a complete borrowed slice and merges per-byte mutation summaries.
    fn nextSliceSummary(self: *TerminalStream, bytes: []const u8) TerminalFeedError!TerminalFeedSummary {
        return (try self.consumeSlice(false, bytes)).summary;
    }

    // Relief can remove a head and admit a new packet without changing
    // the count. A resumed action must yield on the same facts as a new one.
    const ServiceBoundary = struct {
        reply_bytes: usize,
        count: u16,
        head_id: ?u64,

        fn reached(before: ServiceBoundary, stream: *const TerminalStream, mutations: MutationSet) bool {
            const vt = stream.terminal;
            if (vt.reply_buffer.len() != before.reply_bytes or stream.synchronized_output.ended) return true;
            if (!mutations.stateChanged()) return false;
            if (vt.consequences.count() != before.count) return true;
            if (before.count == 0) return false;
            const head = vt.consequenceHead() orelse return true;
            return head.id() != before.head_id;
        }
    };

    // Both feed contracts share dispatch, mutation observation and commit.
    // Only the service contract resumes retained input and yields at work
    // boundaries; compile the boundary checks out of whole-slice feeding.
    fn consumeSlice(self: *TerminalStream, comptime service: bool, bytes: []const u8) TerminalFeedError!TerminalFeedProgress {
        self.service_boundary = service;
        var summary: TerminalFeedSummary = .{ .mutations = .{} };
        self.synchronized_output = .{};
        self.synchronized_output_held = self.terminal.synchronizedOutput();
        const before = MutationObservation.capture(self.terminal);
        errdefer self.terminal.completeStreamMutation(&summary.mutations, self.content_mode_changed);
        const boundary: ServiceBoundary = if (service) .{
            .reply_bytes = self.terminal.reply_buffer.len(),
            .count = self.terminal.consequences.count(),
            .head_id = if (self.terminal.consequenceHead()) |head| head.id() else null,
        } else undefined;
        var consumed: usize = 0;
        var input_blocked: ?stream_state_mod.InputBlock = if (service) try self.resumeInput(&summary) else null;
        if (input_blocked == null and (!service or !boundary.reached(self, summary.mutations))) {
            while (consumed < bytes.len) {
                const byte = bytes[consumed];
                if (self.terminal.stream_state.parser.groundPrintableAscii(byte)) {
                    const count = self.nextGroundPrintableAsciiPrefix(bytes[consumed..]);
                    if (count != 0) {
                        summary.mutations.text = true;
                        consumed += count;
                    } else {
                        summary.mutations.merge(try self.nextGroundPrintableAscii(byte));
                        consumed += 1;
                        if (self.terminal.stream_state.pending_input) |pending| {
                            if (!service) return pending.failure;
                            input_blocked = pending.failure;
                            break;
                        }
                    }
                    continue;
                }
                const payload_bytes = try self.consumeParserPrefix(bytes[consumed..]);
                if (payload_bytes != 0) {
                    consumed += payload_bytes;
                    continue;
                }
                const action = try self.nextSummary(bytes[consumed..]);
                summary.mutations.merge(action.mutations);
                consumed += action.byte_count;
                if (self.terminal.stream_state.pending_input) |pending| {
                    if (!service) return pending.failure;
                    input_blocked = pending.failure;
                    break;
                }
                if (service and boundary.reached(self, action.mutations)) break;
            }
        }
        before.mergeInto(MutationObservation.capture(self.terminal), &summary.mutations);
        self.terminal.completeStreamMutation(&summary.mutations, self.content_mode_changed);
        summary.synchronized_output = self.synchronized_output;
        return .{
            .summary = summary,
            .consumed = consumed,
            .input_blocked = input_blocked,
            .consequence_pressure_relieved = self.consequence_pressure_relieved,
        };
    }

    // Only service callers can resume an already decoded operation.
    fn resumeInput(self: *TerminalStream, summary: *TerminalFeedSummary) TerminalFeedError!?stream_state_mod.InputBlock {
        var input_blocked: ?stream_state_mod.InputBlock = null;
        if (self.terminal.stream_state.pending_input) |pending| {
            const changed = switch (pending.work) {
                .clipboard_byte => |byte| {
                    self.terminal.stream_state.pending_input = null;
                    const action = try self.nextSummary(&.{byte});
                    std.debug.assert(action.byte_count == 1);
                    summary.mutations.merge(action.mutations);
                    return self.terminal.inputBlockReason();
                },
                .kitty_packet, .clipboard_packet => {
                    const action: parser_mod.Action = if (pending.work == .kitty_packet)
                        .apc_end
                    else
                        .{ .osc_dispatch = .{ .kitty_clipboard = .{ .payload = pending.work.clipboard_packet, .term = .st } } };
                    self.terminal.stream_state.pending_input = null;
                    summary.mutations.merge(try self.applyRecordedAction(action));
                    return self.terminal.inputBlockReason();
                },
                .rect_copy => |request| self.terminal.screen_state.active().copyRect(request) catch |failure| blocked: {
                    self.terminal.stream_state.pending_input.?.failure = failure;
                    input_blocked = failure;
                    break :blocked false;
                },
                .codepoint => |value| self.terminal.screen_state.active().writeCodepointGrowing(value) catch |failure| blocked: {
                    self.terminal.stream_state.pending_input.?.failure = failure;
                    input_blocked = failure;
                    break :blocked false;
                },
                .line_feed => |operation| resumed: {
                    applyInputLineFeed(self.terminal, operation) catch |failure| {
                        self.terminal.stream_state.pending_input.?.failure = failure;
                        input_blocked = failure;
                        break :resumed false;
                    };
                    break :resumed true;
                },
                .scroll_up => |remaining| scrolled: {
                    const progress = applyInputScrollUp(self.terminal, remaining);
                    if (progress.blocked) |failure| {
                        self.terminal.stream_state.pending_input.?.work = .{ .scroll_up = remaining - progress.completed };
                        self.terminal.stream_state.pending_input.?.failure = failure;
                        input_blocked = failure;
                    }
                    break :scrolled progress.completed != 0;
                },
                .archive_display => |remaining| archived: {
                    const progress = applyDisplayArchive(self.terminal, remaining);
                    if (progress.blocked) |failure| {
                        self.terminal.stream_state.pending_input.?.work = .{ .archive_display = remaining - progress.completed };
                        self.terminal.stream_state.pending_input.?.failure = failure;
                        input_blocked = failure;
                        break :archived progress.completed != 0;
                    }
                    break :archived eraseCompleteDisplay(self.terminal, false) or progress.completed != 0;
                },
                .repeat => |remaining| repeated: {
                    const progress = self.terminal.screen_state.active().repeatPrecedingGrowing(remaining);
                    if (progress.blocked) |failure| {
                        self.terminal.stream_state.pending_input.?.work = .{ .repeat = remaining - progress.completed };
                        self.terminal.stream_state.pending_input.?.failure = failure;
                        input_blocked = failure;
                    }
                    break :repeated progress.completed != 0;
                },
                .sized_text => |sized| written: {
                    const progress = writeSizedTextGrowing(self.terminal, sized.payload, sized.offset);
                    if (progress.blocked) |failure| {
                        self.terminal.stream_state.pending_input.?.work = .{ .sized_text = .{ .payload = sized.payload, .offset = progress.next_offset } };
                        self.terminal.stream_state.pending_input.?.failure = failure;
                        input_blocked = failure;
                    }
                    break :written progress.changed;
                },
            };
            summary.mutations.text = changed;
            self.synchronized_output.trailing_effect = self.synchronized_output.trailing_effect or changed;
            if (input_blocked == null) self.terminal.stream_state.pending_input = null;
        }
        return input_blocked;
    }

    fn applyOrdinarySgr(
        self: *TerminalStream,
        params: []const i32,
        separators: parser_mod.CsiSeparatorList,
        omitted: u32,
    ) bool {
        const screen = self.terminal.screen_state.active();
        return if (params.len == 3 and
            separators.eql(parser_mod.CsiSeparatorList.empty) and
            (params[0] == 38 or params[0] == 48) and params[1] == 5)
            @call(.always_inline, Screen.applyIndexedColor, .{ screen, params[2], params[0] == 38 })
        else
            @call(.always_inline, Screen.applySgr, .{
                screen,
                screenSgrOperands(params, separators, omitted),
            });
    }

    // Plain CUP/HVP and SGR already have exact Screen owners. Keep these
    // common actions on that direct semantic path instead of rebuilding the
    // same parser event through the general routing vocabulary.
    fn applyDirectOrdinaryCsi(self: *TerminalStream, csi: parser_mod.CsiAction) ?EventEffect {
        if (csi.private or csi.leader != 0 or csi.intermediates_len != 0) return null;
        const params = csi.params[0..csi.count];
        switch (csi.final) {
            'H', 'f' => {
                const pos = csiCursorCoordinates(params) orelse return .{
                    .changed = false,
                    .suppress_owner_fallback = true,
                };
                const changed = self.terminal.screen_state.active().moveCursorPosition(
                    pos.row,
                    pos.col,
                );
                return .{
                    .changed = changed,
                    .suppress_owner_fallback = true,
                };
            },
            'm' => {
                const changed = self.applyOrdinarySgr(params, csi.separators, csi.omitted);
                return .{
                    .changed = changed,
                    .mutations = .{ .text = changed },
                };
            },
            else => return null,
        }
    }

    fn applyAction(self: *TerminalStream, action: parser_mod.Action) TerminalFeedError!EventEffect {
        return switch (action) {
            .print => |cp| self.applyPrint(cp),
            .execute => |ctrl| self.applyExecute(ctrl),
            .invalid => try self.applyEvent(.invalid_sequence),
            .csi_dispatch => |csi| self.applyDirectOrdinaryCsi(csi) orelse try self.applyEvent(.{ .style_change = .{
                .final = csi.final,
                .params = csi.params[0..csi.count],
                .separators = csi.separators,
                .param_count = csi.count,
                .leader = csi.leader,
                .private = csi.private,
                .intermediates = csi.intermediates[0..csi.intermediates_len],
                .intermediates_len = csi.intermediates_len,
                .numeric_overflow = csi.numeric_overflow,
                .omitted = csi.omitted,
                .trailing_separator = csi.trailing_separator,
            } }),
            .osc_dispatch => |osc| try self.applyEvent(.{ .osc = osc }),
            .iterm_multipart_cancel => cancel: {
                self.terminal.stream_state.discardMultipart(self.terminal.allocator);
                break :cancel discardedStringControl();
            },
            .kitty_clipboard_cancel => if (self.terminal.kitty_write != null or self.terminal.hasPendingKittyClipboard())
                try self.applyEvent(.{ .osc = .{ .kitty_clipboard = .{ .payload = "", .term = .st } } })
            else
                discardedStringControl(),
            .screen_title => |title| try self.applyEvent(.{ .screen_title = title }),
            .apc_start => self.startString(.apc),
            .apc_put => |byte| self.putString(byte),
            .apc_end => self.endString(),
            .apc_cancel => self.cancelString(),
            .dcs_hook => |hook| self.startDcs(hook),
            .dcs_put => |byte| self.putDcs(byte),
            .dcs_unhook => self.endDcs(),
            .dcs_cancel => self.cancelDcs(),
            .pm_start => self.startString(.pm),
            .pm_put => |byte| self.putString(byte),
            .pm_end => self.endString(),
            .pm_cancel => self.cancelString(),
            .sos_start => self.startString(.sos),
            .sos_put => |byte| self.putString(byte),
            .sos_end => self.endString(),
            .sos_cancel => self.cancelString(),
            .esc_dispatch => |esc| self.applyEsc(esc),
        };
    }

    fn applyPrint(self: *TerminalStream, cp: u21) TerminalFeedError!EventEffect {
        // Parser `.print` owns GL printable bytes plus DEL; Unicode/Latin-1
        // decoded print scalars are never C0 controls. Supported charset
        // mapping can preserve a GL byte or raise it to a Unicode scalar, but
        // cannot lower a printable GL byte below 0x20.
        std.debug.assert(cp >= 0x20);
        const mapped = self.mapCodepoint(cp);
        if (mapped < 0x7f and self.terminal.screen_state.active().tryWritePlainAscii(@intCast(mapped))) {
            return .{ .changed = true, .mutations = .{ .text = true } };
        }
        if (mapped == 0x7f) {
            self.terminal.screen_state.active().writeText(&.{0x7f});
            return .{ .changed = true, .mutations = .{ .text = true } };
        }
        const changed = self.terminal.screen_state.active().writeCodepointGrowing(mapped) catch |failure| {
            std.debug.assert(self.terminal.stream_state.pending_input == null);
            self.terminal.stream_state.pending_input = .{ .work = .{ .codepoint = mapped }, .failure = failure };
            return .{ .changed = false };
        };
        return .{
            .changed = changed,
            .mutations = .{ .text = changed },
        };
    }

    fn applyExecute(self: *TerminalStream, ctrl: u8) TerminalFeedError!EventEffect {
        switch (ctrl) {
            0x0D => {
                self.terminal.screen_state.active().applyScreen(.carriage_return);
                return .{
                    .changed = true,
                    .suppress_owner_fallback = true,
                };
            },
            0x0E, 0x0F, 0x8E, 0x8F => {
                const slot: u8 = switch (ctrl) {
                    0x0E => 1,
                    0x0F => 0,
                    0x8E => 2,
                    0x8F => 3,
                    // zig-audit: acknowledge unreachable
                    // reason: The surrounding validation and exhaustive state machine exclude this branch; reaching it would prove an internal invariant violation.
                    else => unreachable,
                };
                const changed = if (ctrl == 0x8E or ctrl == 0x8F)
                    self.terminal.charset.selectSingleShift(slot)
                else
                    self.terminal.charset.selectGl(slot);
                return .{
                    .changed = changed,
                };
            },
            else => return try self.applyEvent(.{ .control = ctrl }),
        }
    }

    fn applyEsc(self: *TerminalStream, esc: parser_mod.EscAction) TerminalFeedError!EventEffect {
        if (esc.intermediates_len == 1) {
            switch (esc.intermediates[0]) {
                '(', ')', '*', '+' => {
                    const slot: u8 = switch (esc.intermediates[0]) {
                        '(' => 0,
                        ')' => 1,
                        '*' => 2,
                        '+' => 3,
                        // zig-audit: acknowledge unreachable
                        // reason: The surrounding validation and exhaustive state machine exclude this branch; reaching it would prove an internal invariant violation.
                        else => unreachable,
                    };
                    const changed = self.terminal.charset.configureCharset(slot, esc.final);
                    return .{
                        .changed = changed,
                    };
                },
                '#' => {
                    const active = self.terminal.screen_state.active();
                    const changed = switch (esc.final) {
                        '3' => active.applyLineGeometry(.double_height_top),
                        '4' => active.applyLineGeometry(.double_height_bottom),
                        '5' => active.applyLineGeometry(.single_width),
                        '6' => active.applyLineGeometry(.double_width),
                        '8' => active.alignmentDisplay(),
                        else => return try self.applyEvent(.{ .esc_dispatch = esc }),
                    };
                    return .{ .changed = changed };
                },
                '%' => {
                    const latin1 = switch (esc.final) {
                        '@' => true,
                        'G' => false,
                        else => return try self.applyEvent(.{ .esc_dispatch = esc }),
                    };
                    return .{
                        .changed = self.terminal.stream_state.parser.selectLatin1(latin1),
                    };
                },
                else => {},
            }
        }
        if (esc.intermediates_len == 0) {
            const changed = switch (esc.final) {
                'n' => self.terminal.charset.selectGl(2),
                'o' => self.terminal.charset.selectGl(3),
                '~' => self.terminal.charset.selectGr(1),
                '}' => self.terminal.charset.selectGr(2),
                '|' => self.terminal.charset.selectGr(3),
                'N' => self.terminal.charset.selectSingleShift(2),
                'O' => self.terminal.charset.selectSingleShift(3),
                else => return try self.applyEvent(.{ .esc_dispatch = esc }),
            };
            return .{ .changed = changed };
        }
        return try self.applyEvent(.{ .esc_dispatch = esc });
    }

    fn applyEvent(self: *TerminalStream, event: parser_mod.Event) TerminalFeedError!EventEffect {
        if (event == .osc and event.osc == .kitty_text_size) {
            if (routeParserEvent(event)) |semantic| {
                if (semantic == .text_size) {
                    const payload = semantic.text_size.payload;
                    const progress = writeSizedTextGrowing(self.terminal, payload, 0);
                    if (progress.blocked) |failure| {
                        std.debug.assert(self.terminal.stream_state.pending_input == null);
                        self.terminal.stream_state.pending_input = .{
                            .work = .{ .sized_text = .{ .payload = payload, .offset = progress.next_offset } },
                            .failure = failure,
                        };
                    }
                    return .{ .changed = progress.changed, .mutations = .{ .text = progress.changed } };
                }
            }
        }
        if (event == .style_change and event.style_change.final == 'b') {
            if (routeParserEvent(event)) |semantic| {
                if (semantic == .repeat_preceding) {
                    const requested = @max(semantic.repeat_preceding, 1);
                    const progress = self.terminal.screen_state.active().repeatPrecedingGrowing(requested);
                    if (progress.blocked) |failure| {
                        std.debug.assert(self.terminal.stream_state.pending_input == null);
                        self.terminal.stream_state.pending_input = .{
                            .work = .{ .repeat = requested - progress.completed },
                            .failure = failure,
                        };
                    }
                    return .{ .changed = progress.completed != 0, .mutations = .{ .text = progress.completed != 0 } };
                }
            }
        }
        return try applyParserEvent(self, event);
    }

    fn startDcs(self: *TerminalStream, hook: parser_mod.DcsHook) TerminalFeedError!EventEffect {
        const reserved = synchronizedDcsMode(hook.final, hook.params[0..hook.count], hook.intermediates[0..hook.intermediates_len]) != null;
        try self.terminal.stream_state.dcs.start(hook, if (reserved) .discard else .retain);
        return .{
            .changed = false,
        };
    }

    fn putDcs(self: *TerminalStream, byte: u8) TerminalFeedError!EventEffect {
        try self.terminal.stream_state.dcs.put(byte);
        return .{
            .changed = false,
        };
    }

    fn endDcs(self: *TerminalStream) TerminalFeedError!EventEffect {
        const state = &self.terminal.stream_state;
        if (state.dcs.didOverflow()) {
            state.dcs.reset();
            return discardedStringControl();
        }
        if (state.dcs.isSixel()) {
            defer state.dcs.reset();
            return self.applySixel(state.dcs.payload(), state.dcs.parameters());
        }
        const event = state.dcs.event();
        defer state.dcs.reset();
        return try applyParserEvent(self, event);
    }

    fn applySixel(self: *TerminalStream, payload: []const u8, params: []const i32) TerminalFeedError!EventEffect {
        if (params.len > 3) return discardedStringControl();
        for (params) |param| if (param < 0) return discardedStringControl();
        const p1: u16 = if (params.len > 0) @intCast(params[0]) else 0;
        const pan: u3 = switch (p1) {
            2 => 5,
            3, 4 => 3,
            7, 8, 9 => 1,
            else => 2,
        };
        const transparent = params.len > 1 and params[1] == 1;
        var image = sixel.decode(self.terminal.allocator, payload, .{
            .pan = pan,
            .pad = 1,
            .transparent = transparent,
        }) catch |failure| switch (failure) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid, error.Unsupported, error.Quota => return discardedStringControl(),
        };
        defer image.deinit(self.terminal.allocator);
        const screen = self.terminal.screen_state.active();
        const cell_size = screen.cellPixelSize() orelse return discardedStringControl();
        const bank = graphicsBank(self.terminal);
        const row = if (self.terminal.modes.sixel_display_mode)
            graphicsScreenOrigin(self.terminal)
        else
            graphicsScreenOrigin(self.terminal) + screen.cursor.row;
        const col: u16 = if (self.terminal.modes.sixel_display_mode) 0 else screen.cursor.col;
        const advance = self.terminal.graphics.admitDecoded(
            image.pixels,
            image.width,
            image.height,
            bank,
            row,
            col,
            cell_size.width,
            cell_size.height,
            null,
        ) catch return discardedStringControl();
        image.pixels = &.{};
        if (!self.terminal.modes.sixel_display_mode) {
            const saved_col = screen.cursor.col;
            var remaining = advance.rows -| 1;
            while (remaining != 0) : (remaining -= 1) {
                const scrolls = screen.cursor.row == screen.scrollBottom();
                const before = graphicsScreenOrigin(self.terminal);
                screen.lineFeed();
                if (scrolls) {
                    const graphics_changed = alignGraphicsAfterLineFeed(self.terminal, screen, before);
                    std.debug.assert(!graphics_changed or self.terminal.graphics.generation() != 0);
                }
            }
            screen.cursor.col = @min(saved_col, screen.lineRightBoundary(screen.cursor.row));
            screen.wrap_pending = false;
        }
        return .{ .changed = true };
    }

    fn cancelDcs(self: *TerminalStream) EventEffect {
        self.terminal.stream_state.dcs.reset();
        return discardedStringControl();
    }

    fn startString(self: *TerminalStream, kind: StringPayloadKind) EventEffect {
        self.terminal.stream_state.string.start(kind);
        return discardedStringControl();
    }

    fn putString(self: *TerminalStream, byte: u8) TerminalFeedError!EventEffect {
        try self.terminal.stream_state.string.put(byte);
        return discardedStringControl();
    }

    fn endString(self: *TerminalStream) TerminalFeedError!EventEffect {
        const capture = &self.terminal.stream_state.string;
        if (capture.didOverflow()) {
            if (capture.isKittyGraphics()) self.terminal.graphics.cancel(graphicsBank(self.terminal));
            capture.reset();
            return discardedStringControl();
        }
        if (capture.isKittyGraphics()) {
            defer if (self.terminal.stream_state.pending_input == null) capture.reset();
            const changed = applyKittyGraphicsPacket(self.terminal, capture.payload()[1..]) catch |failure| switch (failure) {
                error.ReplyPressure => {
                    if (!self.service_boundary) return error.ReplyLimit;
                    std.debug.assert(self.terminal.stream_state.pending_input == null);
                    self.terminal.stream_state.pending_input = .{ .work = .kitty_packet, .failure = error.ReplyLimit };
                    return discardedStringControl();
                },
                else => |other| return other,
            };
            return .{ .changed = changed };
        }
        const payload: consequences.StringInput = .{
            .kind = capture.payloadKind(),
            .payload = capture.payload(),
        };
        defer capture.reset();
        return .{
            .changed = try applySemanticWithPressure(self, .{ .string_payload = payload }),
        };
    }

    fn cancelString(self: *TerminalStream) EventEffect {
        const capture = &self.terminal.stream_state.string;
        if (capture.isKittyGraphics()) self.terminal.graphics.cancel(graphicsBank(self.terminal));
        capture.reset();
        return discardedStringControl();
    }

    fn mapCodepoint(self: *TerminalStream, cp: u21) u21 {
        return self.terminal.charset.mapCodepoint(cp);
    }
};

fn discardedStringControl() EventEffect {
    return .{
        .changed = false,
    };
}

fn applyKittyGraphicsPacket(terminal: *Terminal, packet: []const u8) GraphicsEventError!bool {
    const response_reserve: usize = 96;
    // Only known queue headroom failures are retryable. Formatting and
    // allocation failures remain exceptional, never replayed after dispatch.
    const bank = graphicsBank(terminal);
    if (terminal.graphics.mayRespond(packet, bank)) {
        if (terminal.reply_buffer.bytes().len >
            replies.max_bytes - response_reserve)
            return error.ReplyPressure;
        try terminal.reply_buffer.ensureUnusedCapacity(response_reserve);
    }
    const active = terminal.screen_state.activeConst();

    const row: u64 = if (bank == .alternate)
        active.cursor.row
    else
        @as(u64, active.historyRowBase()) + active.historyCount() + active.cursor.row;
    const cell = active.cellPixelSize();
    // A scoped borrowed view supplies the same canonical text-derived
    // virtual-parent location to geometry deletion that native rendering
    // already uses. It is never persisted by the graphics Plane.
    var observed: GraphicsAnchorContext = .{ .images = terminal.images(0) };
    const anchors: graphics_mod.Plane.AnchorSource = .{ .context = &observed, .resolve = resolveGraphicsVirtualAnchor };
    const result = try terminal.graphics.commandWithAnchors(
        packet,
        bank,
        if (bank == .alternate) 0 else @as(u64, active.historyRowBase()) + active.historyCount(),
        row,
        active.cursor.col,
        if (cell) |value| value.width else 1,
        if (cell) |value| value.height else 1,
        anchors,
        &terminal.properties.colors,
    );
    if (result.feature_query) |query| {
        if (result.quiet != 0) return false;
        // Feature reports are read-only and their complete reply is reserved
        // *after* computing its precise length, before appending any bytes.
        // The ordinary image path keeps its separate 96-byte reservation.
        // Large but bounded placement-key replies are formatted only on this
        // uncommon read-only path, never retained in normal graphics state.
        var features_buf: [256]u8 = undefined;
        const features = try graphics_mod.formatFeatureQuery(query, &features_buf);
        var id_buf: [16]u8 = undefined;
        const id_text = std.fmt.bufPrint(&id_buf, "i={d}", .{result.response_id.?}) catch
            return error.ReplyLimit;
        const required: usize = "\x1b_G".len + id_text.len + features.len + ";OK\x1b\\".len;
        if (required > replies.max_bytes -| terminal.reply_buffer.bytes().len) return error.ReplyPressure;
        try terminal.reply_buffer.ensureUnusedCapacity(@intCast(required));
        const before = terminal.reply_buffer.len();
        errdefer terminal.reply_buffer.truncate(before);
        try terminal.reply_buffer.append("\x1b_G");
        try terminal.reply_buffer.append(id_text);
        try terminal.reply_buffer.append(features);
        try terminal.reply_buffer.append(";OK\x1b\\");
        return true;
    }
    const respond = result.failure != null or result.response_id != null or
        result.response_number != null or result.response_frame != null;
    const suppressed = result.quiet == 2 or (result.quiet == 1 and result.failure == null);
    if (respond and !suppressed) {
        // The preflight reserves the complete worst case (four u32
        // fields and the longest stable error token). Emit fields in
        // one ordered lane, including number-only error responses.
        var packet_buf: [response_reserve]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&packet_buf);
        writer.writeAll("\x1b_G") catch return error.ReplyLimit;
        var first = true;
        for ([_]struct { key: u8, value: ?u32 }{
            .{ .key = 'i', .value = result.response_id },
            .{ .key = 'I', .value = result.response_number },
            .{ .key = 'p', .value = result.response_placement },
            .{ .key = 'r', .value = result.response_frame },
        }) |field| {
            if (field.value) |value| {
                if (!first) writer.writeByte(',') catch return error.ReplyLimit;
                writer.print("{c}={d}", .{ field.key, value }) catch return error.ReplyLimit;
                first = false;
            }
        }
        writer.print(";{s}\x1b\\", .{if (result.failure) |failure| failure.bytes() else "OK"}) catch return error.ReplyLimit;
        try terminal.reply_buffer.append(writer.buffered());
    }

    const cursor_changed = if (result.cursor_advance) |advance|
        applyImageCursorAdvance(terminal, advance)
    else
        false;
    return result.changed or cursor_changed or (respond and !suppressed);
}

const GraphicsAnchorContext = struct {
    images: Terminal.Images,
    cache: Terminal.Images.VirtualParentCache = .{},
};

fn resolveGraphicsVirtualAnchor(context: graphics_mod.Plane.AnchorContext, index: u16) ?graphics_mod.Plane.Anchor {
    // zig-audit: acknowledge ptr_cast
    // reason: This callback's context is exactly the borrowed Terminal.Images value provided by applyKittyGraphicsPacket.
    // zig-audit: acknowledge align_cast
    // reason: The local Images variable is correctly aligned and remains live for the synchronous graphics command.
    const projection: *GraphicsAnchorContext = @ptrCast(@alignCast(context));
    return projection.cache.get(&projection.images, index);
}

// Select inline multipart before the opaque caller-consequence lane. No
// partial image, reply or consequence is published by staging operations.
fn applyItermFileTransfer(vt: *Terminal, payload: []const u8) SemanticEventError!bool {
    const state = &vt.stream_state;
    if (std.mem.startsWith(u8, payload, "MultipartFile=")) {
        switch (iterm_control.inlineFileHeader(payload)) {
            .selected => |options| {
                state.beginMultipart(vt.allocator, options);
                return false;
            },
            .unsupported => {
                state.discardMultipart(vt.allocator);
                return false;
            },
            .other => state.openOpaqueMultipart(vt.allocator),
        }
    } else if (std.mem.startsWith(u8, payload, "File=")) {
        state.abortMultipart(vt.allocator);
    } else if (state.multipart != .legacy) {
        if (std.mem.startsWith(u8, payload, "FilePart=")) {
            try state.appendMultipart(vt.allocator, payload["FilePart=".len..]);
            return false;
        }
        if (std.mem.eql(u8, payload, "FileEnd")) {
            if (state.multipart != .selected) return false;
            const transfer = &state.multipart.selected;
            defer state.discardMultipart(vt.allocator);
            return applyItermInlinePng(vt, .{ .options = transfer.options, .encoded = transfer.encoded.items });
        }
        // Only the exact bare FileEnd completes the selected lane.
        state.discardMultipart(vt.allocator);
        return false;
    }
    try vt.consequences.retainFileTransfer(.iterm2_1337, payload);
    return true;
}

// A selected iTerm inline file owns decoded PNG pixels directly in VT.
// No filesystem action or opaque download consequence follows rejection.
fn applyItermInlinePng(vt: *Terminal, request: iterm_control.InlinePng) error{OutOfMemory}!bool {
    const encoded = request.encoded;
    if (encoded.len == 0 or encoded.len % 4 != 0) return false;
    const active = vt.screen_state.activeConst();
    const cell = active.cellPixelSize() orelse return false;
    const decoder = std.base64.standard.Decoder;
    const byte_count = decoder.calcSizeForSlice(encoded) catch return false;
    const file = try vt.allocator.alloc(u8, byte_count);
    defer vt.allocator.free(file);
    decoder.decode(file, encoded) catch return false;
    const decoded = png.decode(vt.allocator, file) catch |failure| switch (failure) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid, error.Unsupported, error.Quota => return false,
    };
    var admitted = false;
    defer if (!admitted) vt.allocator.free(decoded.pixels);
    const destination = resolveItermDestination(request.options, .{
        .width = decoded.width,
        .height = decoded.height,
    }, cell.width, cell.height, active.cols, active.rows) orelse return false;
    const before = vt.graphics.generation();
    const advance = vt.graphics.admitDecoded(
        decoded.pixels,
        decoded.width,
        decoded.height,
        graphicsBank(vt),
        graphicsScreenOrigin(vt) + active.cursor.row,
        active.cursor.col,
        cell.width,
        cell.height,
        destination,
    ) catch return false;
    admitted = true;
    return applyImageCursorAdvance(vt, advance) or vt.graphics.generation() != before;
}

// Resolve iTerm units against the full session extent, not the cursor's
// remaining columns. Explicit boxes outside that bound fail before admission;
// a native-size auto/auto image may instead shrink to fit. Keep the requested
// box distinct from the drawn pixels so cursor movement does not depend on fit.
fn resolveItermDestination(
    options: iterm_control.InlineOptions,
    source: graphics_mod.PixelExtent,
    cell_width: u32,
    cell_height: u32,
    cols: u16,
    rows: u16,
) ?graphics_mod.DecodedDestination {
    const screen: graphics_mod.PixelExtent = .{
        .width = @intCast(@min(@as(u64, cols) * cell_width, std.math.maxInt(u32))),
        .height = @intCast(@min(@as(u64, rows) * cell_height, std.math.maxInt(u32))),
    };
    const width = options.width.resolve(cell_width, cols);
    const height = options.height.resolve(cell_height, rows);
    if (screen.width == 0 or screen.height == 0) return null;
    if (width == null and height == null) {
        const box = if (source.width > screen.width or source.height > screen.height)
            source.fitInside(screen)
        else
            source;
        return .{ .box = box, .preserve_aspect = false };
    }
    if (width) |value| if (value == 0 or value > screen.width) return null;
    if (height) |value| if (value == 0 or value > screen.height) return null;
    const box_width = width orelse @max(1, height.? * source.width / source.height);
    const box_height = height orelse @max(1, width.? * source.height / source.width);
    if (box_width > screen.width or box_height > screen.height) return null;
    return .{
        .box = .{ .width = @intCast(box_width), .height = @intCast(box_height) },
        .preserve_aspect = options.preserve_aspect and width != null and height != null,
    };
}

fn applyImageCursorAdvance(
    terminal: *Terminal,
    advance: graphics_mod.CursorAdvance,
) bool {
    const screen = terminal.screen_state.active();
    const cursor_before = screen.cursor;
    const wrap_before = screen.wrap_pending;
    var graphics_changed = false;

    var remaining = advance.rows -| 1;
    while (remaining != 0) : (remaining -= 1) {
        const scrolls = screen.cursor.row == screen.scrollBottom();
        const before = graphicsScreenOrigin(terminal);
        screen.lineFeed();
        if (scrolls)
            graphics_changed = alignGraphicsAfterLineFeed(terminal, screen, before) or graphics_changed;
    }
    const column_changed = advance.cols != 0 and
        screen.moveCursor(.{ .cursor_forward = advance.cols });
    return graphics_changed or column_changed or !std.meta.eql(cursor_before, screen.cursor) or
        wrap_before != screen.wrap_pending;
}

test "discarded string controls stream without retaining payload bytes" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 2);
    defer terminal.deinit();
    var stream = TerminalStream.init(&terminal);

    try stream.nextSlice("\x1b_G");
    try stream.nextSlice(&@as([8192]u8, @splat('x')));
    try stream.nextSlice("\x1b\\");
    try stream.nextSlice("\x1b^");
    try stream.nextSlice(&@as([8192]u8, @splat('y')));
    try stream.nextSlice("\x1b\\");
    try stream.nextSlice("\x1bX");
    try stream.nextSlice(&@as([8192]u8, @splat('z')));
    try stream.nextSlice("\x1b\\");
    try stream.nextSlice("\x1b]2;");
    try stream.nextSlice(&@as([8192]u8, @splat('t')));
    try stream.nextSlice("\x07");
    try stream.nextSlice("\x1bPp");
    try stream.nextSlice(&@as([8192]u8, @splat('d')));
    try stream.nextSlice("\x1b\\");
    try stream.nextSlice("ok");

    const view = terminal.semanticView(0);
    try std.testing.expectEqual(@as(u21, 'o'), view.cellAt(0, 0));
    try std.testing.expectEqual(@as(u21, 'k'), view.cellAt(0, 1));
}

test "interaction state copies every mode that directs caller interaction" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();

    const initial = terminal.interactionState();
    try std.testing.expect(!initial.application_cursor_keys);
    try std.testing.expect(!initial.bracketed_paste);
    try std.testing.expectEqual(input.MouseTrackingMode.off, initial.mouse_tracking);

    const configured = try terminal.feed(
        "\x1b[2h" ++
            "\x1b[20h" ++
            "\x1b[?1h" ++
            "\x1b=" ++
            "\x1b[>4;2m" ++
            "\x1b[>4;1f" ++
            "\x1b[=31u" ++
            "\x1b[?1036h" ++
            "\x1b[?1337h" ++
            "\x1b[?2004h" ++
            "\x1b[?1004h" ++
            "\x1b[?1003h" ++
            "\x1b[?1016h" ++
            "\x1b[?19997h" ++
            "\x1b[?1007h" ++
            "\x1b[?5522h" ++
            "\x1b[?2048h" ++
            "\x1b[>2p",
    );
    try std.testing.expect(configured.stateChanged());
    const state = terminal.interactionState();
    try std.testing.expect(state.keyboard_action_mode);
    try std.testing.expect(state.newline_mode);
    try std.testing.expect(state.application_cursor_keys);
    try std.testing.expect(state.application_keypad);
    try std.testing.expectEqual(@as(i8, 2), state.modify_other_keys);
    try std.testing.expectEqual(@as(u16, 1), state.key_format_resource_4);
    try std.testing.expectEqual(@as(u8, 31), state.kitty_keyboard_flags);
    try std.testing.expect(state.meta_sends_escape);
    try std.testing.expect(state.report_key_up);
    try std.testing.expect(state.bracketed_paste);
    try std.testing.expect(state.focus_reporting);
    try std.testing.expectEqual(input.MouseTrackingMode.any_event, state.mouse_tracking);
    try std.testing.expectEqual(input.MouseProtocol.sgr_pixel, state.mouse_protocol);
    try std.testing.expect(state.termios_signals);
    try std.testing.expect(state.alternate_scroll);
    try std.testing.expect(state.paste_events);
    try std.testing.expect(state.inband_resize_notifications);
    try std.testing.expectEqual(@as(u2, 2), state.pointer_mode);
}

test "xterm pointer mode retains the clamped protocol resource value" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();

    try std.testing.expectEqual(@as(u2, 1), terminal.modes.pointer_mode);
    try std.testing.expect((try terminal.feed("\x1b[>2p")).stateChanged());
    try std.testing.expectEqual(@as(u2, 2), terminal.modes.pointer_mode);
    try std.testing.expect((try terminal.feed("\x1b[>9p")).stateChanged());
    try std.testing.expectEqual(@as(u2, 3), terminal.modes.pointer_mode);
    try std.testing.expect((try terminal.feed("\x1b[>p")).stateChanged());
    try std.testing.expectEqual(@as(u2, 1), terminal.modes.pointer_mode);
}

test "text extraction reports impossible retained codepoints exactly" {
    var terminal = try Terminal.init(std.testing.allocator, 1, 1);
    defer terminal.deinit();
    const range: Terminal.TextRange = .{
        .start = .{ .row = 0, .col = 0 },
        .end = .{ .row = 0, .col = 0 },
    };

    terminal.screen_state.primary.cells.?[0].codepoint = 0x110000;
    try std.testing.expectError(
        error.CodepointTooLarge,
        terminal.copyText(std.testing.allocator, range, std.math.maxInt(usize)),
    );
    terminal.screen_state.primary.cells.?[0].codepoint = 0xD800;
    try std.testing.expectError(
        error.Utf8CannotEncodeSurrogateHalf,
        terminal.copyText(std.testing.allocator, range, std.math.maxInt(usize)),
    );
}

// =============================================================================
// Restoration payloads, savepoints, and resize state
// =============================================================================

const RestoredCursorInformation = struct {
    row: u16,
    col: u16,
    reverse: bool,
    blink: bool,
    underline: bool,
    bold: bool,
    wrap_pending: bool,
    origin_mode: bool,
    g0_designation: u8,
};

// Parses the VT300 DECCIR fields that iTerm2 applies while validating the
// complete four-slot designation suffix before any terminal mutation.
fn parseCursorInformation(payload: []const u8) ?RestoredCursorInformation {
    var fields: [10][]const u8 = undefined;
    var parts = std.mem.splitScalar(u8, payload, ';');
    for (&fields) |*field| field.* = parts.next() orelse return null;
    if (parts.next() != null) return null;

    const row = parsePresentationCoordinate(fields[0]) orelse return null;
    const col = parsePresentationCoordinate(fields[1]) orelse return null;
    if (parseDecimalPresentationField(fields[2]) == null) return null;
    if (fields[3].len != 1 or fields[4].len != 1 or fields[5].len != 1 or fields[8].len != 1)
        return null;

    const rendition = fields[3][0];
    if (rendition & 0xf0 != 0x40) return null;
    if (parseDecimalPresentationField(fields[6]) == null or
        parseDecimalPresentationField(fields[7]) == null) return null;

    var designation_offset: usize = 0;
    var g0_designation: u8 = 0;
    for (0..4) |slot| {
        const designation = consumePresentationDesignation(fields[9], &designation_offset) orelse return null;
        if (slot == 0) g0_designation = designation;
    }
    if (designation_offset != fields[9].len or g0_designation == '%') return null;

    return .{
        .row = row,
        .col = col,
        .reverse = rendition & 8 != 0,
        .blink = rendition & 4 != 0,
        .underline = rendition & 2 != 0,
        .bold = rendition & 1 != 0,
        .wrap_pending = fields[5][0] & 8 != 0,
        .origin_mode = fields[5][0] & 1 != 0,
        .g0_designation = g0_designation,
    };
}

fn parsePresentationCoordinate(field: []const u8) ?u16 {
    const value = parseDecimalPresentationField(field) orelse return null;
    return @intCast(@min(value -| 1, std.math.maxInt(u16)));
}

fn parseDecimalPresentationField(field: []const u8) ?u32 {
    return std.fmt.parseInt(u32, field, 10) catch null;
}

fn consumePresentationDesignation(payload: []const u8, offset: *usize) ?u8 {
    if (offset.* >= payload.len) return null;
    const byte = payload[offset.*];
    if (byte == '%' and offset.* + 1 < payload.len and payload[offset.* + 1] == '5') {
        offset.* += 2;
        return '%';
    }
    if (byte != 'B' and byte != '0') return null;
    offset.* += 1;
    return byte;
}

const CursorSavepoint = struct {
    row: u16 = 0,
    col: u16 = 0,
    style: Screen.CursorStyle = Screen.default_cursor_style,
    visible: bool = true,
};

// Stores cursor presentation, rendition, charset, origin, and wrap state for one screen-bank save slot.
const Savepoint = struct {
    valid: bool = false,
    reflow_on_resize: bool = false,
    cursor: CursorSavepoint = .{},
    current_attrs: Screen.CellAttrs = Screen.default_cell_attrs,
    reverse_screen_mode: bool = false,
    origin_mode: bool = false,
    auto_wrap: bool = true,
    wrap_pending: bool = false,
    gl_index: u8 = 0,
    gr_index: u8 = 1,
    designations: [4]u8 = .{ 'B', 'B', 'B', 'B' },

    /// Returns the savepoint to default cursor and charset state.
    fn clear(self: *Savepoint) void {
        self.* = .{};
    }

    /// True when this save slot names the screen's current cursor anchor.
    ///
    /// DECSET 1049 captures exactly this state before switching banks. While
    /// the alternate screen is active, the hidden primary cursor is still
    /// reflowed on resize, so an anchored savepoint can reuse that exact
    /// translated position instead of restoring stale pre-resize coordinates.
    fn followsCursor(self: Savepoint, screen: *const Screen) bool {
        return self.valid and self.reflow_on_resize and
            self.cursor.row == screen.cursor.row and
            self.cursor.col == screen.cursor.col;
    }

    /// Copies the reflowed cursor anchor while preserving saved presentation,
    /// wrap, and mode state. Blank columns beyond retained row content are
    /// advanced from the reflowed content cursor and then clamped to the new
    /// visible page.
    fn followResizedCursor(
        self: *Savepoint,
        screen: *const Screen,
        trailing_blank_columns: u16,
    ) void {
        if (screen.rows == 0 or screen.cols == 0) {
            self.cursor.row = 0;
            self.cursor.col = 0;
            return;
        }
        const linear = @as(u32, screen.cursor.col) + trailing_blank_columns;
        const row_advance = linear / screen.cols;
        self.cursor.row = @intCast(@min(
            @as(u32, screen.cursor.row) + row_advance,
            @as(u32, screen.rows - 1),
        ));
        self.cursor.col = @intCast(linear % screen.cols);
    }
};

// Owns resize implementation state without widening Terminal's public surface
// to Screen or reflow storage.
const PreparedResizeState = struct {
    const CellPixels = struct {
        width: u32,
        height: u32,
    };

    const Replacement = union(enum) {
        full: struct {
            primary: Screen,
            alternate: Screen,
            primary_savepoint_trailing_blank_columns: ?u16,
        },
        geometry_only: struct {
            cell_pixels: ?CellPixels,
        },
    };

    replacement: Replacement,
    replies: replies.Buffer,
    semantic_sequence: u64,
    reply_len: u32,
};

// =============================================================================
// Public Terminal owner
// =============================================================================

/// Owns caller-neutral terminal state and protocol execution.
pub const Terminal = struct {
    // -------------------------------------------------------------------------
    // Public observation and value vocabulary
    // -------------------------------------------------------------------------

    /// Opaque backing owner for one borrowed semantic view.
    ///
    /// Embedders observe rows through SemanticView methods instead of gaining
    /// structural access to the mutable Screen owner retained by Terminal.
    // zig-audit: acknowledge opaque_type
    // reason: This handle intentionally hides its backing owner layout so callers can use only the bounded public lifetime/API.
    pub const SemanticScreen = opaque {};

    /// Borrows a unified history-and-screen view until terminal mutation.
    pub const SemanticView = struct {
        rows: u16,
        cols: u16,
        cursor_row: u16,
        cursor_col: u16,
        cursor_visible: bool,
        cursor_shape: Screen.CursorShape,
        cursor_blink: bool,
        /// Monotonic timestamp captured when the latest absolute-position command parsed.
        cursor_movement_timestamp_ns: u64,
        is_alternate_screen: bool,
        history_offset: u32,
        history_count: u32,
        history_row_base: u32,
        start: u32,
        screen: *const SemanticScreen,

        fn backingScreen(self: *const SemanticView) *const Screen {
            // zig-audit: acknowledge ptr_cast
            // reason: This boundary owns or proves the concrete pointee layout; the cast only adapts it to the C/opaque ABI without changing address or lifetime.
            // zig-audit: acknowledge align_cast
            // reason: The originating allocation/ABI preserves this type alignment; the cast asserts that invariant before recovering the concrete view.
            return @ptrCast(@alignCast(self.screen));
        }

        fn rowSource(self: *const SemanticView, row: u16) RowSource {
            if (self.rows == 0 or row >= self.rows) return .{ .screen = 0 };
            const src_row = self.start + rowIndex(row);
            std.debug.assert(self.start + rowIndex(self.rows) <= self.history_count + rowIndex(self.rows));
            std.debug.assert(src_row >= self.start);
            std.debug.assert(src_row < self.history_count + rowIndex(self.rows));
            if (src_row < self.history_count) return .{ .history = self.history_count - 1 - src_row };
            return .{ .screen = @intCast(@min(src_row - self.history_count, rowIndex(self.rows -| 1))) };
        }

        /// Returns a copied view cell or the default cell for invalid coordinates.
        pub fn cellInfoAt(self: *const SemanticView, row: u16, col: u16) Cell {
            if (self.rows == 0 or row >= self.rows or col >= self.cols) return Screen.default_cell;
            const screen = self.backingScreen();
            return switch (self.rowSource(row)) {
                .history => |recency| screen.historyCellAt(recency, col),
                .screen => |screen_row| @call(.always_inline, Screen.cellInfoAt, .{ screen, screen_row, col }),
            };
        }

        /// Borrows a complete active-screen row until the next terminal mutation.
        /// Invalid coordinates and history rows return null; history may be sparse
        /// and remains available through the copied cell observation methods.
        pub fn rowCells(self: *const SemanticView, row: u16) ?[]const Cell {
            if (row >= self.rows) return null;
            return switch (self.rowSource(row)) {
                .history => null,
                .screen => |screen_row| self.backingScreen().visibleRowCells(screen_row),
            };
        }

        /// Returns the codepoint of one visible cell.
        pub fn cellAt(self: *const SemanticView, row: u16, col: u16) u21 {
            return @intCast(self.cellInfoAt(row, col).codepoint);
        }

        /// Copies one complete lead-cell scalar sequence into caller storage.
        ///
        /// Continuation coordinates resolve to their lead. The slice borrows
        /// `output` and is independent of later terminal mutation.
        pub fn cellScalarsAt(
            self: *const SemanticView,
            row: u16,
            col: u16,
            output: *[24]u21,
        ) []const u21 {
            if (row >= self.rows or col >= self.cols) return &.{};
            const screen = self.backingScreen();
            const cell = self.cellInfoAt(row, col);
            const retained_row = self.start + rowIndex(row);
            if (cell.x > col or cell.y > retained_row) return &.{};
            var retained: [24]u32 = undefined;
            const values = screen.retainedCellScalarsAt(retained_row - cell.y, col - cell.x, &retained);
            for (values, 0..) |value, index| output[index] = @intCast(value);
            return output[0..values.len];
        }

        /// Returns this projected row's non-consuming mutation identity.
        /// History admission preserves the live identity; edits before archival
        /// remain detectable. Compare only within the same terminal/bank/geometry.
        pub fn rowGeneration(self: *const SemanticView, row: u16) ?u64 {
            if (row >= self.rows) return null;
            const screen = self.backingScreen();
            return switch (self.rowSource(row)) {
                .history => |recency| screen.historyRowGeneration(recency),
                .screen => |screen_row| screen.rowGeneration(screen_row),
            };
        }

        /// Returns a live-row BG-source witness, or null for history/invalid rows.
        /// Compare within one terminal/bank/geometry and invalidate on palette/default
        /// changes. While global reverse is enabled, use full-row identities or scan
        /// every observation: foreground rewrites can change the displayed background.
        pub fn rowBackgroundGeneration(self: *const SemanticView, row: u16) ?u64 {
            if (row >= self.rows) return null;
            return switch (self.rowSource(row)) {
                .history => null,
                .screen => |screen_row| self.backingScreen().rowBackgroundGeneration(screen_row),
            };
        }

        /// Returns one visible row's DEC geometry without prescribing caller scaling.
        pub fn lineGeometry(self: *const SemanticView, row: u16) Screen.LineGeometry {
            const screen = self.backingScreen();
            return switch (self.rowSource(row)) {
                .history => |recency| screen.historyLineGeometry(recency),
                .screen => |screen_row| @call(.always_inline, Screen.lineGeometry, .{ screen, screen_row }),
            };
        }

        /// Returns the display depth contributed by one visible row.
        pub fn rowDepth(self: *const SemanticView, row: u16) u32 {
            if (self.rows == 0 or row >= self.rows) return self.history_offset;
            std.debug.assert(self.history_offset <= self.history_count);
            return self.history_offset + rowIndex(self.rows - 1 - row);
        }

        /// Reports whether one visible row continues the preceding logical row.
        pub fn rowWrapped(self: *const SemanticView, row: u16) bool {
            if (row >= self.rows) return false;
            const screen = self.backingScreen();
            return switch (self.rowSource(row)) {
                .history => |recency| screen.historyRowWrapped(recency),
                .screen => |screen_row| screen.rowWrapped(screen_row),
            };
        }
    };
    /// Identifies one cell in stable projected history-and-screen coordinates.
    pub const TextPoint = struct {
        row: i32,
        col: u16,
    };
    /// Identifies an inclusive text range supplied by the embedder.
    pub const TextRange = struct {
        start: TextPoint,
        end: TextPoint,
    };
    /// Reports exact terminal-text extraction failures.
    pub const TextError = CopyError;

    // Caller-neutral consequence vocabulary.

    /// Classifies one retained notification consequence.
    pub const NotificationKind = consequences.NotificationKind;
    /// Borrows one retained notification consequence.
    pub const Notification = consequences.Notification;
    /// Classifies one retained file-transfer consequence.
    pub const FileTransferProtocol = consequences.FileTransferProtocol;
    /// Borrows one retained file-transfer consequence.
    pub const FileTransferPacket = consequences.FileTransferPacket;
    /// Borrows one retained pointer-shape consequence.
    pub const PointerShapeRequest = consequences.PointerShapeRequest;
    /// Classifies one retained DCS consequence.
    pub const DcsPayloadKind = consequences.DcsPayloadKind;
    /// Classifies one retained string-control consequence.
    pub const StringPayloadKind = consequences.StringPayloadKind;
    /// Classifies one retained legacy-control consequence.
    pub const LegacyControlKind = consequences.LegacyControlKind;
    /// Identifies one retained media-copy request.
    pub const MediaCopyRequest = consequences.MediaCopyRequest;
    /// Borrows one retained media-copy consequence.
    pub const MediaCopyOccurrence = consequences.MediaCopyOccurrence;
    /// Borrows one retained DCS consequence.
    pub const DcsPayloadOccurrence = consequences.DcsPayloadOccurrence;
    /// Borrows one retained string-control consequence.
    pub const StringPayloadOccurrence = consequences.StringPayloadOccurrence;
    /// Identifies one retained container request.
    pub const ContainerRequest = consequences.ContainerRequest;
    /// Copies one accepted ordered container request and its monotonic identity.
    pub const ContainerOccurrence = consequences.ContainerOccurrence;
    /// Supplies one caller-owned value for a retained container query.
    pub const ContainerReply = ContainerReplyValue;

    // Construction, feed, and geometry results.

    /// Reports parser, retained-state, and reply failures while feeding PTY bytes.
    pub const FeedError = TerminalFeedError;
    /// Summarizes observable terminal changes from one feed operation.
    pub const FeedSummary = TerminalFeedSummary;
    /// Reports the consumed prefix and merged mutations from a service-bounded feed.
    pub const FeedProgress = TerminalFeedProgress;
    /// Ordered release and trailing-effect facts from canonical parsing.
    pub const SynchronizedOutputProgress = TerminalSynchronizedOutputProgress;
    /// Reports one caller-clocked animation service turn.
    pub const AnimationService = struct {
        /// True when a displayed image or text-ink phase changed.
        changed: bool,
        /// Milliseconds until the next animation boundary, or null when idle.
        next_ms: ?u32,
    };
    /// Reports invalid zero dimensions or allocation failure during construction.
    pub const InitError = error{ InvalidDimensions, OutOfMemory };
    /// Reports invalid dimensions, bounded reply saturation, or allocation failure before resize mutation.
    pub const ResizeError = error{ InvalidDimensions, ReplyLimit, ScalarCapacity, InputPending } ||
        std.mem.Allocator.Error;
    /// Owns a complete fallible resize candidate bound to one Terminal.
    ///
    /// This value is single-owner and non-copying. The referenced Terminal
    /// must remain at a stable address, and must not be mutated by any other
    /// operation, until `commit` or `deinit`. `commit` is single-use,
    /// allocation-free, and infallible. Ordinary deferred `deinit` is safe
    /// both before and after commit.
    pub const PreparedResize = struct {
        terminal: *Terminal,
        state: ?*PreparedResizeState,
        committed: bool = false,

        /// Commits the prepared screen or geometry-only transition and every resize side effect exactly once.
        pub fn commit(self: *PreparedResize) void {
            if (self.committed or !self.terminal.resize_prepared)
                // zig-audit: acknowledge panic
                // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
                @panic("prepared resize is no longer live");
            const state = self.state orelse
                // zig-audit: acknowledge panic
                // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
                @panic("prepared resize has no candidate");
            if (self.terminal.semantic_sequence != state.semantic_sequence or
                self.terminal.reply_buffer.len() != state.reply_len)
                // zig-audit: acknowledge panic
                // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
                @panic("terminal mutated during prepared resize");
            switch (state.replacement) {
                .full => |replacement| {
                    var primary = replacement.primary;
                    var alternate = replacement.alternate;
                    std.mem.swap(Screen, &self.terminal.screen_state.primary, &primary);
                    std.mem.swap(Screen, &self.terminal.screen_state.alternate, &alternate);
                    primary.deinit(self.terminal.allocator);
                    alternate.deinit(self.terminal.allocator);
                    if (replacement.primary_savepoint_trailing_blank_columns) |trailing_blank_columns|
                        self.terminal.primary_savepoint.followResizedCursor(
                            &self.terminal.screen_state.primary,
                            trailing_blank_columns,
                        );
                    const replacement_primary = &self.terminal.screen_state.primary;
                    const replacement_alternate = &self.terminal.screen_state.alternate;
                    const primary_changed = self.terminal.graphics.retainBankBounds(
                        .primary,
                        replacement_primary.historyRowBase(),
                        @as(u64, replacement_primary.historyCount()) + replacement_primary.rows,
                        replacement_primary.cols,
                    );
                    const alternate_changed = self.terminal.graphics.retainBankBounds(
                        .alternate,
                        0,
                        replacement_alternate.rows,
                        replacement_alternate.cols,
                    );
                    std.debug.assert(!primary_changed or self.terminal.graphics.generation() != 0);
                    std.debug.assert(!alternate_changed or self.terminal.graphics.generation() != 0);
                },
                .geometry_only => |replacement| {
                    if (replacement.cell_pixels) |cell|
                        self.terminal.screen_state.setCellPixelSize(cell.width, cell.height);
                },
            }
            var old_replies = state.replies;
            std.mem.swap(
                replies.Buffer,
                &self.terminal.reply_buffer,
                &old_replies,
            );
            old_replies.deinit();
            advanceIdentity(&self.terminal.semantic_sequence);
            self.terminal.content_sequence = self.terminal.semantic_sequence;
            self.terminal.allocator.destroy(state);
            self.state = null;
            self.terminal.resize_prepared = false;
            self.committed = true;
        }

        /// Discards uncommitted candidate ownership and ends the mutation exclusion.
        pub fn deinit(self: *PreparedResize) void {
            if (self.state) |state| {
                switch (state.replacement) {
                    .full => |*replacement| {
                        replacement.primary.deinit(self.terminal.allocator);
                        replacement.alternate.deinit(self.terminal.allocator);
                    },
                    .geometry_only => {},
                }
                state.replies.deinit();
                self.terminal.allocator.destroy(state);
            }
            self.state = null;
            if (!self.committed) self.terminal.resize_prepared = false;
            self.committed = true;
        }
    };

    // Caller interaction and protocol reply vocabulary.

    /// Reports a zero cell-pixel dimension before any screen mutation.
    pub const CellPixelSizeError = error{InvalidDimensions};
    /// Copies one nonzero caller-provided terminal cell size in logical pixels.
    pub const CellPixelSize = struct {
        width: u32,
        height: u32,
    };
    /// Selects one caller-observed color-scheme preference for a Kitty notification.
    pub const ColorSchemePreference = enum {
        dark,
        light,
    };
    /// Reports stale query identity, allocation failure, or bounded reply saturation.
    pub const ColorPreferenceReplyError = replies.AppendError || error{StaleColorPreferenceQuery};
    /// Borrows validated shell-integration identity from one state snapshot.
    pub const ShellIntegration = ItermShellIntegration;
    /// Copies one retained shell mark while borrowing immutable metadata bytes.
    pub const ShellMark = struct {
        generation: u64 = 0,
        kind: u8 = 0,
        status: ?i32 = null,
        metadata: []const u8 = &.{},
    };
    /// Borrows the latest child-reported directory bytes and their URI-or-path interpretation.
    pub const WorkingDirectory = WorkingDirectoryReport;
    /// Reports stale or non-query identity, allocation failure, or bounded OSC 22 reply saturation.
    pub const PointerShapeReplyError = replies.AppendError || error{ ConsequenceLimit, StalePointerShape, PointerShapeReplyMismatch };
    /// Exposes one parsed ordered Kitty OSC 72 command.
    pub const DragDropCommand = DragDropCommandView;
    /// Selects one bounded Kitty OSC 72 failure reason.
    pub const DragDropError = enum {
        invalid,
        permission,
        io,
        resource,

        fn bytes(self: DragDropError) []const u8 {
            return switch (self) {
                .invalid => "EINVAL",
                .permission => "EPERM",
                .io => "EIO",
                .resource => "EMFILE",
            };
        }
    };
    /// Exposes one typed caller-to-child Kitty OSC 72 event.
    pub const DragDropEvent = DragDropEventValue;
    /// Reports bounded OSC 72 event construction failure.
    pub const DragDropEventError = error{ OutOfMemory, ConsequenceLimit, ReplyLimit, InvalidArgument };
    /// Copies the terminal modes that direct caller-originated interaction.
    ///
    /// This is a semantic value, not borrowed mode storage. It contains the
    /// state consulted by key, mouse, focus, paste, raw-byte signal, pointer,
    /// and explicit resize interaction so embedders can explain the next
    /// transition without reconstructing escape-sequence history.
    pub const InteractionState = struct {
        keyboard_action_mode: bool,
        auto_repeat: bool,
        newline_mode: bool,
        application_cursor_keys: bool,
        application_keypad: bool,
        modify_other_keys: i8,
        key_format_resource_4: u16,
        kitty_keyboard_flags: u8,
        meta_sends_escape: bool,
        report_key_up: bool,
        bracketed_paste: bool,
        focus_reporting: bool,
        mouse_tracking: input.MouseTrackingMode,
        mouse_protocol: input.MouseProtocol,
        termios_signals: bool,
        alternate_scroll: bool,
        paste_events: bool,
        inband_resize_notifications: bool,
        pointer_mode: u2,
    };
    /// Exposes which caller mouse events the terminal currently requests.
    pub const MouseTrackingMode = input.MouseTrackingMode;
    /// Exposes the currently negotiated mouse-report byte protocol.
    pub const MouseProtocol = input.MouseProtocol;
    /// Exposes the typed caller-input vocabulary accepted by encodeInput.
    pub const InputEvent = input.Event;
    /// Exposes named physical keys whose terminal identity is not Unicode text.
    pub const NamedKey = input.KeyName;
    /// Classifies modifier-only keys without duplicating host policy.
    pub const isModifierKey = input.isModifier;
    /// Identifies keypad keys that may carry printable text.
    pub const isPrintableKeypadKey = input.isPrintableKeypad;
    /// Validates Unicode physical-key identities before input encoding.
    pub const Key = input.InputKey;
    /// Exposes one physical-key transition action.
    pub const KeyAction = input.Action;
    /// Exposes the complete keyboard/mouse modifier state.
    pub const InputModifier = input.Modifier;
    /// Exposes one mouse event class.
    pub const MouseEventKind = input.MouseEventKind;
    /// Exposes one mouse button identity.
    pub const MouseButton = input.MouseButton;
    /// Bounds committed text carried by one physical-key event.
    pub const maximum_key_text_bytes = input.max_text_bytes;
    /// Bounds one committed text-only event, not a physical key.
    pub const maximum_committed_text_bytes = input.max_committed_text_bytes;
    /// Validates committed text before ownership transfer and bounds its wire size.
    pub const committedTextCapacity = input.committedTextCapacity;
    /// Provides caller-owned fixed scratch storage for allocation-free input encoding.
    pub const InputScratch = input.Scratch;
    /// Bounds legacy key bytes while always leaving room for Meta escape prefixing.
    pub const maximum_legacy_key_bytes = @sizeOf(InputScratch) - 1;
    /// Returns encoded input with explicit borrowed-or-owned byte lifetime.
    pub const EncodedInput = input.Encoded;
    /// Exposes allocation-free framing captured once for a streaming paste.
    pub const PasteFraming = input.PasteFraming;
    /// Reports paste construction or bounded locator-report retention failure.
    pub const InputError = input.PasteError || replies.AppendError ||
        error{ InvalidUtf8, InvalidText, KeyTextLimit };
    /// Reports stale identity, allocation, or bounded reply saturation without consuming a clipboard query.
    pub const ClipboardReplyError = replies.AppendError || error{ ConsequenceLimit, StaleClipboardRequest };
    /// Caller-selected MIME read reply errors; failed steps retain identity.
    pub const KittyReadReplyError = ClipboardReplyError || error{InvalidClipboardResponse};
    /// Caller-owned scratch for inspecting one retained MIME read.
    pub const KittyReadScratch = clipboard_mod.KittyReadScratch;
    /// Decoded requested MIME names borrowed from caller scratch.
    pub const KittyReadRequest = clipboard_mod.KittyReadRequest;
    /// One caller-approved MIME read response step.
    pub const KittyReadReply = clipboard_mod.KittyReadReply;
    /// Caller-selected clipboard location and write response vocabulary.
    pub const KittyLocation = clipboard_mod.KittyLocation;
    /// Reports staging, ready, ignored or aborted write progress.
    pub const KittyWriteProgress = clipboard_mod.KittyWriteProgress;
    /// Final status supplied by the embedding clipboard owner.
    pub const KittyWriteStatus = clipboard_mod.KittyWriteStatus;
    /// Failure-only status for refused or cancelled writes.
    pub const KittyWriteFailure = clipboard_mod.KittyWriteFailure;
    /// Owns completed MIME bytes until caller deinit.
    pub const KittyWriteData = clipboard_mod.KittyWriteData;
    /// Borrows the prepared write result without copying payloads.
    pub const KittyWriteView = clipboard_mod.KittyWriteView;
    /// Reports a reply prefix larger than the currently retained byte count.
    pub const ReplyConsumeError = error{InvalidReplyCount};
    /// Reports stale or mismatched caller state, allocation failure, or bounded reply saturation.
    pub const ContainerReplyError = replies.AppendError || error{ ConsequenceLimit, StaleContainerRequest, ContainerReplyMismatch };
    /// Exposes one borrowed OSC 52 operation or Kitty OSC 5522 packet.
    pub const ClipboardRequest = ClipboardRequestView;
    /// Identifies one retained color-preference query.
    pub const ColorPreferenceQuery = struct {
        id: u64,
    };
    /// Identifies one accepted BEL control.
    pub const Bell = struct {
        id: u64,
    };
    /// Exposes one ordered legacy terminal-mode transition.
    pub const LegacyControl = LegacyControlOccurrence;
    /// Borrows exactly one caller-neutral terminal consequence.
    pub const Consequence = union(enum) {
        clipboard: ClipboardRequest,
        notification: consequences.Notification,
        program_status: consequences.ProgramStatusOccurrence,
        pointer_shape: consequences.PointerShapeRequest,
        file_transfer: consequences.FileTransferPacket,
        drag_drop: DragDropCommand,
        container: consequences.ContainerOccurrence,
        color_preference_query: ColorPreferenceQuery,
        bell: Bell,
        legacy_control: LegacyControl,
        media_copy: consequences.MediaCopyOccurrence,
        dcs: consequences.DcsPayloadOccurrence,
        string_control: consequences.StringPayloadOccurrence,

        /// True when exact-head consumption requires a matching typed reply or decline.
        /// Pointer-shape queries request a reply but may instead be consumed by policy.
        pub fn requiresReply(self: Consequence) bool {
            return switch (self) {
                .clipboard => |value| value.kind == .query or value.read_started or value.write_owned,
                .container => |value| isContainerQuery(value.request),
                .color_preference_query => true,
                .notification, .program_status, .pointer_shape, .file_transfer, .drag_drop, .bell, .legacy_control, .media_copy, .dcs, .string_control => false,
            };
        }

        /// Returns the process-lifetime occurrence identity.
        pub fn id(self: Consequence) u64 {
            return switch (self) {
                .clipboard => |value| value.generation,
                .notification => |value| value.generation,
                .program_status => |value| value.generation,
                .pointer_shape => |value| value.generation,
                .file_transfer => |value| value.generation,
                .drag_drop => |value| value.generation,
                .container => |value| value.generation,
                .color_preference_query => |value| value.id,
                .bell => |value| value.id,
                .legacy_control => |value| value.generation,
                .media_copy => |value| value.generation,
                .dcs => |value| value.generation,
                .string_control => |value| value.generation,
            };
        }
    };
    /// Reports stale occurrence identity or a consequence requiring a reply.
    pub const ConsumeConsequenceError = error{ StaleConsequence, ReplyRequired };

    // Presentation and image vocabulary.

    /// Uses the canonical copied terminal RGB value.
    pub const Rgb = Screen.Rgb;
    /// Uses the canonical default, indexed, or RGB cell color.
    pub const Color = Screen.Color;
    /// Uses the semantic terminal-color class without exposing storage layout.
    pub const ColorKind = Screen.ColorKind;
    /// Uses the canonical complete cell attribute value.
    pub const CellAttrs = Screen.CellAttrs;
    /// Borrows one complete terminal cell.
    pub const Cell = Screen.Cell;
    /// Uses the canonical terminal underline style.
    pub const UnderlineStyle = Screen.UnderlineStyle;
    /// Uses the canonical terminal baseline displacement.
    pub const Baseline = Screen.Baseline;
    /// Uses the canonical ECMA-48 enclosure style.
    pub const Enclosure = Screen.Enclosure;
    /// Uses the canonical resolved cursor shape.
    pub const CursorShape = Screen.CursorShape;
    /// Configured cursor baseline; program controls remain authoritative.
    pub const CursorStyle = Screen.CursorStyle;
    /// Uses one row's DEC presentation geometry.
    pub const LineGeometry = Screen.LineGeometry;
    /// Copies the palette, dynamic defaults, cursor colors, and screen-wide
    /// reverse state used to resolve terminal visual values.
    pub const Presentation = struct {
        palette: [256]Terminal.Rgb,
        foreground: Terminal.Rgb,
        background: Terminal.Rgb,
        bold: ?Terminal.Rgb,
        cursor: ?Terminal.Rgb,
        cursor_text: ?Terminal.Rgb,
        selection_background: ?Terminal.Rgb,
        selection_foreground: ?Terminal.Rgb,
        /// Retained visual-bell preference; no host flash is implied.
        visual_bell: ?Terminal.Rgb = null,
        /// Borrowed by host presentation; the VT parser never blends cells.
        transparent_background: [8]?properties.TransparentBackgroundColor = @splat(null),
        reverse_screen: bool,
    };

    fn defaultPresentation() Presentation {
        const colors = properties.ColorState{};
        return .{
            .palette = colors.palette,
            .foreground = colors.foreground,
            .background = colors.background,
            .bold = colors.bold,
            .cursor = null,
            .cursor_text = null,
            .selection_background = null,
            .selection_foreground = null,
            .reverse_screen = false,
        };
    }

    /// One VT-owned RGB/opacity color-match entry; the host owns its pixels.
    pub const TransparentBackgroundColor = properties.TransparentBackgroundColor;
    /// Complete copied host-configured color baseline, separate from program changes and stacks.
    pub const ColorDefaults = properties.ColorState;

    /// Host-selected OSC color-query precision; defaults to xterm's 16 bits.
    pub const ColorReplyWidth = replies.ColorReplyWidth;

    /// Provides the canonical default terminal cell attributes.
    pub const default_cell_attrs = Screen.default_cell_attrs;
    /// Provides the immutable terminal palette and dynamic-color defaults.
    pub const default_presentation = defaultPresentation();
    /// Bounds one retained OSC 8 hyperlink target in bytes.
    pub const maximum_hyperlink_uri_bytes = properties.hyperlink_target_max_bytes;
    /// Bounds stable one-based OSC 8 hyperlink identities.
    pub const maximum_hyperlinks = properties.hyperlink_target_max_count;
    /// Borrows one immutable decoded terminal image.
    pub const Image = graphics_mod.ImageView;
    /// Bounds one decoded RGBA image retained by the canonical terminal.
    pub const maximum_image_bytes = graphics_mod.max_image_bytes;
    /// Bounds total decoded graphics storage retained by one terminal.
    pub const maximum_image_storage_bytes = graphics_mod.max_storage_bytes;
    /// Bounds either decoded image dimension.
    pub const maximum_image_dimension = graphics_mod.max_dimension;
    /// Bounds retained image identities.
    pub const maximum_images = graphics_mod.max_images;
    /// Bounds retained image placements.
    pub const maximum_image_placements = graphics_mod.max_placements;
    /// Copies one image placement resolved into the visible terminal view.
    pub const ImagePlacement = struct {
        /// Resolves retained image content.
        image_id: u32,
        /// Distinguishes placement churn.
        generation: u64,
        /// Identifies the visible terminal-view row.
        row: u16,
        /// Identifies the physical terminal column.
        col: u16,
        /// Selects the first decoded source column.
        source_x: u32,
        /// Selects the first decoded source row.
        source_y: u32,
        /// Counts selected decoded source columns.
        source_width: u32,
        /// Counts selected decoded source rows.
        source_height: u32,
        /// Horizontal pixel offset from the placement anchor, including fit padding.
        cell_x: u32,
        /// Vertical pixel offset from the placement anchor, including fit padding.
        cell_y: u32,
        /// Counts destination pixels horizontally.
        pixel_width: u32,
        /// Counts destination pixels vertically.
        pixel_height: u32,
        /// Orders the image relative to terminal text.
        z: i32,
    };
    /// Opaque backing owner for one borrowed image observation.
    // zig-audit: acknowledge opaque_type
    // reason: This handle intentionally hides its backing owner layout so callers can use only the bounded public lifetime/API.
    pub const ImagePlane = opaque {};

    /// Borrows coherent image-plane state until terminal mutation.
    pub const Images = struct {
        plane: *const ImagePlane,
        bank: graphics_mod.Bank,
        view: SemanticView,
        visible_row_start: u64,
        rows: u16,
        semantic_generation: u64,
        generation: u64,
        content_generation: u64,
        cell_pixel_width: u32,
        cell_pixel_height: u32,

        fn backingPlane(self: *const Images) *const graphics_mod.Plane {
            // zig-audit: acknowledge ptr_cast
            // reason: This boundary owns or proves the concrete pointee layout; the cast only adapts it to the C/opaque ABI without changing address or lifetime.
            // zig-audit: acknowledge align_cast
            // reason: The originating allocation/ABI preserves this type alignment; the cast asserts that invariant before recovering the concrete view.
            return @ptrCast(@alignCast(self.plane));
        }

        /// Returns the dense retained image count.
        pub fn imageCount(self: *const Images) usize {
            return self.backingPlane().image_count;
        }

        /// Borrows one retained image.
        pub fn image(self: *const Images, index: usize) ?Image {
            return self.backingPlane().image(index);
        }

        /// Returns the bounded retained/projection placement index space.
        pub fn placementCount(self: *const Images) usize {
            const plane = self.backingPlane();
            const room = maximum_image_placements -| plane.placement_count;
            return plane.placement_count + @min(self.virtualRunCount(), room);
        }

        /// Copies one physical or Unicode-placeholder placement visible in the current view.
        pub fn placement(self: *const Images, index: usize) ?ImagePlacement {
            const plane = self.backingPlane();
            if (index < plane.placement_count) {
                const value = plane.placement(index) orelse return null;
                if (value.virtual or value.bank != self.bank) return null;
                const root = plane.placementRoot(index) orelse return null;
                const anchor = if (root.virtual_index) |virtual_index| blk: {
                    const base = self.virtualParentAnchor(virtual_index) orelse return null;
                    break :blk graphics_mod.Plane.Anchor{ .row = base.row + root.offset.row, .col = base.col + root.offset.col };
                } else root.offset;
                if (anchor.row < self.visible_row_start or
                    anchor.row >= @as(i128, self.visible_row_start) + self.rows) return null;
                return .{
                    .image_id = value.image_id,
                    .generation = value.generation,
                    .row = @intCast(anchor.row - self.visible_row_start),
                    .col = std.math.cast(u16, anchor.col) orelse return null,
                    .source_x = value.source_x,
                    .source_y = value.source_y,
                    .source_width = value.source_width,
                    .source_height = value.source_height,
                    .cell_x = value.cell_x,
                    .cell_y = value.cell_y,
                    .pixel_width = value.pixel_width,
                    .pixel_height = value.pixel_height,
                    .z = value.z,
                };
            }
            return self.virtualRun(index - plane.placement_count);
        }

        /// Streams actual visible placements once, without charging invisible
        /// other-bank prototypes to the caller's final-command budget.
        /// This preserves the native placeholder scanner across successive
        /// reads instead of rescanning the cell lattice for every index.
        const VirtualParentCache = struct {
            entries: [64]struct { identity: u64 = 0, anchor: ?graphics_mod.Plane.Anchor = null } = @splat(.{}),
            next_slot: u6 = 0,

            fn get(self: *VirtualParentCache, projection: *const Images, index: u16) ?graphics_mod.Plane.Anchor {
                // A deletion can compact the Plane while the command's
                // scoped projection remains borrowed. Cache by stable ref
                // identity, never by the recyclable dense placement index.
                const parent = projection.backingPlane().placement(index) orelse return null;
                if (!parent.virtual or parent.bank != projection.bank or parent.identity == 0) return null;
                for (&self.entries) |entry| {
                    if (entry.identity == parent.identity) return entry.anchor;
                }
                const resolved = projection.virtualParentAnchor(index);
                self.entries[self.next_slot] = .{ .identity = parent.identity, .anchor = resolved };
                self.next_slot +%= 1;
                return resolved;
            }
        };

        /// Streams physical and Unicode-projected graphics from one borrowed
        /// view with an ephemeral bounded virtual-parent anchor memo.
        pub const PlacementIterator = struct {
            /// The final-command destination Y may be negative when a tall
            /// physical image's anchor precedes the selected history viewport.
            pub const VisiblePlacement = struct { placement: ImagePlacement, top: i128, left: i128 };
            images: *const Images,
            physical_index: usize = 0,
            virtual_row: u16 = 0,
            scanner: ?PlaceholderRunScanner = null,
            /// One-iterator view-derived memo; never retained by Plane or a
            /// later output cut. Common fanout shares a single text scan.
            virtual_cache: VirtualParentCache = .{},

            fn parentAnchor(self: *PlacementIterator, index: u16) ?graphics_mod.Plane.Anchor {
                return self.virtual_cache.get(self.images, index);
            }

            /// Copies the next visible physical or projected virtual placement.
            pub fn next(self: *PlacementIterator) ?VisiblePlacement {
                const plane = self.images.backingPlane();
                while (self.physical_index < plane.placement_count) {
                    const index = self.physical_index;
                    self.physical_index += 1;
                    const physical = plane.placement(index) orelse continue;
                    if (physical.virtual or physical.bank != self.images.bank) continue;
                    const root = plane.placementRoot(index) orelse continue;
                    const anchor = if (root.virtual_index) |virtual_index| blk: {
                        const base = self.parentAnchor(virtual_index) orelse continue;
                        break :blk graphics_mod.Plane.Anchor{ .row = base.row + root.offset.row, .col = base.col + root.offset.col };
                    } else root.offset;
                    const row_offset: i128 = anchor.row - @as(i128, self.images.visible_row_start);
                    const pixel_top = row_offset * self.images.cell_pixel_height + physical.cell_y;
                    const pixel_bottom = pixel_top + physical.pixel_height;
                    const viewport_bottom: i128 = @as(i128, self.images.rows) * self.images.cell_pixel_height;
                    if (pixel_bottom <= 0 or pixel_top >= viewport_bottom) continue;
                    const pixel_left: i128 = anchor.col * self.images.cell_pixel_width + physical.cell_x;
                    const viewport_right: i128 = @as(i128, self.images.view.cols) * self.images.cell_pixel_width;
                    if (pixel_left >= viewport_right or pixel_left + physical.pixel_width <= 0) continue;
                    const relative_row: u16 = if (row_offset < 0) 0 else std.math.cast(u16, row_offset) orelse continue;
                    return .{
                        .placement = .{
                            .image_id = physical.image_id,
                            .generation = physical.generation,
                            .row = relative_row,
                            // A negative partially visible anchor has no u16
                            // terminal column, but left retains its exact signed
                            // pixel location for the graphics command consumer.
                            .col = std.math.cast(u16, anchor.col) orelse 0,
                            .source_x = physical.source_x,
                            .source_y = physical.source_y,
                            .source_width = physical.source_width,
                            .source_height = physical.source_height,
                            .cell_x = physical.cell_x,
                            .cell_y = physical.cell_y,
                            .pixel_width = physical.pixel_width,
                            .pixel_height = physical.pixel_height,
                            .z = physical.z,
                        },
                        .top = pixel_top,
                        .left = pixel_left,
                    };
                }
                if (!plane.hasVirtualPlacement(self.images.bank)) return null;
                while (self.virtual_row < self.images.view.rows) {
                    if (self.scanner == null)
                        self.scanner = PlaceholderRunScanner.init(self.images, self.virtual_row);
                    if (self.scanner) |*scanner| {
                        while (scanner.next()) |run| {
                            if (self.images.projectVirtualRun(run)) |placed| {
                                const top: i128 = @as(i128, placed.row) * self.images.cell_pixel_height + placed.cell_y;
                                const left: i128 = @as(i128, placed.col) * self.images.cell_pixel_width + placed.cell_x;
                                if (top >= @as(i128, self.images.rows) * self.images.cell_pixel_height or
                                    top + placed.pixel_height <= 0 or
                                    left >= @as(i128, self.images.view.cols) * self.images.cell_pixel_width or
                                    left + placed.pixel_width <= 0) continue;
                                return .{ .placement = placed, .top = top, .left = left };
                            }
                        }
                    }
                    self.virtual_row += 1;
                    self.scanner = null;
                }
                return null;
            }
        };

        /// Borrows one linear traversal of all visible graphics placements.
        /// A caller enforces its own command limit on the number returned.
        pub fn placementIterator(self: *const Images) PlacementIterator {
            return .{ .images = self };
        }

        const Placeholder = struct {
            image_low: u32 = 0,
            placement_id: u32 = 0,
            image_high_one_based: u16 = 0,
            image_row_one_based: u16 = 0,
            image_col_one_based: u16 = 0,
        };

        fn placeholderColorId(color: Color) u32 {
            return switch (color.colorKind()) {
                .default => 0,
                .indexed => color.colorValue() & 0xff,
                .rgb, .rgba => color.colorValue() & 0xffffff,
            };
        }

        fn placeholderAt(self: *const Images, row: u16, col: u16) ?Placeholder {
            var scalars: [24]u21 = undefined;
            const values = self.view.cellScalarsAt(row, col, &scalars);
            if (values.len == 0 or values[0] != kitty_placeholders.placeholder) return null;
            const cell = self.view.cellInfoAt(row, col);
            return .{
                .image_low = placeholderColorId(cell.attrs.fg),
                .placement_id = placeholderColorId(cell.attrs.underline_color),
                .image_row_one_based = if (values.len > 1) kitty_placeholders.oneBased(values[1]) else 0,
                .image_col_one_based = if (values.len > 2) kitty_placeholders.oneBased(values[2]) else 0,
                .image_high_one_based = if (values.len > 3) kitty_placeholders.oneBased(values[3]) else 0,
            };
        }

        fn virtualRunCount(self: *const Images) usize {
            // Cell placeholders cannot project without a prototype in this
            // bank. Ordinary images must not make each retained image's
            // visibility test scan the entire terminal cell lattice.
            if (!self.backingPlane().hasVirtualPlacement(self.bank)) return 0;
            var count: usize = 0;
            var row: u16 = 0;
            while (row < self.view.rows) : (row += 1) {
                var scanner = PlaceholderRunScanner.init(self, row);
                while (scanner.next()) |run| {
                    if (self.projectVirtualRun(run) != null) count += 1;
                    if (count >= maximum_image_placements) return count;
                }
            }
            return count;
        }

        fn virtualRun(self: *const Images, requested_index: usize) ?ImagePlacement {
            if (!self.backingPlane().hasVirtualPlacement(self.bank)) return null;
            var current: usize = 0;
            var row: u16 = 0;
            while (row < self.view.rows) : (row += 1) {
                var scanner = PlaceholderRunScanner.init(self, row);
                while (scanner.next()) |run| {
                    const projected = self.projectVirtualRun(run) orelse continue;
                    if (current == requested_index) return projected;
                    current += 1;
                }
            }
            return null;
        }

        const PlaceholderRun = struct {
            screen_row: u16,
            screen_col: u16,
            image_id: u32,
            placement_id: u32,
            image_row: u16,
            image_col: u16,
            columns: u16,
        };

        /// Returns the canonical text-derived location of one invisible
        /// prototype. Kitty's virtual anchor is the independent minimum X/Y
        /// across all matching placeholders, not a stored cursor position.
        /// Uses the same indexed-color/diacritic scanner as ordinary virtual
        /// image projection and only the caller-selected history viewport.
        fn virtualParentAnchor(self: *const Images, parent_index: u16) ?graphics_mod.Plane.Anchor {
            const plane = self.backingPlane();
            const parent = plane.placement(parent_index) orelse return null;
            if (!parent.virtual or parent.bank != self.bank) return null;
            var anchor: ?graphics_mod.Plane.Anchor = null;
            var row: u16 = 0;
            while (row < self.view.rows) : (row += 1) {
                var scanner = PlaceholderRunScanner.init(self, row);
                while (scanner.next()) |run| {
                    const prototype = plane.virtualPrototype(self.bank, run.image_id, run.placement_id) orelse continue;
                    if (prototype.placement_identity != parent.identity or self.projectVirtualRun(run) == null) continue;
                    const candidate = graphics_mod.Plane.Anchor{ .row = @as(i128, self.visible_row_start) + run.screen_row, .col = run.screen_col };
                    if (anchor) |*previous| {
                        previous.row = @min(previous.row, candidate.row);
                        previous.col = @min(previous.col, candidate.col);
                    } else anchor = candidate;
                }
            }
            return anchor;
        }

        const PlaceholderRunScanner = struct {
            images: *const Images,
            row: u16,
            col: u16 = 0,
            run_start: u16 = 0,
            run_length: u16 = 0,
            previous: Placeholder = .{},

            fn init(owner: *const Images, row: u16) PlaceholderRunScanner {
                return .{ .images = owner, .row = row };
            }

            fn next(self: *PlaceholderRunScanner) ?PlaceholderRun {
                while (self.col <= self.images.view.cols) {
                    const at_end = self.col == self.images.view.cols;
                    const current = if (!at_end) self.images.placeholderAt(self.row, self.col) else null;
                    var value = current orelse Placeholder{};
                    const continues = self.run_length != 0 and current != null and
                        value.image_low == self.previous.image_low and
                        value.placement_id == self.previous.placement_id and
                        (value.image_row_one_based == 0 or value.image_row_one_based == self.previous.image_row_one_based) and
                        (value.image_col_one_based == 0 or value.image_col_one_based == self.previous.image_col_one_based + 1) and
                        (value.image_high_one_based == 0 or value.image_high_one_based == self.previous.image_high_one_based);
                    if (continues) {
                        self.run_length += 1;
                        value.image_row_one_based = @max(self.previous.image_row_one_based, 1);
                        value.image_col_one_based = self.previous.image_col_one_based + 1;
                        value.image_high_one_based = @max(self.previous.image_high_one_based, 1);
                        self.previous = value;
                        self.col += 1;
                        continue;
                    }
                    if (self.run_length != 0) {
                        const completed = self.completedRun();
                        self.run_length = 0;
                        if (current != null) self.startRun(value);
                        self.col += 1;
                        // A malformed run is not the end of the row. The
                        // scanner must preserve the following run already
                        // started at the boundary.
                        if (completed) |run| return run;
                        continue;
                    }
                    if (current != null) self.startRun(value);
                    self.col += 1;
                }
                return null;
            }

            fn startRun(self: *PlaceholderRunScanner, placeholder_value: Placeholder) void {
                var value = placeholder_value;
                self.run_start = self.col;
                self.run_length = 1;
                if (value.image_col_one_based == 0) value.image_col_one_based = 1;
                if (value.image_row_one_based == 0) value.image_row_one_based = 1;
                if (value.image_high_one_based == 0) value.image_high_one_based = 1;
                self.previous = value;
            }

            fn completedRun(self: *const PlaceholderRunScanner) ?PlaceholderRun {
                if (self.previous.image_high_one_based == 0 or self.previous.image_high_one_based > 256 or
                    self.previous.image_col_one_based < self.run_length or self.previous.image_row_one_based == 0)
                    return null;
                const image_id = self.previous.image_low |
                    (@as(u32, self.previous.image_high_one_based - 1) << 24);
                return .{
                    .screen_row = self.row,
                    .screen_col = self.run_start,
                    .image_id = image_id,
                    .placement_id = self.previous.placement_id,
                    .image_row = self.previous.image_row_one_based - 1,
                    .image_col = self.previous.image_col_one_based - self.run_length,
                    .columns = self.run_length,
                };
            }
        };

        fn collectAnimationVisibility(
            self: *const Images,
            output: *[maximum_images]bool,
        ) void {
            const plane = self.backingPlane();
            // The same clipped iterator owns physical, virtual and relative
            // visibility. Retention alone never authorizes a frame tick.
            var iterator = self.placementIterator();
            while (iterator.next()) |visible| {
                for (0..plane.image_count) |image_index| {
                    if (plane.images[image_index].id != visible.placement.image_id) continue;
                    output[image_index] = true;
                    break;
                }
            }
        }

        fn projectVirtualRun(self: *const Images, run: PlaceholderRun) ?ImagePlacement {
            if (self.cell_pixel_width == 0 or self.cell_pixel_height == 0) return null;
            const prototype = self.backingPlane().virtualPrototype(self.bank, run.image_id, run.placement_id) orelse return null;
            if (prototype.cols == 0 or prototype.rows == 0 or prototype.image_width == 0 or prototype.image_height == 0)
                return null;

            const box_width = @as(f64, @floatFromInt(@as(u64, prototype.cols) * self.cell_pixel_width));
            const box_height = @as(f64, @floatFromInt(@as(u64, prototype.rows) * self.cell_pixel_height));
            const image_width = @as(f64, @floatFromInt(prototype.image_width));
            const image_height = @as(f64, @floatFromInt(prototype.image_height));
            var scale: f64 = undefined;
            var x_offset: f64 = 0;
            var y_offset: f64 = 0;
            if (image_width * box_height > image_height * box_width) {
                scale = box_width / image_width;
                y_offset = (box_height - image_height * scale) / 2.0;
            } else {
                scale = box_height / image_height;
                x_offset = (box_width - image_width * scale) / 2.0;
            }
            if (!(scale > 0)) return null;

            var source_x = (@as(f64, @floatFromInt(@as(u64, run.image_col) * self.cell_pixel_width)) - x_offset) / scale;
            var source_y = (@as(f64, @floatFromInt(@as(u64, run.image_row) * self.cell_pixel_height)) - y_offset) / scale;
            var source_width = @as(f64, @floatFromInt(@as(u64, run.columns) * self.cell_pixel_width)) / scale;
            var source_height = @as(f64, @floatFromInt(self.cell_pixel_height)) / scale;
            var screen_col = run.screen_col;
            var screen_row = run.screen_row;
            var columns = run.columns;
            var rows: u16 = 1;
            var cell_x: u32 = 0;
            var cell_y: u32 = 0;

            if (source_x < 0) {
                source_width += source_x;
                const offset_pixels: u32 = @intFromFloat(-source_x * scale);
                source_x = 0;
                const col_offset: u16 = @intCast(offset_pixels / self.cell_pixel_width);
                cell_x = offset_pixels % self.cell_pixel_width;
                screen_col +|= col_offset;
                if (columns <= col_offset) return null;
                columns -= col_offset;
            }
            if (source_y < 0) {
                source_height += source_y;
                const offset_pixels: u32 = @intFromFloat(-source_y * scale);
                source_y = 0;
                const row_offset: u16 = @intCast(offset_pixels / self.cell_pixel_height);
                cell_y = offset_pixels % self.cell_pixel_height;
                screen_row +|= row_offset;
                if (rows <= row_offset) return null;
                rows -= row_offset;
            }
            if (source_x >= image_width or source_y >= image_height or source_width <= 0 or source_height <= 0) return null;
            if (source_x + source_width > image_width) {
                const redundant = source_x + source_width - image_width;
                const redundant_cols: u16 = @intCast(@as(u32, @intFromFloat(redundant * scale)) / self.cell_pixel_width);
                if (columns <= redundant_cols) return null;
                source_width -= @as(f64, @floatFromInt(@as(u64, redundant_cols) * self.cell_pixel_width)) / scale;
                columns -= redundant_cols;
            }
            if (source_y + source_height > image_height) {
                const redundant = source_y + source_height - image_height;
                const redundant_rows: u16 = @intCast(@as(u32, @intFromFloat(redundant * scale)) / self.cell_pixel_height);
                if (rows <= redundant_rows) return null;
                source_height -= @as(f64, @floatFromInt(@as(u64, redundant_rows) * self.cell_pixel_height)) / scale;
                rows -= redundant_rows;
            }

            source_width = @min(source_width, image_width - source_x);
            source_height = @min(source_height, image_height - source_y);
            if (source_width <= 0 or source_height <= 0) return null;
            const sx: u32 = @intFromFloat(@max(source_x, 0));
            const sy: u32 = @intFromFloat(@max(source_y, 0));
            var sw: u32 = @intFromFloat(@max(source_width, 0));
            var sh: u32 = @intFromFloat(@max(source_height, 0));
            if (sx >= prototype.image_width or sy >= prototype.image_height) return null;
            sw = @min(sw, prototype.image_width - sx);
            sh = @min(sh, prototype.image_height - sy);
            if (sw == 0 or sh == 0) return null;
            const projected_width: u32 = @intFromFloat(source_width * scale);
            const projected_height: u32 = @intFromFloat(source_height * scale);
            if (projected_width == 0 or projected_height == 0) return null;

            return .{
                .image_id = prototype.image_id,
                .generation = self.semantic_generation,
                .row = screen_row,
                .col = screen_col,
                .source_x = sx,
                .source_y = sy,
                .source_width = sw,
                .source_height = sh,
                .cell_x = cell_x,
                .cell_y = cell_y,
                .pixel_width = @min(
                    projected_width,
                    @as(u32, columns) * self.cell_pixel_width -| cell_x,
                ),
                .pixel_height = @min(
                    projected_height,
                    @as(u32, rows) * self.cell_pixel_height -| cell_y,
                ),
                .z = -1,
            };
        }
    };

    // Logical-output vocabulary.

    /// Bounds copied finalized/open output bytes, separately from loss records.
    pub const maximum_logical_output_bytes = Screen.retained_output_bytes_max;

    /// Names why one finalized logical line has no retained text.
    pub const LogicalOutputLossReason = OutputLossReason;

    /// Copies bounded evidence for one finalized line whose text was omitted.
    pub const LogicalOutputLoss = struct {
        /// Identifies the omitted finalized line in output order.
        id: u64,
        /// Reports the exact UTF-8 byte count measured without retaining text.
        byte_count: usize,
        /// Reports why the finalized text was not retained.
        reason: LogicalOutputLossReason,
    };

    /// Owns one bounded copy of finalized primary output and the current open line.
    pub const LogicalOutput = struct {
        /// Frees both copied slices for this result.
        allocator: std.mem.Allocator,
        /// Contains newline-separated finalized lines after the requested cursor.
        text: []u8,
        /// Contains the current primary logical line for this semantic observation.
        open_line: []u8,
        /// Reports that the open line did not fit after copied finalized evidence.
        open_line_omitted: bool,
        /// Owns ordered loss evidence within the copied cursor interval.
        losses: []LogicalOutputLoss,
        /// Identifies the oldest finalized line still retained.
        oldest: u64,
        /// Identifies the last finalized line copied, or the requested cursor.
        cursor: u64,
        /// Identifies the newest finalized line retained at observation time.
        newest: u64,
        /// Counts finalized lines copied into `text`.
        line_count: u16,
        /// Reports that another finalized line remains after `cursor`.
        more: bool,
        /// Binds `open_line` to one terminal semantic-state observation.
        semantic_sequence: u64,

        /// Releases both copied byte slices exactly once.
        pub fn deinit(self: *LogicalOutput) void {
            self.allocator.free(self.losses);
            self.allocator.free(self.open_line);
            self.allocator.free(self.text);
            self.* = undefined;
        }
    };

    /// Distinguishes copied output from exact cursor and retention failures.
    pub const LogicalOutputResult = union(enum) {
        /// Owns copied finalized and semantic-observation-scoped open output.
        output: LogicalOutput,
        /// Reports the oldest cursor after whole-line retention eviction.
        cursor_stale: u64,
        /// Reports the newest cursor when a request is from the future.
        cursor_ahead: u64,
        /// Identifies a retained line requiring a larger bounded request.
        line_too_long: u64,
        /// Reports that the open line alone exceeds the requested byte bound.
        open_line_too_long,
    };

    /// Reports invalid zero limits or copy allocation failure.
    pub const LogicalOutputError = std.mem.Allocator.Error || error{InvalidLimit};

    /// Copies the retained finalized-line identity bounds without output bytes.
    pub const LogicalOutputRange = struct {
        /// Identifies the oldest retained line, or the next identity when empty.
        oldest: u64,
        /// Identifies the newest retained line, or zero when empty.
        newest: u64,
    };

    /// Read-only capability over one live Terminal.
    ///
    /// A Terminal owner keeps the direct mutable embedding API. An embedder may
    /// instead lend this opaque capability so another component can observe
    /// canonical VT semantics without copying the owning Terminal value
    /// or reaching mutable retained storage.
    // zig-audit: acknowledge opaque_type
    // reason: This handle intentionally hides its backing owner layout so callers can use only the bounded public lifetime/API.
    pub const Observation = opaque {
        fn terminal(self: *const Observation) *const Terminal {
            // zig-audit: acknowledge ptr_cast
            // reason: This boundary owns or proves the concrete pointee layout; the cast only adapts it to the C/opaque ABI without changing address or lifetime.
            // zig-audit: acknowledge align_cast
            // reason: The originating allocation/ABI preserves this type alignment; the cast asserts that invariant before recovering the concrete view.
            return @ptrCast(@alignCast(self));
        }

        /// Copies the accepted terminal cell-pixel lattice.
        pub fn cellPixelSize(self: *const Observation) ?CellPixelSize {
            return self.terminal().cellPixelSize();
        }

        /// Reports whether typed one-byte keys request foreground termios signal handling.
        pub fn termiosSignals(self: *const Observation) bool {
            return self.terminal().termiosSignals();
        }

        /// Reports whether the operator-triggered MIME paste exchange is enabled.
        pub fn pasteEvents(self: *const Observation) bool {
            return self.terminal().pasteEvents();
        }

        /// Reports whether alternate-screen wheel translation is enabled.
        pub fn alternateScroll(self: *const Observation) bool {
            return self.terminal().alternateScroll();
        }

        /// Reports whether Meta-modified legacy input is Escape-prefixed.
        pub fn metaSendsEscape(self: *const Observation) bool {
            return self.terminal().metaSendsEscape();
        }

        /// Reports whether key-release input is requested.
        pub fn reportKeyUp(self: *const Observation) bool {
            return self.terminal().reportKeyUp();
        }

        /// Identifies this constructed terminal lifetime independently of storage address.
        pub fn occurrenceIdentity(self: *const Observation) u64 {
            return self.terminal().occurrence_identity;
        }

        /// Copies the canonical semantic mutation identity.
        pub fn semanticSequence(self: *const Observation) u64 {
            return self.terminal().semanticSequence();
        }

        /// Copies canonical non-cursor mutation identity without lending mutable state.
        pub fn contentSequence(self: *const Observation) u64 {
            return self.terminal().contentSequence();
        }

        /// Counts admitted CSI IL/DL row-structure edits independently of
        /// ordinary text writes and scrolling. The embedding caller owns any
        /// selection response to this canonical edit fact.
        pub fn structuralEditGeneration(self: *const Observation) u64 {
            return self.terminal().structural_edit_generation;
        }

        /// Next canonical row identity. A row rewritten after this witness
        /// receives an identity at least this large, including after history
        /// admission. Consumers can observe an existing selected text range
        /// without adding a second mutation journal to VT.
        pub fn rowMutationFloor(self: *const Observation) u64 {
            return self.terminal().screen_state.activeConst().next_row_generation;
        }

        /// Borrows canonical cells and cursor state at one history offset.
        pub fn semanticView(self: *const Observation, history_offset: u32) SemanticView {
            return self.terminal().semanticView(history_offset);
        }

        /// Copies canonical terminal colors and reverse-screen state.
        pub fn presentation(self: *const Observation) Presentation {
            return self.terminal().presentation();
        }

        /// Borrows decoded terminal image and placement state at one history offset.
        pub fn images(self: *const Observation, history_offset: u32) Images {
            return self.terminal().images(history_offset);
        }

        /// Copies the coherent caller-interaction mode state.
        pub fn interactionState(self: *const Observation) InteractionState {
            return self.terminal().interactionState();
        }

        /// True when Xterm mouse or DEC locator reporting needs caller pointer input.
        pub fn pointerReportingRequested(self: *const Observation) bool {
            return self.terminal().pointerReportingRequested();
        }

        /// Reports whether synchronized-output mode is enabled.
        pub fn synchronizedOutput(self: *const Observation) bool {
            return self.terminal().synchronizedOutput();
        }

        /// Copies the retained task-progress state.
        pub fn taskProgress(self: *const Observation) Progress {
            return self.terminal().taskProgress();
        }

        /// Borrows the current terminal title until mutation.
        pub fn title(self: *const Observation) ?[]const u8 {
            return self.terminal().title();
        }

        /// Borrows the current terminal icon title until mutation.
        pub fn icon(self: *const Observation) ?[]const u8 {
            return self.terminal().icon();
        }

        /// Borrows the latest child-reported working directory.
        pub fn workingDirectory(self: *const Observation) ?Terminal.WorkingDirectory {
            return self.terminal().workingDirectory();
        }

        /// Borrows the latest child-reported remote-host identity.
        pub fn remoteHost(self: *const Observation) ?[]const u8 {
            return self.terminal().remoteHost();
        }

        /// Borrows the latest shell-integration identity.
        pub fn shellIntegration(self: *const Observation) ?Terminal.ShellIntegration {
            return self.terminal().shellIntegration();
        }

        /// Copies the latest shell-mark state while borrowing immutable metadata.
        pub fn shellMark(self: *const Observation) Terminal.ShellMark {
            return self.terminal().shellMark();
        }

        /// Borrows the oldest retained caller-neutral consequence.
        pub fn consequenceHead(self: *const Observation) ?Consequence {
            return self.terminal().consequenceHead();
        }

        /// Returns the bounded retained consequence count.
        pub fn consequenceCount(self: *const Observation) u16 {
            return self.terminal().consequenceCount();
        }

        /// Copies canonical hard-reset identity; ordinary output/DECSTR do not advance it.
        pub fn resetSequence(self: *const Observation) u64 {
            return self.terminal().resetSequence();
        }

        /// Copies the terminal reset identity for pointer-shape stacks.
        pub fn pointerShapeResetSequence(self: *const Observation) u64 {
            return self.terminal().pointerShapeResetSequence();
        }

        /// Reports whether color-preference notifications are enabled.
        pub fn colorPreferenceNotifications(self: *const Observation) bool {
            return self.terminal().colorPreferenceNotifications();
        }

        /// Copies finalized primary-output retention bounds.
        pub fn logicalOutputRange(self: *const Observation) LogicalOutputRange {
            return self.terminal().logicalOutputRange();
        }

        /// Borrows the URI for one retained hyperlink identity.
        pub fn hyperlinkUri(self: *const Observation, link_id: u32) ?[]const u8 {
            return self.terminal().hyperlinkUri(link_id);
        }

        /// Copies bounded finalized logical output into caller-owned storage.
        pub fn copyLogicalOutput(
            self: *const Observation,
            allocator: std.mem.Allocator,
            cursor: u64,
            max_lines: u16,
            max_bytes: usize,
        ) LogicalOutputError!LogicalOutputResult {
            return self.terminal().copyLogicalOutput(allocator, cursor, max_lines, max_bytes);
        }

        /// Normalizes both endpoints to semantic leads, checks retention and orders them.
        pub fn normalizeTextRange(self: *const Observation, range: TextRange) error{InvalidRange}!TextRange {
            return self.terminal().normalizeTextRange(range);
        }

        /// Copies one semantic cell range into caller-owned UTF-8 storage.
        pub fn copyText(
            self: *const Observation,
            allocator: std.mem.Allocator,
            range: TextRange,
            max_bytes: usize,
        ) TextError![]const u8 {
            return self.terminal().copyText(allocator, range, max_bytes);
        }
    };

    // -------------------------------------------------------------------------
    // Retained canonical owners
    // -------------------------------------------------------------------------

    // Canonical data planes and mode state.
    allocator: std.mem.Allocator,
    stream_state: TerminalStreamState,
    screen_state: ScreenSet,
    // Keep the fixed placement table out of by-value Terminal construction.
    graphics: *graphics_mod.Plane,
    modes: modes_mod.State = .{},
    view_visibility: Visibility = .potentially_visible,
    saved_all_modes: SavedAllModes = .{},
    kitty: modes_mod.KeyboardState = .{},
    sgr_stack: [sgr_stack_capacity]SgrStackEntry = @splat(.{}),
    sgr_stack_len: u8 = 0,
    xtchecksum_flags: u16 = 0,

    // Child-facing metadata, replies, consequences, and protocol adjuncts.
    properties: properties.State,
    reply_buffer: replies.Buffer,
    consequences: consequences.State,
    // Only an explicit caller-authorized write owns transient decoded bytes.
    kitty_write: ?*clipboard_mod.KittyWrite = null,
    /// Host explicitly opts in before any OSC 7501 query can advertise support.
    program_status_consumer: bool = false,
    paste_event_consumer: bool = false,
    paste_event_generation: u64 = 1,
    locator: locator_mod.State = .{},
    charset: charset_mod.State = .{},

    // Cursor savepoints and lifecycle identity.
    primary_savepoint: Savepoint = .{},
    alternate_savepoint: Savepoint = .{},
    occurrence_identity: u64,
    semantic_sequence: u64 = 1,
    content_sequence: u64 = 1,
    structural_edit_generation: u64 = 1,
    /// Caller-clocked presentation only; time never mutates canonical cells.
    text_blink_origin_ms: ?u64 = null,
    text_blink_visible: bool = true,
    resize_prepared: bool = false,
    // -------------------------------------------------------------------------
    // Construction and feed
    // -------------------------------------------------------------------------

    fn requireNoPreparedResize(self: *const Terminal) void {
        if (self.resize_prepared)
            // zig-audit: acknowledge panic
            // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
            @panic("terminal mutation during prepared resize");
    }

    /// Initialize terminal state with owned primary and alternate cell storage.
    ///
    /// Both dimensions must be nonzero. The caller owns the returned terminal
    /// and must call `deinit`.
    pub fn init(allocator: std.mem.Allocator, rows: u16, cols: u16) InitError!Terminal {
        return initWithHistory(allocator, rows, cols, 0);
    }

    /// Initialize terminal state with owned cells and bounded primary history.
    ///
    /// Both dimensions must be nonzero. The caller owns the returned terminal
    /// and must call `deinit`. `history_capacity` bounds retained logical rows;
    /// the alternate screen never retains history.
    pub fn initWithHistory(
        allocator: std.mem.Allocator,
        rows: u16,
        cols: u16,
        history_capacity: u16,
    ) InitError!Terminal {
        var terminal: Terminal = undefined;
        try initWithHistoryInto(&terminal, allocator, rows, cols, history_capacity);
        return terminal;
    }

    /// Initializes one stable caller-owned Terminal without returning the large
    /// owner by value. Embedders which already own storage should prefer this
    /// path so terminal lifetime does not consume an additional stack frame.
    pub fn initWithHistoryInto(
        terminal: *Terminal,
        allocator: std.mem.Allocator,
        rows: u16,
        cols: u16,
        history_capacity: u16,
    ) InitError!void {
        try validateDimensions(rows, cols);
        var stream_state = try TerminalStreamState.init(allocator);
        errdefer stream_state.deinit();
        var state = try Screen.initWithCellsAndHistory(allocator, rows, cols, history_capacity);
        errdefer state.deinit(allocator);
        var alt_state = try Screen.initWithCells(allocator, rows, cols);
        errdefer alt_state.deinit(allocator);
        const graphics = try allocator.create(graphics_mod.Plane);
        // Initialize directly in owned storage. Returning Plane by value
        // materializes its full placement table on the debug stack.
        graphics.* = .{ .allocator = allocator };
        terminal.* = .{
            .occurrence_identity = allocateOccurrenceIdentity(),
            .allocator = allocator,
            .stream_state = stream_state,
            .screen_state = ScreenSet.init(state, alt_state),
            .graphics = graphics,
            .properties = properties.State.init(allocator),
            .reply_buffer = replies.Buffer.init(allocator),
            .consequences = consequences.State.init(allocator),
        };
    }

    /// Release Terminal resources.
    pub fn deinit(self: *Terminal) void {
        self.requireNoPreparedResize();
        const allocator = self.allocator;
        self.discardKittyWrite();
        self.graphics.deinit();
        allocator.destroy(self.graphics);
        self.consequences.deinit();
        self.properties.deinit();
        self.reply_buffer.deinit();
        self.screen_state.deinit(allocator);
        self.stream_state.deinit();
    }

    /// Applies a borrowed byte slice and reports mutation. Input-storage
    /// failure retains decoded work but does not report the consumed prefix;
    /// use service-boundary feed when exact continuation is required. Other
    /// failures reset transient parser state.
    pub fn feed(self: *Terminal, bytes: []const u8) FeedError!FeedSummary {
        return self.feedAt(bytes, 0);
    }

    /// Applies a borrowed byte slice with the caller's monotonic parse time.
    /// The timestamp is copied into the semantic cursor only when an
    /// absolute-position command is accepted; structural movement remains
    /// untimestamped.
    pub fn feedAt(self: *Terminal, bytes: []const u8, timestamp_ns: u64) FeedError!FeedSummary {
        if (self.stream_state.pending_input) |pending| return pending.failure;
        self.requireNoPreparedResize();
        self.screen_state.setCursorMovementTimestamp(timestamp_ns);
        var stream = TerminalStream.init(self);
        return stream.nextSliceSummary(bytes);
    }

    /// Applies a prefix until a reply, host consequence, synchronized release,
    /// or retained input pressure. Continue at the reported `consumed` offset.
    /// Drain replies for ReplyLimit, or release input-storage pressure, then
    /// retry with the unread suffix (empty if the operation ended the read).
    /// A blocked retry consumes zero bytes. A resumed reply or clipboard
    /// request can also yield before any suffix. Defer geometry changes until recovery.
    pub fn feedAtServiceBoundary(
        self: *Terminal,
        bytes: []const u8,
        timestamp_ns: u64,
    ) FeedError!FeedProgress {
        return self.feedAtServiceBoundaryImpl(bytes, timestamp_ns, null);
    }

    /// Applies a service-boundary feed while allowing a caller-owned policy to
    /// relieve only retained-consequence pressure and retry the exact parsed
    /// event in place. Intrinsic consequence limits remain feed failures.
    ///
    /// The callback runs synchronously while the parsed event remains borrowed.
    /// It must resolve or consume retained consequence heads without reentering
    /// terminal feed/reset APIs. A successful callback must reduce retained
    /// consequence count; otherwise pressure remains a feed failure.
    pub fn feedAtServiceBoundaryRelievingConsequences(
        self: *Terminal,
        bytes: []const u8,
        timestamp_ns: u64,
        relief: ConsequencePressureRelief,
    ) FeedError!FeedProgress {
        return self.feedAtServiceBoundaryImpl(bytes, timestamp_ns, relief);
    }

    /// Reports whether decoded input is retained awaiting admission.
    pub fn inputBlocked(self: *const Terminal) bool {
        return self.stream_state.pending_input != null;
    }

    /// Identifies the resource that must become available before retry.
    pub fn inputBlockReason(self: *const Terminal) ?stream_state_mod.InputBlock {
        return if (self.stream_state.pending_input) |pending| pending.failure else null;
    }

    fn feedAtServiceBoundaryImpl(
        self: *Terminal,
        bytes: []const u8,
        timestamp_ns: u64,
        relief: ?ConsequencePressureRelief,
    ) FeedError!FeedProgress {
        self.requireNoPreparedResize();
        self.screen_state.setCursorMovementTimestamp(timestamp_ns);
        var stream = if (relief) |callback|
            TerminalStream.initRelievingConsequencePressure(self, callback)
        else
            TerminalStream.init(self);
        return stream.consumeSlice(true, bytes);
    }

    fn completeStreamMutation(self: *Terminal, mutations: *MutationSet, content_mode_changed: bool) void {
        mutations.images = self.graphics.evictBefore(
            self.screen_state.primary.historyRowBase(),
        ) or mutations.images;
        if (!mutations.stateChanged()) return;
        advanceIdentity(&self.semantic_sequence);
        if (mutations.text or mutations.viewport or mutations.images or
            mutations.title or mutations.icon or mutations.history_loss or content_mode_changed)
            self.content_sequence = self.semantic_sequence;
    }

    // -------------------------------------------------------------------------
    // Geometry and reconfiguration
    // -------------------------------------------------------------------------

    /// Resize both terminal screens.
    ///
    /// Both dimensions must be nonzero. Invalid dimensions or allocation
    /// failure leave both screens and terminal semantic identity unchanged.
    pub fn resize(self: *Terminal, rows: u16, cols: u16) ResizeError!void {
        var prepared = try self.prepareResize(rows, cols);
        defer prepared.deinit();
        prepared.commit();
    }

    /// Prepares both terminal screens and exact resize effects without mutation.
    ///
    /// The returned owner excludes every other Terminal mutation until it is
    /// committed or discarded.
    pub fn prepareResize(
        self: *Terminal,
        rows: u16,
        cols: u16,
    ) ResizeError!PreparedResize {
        return self.prepareResizeGeometry(rows, cols, self.cellPixelSize());
    }

    /// Prepares screen topology, replies and cell pixels as one transaction.
    ///
    /// Unchanged rows/columns retain both screen owners exactly; a pixel-only
    /// transition remains observable without reflowing cells or scrollback.
    pub fn prepareResizeGeometry(
        self: *Terminal,
        rows: u16,
        cols: u16,
        cell_pixels: ?CellPixelSize,
    ) ResizeError!PreparedResize {
        self.requireNoPreparedResize();
        if (self.inputBlocked()) return error.InputPending;
        try validateDimensions(rows, cols);
        if (cell_pixels) |cell| {
            if (cell.width == 0 or cell.height == 0) return error.InvalidDimensions;
        }
        var report_bytes: [98]u8 = undefined;
        // An omitted cell pair preserves the existing lattice. Format the
        // report from the geometry that the prepared transaction will commit.
        const report_pixels = if (cell_pixels != null) cell_pixels else self.cellPixelSize();
        const report_len = self.prepareResizeReport(rows, cols, report_pixels, &report_bytes);
        var prepared_replies = replies.Buffer.init(self.allocator);
        errdefer prepared_replies.deinit();
        prepared_replies.copyEncodingFrom(&self.reply_buffer);
        try prepared_replies.append(self.reply_buffer.bytes());
        try prepared_replies.append(report_bytes[0..report_len]);
        const state = try self.allocator.create(PreparedResizeState);
        errdefer self.allocator.destroy(state);
        std.debug.assert(self.screen_state.primary.rows == self.screen_state.alternate.rows);
        std.debug.assert(self.screen_state.primary.cols == self.screen_state.alternate.cols);
        const same_topology =
            self.screen_state.primary.rows == rows and self.screen_state.primary.cols == cols;
        const replacement: PreparedResizeState.Replacement = if (same_topology)
            .{ .geometry_only = .{
                .cell_pixels = if (cell_pixels) |cell|
                    .{ .width = cell.width, .height = cell.height }
                else
                    null,
            } }
        else blk: {
            var primary = try self.screen_state.primary.prepareResize(self.allocator, rows, cols);
            errdefer primary.deinit(self.allocator);
            var alternate = try self.screen_state.alternate.prepareResize(self.allocator, rows, cols);
            errdefer alternate.deinit(self.allocator);
            if (cell_pixels) |cell| {
                primary.setCellPixelSize(cell.width, cell.height);
                alternate.setCellPixelSize(cell.width, cell.height);
            }
            const primary_savepoint_trailing_blank_columns = if (self.primary_savepoint.followsCursor(
                &self.screen_state.primary,
            ))
                self.screen_state.primary.cursorTrailingBlankColumns()
            else
                null;
            break :blk .{ .full = .{
                .primary = primary,
                .alternate = alternate,
                .primary_savepoint_trailing_blank_columns = primary_savepoint_trailing_blank_columns,
            } };
        };
        state.* = .{
            .replacement = replacement,
            .replies = prepared_replies,
            .semantic_sequence = self.semantic_sequence,
            .reply_len = self.reply_buffer.len(),
        };
        const result = PreparedResize{
            .terminal = self,
            .state = state,
        };
        self.resize_prepared = true;
        return result;
    }

    fn prepareResizeReport(
        self: *const Terminal,
        rows: u16,
        cols: u16,
        cell_pixels: ?CellPixelSize,
        output: *[98]u8,
    ) u8 {
        if (!self.modes.inband_resize_notifications) return 0;
        return self.formatResizeReport(rows, cols, cell_pixels, output);
    }

    // Mode 2048 reports character dimensions even when pixels are unavailable.
    // The same encoder serves first enable, repeated enable and committed resize.
    fn formatResizeReport(
        self: *const Terminal,
        rows: u16,
        cols: u16,
        cell_pixels: ?CellPixelSize,
        output: *[98]u8,
    ) u8 {
        const pixel_height = if (cell_pixels) |cell| @as(u64, cell.height) * rows else 0;
        const pixel_width = if (cell_pixels) |cell| @as(u64, cell.width) * cols else 0;
        const prefix = if (self.reply_buffer.eight_bit_controls) "\x9b" else "\x1b[";
        @memcpy(output[0..prefix.len], prefix);
        const payload = std.fmt.bufPrint(
            output[prefix.len..],
            "48;{d};{d};{d};{d}t",
            .{ rows, cols, pixel_height, pixel_width },
            // zig-audit: acknowledge catch_unreachable
            // reason: The operation runs on state or storage already validated/reserved by this owner; failure would contradict the established invariant.
        ) catch unreachable;
        return @intCast(prefix.len + payload.len);
    }

    /// Replaces the configured baseline and current colors on explicit host preference change.
    /// Same baseline is a no-op, preserving program overrides; no allocation or parser input.
    /// OSC resets restore this baseline. Future program color controls remain authoritative.
    pub fn setColorDefaults(self: *Terminal, defaults: ColorDefaults) void {
        self.requireNoPreparedResize();
        if (std.meta.eql(self.properties.color_defaults, defaults)) return;
        const previous_colors = self.properties.colors;
        self.properties.color_defaults = defaults;
        self.properties.colors = defaults;
        // URL highlight is configured-only. Program color snapshots must
        // never restore an obsolete host preference, even from an unused slot.
        const stack = &self.properties.color_stack;
        for (stack.stack[0..stack.slot_count]) |*saved| saved.url_color = defaults.url_color;
        // zig-audit: acknowledge discard
        // reason: The host defaults API already advances terminal identity; the indexed image owner advances its own generation if the projected RGBA bytes change.
        _ = self.graphics.refreshIndexedColors(&previous_colors, &self.properties.colors);
        self.screen_state.primary.cursor.cursor_color = null;
        self.screen_state.alternate.cursor.cursor_color = null;
        self.screen_state.primary.cursor.cursor_text_color = null;
        self.screen_state.alternate.cursor.cursor_text_color = null;
        advanceIdentity(&self.semantic_sequence);
        self.content_sequence = self.semantic_sequence;
    }

    /// Sets future OSC color-query precision without changing terminal colors,
    /// pending replies, or canonical identity. The setting survives RIS.
    pub fn setColorReplyWidth(self: *Terminal, width: ColorReplyWidth) void {
        self.requireNoPreparedResize();
        self.reply_buffer.setColorReplyWidth(width);
    }

    /// Replaces both screen defaults without disturbing program overrides or content.
    /// Cursor resets expose this baseline; repeated configuration is a no-op.
    pub fn setDefaultCursorStyle(self: *Terminal, style: CursorStyle) void {
        self.requireNoPreparedResize();
        if (std.meta.eql(self.screen_state.primary.cursor.default_style, style) and
            std.meta.eql(self.screen_state.alternate.cursor.default_style, style)) return;
        self.screen_state.primary.setDefaultCursorStyle(style);
        self.screen_state.alternate.setDefaultCursorStyle(style);
        advanceIdentity(&self.semantic_sequence);
    }

    /// Sets nonzero cell pixels on both screens; zero dimensions are rejected unchanged.
    pub fn setCellPixelSize(
        self: *Terminal,
        width: u32,
        height: u32,
    ) CellPixelSizeError!void {
        self.requireNoPreparedResize();
        if (width == 0 or height == 0) return error.InvalidDimensions;
        const previous = self.screen_state.primary.cellPixelSize();
        if (previous) |cell| {
            if (cell.width == width and cell.height == height) return;
        }

        self.screen_state.setCellPixelSize(width, height);
    }

    /// Returns configured nonzero cell pixels for protocol reports, when known.
    pub fn cellPixelSize(self: *const Terminal) ?CellPixelSize {
        const value = self.screen_state.activeConst().cellPixelSize() orelse return null;
        return .{ .width = value.width, .height = value.height };
    }

    /// Effective per-session visibility, supplied by its embedding owner.
    /// Unknown or any potentially observable view is potentially visible.
    pub const Visibility = enum { potentially_visible, not_visible };

    /// Updates the factual host state, independently of focus or execution.
    /// A mandatory report is admitted before changing the fact, so failure
    /// leaves the previous fact and all prior replies intact. Resetting VT
    /// disables reports but does not change the embedding owner's fact.
    pub fn setVisibility(self: *Terminal, value: Visibility) replies.AppendError!bool {
        self.requireNoPreparedResize();
        if (self.view_visibility == value) return false;
        if (self.modes.visibility_reporting)
            try self.reply_buffer.appendCsi(.terminal, visibilityPayload(value));
        self.view_visibility = value;
        advanceIdentity(&self.semantic_sequence);
        return true;
    }

    fn visibilityPayload(value: Visibility) []const u8 {
        return switch (value) {
            .potentially_visible => "?999;1n",
            .not_visible => "?999;2n",
        };
    }

    /// Appends one Kitty color-preference notification when mode 2031 is enabled.
    ///
    /// Disabled mode returns false without mutation. Allocation or output-bound
    /// failure preserves pending output and the enabled mode.
    pub fn reportColorSchemePreference(
        self: *Terminal,
        preference: ColorSchemePreference,
    ) replies.AppendError!bool {
        self.requireNoPreparedResize();
        if (!self.modes.color_preference_notifications) return false;
        try self.reply_buffer.appendCsi(
            .kitty,
            if (preference == .dark) "?997;1n" else "?997;2n",
        );
        advanceIdentity(&self.semantic_sequence);
        self.content_sequence = self.semantic_sequence;
        return true;
    }

    /// Reply to and consume the matching FIFO-head color-preference query transactionally.
    pub fn replyColorPreference(
        self: *Terminal,
        generation: u64,
        preference: ColorSchemePreference,
    ) ColorPreferenceReplyError!void {
        self.requireNoPreparedResize();
        const consequence = self.consequenceHead() orelse return error.StaleColorPreferenceQuery;
        if (consequence.id() != generation or
            std.meta.activeTag(consequence) != .color_preference_query)
            return error.StaleColorPreferenceQuery;
        try self.reply_buffer.appendCsi(
            .kitty,
            if (preference == .dark) "?997;1n" else "?997;2n",
        );
        self.consequences.consumeHead(generation) catch return error.StaleColorPreferenceQuery;
        advanceIdentity(&self.semantic_sequence);
        self.content_sequence = self.semantic_sequence;
    }

    // -------------------------------------------------------------------------
    // Reset, savepoints, and terminal modes
    // -------------------------------------------------------------------------

    /// Applies canonical RIS and advances semantic/content identity once.
    /// Cell geometry, queued replies and unstarted consequences remain owned.
    /// An admitted MIME read is cancelled before further data can be sent.
    pub fn hardReset(self: *Terminal) void {
        self.applyHardReset();
        advanceIdentity(&self.semantic_sequence);
        self.content_sequence = self.semantic_sequence;
    }

    // Parsed RIS uses the same state transition; feed completion owns its identity.
    fn applyHardReset(self: *Terminal) void {
        self.requireNoPreparedResize();
        self.screen_state.reset();
        advanceIdentity(&self.paste_event_generation);
        self.modes = .{};
        self.saved_all_modes = .{};
        self.primary_savepoint.clear();
        self.alternate_savepoint.clear();
        self.charset = .{};
        self.stream_state.abortMultipart(self.allocator);
        // Direct RIS can arrive between any two input bytes. No unfinished
        // control may consume successor input or publish stale capture bytes.
        self.stream_state.parser.reset();
        self.stream_state.parser.resetTextEncoding();
        self.stream_state.dcs.reset();
        self.stream_state.string.reset();
        self.stream_state.pending_input = null;
        self.text_blink_origin_ms = null;
        self.text_blink_visible = true;
        self.reply_buffer.resetFraming();
        self.xtchecksum_flags = 0;
        self.kitty = .{};
        self.locator.reset();
        self.discardKittyWrite();
        self.consequences.resetTerminal();
        self.properties.resetTerminal();
        const graphics_changed = self.graphics.reset();
        std.debug.assert(!graphics_changed or self.graphics.generation() != 0);
    }

    // Applies DECSTR to active-bank state and terminal-global modes without erasing text or moving the cursor.
    fn softReset(self: *Terminal) bool {
        const active = self.screen_state.active();
        var changed = active.softReset();

        changed = replaceBool(&self.screen_state.primary.insert_mode, false) or changed;
        changed = replaceBool(&self.screen_state.alternate.insert_mode, false) or changed;
        changed = self.screen_state.primary.setGraphemeClustering(false) or changed;
        changed = self.screen_state.alternate.setGraphemeClustering(false) or changed;
        changed = self.screen_state.primary.setLeftRightMarginMode(false) or changed;
        changed = self.screen_state.alternate.setLeftRightMarginMode(false) or changed;
        changed = replaceBool(&self.screen_state.primary.cursor.visible, true) or changed;
        changed = replaceBool(&self.screen_state.alternate.cursor.visible, true) or changed;

        changed = replaceBool(&self.modes.application_cursor_keys, false) or changed;
        changed = replaceBool(&self.modes.application_keypad, false) or changed;
        changed = replaceBool(&self.modes.column_mode_132, false) or changed;
        changed = replaceBool(&self.modes.preserve_screen_on_column_mode, false) or changed;
        changed = replaceBool(&self.modes.more_fix, false) or changed;
        changed = replaceBool(&self.modes.newline_mode, false) or changed;
        changed = replaceBool(&self.modes.focus_reporting, false) or changed;
        changed = replaceBool(&self.modes.bracketed_paste, false) or changed;
        changed = replaceBool(&self.modes.inband_resize_notifications, false) or changed;
        changed = replaceBool(&self.modes.visibility_reporting, false) or changed;
        changed = replaceBool(&self.modes.reverse_wraparound_mode, false) or changed;
        changed = replaceBool(&self.modes.extended_reverse_wraparound_mode, false) or changed;
        changed = replaceBool(&self.modes.sixel_display_mode, false) or changed;
        if (self.modes.mouse_tracking != .off) changed = true;
        self.modes.mouse_tracking = .off;
        if (self.modes.mouse_protocol != .none) changed = true;
        self.modes.mouse_protocol = .none;
        changed = self.reply_buffer.setEightBitControls(false) or changed;
        if (self.xtchecksum_flags != 0) {
            self.xtchecksum_flags = 0;
            changed = true;
        }
        changed = self.charset.reset() or changed;
        changed = self.kitty.resetTerminalState() or changed;
        return changed;
    }

    // Restores Kitty's configured cursor appearance without changing cursor position.
    fn restoreCursorAppearance(self: *Terminal) bool {
        const active = &self.screen_state.active().cursor;
        const active_before = active.*;
        active.restoreDefaultStyle();

        var changed = !std.meta.eql(active_before, active.*);
        changed = replaceBool(&self.screen_state.primary.cursor.visible, true) or changed;
        changed = replaceBool(&self.screen_state.alternate.cursor.visible, true) or changed;
        if (self.screen_state.primary.cursor.cursor_color != null or
            self.screen_state.alternate.cursor.cursor_color != null or self.properties.colors.cursor != null) changed = true;
        self.screen_state.primary.cursor.cursor_color = null;
        self.screen_state.alternate.cursor.cursor_color = null;
        self.properties.colors.cursor = null;
        return changed;
    }

    // Pushes selected active rendition attributes onto the fixed iTerm2-compatible stack.
    fn pushSgr(self: *Terminal, params: ModeParams) bool {
        if (self.sgr_stack_len == sgr_stack_capacity) return false;
        self.sgr_stack[self.sgr_stack_len] = .{
            .attrs = self.screen_state.activeConst().current_attrs,
            .selection = sgrSelection(params),
        };
        self.sgr_stack_len += 1;
        return true;
    }

    // Pops one snapshot and restores only the attributes selected by its push.
    fn popSgr(self: *Terminal) bool {
        if (self.sgr_stack_len == 0) return false;
        self.sgr_stack_len -= 1;
        const entry = self.sgr_stack[self.sgr_stack_len];
        const active = self.screen_state.active();
        var attrs = active.current_attrs;
        restoreSelectedSgr(&attrs, entry);
        active.setCurrentAttrs(attrs);
        return true;
    }

    // Restores the iTerm2-owned DECCIR subset after complete payload validation.
    fn restoreCursorInformation(self: *Terminal, payload: []const u8) bool {
        const info = parseCursorInformation(payload) orelse return false;
        const active = self.screen_state.active();
        active.breakUnicodeStream();
        const cursor_before = active.cursor;
        const attrs_before = active.current_attrs;
        const wrap_before = active.wrap_pending;
        const origin_before = active.origin_mode;

        const row = @min(info.row, active.rows - 1);
        const col = @min(info.col, active.lineRightBoundary(row));
        active.cursor.setPositionByClient(row, col);
        var attrs = attrs_before;
        attrs.reverse = info.reverse;
        attrs.blink = info.blink;
        attrs.underline = info.underline;
        attrs.bold = info.bold;
        active.setCurrentAttrs(attrs);
        active.wrap_pending = info.wrap_pending and active.auto_wrap and col == active.lineRightBoundary(row);
        active.origin_mode = info.origin_mode;
        const designation_changed = self.charset.configureCharset(0, info.g0_designation);

        return !std.meta.eql(cursor_before, active.cursor) or
            !std.meta.eql(attrs_before, active.current_attrs) or
            wrap_before != active.wrap_pending or origin_before != active.origin_mode or
            designation_changed;
    }

    // Replaces the active screen's bounded tab-stop set from one-based DECTABSR values.
    fn restoreTabStops(self: *Terminal, payload: []const u8) bool {
        return self.screen_state.active().tab_stops.replaceOneBased(payload);
    }

    fn activeSavepoint(self: *Terminal) *Savepoint {
        return if (self.screen_state.alt_active) &self.alternate_savepoint else &self.primary_savepoint;
    }

    fn activeSavepointConst(self: *const Terminal) *const Savepoint {
        return if (self.screen_state.alt_active) &self.alternate_savepoint else &self.primary_savepoint;
    }

    fn restoreCursorPosition(active: *Screen, row: u16, col: u16) void {
        if (active.rows == 0 or active.cols == 0) {
            active.cursor.setPositionStructural(0, 0);
            return;
        }

        const top = if (active.origin_mode) active.scroll_top else 0;
        const bottom = if (active.origin_mode) @min(active.scroll_bottom, active.rows - 1) else active.rows - 1;
        const bounded_row = @max(top, @min(row, bottom));
        const bounded_col = @min(col, active.cols - 1);
        active.cursor.setPositionStructural(bounded_row, bounded_col);
    }

    /// Saves cursor presentation, rendition, charset, origin, and wrap state into the active screen slot.
    ///
    /// The result reports whether the bank-local savepoint changed.
    fn saveCursor(self: *Terminal) bool {
        const next = self.captureSavepoint(false);
        const savepoint = self.activeSavepoint();
        if (std.meta.eql(savepoint.*, next)) return false;
        savepoint.* = next;
        return true;
    }

    fn captureSavepoint(self: *const Terminal, reflow_on_resize: bool) Savepoint {
        const active = self.screen_state.activeConst();
        return .{
            .valid = true,
            .reflow_on_resize = reflow_on_resize,
            .cursor = .{
                .row = active.cursor.row,
                .col = active.cursor.col,
                .style = active.cursor.effectiveStyle(),
                .visible = active.cursor.visible,
            },
            .current_attrs = active.current_attrs,
            .reverse_screen_mode = self.modes.reverse_screen_mode,
            .origin_mode = active.origin_mode,
            .auto_wrap = active.auto_wrap,
            .wrap_pending = active.wrap_pending,
            .gl_index = self.charset.gl_index,
            .gr_index = self.charset.gr_index,
            .designations = self.charset.designations,
        };
    }

    /// Restores the active bank savepoint and reports exact retained-state mutation.
    ///
    /// Position is clamped to current dimensions and a saved pending wrap survives
    /// only when the restored position remains at the active right boundary.
    fn restoreCursor(self: *Terminal) bool {
        const active = self.screen_state.active();
        const cursor_before = active.cursor;
        const visibility_before = .{
            self.screen_state.primary.cursor.visible,
            self.screen_state.alternate.cursor.visible,
        };
        const attrs_before = active.current_attrs;
        const wrap_pending_before = active.wrap_pending;
        const auto_wrap_before = active.auto_wrap;
        const origin_before = active.origin_mode;
        const reverse_before = self.modes.reverse_screen_mode;
        const charset_before = self.charset;

        self.restoreCursorState();
        const changed = !std.meta.eql(cursor_before, active.cursor) or
            !std.meta.eql(visibility_before, .{
                self.screen_state.primary.cursor.visible,
                self.screen_state.alternate.cursor.visible,
            }) or
            !std.meta.eql(attrs_before, active.current_attrs) or
            wrap_pending_before != active.wrap_pending or
            auto_wrap_before != active.auto_wrap or
            origin_before != active.origin_mode or
            reverse_before != self.modes.reverse_screen_mode or
            !std.meta.eql(charset_before, self.charset);

        return changed;
    }

    fn restoreCursorState(self: *Terminal) void {
        const active = self.screen_state.active();
        active.breakUnicodeStream();
        const savepoint = self.activeSavepointConst();
        active.wrap_pending = false;
        if (!savepoint.valid) {
            active.cursor.setPositionStructural(0, 0);
            self.modes.reverse_screen_mode = false;
            active.origin_mode = false;
            self.charset = .{};
            return;
        }

        self.modes.reverse_screen_mode = savepoint.reverse_screen_mode;
        active.origin_mode = savepoint.origin_mode;
        active.auto_wrap = savepoint.auto_wrap;
        active.setCurrentAttrs(savepoint.current_attrs);
        active.cursor.restoreSavedStyle(savepoint.cursor.style);
        self.screen_state.primary.cursor.visible = savepoint.cursor.visible;
        self.screen_state.alternate.cursor.visible = savepoint.cursor.visible;
        restoreCursorPosition(active, savepoint.cursor.row, savepoint.cursor.col);
        active.wrap_pending = savepoint.wrap_pending and active.cursor.col == active.rightBoundary();
        self.charset.gl_index = savepoint.gl_index;
        self.charset.gr_index = savepoint.gr_index;
        self.charset.single_shift = null;
        self.charset.designations = savepoint.designations;
    }

    /// Switches screen banks once, with explicit clear timing and cursor-save behavior.
    fn switchScreenMode(
        self: *Terminal,
        enable_alt: bool,
        clear_alt: enum { none, entry, exit },
        save_restore_cursor: bool,
    ) bool {
        if (self.screen_state.alt_active == enable_alt) return false;
        self.stream_state.abortMultipart(self.allocator);
        if (enable_alt and save_restore_cursor) self.activeSavepoint().* = self.captureSavepoint(true);
        if ((enable_alt and clear_alt == .entry) or (!enable_alt and clear_alt == .exit)) {
            self.screen_state.alternate.clearVisibleCells();
            const graphics_changed = self.graphics.clearBank(.alternate);
            std.debug.assert(!graphics_changed or self.graphics.generation() != 0);
        }
        self.screen_state.primary.breakUnicodeStream();
        self.screen_state.alternate.breakUnicodeStream();
        self.screen_state.alt_active = enable_alt;
        if (enable_alt) {
            self.screen_state.alternate.resetCursorForAltEntry();
        } else if (save_restore_cursor) {
            self.restoreCursorState();
            self.primary_savepoint.reflow_on_resize = false;
        }
        return true;
    }

    /// Reserve every mandatory initial report before applying any member of
    /// a grouped mode command. Keep report order equal to operand order.
    fn applyModeEvent(self: *Terminal, event: SemanticEvent) replies.AppendError!bool {
        const reports = self.initialModeReports(event);
        var resize_bytes: [98]u8 = undefined;
        const active = self.screen_state.activeConst();
        const resize_len = if (std.mem.indexOfScalar(u16, reports.params[0..reports.param_count], 2048) != null)
            self.formatResizeReport(active.rows, active.cols, self.cellPixelSize(), &resize_bytes)
        else
            0;
        const visibility_payload = visibilityPayload(self.view_visibility);
        const visibility_len: u32 = @intCast(visibility_payload.len + @as(usize, if (self.reply_buffer.eight_bit_controls) 1 else 2));
        var capacity: u32 = 0;
        for (reports.params[0..reports.param_count]) |mode|
            capacity += if (mode == 2048) @as(u32, resize_len) else visibility_len;
        if (capacity != 0) try self.reply_buffer.ensureUnusedCapacity(capacity);
        const changed = self.applyModeEventInner(event);
        // All fallible report capacity has been reserved. Mode commands
        // cannot alter the effective geometry, host visibility or framing.
        for (reports.params[0..reports.param_count]) |mode| {
            if (mode == 2048) {
                // zig-audit: acknowledge catch_unreachable
                // reason: The exact reply bytes were reserved before any mode mutation.
                self.reply_buffer.append(resize_bytes[0..resize_len]) catch unreachable;
            } else {
                std.debug.assert(mode == 2033);
                // zig-audit: acknowledge catch_unreachable
                // reason: The exact framed visibility payload was reserved before any mode mutation.
                self.reply_buffer.appendCsi(.terminal, visibility_payload) catch unreachable;
            }
        }
        return changed or reports.param_count != 0;
    }

    fn initialModeReports(self: *const Terminal, event: SemanticEvent) ModeParams {
        var reports: ModeParams = .{ .params = @splat(0), .param_count = 0 };
        const modes = switch (event) {
            .inband_resize_notifications => |enabled| {
                if (enabled) {
                    reports.params[0] = 2048;
                    reports.param_count = 1;
                }
                return reports;
            },
            .dec_mode_set, .dec_mode_restore => |modes| modes,
            else => return reports,
        };
        if (event == .dec_mode_restore and modes.param_count == 0) {
            // Preserve the existing curated parameterless Kitty save set.
            if (self.saved_all_modes.inband_resize_notifications) {
                reports.params[0] = 2048;
                reports.param_count = 1;
            }
            return reports;
        }
        for (modes.params[0..modes.param_count]) |mode| {
            if (mode != 2048 and mode != 2033) continue;
            if (event == .dec_mode_restore and self.modes.saved_dec_modes[modes_mod.savedDecModeIndex(mode).?] != 1) continue;
            reports.params[reports.param_count] = mode;
            reports.param_count += 1;
        }
        return reports;
    }

    fn applyModeEventInner(self: *Terminal, event: SemanticEvent) bool {
        switch (event) {
            .application_cursor_keys => |enabled| return replaceBool(&self.modes.application_cursor_keys, enabled),
            .application_keypad => |enabled| return replaceBool(&self.modes.application_keypad, enabled),
            .column_mode_132 => |enabled| return self.setDecMode(3, enabled),
            .allow_column_mode => |enabled| return self.setDecMode(40, enabled),
            .preserve_screen_on_column_mode => |enabled| return self.setDecMode(95, enabled),
            .more_fix => |enabled| return self.setDecMode(41, enabled),
            .auto_repeat => |enabled| return self.setDecMode(8, enabled),
            .reverse_screen_mode => |enabled| return self.setDecMode(5, enabled),
            .eight_bit_controls => |enabled| {
                const changed = self.reply_buffer.setEightBitControls(enabled);
                return changed;
            },
            .left_right_margin_mode => |enabled| return self.setDecMode(69, enabled),
            .cursor_visible => |enabled| return self.setDecMode(25, enabled),
            .cursor_blink => |enabled| return self.setDecMode(12, enabled),
            .ansi_mode_set => |modes| return self.setAnsiModes(modes.params[0..modes.param_count], true),
            .ansi_mode_reset => |modes| return self.setAnsiModes(modes.params[0..modes.param_count], false),
            .modify_other_keys_set => |value| {
                if (self.modes.modify_other_keys == value) return false;
                self.modes.modify_other_keys = value;
                return true;
            },
            .modify_other_keys_disable => {
                if (self.modes.modify_other_keys == -1) return false;
                self.modes.modify_other_keys = -1;
                return true;
            },
            .key_format_change => |change| {
                if (change.resource) |resource| {
                    if (!isKeyFormatResource(resource)) return false;
                    const value = change.value orelse 0;
                    if (self.modes.key_format[resource] == value) return false;
                    self.modes.key_format[resource] = value;
                    return true;
                } else {
                    const empty = @as([8]u16, @splat(0));
                    if (std.mem.eql(u16, self.modes.key_format[0..], empty[0..])) return false;
                    self.modes.key_format = @as([8]u16, @splat(0));
                    return true;
                }
            },
            .pointer_mode => |value| {
                if (self.modes.pointer_mode == value) return false;
                self.modes.pointer_mode = value;
                return true;
            },
            .reverse_wraparound_mode => |enabled| return self.setDecMode(45, enabled),
            .extended_reverse_wraparound_mode => |enabled| {
                return self.setDecMode(1045, enabled);
            },
            .alternate_scroll => |enabled| return self.setDecMode(1007, enabled),
            .meta_sends_escape => |enabled| return self.setDecMode(1036, enabled),
            .report_key_up => |enabled| return self.setDecMode(1337, enabled),
            .bracketed_paste => |enabled| return replaceBool(&self.modes.bracketed_paste, enabled),
            .synchronized_output => |enabled| return replaceBool(&self.modes.synchronized_output, enabled),
            .inband_resize_notifications => |enabled| return self.setDecMode(2048, enabled),
            .color_preference_notifications => |enabled| return self.setDecMode(2031, enabled),
            .paste_events => |enabled| return self.setDecMode(5522, enabled),
            .termios_signals => |enabled| return self.setDecMode(19997, enabled),
            .dec_mode_set => |modes| return self.setDecModes(modes.params[0..modes.param_count], true),
            .dec_mode_reset => |modes| return self.setDecModes(modes.params[0..modes.param_count], false),
            .dec_mode_save => |modes| return self.saveDecModes(modes.params[0..modes.param_count]),
            .dec_mode_restore => |modes| return self.restoreDecModes(modes.params[0..modes.param_count]),
            // zig-audit: acknowledge unreachable
            // reason: The surrounding validation and exhaustive state machine exclude this branch; reaching it would prove an internal invariant violation.
            else => unreachable,
        }
    }

    fn decModeState(self: *const Terminal, mode_number: u16) u8 {
        return mode_report_mod.decState(decModeReportView(self), mode_number);
    }

    fn setDecModes(self: *Terminal, mode_numbers: []const u16, enabled: bool) bool {
        var changed = false;
        for (mode_numbers) |mode_number| changed = self.setDecMode(mode_number, enabled) or changed;
        return changed;
    }

    fn saveDecModes(self: *Terminal, mode_numbers: []const u16) bool {
        if (mode_numbers.len == 0) return self.saveAllModes();
        var changed = false;
        for (mode_numbers) |mode_number| {
            const index = modes_mod.savedDecModeIndex(mode_number) orelse continue;
            const state = self.decModeState(mode_number);
            if (self.modes.saved_dec_modes[index] == state) continue;
            self.modes.saved_dec_modes[index] = state;
            changed = true;
        }
        return changed;
    }

    fn restoreDecModes(self: *Terminal, mode_numbers: []const u16) bool {
        if (mode_numbers.len == 0) return self.restoreAllModes();
        var changed = false;
        for (mode_numbers) |mode_number| {
            const index = modes_mod.savedDecModeIndex(mode_number) orelse continue;
            const state = self.modes.saved_dec_modes[index];
            switch (state) {
                1 => changed = self.setDecMode(mode_number, true) or changed,
                2 => changed = self.setDecMode(mode_number, false) or changed,
                else => {},
            }
        }
        return changed;
    }

    fn saveAllModes(self: *Terminal) bool {
        const active = self.screen_state.activeConst();
        const saved: SavedAllModes = .{
            .newline_mode = self.modes.newline_mode,
            .insert_mode = active.insert_mode,
            .auto_repeat = self.modes.auto_repeat,
            .bracketed_paste = self.modes.bracketed_paste,
            .focus_reporting = self.modes.focus_reporting,
            .color_preference_notifications = self.modes.color_preference_notifications,
            .paste_events = self.modes.paste_events,
            .inband_resize_notifications = self.modes.inband_resize_notifications,
            .application_cursor_keys = self.modes.application_cursor_keys,
            .cursor_visible = active.cursor.visible,
            .auto_wrap = active.auto_wrap,
            .mouse_tracking = self.modes.mouse_tracking,
            .mouse_protocol = self.modes.mouse_protocol,
            .reverse_screen_mode = self.modes.reverse_screen_mode,
        };
        if (std.meta.eql(self.saved_all_modes, saved)) return false;
        self.saved_all_modes = saved;
        return true;
    }

    fn restoreAllModes(self: *Terminal) bool {
        const saved = self.saved_all_modes;
        var changed = self.setAnsiModes(&.{20}, saved.newline_mode);
        changed = self.setAnsiModes(&.{4}, saved.insert_mode) or changed;
        changed = self.setDecMode(8, saved.auto_repeat) or changed;
        changed = self.setDecMode(2004, saved.bracketed_paste) or changed;
        changed = self.setDecMode(1004, saved.focus_reporting) or changed;
        changed = self.setDecMode(2031, saved.color_preference_notifications) or changed;
        changed = self.setDecMode(5522, saved.paste_events) or changed;
        changed = self.setDecMode(2048, saved.inband_resize_notifications) or changed;
        changed = self.setDecMode(1, saved.application_cursor_keys) or changed;
        changed = self.setDecMode(25, saved.cursor_visible) or changed;
        changed = self.setDecMode(7, saved.auto_wrap) or changed;
        changed = self.setMouseTracking(saved.mouse_tracking) or changed;
        changed = self.setMouseProtocol(saved.mouse_protocol) or changed;
        changed = self.setDecMode(5, saved.reverse_screen_mode) or changed;
        return changed;
    }

    fn setDecMode(self: *Terminal, mode_number: u16, enabled: bool) bool {
        const active = self.screen_state.active();
        // Cursor and geometry owners decide whether a mode consumes pending
        // autowrap. Passive toggles must not discard exact-fill state, and
        // cursor restoration must not be undone after it commits.
        const wrap_pending_before = active.wrap_pending;
        const mode_changed = switch (mode_number) {
            // Recognized unsupported modes leave even pending-wrap state untouched.
            2, 4, 20, 42 => return false,
            1 => replaceBool(&self.modes.application_cursor_keys, enabled),
            3 => result: {
                if (!self.modes.allow_column_mode) return false;
                const changed = replaceBool(&self.modes.column_mode_132, enabled);
                // A repeated selection is not a new transition; DECNCSM preserves changed transitions.
                if (!changed or self.modes.preserve_screen_on_column_mode) break :result changed;
                var screen_changed = active.eraseDisplay(.all, false);
                const cursor_before = active.cursor;
                active.cursor.setPositionByClient(
                    if (active.origin_mode) active.scroll_top else 0,
                    0,
                );
                screen_changed = active.cancelPendingWrap() or screen_changed;
                screen_changed = !std.meta.eql(cursor_before, active.cursor) or screen_changed;
                break :result screen_changed or changed;
            },
            40 => replaceBool(&self.modes.allow_column_mode, enabled),
            // MoreFix is queried by the following HT while a cursor is
            // still beyond the right edge. Its mode assignment must not
            // consume that pending wrap (pinned iTerm2 setMoreFix).
            41 => return replaceBool(&self.modes.more_fix, enabled),
            95 => replaceBool(&self.modes.preserve_screen_on_column_mode, enabled),
            5 => replaceBool(&self.modes.reverse_screen_mode, enabled),
            6 => changed: {
                const before = .{ active.origin_mode, active.cursor.row, active.cursor.col };
                active.applyScreen(.{ .origin_mode = enabled });
                break :changed !std.meta.eql(before, .{ active.origin_mode, active.cursor.row, active.cursor.col });
            },
            7 => changed: {
                const before = active.auto_wrap;
                active.applyScreen(.{ .auto_wrap = enabled });
                break :changed before != active.auto_wrap;
            },
            8 => replaceBool(&self.modes.auto_repeat, enabled),
            12 => active.cursor.setBlink(enabled),
            69 => result: {
                const inactive = if (self.screen_state.alt_active)
                    &self.screen_state.primary
                else
                    &self.screen_state.alternate;
                var changed = active.setLeftRightMarginMode(enabled);
                changed = active.cancelPendingWrap() or changed;
                changed = replaceBool(&inactive.left_right_margin_mode, enabled) or changed;
                if (!enabled) {
                    changed = inactive.left_margin != 0 or
                        inactive.right_margin != inactive.cols -| 1 or changed;
                    inactive.left_margin = 0;
                    inactive.right_margin = inactive.cols -| 1;
                }
                break :result changed;
            },
            80 => replaceBool(&self.modes.sixel_display_mode, enabled),
            25 => result: {
                var changed = replaceBool(&self.screen_state.primary.cursor.visible, enabled);
                changed = replaceBool(&self.screen_state.alternate.cursor.visible, enabled) or changed;
                break :result changed;
            },
            45 => replaceBool(&self.modes.reverse_wraparound_mode, enabled),
            66 => replaceBool(&self.modes.application_keypad, enabled),
            47 => self.switchScreenMode(enabled, .none, false),
            1047 => self.switchScreenMode(enabled, .exit, false),
            1048 => if (enabled) self.saveCursor() else self.restoreCursor(),
            1049 => self.switchScreenMode(enabled, .entry, true),
            1045 => replaceBool(&self.modes.extended_reverse_wraparound_mode, enabled),
            9 => self.setMouseTracking(if (enabled) .x10 else .off),
            1000 => self.setMouseTracking(if (enabled) .normal else .off),
            1002 => self.setMouseTracking(if (enabled) .button_event else .off),
            1003 => self.setMouseTracking(if (enabled) .any_event else .off),
            1004 => replaceBool(&self.modes.focus_reporting, enabled),
            1005 => self.setMouseProtocol(if (enabled) .utf8 else .none),
            1006 => self.setMouseProtocol(if (enabled) .sgr else .none),
            1007 => replaceBool(&self.modes.alternate_scroll, enabled),
            1015 => self.setMouseProtocol(if (enabled) .urxvt else .none),
            1016 => self.setMouseProtocol(if (enabled) .sgr_pixel else .none),
            1036 => replaceBool(&self.modes.meta_sends_escape, enabled),
            1337 => replaceBool(&self.modes.report_key_up, enabled),
            2004 => replaceBool(&self.modes.bracketed_paste, enabled),
            2026 => replaceBool(&self.modes.synchronized_output, enabled),
            2027 => result: {
                var changed = self.screen_state.primary.setGraphemeClustering(enabled);
                changed = self.screen_state.alternate.setGraphemeClustering(enabled) or changed;
                break :result changed;
            },
            2048 => replaceBool(&self.modes.inband_resize_notifications, enabled),
            2033 => replaceBool(&self.modes.visibility_reporting, enabled),
            2031 => replaceBool(&self.modes.color_preference_notifications, enabled),
            5522 => result: {
                if (!replaceBool(&self.modes.paste_events, enabled)) return false;
                advanceIdentity(&self.paste_event_generation);
                break :result true;
            },
            19997 => replaceBool(&self.modes.termios_signals, enabled),
            else => return false,
        };
        return mode_changed or wrap_pending_before != active.wrap_pending;
    }

    fn setAnsiModes(self: *Terminal, mode_numbers: []const u16, enabled: bool) bool {
        var changed = false;
        for (mode_numbers) |mode_number| switch (mode_number) {
            2 => changed = replaceBool(&self.modes.keyboard_action_mode, enabled) or changed,
            4 => {
                changed = replaceBool(&self.screen_state.primary.insert_mode, enabled) or changed;
                changed = replaceBool(&self.screen_state.alternate.insert_mode, enabled) or changed;
            },
            12 => changed = replaceBool(&self.modes.send_receive_mode, enabled) or changed,
            20 => changed = replaceBool(&self.modes.newline_mode, enabled) or changed,
            else => {},
        };
        return changed;
    }

    fn setMouseTracking(self: *Terminal, value: input.MouseTrackingMode) bool {
        if (self.modes.mouse_tracking == value) return false;
        self.modes.mouse_tracking = value;
        return true;
    }

    fn setMouseProtocol(self: *Terminal, value: input.MouseProtocol) bool {
        if (self.modes.mouse_protocol == value) return false;
        self.modes.mouse_protocol = value;
        return true;
    }

    // Clears active display, history, and cursor as one exact terminal mutation.
    fn clearBuffer(self: *Terminal) bool {
        const active = self.screen_state.active();
        var changed = active.eraseDisplay(.all, false);
        changed = active.clearScrollback() or changed;
        const cursor_before = active.cursor;
        active.cursor.setPositionByClient(0, 0);
        changed = !std.meta.eql(cursor_before, active.cursor) or changed;
        return changed;
    }

    // -------------------------------------------------------------------------
    // Borrowed observation
    // -------------------------------------------------------------------------

    /// Lends a mechanically read-only capability over this live Terminal.
    pub fn observation(self: *const Terminal) *const Observation {
        // zig-audit: acknowledge ptr_cast
        // reason: This boundary owns or proves the concrete pointee layout; the cast only adapts it to the C/opaque ABI without changing address or lifetime.
        return @ptrCast(self);
    }

    /// Reports whether mode 19997 requests foreground termios handling for typed one-byte keys.
    pub fn termiosSignals(self: *const Terminal) bool {
        return self.modes.termios_signals;
    }

    /// Opt in only when the caller handles user paste notifications and MIME reads.
    pub fn setPasteEventConsumer(self: *Terminal, enabled: bool) void {
        self.requireNoPreparedResize();
        if (replaceBool(&self.paste_event_consumer, enabled)) advanceIdentity(&self.paste_event_generation);
    }

    /// A queued gesture or permission cannot cross a disable, restore or reset.
    pub fn pasteEventGeneration(self: *const Terminal) ?u64 {
        return if (self.paste_event_consumer and self.modes.paste_events) self.paste_event_generation else null;
    }

    /// Format the complete notification into caller-owned input storage.
    pub const encodeKittyPaste = clipboard_mod.encodePaste;

    /// Reports requested mode 5522 independently of the caller capability.
    pub fn pasteEvents(self: *const Terminal) bool {
        return self.modes.paste_events;
    }

    /// Reports whether mode 1007 translates alternate-screen wheel input.
    pub fn alternateScroll(self: *const Terminal) bool {
        return self.modes.alternate_scroll;
    }

    /// Reports whether mode 1036 prefixes Meta-modified legacy input with Escape.
    pub fn metaSendsEscape(self: *const Terminal) bool {
        return self.modes.meta_sends_escape;
    }

    /// Reports whether mode 1337 requests key-release input.
    pub fn reportKeyUp(self: *const Terminal) bool {
        return self.modes.report_key_up;
    }

    /// Copies the process-lifetime semantic mutation identity.
    ///
    /// The nonzero sequence advances for accepted terminal state or consequence
    /// mutation and remains stable for rejected, ignored, or repeated no-ops.
    /// It does not identify external observation or scheduling.
    pub fn semanticSequence(self: *const Terminal) u64 {
        return self.semantic_sequence;
    }

    /// Copies the latest non-cursor mutation identity. Cursor-only feeds leave it
    /// stable, as does output bracketing; other mutations conservatively advance it. This is
    /// canonical history, independent of whether an observer misses mutations.
    pub fn contentSequence(self: *const Terminal) u64 {
        return self.content_sequence;
    }

    /// Borrows terminal cells and cursor state at one caller-selected history offset.
    ///
    /// The offset is clamped to retained primary history. VT retains no
    /// scrolling or follow policy.
    pub fn semanticView(self: *const Terminal, history_offset: u32) SemanticView {
        return visibleView(&self.screen_state, history_offset);
    }

    /// Copies terminal colors and reverse-screen state.
    pub fn presentation(self: *const Terminal) Presentation {
        const active = self.screen_state.activeConst();
        const colors = self.properties.colors;
        return .{
            .palette = colors.palette,
            .foreground = colors.foreground,
            .background = colors.background,
            .bold = colors.bold,
            .cursor = active.cursor.cursor_color orelse colors.cursor,
            .cursor_text = active.cursor.cursor_text_color orelse colors.cursor_text,
            .selection_background = colors.selection_background,
            .selection_foreground = colors.selection_foreground,
            .visual_bell = colors.visual_bell,
            .transparent_background = colors.transparent_background,
            .reverse_screen = self.modes.reverse_screen_mode,
        };
    }

    /// Borrows decoded images and placements at one caller-selected history offset.
    pub fn images(self: *const Terminal, history_offset: u32) Images {
        const view = visibleView(&self.screen_state, history_offset);
        const cell = self.cellPixelSize();
        const bank: graphics_mod.Bank = if (view.is_alternate_screen) .alternate else .primary;
        return .{
            // zig-audit: acknowledge ptr_cast
            // reason: This boundary owns or proves the concrete pointee layout; the cast only adapts it to the C/opaque ABI without changing address or lifetime.
            .plane = @ptrCast(self.graphics),
            .bank = bank,
            .view = view,
            .visible_row_start = if (view.is_alternate_screen)
                view.start
            else
                @as(u64, view.history_row_base) + view.start,
            .rows = view.rows,
            .semantic_generation = self.semantic_sequence,
            .generation = self.graphics.generation(),
            .content_generation = self.graphics.imageGeneration(),
            .cell_pixel_width = if (cell) |value| value.width else 0,
            .cell_pixel_height = if (cell) |value| value.height else 0,
        };
    }

    /// Advances retained image and SGR text phases against caller monotonic time.
    ///
    /// VT owns frame selection and semantic identity but owns no clock or
    /// scheduler. The caller supplies monotonic nanoseconds and may use
    /// `next_ms` to arrange its next service turn. Only an image-frame/run-state
    /// mutation advances canonical semantic identity; text blinking never does.
    pub fn serviceAnimations(self: *Terminal, timestamp_ns: u64) AnimationService {
        self.requireNoPreparedResize();
        const tick: graphics_mod.AnimationTick = if (self.graphics.hasRunningAnimations(graphicsBank(self))) active: {
            var visible: [maximum_images]bool = @splat(false);
            const observed_images = self.images(0);
            observed_images.collectAnimationVisibility(&visible);
            break :active self.graphics.advanceAnimations(timestamp_ns / std.time.ns_per_ms, &visible);
        } else .{ .changed = false, .semantic_changed = false, .next_ms = null };
        if (tick.semantic_changed) {
            advanceIdentity(&self.semantic_sequence);
            self.content_sequence = self.semantic_sequence;
        }
        if (!self.screen_state.active().hasBlinkingInk()) {
            self.text_blink_origin_ms = null;
            self.text_blink_visible = true;
            return .{ .changed = tick.changed, .next_ms = tick.next_ms };
        }
        const now_ms = timestamp_ns / std.time.ns_per_ms;
        if (self.text_blink_origin_ms == null or now_ms < self.text_blink_origin_ms.?) {
            self.text_blink_origin_ms = now_ms;
            self.text_blink_visible = true;
        }
        const elapsed = now_ms - self.text_blink_origin_ms.?;
        const interval_ms: u32 = 500;
        const visible = (elapsed / interval_ms) % 2 == 0;
        const changed = visible != self.text_blink_visible;
        self.text_blink_visible = visible;
        const next = interval_ms - @as(u32, @intCast(elapsed % interval_ms));
        return .{ .changed = tick.changed or changed, .next_ms = if (tick.next_ms) |earlier| @min(earlier, next) else next };
    }

    /// Presentation phase from the last caller-supplied animation service.
    /// Canonical text, history and image generations remain independent.
    pub fn textBlinkVisible(self: *const Terminal) bool {
        return self.text_blink_visible;
    }

    /// Copies the coherent mode-directed caller interaction state.
    pub fn interactionState(self: *const Terminal) InteractionState {
        return .{
            .keyboard_action_mode = self.modes.keyboard_action_mode,
            .auto_repeat = self.modes.auto_repeat,
            .newline_mode = self.modes.newline_mode,
            .application_cursor_keys = self.modes.application_cursor_keys,
            .application_keypad = self.modes.application_keypad,
            .modify_other_keys = self.modes.modify_other_keys,
            .key_format_resource_4 = self.modes.key_format[4],
            .kitty_keyboard_flags = self.kitty.activeScreenConst(self.screen_state.alt_active).keyboard.flags,
            .meta_sends_escape = self.modes.meta_sends_escape,
            .report_key_up = self.modes.report_key_up,
            .bracketed_paste = self.modes.bracketed_paste,
            .focus_reporting = self.modes.focus_reporting,
            .mouse_tracking = self.modes.mouse_tracking,
            .mouse_protocol = self.modes.mouse_protocol,
            .termios_signals = self.modes.termios_signals,
            .alternate_scroll = self.modes.alternate_scroll,
            .paste_events = self.modes.paste_events,
            .inband_resize_notifications = self.modes.inband_resize_notifications,
            .pointer_mode = self.modes.pointer_mode,
        };
    }

    // -------------------------------------------------------------------------
    // Properties and caller-neutral consequences
    // -------------------------------------------------------------------------

    /// Reports whether synchronized-output mode is enabled.
    pub fn synchronizedOutput(self: *const Terminal) bool {
        return self.modes.synchronized_output;
    }

    /// Retained task progress is terminal state, not a queued notification.
    pub const Progress = progress_mod.State;
    /// Pure, borrowed OSC 7501 grammar for typed caller status handling.
    pub const ProgramStatus = program_status_mod;
    /// Copies current retained task progress without a notification side effect.
    pub fn taskProgress(self: *const Terminal) Progress {
        return self.properties.task_progress;
    }

    /// Borrows the current OSC title until terminal mutation.
    pub fn title(self: *const Terminal) ?[]const u8 {
        return self.properties.current_title;
    }

    /// Borrows the current OSC icon title until terminal mutation.
    pub fn icon(self: *const Terminal) ?[]const u8 {
        return self.properties.current_icon;
    }

    /// Borrows the latest child-reported working directory.
    pub fn workingDirectory(self: *const Terminal) ?WorkingDirectory {
        return self.properties.working_directory;
    }

    /// Borrows the latest child-reported remote host identity.
    pub fn remoteHost(self: *const Terminal) ?[]const u8 {
        return self.properties.remote_host;
    }

    /// Borrows the latest shell-integration identity.
    pub fn shellIntegration(self: *const Terminal) ?Terminal.ShellIntegration {
        const integration = self.properties.shell_integration orelse return null;
        return .{ .version = integration.version, .shell = integration.shell };
    }

    /// Copies the latest shell-mark semantic state.
    pub fn shellMark(self: *const Terminal) Terminal.ShellMark {
        const mark = self.properties.shell_mark;
        return .{
            .generation = mark.generation,
            .kind = mark.kind,
            .status = mark.status,
            .metadata = mark.metadata,
        };
    }

    /// Enables only a real embedding host's opt-in OSC 7501 consumer.
    /// When disabled, reports and queries are ignored without any UI or
    /// retained consequence. The host owns per-id status and reset policy.
    pub fn setProgramStatusConsumer(self: *Terminal, enabled: bool) void {
        self.requireNoPreparedResize();
        self.program_status_consumer = enabled;
    }

    /// Ordered status occurrences must reach their host, not a lossy pressure fallback.
    pub fn hasPendingProgramStatus(self: *const Terminal) bool {
        return self.consequences.program_status_count != 0;
    }

    /// Host preference queries must be resolved before later stream replies
    /// can overtake them. The embedding owner, not VT, supplies the preference.
    pub fn hasPendingColorPreferenceQuery(self: *const Terminal) bool {
        return self.consequences.color_preference_query_count != 0;
    }

    /// An ordered OSC 5522 packet awaits host policy before later replies.
    pub fn hasPendingKittyClipboard(self: *const Terminal) bool {
        return self.consequences.hasKittyClipboard();
    }

    /// Borrows the oldest retained consequence across every protocol family.
    pub fn consequenceHead(self: *const Terminal) ?Consequence {
        const head = self.consequences.head() orelse return null;
        return switch (head) {
            .clipboard => |value| clipboard: {
                var request = value;
                request.write_owned = self.kitty_write != null and value.protocol == .kitty_5522;
                break :clipboard .{ .clipboard = request };
            },
            .notification => |value| .{ .notification = value },
            .program_status => |value| .{ .program_status = value },
            .pointer_shape => |value| .{ .pointer_shape = value },
            .file_transfer => |value| .{ .file_transfer = value },
            .drag_drop => |value| .{ .drag_drop = value },
            .container => |value| .{ .container = value },
            .color_preference => |id| .{ .color_preference_query = .{ .id = id } },
            .media_copy => |value| .{ .media_copy = value },
            .bell => |id| .{ .bell = .{ .id = id } },
            .legacy_control => |value| .{ .legacy_control = value },
            .dcs => |value| .{ .dcs = value },
            .string => |value| .{ .string_control = value },
        };
    }

    /// Returns the total bounded consequence count across every protocol family.
    pub fn consequenceCount(self: *const Terminal) u16 {
        return self.consequences.count();
    }

    /// Consumes the exact global head after external policy handles it.
    ///
    /// Clipboard and container queries remain retained until their typed reply
    /// operation serializes protocol-mandated bytes.
    pub fn consumeConsequence(
        self: *Terminal,
        id: u64,
    ) ConsumeConsequenceError!void {
        self.requireNoPreparedResize();
        const head = self.consequenceHead() orelse return error.StaleConsequence;
        if (head.id() != id) return error.StaleConsequence;
        if (head.requiresReply()) return error.ReplyRequired;
        self.consequences.consumeHead(id) catch return error.StaleConsequence;
        advanceIdentity(&self.semantic_sequence);
        self.content_sequence = self.semantic_sequence;
    }

    /// Returns the number of primary-history rows lost to bounded allocation failure.
    fn historyLossCount(self: *const Terminal) u64 {
        return self.screen_state.primary.history_loss_generation;
    }

    /// Returns canonical hard-reset identity, independently of retained history rows.
    pub fn resetSequence(self: *const Terminal) u64 {
        return self.consequences.terminal_reset_generation;
    }

    /// Returns the terminal reset identity governing pointer-shape stacks.
    pub fn pointerShapeResetSequence(self: *const Terminal) u64 {
        return self.resetSequence();
    }

    /// Reports whether mode 2031 requests color-preference notifications.
    pub fn colorPreferenceNotifications(self: *const Terminal) bool {
        return self.modes.color_preference_notifications;
    }

    // -------------------------------------------------------------------------
    // Logical output and text extraction
    // -------------------------------------------------------------------------

    /// Copies finalized primary logical lines after `cursor` and one observation-scoped open line.
    pub fn copyLogicalOutput(
        self: *const Terminal,
        allocator: std.mem.Allocator,
        cursor: u64,
        max_lines: u16,
        max_bytes: usize,
    ) LogicalOutputError!LogicalOutputResult {
        if (max_lines == 0 or max_bytes == 0 or max_bytes > Screen.retained_output_bytes_max) {
            return error.InvalidLimit;
        }
        const primary = &self.screen_state.primary;
        const lines = primary.output_lines orelse &.{};
        const count = primary.output_lines_count;
        const newest = primary.next_output_id - 1;
        const oldest = if (count == 0)
            primary.next_output_id
        else
            lines[@intCast(primary.output_lines_start)].id;
        if (cursor > newest) return .{ .cursor_ahead = newest };
        if (oldest > 1 and cursor < oldest - 1) return .{ .cursor_stale = oldest };

        var text = std.ArrayList(u8).empty;
        errdefer text.deinit(allocator);
        var losses = std.ArrayList(LogicalOutputLoss).empty;
        errdefer losses.deinit(allocator);
        var entry_count: u16 = 0;
        var line_count: u16 = 0;
        var output_cursor = cursor;
        var more = false;
        var logical_index: u16 = 0;
        while (logical_index < count) : (logical_index += 1) {
            const slot = (primary.output_lines_start + @as(u32, @intCast(logical_index))) %
                @as(u32, @intCast(lines.len));
            const line = lines[@intCast(slot)];
            std.debug.assert(line.id != 0);
            if (line.id <= cursor) continue;
            if (entry_count == max_lines) {
                more = true;
                break;
            }
            switch (line.value) {
                .loss => |loss| {
                    try losses.append(allocator, .{
                        .id = line.id,
                        .byte_count = loss.byte_count,
                        .reason = loss.reason,
                    });
                },
                .text => |line_text| {
                    const line_len: usize = line_text.len;
                    const separator: usize = if (line_count == 0) 0 else 1;
                    const remaining = max_bytes - text.items.len;
                    if (separator > remaining or line_len > remaining - separator) {
                        if (entry_count == 0) return .{ .line_too_long = line.id };
                        more = true;
                        break;
                    }
                    if (separator != 0) try text.append(allocator, '\n');
                    // zig-audit: acknowledge orelse_unreachable
                    // reason: The owner invariant established before this lookup guarantees the value exists; absence would mean internal state corruption.
                    const storage = primary.output_text orelse unreachable;
                    for (line_text.slices(storage)) |slice| {
                        try text.appendSlice(allocator, slice);
                    }
                    line_count += 1;
                },
            }
            if (more) break;
            entry_count += 1;
            output_cursor = line.id;
        }
        var open_line_omitted = false;
        const open_line = copyOpenOutputLine(
            allocator,
            primary,
            max_bytes - text.items.len,
        ) catch |failure| switch (failure) {
            error.LineTooLong => if (entry_count == 0)
                return .open_line_too_long
            else blk: {
                open_line_omitted = true;
                break :blk try allocator.dupe(u8, "");
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        errdefer allocator.free(open_line);
        const owned_text = try text.toOwnedSlice(allocator);
        errdefer allocator.free(owned_text);
        const owned_losses = try losses.toOwnedSlice(allocator);
        errdefer allocator.free(owned_losses);
        const semantic_sequence = self.semantic_sequence;
        return .{ .output = .{
            .allocator = allocator,
            .text = owned_text,
            .open_line = open_line,
            .open_line_omitted = open_line_omitted,
            .losses = owned_losses,
            .oldest = oldest,
            .cursor = output_cursor,
            .newest = newest,
            .line_count = line_count,
            .more = more,
            .semantic_sequence = semantic_sequence,
        } };
    }

    /// Returns the current finalized primary-output retention bounds.
    pub fn logicalOutputRange(self: *const Terminal) LogicalOutputRange {
        const primary = &self.screen_state.primary;
        const lines = primary.output_lines orelse &.{};
        const count = primary.output_lines_count;
        return .{
            .oldest = if (count == 0)
                primary.next_output_id
            else
                lines[@intCast(primary.output_lines_start)].id,
            .newest = primary.next_output_id - 1,
        };
    }

    /// Borrows the URI interned for one nonzero cell hyperlink identity.
    pub fn hyperlinkUri(self: *const Terminal, link_id: u32) ?[]const u8 {
        return self.properties.hyperlinkUriForId(link_id);
    }

    /// Normalizes selected endpoints to retained semantic leads and reading order.
    pub fn normalizeTextRange(self: *const Terminal, range: TextRange) error{InvalidRange}!TextRange {
        return normalizedTextRange(&self.screen_state, range);
    }

    /// Copies one caller-supplied semantic cell range as UTF-8.
    ///
    /// Rows use stable projected history-and-screen coordinates. The caller
    /// owns the returned slice and must free it with `allocator`.
    pub fn copyText(
        self: *const Terminal,
        allocator: std.mem.Allocator,
        range: TextRange,
        max_bytes: usize,
    ) TextError![]const u8 {
        return copyTextRange(allocator, &self.screen_state, range, max_bytes);
    }

    // -------------------------------------------------------------------------
    // Caller input and child replies
    // -------------------------------------------------------------------------

    /// True when Xterm mouse or DEC locator reporting needs caller pointer input.
    /// Querying this value does not consume locator one-shot/filter state.
    pub fn pointerReportingRequested(self: *const Terminal) bool {
        return self.modes.mouse_tracking != .off or self.locator.mode != .disabled;
    }

    /// Encode one caller input event according to current terminal modes.
    ///
    /// Key/mouse/focus results borrow scratch or event bytes. Paste and
    /// committed text may allocate through allocator; callers must always
    /// call deinit on the returned value. Length overflow is separate from
    /// allocator exhaustion. Mouse input may also fail while retaining a
    /// bounded locator report; failure preserves pending output and report
    /// latches.
    pub fn encodeInput(
        self: *Terminal,
        allocator: std.mem.Allocator,
        scratch: *InputScratch,
        event: InputEvent,
    ) InputError!EncodedInput {
        self.requireNoPreparedResize();
        return switch (event) {
            .bytes => |bytes| .{ .bytes = bytes },
            .committed_text => |text| if (self.modes.keyboard_action_mode)
                .{}
            else
                try input.encodeCommittedText(allocator, text, self.kitty.activeScreenConst(self.screen_state.alt_active).keyboard.flags),
            .key => |key| .{ .bytes = try self.encodeKeyInput(scratch, key) },
            .mouse => |mouse| .{ .bytes = try self.encodeMouseInput(scratch, mouse) },
            .focus => |focus| .{ .bytes = self.encodeFocusInput(scratch, focus) },
            .paste => |text| input.encodePaste(self.modes.bracketed_paste, allocator, text),
        };
    }

    fn encodeKeyInput(
        self: *Terminal,
        scratch: *InputScratch,
        event: input.KeyEvent,
    ) error{ InvalidUtf8, InvalidText, KeyTextLimit }![]const u8 {
        if (self.modes.keyboard_action_mode) return scratch.buf[0..0];
        if (!self.modes.auto_repeat and event.action == .repeat) return scratch.buf[0..0];
        const kitty_flags = self.kitty.activeScreenConst(
            self.screen_state.alt_active,
        ).keyboard.flags;
        if (event.platform_text) {
            if (event.key != .unicode or event.legacy_text.len != 0) return error.InvalidText;
            if (event.text.len > input.max_text_bytes) return error.KeyTextLimit;
            const extent = try input.committedTextCapacity(event.text);
            std.debug.assert(extent <= 4 * event.text.len + 5);
            if (kitty_flags & 8 == 0)
                return if (event.action == .release) scratch.buf[0..0] else event.text;
        }
        comptime std.debug.assert(@sizeOf(InputScratch) >=
            input.max_kitty_encoded_bytes);
        const encoded = input.encodeEvent(
            scratch.buf[0..],
            event.key,
            event.mods,
            event.action,
            event.shifted,
            event.alternate,
            event.legacy_text,
            event.text,
            self.modes.application_cursor_keys,
            self.modes.application_keypad,
            self.modes.modify_other_keys,
            self.modes.key_format[4],
            kitty_flags,
        ) catch |failure| switch (failure) {
            error.InvalidUtf8 => return error.InvalidUtf8,
            error.InvalidText => return error.InvalidText,
            error.KeyTextLimit => return error.KeyTextLimit,
            // InputScratch is mechanically larger than the complete encoding
            // bound asserted above; callers cannot reach this encoder error.
            // zig-audit: acknowledge unreachable
            // reason: The surrounding validation and exhaustive state machine exclude this branch; reaching it would prove an internal invariant violation.
            error.EncodingLimit => unreachable,
        };
        if (self.modes.meta_sends_escape and event.mods.alt and
            event.legacy_text.len != 0 and
            encoded.ptr == event.legacy_text.ptr and encoded.len == event.legacy_text.len)
        {
            if (encoded.len >= scratch.buf.len) return error.KeyTextLimit;
            std.mem.copyBackwards(u8, scratch.buf[1 .. encoded.len + 1], encoded);
            scratch.buf[0] = 0x1b;
            return scratch.buf[0 .. encoded.len + 1];
        }
        if (self.modes.newline_mode and
            event.key == .named and
            event.key.named == .enter and
            std.mem.eql(u8, encoded, "\r"))
        {
            return input.writeScratch(scratch, "\r\n");
        }
        return encoded;
    }

    fn encodeMouseInput(self: *Terminal, scratch: *InputScratch, event: input.MouseEvent) replies.AppendError![]const u8 {
        try self.locator.handleMouseEvent(&self.reply_buffer, scratch.buf[0..], event);
        const encoded = input.encodeMouse(scratch.buf[0..], event, self.modes.mouse_tracking, self.modes.mouse_protocol);
        std.debug.assert(encoded.len <= scratch.buf.len);
        return encoded;
    }

    fn encodeFocusInput(self: *Terminal, scratch: *InputScratch, event: input.FocusEvent) []const u8 {
        self.locator.setActive(event == .in);
        if (!self.modes.focus_reporting) return scratch.buf[0..0];
        return input.writeScratch(scratch, switch (event) {
            .in => "\x1b[I",
            .out => "\x1b[O",
        });
    }

    /// Borrows ordered protocol reply bytes until the next terminal mutation.
    pub fn replyBytes(self: *const Terminal) []const u8 {
        return self.reply_buffer.bytes();
    }

    /// Consumes one successfully written reply prefix without allocating.
    ///
    /// A count larger than `replyBytes().len` preserves the complete queue.
    pub fn consumeReplyBytes(self: *Terminal, count: usize) ReplyConsumeError!void {
        self.requireNoPreparedResize();
        try self.reply_buffer.consumePrefix(count);
        advanceIdentity(&self.semantic_sequence);
        self.content_sequence = self.semantic_sequence;
    }

    /// Drain and decode a pending OSC 52 clipboard-set consequence.
    ///
    /// A returned slice is owned by `allocator`; `null` means no decodable set
    /// request was pending. Allocation failure preserves the request.
    pub fn takeClipboard(
        self: *Terminal,
        generation: u64,
        allocator: std.mem.Allocator,
    ) error{ OutOfMemory, StaleClipboardRequest }!?[]u8 {
        self.requireNoPreparedResize();
        const consequence = self.consequenceHead() orelse return error.StaleClipboardRequest;
        if (consequence.id() != generation or std.meta.activeTag(consequence) != .clipboard)
            return error.StaleClipboardRequest;
        const request = consequence.clipboard;
        if (request.protocol != .osc52 or request.kind != .set) return null;
        const decoded = clipboard_mod.decodeSet(allocator, request.payload) catch |failure| switch (failure) {
            error.OutOfMemory => return error.OutOfMemory,
            // zig-audit: acknowledge panic
            // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
            else => @panic("retained OSC 52 set failed prior grammar validation"),
        };
        self.consequences.consumeHead(generation) catch return error.StaleClipboardRequest;
        advanceIdentity(&self.semantic_sequence);
        self.content_sequence = self.semantic_sequence;
        return decoded;
    }

    /// Copies one decoded FIFO-head OSC 52 set without consuming it.
    ///
    /// The caller owns a successful slice with `allocator`. Stale identity,
    /// allocation failure, and the caller byte bound preserve the exact head.
    pub fn copyClipboard(
        self: *Terminal,
        generation: u64,
        allocator: std.mem.Allocator,
        max_bytes: usize,
    ) error{ OutOfMemory, StaleClipboardRequest, ClipboardLimit }!?[]u8 {
        const consequence = self.consequenceHead() orelse return error.StaleClipboardRequest;
        if (consequence.id() != generation or std.meta.activeTag(consequence) != .clipboard)
            return error.StaleClipboardRequest;
        const request = consequence.clipboard;
        if (request.protocol != .osc52 or request.kind != .set) return null;
        const decoded_len: usize = @intCast(
            clipboard_mod.decodedSetSize(request.payload) catch
                // zig-audit: acknowledge panic
                // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
                @panic("retained OSC 52 set failed prior grammar validation"),
        );
        if (decoded_len > max_bytes) return error.ClipboardLimit;
        return clipboard_mod.decodeSet(allocator, request.payload) catch |failure| switch (failure) {
            error.OutOfMemory => return error.OutOfMemory,
            // zig-audit: acknowledge panic
            // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
            else => @panic("retained OSC 52 set failed prior grammar validation"),
        };
    }

    /// Queue one caller-approved OSC 52 reply and consume its query only after complete bounded serialization.
    pub fn replyClipboard(self: *Terminal, generation: u64, bytes: []const u8) ClipboardReplyError!bool {
        self.requireNoPreparedResize();
        const consequence = self.consequenceHead() orelse return error.StaleClipboardRequest;
        if (consequence.id() != generation or std.meta.activeTag(consequence) != .clipboard)
            return error.StaleClipboardRequest;
        const request = consequence.clipboard;
        if (request.protocol != .osc52 or request.kind != .query) return false;
        try clipboard_mod.appendQueryReply(&self.reply_buffer, self.allocator, request.selection, bytes);
        self.consequences.consumeHead(generation) catch return error.StaleClipboardRequest;
        advanceIdentity(&self.semantic_sequence);
        self.content_sequence = self.semantic_sequence;
        return true;
    }

    fn kittyClipboardHead(self: *const Terminal, generation: u64) error{StaleClipboardRequest}!ClipboardRequest {
        const consequence = self.consequenceHead() orelse return error.StaleClipboardRequest;
        if (consequence.id() != generation or std.meta.activeTag(consequence) != .clipboard)
            return error.StaleClipboardRequest;
        const request = consequence.clipboard;
        if (request.protocol != .kitty_5522 or request.kind != .packet) return error.StaleClipboardRequest;
        return request;
    }

    /// Inspect the exact FIFO-head read without consuming it or granting
    /// permission. Decoded MIME names borrow only the supplied scratch.
    pub fn inspectKittyClipboardRead(self: *const Terminal, generation: u64, scratch: *KittyReadScratch) error{StaleClipboardRequest}!?KittyReadRequest {
        const request = try self.kittyClipboardHead(generation);
        return clipboard_mod.inspectKittyRead(request.payload, scratch);
    }

    /// Serialize one caller-approved read step. Callers own location,
    /// permission, data snapshot and transport scheduling; service this
    /// head before feeding later reply-generating input. No data is retained
    /// beyond the bounded reply buffer and one small MIME cursor.
    pub fn replyKittyClipboardRead(self: *Terminal, generation: u64, reply: KittyReadReply) KittyReadReplyError!void {
        self.requireNoPreparedResize();
        const request = try self.kittyClipboardHead(generation);
        const next = try clipboard_mod.appendKittyRead(&self.reply_buffer, request.payload, self.consequences.kitty_read, reply);
        if (next) |cursor| {
            self.consequences.kitty_read = cursor;
        } else {
            self.consequences.consumeHead(generation) catch return error.StaleClipboardRequest;
        }
        advanceIdentity(&self.semantic_sequence);
        self.content_sequence = self.semantic_sequence;
    }

    /// Atomically answer a period-only inventory query with one bounded
    /// metadata packet. No partial read cursor or reply survives rejection.
    pub fn replyKittyClipboardInventory(self: *Terminal, generation: u64, location: KittyLocation, names: []const []const u8) KittyReadReplyError!void {
        return self.replyKittySnapshot(generation, location, .{ .inventory = names });
    }

    /// Total decoded bytes across all representations in one reply.
    pub const kitty_snapshot_limit = clipboard_mod.snapshot_limit;
    /// Each item is borrowed only while admitting this reply.
    pub const KittyRepresentation = clipboard_mod.Representation;

    /// Caller-owned progress for a complete, committed read response.
    pub const KittyReadStream = clipboard_mod.ReadStream;

    /// Irreversibly admit the exact ordered snapshot into an exclusive
    /// caller-owned output tail. Keep all item borrows stable until DONE.
    pub fn takeKittyClipboardStream(self: *Terminal, generation: u64, location: KittyLocation, items: []const KittyRepresentation) KittyReadReplyError!KittyReadStream {
        self.requireNoPreparedResize();
        const request = try self.kittyClipboardHead(generation);
        if (request.read_started) return error.InvalidClipboardResponse;
        if (self.reply_buffer.len() != 0) return error.ReplyLimit;
        const stream = try KittyReadStream.init(request.payload, location, items);
        self.consequences.consumeHead(generation) catch return error.StaleClipboardRequest;
        advanceIdentity(&self.semantic_sequence);
        self.content_sequence = self.semantic_sequence;
        return stream;
    }

    /// Admit all requested representations for this selection together. Missing
    /// and empty types occupy their exact slot without emitting DATA.
    pub fn replyKittyClipboardPayload(self: *Terminal, generation: u64, location: KittyLocation, items: []const KittyRepresentation) KittyReadReplyError!void {
        return self.replyKittySnapshot(generation, location, .{ .payload = items });
    }

    const KittySnapshot = union(enum) {
        inventory: []const []const u8,
        payload: []const KittyRepresentation,
    };

    fn replyKittySnapshot(self: *Terminal, generation: u64, location: KittyLocation, snapshot: KittySnapshot) KittyReadReplyError!void {
        self.requireNoPreparedResize();
        const request = try self.kittyClipboardHead(generation);
        if (request.read_started) return error.InvalidClipboardResponse;
        const output = &self.reply_buffer;
        const before = output.len();
        errdefer output.truncate(before);
        switch (snapshot) {
            .inventory => |names| {
                var scratch: KittyReadScratch = undefined;
                const read = clipboard_mod.inspectKittyRead(request.payload, &scratch) orelse return error.InvalidClipboardResponse;
                if (!std.mem.eql(u8, read.mime_types, ".")) return error.InvalidClipboardResponse;
                const start = try clipboard_mod.appendKittyRead(output, request.payload, null, .{ .begin = location });
                const listed = try clipboard_mod.appendKittyRead(output, request.payload, start, .{ .list = .{ .names = names, .last = true } });
                const done = try clipboard_mod.appendKittyRead(output, request.payload, listed, .done);
                std.debug.assert(done == null);
            },
            .payload => |items| try clipboard_mod.appendSnapshot(output, request.payload, location, items),
        }
        self.consequences.consumeHead(generation) catch return error.StaleClipboardRequest;
        advanceIdentity(&self.semantic_sequence);
        self.content_sequence = self.semantic_sequence;
    }

    /// Declines the exact FIFO-head OSC 5522 packet under caller policy.
    /// Valid starts receive EPERM, invalid encoded writes receive EINVAL,
    /// and other packets are ignored. A started read must complete or reset.
    pub fn declineKittyClipboard(self: *Terminal, generation: u64) KittyReadReplyError!void {
        self.requireNoPreparedResize();
        const request = try self.kittyClipboardHead(generation);
        if (request.read_started) return error.InvalidClipboardResponse;
        const replace_write = clipboard_mod.isKittyWriteStart(request.payload);
        if (self.kitty_write != null and !replace_write) {
            var scratch: KittyReadScratch = undefined;
            if (clipboard_mod.inspectKittyRead(request.payload, &scratch) == null)
                return error.InvalidClipboardResponse;
        }
        try clipboard_mod.appendKittyRefusal(&self.reply_buffer, request.payload);
        if (replace_write) self.discardKittyWrite();
        self.consequences.consumeHead(generation) catch return error.StaleClipboardRequest;
        advanceIdentity(&self.semantic_sequence);
        self.content_sequence = self.semantic_sequence;
    }

    fn discardKittyWrite(self: *Terminal) void {
        if (self.kitty_write) |writer| writer.deinit();
        self.kitty_write = null;
    }

    /// Release transient write staging when the owning host transport has
    /// retired. No reply is fabricated for a child which can no longer receive it.
    pub fn abandonKittyClipboardWrite(self: *Terminal) void {
        self.requireNoPreparedResize();
        self.discardKittyWrite();
    }

    /// Inspect a validated write start without granting any clipboard access.
    pub fn inspectKittyClipboardWrite(self: *const Terminal, generation: u64) error{StaleClipboardRequest}!?KittyLocation {
        const request = try self.kittyClipboardHead(generation);
        return clipboard_mod.inspectKittyWrite(request.payload);
    }

    /// Explicit caller approval starts one bounded transient write. An
    /// accepted fresh start replaces the previous write; allocation failure
    /// preserves the exact pending start and previous staging.
    pub fn beginKittyClipboardWrite(self: *Terminal, generation: u64, location: KittyLocation) KittyReadReplyError!void {
        self.requireNoPreparedResize();
        const request = try self.kittyClipboardHead(generation);
        if (request.read_started) return error.InvalidClipboardResponse;
        const writer = try clipboard_mod.KittyWrite.init(self.allocator, request.payload, location);
        self.discardKittyWrite();
        self.kitty_write = writer;
        self.consequences.consumeHead(generation) catch return error.StaleClipboardRequest;
        advanceIdentity(&self.semantic_sequence);
        self.content_sequence = self.semantic_sequence;
    }

    /// Process exactly one continuation. The final valid packet remains at
    /// the head until the caller accepts the prepared data or returns an error.
    /// Invalid input discards all staging before retryable error admission.
    pub fn stageKittyClipboardWrite(self: *Terminal, generation: u64) KittyReadReplyError!KittyWriteProgress {
        self.requireNoPreparedResize();
        const request = try self.kittyClipboardHead(generation);
        if (request.read_started or clipboard_mod.isKittyWriteStart(request.payload))
            return error.InvalidClipboardResponse;
        var scratch: KittyReadScratch = undefined;
        if (clipboard_mod.inspectKittyRead(request.payload, &scratch) != null)
            return error.InvalidClipboardResponse;
        var progress: KittyWriteProgress = .ignored;
        if (self.kitty_write) |writer| {
            if (writer.ready) return .ready;
            if (writer.failure == null) {
                progress = writer.stage(request.payload) catch |failure| aborted: {
                    writer.fail(switch (failure) {
                        error.InvalidClipboardResponse => .EINVAL,
                        error.ClipboardLimit => .EFBIG,
                        error.OutOfMemory => .EIO,
                    });
                    break :aborted .aborted;
                };
            }
            if (writer.failure) |status| {
                try writer.appendStatus(&self.reply_buffer, status);
                self.discardKittyWrite();
                progress = .aborted;
            }
            if (progress == .ready) return progress;
        }
        self.consequences.consumeHead(generation) catch return error.StaleClipboardRequest;
        advanceIdentity(&self.semantic_sequence);
        self.content_sequence = self.semantic_sequence;
        return progress;
    }

    /// Borrow complete data at the retained final write packet. The caller
    /// may prepare an external clipboard replacement without changing VT.
    pub fn inspectKittyClipboardWriteData(self: *const Terminal, generation: u64) KittyReadReplyError!KittyWriteView {
        const request = try self.kittyClipboardHead(generation);
        const writer = self.kitty_write orelse return error.InvalidClipboardResponse;
        if (request.read_started or !writer.ready or writer.transferred) return error.InvalidClipboardResponse;
        return writer.contents.view();
    }

    /// Move the prepared payload exactly once, without acknowledging success.
    /// The external provider now owns the bytes; VT retains the final head
    /// and original routing identity until the caller records the outcome.
    pub fn takeKittyClipboardWrite(self: *Terminal, generation: u64) KittyReadReplyError!KittyWriteData {
        self.requireNoPreparedResize();
        const request = try self.kittyClipboardHead(generation);
        const writer = self.kitty_write orelse return error.InvalidClipboardResponse;
        if (request.read_started or !writer.ready or writer.transferred) return error.InvalidClipboardResponse;
        return writer.take();
    }

    /// Serialize the recorded provider outcome. DONE requires the earlier
    /// ownership move; no payload transfer or provider action occurs here.
    pub fn acknowledgeKittyClipboardWrite(self: *Terminal, generation: u64, status: KittyWriteStatus) KittyReadReplyError!void {
        self.requireNoPreparedResize();
        const request = try self.kittyClipboardHead(generation);
        const writer = self.kitty_write orelse return error.InvalidClipboardResponse;
        if (request.read_started or !writer.ready or (status == .DONE and !writer.transferred))
            return error.InvalidClipboardResponse;
        try writer.appendStatus(&self.reply_buffer, status);
        self.discardKittyWrite();
        self.consequences.consumeHead(generation) catch return error.StaleClipboardRequest;
        advanceIdentity(&self.semantic_sequence);
        self.content_sequence = self.semantic_sequence;
    }

    /// Refuse a valid pending write start without admitting any data.
    pub fn rejectKittyClipboardWrite(self: *Terminal, generation: u64, failure: KittyWriteFailure) KittyReadReplyError!void {
        self.requireNoPreparedResize();
        const request = try self.kittyClipboardHead(generation);
        if (request.read_started) return error.InvalidClipboardResponse;
        try clipboard_mod.appendKittyWriteStartFailure(&self.reply_buffer, request.payload, failure);
        self.discardKittyWrite();
        self.consequences.consumeHead(generation) catch return error.StaleClipboardRequest;
        advanceIdentity(&self.semantic_sequence);
        self.content_sequence = self.semantic_sequence;
    }

    /// Revoke selected staging without consuming an unrelated pending head.
    /// Drop bytes immediately; retain the original route and first failure
    /// if the reply queue cannot yet accept the cancellation status.
    pub fn abortKittyClipboardWrite(self: *Terminal, failure: KittyWriteFailure) ClipboardReplyError!bool {
        self.requireNoPreparedResize();
        const writer = self.kitty_write orelse return false;
        writer.fail(switch (failure) {
            .EIO => .EIO,
            .EINVAL => .EINVAL,
            .ENOSYS => .ENOSYS,
            .EPERM => .EPERM,
            .EBUSY => .EBUSY,
            .EFBIG => .EFBIG,
        });
        try writer.appendStatus(&self.reply_buffer, writer.failure.?);
        self.discardKittyWrite();
        advanceIdentity(&self.semantic_sequence);
        self.content_sequence = self.semantic_sequence;
        return true;
    }

    /// Queue one exact reply for the matching FIFO-head OSC 22 query.
    pub fn replyPointerShape(
        self: *Terminal,
        generation: u64,
        payload: []const u8,
    ) PointerShapeReplyError!void {
        self.requireNoPreparedResize();
        const consequence = self.consequenceHead() orelse return error.StalePointerShape;
        if (consequence.id() != generation or std.meta.activeTag(consequence) != .pointer_shape)
            return error.StalePointerShape;
        const request = consequence.pointer_shape;
        if (request.payload.len == 0 or request.payload[0] != '?')
            return error.PointerShapeReplyMismatch;
        try ensureRetainedBound(byteCount(payload), pointer_shape_reply_max_bytes);
        const output = &self.reply_buffer;
        const start = byteCount(output.bytes());
        errdefer output.truncate(start);
        try output.append("\x1b]22;");
        try output.append(payload);
        try output.append("\x1b\\");
        self.consequences.consumeHead(generation) catch return error.StalePointerShape;
        advanceIdentity(&self.semantic_sequence);
        self.content_sequence = self.semantic_sequence;
    }

    /// Serializes one caller-supplied Kitty OSC 72 event without retaining caller borrows.
    pub fn encodeDragDropEvent(
        self: *Terminal,
        event: DragDropEvent,
        allocator: std.mem.Allocator,
    ) DragDropEventError![]u8 {
        var output = replies.Buffer.init(allocator);
        output.copyEncodingFrom(&self.reply_buffer);
        errdefer output.deinit();
        try output.appendControl(.terminal, .osc);
        try output.append("72;");
        var metadata: [192]u8 = undefined;
        switch (event) {
            .query => |value| {
                const header = if (value.client_id) |id|
                    std.fmt.bufPrint(&metadata, "t=q:i={d};", .{id}) catch
                        return error.ConsequenceLimit
                else
                    "t=q;";
                try output.append(header);
            },
            .move => |value| {
                if (value.mimes.len > drag_drop_packet_max_bytes) return error.ConsequenceLimit;
                const header = if (value.client_id) |id|
                    std.fmt.bufPrint(
                        &metadata,
                        "t={c}:i={d}:x={d}:y={d}:X={d}:Y={d}:o={d};",
                        .{ if (value.drop) @as(u8, 'M') else 'm', id, value.cell_x, value.cell_y, value.pixel_x, value.pixel_y, value.operation },
                    ) catch return error.ConsequenceLimit
                else
                    std.fmt.bufPrint(
                        &metadata,
                        "t={c}:x={d}:y={d}:X={d}:Y={d}:o={d};",
                        .{ if (value.drop) @as(u8, 'M') else 'm', value.cell_x, value.cell_y, value.pixel_x, value.pixel_y, value.operation },
                    ) catch return error.ConsequenceLimit;
                try output.append(header);
                try output.append(value.mimes);
            },
            .leave => |value| {
                const header = if (value.client_id) |id|
                    std.fmt.bufPrint(&metadata, "t=m:i={d}:x=-1:y=-1:X=0:Y=0:o=1;", .{id}) catch
                        return error.ConsequenceLimit
                else
                    "t=m:x=-1:y=-1:X=0:Y=0:o=1;";
                try output.append(header);
            },
            .data => |value| {
                if (value.index == 0 or value.bytes.len > drag_drop_data_max_bytes)
                    return error.InvalidArgument;
                const header = if (value.client_id) |id|
                    std.fmt.bufPrint(
                        &metadata,
                        "t=r:i={d}:x={d}:m={d};",
                        .{ id, value.index, @intFromBool(value.more) },
                    ) catch return error.ConsequenceLimit
                else
                    std.fmt.bufPrint(
                        &metadata,
                        "t=r:x={d}:m={d};",
                        .{ value.index, @intFromBool(value.more) },
                    ) catch return error.ConsequenceLimit;
                try output.append(header);
                const encoded_len = std.base64.standard.Encoder.calcSize(value.bytes.len);
                if (encoded_len > drag_drop_packet_max_bytes) return error.InvalidArgument;
                const encoded = try allocator.alloc(u8, encoded_len);
                defer allocator.free(encoded);
                const encoded_bytes = std.base64.standard.Encoder.encode(encoded, value.bytes);
                std.debug.assert(encoded_bytes.len == encoded.len);
                try output.append(encoded);
            },
            .failure => |value| {
                const header = if (value.index) |index|
                    if (value.client_id) |id|
                        std.fmt.bufPrint(
                            &metadata,
                            "t=R:i={d}:x={d};",
                            .{ id, index },
                        ) catch return error.ConsequenceLimit
                    else
                        std.fmt.bufPrint(&metadata, "t=R:x={d};", .{index}) catch
                            return error.ConsequenceLimit
                else if (value.client_id) |id|
                    std.fmt.bufPrint(&metadata, "t=R:i={d};", .{id}) catch
                        return error.ConsequenceLimit
                else
                    "t=R;";
                try output.append(header);
                try output.append(value.reason.bytes());
            },
        }
        try output.appendControl(.terminal, .st);
        return output.toOwnedSlice();
    }

    /// Queue one exact reply for the matching FIFO-head query, consuming it only after serialization.
    pub fn replyContainer(
        self: *Terminal,
        generation: u64,
        reply: ContainerReply,
    ) ContainerReplyError!void {
        self.requireNoPreparedResize();
        const consequence = self.consequenceHead() orelse return error.StaleContainerRequest;
        if (consequence.id() != generation or std.meta.activeTag(consequence) != .container)
            return error.StaleContainerRequest;
        const occurrence = consequence.container;
        if (!containerReplyMatches(occurrence.request, reply)) return error.ContainerReplyMismatch;

        const output = &self.reply_buffer;
        const start = byteCount(output.bytes());
        errdefer output.truncate(start);
        try appendContainerReply(output, self.allocator, reply);
        self.consequences.consumeHead(generation) catch return error.StaleContainerRequest;
        advanceIdentity(&self.semantic_sequence);
        self.content_sequence = self.semantic_sequence;
    }

    /// Declines one matching FIFO-head container query without fabricating state.
    ///
    /// The embedder uses this when it owns no truthful reply value. No protocol
    /// bytes are emitted; exact identity validation and consumption are atomic.
    pub fn declineContainerQuery(
        self: *Terminal,
        generation: u64,
    ) error{ StaleContainerRequest, ContainerReplyMismatch }!void {
        self.requireNoPreparedResize();
        const consequence = self.consequenceHead() orelse
            return error.StaleContainerRequest;
        if (consequence.id() != generation or
            std.meta.activeTag(consequence) != .container)
            return error.StaleContainerRequest;
        if (!isContainerQuery(consequence.container.request))
            return error.ContainerReplyMismatch;
        self.consequences.consumeHead(generation) catch
            return error.StaleContainerRequest;
        advanceIdentity(&self.semantic_sequence);
        self.content_sequence = self.semantic_sequence;
    }
};

// =============================================================================
// Caller reply helpers and structural bounds
// =============================================================================

fn containerReplyMatches(request: ContainerRequestValue, reply: ContainerReplyValue) bool {
    return switch (request) {
        .report_state => reply == .state,
        .report_position => reply == .position,
        .report_screen_cells => reply == .screen_cells,
        .report_icon_title => reply == .icon_title,
        else => false,
    };
}

fn appendContainerReply(
    output: *replies.Buffer,
    _: std.mem.Allocator,
    reply: ContainerReplyValue,
) ContainerSerializationError!void {
    var scratch: input.Scratch = .{};
    switch (reply) {
        .state => |state| try output.appendCsi(
            .iterm,
            if (state == .normal) "1t" else "2t",
        ),
        .position => |position| try output.appendCsi(
            .iterm,
            std.fmt.bufPrint(scratch.buf[0..], "3;{d};{d}t", .{ position.x, position.y }) catch
                // zig-audit: acknowledge panic
                // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
                @panic("bounded container-position reply exceeded scratch"),
        ),
        .screen_cells => |size| try output.appendCsi(
            .iterm,
            std.fmt.bufPrint(scratch.buf[0..], "9;{d};{d}t", .{ size.rows, size.cols }) catch
                // zig-audit: acknowledge panic
                // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
                @panic("bounded screen-cell reply exceeded scratch"),
        ),
        .icon_title => |title| {
            try ensureRetainedBound(byteCount(title), consequence_payload_max_bytes);
            try output.appendControl(.iterm, .osc);
            try output.append("L");
            try output.append(title);
            try output.appendControl(.iterm, .st);
        },
    }
}

fn isContainerQuery(request: ContainerRequestValue) bool {
    return switch (request) {
        .report_state, .report_position, .report_screen_cells, .report_icon_title => true,
        else => false,
    };
}

fn validateDimensions(rows: u16, cols: u16) error{InvalidDimensions}!void {
    if (rows == 0 or cols == 0) return error.InvalidDimensions;
}

fn isKeyFormatResource(resource: u8) bool {
    return resource <= 4 or resource == 6 or resource == 7;
}

comptime {
    const maximum_cell_count =
        @as(u64, std.math.maxInt(u16)) * @as(u64, std.math.maxInt(u16));
    std.debug.assert(maximum_cell_count <= std.math.maxInt(u32));
    std.debug.assert(maximum_cell_count <= std.math.maxInt(usize));
}

// =============================================================================
// Terminal owner proofs
// =============================================================================

test "direct and parsed RIS advance identity once while preserving retained work" {
    const direct = try std.testing.allocator.create(Terminal);
    defer std.testing.allocator.destroy(direct);
    try Terminal.initWithHistoryInto(direct, std.testing.allocator, 2, 8, 4);
    defer direct.deinit();
    const parsed = try std.testing.allocator.create(Terminal);
    defer std.testing.allocator.destroy(parsed);
    try Terminal.initWithHistoryInto(parsed, std.testing.allocator, 2, 8, 4);
    defer parsed.deinit();
    for ([_]*Terminal{ direct, parsed }) |terminal| {
        try terminal.setCellPixelSize(8, 16);
        try std.testing.expect((try terminal.feed("one\r\ntwo\r\nthree")).stateChanged());
    }
    const retained = direct.semanticView(0);
    try std.testing.expect(retained.history_count != 0);
    const logical = direct.logicalOutputRange();
    for ([_]*Terminal{ direct, parsed }) |terminal|
        try std.testing.expect((try terminal.feed("\x1b[?2004h\x1b[?1049hALT\x1b[6n\x1b]52;c;?\x07")).stateChanged());
    const semantic = direct.semanticSequence();
    const content = direct.contentSequence();
    try std.testing.expect(semantic == parsed.semanticSequence() and content == parsed.contentSequence());
    const reply = try std.testing.allocator.dupe(u8, direct.replyBytes());
    defer std.testing.allocator.free(reply);
    try std.testing.expect(reply.len != 0 and direct.consequenceCount() == 1);
    const request = direct.consequenceHead().?.id();
    const pointer_reset = direct.pointerShapeResetSequence();
    direct.hardReset();
    try std.testing.expectEqual(semantic + 1, direct.semanticSequence());
    try std.testing.expectEqual(content + 1, direct.contentSequence());
    try std.testing.expect((try parsed.feed("\x1bc")).stateChanged());
    try std.testing.expectEqual(semantic + 1, parsed.semanticSequence());
    try std.testing.expectEqual(content + 1, parsed.contentSequence());
    try std.testing.expectEqualDeep(direct.interactionState(), parsed.interactionState());
    try std.testing.expectEqualDeep(direct.presentation(), parsed.presentation());
    for ([_]*Terminal{ direct, parsed }) |terminal| {
        const view = terminal.semanticView(0);
        try std.testing.expect(!view.is_alternate_screen and view.rows == 2 and view.cols == 8);
        try std.testing.expect(view.cursor_row == 0 and view.cursor_col == 0);
        try std.testing.expectEqual(@as(u32, 0), view.history_count);
        try std.testing.expectEqual(retained.history_row_base + retained.history_count, view.history_row_base);
        // The finalized-output ledger is independent of viewport scrollback.
        try std.testing.expectEqualDeep(logical, terminal.logicalOutputRange());
        try std.testing.expectEqualDeep(Terminal.CellPixelSize{ .width = 8, .height = 16 }, terminal.cellPixelSize().?);
        try std.testing.expectEqualSlices(u8, reply, terminal.replyBytes());
        try std.testing.expect(terminal.consequenceHead().?.id() == request and terminal.consequenceCount() == 1);
        try std.testing.expectEqual(pointer_reset + 1, terminal.pointerShapeResetSequence());
        try terminal.consumeReplyBytes(1);
        try std.testing.expectEqualSlices(u8, reply[1..], terminal.replyBytes());
        try std.testing.expect(try terminal.replyClipboard(request, ""));
        try std.testing.expect(terminal.consequenceCount() == 0);
        try terminal.consumeReplyBytes(terminal.replyBytes().len);
        try std.testing.expect(terminal.replyBytes().len == 0);
    }
}

// Resize transaction proofs.

test "terminal resize allocation failures preserve primary state" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, resizeTerminalTransaction, .{false});
}

test "terminal resize allocation failures preserve alternate state" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, resizeTerminalTransaction, .{true});
}

test "terminal resize report allocation failures preserve state" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, resizeWithNotificationTransaction, .{});
}

test "prepared resize allocation failures and discard preserve state" {
    const backing_bytes = try std.heap.page_allocator.alloc(
        u8,
        Screen.retained_output_bytes_max * 8,
    );
    defer std.heap.page_allocator.free(backing_bytes);
    var deterministic = std.heap.FixedBufferAllocator.init(backing_bytes);
    try std.testing.checkAllAllocationFailures(
        deterministic.allocator(),
        prepareResizeDiscardTransaction,
        .{},
    );
}

fn prepareResizeDiscardTransaction(allocator: std.mem.Allocator) !void {
    var terminal = try Terminal.initWithHistory(allocator, 2, 4, 8);
    defer terminal.deinit();
    const fed = try terminal.feed("AB\r\nCD");
    try std.testing.expect(fed.stateChanged());
    const semantic_sequence = terminal.semanticSequence();
    const view_before = terminal.semanticView(0);
    const cursor_row = view_before.cursor_row;
    const cursor_col = view_before.cursor_col;
    const history_rows = view_before.history_count;

    var prepared = terminal.prepareResize(3, 5) catch |failure| {
        try std.testing.expectEqual(semantic_sequence, terminal.semanticSequence());
        try std.testing.expectEqual(@as(u16, 2), terminal.semanticView(0).rows);
        try std.testing.expectEqual(@as(u16, 4), terminal.semanticView(0).cols);
        return failure;
    };
    prepared.deinit();

    const discarded = terminal.semanticView(0);
    try std.testing.expectEqual(semantic_sequence, terminal.semanticSequence());
    try std.testing.expectEqual(@as(u16, 2), discarded.rows);
    try std.testing.expectEqual(@as(u16, 4), discarded.cols);
    try std.testing.expectEqual(cursor_row, discarded.cursor_row);
    try std.testing.expectEqual(cursor_col, discarded.cursor_col);
    try std.testing.expectEqual(history_rows, discarded.history_count);

    var reused = try terminal.prepareResize(3, 5);
    defer reused.deinit();
    reused.commit();
    try std.testing.expectEqual(semantic_sequence + 1, terminal.semanticSequence());
    try std.testing.expectEqual(@as(u16, 3), terminal.semanticView(0).rows);
    try std.testing.expectEqual(@as(u16, 5), terminal.semanticView(0).cols);
}

fn resizeWithNotificationTransaction(allocator: std.mem.Allocator) !void {
    var terminal = try Terminal.initWithHistory(allocator, 2, 4, 8);
    defer terminal.deinit();
    try terminal.setCellPixelSize(9, 17);
    const enabled = try terminal.feed("\x1b[?2048h");
    try std.testing.expect(enabled.stateChanged());
    try terminal.consumeReplyBytes(terminal.replyBytes().len);

    terminal.resize(3, 5) catch |failure| {
        try std.testing.expectEqual(@as(u16, 2), terminal.screen_state.primary.rows);
        try std.testing.expectEqual(@as(u16, 4), terminal.screen_state.primary.cols);
        try std.testing.expectEqual(@as(u16, 2), terminal.screen_state.alternate.rows);
        try std.testing.expectEqual(@as(u16, 4), terminal.screen_state.alternate.cols);
        try std.testing.expectEqualStrings("", terminal.replyBytes());
        return failure;
    };
    try std.testing.expectEqualStrings("\x1b[48;3;5;51;45t", terminal.replyBytes());
}

test "prepared resize commits exact eight-bit report once" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 4);
    defer terminal.deinit();
    try terminal.setCellPixelSize(9, 17);
    const configured = try terminal.feed("\x1b[?2048h\x1b G");
    try std.testing.expect(configured.stateChanged());
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    const semantic_sequence = terminal.semanticSequence();

    var prepared = try terminal.prepareResize(3, 5);
    defer prepared.deinit();
    try std.testing.expectEqualStrings("", terminal.replyBytes());
    try std.testing.expectEqual(semantic_sequence, terminal.semanticSequence());
    prepared.commit();

    try std.testing.expectEqualStrings("\x9b48;3;5;51;45t", terminal.replyBytes());
    try std.testing.expectEqual(semantic_sequence + 1, terminal.semanticSequence());
}

fn resizeTerminalTransaction(allocator: std.mem.Allocator, alternate_active: bool) !void {
    var terminal = try Terminal.initWithHistory(allocator, 2, 4, 8);
    defer terminal.deinit();

    terminal.screen_state.primary.cells.?[0].codepoint = 'P';
    terminal.screen_state.primary.cells.?[1].codepoint = 'R';
    terminal.screen_state.alternate.cells.?[0].codepoint = 'A';
    terminal.screen_state.alternate.cells.?[1].codepoint = 'L';
    terminal.screen_state.alt_active = alternate_active;
    terminal.screen_state.primary.cursor.setDefaultStyle(.{ .shape = .bar, .blink = false });
    terminal.screen_state.alternate.cursor.setDefaultStyle(.{ .shape = .underline, .blink = true });
    terminal.screen_state.primary.left_right_margin_mode = true;
    terminal.screen_state.primary.left_margin = 1;
    terminal.screen_state.primary.right_margin = 2;
    try std.testing.expect(!terminal.screen_state.primary.tab_stops.clearAll());
    try std.testing.expect(terminal.screen_state.primary.tab_stops.set(1));
    try std.testing.expect(terminal.screen_state.primary.tab_stops.set(3));
    try std.testing.expect(!terminal.screen_state.alternate.tab_stops.clearAll());
    try std.testing.expect(terminal.screen_state.alternate.tab_stops.set(2));
    const primary_tabs = terminal.screen_state.primary.tab_stops.stops.?;
    const alternate_tabs = terminal.screen_state.alternate.tab_stops.stops.?;
    const primary_history_count = terminal.screen_state.primary.historyCount();
    const primary_history_cell = terminal.screen_state.primary.historyRowAt(0, 0);
    const alternate_cell = terminal.screen_state.alternate.cellAt(0, 0);
    const semantic_sequence_before = terminal.semanticSequence();

    terminal.resize(3, 3) catch |err| {
        try std.testing.expectEqual(@as(u16, 2), terminal.screen_state.primary.rows);
        try std.testing.expectEqual(@as(u16, 4), terminal.screen_state.primary.cols);
        try std.testing.expectEqual(@as(u16, 2), terminal.screen_state.alternate.rows);
        try std.testing.expectEqual(@as(u16, 4), terminal.screen_state.alternate.cols);
        try std.testing.expectEqual(primary_history_count, terminal.screen_state.primary.historyCount());
        try std.testing.expectEqual(primary_history_cell, terminal.screen_state.primary.historyRowAt(0, 0));
        try std.testing.expectEqual(alternate_cell, terminal.screen_state.alternate.cellAt(0, 0));
        try std.testing.expectEqual(alternate_active, terminal.screen_state.alt_active);
        try std.testing.expectEqual(semantic_sequence_before, terminal.semanticSequence());
        try std.testing.expectEqual(primary_tabs.ptr, terminal.screen_state.primary.tab_stops.stops.?.ptr);
        try std.testing.expectEqual(alternate_tabs.ptr, terminal.screen_state.alternate.tab_stops.stops.?.ptr);
        try std.testing.expectEqualSlices(bool, &.{ false, true, false, true }, terminal.screen_state.primary.tab_stops.stops.?);
        try std.testing.expectEqualSlices(bool, &.{ false, false, true, false }, terminal.screen_state.alternate.tab_stops.stops.?);
        try std.testing.expect(terminal.screen_state.primary.left_right_margin_mode);
        try std.testing.expectEqual(@as(u16, 1), terminal.screen_state.primary.left_margin);
        try std.testing.expectEqual(@as(u16, 2), terminal.screen_state.primary.right_margin);
        try std.testing.expectEqual(.bar, terminal.screen_state.primary.cursor.default_style.shape);
        try std.testing.expectEqual(.underline, terminal.screen_state.alternate.cursor.default_style.shape);
        return err;
    };

    try std.testing.expectEqual(@as(u16, 3), terminal.screen_state.primary.rows);
    try std.testing.expectEqual(@as(u16, 3), terminal.screen_state.primary.cols);
    try std.testing.expectEqual(@as(u16, 3), terminal.screen_state.alternate.rows);
    try std.testing.expectEqual(@as(u16, 3), terminal.screen_state.alternate.cols);
    try std.testing.expectEqual(alternate_active, terminal.screen_state.alt_active);
    try std.testing.expectEqualSlices(bool, &.{ false, true, false }, terminal.screen_state.primary.tab_stops.stops.?);
    try std.testing.expectEqualSlices(bool, &.{ false, false, true }, terminal.screen_state.alternate.tab_stops.stops.?);
    try std.testing.expect(!terminal.screen_state.primary.left_right_margin_mode);
    try std.testing.expectEqual(@as(u16, 0), terminal.screen_state.primary.left_margin);
    try std.testing.expectEqual(@as(u16, 2), terminal.screen_state.primary.right_margin);
    try std.testing.expectEqual(.bar, terminal.screen_state.primary.cursor.default_style.shape);
    try std.testing.expectEqual(.underline, terminal.screen_state.alternate.cursor.default_style.shape);
    try std.testing.expectEqual(semantic_sequence_before + 1, terminal.semanticSequence());
}

test "1049 saved primary cursor follows hidden-screen resize reflow" {
    var terminal = try Terminal.initWithHistory(std.testing.allocator, 2, 10, 8);
    defer terminal.deinit();

    try std.testing.expect((try terminal.feed("1234567890abcdefghij")).stateChanged());
    try std.testing.expectEqual(@as(u16, 1), terminal.screen_state.primary.cursor.row);
    try std.testing.expectEqual(@as(u16, 9), terminal.screen_state.primary.cursor.col);
    try std.testing.expect(terminal.screen_state.primary.wrap_pending);
    try std.testing.expect((try terminal.feed("\x1b[?6n")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?2;10;1R", terminal.replyBytes());
    try terminal.consumeReplyBytes(terminal.replyBytes().len);

    try std.testing.expect((try terminal.feed("\x1b[?1049h")).stateChanged());
    try std.testing.expect(terminal.screen_state.alt_active);
    try std.testing.expect((try terminal.feed("\x1b[?6n")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?1;1;1R", terminal.replyBytes());
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    try std.testing.expectEqual(@as(u16, 1), terminal.primary_savepoint.cursor.row);
    try std.testing.expectEqual(@as(u16, 9), terminal.primary_savepoint.cursor.col);
    try std.testing.expect(terminal.primary_savepoint.wrap_pending);

    try terminal.resize(3, 5);
    try std.testing.expectEqual(@as(u32, 1), terminal.screen_state.primary.historyCount());
    try std.testing.expectEqual(@as(u16, 2), terminal.screen_state.primary.cursor.row);
    try std.testing.expectEqual(@as(u16, 4), terminal.screen_state.primary.cursor.col);
    try std.testing.expectEqual(@as(u16, 2), terminal.primary_savepoint.cursor.row);
    try std.testing.expectEqual(@as(u16, 4), terminal.primary_savepoint.cursor.col);
    try std.testing.expect(terminal.primary_savepoint.wrap_pending);

    try std.testing.expect((try terminal.feed("\x1b[?1049l")).stateChanged());
    try std.testing.expect(!terminal.screen_state.alt_active);
    try std.testing.expectEqual(@as(u16, 2), terminal.screen_state.primary.cursor.row);
    try std.testing.expectEqual(@as(u16, 4), terminal.screen_state.primary.cursor.col);
    try std.testing.expect(terminal.screen_state.primary.wrap_pending);
    try std.testing.expect((try terminal.feed("\x1b[?6n\x1b[6n")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[?3;5;1R\x1b[3;5R", terminal.replyBytes());
    try std.testing.expectEqual(@as(u32, 1), terminal.semanticView(1).history_offset);
    try std.testing.expect(terminal.screen_state.primary.wrap_pending);
}

test "discarded resize leaves 1049 saved cursor unchanged" {
    var terminal = try Terminal.initWithHistory(std.testing.allocator, 2, 10, 8);
    defer terminal.deinit();

    try std.testing.expect((try terminal.feed("1234567890abcdefghij\x1b[?1049h")).stateChanged());
    const before = terminal.primary_savepoint;
    var prepared = try terminal.prepareResize(3, 5);
    prepared.deinit();

    try std.testing.expect(std.meta.eql(before, terminal.primary_savepoint));
    try std.testing.expectEqual(@as(u16, 1), terminal.screen_state.primary.cursor.row);
    try std.testing.expectEqual(@as(u16, 9), terminal.screen_state.primary.cursor.col);
}

// Observation, mutation, and consequence proofs.

test "terminal borrows bounded caller-selected history projections" {
    var vt = try Terminal.initWithHistory(std.testing.allocator, 3, 5, 8);
    defer vt.deinit();

    const feed = try vt.feed("1AAAA\r\n2BBBB\r\n3CCCC\r\n4DDDD");
    try std.testing.expect(feed.stateChanged());
    try std.testing.expect(vt.semanticView(0).history_count > 0);
    const top = vt.semanticView(std.math.maxInt(u32));
    try std.testing.expectEqual(vt.semanticView(0).history_count, top.history_offset);
    const bottom = vt.semanticView(0);
    try std.testing.expectEqual(@as(u32, 0), bottom.history_offset);
}

test "top-anchored partial scroll region retains rows above fixed composer" {
    var terminal = try Terminal.initWithHistory(std.testing.allocator, 6, 8, 16);
    defer terminal.deinit();

    // Codex keeps its composer below a top-anchored scroll region and commits
    // finalized transcript rows by printing CRLF at that region's bottom.
    const replay = try terminal.feed(
        "\x1b[1;1HAAAA" ++
            "\x1b[2;1HBBBB" ++
            "\x1b[3;1HCCCC" ++
            "\x1b[4;1HDDDD" ++
            "\x1b[5;1HCOMP1" ++
            "\x1b[6;1HCOMP2" ++
            "\x1b[1;4r" ++
            "\x1b[4;1H" ++
            "\r\n1111" ++
            "\r\n2222" ++
            "\x1b[r",
    );
    try std.testing.expect(replay.stateChanged());

    const live = terminal.semanticView(0);
    try std.testing.expectEqual(@as(u32, 2), live.history_count);
    try std.testing.expectEqual(@as(u21, 'C'), live.cellAt(0, 0));
    try std.testing.expectEqual(@as(u21, 'D'), live.cellAt(1, 0));
    try std.testing.expectEqual(@as(u21, '1'), live.cellAt(2, 0));
    try std.testing.expectEqual(@as(u21, '2'), live.cellAt(3, 0));
    try std.testing.expectEqual(@as(u21, '1'), live.cellAt(4, 4));
    try std.testing.expectEqual(@as(u21, '2'), live.cellAt(5, 4));

    const oldest = terminal.semanticView(std.math.maxInt(u32));
    try std.testing.expectEqual(@as(u32, 2), oldest.history_offset);
    try std.testing.expectEqual(@as(u21, 'A'), oldest.cellAt(0, 0));
    try std.testing.expectEqual(@as(u21, 'B'), oldest.cellAt(1, 0));
}

test "terminal feed retains no caller scrolling intent" {
    var vt = try Terminal.initWithHistory(std.testing.allocator, 3, 5, 8);
    defer vt.deinit();

    const initial_feed = try vt.feed("1AAAA\r\n2BBBB\r\n3CCCC\r\n4DDDD");
    try std.testing.expect(initial_feed.stateChanged());
    const before = vt.semanticView(1).cellAt(0, 0);

    const append_feed = try vt.feed("\r\n5EEEE");
    try std.testing.expect(append_feed.stateChanged());

    try std.testing.expectEqual(before, vt.semanticView(2).cellAt(0, 0));
    try std.testing.expectEqual(@as(u32, 0), vt.semanticView(0).history_offset);
}

test "visible row generations are non-consuming and isolate ordinary writes" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 6);
    defer terminal.deinit();

    const before = terminal.semanticView(0);
    var generations: [3]u64 = undefined;
    for (&generations, 0..) |*value, row| value.* = before.rowGeneration(@intCast(row)).?;

    try std.testing.expect((try terminal.feed("\x1b[2;3HA")).stateChanged());
    const after = terminal.semanticView(0);
    try std.testing.expectEqual(generations[0], after.rowGeneration(0).?);
    try std.testing.expect(generations[1] != after.rowGeneration(1).?);
    try std.testing.expectEqual(generations[2], after.rowGeneration(2).?);

    const first_observer = after.rowGeneration(1).?;
    const second_observer = terminal.semanticView(0).rowGeneration(1).?;
    try std.testing.expectEqual(first_observer, second_observer);

    try std.testing.expect((try terminal.feed("\x1b[3;1H")).stateChanged());
    try std.testing.expectEqual(first_observer, terminal.semanticView(0).rowGeneration(1).?);
}

test "row generations conservatively cover scroll and erase mutations" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 4);
    defer terminal.deinit();
    try std.testing.expect((try terminal.feed("AAAA\r\nBBBB\r\nCCCC")).stateChanged());
    var before: [3]u64 = undefined;
    for (&before, 0..) |*value, row| value.* = terminal.semanticView(0).rowGeneration(@intCast(row)).?;
    try std.testing.expect((try terminal.feed("\r\nD")).stateChanged());
    const scrolled = terminal.semanticView(0);
    for (before, 0..) |value, row|
        try std.testing.expect(value != scrolled.rowGeneration(@intCast(row)).?);

    const cursor_generation = scrolled.rowGeneration(scrolled.cursor_row).?;
    try std.testing.expect((try terminal.feed("\x1b[2K")).stateChanged());
    const erased = terminal.semanticView(0);
    try std.testing.expect(erased.rowGeneration(erased.cursor_row).? != cursor_generation);
}

test "row generation owners cover partial scroll alternate clear and direct reset" {
    {
        var terminal = try Terminal.initWithHistory(std.testing.allocator, 4, 4, 4);
        defer terminal.deinit();
        try std.testing.expect((try terminal.feed(
            "\x1b[?25lAAAA\x1b[2;1HBBBB\x1b[3;1HCCCC\x1b[4;1HDDDD" ++
                "\x1b[2;3r\x1b[3;4HC",
        )).stateChanged());
        const before = terminal.semanticView(0).rowGeneration(1).?;
        try std.testing.expect((try terminal.feed("X")).stateChanged());
        const after = terminal.semanticView(0);
        try std.testing.expectEqual(@as(u21, 'C'), after.cellAt(1, 0));
        try std.testing.expect(before != after.rowGeneration(1).?);
    }

    {
        var terminal = try Terminal.init(std.testing.allocator, 4, 4);
        defer terminal.deinit();
        try std.testing.expect((try terminal.feed(
            "\x1b[?25l\x1b[?1049hAAAA\x1b[2;1HBBBB",
        )).stateChanged());
        const before0 = terminal.semanticView(0).rowGeneration(0).?;
        const before1 = terminal.semanticView(0).rowGeneration(1).?;
        try std.testing.expect((try terminal.feed("\x1b[?1049l\x1b[?1049h")).stateChanged());
        const after = terminal.semanticView(0);
        try std.testing.expect(after.is_alternate_screen);
        try std.testing.expectEqual(@as(u21, 0), after.cellAt(0, 0));
        try std.testing.expect(before0 != after.rowGeneration(0).?);
        try std.testing.expect(before1 != after.rowGeneration(1).?);
    }

    {
        var terminal = try Terminal.init(std.testing.allocator, 2, 4);
        defer terminal.deinit();
        try std.testing.expect((try terminal.feed("AAAA\x1b[2;1HBBBB")).stateChanged());
        const before0 = terminal.semanticView(0).rowGeneration(0).?;
        const before1 = terminal.semanticView(0).rowGeneration(1).?;
        terminal.hardReset();
        const after = terminal.semanticView(0);
        try std.testing.expect(before0 != after.rowGeneration(0).?);
        try std.testing.expect(before1 != after.rowGeneration(1).?);
        try std.testing.expectEqual(@as(u21, 0), after.cellAt(0, 0));
        try std.testing.expectEqual(@as(u21, 0), after.cellAt(1, 0));
    }
}

test "row provenance follows VS16 grapheme relocation into an empty destination row" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 4);
    defer terminal.deinit();

    try std.testing.expect((try terminal.feed("\x1b[1;4H\u{263a}")).stateChanged());
    const before = terminal.semanticView(0);
    const source_generation = before.rowGeneration(0).?;
    const destination_generation = before.rowGeneration(1).?;

    try std.testing.expect((try terminal.feed("\u{fe0f}")).stateChanged());
    const after = terminal.semanticView(0);
    try std.testing.expect(source_generation != after.rowGeneration(0).?);
    try std.testing.expect(destination_generation != after.rowGeneration(1).?);
    try std.testing.expectEqual(@as(u21, 0x263a), after.cellAt(1, 0));

    var scalars: [24]u21 = undefined;
    try std.testing.expectEqualSlices(
        u21,
        &.{ 0x263a, 0xfe0f },
        after.cellScalarsAt(1, 0, &scalars),
    );
}

test "feed mutation set keeps cursor-only and mixed ownership distinct" {
    try std.testing.expectEqual(@as(usize, 1), @sizeOf(MutationSet));
    try std.testing.expectEqual(@as(usize, 1), @alignOf(MutationSet));
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();

    const cursor = try terminal.feed("\x1b[1C");
    try std.testing.expect(cursor.stateChanged());
    try std.testing.expect(cursor.mutations.cursor);
    try std.testing.expect(cursor.mutations.cursorOnly());
    try std.testing.expect(!cursor.mutations.text);
    try std.testing.expect(!cursor.mutations.viewport);
    try std.testing.expect(!cursor.mutations.images);
    try std.testing.expect(!cursor.mutations.mode);

    const mixed = try terminal.feed("\x1b[1Cx");
    try std.testing.expect(mixed.stateChanged());
    try std.testing.expect(mixed.mutations.cursor);
    try std.testing.expect(mixed.mutations.text);
    try std.testing.expect(!mixed.mutations.cursorOnly());
}

test "feedAt retains the monotonic timestamp of absolute cursor positioning" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();

    const first = try terminal.feedAt("\x1b[1;1H", 40_000_000);
    try std.testing.expect(first.stateChanged());
    try std.testing.expectEqual(
        @as(u64, 40_000_000),
        terminal.semanticView(0).cursor_movement_timestamp_ns,
    );
    const second = try terminal.feedAt("\x1b[1;2H", 42_000_000);
    try std.testing.expect(second.stateChanged());
    try std.testing.expectEqual(
        @as(u64, 42_000_000),
        terminal.semanticView(0).cursor_movement_timestamp_ns,
    );
}

test "terminal services Kitty animation through visible Unicode placeholders" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    try terminal.setCellPixelSize(10, 20);

    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=t,f=32,s=1,v=1,i=56,q=2;/wAA/w==\x1b\\" ++
            "\x1b_Ga=f,f=32,i=56,r=1,z=40,C=1,q=2;/wAA/w==\x1b\\" ++
            "\x1b_Ga=f,f=32,i=56,r=2,z=50,C=1,q=2;AAD//w==\x1b\\" ++
            "\x1b_Ga=p,i=56,c=1,r=1,U=1,q=2\x1b\\" ++
            "\x1b_Ga=a,i=56,s=3,q=2\x1b\\",
    )).stateChanged());
    var images = terminal.images(0);
    try std.testing.expectEqual(@as(usize, 1), images.imageCount());
    try std.testing.expectEqual(@as(usize, 1), images.placementCount());
    try std.testing.expect(images.placement(0) == null);
    try std.testing.expectEqual(
        @as(?u32, null),
        terminal.serviceAnimations(100 * std.time.ns_per_ms).next_ms,
    );

    try std.testing.expect((try terminal.feed(
        "\x1b[1;1H\x1b[38;5;56m" ++
            "\xf4\x8e\xbb\xae\xcc\x85\xcc\x85" ++
            "\x1b[0m",
    )).stateChanged());
    images = terminal.images(0);
    try std.testing.expectEqual(@as(usize, 2), images.placementCount());
    try std.testing.expect(images.placement(1) != null);

    const started = terminal.serviceAnimations(100 * std.time.ns_per_ms);
    try std.testing.expect(!started.changed);
    try std.testing.expectEqual(@as(?u32, 40), started.next_ms);
    const second = terminal.serviceAnimations(140 * std.time.ns_per_ms);
    try std.testing.expect(second.changed);
    try std.testing.expectEqual(@as(?u32, 50), second.next_ms);
    const blue = terminal.images(0).image(0) orelse return error.MissingImage;
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, blue.pixels);
    const blue_generation = blue.generation;

    try std.testing.expect((try terminal.feed("\x1b[1;1H\x1b[2K")).stateChanged());
    images = terminal.images(0);
    try std.testing.expectEqual(@as(usize, 1), images.placementCount());
    try std.testing.expect(images.placement(0) == null);
    const hidden = terminal.serviceAnimations(190 * std.time.ns_per_ms);
    try std.testing.expect(!hidden.changed);
    try std.testing.expectEqual(@as(?u32, null), hidden.next_ms);
    try std.testing.expectEqual(blue_generation, terminal.images(0).image(0).?.generation);

    try std.testing.expect((try terminal.feed(
        "\x1b[1;1H\x1b[38;5;56m" ++
            "\xf4\x8e\xbb\xae\xcc\x85\xcc\x85" ++
            "\x1b[0m",
    )).stateChanged());
    const resumed = terminal.serviceAnimations(190 * std.time.ns_per_ms);
    try std.testing.expect(resumed.changed);
    try std.testing.expectEqual(@as(?u32, 40), resumed.next_ms);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 255, 0, 0, 255 },
        terminal.images(0).image(0).?.pixels,
    );
}

test "terminal services retained Kitty animation on caller monotonic time" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    try terminal.setCellPixelSize(1, 1);

    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=T,f=32,s=1,v=1,i=20,C=1,q=2;/wAA/w==\x1b\\",
    )).stateChanged());
    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=f,f=32,i=20,s=1,v=1,r=2,z=50,C=1,q=2;AAD/gA==\x1b\\",
    )).stateChanged());
    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=a,i=20,s=3,r=1,z=40,q=2\x1b\\",
    )).stateChanged());

    const started_revision = terminal.semanticSequence();
    const started = terminal.serviceAnimations(100 * std.time.ns_per_ms);
    try std.testing.expect(!started.changed);
    try std.testing.expectEqual(@as(?u32, 40), started.next_ms);
    try std.testing.expectEqual(started_revision, terminal.semanticSequence());
    try std.testing.expectEqualSlices(
        u8,
        &.{ 255, 0, 0, 255 },
        terminal.images(0).image(0).?.pixels,
    );

    const second = terminal.serviceAnimations(140 * std.time.ns_per_ms);
    try std.testing.expect(second.changed);
    try std.testing.expectEqual(@as(?u32, 50), second.next_ms);
    try std.testing.expectEqual(started_revision + 1, terminal.semanticSequence());
    const second_image = terminal.images(0).image(0).?;
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 128 }, second_image.pixels);
    const second_generation = second_image.generation;

    const root = terminal.serviceAnimations(190 * std.time.ns_per_ms);
    try std.testing.expect(root.changed);
    try std.testing.expectEqual(@as(?u32, 40), root.next_ms);
    try std.testing.expectEqual(started_revision + 2, terminal.semanticSequence());
    const root_image = terminal.images(0).image(0).?;
    try std.testing.expect(root_image.generation > second_generation);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, root_image.pixels);
}

test "terminal animation service chooses earliest independent image boundary" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    try terminal.setCellPixelSize(1, 1);

    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=T,f=32,s=1,v=1,i=31,C=1,q=2;/wAA/w==\x1b\\",
    )).stateChanged());
    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=f,f=32,i=31,s=1,v=1,r=1,z=40,C=1,q=2;/wAA/w==\x1b\\" ++
            "\x1b_Ga=f,f=32,i=31,s=1,v=1,r=2,z=50,C=1,q=2;AAD//w==\x1b\\" ++
            "\x1b_Ga=a,i=31,s=3,q=2\x1b\\",
    )).stateChanged());

    try std.testing.expect((try terminal.feed("\x1b[2;1H")).stateChanged());
    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=T,f=32,s=1,v=1,i=32,C=1,q=2;AP8A/w==\x1b\\",
    )).stateChanged());
    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=f,f=32,i=32,s=1,v=1,r=1,z=60,C=1,q=2;AP8A/w==\x1b\\" ++
            "\x1b_Ga=f,f=32,i=32,s=1,v=1,r=2,z=70,C=1,q=2;//8A/w==\x1b\\" ++
            "\x1b_Ga=a,i=32,s=3,q=2\x1b\\",
    )).stateChanged());

    const started_revision = terminal.semanticSequence();
    const started = terminal.serviceAnimations(100 * std.time.ns_per_ms);
    try std.testing.expect(!started.changed);
    try std.testing.expectEqual(@as(?u32, 40), started.next_ms);
    try std.testing.expectEqual(started_revision, terminal.semanticSequence());

    var initial = terminal.images(0);
    const first_initial = initial.image(0) orelse return error.MissingImage;
    const second_initial = initial.image(1) orelse return error.MissingImage;
    const first_generation = first_initial.generation;
    const second_generation = second_initial.generation;

    const first_due = terminal.serviceAnimations(140 * std.time.ns_per_ms);
    try std.testing.expect(first_due.changed);
    try std.testing.expectEqual(@as(?u32, 20), first_due.next_ms);
    try std.testing.expectEqual(started_revision + 1, terminal.semanticSequence());
    var after_first = terminal.images(0);
    const first_blue = after_first.image(0) orelse return error.MissingImage;
    const second_green = after_first.image(1) orelse return error.MissingImage;
    try std.testing.expect(first_blue.generation > first_generation);
    try std.testing.expectEqual(second_generation, second_green.generation);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, first_blue.pixels);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, second_green.pixels);

    const second_due = terminal.serviceAnimations(160 * std.time.ns_per_ms);
    try std.testing.expect(second_due.changed);
    try std.testing.expectEqual(@as(?u32, 30), second_due.next_ms);
    try std.testing.expectEqual(started_revision + 2, terminal.semanticSequence());
    var after_second = terminal.images(0);
    const first_still_blue = after_second.image(0) orelse return error.MissingImage;
    const second_yellow = after_second.image(1) orelse return error.MissingImage;
    try std.testing.expectEqual(first_blue.generation, first_still_blue.generation);
    try std.testing.expect(second_yellow.generation > second_generation);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 0, 255 }, second_yellow.pixels);

    const first_root = terminal.serviceAnimations(190 * std.time.ns_per_ms);
    try std.testing.expect(first_root.changed);
    try std.testing.expectEqual(@as(?u32, 40), first_root.next_ms);
    try std.testing.expectEqual(started_revision + 3, terminal.semanticSequence());
    var after_root = terminal.images(0);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 255, 0, 0, 255 },
        (after_root.image(0) orelse return error.MissingImage).pixels,
    );
    try std.testing.expectEqualSlices(
        u8,
        &.{ 255, 255, 0, 255 },
        (after_root.image(1) orelse return error.MissingImage).pixels,
    );

    const before_both_first = (after_root.image(0) orelse return error.MissingImage).generation;
    const before_both_second = (after_root.image(1) orelse return error.MissingImage).generation;
    const both_due = terminal.serviceAnimations(230 * std.time.ns_per_ms);
    try std.testing.expect(both_due.changed);
    try std.testing.expectEqual(@as(?u32, 50), both_due.next_ms);
    try std.testing.expectEqual(started_revision + 4, terminal.semanticSequence());
    var after_both = terminal.images(0);
    const both_first = after_both.image(0) orelse return error.MissingImage;
    const both_second = after_both.image(1) orelse return error.MissingImage;
    try std.testing.expect(both_first.generation > before_both_first);
    try std.testing.expect(both_second.generation > before_both_second);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, both_first.pixels);
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, both_second.pixels);
}

// Independent pre-optimization predicate over every live backing cell.
// This intentionally does not consult Screen's negative proof.
fn expectBlinkPresence(terminal: *Terminal, expected: bool, now_ms: u64) !void {
    const screen = terminal.screen_state.active();
    var found = false;
    for (screen.cells.?) |cell| {
        if (!cell.attrs.blink or cell.attrs.invisible or cell.x != 0) continue;
        const glyph = cell.codepoint != 0 and cell.codepoint != ' ' and cell.codepoint != 0x10eeee;
        const decoration = if (cell.codepoint == 0) false else cell.attrs.underline or cell.attrs.strikethrough;
        const enclosure = cell.y == 0 and cell.attrs.enclosure != .none;
        if (glyph or decoration or enclosure or cell.combining_len != 0) {
            found = true;
            break;
        }
    }
    try std.testing.expectEqual(expected, found);
    const semantic = terminal.semanticSequence();
    const content = terminal.contentSequence();
    const service = terminal.serviceAnimations(now_ms * std.time.ns_per_ms);
    try std.testing.expectEqual(found, service.next_ms != null);
    try std.testing.expectEqual(semantic, terminal.semanticSequence());
    try std.testing.expectEqual(content, terminal.contentSequence());
}

test "blink absence proof skips ordinary writes and reopens on pen and region admission" {
    var terminal = try Terminal.initWithHistory(std.testing.allocator, 3, 8, 8);
    defer terminal.deinit();
    const screen = terminal.screen_state.active();
    for (0..20) |i| {
        // zig-audit: acknowledge discard
        // reason: This proof compares the committed cell plane and animation service.
        _ = try terminal.feed("\x1b[1;1Hplain\x1b[31m!\x1b[0m");
        try expectBlinkPresence(&terminal, false, @intCast(i));
        try std.testing.expect(!screen.blink_presence.possible);
        try std.testing.expectEqual(@as(u64, 0), screen.blink_presence.generation);
    }

    const cases = [_]struct { wire: []const u8, present: bool }{
        .{ .wire = "\x1b[1;1H\x1b[5;8mX\x1b[0m", .present = false },
        .{ .wire = "\x1b[2*x\x1b[1;1;1;1;28$r", .present = true },
        .{ .wire = "\x1b[1;1;1;1;25$r", .present = false },
        .{ .wire = "\x1b[1;1;1;1;5$t", .present = true },
        .{ .wire = "\x1b[1;1;1;1;5$t", .present = false },
        .{ .wire = "\x1b[1;1H\x1b[5;51m \x1b[0m", .present = true },
        .{ .wire = "\x1b[2J", .present = false },
        .{ .wire = "\x1b[1;1H\x1b[5m \x1b[0m", .present = false },
        .{ .wire = "\x1b[5m\xcc\x81\x1b[0m", .present = true },
        .{ .wire = "\x1b[2J", .present = false },
        .{ .wire = "\x1b[1;1H\x1b[5m\x1b]66;s=2;X\x07\x1b[0m", .present = true },
        .{ .wire = "\x1b[2J", .present = false },
    };
    for (cases, 0..) |case, i| {
        // zig-audit: acknowledge discard
        // reason: This proof compares the committed cell plane and animation service.
        _ = try terminal.feed(case.wire);
        try expectBlinkPresence(&terminal, case.present, 100 + @as(u64, @intCast(i)));
    }
    try std.testing.expect(!screen.blink_presence.possible);
    const last_scan = screen.blink_presence.generation;
    // zig-audit: acknowledge discard
    // reason: This proof compares the committed cell plane and animation service.
    _ = try terminal.feed("\x1b[1;1Hordinary");
    try expectBlinkPresence(&terminal, false, 200);
    try std.testing.expectEqual(last_scan, screen.blink_presence.generation);
}

test "blink proof follows restored pens banks history and replacement grids" {
    var terminal = try Terminal.initWithHistory(std.testing.allocator, 3, 8, 8);
    defer terminal.deinit();
    const cases = [_]struct { wire: []const u8, present: bool }{
        .{ .wire = "\x1b[5m\x1b[#{\x1b[?1049h\x1b[#}B\x1b[0m", .present = true },
        .{ .wire = "\x1b[?1049l\x1b[0m", .present = false },
        .{ .wire = "\x1b[?1049h", .present = false },
        .{ .wire = "\x1b[?1049l\x1b[0m\x1b[2J", .present = false },
        .{ .wire = "\x1b[5m\x1b7\x1b[0m\x1b8B\x1b[0m", .present = true },
        .{ .wire = "\x1b[2J", .present = false },
        .{ .wire = "\x1bP1$t1;1;1;D;@;@;0;2;O;BBBB\x1b\\B\x1b[0m", .present = true },
        .{ .wire = "\x1b[3;1H\n", .present = false },
        .{ .wire = "\x1b[1+T", .present = true },
        .{ .wire = "\x1b[3;1H\n", .present = false },
    };
    for (cases, 0..) |case, i| {
        // zig-audit: acknowledge discard
        // reason: This proof compares the committed cell plane and animation service.
        _ = try terminal.feed(case.wire);
        try expectBlinkPresence(&terminal, case.present, @intCast(i));
    }
    try std.testing.expect(!terminal.screen_state.active().blink_presence.possible);
    // Retained history can reopen the proof before RIS. A replacement
    // grid must also revalidate it.
    try std.testing.expect((try terminal.feed("\x1b[1+T")).stateChanged());
    try expectBlinkPresence(&terminal, true, 20);
    try terminal.resize(4, 8);
    try expectBlinkPresence(&terminal, true, 21);
    try std.testing.expect((try terminal.feed("\x1b[4;1H\x1b[4S")).stateChanged());
    try std.testing.expect(terminal.semanticView(0).history_count != 0);
    terminal.hardReset();
    try std.testing.expectEqual(@as(u32, 0), terminal.semanticView(0).history_count);
    try expectBlinkPresence(&terminal, false, 22);
    // zig-audit: acknowledge discard
    // reason: This proof compares the committed cell plane and animation service.
    _ = try terminal.feed("\x1b[2J");
    try expectBlinkPresence(&terminal, false, 23);
}

test "terminal SGR text blink owns caller-clocked phases without changing content" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    try std.testing.expectEqual(@as(?u32, null), terminal.serviceAnimations(0).next_ms);
    try std.testing.expect((try terminal.feed("\x1b[5m \x1b[25m")).stateChanged());
    try std.testing.expectEqual(@as(?u32, null), terminal.serviceAnimations(50 * std.time.ns_per_ms).next_ms);
    try std.testing.expect((try terminal.feed("\x1b[1;1H")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?25l\x1b[5mB\x1b[25mS")).stateChanged());
    const sequence = terminal.semanticSequence();
    const content = terminal.contentSequence();
    const a = terminal.serviceAnimations(100 * std.time.ns_per_ms);
    try std.testing.expect(!a.changed);
    try std.testing.expectEqual(@as(?u32, 500), a.next_ms);
    const b = terminal.serviceAnimations(599 * std.time.ns_per_ms);
    try std.testing.expect(!b.changed);
    try std.testing.expectEqual(@as(?u32, 1), b.next_ms);
    const c = terminal.serviceAnimations(600 * std.time.ns_per_ms);
    try std.testing.expect(c.changed);
    try std.testing.expectEqual(@as(?u32, 500), c.next_ms);
    try std.testing.expectEqual(sequence, terminal.semanticSequence());
    try std.testing.expectEqual(content, terminal.contentSequence());
    try std.testing.expectEqual(@as(u21, 'B'), terminal.semanticView(0).cellAt(0, 0));
    try std.testing.expectEqual(@as(u21, 'S'), terminal.semanticView(0).cellAt(0, 1));
    const d = terminal.serviceAnimations(1100 * std.time.ns_per_ms);
    try std.testing.expect(d.changed);
    try std.testing.expectEqual(@as(?u32, 500), d.next_ms);
    try std.testing.expect((try terminal.feed("\x1b[1;1H\x1b[0K")).stateChanged());
    const retired = terminal.serviceAnimations(1600 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(?u32, null), retired.next_ms);
    try std.testing.expect(!retired.changed);
}

test "terminal animation lifecycle preserves finite loading stop selection and gaps" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    try terminal.setCellPixelSize(1, 1);

    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=T,f=32,s=1,v=1,i=41,C=1,q=2;/wAA/w==\x1b\\" ++
            "\x1b_Ga=f,f=32,i=41,s=1,v=1,r=2,z=50,C=1,q=2;AAD//w==\x1b\\" ++
            "\x1b_Ga=a,i=41,s=3,v=2,r=1,z=40,q=2\x1b\\",
    )).stateChanged());

    const finite_revision = terminal.semanticSequence();
    const finite_started = terminal.serviceAnimations(100 * std.time.ns_per_ms);
    try std.testing.expect(!finite_started.changed);
    try std.testing.expectEqual(@as(?u32, 40), finite_started.next_ms);
    const finite_frame = terminal.serviceAnimations(140 * std.time.ns_per_ms);
    try std.testing.expect(finite_frame.changed);
    try std.testing.expectEqual(@as(?u32, 50), finite_frame.next_ms);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0, 0, 255, 255 },
        terminal.images(0).image(0).?.pixels,
    );
    const finite_stopped = terminal.serviceAnimations(190 * std.time.ns_per_ms);
    try std.testing.expect(!finite_stopped.changed);
    try std.testing.expectEqual(@as(?u32, null), finite_stopped.next_ms);
    try std.testing.expectEqual(finite_revision + 2, terminal.semanticSequence());
    const stopped_generation = terminal.images(0).image(0).?.generation;
    const idle = terminal.serviceAnimations(1000 * std.time.ns_per_ms);
    try std.testing.expect(!idle.changed);
    try std.testing.expectEqual(@as(?u32, null), idle.next_ms);
    try std.testing.expectEqual(stopped_generation, terminal.images(0).image(0).?.generation);

    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=a,i=41,s=3,v=1,c=1,r=1,z=25,q=2\x1b\\",
    )).stateChanged());
    try std.testing.expectEqualSlices(
        u8,
        &.{ 255, 0, 0, 255 },
        terminal.images(0).image(0).?.pixels,
    );
    try std.testing.expectEqual(
        @as(?u32, 25),
        terminal.serviceAnimations(2000 * std.time.ns_per_ms).next_ms,
    );
    const restarted_frame = terminal.serviceAnimations(2025 * std.time.ns_per_ms);
    try std.testing.expect(restarted_frame.changed);
    try std.testing.expectEqual(@as(?u32, 50), restarted_frame.next_ms);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0, 0, 255, 255 },
        terminal.images(0).image(0).?.pixels,
    );

    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=a,i=41,s=2,c=2,q=2\x1b\\",
    )).stateChanged());
    try std.testing.expectEqual(
        @as(?u32, 50),
        terminal.serviceAnimations(3000 * std.time.ns_per_ms).next_ms,
    );
    const loading_last = terminal.serviceAnimations(3050 * std.time.ns_per_ms);
    try std.testing.expect(!loading_last.changed);
    try std.testing.expectEqual(@as(?u32, null), loading_last.next_ms);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0, 0, 255, 255 },
        terminal.images(0).image(0).?.pixels,
    );

    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=a,i=41,s=1,q=2\x1b\\" ++
            "\x1b_Ga=a,i=41,c=1,q=2\x1b\\" ++
            "\x1b_Ga=a,i=41,r=2,z=70,q=2\x1b\\",
    )).stateChanged());
    try std.testing.expectEqualSlices(
        u8,
        &.{ 255, 0, 0, 255 },
        terminal.images(0).image(0).?.pixels,
    );
    try std.testing.expectEqual(
        @as(?u32, null),
        terminal.serviceAnimations(4000 * std.time.ns_per_ms).next_ms,
    );

    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=a,i=41,s=3,v=1,q=2\x1b\\",
    )).stateChanged());
    try std.testing.expectEqual(
        @as(?u32, 25),
        terminal.serviceAnimations(5000 * std.time.ns_per_ms).next_ms,
    );
    const changed_gap = terminal.serviceAnimations(5025 * std.time.ns_per_ms);
    try std.testing.expect(changed_gap.changed);
    try std.testing.expectEqual(@as(?u32, 70), changed_gap.next_ms);
}

test "cursor trail timestamp follows Kitty absolute-position boundaries" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();

    const absolute = try terminal.feedAt("\x1b[1;1H", 10_000_000);
    try std.testing.expect(absolute.stateChanged());
    try std.testing.expectEqual(
        @as(u64, 10_000_000),
        terminal.semanticView(0).cursor_movement_timestamp_ns,
    );

    const same_absolute = try terminal.feedAt("\x1b[1;1H", 20_000_000);
    try std.testing.expect(same_absolute.stateChanged());
    try std.testing.expectEqual(
        @as(u64, 20_000_000),
        terminal.semanticView(0).cursor_movement_timestamp_ns,
    );

    const relative = try terminal.feedAt("\x1b[1C", 30_000_000);
    try std.testing.expect(relative.stateChanged());
    try std.testing.expectEqual(
        @as(u64, 20_000_000),
        terminal.semanticView(0).cursor_movement_timestamp_ns,
    );

    const horizontal_absolute = try terminal.feedAt("\x1b[1G", 35_000_000);
    try std.testing.expect(horizontal_absolute.stateChanged());
    try std.testing.expectEqual(
        @as(u64, 20_000_000),
        terminal.semanticView(0).cursor_movement_timestamp_ns,
    );

    const vertical_absolute = try terminal.feedAt("\x1b[3d", 36_000_000);
    try std.testing.expect(vertical_absolute.stateChanged());
    try std.testing.expectEqual(
        @as(u64, 36_000_000),
        terminal.semanticView(0).cursor_movement_timestamp_ns,
    );

    const printed = try terminal.feedAt("x", 40_000_000);
    try std.testing.expect(printed.stateChanged());
    try std.testing.expectEqual(
        @as(u64, 36_000_000),
        terminal.semanticView(0).cursor_movement_timestamp_ns,
    );
}

test "fragmented absolute cursor control timestamps only on completion" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();

    const prefix = try terminal.feedAt("\x1b[1;", 50_000_000);
    try std.testing.expect(!prefix.stateChanged());
    try std.testing.expectEqual(
        @as(u64, 0),
        terminal.semanticView(0).cursor_movement_timestamp_ns,
    );
    const suffix = try terminal.feedAt("1H", 60_000_000);
    try std.testing.expect(suffix.stateChanged());
    try std.testing.expectEqual(
        @as(u64, 60_000_000),
        terminal.semanticView(0).cursor_movement_timestamp_ns,
    );
}

test "feed mutation set derives printing, tabs, regions, scrolling, images, and no-ops" {
    var terminal = try Terminal.initWithHistory(std.testing.allocator, 3, 4, 8);
    defer terminal.deinit();

    try std.testing.expect(!(try terminal.feed("\x1b[?9999h")).stateChanged());

    const printed = try terminal.feed("x");
    try std.testing.expect(printed.mutations.text);
    try std.testing.expect(printed.mutations.cursor);

    const tabbed = try terminal.feed("\t");
    try std.testing.expect(tabbed.mutations.cursorOnly());

    const region = try terminal.feed("\x1b[2;3r");
    try std.testing.expect(region.mutations.mode);
    try std.testing.expect(region.mutations.viewport);
    try std.testing.expect(region.mutations.cursor);

    const filled = try terminal.feed("a\nb\nc");
    try std.testing.expect(filled.stateChanged());
    const scrolled = try terminal.feed("\x1b[2S");
    try std.testing.expect(scrolled.mutations.text);
    try std.testing.expect(scrolled.mutations.viewport);

    var image_terminal = try Terminal.init(std.testing.allocator, 8, 12);
    defer image_terminal.deinit();
    try image_terminal.setCellPixelSize(2, 3);
    try std.testing.expect(!(try image_terminal.feed("\x1bPq\"1;1;3;6#1;2;100;")).stateChanged());
    const image = try image_terminal.feed("0;0!3~\x1b\\");
    try std.testing.expect(image.mutations.images);
    try std.testing.expect(!image.mutations.text);
}

test "configured history eviction is mutation rather than exceptional loss" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var terminal = try Terminal.initWithHistory(failing.allocator(), 1, 2, 4);
    defer terminal.deinit();
    failing.fail_index = failing.alloc_index;

    var index: u8 = 0;
    while (index < 8) : (index += 1) {
        const scrolled = try terminal.feed("\x1b[S");
        try std.testing.expect(scrolled.stateChanged());
        try std.testing.expect(!scrolled.historyLost());
    }
    try std.testing.expect(!failing.has_induced_failure);
    try std.testing.expectEqual(@as(u64, 0), terminal.historyLossCount());
    try std.testing.expectEqual(@as(u32, 4), terminal.semanticView(0).history_count);
}

test "terminal retains every bounded bell and remains reusable" {
    var vt = try Terminal.init(std.testing.allocator, 2, 2);
    defer vt.deinit();

    const first = try vt.feed("\x07");
    try std.testing.expect(first.stateChanged());
    try std.testing.expectEqual(@as(u64, 1), vt.consequenceHead().?.bell.id);

    const second = try vt.feed("\x07x");
    try std.testing.expect(second.stateChanged());
    try std.testing.expectEqual(@as(u16, 2), vt.consequenceCount());
    try std.testing.expectEqual(@as(u21, 'x'), vt.semanticView(0).cellAt(0, 0));

    try std.testing.expect((try vt.feed("\x07")).stateChanged());
    while (vt.consequenceHead()) |consequence|
        try vt.consumeConsequence(consequence.id());
    const reused = try vt.feed("y");
    try std.testing.expect(reused.stateChanged());
    try std.testing.expectEqual(@as(u21, 'y'), vt.semanticView(0).cellAt(0, 1));
}

test "Kitty write outcomes preserve alias ownership and final head through pressure and reset" {
    const start = "type=write:loc=primary:id=";
    const route: [8192 - start.len]u8 = @splat('R');
    const end = "type=wdata:loc=primary";
    const next = "type=write:id=next";
    const packets = "\x1b]5522;" ++ start ++ route ++ "\x07" ++
        "\x1b]5522;type=walias:mime=YQ==;Yg==\x07" ++
        "\x1b]5522;type=wdata:mime=YQ==;AA==\x07" ++
        "\x1b]5522;type=wdata:mime=YQ==;Af8=\x07" ++
        "\x1b]5522;" ++ end ++ "\x07\x1b]5522;" ++ next ++ "\x07";
    const padding: [replies.max_bytes]u8 = @splat('p');
    const Action = enum { retry, ris, reset };
    for (std.enums.values(Terminal.KittyWriteStatus)) |status| for ([_]bool{ false, true }) |transfer| for ([_]Action{ .retry, .ris, .reset }) |action| {
        if (!transfer and status == .DONE) continue;
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var terminal = try Terminal.init(failing.allocator(), 2, 8);
        defer terminal.deinit();
        try std.testing.expect((try terminal.feed(packets)).stateChanged());
        try terminal.beginKittyClipboardWrite(1, .primary);
        for (2..5) |id| try std.testing.expectEqual(Terminal.KittyWriteProgress.staged, try terminal.stageKittyClipboardWrite(id));
        try std.testing.expectEqual(Terminal.KittyWriteProgress.ready, try terminal.stageKittyClipboardWrite(5));
        try std.testing.expectError(error.InvalidClipboardResponse, terminal.acknowledgeKittyClipboardWrite(5, .DONE));
        const original = (try terminal.inspectKittyClipboardWriteData(5)).get("a").?.ptr;
        var moved = if (transfer) try terminal.takeKittyClipboardWrite(5) else null;
        defer if (moved) |*data| data.deinit();
        const expected = try std.fmt.allocPrint(std.testing.allocator, "\x1b]5522;type=write:status={s}:id={s}\x1b\\", .{ @tagName(status), &route });
        defer std.testing.allocator.free(expected);
        const prefix = padding[0 .. replies.max_bytes - expected.len + 1];
        try terminal.reply_buffer.append(prefix);
        try terminal.reply_buffer.bytes_storage.shrinkToLen(failing.allocator());
        failing.fail_index = failing.alloc_index;
        failing.resize_fail_index = failing.resize_index;
        for ([_]Terminal.KittyReadReplyError{ error.ReplyLimit, error.OutOfMemory }) |failure| {
            const before = terminal.semanticSequence();
            const content = terminal.contentSequence();
            const retained = if (failure == error.ReplyLimit) prefix else prefix[1..];
            try std.testing.expectError(error.StaleClipboardRequest, terminal.acknowledgeKittyClipboardWrite(6, status));
            try std.testing.expectError(error.ReplyRequired, terminal.consumeConsequence(5));
            try std.testing.expectError(error.InvalidClipboardResponse, terminal.declineKittyClipboard(5));
            try std.testing.expectError(failure, terminal.acknowledgeKittyClipboardWrite(5, status));
            try std.testing.expectEqual(failure == error.OutOfMemory, failing.has_induced_failure);
            try std.testing.expectEqual(before, terminal.semanticSequence());
            try std.testing.expectEqual(content, terminal.contentSequence());
            try std.testing.expectEqualStrings(retained, terminal.replyBytes());
            try std.testing.expectEqual(@as(u16, 2), terminal.consequenceCount());
            try std.testing.expectEqualStrings(end, terminal.consequenceHead().?.clipboard.payload);
            if (transfer) {
                try std.testing.expectError(error.InvalidClipboardResponse, terminal.takeKittyClipboardWrite(5));
                try std.testing.expectError(error.InvalidClipboardResponse, terminal.inspectKittyClipboardWriteData(5));
            } else try std.testing.expectError(error.InvalidClipboardResponse, terminal.acknowledgeKittyClipboardWrite(5, .DONE));
            const view = if (moved) |*data| data.view() else try terminal.inspectKittyClipboardWriteData(5);
            try std.testing.expectEqual(original, view.get("a").?.ptr);
            try std.testing.expectEqual(original, view.get("b").?.ptr);
            try std.testing.expectEqualSlices(u8, &.{ 0, 1, 255 }, view.get("b").?);
            if (action == .ris or (action == .reset and failure == error.OutOfMemory)) {
                if (action == .ris) {
                    try std.testing.expect((try terminal.feed("\x1bc")).stateChanged());
                } else terminal.hardReset();
                try std.testing.expectError(error.InvalidClipboardResponse, terminal.acknowledgeKittyClipboardWrite(5, status));
                try std.testing.expectError(error.InvalidClipboardResponse, terminal.takeKittyClipboardWrite(5));
                try std.testing.expectEqual(Terminal.KittyWriteProgress.ignored, try terminal.stageKittyClipboardWrite(5));
                try std.testing.expectEqualStrings(retained, terminal.replyBytes());
                break;
            }
            if (failure == error.ReplyLimit) try terminal.consumeReplyBytes(1);
        }
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        if (action == .retry) {
            try terminal.acknowledgeKittyClipboardWrite(5, status);
            try std.testing.expectEqual(replies.max_bytes, terminal.replyBytes().len);
            try std.testing.expectEqualStrings(prefix[1..], terminal.replyBytes()[0 .. prefix.len - 1]);
            try std.testing.expectEqualStrings(expected, terminal.replyBytes()[prefix.len - 1 ..]);
        }
        try std.testing.expectError(error.StaleClipboardRequest, terminal.acknowledgeKittyClipboardWrite(5, status));
        try std.testing.expectEqual(@as(u16, 1), terminal.consequenceCount());
        try std.testing.expectEqualStrings(next, terminal.consequenceHead().?.clipboard.payload);
        try terminal.beginKittyClipboardWrite(6, .clipboard);
        if (moved) |*data| {
            try std.testing.expectEqual(original, data.view().get("b").?.ptr);
            try std.testing.expectEqualSlices(u8, &.{ 0, 1, 255 }, data.view().get("a").?);
        }
    };
}

test "Kitty incremental read preserves every MIME cursor across reply pressure allocation failure and reset" {
    const a = std.testing.allocator;
    const start = "type=read:loc=primary:id=";
    const end = ";eCBhIC4gYiAuIGEgYSB6"; // x a . b . a a z
    const route: [8192 - start.len - end.len]u8 = @splat('R');
    const raw = start ++ route ++ end;
    const packet = "\x9d5522;" ++ raw ++ "\x9c";
    const next = "type=read:id=next;YQ==";
    const data: [4096]u8 = @splat(0xff);
    const name: [4095]u8 = @splat('z');
    var inventory: [5464]u8 = undefined;
    try std.testing.expectEqual(inventory.len, std.base64.standard.Encoder.encode(&inventory, &name ++ "\n").len);
    const binary = @as([5461]u8, @splat('/')) ++ "w==";
    const Reply = Terminal.KittyReadReply;
    const send_a: Reply = .{ .data = .{ .mime = "a", .bytes = "A", .last = true } };
    const send_b: Reply = .{ .data = .{ .mime = "b", .bytes = "\x00\xff", .last = true } };
    const list: Reply = .{ .list = .{ .names = &.{}, .last = true } };
    const steps = [_]struct {
        reply: Reply,
        invalid: Reply,
        status: []const u8 = "DATA",
        suffix: []const u8 = "",
        cursor: ?consequences.KittyReadCursor = null,
    }{
        .{ .reply = .{ .begin = .primary }, .invalid = send_a, .status = "OK:loc=primary", .cursor = .{} },
        .{ .reply = .{ .data = .{ .mime = "a", .bytes = &data, .last = false } }, .invalid = send_b, .suffix = ":mime=YQ==;" ++ binary, .cursor = .{ .next_mime = 1, .open = true } },
        .{ .reply = .{ .data = .{ .mime = "a", .bytes = "", .last = true } }, .invalid = list, .suffix = ":mime=YQ==", .cursor = .{ .next_mime = 2 } },
        .{ .reply = .{ .list = .{ .names = &.{&name}, .last = false } }, .invalid = .done, .suffix = ":mime=Lg==;" ++ inventory, .cursor = .{ .next_mime = 2, .open = true } },
        .{ .reply = .{ .list = .{ .names = &.{ "a", "b" }, .last = true } }, .invalid = send_b, .suffix = ":mime=Lg==;YSBiCg==", .cursor = .{ .next_mime = 3 } },
        .{ .reply = send_b, .invalid = send_a, .suffix = ":mime=Yg==;AP8=", .cursor = .{ .next_mime = 4 } },
        .{ .reply = list, .invalid = .done, .suffix = ":mime=Lg==", .cursor = .{ .next_mime = 5 } },
        .{ .reply = send_a, .invalid = list, .suffix = ":mime=YQ==;QQ==", .cursor = .{ .next_mime = 6 } },
        .{ .reply = send_a, .invalid = send_b, .suffix = ":mime=YQ==;QQ==", .cursor = .{ .next_mime = 7 } },
        .{ .reply = .done, .invalid = send_a, .status = "DONE" },
        .{ .reply = .unavailable, .invalid = .done, .status = "ENOSYS" },
        .{ .reply = .denied, .invalid = .{ .begin = .clipboard }, .status = "EPERM" },
        .{ .reply = .busy, .invalid = list, .status = "EBUSY" },
    };
    const Outcome = enum { retry, reset_full, reset_alloc };
    const padding: [replies.max_bytes]u8 = @splat('p');
    for (steps, 0..) |step, index| for ([_]Outcome{ .retry, .reset_full, .reset_alloc }) |outcome| {
        var failing = std.testing.FailingAllocator.init(a, .{});
        var terminal = try Terminal.init(failing.allocator(), 2, 8);
        defer terminal.deinit();
        try std.testing.expect((try terminal.feed("\x1b G" ++ packet ++ "\x1b]5522;" ++ next ++ "\x07")).stateChanged());
        const started = switch (step.reply) {
            .data, .list, .done => true,
            else => false,
        };
        if (started) for (steps[0..index]) |prior| {
            try terminal.replyKittyClipboardRead(1, prior.reply);
            try terminal.consumeReplyBytes(terminal.replyBytes().len);
        };
        const expected = try std.fmt.allocPrint(a, "\x1b]5522;type=read:status={s}:id={s}{s}\x1b\\", .{ step.status, &route, step.suffix });
        defer a.free(expected);
        // One byte short. Trim spare storage so draining one byte then
        // forces actual growth on this same head, independent of allocator.
        const prefix = padding[0 .. replies.max_bytes - expected.len + 1];
        try terminal.reply_buffer.append(prefix);
        try terminal.reply_buffer.bytes_storage.shrinkToLen(failing.allocator());
        const cursor = terminal.consequences.kitty_read;
        failing.fail_index = failing.alloc_index;
        failing.resize_fail_index = failing.resize_index;
        for ([_]Terminal.KittyReadReplyError{ error.ReplyLimit, error.OutOfMemory }) |failure| {
            const before = terminal.semanticSequence();
            const content = terminal.contentSequence();
            const retained = if (failure == error.ReplyLimit) prefix else prefix[1..];
            try std.testing.expectError(error.StaleClipboardRequest, terminal.replyKittyClipboardRead(2, step.reply));
            try std.testing.expectError(error.InvalidClipboardResponse, terminal.replyKittyClipboardRead(1, step.invalid));
            if (started) {
                try std.testing.expectError(error.ReplyRequired, terminal.consumeConsequence(1));
                try std.testing.expectError(error.InvalidClipboardResponse, terminal.declineKittyClipboard(1));
            }
            try std.testing.expectError(failure, terminal.replyKittyClipboardRead(1, step.reply));
            try std.testing.expectEqual(failure == error.OutOfMemory, failing.has_induced_failure);
            try std.testing.expectEqual(before, terminal.semanticSequence());
            try std.testing.expectEqual(content, terminal.contentSequence());
            try std.testing.expectEqualDeep(cursor, terminal.consequences.kitty_read);
            try std.testing.expectEqual(@as(u16, 2), terminal.consequenceCount());
            const head = terminal.consequenceHead().?.clipboard;
            try std.testing.expectEqual(@as(u64, 1), head.generation);
            try std.testing.expectEqual(started, head.read_started);
            try std.testing.expectEqualStrings(raw, head.payload);
            try std.testing.expectEqualStrings(retained, terminal.replyBytes());
            if (outcome == .reset_full or (outcome == .reset_alloc and failure == error.OutOfMemory)) {
                if (outcome == .reset_full) {
                    try std.testing.expect((try terminal.feed("\x1bc")).stateChanged());
                } else terminal.hardReset();
                try std.testing.expectEqualStrings(retained, terminal.replyBytes());
                try std.testing.expect(terminal.consequences.kitty_read == null);
                if (!started) try terminal.consumeConsequence(1);
                break;
            }
            if (failure == error.ReplyLimit) try terminal.consumeReplyBytes(1);
        }
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        if (outcome == .retry) {
            const revision = terminal.semanticSequence();
            try terminal.replyKittyClipboardRead(1, step.reply);
            try std.testing.expectEqual(revision + 1, terminal.semanticSequence());
            try std.testing.expectEqualDeep(step.cursor, terminal.consequences.kitty_read);
            const bytes = terminal.replyBytes();
            try std.testing.expectEqual(replies.max_bytes, bytes.len);
            try std.testing.expectEqualStrings(prefix[1..], bytes[0 .. prefix.len - 1]);
            try std.testing.expectEqualStrings(expected, bytes[prefix.len - 1 ..]);
            if (step.cursor != null) terminal.hardReset();
        }
        try std.testing.expectError(error.StaleClipboardRequest, terminal.replyKittyClipboardRead(1, step.reply));
        try std.testing.expectEqualStrings(next, terminal.consequenceHead().?.clipboard.payload);
        try terminal.consumeReplyBytes(terminal.replyBytes().len);
        try terminal.replyKittyClipboardRead(2, .busy);
        try std.testing.expectEqualStrings("\x1b]5522;type=read:status=EBUSY:id=next\x1b\\", terminal.replyBytes());
        try std.testing.expect(terminal.consequenceHead() == null);
    };
}

test "container query may be declined by exact identity without fabricated reply" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 2);
    defer terminal.deinit();
    try std.testing.expect((try terminal.feed("\x1b[13t")).stateChanged());
    const occurrence = terminal.consequenceHead().?.container;
    try std.testing.expect(occurrence.request == .report_position);
    try terminal.declineContainerQuery(occurrence.generation);
    try std.testing.expect(terminal.consequenceHead() == null);
    try std.testing.expectEqualStrings("", terminal.replyBytes());
    try std.testing.expectError(
        error.StaleContainerRequest,
        terminal.declineContainerQuery(occurrence.generation),
    );
}

// Sized-text integration proofs.

test "OSC 66 fixed cluster is fragmented, bounded, and overwritten atomically" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();
    const before = terminal.semanticSequence();
    const parts = [_][]const u8{
        "\x1b]66;s=2:w=2:n=1:",
        "d=2:v=1:h=2;Hi",
        "\x1b\\",
    };
    for (parts) |part| {
        const summary = try terminal.feed(part);
        std.debug.assert(!summary.titleChanged() and !summary.iconChanged());
    }
    try std.testing.expect(terminal.semanticSequence() > before);
    const screen = terminal.screen_state.activeConst();
    try std.testing.expectEqual(@as(u16, 4), screen.cursor.col);
    var row: u16 = 0;
    while (row < 2) : (row += 1) {
        var col: u16 = 0;
        while (col < 4) : (col += 1) {
            const cell = screen.cellInfoAt(row, col);
            try std.testing.expectEqual(@as(u8, 4), cell.width);
            try std.testing.expectEqual(@as(u8, 2), cell.height);
            try std.testing.expectEqual(@as(u8, @intCast(col)), cell.x);
            try std.testing.expectEqual(@as(u8, @intCast(row)), cell.y);
            try std.testing.expectEqual(@as(u4, 1), cell.subscale_n);
            try std.testing.expectEqual(@as(u4, 2), cell.subscale_d);
            try std.testing.expectEqual(@as(u2, 1), cell.vertical_align);
            try std.testing.expectEqual(@as(u2, 2), cell.horizontal_align);
            if (row == 0 and col == 0) {
                try std.testing.expectEqual(@as(u32, 'H'), cell.codepoint);
                try std.testing.expectEqual(@as(u8, 1), cell.combining_len);
                try std.testing.expectEqual(@as(u32, 'i'), cell.combining[0]);
            } else {
                try std.testing.expectEqual(@as(u32, 0), cell.codepoint);
                try std.testing.expectEqual(@as(u8, 0), cell.combining_len);
                try std.testing.expectEqual([3]u32{ 0, 0, 0 }, cell.combining);
            }
        }
    }

    try std.testing.expect((try terminal.feed("\x1b[2;2HX")).stateChanged());
    const continuation = terminal.screen_state.activeConst().cellInfoAt(1, 1);
    try std.testing.expectEqual(@as(u32, 0), continuation.codepoint);
    try std.testing.expectEqual(@as(u8, 4), continuation.width);
    try std.testing.expectEqual(@as(u8, 2), continuation.height);
    try std.testing.expectEqual(@as(u8, 1), continuation.x);
    try std.testing.expectEqual(@as(u8, 1), continuation.y);
    try std.testing.expectEqual(@as(u32, 'X'), terminal.screen_state.activeConst().cellInfoAt(1, 4).codepoint);
    try std.testing.expect((try terminal.feed("\x1b[1;2HX")).stateChanged());
    try std.testing.expectEqual(@as(u32, 'X'), terminal.screen_state.activeConst().cellInfoAt(0, 1).codepoint);
    try std.testing.expectEqual(@as(u32, ' '), terminal.screen_state.activeConst().cellInfoAt(0, 0).codepoint);
    try std.testing.expectEqual(@as(u32, ' '), terminal.screen_state.activeConst().cellInfoAt(1, 3).codepoint);
}

test "OSC 66 malformed and overlong cell text preserve terminal state" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    const sequence = terminal.semanticSequence();
    try std.testing.expect(!(try terminal.feed("\x1b]66;s=x;bad\x07")).stateChanged());
    try std.testing.expect(!(try terminal.feed(
        "\x1b]66;w=2;abcdefghijklmnopqrstuvwxy\x07",
    )).stateChanged());
    try std.testing.expect(!(try terminal.feed("\x1b]66;s=8:w=8;A\x07")).stateChanged());
    try std.testing.expectEqual(sequence, terminal.semanticSequence());
    try std.testing.expectEqual(@as(u16, 0), terminal.screen_state.activeConst().cursor.col);
}

test "OSC 66 natural width splits bounded base and combining clusters" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    try std.testing.expect((try terminal.feed("\x1b]66;s=2;A\xcc\x81B\x07")).stateChanged());
    const screen = terminal.screen_state.activeConst();
    try std.testing.expectEqual(@as(u16, 4), screen.cursor.col);
    try std.testing.expectEqual(@as(u32, 'A'), screen.cellInfoAt(0, 0).codepoint);
    try std.testing.expectEqual(@as(u8, 1), screen.cellInfoAt(0, 0).combining_len);
    try std.testing.expectEqual(@as(u32, 0x301), screen.cellInfoAt(0, 0).combining[0]);
    try std.testing.expectEqual(@as(u32, 'B'), screen.cellInfoAt(0, 2).codepoint);
    try std.testing.expectEqual(@as(u8, 2), screen.cellInfoAt(1, 3).width);
    try std.testing.expectEqual(@as(u8, 1), screen.cellInfoAt(1, 3).y);
}

test "OSC 66 resize retains a complete cluster when rows do not reflow" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();
    try std.testing.expect((try terminal.feed("\x1b]66;s=2:w=2;Hi\x07")).stateChanged());
    try terminal.resize(3, 5);
    const view = terminal.semanticView(0);
    var lead_row: ?u16 = null;
    var lead_col: u16 = 0;
    for (0..view.rows) |row| for (0..view.cols) |col| {
        if (view.cellAt(@intCast(row), @intCast(col)) == 'H') {
            lead_row = @intCast(row);
            lead_col = @intCast(col);
        }
    };
    const row = lead_row orelse return error.MissingCluster;
    try std.testing.expect(row + 1 < view.rows and lead_col + 4 <= view.cols);
    for (0..2) |y| for (0..4) |x| {
        const cell = view.cellInfoAt(row + @as(u16, @intCast(y)), lead_col + @as(u16, @intCast(x)));
        try std.testing.expectEqual(@as(u8, 4), cell.width);
        try std.testing.expectEqual(@as(u8, 2), cell.height);
        try std.testing.expectEqual(@as(u8, @intCast(x)), cell.x);
        try std.testing.expectEqual(@as(u8, @intCast(y)), cell.y);
    };
    var scalars: [24]u21 = undefined;
    try std.testing.expectEqualSlices(u21, &.{ 'H', 'i' }, view.cellScalarsAt(row, lead_col, &scalars));
}

test "OSC 66 cluster survives whole-grid scroll and erase repairs every member" {
    var terminal = try Terminal.init(std.testing.allocator, 5, 8);
    defer terminal.deinit();
    try std.testing.expect((try terminal.feed("\x1b[2;1H\x1b]66;s=2:w=2;Hi\x07")).stateChanged());
    const screen = terminal.screen_state.active();
    try std.testing.expect(screen.scrollUpRegion(0, 4, 1));
    try std.testing.expectEqual(@as(u8, 0), screen.cellInfoAt(0, 0).y);
    try std.testing.expectEqual(@as(u8, 1), screen.cellInfoAt(1, 3).y);
    try std.testing.expect(screen.eraseRect(.{
        .top = 1,
        .left = 3,
        .bottom = 1,
        .right = 3,
    }, false));
    var row: u16 = 0;
    while (row < 2) : (row += 1) {
        var col: u16 = 0;
        while (col < 4) : (col += 1) {
            const cell = screen.cellInfoAt(row, col);
            try std.testing.expectEqual(@as(u8, 1), cell.width);
            try std.testing.expectEqual(@as(u8, 1), cell.height);
            try std.testing.expectEqual(@as(u32, 0), cell.codepoint);
        }
    }
}

test "OSC 66 rectangular copy rejects cluster source without destination mutation" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();
    try std.testing.expect((try terminal.feed("\x1b]66;s=2:w=2;Hi\x07")).stateChanged());
    const screen = terminal.screen_state.active();
    const before = screen.cellInfoAt(3, 6);
    try std.testing.expect(!try screen.copyRect(.{
        .area = .{ .top = 0, .left = 0, .bottom = 1, .right = 3 },
        .source_page = 1,
        .dest_top = 2,
        .dest_left = 4,
        .dest_page = 1,
    }));
    try std.testing.expectEqualDeep(before, screen.cellInfoAt(3, 6));
    try std.testing.expectEqual(@as(u8, 4), screen.cellInfoAt(1, 3).width);
    try std.testing.expectEqual(@as(u8, 1), screen.cellInfoAt(1, 3).y);
}

test "OSC 66 character insertion removes the whole intersecting cluster" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();
    try std.testing.expect((try terminal.feed("\x1b]66;s=2:w=2;Hi\x07")).stateChanged());
    const screen = terminal.screen_state.active();
    screen.cursor.row = 0;
    screen.cursor.col = 1;
    try std.testing.expect(screen.insertChars(1));
    var row: u16 = 0;
    while (row < 2) : (row += 1) {
        var col: u16 = 0;
        while (col < 4) : (col += 1) {
            const cell = screen.cellInfoAt(row, col);
            try std.testing.expectEqual(@as(u8, 1), cell.width);
            try std.testing.expectEqual(@as(u8, 1), cell.height);
            try std.testing.expectEqual(@as(u8, 0), cell.x);
            try std.testing.expectEqual(@as(u8, 0), cell.y);
        }
    }
}

// =============================================================================
// Parser and semantic ownership proofs
// =============================================================================

const RouteOwnerTests = struct {
    const ParserEvent = parser_mod.Event;
    const EraseMode = ScreenEraseMode;
    const csi_max_params = parser_mod.max_params;
    const empty_params = @as([csi_max_params]i32, @splat(0));
    const empty_separators = parser_mod.CsiSeparatorList.empty;
    const empty_intermediates = @as([parser_mod.max_intermediates]u8, @splat(0));

    fn makeStyleChange(comptime final: u8, comptime p0: i32, comptime p1: i32, comptime count: u8) ParserEvent {
        const params = [_]i32{ p0, p1 } ++ @as([(csi_max_params - 2)]i32, @splat(0));
        return ParserEvent{ .style_change = .{
            .final = final,
            .params = params[0..],
            .separators = empty_separators,
            .param_count = count,
            .leader = 0,
            .private = false,
            .intermediates = empty_intermediates[0..],
            .intermediates_len = 0,
        } };
    }

    fn makeStyleChangeWithIntermediate(comptime final: u8, comptime intermediate: u8) ParserEvent {
        const params = @as([csi_max_params]i32, @splat(0));
        const intermediates = [_]u8{intermediate} ++ @as([(parser_mod.max_intermediates - 1)]u8, @splat(0));
        return ParserEvent{ .style_change = .{
            .final = final,
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 0,
            .leader = 0,
            .private = false,
            .intermediates = intermediates[0..],
            .intermediates_len = 1,
        } };
    }

    fn makeStyleChangeWithParamAndIntermediate(comptime final: u8, comptime p0: i32, comptime intermediate: u8) ParserEvent {
        const params = [_]i32{p0} ++ @as([(csi_max_params - 1)]i32, @splat(0));
        const intermediates = [_]u8{intermediate} ++ @as([(parser_mod.max_intermediates - 1)]u8, @splat(0));
        return ParserEvent{ .style_change = .{
            .final = final,
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 1,
            .leader = 0,
            .private = false,
            .intermediates = intermediates[0..],
            .intermediates_len = 1,
        } };
    }

    fn makePrivateStyleChange(comptime final: u8, comptime params_in: []const i32) ParserEvent {
        const params = comptime blk: {
            var out = @as([csi_max_params]i32, @splat(0));
            for (params_in, 0..) |value, idx| out[idx] = value;
            break :blk out;
        };
        return ParserEvent{ .style_change = .{
            .final = final,
            .params = params[0..],
            .separators = empty_separators,
            .param_count = @intCast(params_in.len),
            .leader = '?',
            .private = true,
            .intermediates = empty_intermediates[0..],
            .intermediates_len = 0,
        } };
    }

    fn makeEscFinal(final: u8) ParserEvent {
        return ParserEvent{ .esc_dispatch = .{
            .final = final,
            .intermediates = @as([4]u8, @splat(0)),
            .intermediates_len = 0,
        } };
    }

    fn expectDecModes(event: ParserEvent, enabled: bool, expected: []const u16) !void {
        const semantic = routeParserEvent(event) orelse return error.NoEvent;
        const modes = switch (semantic) {
            .dec_mode_set => |modes| if (enabled) modes else return error.UnexpectedEvent,
            .dec_mode_reset => |modes| if (!enabled) modes else return error.UnexpectedEvent,
            else => return error.UnexpectedEvent,
        };
        try std.testing.expectEqualSlices(u16, expected, modes.params[0..modes.param_count]);
    }

    test "actions: text event maps to write_text" {
        const sem = routeParserEvent(ParserEvent{ .text = "hello" }) orelse return error.NoEvent;
        try std.testing.expectEqualSlices(u8, "hello", sem.write_text);
    }

    test "actions: codepoint event maps to write_codepoint" {
        const sem = routeParserEvent(ParserEvent{ .codepoint = 0xE9 }) orelse return error.NoEvent;
        try std.testing.expectEqual(@as(u21, 0xE9), sem.write_codepoint);
    }

    test "hot ordinary stream actions keep exact owner and fallback contracts" {
        var terminal = try Terminal.init(std.testing.allocator, 6, 12);
        defer terminal.deinit();
        var stream = TerminalStream.init(&terminal);
        var params = @as([parser_mod.max_params]i32, @splat(0));
        var intermediates = @as([parser_mod.max_intermediates]u8, @splat(0));

        params[0] = 3;
        params[1] = 5;
        const cup = parser_mod.CsiAction{
            .final = 'H',
            .params = params[0..],
            .separators = parser_mod.CsiSeparatorList.empty,
            .count = 2,
            .leader = 0,
            .private = false,
            .intermediates = intermediates[0..],
            .intermediates_len = 0,
        };
        const cup_effect = stream.applyDirectOrdinaryCsi(cup) orelse return error.NoEvent;
        try std.testing.expect(cup_effect.changed);
        try std.testing.expect(cup_effect.suppress_owner_fallback);
        try std.testing.expect(!cup_effect.mutations.stateChanged());
        try std.testing.expectEqual(@as(u16, 2), terminal.screen_state.active().cursor.row);
        try std.testing.expectEqual(@as(u16, 4), terminal.screen_state.active().cursor.col);

        // The hot owner must reject the same malformed multi-operand CUP
        // that the generic CSI decoder rejects. No fallback may run.
        params[2] = 9;
        var surplus = cup;
        surplus.count = 3;
        const ignored = stream.applyDirectOrdinaryCsi(surplus) orelse return error.NoEvent;
        try std.testing.expect(!ignored.changed);
        try std.testing.expect(ignored.suppress_owner_fallback);
        try std.testing.expect(!ignored.mutations.stateChanged());
        try std.testing.expectEqual(@as(u16, 2), terminal.screen_state.active().cursor.row);
        try std.testing.expectEqual(@as(u16, 4), terminal.screen_state.active().cursor.col);

        params[0] = 38;
        params[1] = 5;
        params[2] = 196;
        var sgr = cup;
        sgr.final = 'm';
        sgr.count = 3;
        const sgr_effect = stream.applyDirectOrdinaryCsi(sgr) orelse return error.NoEvent;
        try std.testing.expect(sgr_effect.changed);
        try std.testing.expect(sgr_effect.mutations.text);
        try std.testing.expect(!sgr_effect.suppress_owner_fallback);

        const print_effect = try stream.applyPrint('A');
        try std.testing.expect(print_effect.changed);
        try std.testing.expect(print_effect.mutations.text);
        const written = terminal.screen_state.active().cellInfoAt(2, 4);
        try std.testing.expectEqual(@as(u21, 'A'), written.codepoint);
        try std.testing.expectEqual(Screen.Color.indexed(196), written.attrs.fg);

        var rejected = cup;
        rejected.final = 'J';
        try std.testing.expect(stream.applyDirectOrdinaryCsi(rejected) == null);
        rejected = cup;
        rejected.private = true;
        try std.testing.expect(stream.applyDirectOrdinaryCsi(rejected) == null);
        rejected = cup;
        rejected.leader = '>';
        try std.testing.expect(stream.applyDirectOrdinaryCsi(rejected) == null);
        intermediates[0] = ' ';
        rejected = cup;
        rejected.intermediates_len = 1;
        try std.testing.expect(stream.applyDirectOrdinaryCsi(rejected) == null);
    }

    test "hot carriage return matches generic control semantics" {
        var direct = try Terminal.init(std.testing.allocator, 2, 4);
        defer direct.deinit();
        var generic = try Terminal.init(std.testing.allocator, 2, 4);
        defer generic.deinit();

        try std.testing.expectEqualDeep(try direct.feed("ABCD"), try generic.feed("ABCD"));
        var direct_stream = TerminalStream.init(&direct);
        var generic_stream = TerminalStream.init(&generic);
        const direct_effect = try direct_stream.applyExecute(0x0d);
        const generic_effect = try generic_stream.applyEvent(.{ .control = 0x0d });

        try std.testing.expectEqualDeep(generic_effect, direct_effect);
        try std.testing.expectEqualDeep(
            generic.screen_state.activeConst().cursor,
            direct.screen_state.activeConst().cursor,
        );
        try std.testing.expectEqual(
            generic.screen_state.activeConst().wrap_pending,
            direct.screen_state.activeConst().wrap_pending,
        );
        try std.testing.expectEqual(@as(u16, 0), direct.screen_state.activeConst().cursor.col);
        try std.testing.expect(!direct.screen_state.activeConst().wrap_pending);
    }

    test "ground printable fast path preserves charset-mapped text semantics" {
        var terminal = try Terminal.init(std.testing.allocator, 1, 4);
        defer terminal.deinit();
        var stream = TerminalStream.init(&terminal);
        try std.testing.expect(terminal.stream_state.parser.groundPrintableAscii('q'));
        try std.testing.expect(terminal.charset.configureCharset(0, '0'));
        const mutations = try stream.nextGroundPrintableAscii('q');
        try std.testing.expect(mutations.text);
        try std.testing.expectEqual(@as(u21, 0x2500), terminal.screen_state.active().cellAt(0, 0));
        try std.testing.expect(!terminal.stream_state.parser.groundPrintableAscii(0x7f));
    }

    test "hot printable owner leaves DEL on the canonical byte fallback" {
        var terminal = try Terminal.init(std.testing.allocator, 1, 2);
        defer terminal.deinit();
        var stream = TerminalStream.init(&terminal);
        const effect = try stream.applyPrint(0x7f);
        try std.testing.expect(effect.changed);
        try std.testing.expect(effect.mutations.text);
    }

    test "actions: DEC private application cursor enable maps true" {
        var params = @as([csi_max_params]i32, @splat(0));
        params[0] = 1;
        const ev = ParserEvent{ .style_change = .{
            .final = 'h',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 1,
            .leader = '?',
            .private = true,
            .intermediates = empty_intermediates[0..],
            .intermediates_len = 0,
        } };
        try expectDecModes(ev, true, &.{1});
    }

    test "actions: DEC private focus reporting enable maps true" {
        var params = @as([csi_max_params]i32, @splat(0));
        params[0] = 1004;
        const ev = ParserEvent{ .style_change = .{
            .final = 'h',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 1,
            .leader = '?',
            .private = true,
            .intermediates = empty_intermediates[0..],
            .intermediates_len = 0,
        } };
        try expectDecModes(ev, true, &.{1004});
    }

    test "actions: DEC private bracketed paste disable maps false" {
        var params = @as([csi_max_params]i32, @splat(0));
        params[0] = 2004;
        const ev = ParserEvent{ .style_change = .{
            .final = 'l',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 1,
            .leader = '?',
            .private = true,
            .intermediates = empty_intermediates[0..],
            .intermediates_len = 0,
        } };
        try expectDecModes(ev, false, &.{2004});
    }

    test "actions: DEC private synchronized output maps enable disable" {
        try expectDecModes(makePrivateStyleChange('h', &.{2026}), true, &.{2026});
        try expectDecModes(makePrivateStyleChange('l', &.{2026}), false, &.{2026});
    }

    test "actions: DEC private mouse tracking mode mappings" {
        var params = @as([csi_max_params]i32, @splat(0));
        params[0] = 9;
        var ev = ParserEvent{ .style_change = .{
            .final = 'h',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 1,
            .leader = '?',
            .private = true,
            .intermediates = empty_intermediates[0..],
            .intermediates_len = 0,
        } };
        try expectDecModes(ev, true, &.{9});
        params[0] = 1000;
        ev.style_change.params = params[0..];
        try expectDecModes(ev, true, &.{1000});
        params[0] = 1002;
        ev.style_change.params = params[0..];
        try expectDecModes(ev, true, &.{1002});
        params[0] = 1003;
        ev.style_change.params = params[0..];
        try expectDecModes(ev, true, &.{1003});
        params[0] = 1006;
        ev.style_change.params = params[0..];
        try expectDecModes(ev, true, &.{1006});
        params[0] = 1005;
        ev.style_change.params = params[0..];
        try expectDecModes(ev, true, &.{1005});
        params[0] = 1015;
        ev.style_change.params = params[0..];
        try expectDecModes(ev, true, &.{1015});
    }

    test "actions: low priority DEC private modes and media copy map" {
        var params = @as([csi_max_params]i32, @splat(0));
        var ev = ParserEvent{ .style_change = .{
            .final = 'h',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 1,
            .leader = '?',
            .private = true,
            .intermediates = empty_intermediates[0..],
            .intermediates_len = 0,
        } };

        params[0] = 45;
        ev.style_change.params = params[0..];
        try expectDecModes(ev, true, &.{45});

        params[0] = 1045;
        ev.style_change.params = params[0..];
        try expectDecModes(ev, true, &.{1045});

        params[0] = 5;
        ev.style_change.final = 'i';
        ev.style_change.params = params[0..];
        try std.testing.expectEqualDeep(
            MediaCopyRequest{ .private = true, .parameter = 5 },
            routeParserEvent(ev).?.media_copy_request,
        );
    }

    test "actions: application keypad and modifyOtherKeys mappings" {
        try std.testing.expect(routeParserEvent(makeEscFinal('=')).?.application_keypad);
        try std.testing.expect(!routeParserEvent(makeEscFinal('>')).?.application_keypad);

        var params = @as([csi_max_params]i32, @splat(0));
        params[0] = 66;
        var ev = ParserEvent{ .style_change = .{
            .final = 'h',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 1,
            .leader = '?',
            .private = true,
            .intermediates = empty_intermediates[0..],
            .intermediates_len = 0,
        } };
        try expectDecModes(ev, true, &.{66});

        params[0] = 4;
        params[1] = 2;
        ev = ParserEvent{ .style_change = .{
            .final = 'm',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 2,
            .leader = '>',
            .private = false,
            .intermediates = empty_intermediates[0..],
            .intermediates_len = 0,
        } };
        try std.testing.expectEqual(@as(i8, 2), routeParserEvent(ev).?.modify_other_keys_set);

        ev.style_change.final = 'n';
        try std.testing.expect(routeParserEvent(ev).? == .modify_other_keys_disable);

        ev.style_change.final = 'm';
        ev.style_change.leader = '?';
        ev.style_change.private = true;
        ev.style_change.param_count = 1;
        try std.testing.expect(routeParserEvent(ev).? == .modify_other_keys_query);
    }

    test "actions: xterm key format set reset and query mappings" {
        var params = @as([csi_max_params]i32, @splat(0));
        params[0] = 4;
        params[1] = 1;
        var ev = ParserEvent{ .style_change = .{
            .final = 'f',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 2,
            .leader = '>',
            .private = false,
            .intermediates = empty_intermediates[0..],
            .intermediates_len = 0,
        } };

        var change = routeParserEvent(ev).?.key_format_change;
        try std.testing.expectEqual(@as(?u8, 4), change.resource);
        try std.testing.expectEqual(@as(?u16, 1), change.value);

        ev.style_change.param_count = 1;
        change = routeParserEvent(ev).?.key_format_change;
        try std.testing.expectEqual(@as(?u8, 4), change.resource);
        try std.testing.expectEqual(@as(?u16, null), change.value);

        ev.style_change.param_count = 0;
        change = routeParserEvent(ev).?.key_format_change;
        try std.testing.expectEqual(@as(?u8, null), change.resource);
        try std.testing.expectEqual(@as(?u16, null), change.value);

        ev.style_change.final = 'g';
        ev.style_change.param_count = 1;
        ev.style_change.leader = '?';
        ev.style_change.private = true;
        try std.testing.expectEqual(@as(u8, 4), routeParserEvent(ev).?.key_format_query);
    }

    test "actions: xterm key format resource saturates above 255" {
        var params = @as([csi_max_params]i32, @splat(0));
        params[0] = 300;
        const ev = ParserEvent{ .style_change = .{
            .final = 'f',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 1,
            .leader = '>',
            .private = false,
            .intermediates = empty_intermediates[0..],
            .intermediates_len = 0,
        } };

        try std.testing.expectEqual(@as(?u8, 255), routeParserEvent(ev).?.key_format_change.resource);
    }

    test "actions: xterm key format query saturates above 255" {
        var params = @as([csi_max_params]i32, @splat(0));
        params[0] = 300;
        const ev = ParserEvent{ .style_change = .{
            .final = 'g',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 1,
            .leader = '?',
            .private = true,
            .intermediates = empty_intermediates[0..],
            .intermediates_len = 0,
        } };

        try std.testing.expectEqual(@as(u8, 255), routeParserEvent(ev).?.key_format_query);
    }

    test "actions: xterm key format non-positive params normalize to 0" {
        var params = @as([csi_max_params]i32, @splat(0));
        params[0] = -7;
        var ev = ParserEvent{ .style_change = .{
            .final = 'f',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 1,
            .leader = '>',
            .private = false,
            .intermediates = empty_intermediates[0..],
            .intermediates_len = 0,
        } };

        try std.testing.expectEqual(@as(?u8, 0), routeParserEvent(ev).?.key_format_change.resource);

        params[0] = 0;
        ev.style_change.final = 'g';
        ev.style_change.leader = '?';
        ev.style_change.private = true;
        try std.testing.expectEqual(@as(u8, 0), routeParserEvent(ev).?.key_format_query);
    }

    test "actions: xterm pointer mode maps bounded value" {
        var params = @as([csi_max_params]i32, @splat(0));
        params[0] = 2;
        var ev = ParserEvent{ .style_change = .{
            .final = 'p',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 1,
            .leader = '>',
            .private = false,
            .intermediates = empty_intermediates[0..],
            .intermediates_len = 0,
        } };
        try std.testing.expectEqual(@as(u2, 2), routeParserEvent(ev).?.pointer_mode);

        params[0] = 9;
        ev.style_change.params = params[0..];
        try std.testing.expectEqual(@as(u2, 3), routeParserEvent(ev).?.pointer_mode);

        ev.style_change.param_count = 0;
        try std.testing.expectEqual(@as(u2, 1), routeParserEvent(ev).?.pointer_mode);
    }

    test "actions: ANSI mode set reset and query map" {
        const set = routeParserEvent(makeStyleChange('h', 4, 20, 2)) orelse return error.NoEvent;
        try std.testing.expectEqual(@as(u8, 2), set.ansi_mode_set.param_count);
        try std.testing.expectEqual(@as(u16, 4), set.ansi_mode_set.params[0]);
        try std.testing.expectEqual(@as(u16, 20), set.ansi_mode_set.params[1]);

        const reset = routeParserEvent(makeStyleChange('l', 2, 0, 1)) orelse return error.NoEvent;
        try std.testing.expectEqual(@as(u8, 1), reset.ansi_mode_reset.param_count);
        try std.testing.expectEqual(@as(u16, 2), reset.ansi_mode_reset.params[0]);

        var params = @as([csi_max_params]i32, @splat(0));
        params[0] = 4;
        var intermediates = @as([4]u8, @splat(0));
        intermediates[0] = '$';
        const query = routeParserEvent(ParserEvent{ .style_change = .{
            .final = 'p',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 1,
            .leader = 0,
            .private = false,
            .intermediates = intermediates[0..],
            .intermediates_len = 1,
        } }) orelse return error.NoEvent;
        try std.testing.expectEqual(@as(u16, 4), query.ansi_mode_query);
    }

    test "actions: locator controls map" {
        var params = @as([csi_max_params]i32, @splat(0));
        params[0] = 2;
        params[1] = 1;
        var intermediates = @as([4]u8, @splat(0));
        intermediates[0] = '\'';
        const elr = routeParserEvent(ParserEvent{ .style_change = .{
            .final = 'z',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 2,
            .leader = 0,
            .private = false,
            .intermediates = intermediates[0..],
            .intermediates_len = 1,
        } }) orelse return error.NoEvent;
        try std.testing.expectEqual(@as(u16, 2), elr.locator_reporting.mode);
        try std.testing.expectEqual(@as(u16, 1), elr.locator_reporting.unit);

        params = @as([csi_max_params]i32, @splat(0));
        params[0] = 1;
        const req = routeParserEvent(ParserEvent{ .style_change = .{
            .final = '|',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 1,
            .leader = 0,
            .private = false,
            .intermediates = intermediates[0..],
            .intermediates_len = 1,
        } }) orelse return error.NoEvent;
        try std.testing.expectEqual(@as(u16, 1), req.locator_request);

        params = @as([csi_max_params]i32, @splat(0));
        params[0] = 2;
        params[1] = 3;
        params[2] = 4;
        params[3] = 5;
        const filter = routeParserEvent(ParserEvent{ .style_change = .{
            .final = 'w',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 4,
            .leader = 0,
            .private = false,
            .intermediates = intermediates[0..],
            .intermediates_len = 1,
        } }) orelse return error.NoEvent;
        try std.testing.expectEqual(@as(?u32, 1), filter.locator_filter.top);
        try std.testing.expectEqual(@as(?u32, 4), filter.locator_filter.right);

        params = @as([csi_max_params]i32, @splat(0));
        params[0] = 1;
        params[1] = 3;
        const sle = routeParserEvent(ParserEvent{ .style_change = .{
            .final = '{',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 2,
            .leader = 0,
            .private = false,
            .intermediates = intermediates[0..],
            .intermediates_len = 1,
        } }) orelse return error.NoEvent;
        try std.testing.expectEqual(@as(u8, 2), sle.locator_events.param_count);
    }
};

comptime {
    std.debug.assert(@sizeOf(RouteOwnerTests) == 0);
}

const CsiMappingOwnerTests = struct {
    const ParserEvent = parser_mod.Event;
    const EraseMode = ScreenEraseMode;
    const csi_max_params = parser_mod.max_params;
    const empty_params = @as([csi_max_params]i32, @splat(0));
    const empty_separators = parser_mod.CsiSeparatorList.empty;
    const empty_intermediates = @as([parser_mod.max_intermediates]u8, @splat(0));

    fn makeStyleChange(comptime final: u8, comptime p0: i32, comptime p1: i32, comptime count: u8) ParserEvent {
        const params = [_]i32{ p0, p1 } ++ @as([(csi_max_params - 2)]i32, @splat(0));
        return ParserEvent{ .style_change = .{
            .final = final,
            .params = params[0..],
            .separators = empty_separators,
            .param_count = count,
            .leader = 0,
            .private = false,
            .intermediates = empty_intermediates[0..],
            .intermediates_len = 0,
        } };
    }

    fn makeStyleChangeWithIntermediate(comptime final: u8, comptime intermediate: u8) ParserEvent {
        const params = @as([csi_max_params]i32, @splat(0));
        const intermediates = [_]u8{intermediate} ++ @as([(parser_mod.max_intermediates - 1)]u8, @splat(0));
        return ParserEvent{ .style_change = .{
            .final = final,
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 0,
            .leader = 0,
            .private = false,
            .intermediates = intermediates[0..],
            .intermediates_len = 1,
        } };
    }

    fn makeStyleChangeWithParamAndIntermediate(comptime final: u8, comptime p0: i32, comptime intermediate: u8) ParserEvent {
        const params = [_]i32{p0} ++ @as([(csi_max_params - 1)]i32, @splat(0));
        const intermediates = [_]u8{intermediate} ++ @as([(parser_mod.max_intermediates - 1)]u8, @splat(0));
        return ParserEvent{ .style_change = .{
            .final = final,
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 1,
            .leader = 0,
            .private = false,
            .intermediates = intermediates[0..],
            .intermediates_len = 1,
        } };
    }

    fn makePrivateStyleChange(comptime final: u8, comptime params_in: []const i32) ParserEvent {
        const params = comptime blk: {
            var out = @as([csi_max_params]i32, @splat(0));
            for (params_in, 0..) |value, index| out[index] = value;
            break :blk out;
        };
        return ParserEvent{ .style_change = .{
            .final = final,
            .params = params[0..],
            .separators = empty_separators,
            .param_count = @intCast(params_in.len),
            .leader = '?',
            .private = true,
            .intermediates = empty_intermediates[0..],
            .intermediates_len = 0,
        } };
    }

    test "csi mapping: cursor motion and tab movement" {
        try std.testing.expectEqual(@as(u16, 3), routeParserEvent(makeStyleChange('A', 3, 0, 1)).?.cursor_up);
        try std.testing.expectEqual(@as(u16, 1), routeParserEvent(makeStyleChange('A', 0, 0, 1)).?.cursor_up);
        try std.testing.expectEqual(@as(u16, 5), routeParserEvent(makeStyleChange('B', 5, 0, 1)).?.cursor_down);
        try std.testing.expectEqual(@as(u16, 5), routeParserEvent(makeStyleChange('e', 5, 0, 1)).?.cursor_down);
        try std.testing.expectEqual(@as(u16, 1), routeParserEvent(makeStyleChange('e', 0, 0, 1)).?.cursor_down);
        try std.testing.expectEqual(@as(u16, 2), routeParserEvent(makeStyleChange('C', 2, 0, 1)).?.cursor_forward);
        try std.testing.expectEqual(@as(u16, 2), routeParserEvent(makeStyleChange('a', 2, 0, 1)).?.cursor_forward);
        try std.testing.expectEqual(@as(u16, 1), routeParserEvent(makeStyleChange('a', 0, 0, 1)).?.cursor_forward);
        try std.testing.expectEqual(@as(u16, 4), routeParserEvent(makeStyleChange('D', 4, 0, 1)).?.cursor_back.count);
        try std.testing.expectEqual(@as(u16, 3), routeParserEvent(makeStyleChange('E', 3, 0, 1)).?.cursor_next_line);
        try std.testing.expectEqual(@as(u16, 1), routeParserEvent(makeStyleChange('E', 0, 0, 1)).?.cursor_next_line);
        try std.testing.expectEqual(@as(u16, 2), routeParserEvent(makeStyleChange('F', 2, 0, 1)).?.cursor_prev_line);
        try std.testing.expectEqual(@as(u16, 1), routeParserEvent(makeStyleChange('F', 0, 0, 1)).?.cursor_prev_line);
        try std.testing.expectEqual(@as(u16, 6), routeParserEvent(makeStyleChange('G', 7, 0, 1)).?.cursor_horizontal_absolute);
        try std.testing.expectEqual(@as(u16, 0), routeParserEvent(makeStyleChange('G', 0, 0, 1)).?.cursor_horizontal_absolute);
        try std.testing.expectEqual(@as(u16, 6), routeParserEvent(makeStyleChange('`', 7, 0, 1)).?.cursor_horizontal_absolute);
        try std.testing.expectEqual(@as(u16, 0), routeParserEvent(makeStyleChange('`', 0, 0, 1)).?.cursor_horizontal_absolute);
        try std.testing.expectEqual(@as(u16, 8), routeParserEvent(makeStyleChange('d', 9, 0, 1)).?.cursor_vertical_absolute);
        try std.testing.expectEqual(@as(u16, 0), routeParserEvent(makeStyleChange('d', 0, 0, 1)).?.cursor_vertical_absolute);
        try std.testing.expectEqual(@as(u16, 3), routeParserEvent(makeStyleChange('I', 3, 0, 1)).?.horizontal_tab_forward);
        try std.testing.expectEqual(@as(u16, 1), routeParserEvent(makeStyleChange('I', 0, 0, 1)).?.horizontal_tab_forward);
        try std.testing.expectEqual(std.math.maxInt(u16), routeParserEvent(makeStyleChange('I', 999999, 0, 1)).?.horizontal_tab_forward);
        try std.testing.expectEqual(@as(u16, 2), routeParserEvent(makeStyleChange('Z', 2, 0, 1)).?.horizontal_tab_back);
        try std.testing.expectEqual(@as(u16, 1), routeParserEvent(makeStyleChange('Z', 0, 0, 1)).?.horizontal_tab_back);
        try std.testing.expectEqual(std.math.maxInt(u16), routeParserEvent(makeStyleChange('Z', 999999, 0, 1)).?.horizontal_tab_back);
    }

    test "csi mapping: editing and scrolling" {
        try std.testing.expectEqual(@as(u16, 3), routeParserEvent(makeStyleChange('L', 3, 0, 1)).?.insert_lines);
        try std.testing.expectEqual(@as(u16, 1), routeParserEvent(makeStyleChange('M', 0, 0, 0)).?.delete_lines);
        try std.testing.expectEqual(@as(u16, 3), routeParserEvent(makeStyleChange('P', 3, 0, 1)).?.delete_chars);
        try std.testing.expectEqual(@as(u16, 1), routeParserEvent(makeStyleChange('P', 0, 0, 0)).?.delete_chars);
        try std.testing.expectEqual(@as(u16, 4), routeParserEvent(makeStyleChange('@', 4, 0, 1)).?.insert_chars);
        try std.testing.expectEqual(@as(u16, 1), routeParserEvent(makeStyleChange('@', 0, 0, 0)).?.insert_chars);
        try std.testing.expectEqual(@as(u16, 4), routeParserEvent(makeStyleChange('b', 4, 0, 1)).?.repeat_preceding);
        try std.testing.expectEqual(@as(u16, 1), routeParserEvent(makeStyleChange('b', 0, 0, 0)).?.repeat_preceding);
        try std.testing.expectEqual(@as(u16, 2), routeParserEvent(makeStyleChange('S', 2, 0, 1)).?.scroll_up_lines);
        try std.testing.expectEqual(@as(u16, 1), routeParserEvent(makeStyleChange('T', 0, 0, 0)).?.scroll_down_lines);
        try std.testing.expectEqual(@as(u16, 1), routeParserEvent(makeStyleChange('^', 0, 0, 0)).?.scroll_down_lines);
        try std.testing.expectEqual(@as(u16, 2), routeParserEvent(makeStyleChange('^', 2, 0, 1)).?.scroll_down_lines);
        try std.testing.expectEqual(@as(u16, 1), routeParserEvent(makeStyleChange('^', 0, 0, 1)).?.scroll_down_lines);
        try std.testing.expect(routeParserEvent(makeStyleChange('T', 0, 0, 1)) == null);
        try std.testing.expect(routeParserEvent(makeStyleChange('^', 2, 3, 2)) == null);

        var intermediates = @as([4]u8, @splat(0));
        intermediates[0] = '+';
        const params = [_]i32{3} ++ @as([(csi_max_params - 1)]i32, @splat(0));
        try std.testing.expectEqual(@as(u16, 3), routeParserEvent(ParserEvent{ .style_change = .{
            .final = 'T',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 1,
            .leader = 0,
            .private = false,
            .intermediates = intermediates[0..],
            .intermediates_len = 1,
        } }).?.scroll_down_from_history);
    }

    test "csi mapping: positioning, tab, erase, and reset semantics" {
        try std.testing.expectEqual(@as(u16, 1), routeParserEvent(makeStyleChange('r', 2, 5, 2)).?.set_scroll_region.top);
        try std.testing.expectEqual(@as(?u16, 4), routeParserEvent(makeStyleChange('r', 2, 5, 2)).?.set_scroll_region.bottom);
        try std.testing.expectEqual(@as(u16, 2), routeParserEvent(makeStyleChange('r', 3, 0, 1)).?.set_scroll_region.top);
        try std.testing.expectEqual(@as(?u16, null), routeParserEvent(makeStyleChange('r', 3, 0, 1)).?.set_scroll_region.bottom);
        try std.testing.expectEqual(@as(u16, 2), routeParserEvent(makeStyleChange('H', 3, 5, 2)).?.cursor_position.row);
        try std.testing.expectEqual(@as(u16, 4), routeParserEvent(makeStyleChange('H', 3, 5, 2)).?.cursor_position.col);
        try std.testing.expect(routeParserEvent(makeStyleChange('H', 3, 5, 3)) == null);
        try std.testing.expect(routeParserEvent(makeStyleChange('f', 3, 5, 3)) == null);
        try std.testing.expectEqual(@as(u16, 0), routeParserEvent(makeStyleChange('H', 0, 0, 0)).?.cursor_position.row);
        try std.testing.expectEqual(@as(u16, 0), routeParserEvent(makeStyleChange('H', 0, 0, 0)).?.cursor_position.col);
        try std.testing.expectEqual(@as(?SemanticEvent, null), routeParserEvent(makeStyleChange('Y', 1, 0, 1)));
        try std.testing.expect(routeParserEvent(makeStyleChangeWithIntermediate('p', '!')).? == .soft_reset);
        try std.testing.expect(routeParserEvent(makeStyleChange('g', 0, 0, 0)).? == .tab_clear_current);
        try std.testing.expect(routeParserEvent(makeStyleChange('g', 3, 0, 1)).? == .tab_clear_all);
        // Accepted DEC/xterm TBC subset: 1, 2, 4, 5 must leave stops intact.
        try std.testing.expect(routeParserEvent(makeStyleChange('g', 1, 0, 1)) == null);
        try std.testing.expect(routeParserEvent(makeStyleChange('g', 2, 0, 1)) == null);
        try std.testing.expect(routeParserEvent(makeStyleChange('g', 4, 0, 1)) == null);
        try std.testing.expect(routeParserEvent(makeStyleChange('g', 5, 0, 1)) == null);
        try std.testing.expect(routeParserEvent(makePrivateStyleChange('W', &.{5})).? == .reset_default_tab_stops);
        try std.testing.expect(routeParserEvent(makePrivateStyleChange('W', &.{ 5, 1 })) == null);
        try std.testing.expect(!routeParserEvent(makeStyleChange('J', 0, 0, 0)).?.erase_display_below);
        try std.testing.expect(!routeParserEvent(makeStyleChange('J', 1, 0, 1)).?.erase_display_above);
        try std.testing.expect(!routeParserEvent(makeStyleChange('J', 2, 0, 1)).?.erase_display_complete);
        try std.testing.expect(!routeParserEvent(makeStyleChange('J', 3, 0, 1)).?.erase_display_scrollback);
        try std.testing.expect(routeParserEvent(makeStyleChange('J', 5, 0, 1)) == null);
        try std.testing.expectEqual(EraseMode.cursor_to_end, routeParserEvent(makeStyleChange('K', 0, 0, 0)).?.erase_line);
        try std.testing.expectEqual(EraseMode.start_to_cursor, routeParserEvent(makeStyleChange('K', 1, 0, 1)).?.erase_line);
        try std.testing.expectEqual(EraseMode.all, routeParserEvent(makeStyleChange('K', 2, 0, 1)).?.erase_line);
        try std.testing.expect(routeParserEvent(makeStyleChange('K', 5, 0, 1)) == null);
        try std.testing.expectEqual(@as(u16, 6), routeParserEvent(makeStyleChange('X', 6, 0, 1)).?.erase_chars);
        try std.testing.expectEqual(@as(u16, 1), routeParserEvent(makeStyleChange('X', 0, 0, 0)).?.erase_chars);
        try std.testing.expectEqual(@as(u16, 3), routeParserEvent(makeStyleChangeWithParamAndIntermediate('@', 3, ' ')).?.shift_left_columns);
        try std.testing.expectEqual(@as(u16, 1), routeParserEvent(makeStyleChangeWithIntermediate('A', ' ')).?.shift_right_columns);
        try std.testing.expect(routeParserEvent(makeStyleChangeWithParamAndIntermediate('q', 7, ' ')) == null);
    }

    test "csi mapping: protection, rectangular ops, and margins" {
        try std.testing.expect(routeParserEvent(makeStyleChangeWithParamAndIntermediate('q', 1, '"')).?.character_protection == .dec);
        try std.testing.expect(routeParserEvent(makeStyleChangeWithParamAndIntermediate('q', 2, '"')).?.character_protection == .none);
        try std.testing.expect(routeParserEvent(makePrivateStyleChange('J', &.{2})).?.erase_display_complete);
        try std.testing.expectEqual(EraseMode.start_to_cursor, routeParserEvent(makePrivateStyleChange('K', &.{1})).?.selective_erase_line);
        try std.testing.expect(routeParserEvent(makePrivateStyleChange('J', &.{5})) == null);
        try std.testing.expect(routeParserEvent(makePrivateStyleChange('K', &.{5})) == null);

        var params = @as([csi_max_params]i32, @splat(0));
        params[0] = 88;
        params[1] = 1;
        params[2] = 2;
        params[3] = 3;
        params[4] = 4;
        var intermediates = @as([4]u8, @splat(0));
        intermediates[0] = '$';
        const fill = routeParserEvent(ParserEvent{ .style_change = .{
            .final = 'x',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 5,
            .leader = 0,
            .private = false,
            .intermediates = intermediates[0..],
            .intermediates_len = 1,
        } }).?;
        try std.testing.expectEqual(@as(u21, 88), fill.rect_fill.ch);
        try std.testing.expectEqual(@as(u16, 0), fill.rect_fill.area.top);
        try std.testing.expectEqual(@as(u16, 1), fill.rect_fill.area.left);

        params = @as([csi_max_params]i32, @splat(0));
        params[0] = 1;
        params[1] = 1;
        params[2] = 2;
        params[3] = 2;
        params[4] = 1;
        params[5] = 3;
        params[6] = 4;
        params[7] = 1;
        const copy = routeParserEvent(ParserEvent{ .style_change = .{
            .final = 'v',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 8,
            .leader = 0,
            .private = false,
            .intermediates = intermediates[0..],
            .intermediates_len = 1,
        } }).?;
        try std.testing.expectEqual(@as(u16, 2), copy.rect_copy.dest_top);
        try std.testing.expectEqual(@as(u16, 3), copy.rect_copy.dest_left);

        intermediates[0] = '\'';
        const insert_params = [_]i32{2} ++ @as([(csi_max_params - 1)]i32, @splat(0));
        try std.testing.expectEqual(@as(u16, 2), routeParserEvent(ParserEvent{ .style_change = .{
            .final = '}',
            .params = insert_params[0..],
            .separators = empty_separators,
            .param_count = 1,
            .leader = 0,
            .private = false,
            .intermediates = intermediates[0..],
            .intermediates_len = 1,
        } }).?.insert_columns);

        const delete_params = [_]i32{3} ++ @as([(csi_max_params - 1)]i32, @splat(0));
        try std.testing.expectEqual(@as(u16, 3), routeParserEvent(ParserEvent{ .style_change = .{
            .final = '~',
            .params = delete_params[0..],
            .separators = empty_separators,
            .param_count = 1,
            .leader = 0,
            .private = false,
            .intermediates = intermediates[0..],
            .intermediates_len = 1,
        } }).?.delete_columns);

        params = @as([csi_max_params]i32, @splat(0));
        params[0] = 1;
        params[1] = 1;
        params[2] = 2;
        params[3] = 2;
        params[4] = 1;
        intermediates[0] = '$';
        const change = routeParserEvent(ParserEvent{ .style_change = .{
            .final = 'r',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 5,
            .leader = 0,
            .private = false,
            .intermediates = intermediates[0..],
            .intermediates_len = 1,
        } }).?;
        try std.testing.expect(!change.rect_attrs_change.reverse);
        try std.testing.expectEqualSlices(i32, &.{1}, change.rect_attrs_change.operands.values);

        const reverse = routeParserEvent(ParserEvent{ .style_change = .{
            .final = 't',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 5,
            .leader = 0,
            .private = false,
            .intermediates = intermediates[0..],
            .intermediates_len = 1,
        } }).?;
        try std.testing.expect(reverse.rect_attrs_change.reverse);

        intermediates[0] = '*';
        const extent_params = [_]i32{2} ++ @as([(csi_max_params - 1)]i32, @splat(0));
        try std.testing.expect(routeParserEvent(ParserEvent{ .style_change = .{
            .final = 'x',
            .params = extent_params[0..],
            .separators = empty_separators,
            .param_count = 1,
            .leader = 0,
            .private = false,
            .intermediates = intermediates[0..],
            .intermediates_len = 1,
        } }).?.attr_change_extent_rect);

        const margins = routeParserEvent(makeStyleChange('s', 2, 4, 2)).?;
        try std.testing.expectEqual(@as(u16, 1), margins.set_left_right_margins.left);
        try std.testing.expectEqual(@as(?u16, 3), margins.set_left_right_margins.right);
        const margins_on = routeParserEvent(makePrivateStyleChange('h', &.{69})).?;
        try std.testing.expect(margins_on == .dec_mode_set);
        try std.testing.expectEqual(@as(u16, 69), margins_on.dec_mode_set.params[0]);
        const margins_off = routeParserEvent(makePrivateStyleChange('l', &.{69})).?;
        try std.testing.expect(margins_off == .dec_mode_reset);
        try std.testing.expectEqual(@as(u16, 69), margins_off.dec_mode_reset.params[0]);
    }

    test "csi mapping: cursor style, save restore aliases, and invalid sequence" {
        try std.testing.expectEqual(@as(?SemanticEvent, null), routeParserEvent(ParserEvent.invalid_sequence));
        try std.testing.expect(routeParserEvent(makeStyleChange('s', 0, 0, 0)).? == .save_cursor_or_default_margins);
        try std.testing.expect(routeParserEvent(makeStyleChange('u', 0, 0, 0)).? == .restore_cursor);
        var sem = routeParserEvent(makeStyleChangeWithParamAndIntermediate('q', 0, ' ')).?;
        try std.testing.expect(sem.cursor_style == .restore_default);
        sem = routeParserEvent(makeStyleChangeWithParamAndIntermediate('q', 4, ' ')).?;
        try std.testing.expectEqual(Terminal.CursorShape.underline, sem.cursor_style.program_override.shape);
        try std.testing.expect(!sem.cursor_style.program_override.blink);
        sem = routeParserEvent(makeStyleChangeWithParamAndIntermediate('q', 5, ' ')).?;
        try std.testing.expectEqual(Terminal.CursorShape.bar, sem.cursor_style.program_override.shape);
        try std.testing.expect(sem.cursor_style.program_override.blink);
        try std.testing.expect(routeParserEvent(makeStyleChangeWithParamAndIntermediate('q', 7, ' ')) == null);
    }

    test "csi mapping: mode query, save restore, and erase families" {
        var params = @as([csi_max_params]i32, @splat(0));
        params[0] = 1004;
        var intermediates = @as([4]u8, @splat(0));
        intermediates[0] = '$';
        const decrqm = routeParserEvent(ParserEvent{ .style_change = .{
            .final = 'p',
            .params = params[0..],
            .separators = empty_separators,
            .param_count = 1,
            .leader = '?',
            .private = true,
            .intermediates = intermediates[0..],
            .intermediates_len = 1,
        } }).?;
        try std.testing.expectEqual(@as(u16, 1004), decrqm.dec_mode_query);

        const save = routeParserEvent(makePrivateStyleChange('s', &.{ 1, 7, 1004 })).?;
        try std.testing.expectEqual(@as(u8, 3), save.dec_mode_save.param_count);
        try std.testing.expectEqual(@as(u16, 1), save.dec_mode_save.params[0]);
        try std.testing.expectEqual(@as(u16, 7), save.dec_mode_save.params[1]);
        try std.testing.expectEqual(@as(u16, 1004), save.dec_mode_save.params[2]);

        const restore = routeParserEvent(makePrivateStyleChange('r', &.{ 1, 7, 1004 })).?;
        try std.testing.expectEqual(@as(u8, 3), restore.dec_mode_restore.param_count);
        try std.testing.expectEqual(@as(u16, 1004), restore.dec_mode_restore.params[2]);

        const save_all = routeParserEvent(makePrivateStyleChange('s', &.{})).?;
        try std.testing.expectEqual(@as(u8, 0), save_all.dec_mode_save.param_count);
        const restore_all = routeParserEvent(makePrivateStyleChange('r', &.{})).?;
        try std.testing.expectEqual(@as(u8, 0), restore_all.dec_mode_restore.param_count);

        try std.testing.expect(!routeParserEvent(makeStyleChange('J', 0, 0, 0)).?.erase_display_below);
        try std.testing.expect(!routeParserEvent(makeStyleChange('J', 1, 0, 1)).?.erase_display_above);
        try std.testing.expect(!routeParserEvent(makeStyleChange('J', 2, 0, 1)).?.erase_display_complete);
        try std.testing.expect(!routeParserEvent(makeStyleChange('J', 3, 0, 1)).?.erase_display_scrollback);
        try std.testing.expect(routeParserEvent(makeStyleChange('J', 5, 0, 1)) == null);
        try std.testing.expectEqual(EraseMode.cursor_to_end, routeParserEvent(makeStyleChange('K', 0, 0, 0)).?.erase_line);
        try std.testing.expectEqual(EraseMode.start_to_cursor, routeParserEvent(makeStyleChange('K', 1, 0, 1)).?.erase_line);
        try std.testing.expectEqual(EraseMode.all, routeParserEvent(makeStyleChange('K', 2, 0, 1)).?.erase_line);
        try std.testing.expect(routeParserEvent(makeStyleChange('K', 5, 0, 1)) == null);
        try std.testing.expectEqual(@as(u16, 6), routeParserEvent(makeStyleChange('X', 6, 0, 1)).?.erase_chars);
        try std.testing.expectEqual(@as(u16, 1), routeParserEvent(makeStyleChange('X', 0, 0, 0)).?.erase_chars);
        try std.testing.expectEqual(@as(u16, 3), routeParserEvent(makeStyleChangeWithParamAndIntermediate('@', 3, ' ')).?.shift_left_columns);
        try std.testing.expectEqual(@as(u16, 1), routeParserEvent(makeStyleChangeWithIntermediate('A', ' ')).?.shift_right_columns);
        try std.testing.expect(routeParserEvent(makePrivateStyleChange('W', &.{5})).? == .reset_default_tab_stops);
    }
};

comptime {
    std.debug.assert(@sizeOf(CsiMappingOwnerTests) == 0);
}

const ReportRoutingOwnerTests = struct {
    const ParserEvent = parser_mod.Event;
    const csi_max_params = parser_mod.max_params;
    const empty_params = @as([csi_max_params]i32, @splat(0));
    const empty_separators = parser_mod.CsiSeparatorList.empty;
    const empty_intermediates = @as([parser_mod.max_intermediates]u8, @splat(0));

    fn makeStyleChange(comptime final: u8, comptime p0: i32, comptime p1: i32, comptime count: u8) ParserEvent {
        const params = [_]i32{ p0, p1 } ++ @as([(csi_max_params - 2)]i32, @splat(0));
        return ParserEvent{ .style_change = .{ .final = final, .params = params[0..], .separators = empty_separators, .param_count = count, .leader = 0, .private = false, .intermediates = empty_intermediates[0..], .intermediates_len = 0 } };
    }

    fn makePrivateStyleChange(comptime final: u8, comptime params_in: []const i32) ParserEvent {
        const params = comptime blk: {
            var out = @as([csi_max_params]i32, @splat(0));
            for (params_in, 0..) |value, index| out[index] = value;
            break :blk out;
        };
        return ParserEvent{ .style_change = .{ .final = final, .params = params[0..], .separators = empty_separators, .param_count = @intCast(params_in.len), .leader = '?', .private = true, .intermediates = empty_intermediates[0..], .intermediates_len = 0 } };
    }

    test "report mapping: DSR DECXCPR and DEC locator status map" {
        try std.testing.expect(routeParserEvent(makeStyleChange('n', 5, 0, 1)).? == .device_status_report);
        try std.testing.expect(routeParserEvent(makeStyleChange('n', 6, 0, 1)).? == .cursor_position_report);
        try std.testing.expect(routeParserEvent(makePrivateStyleChange('n', &.{6})).? == .dec_cursor_position_report);
        try std.testing.expectEqual(@as(u16, 55), routeParserEvent(makePrivateStyleChange('n', &.{55})).?.dec_device_status_report);
        try std.testing.expectEqual(@as(u16, 56), routeParserEvent(makePrivateStyleChange('n', &.{56})).?.dec_device_status_report);
        try std.testing.expect(routeParserEvent(makePrivateStyleChange('n', &.{996})).? == .color_preference_query);
    }

    test "report mapping: device attributes and title reports" {
        try std.testing.expect(routeParserEvent(makeStyleChange('c', 0, 0, 0)).? == .primary_device_attributes);
        const da2 = ParserEvent{ .style_change = .{ .final = 'c', .params = empty_params[0..], .separators = empty_separators, .param_count = 0, .leader = '>', .private = false, .intermediates = empty_intermediates[0..], .intermediates_len = 0 } };
        try std.testing.expect(routeParserEvent(da2).? == .secondary_device_attributes);
        var params = @as([csi_max_params]i32, @splat(0));
        params[0] = 0;
        const xtversion = ParserEvent{ .style_change = .{ .final = 'q', .params = params[0..], .separators = empty_separators, .param_count = 1, .leader = '>', .private = false, .intermediates = empty_intermediates[0..], .intermediates_len = 0 } };
        try std.testing.expect(routeParserEvent(xtversion).? == .xtversion);
        var intermediates = @as([4]u8, @splat(0));
        intermediates[0] = '#';
        const xttitlepos = ParserEvent{ .style_change = .{ .final = 'S', .params = empty_params[0..], .separators = empty_separators, .param_count = 0, .leader = 0, .private = false, .intermediates = intermediates[0..], .intermediates_len = 1 } };
        try std.testing.expect(routeParserEvent(xttitlepos).? == .xttitlepos);
        const da3 = ParserEvent{ .style_change = .{ .final = 'c', .params = empty_params[0..], .separators = empty_separators, .param_count = 0, .leader = '=', .private = false, .intermediates = empty_intermediates[0..], .intermediates_len = 0 } };
        try std.testing.expect(routeParserEvent(da3).? == .tertiary_device_attributes);
    }

    test "report mapping: checksum and report request families" {
        var intermediates = @as([4]u8, @splat(0));
        var params = @as([csi_max_params]i32, @splat(0));
        intermediates[0] = '"';
        try std.testing.expect(routeParserEvent(ParserEvent{ .style_change = .{ .final = 'v', .params = params[0..], .separators = empty_separators, .param_count = 0, .leader = 0, .private = false, .intermediates = intermediates[0..], .intermediates_len = 1 } }).? == .screen_extent_report);
        intermediates[0] = '#';
        params[0] = 3;
        try std.testing.expectEqual(@as(u16, 3), routeParserEvent(ParserEvent{ .style_change = .{ .final = 'y', .params = params[0..], .separators = empty_separators, .param_count = 1, .leader = 0, .private = false, .intermediates = intermediates[0..], .intermediates_len = 1 } }).?.xtchecksum);
        intermediates[0] = '*';
        params = @as([csi_max_params]i32, @splat(0));
        params[0] = 7;
        params[1] = 1;
        params[2] = 2;
        params[3] = 3;
        params[4] = 4;
        params[5] = 5;
        const crc = routeParserEvent(ParserEvent{ .style_change = .{ .final = 'y', .params = params[0..], .separators = empty_separators, .param_count = 6, .leader = 0, .private = false, .intermediates = intermediates[0..], .intermediates_len = 1 } }).?.rect_checksum_request;
        try std.testing.expectEqual(@as(u16, 7), crc.request_id);
        try std.testing.expectEqual(@as(u16, 1), crc.area.top);
        try std.testing.expectEqual(@as(u16, 2), crc.area.left);
        try std.testing.expectEqual(@as(u16, 1), routeParserEvent(makeStyleChange('x', 1, 0, 1)).?.parameters_report);
        intermediates[0] = '#';
        try std.testing.expect(routeParserEvent(ParserEvent{ .style_change = .{ .final = 'R', .params = empty_params[0..], .separators = empty_separators, .param_count = 0, .leader = 0, .private = false, .intermediates = intermediates[0..], .intermediates_len = 1 } }).? == .xtreportcolors);
    }

    test "report mapping: XTREPORTSGR maps selected graphic rendition report" {
        var intermediates = @as([4]u8, @splat(0));
        intermediates[0] = '#';
        var params = @as([csi_max_params]i32, @splat(0));
        params[0] = 1;
        params[1] = 2;
        params[2] = 3;
        params[3] = 4;
        const sgr = routeParserEvent(ParserEvent{ .style_change = .{ .final = '|', .params = params[0..], .separators = empty_separators, .param_count = 4, .leader = 0, .private = false, .intermediates = intermediates[0..], .intermediates_len = 1 } }).?.selected_graphic_rendition_report;
        try std.testing.expectEqual(@as(u16, 0), sgr.top);
        try std.testing.expectEqual(@as(u16, 1), sgr.left);
        try std.testing.expectEqual(@as(?u16, 2), sgr.bottom);
        try std.testing.expectEqual(@as(?u16, 3), sgr.right);
    }
};

comptime {
    std.debug.assert(@sizeOf(ReportRoutingOwnerTests) == 0);
}

// =============================================================================
// Public boundary and Unicode integration proofs
// =============================================================================

test "input error set excludes unrelated terminal owner limits" {
    const error_names = @typeInfo(Terminal.InputError).error_set.error_names orelse &.{};
    for (error_names) |name| {
        try std.testing.expect(!std.mem.eql(u8, name, "ConsequenceLimit"));
        try std.testing.expect(!std.mem.eql(u8, name, "PropertyLimit"));
    }
}

test "OSC 11 and 111 mutate canonical presentation background" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 4);
    defer terminal.deinit();

    const initial = terminal.presentation().background;
    const before = terminal.semanticSequence();

    const set = try terminal.feed("\x1b]11;rgb:1111/2222/3333\x1b\\");
    try std.testing.expect(set.stateChanged());
    try std.testing.expect(terminal.semanticSequence() > before);
    try std.testing.expectEqual(
        Terminal.Rgb{ .r = 0x11, .g = 0x22, .b = 0x33 },
        terminal.presentation().background,
    );

    const reset = try terminal.feed("\x1b]111\x1b\\");
    try std.testing.expect(reset.stateChanged());
    try std.testing.expectEqual(initial, terminal.presentation().background);
}

test "Unicode print owner matches generic effects cells and scalars across modes" {
    const modes = [_][]const u8{
        "",
        "\x1b[4h",
        "\x1b[?7l",
        "\x1b[?1049h",
        "\x1b[2;3r\x1b[?6h",
        "\x1b[?69h\x1b[2;3s",
        "\x1b(0",
        "\x1b]8;;https://example.invalid/\x1b\\",
    };
    const scalars = [_]u21{ 'q', 0xa0, 0xe9, 0x03a9, 0x0301, 0x200d, 0xfe0f, 0x754c, 0x8a9e, 0x1f642, 0x1f680, 0x10ffff };
    for (modes) |mode| {
        var direct = try Terminal.init(std.testing.allocator, 3, 4);
        defer direct.deinit();
        var generic = try Terminal.init(std.testing.allocator, 3, 4);
        defer generic.deinit();
        const style = "\x1b[1;3;7;38;5;196;48;5;23m";
        try std.testing.expectEqualDeep(try direct.feed(style), try generic.feed(style));
        try std.testing.expectEqualDeep(try direct.feed(mode), try generic.feed(mode));
        var direct_stream = TerminalStream.init(&direct);
        var generic_stream = TerminalStream.init(&generic);
        for (0..3) |_| {
            for (scalars) |scalar| {
                const expected = try generic_stream.applyEvent(.{ .codepoint = generic_stream.mapCodepoint(scalar) });
                try std.testing.expectEqualDeep(expected, try direct_stream.applyPrint(scalar));
                const direct_screen = direct.screen_state.activeConst();
                const generic_screen = generic.screen_state.activeConst();
                try std.testing.expectEqualDeep(generic_screen.cursor, direct_screen.cursor);
                try std.testing.expectEqual(generic_screen.wrap_pending, direct_screen.wrap_pending);
                try std.testing.expectEqualDeep(generic_screen.current_attrs, direct_screen.current_attrs);
                const actual = direct.semanticView(0);
                const canonical = generic.semanticView(0);
                for (0..3) |row| {
                    for (0..4) |col| {
                        const r: u16 = @intCast(row);
                        const c: u16 = @intCast(col);
                        try std.testing.expectEqualDeep(canonical.cellInfoAt(r, c), actual.cellInfoAt(r, c));
                        var actual_scalars: [24]u21 = undefined;
                        var canonical_scalars: [24]u21 = undefined;
                        try std.testing.expectEqualSlices(u21, canonical.cellScalarsAt(r, c, &canonical_scalars), actual.cellScalarsAt(r, c, &actual_scalars));
                    }
                }
            }
        }
    }
}

test "Unicode scalar pressure does not advance terminal semantic identity" {
    var terminal = try Terminal.init(std.testing.allocator, 1, 3);
    defer terminal.deinit();
    var encoded: [4]u8 = undefined;

    var len = try std.unicode.utf8Encode(0x754c, &encoded);
    try std.testing.expect((try terminal.feed(encoded[0..len])).stateChanged());
    var scalar: u21 = 0x0300;
    while (scalar < 0x0300 + 23) : (scalar += 1) {
        len = try std.unicode.utf8Encode(scalar, &encoded);
        try std.testing.expect((try terminal.feed(encoded[0..len])).stateChanged());
    }
    const sequence = terminal.semanticSequence();
    var before: [24]u21 = undefined;
    const before_scalars = terminal.semanticView(0).cellScalarsAt(0, 0, &before);
    try std.testing.expectEqual(@as(usize, 24), before_scalars.len);

    len = try std.unicode.utf8Encode(0x0317, &encoded);
    try std.testing.expectError(error.ScalarCapacity, terminal.feed(encoded[0..len]));
    try std.testing.expectEqual(sequence, terminal.semanticSequence());
    var after: [24]u21 = undefined;
    try std.testing.expectEqualSlices(
        u21,
        before_scalars,
        terminal.semanticView(0).cellScalarsAt(0, 0, &after),
    );
    try std.testing.expectEqual(@as(u8, 2), terminal.semanticView(0).cellInfoAt(0, 0).width);
    try std.testing.expectEqual(@as(u8, 1), terminal.semanticView(0).cellInfoAt(0, 1).x);
}

test "Unicode wide occupancy remains isolated across alternate-screen transitions" {
    var terminal = try Terminal.init(std.testing.allocator, 1, 4);
    defer terminal.deinit();

    try std.testing.expect((try terminal.feed("界")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[?1049h語")).stateChanged());
    var alternate = terminal.semanticView(0);
    try std.testing.expectEqual(@as(u21, 0x8a9e), alternate.cellInfoAt(0, 0).codepoint);
    try std.testing.expectEqual(@as(u8, 2), alternate.cellInfoAt(0, 0).width);
    try std.testing.expectEqual(@as(u8, 1), alternate.cellInfoAt(0, 1).x);

    try std.testing.expect((try terminal.feed("\x1b[?1049l")).stateChanged());
    const primary = terminal.semanticView(0);
    try std.testing.expectEqual(@as(u21, 0x754c), primary.cellInfoAt(0, 0).codepoint);
    try std.testing.expectEqual(@as(u8, 2), primary.cellInfoAt(0, 0).width);
    try std.testing.expectEqual(@as(u8, 1), primary.cellInfoAt(0, 1).x);
}

test "alternate-screen reset keeps default cursor shape for synchronized visibility" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();

    const sequence = "\x1b[?1049h\x1b[?2026h\x1b[?25lX\x1b[?25h\x1b[?2026l";
    try std.testing.expect((try terminal.feed(sequence)).stateChanged());
    const view = terminal.semanticView(0);
    try std.testing.expect(view.is_alternate_screen);
    try std.testing.expect(view.cursor_visible);
    try std.testing.expectEqual(Screen.CursorShape.block, view.cursor_shape);
    try std.testing.expect(view.cursor_blink);
}

test "pixel-only geometry prepare preserves storage through every allocation failure and discard" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, pixelOnlyGeometryTransaction, .{});
}

fn pixelOnlyGeometryTransaction(allocator: std.mem.Allocator) !void {
    var terminal = try Terminal.initWithHistory(allocator, 2, 4, 8);
    defer terminal.deinit();
    try terminal.setCellPixelSize(10, 20);
    const configured = try terminal.feed("\x1b[?2048hA\r\nB\r\nC");
    try std.testing.expect(configured.stateChanged());
    try terminal.consumeReplyBytes(terminal.replyBytes().len);

    const before_sequence = terminal.semanticSequence();
    const before_pixels = terminal.cellPixelSize();
    const before_graphics_generation = terminal.graphics.generation();
    const before_history_count = terminal.screen_state.primary.historyCount();
    const before_primary_cell = terminal.screen_state.primary.cellAt(1, 0);
    const before_primary_cells = @intFromPtr(terminal.screen_state.primary.cells.?.ptr);
    const before_primary_history = @intFromPtr(terminal.screen_state.primary.history_store.?.rows.ptr);
    const before_alternate_cells = @intFromPtr(terminal.screen_state.alternate.cells.?.ptr);

    var prepared = terminal.prepareResizeGeometry(2, 4, .{ .width = 11, .height = 24 }) catch |failure| {
        try std.testing.expectEqual(before_sequence, terminal.semanticSequence());
        try std.testing.expectEqualDeep(before_pixels, terminal.cellPixelSize());
        try std.testing.expectEqualStrings("", terminal.replyBytes());
        try std.testing.expectEqual(before_history_count, terminal.screen_state.primary.historyCount());
        try std.testing.expectEqual(before_primary_cell, terminal.screen_state.primary.cellAt(1, 0));
        try std.testing.expectEqual(before_primary_cells, @intFromPtr(terminal.screen_state.primary.cells.?.ptr));
        try std.testing.expectEqual(before_primary_history, @intFromPtr(terminal.screen_state.primary.history_store.?.rows.ptr));
        try std.testing.expectEqual(before_alternate_cells, @intFromPtr(terminal.screen_state.alternate.cells.?.ptr));
        return failure;
    };
    prepared.deinit();
    try std.testing.expectEqual(before_sequence, terminal.semanticSequence());
    try std.testing.expectEqualDeep(before_pixels, terminal.cellPixelSize());
    try std.testing.expectEqualStrings("", terminal.replyBytes());
    try std.testing.expectEqual(before_history_count, terminal.screen_state.primary.historyCount());
    try std.testing.expectEqual(before_primary_cells, @intFromPtr(terminal.screen_state.primary.cells.?.ptr));
    try std.testing.expectEqual(before_primary_history, @intFromPtr(terminal.screen_state.primary.history_store.?.rows.ptr));
    try std.testing.expectEqual(before_alternate_cells, @intFromPtr(terminal.screen_state.alternate.cells.?.ptr));

    var committed = try terminal.prepareResizeGeometry(2, 4, .{ .width = 11, .height = 24 });
    defer committed.deinit();
    committed.commit();

    try std.testing.expectEqual(before_sequence + 1, terminal.semanticSequence());
    try std.testing.expectEqualStrings("\x1b[48;2;4;48;44t", terminal.replyBytes());
    try std.testing.expectEqual(@as(u32, 11), terminal.cellPixelSize().?.width);
    try std.testing.expectEqual(@as(u32, 24), terminal.cellPixelSize().?.height);
    try std.testing.expectEqual(@as(u32, 11), terminal.screen_state.alternate.cellPixelSize().?.width);
    try std.testing.expectEqual(before_graphics_generation, terminal.graphics.generation());
    try std.testing.expectEqual(before_history_count, terminal.screen_state.primary.historyCount());
    try std.testing.expectEqual(before_primary_cell, terminal.screen_state.primary.cellAt(1, 0));
    try std.testing.expectEqual(before_primary_cells, @intFromPtr(terminal.screen_state.primary.cells.?.ptr));
    try std.testing.expectEqual(before_primary_history, @intFromPtr(terminal.screen_state.primary.history_store.?.rows.ptr));
    try std.testing.expectEqual(before_alternate_cells, @intFromPtr(terminal.screen_state.alternate.cells.?.ptr));
}

test "pixel geometry prepare preserves state through every allocation failure and discard" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, pixelGeometryTransaction, .{});
}

fn pixelGeometryTransaction(allocator: std.mem.Allocator) !void {
    var terminal = try Terminal.init(allocator, 2, 4);
    defer terminal.deinit();
    try terminal.setCellPixelSize(10, 20);
    const configured = try terminal.feed("\x1b[?2048h");
    try std.testing.expect(configured.stateChanged());
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    const before = terminal.semanticSequence();
    const cell_before = terminal.cellPixelSize();
    var prepared = terminal.prepareResizeGeometry(3, 5, .{ .width = 11, .height = 24 }) catch |failure| {
        try std.testing.expectEqual(before, terminal.semanticSequence());
        try std.testing.expectEqualDeep(cell_before, terminal.cellPixelSize());
        try std.testing.expectEqualStrings("", terminal.replyBytes());
        return failure;
    };
    prepared.deinit();
    try std.testing.expectEqual(before, terminal.semanticSequence());
    try std.testing.expectEqualDeep(cell_before, terminal.cellPixelSize());
    try std.testing.expectEqualStrings("", terminal.replyBytes());
    var committed = try terminal.prepareResizeGeometry(3, 5, .{ .width = 11, .height = 24 });
    defer committed.deinit();
    committed.commit();
    try std.testing.expectEqual(before + 1, terminal.semanticSequence());
    try std.testing.expectEqualStrings("\x1b[48;3;5;72;55t", terminal.replyBytes());
    try std.testing.expectEqual(@as(u32, 11), terminal.cellPixelSize().?.width);
    try std.testing.expectEqual(@as(u32, 24), terminal.screen_state.alternate.cellPixelSize().?.height);
}

test "native image iterator retains visible coordinates beyond draw-command i32 range" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 2);
    defer terminal.deinit();
    try terminal.setCellPixelSize(1, 2_147_483_648);
    try std.testing.expect((try terminal.feed(
        "\x1b[2;1H\x1b_Ga=T,f=32,s=1,v=1,i=56,C=1,q=2;/wAA/w==\x1b\\",
    )).stateChanged());
    const images = terminal.images(0);
    var iterator = images.placementIterator();
    try std.testing.expectEqual(@as(i128, 2_147_483_648), iterator.next().?.top);
    try std.testing.expect(iterator.next() == null);
}

test "image projection requires a virtual prototype in the viewed bank" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    try terminal.setCellPixelSize(10, 20);
    const placeholder = "\x1b[1;1H\x1b[38;5;56m" ++
        "\xf4\x8e\xbb\xae\xcc\x85\xcc\x85\x1b[0m";
    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=t,f=32,s=1,v=1,i=56,q=2;/wAA/w==\x1b\\" ++ placeholder,
    )).stateChanged());
    var primary = terminal.images(0);
    try std.testing.expectEqual(@as(usize, 0), primary.placementCount());
    try std.testing.expect(primary.placement(0) == null);

    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=p,i=56,p=1,c=1,r=1,C=1,q=2\x1b\\",
    )).stateChanged());
    primary = terminal.images(0);
    try std.testing.expectEqual(@as(usize, 1), primary.placementCount());
    try std.testing.expect(primary.placement(0) != null);
    try std.testing.expect(primary.placement(1) == null);
    var physical_iterator = primary.placementIterator();
    try std.testing.expectEqualDeep(primary.placement(0).?, physical_iterator.next().?.placement);
    try std.testing.expect(physical_iterator.next() == null);

    try std.testing.expect((try terminal.feed(
        "\x1b[?1049h\x1b_Ga=T,i=56,p=2,c=1,r=1,U=1,C=1,q=2,s=1,v=1;/wAA/w==\x1b\\" ++ placeholder,
    )).stateChanged());
    var alternate = terminal.images(0);
    try std.testing.expectEqual(@as(usize, 3), alternate.placementCount());
    try std.testing.expect(alternate.placement(0) == null);
    try std.testing.expect(alternate.placement(1) == null);
    try std.testing.expect(alternate.placement(2) != null);
    var virtual_iterator = alternate.placementIterator();
    try std.testing.expectEqualDeep(alternate.placement(2).?, virtual_iterator.next().?.placement);
    try std.testing.expect(virtual_iterator.next() == null);

    try std.testing.expect((try terminal.feed("\x1b[?1049l")).stateChanged());
    primary = terminal.images(0);
    try std.testing.expectEqual(@as(usize, 2), primary.placementCount());
    try std.testing.expect(primary.placement(0) != null);
    try std.testing.expect(primary.placement(1) == null);
    try std.testing.expect(primary.placement(2) == null);
    physical_iterator = primary.placementIterator();
    try std.testing.expectEqualDeep(primary.placement(0).?, physical_iterator.next().?.placement);
    try std.testing.expect(physical_iterator.next() == null);
}

test "virtual projection resumes after prototype admission and stops after deletion" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    try terminal.setCellPixelSize(10, 20);
    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=t,f=32,s=1,v=1,i=56,q=2;/wAA/w==\x1b\\" ++
            "\x1b[1;1H\x1b[38;5;56m\xf4\x8e\xbb\xae\xcc\x85\xcc\x85\x1b[0m",
    )).stateChanged());
    var images = terminal.images(0);
    try std.testing.expectEqual(@as(usize, 0), images.placementCount());
    const before = terminal.semanticSequence();
    try std.testing.expect(images.placement(99) == null);
    try std.testing.expectEqual(before, terminal.semanticSequence());
    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=p,i=56,p=7,c=1,r=1,U=1,q=2\x1b\\",
    )).stateChanged());
    images = terminal.images(0);
    try std.testing.expectEqual(@as(usize, 2), images.placementCount());
    try std.testing.expect(images.placement(1) != null);
    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=d,d=i,i=56,p=7,q=2\x1b\\",
    )).stateChanged());
    images = terminal.images(0);
    try std.testing.expectEqual(@as(usize, 1), images.imageCount());
    try std.testing.expectEqual(@as(usize, 0), images.placementCount());
    try std.testing.expect(images.placement(0) == null);
}

test "virtual parent resolves from Unicode placeholder cells and follows text without mutating image data" {
    var terminal = try Terminal.initWithHistory(std.testing.allocator, 4, 8, 8);
    defer terminal.deinit();
    try terminal.setCellPixelSize(10, 20);
    const placeholder = "\xf4\x8e\xbb\xae\xcc\x85\xcc\x85";
    const glyph = "\x1b[38;5;42;58;5;3m" ++ placeholder ++ "\x1b[0m";
    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=T,f=32,s=1,v=1,i=42,p=3,U=1,C=1,q=2;AQIDBA==\x1b\\" ++
            "\x1b_Ga=t,f=32,s=1,v=1,i=43,q=2;AQIDBA==\x1b\\" ++
            "\x1b_Ga=p,i=43,p=4,P=42,Q=3,H=2,V=1,z=1,q=2\x1b\\",
    )).stateChanged());
    const original = terminal.images(0);
    try std.testing.expectEqual(@as(usize, 2), original.imageCount());
    try std.testing.expectEqual(@as(usize, 2), original.placementCount());
    try std.testing.expect(original.placement(0) == null);
    try std.testing.expect(original.placement(1) == null);
    var unanchored = original.placementIterator();
    try std.testing.expect(unanchored.next() == null);
    const content = original.content_generation;

    try std.testing.expect((try terminal.feed("\x1b[2;3H" ++ glyph)).stateChanged());
    var visible = terminal.images(0);
    const child = visible.placement(1) orelse return error.MissingChild;
    try std.testing.expectEqual(@as(u16, 2), child.row);
    try std.testing.expectEqual(@as(u16, 4), child.col);
    var entries = visible.placementIterator();
    const rendered_child = entries.next() orelse return error.MissingChild;
    try std.testing.expectEqual(@as(i128, 40), rendered_child.left);
    try std.testing.expectEqual(@as(i128, 40), rendered_child.top);
    try std.testing.expect(entries.next() != null);
    try std.testing.expect(entries.next() == null);

    // Kitty defines the virtual anchor as independent minimum X/Y across
    // matching placeholder cells, not necessarily one physical cell.
    try std.testing.expect((try terminal.feed("\x1b[1;7H" ++ glyph)).stateChanged());
    visible = terminal.images(0);
    try std.testing.expectEqual(@as(u16, 1), visible.placement(1).?.row);
    try std.testing.expectEqual(@as(u16, 4), visible.placement(1).?.col);
    try std.testing.expectEqual(content, visible.content_generation);

    // Delete one cell; the child follows the remaining actual placeholder.
    try std.testing.expect((try terminal.feed("\x1b[2;3H\x1b[X")).stateChanged());
    visible = terminal.images(0);
    try std.testing.expectEqual(@as(u16, 1), visible.placement(1).?.row);
    try std.testing.expectEqual(@as(u16, 8), visible.placement(1).?.col);
    try std.testing.expect((try terminal.feed("\x1b[1;7H\x1b[X")).stateChanged());
    visible = terminal.images(0);
    try std.testing.expect(visible.placement(1) == null);
    var none = visible.placementIterator();
    try std.testing.expect(none.next() == null);
    try std.testing.expectEqual(@as(usize, 2), visible.imageCount());
    try std.testing.expectEqual(content, visible.content_generation);
}

test "virtual parent's physical child matches geometry deletion at the canonical text anchor" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();
    try terminal.setCellPixelSize(10, 20);
    const placeholder = "\xf4\x8e\xbb\xae\xcc\x85\xcc\x85";
    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=T,f=32,s=1,v=1,i=42,p=3,U=1,C=1,q=2;AQIDBA==\x1b\\" ++
            "\x1b_Ga=t,f=32,s=1,v=1,i=43,q=2;AQIDBA==\x1b\\" ++
            "\x1b_Ga=p,i=43,p=4,P=42,Q=3,H=2,V=1,z=-7,q=2\x1b\\" ++
            "\x1b[2;3H\x1b[38;5;42;58;5;3m" ++ placeholder ++ "\x1b[0m",
    )).stateChanged());
    const positioned = terminal.images(0);
    try std.testing.expectEqual(@as(u16, 2), positioned.placement(1).?.row);
    try std.testing.expectEqual(@as(u16, 4), positioned.placement(1).?.col);
    const data_generation = positioned.content_generation;
    // One-based cursor-independent hit on the child's derived location.
    try std.testing.expect((try terminal.feed("\x1b_Ga=d,d=q,x=5,y=3,z=-7\x1b\\")).stateChanged());
    const after = terminal.images(0);
    try std.testing.expect(after.placement(0) == null);
    try std.testing.expectEqual(@as(usize, 2), after.imageCount());
    try std.testing.expectEqual(data_generation, after.content_generation);
    // The placeholder's virtual prototype still projects independently.
    var iterator = after.placementIterator();
    const remaining = iterator.next() orelse return error.MissingVirtualImage;
    try std.testing.expectEqual(@as(i32, -1), remaining.placement.z);
    try std.testing.expectEqual(@as(u32, 1), remaining.placement.image_id);
    try std.testing.expect(iterator.next() == null);
}

test "virtual parent's physical child obeys all six canonical geometry selectors" {
    const placeholder = "\xf4\x8e\xbb\xae\xcc\x85\xcc\x85";
    for ([_]struct { miss: []const u8, hit: []const u8, cursor: []const u8 = "" }{
        .{ .miss = "a=d,d=p,x=2,y=3", .hit = "a=d,d=p,x=5,y=3" },
        .{ .miss = "a=d,d=q,x=5,y=3,z=7", .hit = "a=d,d=q,x=5,y=3,z=-7" },
        .{ .miss = "a=d,d=x,x=2", .hit = "a=d,d=x,x=5" },
        .{ .miss = "a=d,d=y,y=2", .hit = "a=d,d=y,y=3" },
        .{ .miss = "a=d,d=z,z=7", .hit = "a=d,d=z,z=-7" },
        .{ .miss = "a=d,d=c", .hit = "a=d,d=c", .cursor = "\x1b[3;5H" },
    }) |case| {
        var terminal = try Terminal.init(std.testing.allocator, 4, 8);
        defer terminal.deinit();
        try terminal.setCellPixelSize(10, 20);
        try std.testing.expect((try terminal.feed(
            "\x1b_Ga=T,f=32,s=1,v=1,i=42,p=3,U=1,C=1,q=2;AQIDBA==\x1b\\" ++
                "\x1b_Ga=t,f=32,s=1,v=1,i=43,q=2;AQIDBA==\x1b\\" ++
                "\x1b_Ga=p,i=43,p=4,P=42,Q=3,H=2,V=1,z=-7,q=2\x1b\\" ++
                "\x1b[2;3H\x1b[38;5;42;58;5;3m" ++ placeholder ++ "\x1b[0m",
        )).stateChanged());
        const before = terminal.images(0);
        const initial_generation = before.generation;
        const decoded_generation = before.content_generation;
        var miss_buffer: [96]u8 = undefined;
        const first = try std.fmt.bufPrint(&miss_buffer, "\x1b_G{s}\x1b\\", .{case.miss});
        var hit_buffer: [96]u8 = undefined;
        const second = try std.fmt.bufPrint(&hit_buffer, "\x1b_G{s}\x1b\\", .{case.hit});
        try std.testing.expect(!(try terminal.feed(first)).stateChanged());
        try std.testing.expectEqual(initial_generation, terminal.images(0).generation);
        if (case.cursor.len != 0) try std.testing.expect((try terminal.feed(case.cursor)).stateChanged());
        try std.testing.expect((try terminal.feed(second)).stateChanged());
        const after = terminal.images(0);
        try std.testing.expectEqual(decoded_generation, after.content_generation);
        try std.testing.expectEqual(@as(usize, 2), after.imageCount());
        var iterator = after.placementIterator();
        const retained = iterator.next() orelse return error.MissingVirtualParent;
        try std.testing.expectEqual(@as(u32, 1), retained.placement.image_id);
        try std.testing.expect(iterator.next() == null);
    }
}

test "virtual parent Q selects the exact prototype while omitted Q selects the oldest" {
    var terminal = try Terminal.init(std.testing.allocator, 4, 8);
    defer terminal.deinit();
    try terminal.setCellPixelSize(1, 1);
    const placeholder = "\xf4\x8e\xbb\xae\xcc\x85\xcc\x85";
    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=T,f=32,s=1,v=1,i=42,p=3,U=1,C=1,q=2;AQIDBA==\x1b\\" ++
            "\x1b_Ga=p,i=42,p=7,U=1,C=1,q=2\x1b\\" ++
            "\x1b_Ga=t,f=32,s=1,v=1,i=43,q=2;AQIDBA==\x1b\\" ++
            "\x1b_Ga=p,i=43,p=4,P=42,Q=7,H=1,V=0,z=1,q=2\x1b\\" ++
            "\x1b_Ga=p,i=43,p=5,P=42,H=1,V=0,z=1,q=2\x1b\\" ++
            "\x1b[2;2H\x1b[38;5;42;58;5;3m" ++ placeholder ++ "\x1b[0m" ++
            "\x1b[3;5H\x1b[38;5;42;58;5;7m" ++ placeholder ++ "\x1b[0m",
    )).stateChanged());
    const observed = terminal.images(0);
    try std.testing.expectEqual(@as(usize, 2), observed.imageCount());
    // Physical slots: two virtual prototypes, then Q=7 and default Q=3.
    try std.testing.expect(observed.placement(0) == null);
    try std.testing.expect(observed.placement(1) == null);
    try std.testing.expectEqual(@as(u16, 2), observed.placement(2).?.row);
    try std.testing.expectEqual(@as(u16, 5), observed.placement(2).?.col);
    try std.testing.expectEqual(@as(u16, 1), observed.placement(3).?.row);
    try std.testing.expectEqual(@as(u16, 2), observed.placement(3).?.col);
    try std.testing.expect((try terminal.feed("\x1b_Ga=d,d=i,i=42,p=7\x1b\\")).stateChanged());
    const after = terminal.images(0);
    var iterator = after.placementIterator();
    var remaining_child: ?Terminal.ImagePlacement = null;
    while (iterator.next()) |projected| {
        if (projected.placement.image_id == 2) remaining_child = projected.placement;
    }
    try std.testing.expectEqual(@as(u16, 1), remaining_child.?.row);
    try std.testing.expectEqual(@as(u16, 2), remaining_child.?.col);
}

test "virtual parent image animation wakes only while matching text exposes the child" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    try terminal.setCellPixelSize(1, 1);
    const placeholder = "\xf4\x8e\xbb\xae\xcc\x85\xcc\x85";
    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=T,f=32,s=1,v=1,i=42,p=3,U=1,C=1,q=2;AQIDBA==\x1b\\" ++
            "\x1b_Ga=t,f=32,s=1,v=1,i=43,q=2;AQIDBA==\x1b\\" ++
            "\x1b_Ga=f,f=32,i=43,s=1,v=1,r=1,z=40,C=1,q=2;AP8A/w==\x1b\\" ++
            "\x1b_Ga=f,f=32,i=43,s=1,v=1,r=2,z=50,C=1,q=2;AAD//w==\x1b\\" ++
            "\x1b_Ga=a,i=43,s=3,q=2\x1b\\" ++
            "\x1b_Ga=p,i=43,p=4,P=42,Q=3,H=0,V=0,z=1,q=2\x1b\\",
    )).stateChanged());
    const before = terminal.serviceAnimations(100 * std.time.ns_per_ms);
    try std.testing.expect(!before.changed);
    try std.testing.expectEqual(@as(?u32, null), before.next_ms);
    try std.testing.expect((try terminal.feed("\x1b[2;3H\x1b[38;5;42;58;5;3m" ++ placeholder ++ "\x1b[0m")).stateChanged());
    const active = terminal.serviceAnimations(200 * std.time.ns_per_ms);
    try std.testing.expect(active.next_ms != null);
    try std.testing.expect((try terminal.feed("\x1b[2;3H\x1b[X")).stateChanged());
    const hidden = terminal.serviceAnimations(300 * std.time.ns_per_ms);
    try std.testing.expect(!hidden.changed);
    try std.testing.expectEqual(@as(?u32, null), hidden.next_ms);
}

test "virtual parent survives scrollback eviction and reanchors on new Unicode text" {
    var terminal = try Terminal.initWithHistory(std.testing.allocator, 3, 8, 2);
    defer terminal.deinit();
    try terminal.setCellPixelSize(10, 20);
    const placeholder = "\xf4\x8e\xbb\xae\xcc\x85\xcc\x85";
    const styled_placeholder = "\x1b[38;5;42;58;5;3m" ++ placeholder ++ "\x1b[0m";
    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=T,f=32,s=1,v=1,i=42,p=3,U=1,C=1,q=2;AQIDBA==\x1b\\" ++
            "\x1b_Ga=t,f=32,s=1,v=1,i=43,q=2;AQIDBA==\x1b\\" ++
            "\x1b_Ga=p,i=43,p=4,P=42,Q=3,H=1,V=0,z=1,q=2\x1b\\" ++
            "\x1b[2;2H" ++ styled_placeholder,
    )).stateChanged());
    const start = terminal.images(0);
    try std.testing.expectEqual(@as(u16, 1), start.placement(1).?.row);
    try std.testing.expectEqual(@as(u16, 2), start.placement(1).?.col);
    const decoded = start.content_generation;
    for (0..6) |_| try std.testing.expect((try terminal.feed("\x1b[3;1H\x1bD")).stateChanged());
    const evicted = terminal.images(0);
    try std.testing.expectEqual(@as(usize, 2), evicted.imageCount());
    try std.testing.expectEqual(@as(u16, 2), terminal.graphics.placement_count);
    try std.testing.expect(evicted.placement(1) == null);
    try std.testing.expectEqual(decoded, evicted.content_generation);

    // The text can appear again after old scrollback cells disappear.
    try std.testing.expect((try terminal.feed("\x1b[1;4H" ++ styled_placeholder)).stateChanged());
    const after = terminal.images(0);
    try std.testing.expectEqual(@as(u16, 2), terminal.graphics.placement_count);
    try std.testing.expectEqual(@as(u16, 0), after.placement(1).?.row);
    try std.testing.expectEqual(@as(u16, 4), after.placement(1).?.col);
    try std.testing.expectEqual(decoded, after.content_generation);
}

test "virtual-parent child uses the selected history viewport and survives text reflow" {
    var terminal = try Terminal.initWithHistory(std.testing.allocator, 3, 8, 8);
    defer terminal.deinit();
    try terminal.setCellPixelSize(10, 20);
    const placeholder = "\xf4\x8e\xbb\xae\xcc\x85\xcc\x85";
    const glyph = "\x1b[38;5;42;58;5;3m" ++ placeholder ++ "\x1b[0m";
    try std.testing.expect((try terminal.feed(
        "\x1b_Ga=T,f=32,s=1,v=1,i=42,p=3,U=1,C=1,q=2;AQIDBA==\x1b\\" ++
            "\x1b_Ga=t,f=32,s=1,v=1,i=43,q=2;AQIDBA==\x1b\\" ++
            "\x1b_Ga=p,i=43,p=4,P=42,Q=3,H=1,V=0,z=1,q=2\x1b\\" ++
            "\x1b[2;2H" ++ glyph,
    )).stateChanged());
    const data = terminal.images(0).content_generation;
    for (0..3) |_| try std.testing.expect((try terminal.feed("\x1b[3;1H\x1bD")).stateChanged());
    try std.testing.expect(terminal.images(0).placement(1) == null);
    const history = terminal.semanticView(0).history_count;
    try std.testing.expect(history >= 2);
    var found = false;
    var offset: u32 = 1;
    while (offset <= history) : (offset += 1) {
        const projected = terminal.images(offset);
        var iterator = projected.placementIterator();
        const child = iterator.next() orelse continue;
        const parent = iterator.next() orelse continue;
        try std.testing.expectEqual(parent.placement.row, child.placement.row);
        try std.testing.expectEqual(@as(u16, parent.placement.col + 1), child.placement.col);
        found = true;
        break;
    }
    try std.testing.expect(found);

    try terminal.resize(4, 5);
    try std.testing.expectEqual(data, terminal.images(0).content_generation);
    found = false;
    offset = 0;
    while (offset <= terminal.semanticView(0).history_count) : (offset += 1) {
        const projected = terminal.images(offset);
        var iterator = projected.placementIterator();
        const child = iterator.next() orelse continue;
        const parent = iterator.next() orelse continue;
        try std.testing.expectEqual(parent.placement.row, child.placement.row);
        try std.testing.expectEqual(@as(u16, parent.placement.col + 1), child.placement.col);
        found = true;
        break;
    }
    try std.testing.expect(found);
}

test "mode2048 repeated enable reports unknown pixels without any resize" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 7);
    defer terminal.deinit();
    const first = try terminal.feedAtServiceBoundary("\x1b[?2048hTAIL", 1);
    try std.testing.expectEqual(@as(usize, 8), first.consumed);
    try std.testing.expectEqualStrings("\x1b[48;3;7;0;0t", terminal.replyBytes());
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    try std.testing.expect((try terminal.feed("\x1b[?2048h")).stateChanged());
    try std.testing.expectEqualStrings("\x1b[48;3;7;0;0t", terminal.replyBytes());
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    try terminal.resize(4, 8);
    try std.testing.expectEqualStrings("\x1b[48;4;8;0;0t", terminal.replyBytes());
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    try std.testing.expect((try terminal.feed("\x1b[?2048l")).stateChanged());
    try terminal.resize(5, 9);
    try std.testing.expectEqualStrings("", terminal.replyBytes());
}

test "mode2048 grouped repeated enables preserve reply framing and all occurrences" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 4);
    defer terminal.deinit();
    try terminal.setCellPixelSize(11, 24);
    try std.testing.expect((try terminal.feed("\x1b G\x1b[?2048;2048h")).stateChanged());
    try std.testing.expectEqualStrings("\x9b48;2;4;48;44t\x9b48;2;4;48;44t", terminal.replyBytes());
}

test "mode2048 grouped enable failure leaves all modes and pending replies untouched" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 4);
    defer terminal.deinit();
    try std.testing.expect((try terminal.feed("\x1b[?25l")).stateChanged());
    const padding = try std.testing.allocator.alloc(u8, replies.max_bytes - 1);
    defer std.testing.allocator.free(padding);
    @memset(padding, 'p');
    try terminal.reply_buffer.append(padding);
    const before = terminal.semanticSequence();
    try std.testing.expectError(error.ReplyLimit, terminal.feed("\x1b[?25;2048h"));
    try std.testing.expect(!terminal.semanticView(0).cursor_visible);
    try std.testing.expect(!terminal.interactionState().inband_resize_notifications);
    try std.testing.expectEqualSlices(u8, padding, terminal.replyBytes());
    try std.testing.expectEqual(before, terminal.semanticSequence());
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    try std.testing.expect((try terminal.feed("\x1b[?25;2048h")).stateChanged());
    try std.testing.expect(terminal.semanticView(0).cursor_visible);
    try std.testing.expect(terminal.interactionState().inband_resize_notifications);
}

test "mode2048 enable allocation failure is transactional and reusable" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, initialResizeReportTransaction, .{});
}

fn initialResizeReportTransaction(allocator: std.mem.Allocator) !void {
    var terminal = try Terminal.init(allocator, 2, 4);
    defer terminal.deinit();
    try terminal.setCellPixelSize(11, 24);
    const before = terminal.interactionState();
    const sequence = terminal.semanticSequence();
    const enabled = terminal.feed("\x1b[?2048h") catch |failure| {
        try std.testing.expectEqualDeep(before, terminal.interactionState());
        try std.testing.expectEqual(sequence, terminal.semanticSequence());
        try std.testing.expectEqualStrings("", terminal.replyBytes());
        return failure;
    };
    try std.testing.expect(enabled.stateChanged());
    try std.testing.expect(terminal.interactionState().inband_resize_notifications);
    try std.testing.expectEqualStrings("\x1b[48;2;4;48;44t", terminal.replyBytes());
}

test "task progress survives fragments without notification or text mutation" {
    const sequence = "\x1b]9;4;1;65\x1b\\";
    for (0..sequence.len + 1) |split| {
        var terminal = try Terminal.init(std.testing.allocator, 2, 4);
        defer terminal.deinit();
        const first = try terminal.feed(sequence[0..split]);
        const second = try terminal.feed(sequence[split..]);
        try std.testing.expect(first.stateChanged() or second.stateChanged());
        try std.testing.expect(!first.mutations.text and !second.mutations.text);
        try std.testing.expectEqualDeep(Terminal.Progress{ .kind = .normal, .value = 65 }, terminal.taskProgress());
        try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
        const before = terminal.semanticSequence();
        try std.testing.expect(!(try terminal.feed(sequence)).stateChanged());
        try std.testing.expectEqual(before, terminal.semanticSequence());
        try std.testing.expect((try terminal.feed("\x1b]9;4;2\x07")).stateChanged());
        try std.testing.expectEqualDeep(Terminal.Progress{ .kind = .failure }, terminal.taskProgress());
        try std.testing.expect(!(try terminal.feed("\x1b]9;4;1;101\x07")).stateChanged());
        try std.testing.expectEqualDeep(Terminal.Progress{ .kind = .failure }, terminal.taskProgress());
        try std.testing.expect((try terminal.feed("\x1b]9;4;3\x07")).stateChanged());
        try std.testing.expectEqualDeep(Terminal.Progress{ .kind = .indeterminate }, terminal.taskProgress());
        try std.testing.expect((try terminal.feed("\x1b]9;4;4;30\x07")).stateChanged());
        try std.testing.expectEqualDeep(Terminal.Progress{ .kind = .paused, .value = 30 }, terminal.taskProgress());
        try std.testing.expect((try terminal.feed("\x1b]9;4;0\x07")).stateChanged());
        try std.testing.expectEqualDeep(Terminal.Progress{}, terminal.taskProgress());
        try std.testing.expect((try terminal.feed(sequence)).stateChanged());
        try std.testing.expect((try terminal.feed("\x1bc")).stateChanged());
        try std.testing.expectEqualDeep(Terminal.Progress{}, terminal.taskProgress());
    }
}

test "ordinary OSC9 notifications remain distinct from bounded retained progress" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 4);
    defer terminal.deinit();
    try std.testing.expect((try terminal.feed("\x1b]9;hello\x07")).stateChanged());
    try std.testing.expectEqual(@as(u16, 1), terminal.consequenceCount());
    try std.testing.expectEqualDeep(Terminal.Progress{}, terminal.taskProgress());
    try std.testing.expect((try terminal.feed("\x1b]9;4;1;42\x07")).stateChanged());
    try std.testing.expectEqual(@as(u16, 1), terminal.consequenceCount());
    const head = terminal.consequenceHead().?;
    try std.testing.expectEqualStrings("hello", head.notification.payload);
}

var service_boundary_test_relieved_id: u64 = 0;
var service_boundary_test_relief_calls: usize = 0;

fn serviceBoundaryTestConsumeHead(terminal: *Terminal) TerminalFeedError!void {
    const head = terminal.consequenceHead() orelse return error.ConsequencePressure;
    service_boundary_test_relieved_id = head.id();
    terminal.consumeConsequence(head.id()) catch return error.ConsequencePressure;
}

fn serviceBoundaryTestMustNotRelieve(_: *Terminal) TerminalFeedError!void {
    service_boundary_test_relief_calls += 1;
    return error.ConsequencePressure;
}

test "service boundary preserves reply consequence and unchanged-head cuts" {
    {
        var terminal = try Terminal.init(std.testing.allocator, 2, 24);
        defer terminal.deinit();
        const bytes = "ordinary text";
        const progress = try terminal.feedAtServiceBoundary(bytes, 1);
        try std.testing.expectEqual(bytes.len, progress.consumed);
        try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
    }
    {
        var terminal = try Terminal.init(std.testing.allocator, 2, 24);
        defer terminal.deinit();
        const progress = try terminal.feedAtServiceBoundary("A\x07TAIL", 1);
        try std.testing.expectEqual(@as(usize, 2), progress.consumed);
        try std.testing.expectEqual(@as(u16, 1), terminal.consequenceCount());
    }
    {
        var terminal = try Terminal.init(std.testing.allocator, 2, 24);
        defer terminal.deinit();
        const bytes = "\x1b[6nTAIL";
        const progress = try terminal.feedAtServiceBoundary(bytes, 1);
        try std.testing.expect(progress.consumed < bytes.len);
        try std.testing.expect(progress.summary.stateChanged());
        try std.testing.expectEqualStrings("\x1b[1;1R", terminal.replyBytes());
        try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
    }
    {
        var terminal = try Terminal.init(std.testing.allocator, 2, 24);
        defer terminal.deinit();
        try std.testing.expect((try terminal.feed("\x07")).stateChanged());
        const before = terminal.consequenceHead().?.id();
        const progress = try terminal.feedAtServiceBoundary("AB", 1);
        try std.testing.expectEqual(@as(usize, 2), progress.consumed);
        try std.testing.expectEqual(@as(u16, 1), terminal.consequenceCount());
        try std.testing.expectEqual(before, terminal.consequenceHead().?.id());
        const notification = "\x1b]9;message\x07";
        const appended = try terminal.feedAtServiceBoundary(notification ++ "TAIL", 2);
        try std.testing.expectEqual(notification.len, appended.consumed);
        try std.testing.expectEqual(@as(u16, 2), terminal.consequenceCount());
        try std.testing.expectEqual(before, terminal.consequenceHead().?.id());
    }
}

test "service boundary stops at every retained consequence family" {
    const prefixes = [_]struct { bytes: []const u8, kind: std.meta.Tag(Terminal.Consequence) }{
        .{ .bytes = "\x07", .kind = .bell },
        .{ .bytes = "\x1b]52;c;b2xk\x07", .kind = .clipboard },
        .{ .bytes = "\x1b]9;message\x07", .kind = .notification },
        .{ .bytes = "\x1b]22;pointer\x07", .kind = .pointer_shape },
        .{ .bytes = "\x1b]5113;first\x1b\\", .kind = .file_transfer },
        .{ .bytes = "\x1b]72;t=q:i=1\x1b\\", .kind = .drag_drop },
        .{ .bytes = "\x1b[1t", .kind = .container },
        .{ .bytes = "\x1b[?996n", .kind = .color_preference_query },
        .{ .bytes = "\x1b[0i", .kind = .media_copy },
        .{ .bytes = "\x1c", .kind = .legacy_control },
        .{ .bytes = "\x1bP+pA\x1b\\", .kind = .dcs },
        .{ .bytes = "\x1b^opaque\x1b\\", .kind = .string_control },
    };
    for (prefixes) |prefix| {
        var terminal = try Terminal.init(std.testing.allocator, 2, 24);
        defer terminal.deinit();
        var bytes: [64]u8 = undefined;
        const input_bytes = try std.fmt.bufPrint(&bytes, "{s}TAIL", .{prefix.bytes});
        const progress = try terminal.feedAtServiceBoundary(input_bytes, 1);
        try std.testing.expectEqual(prefix.bytes.len, progress.consumed);
        try std.testing.expect(progress.summary.stateChanged());
        try std.testing.expectEqual(@as(u16, 1), terminal.consequenceCount());
        try std.testing.expectEqual(@as(u64, 1), terminal.consequenceHead().?.id());
        try std.testing.expectEqual(prefix.kind, std.meta.activeTag(terminal.consequenceHead().?));
    }
}

test "service boundary detects equal-count head replacement after pressure relief" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 24);
    defer terminal.deinit();
    for (0..32) |_| try std.testing.expect((try terminal.feed("\x07")).stateChanged());
    try std.testing.expectEqual(@as(u16, 32), terminal.consequenceCount());
    const old_head = terminal.consequenceHead().?.id();
    service_boundary_test_relieved_id = 0;
    const progress = try terminal.feedAtServiceBoundaryRelievingConsequences(
        "\x07TAIL",
        1,
        serviceBoundaryTestConsumeHead,
    );
    try std.testing.expect(progress.consequence_pressure_relieved);
    try std.testing.expectEqual(old_head, service_boundary_test_relieved_id);
    try std.testing.expectEqual(@as(usize, 1), progress.consumed);
    try std.testing.expectEqual(@as(u16, 32), terminal.consequenceCount());
    const new_head = terminal.consequenceHead().?.id();
    try std.testing.expectEqual(old_head + 1, new_head);
    try terminal.consumeConsequence(new_head);
    try std.testing.expectEqual(old_head + 2, terminal.consequenceHead().?.id());
}

test "empty service boundary never invokes pressure relief" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 24);
    defer terminal.deinit();
    service_boundary_test_relief_calls = 0;
    const bytes = "ordinary text with no caller work";
    const progress = try terminal.feedAtServiceBoundaryRelievingConsequences(
        bytes,
        1,
        serviceBoundaryTestMustNotRelieve,
    );
    try std.testing.expectEqual(bytes.len, progress.consumed);
    try std.testing.expect(!progress.consequence_pressure_relieved);
    try std.testing.expectEqual(@as(usize, 0), service_boundary_test_relief_calls);
    try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
    try std.testing.expect(terminal.consequenceHead() == null);
    try std.testing.expectEqualStrings("", terminal.replyBytes());
}

test "synchronized release fact survives every feed split and reports actual transitions" {
    const Case = struct { bytes: []const u8, ended: bool, held: bool };
    const cases = [_]Case{
        .{ .bytes = "\x1b[?2026hA\x1b[?2026l", .ended = true, .held = false },
        .{ .bytes = "\x1b[?25;2026hA\x1b[?25;2026l", .ended = true, .held = false },
        .{ .bytes = "\x1bP=1s\x1b\\A\x1bP=2s\x1b\\", .ended = true, .held = false },
        .{ .bytes = "\x1bP=1s\x1b\\A\x1b[?2026l", .ended = true, .held = false },
        .{ .bytes = "\x1b[?2026hA\x1b[?2026l\x1b[?2026hB", .ended = true, .held = true },
        .{ .bytes = "\x1b[?2026hA\x1b[?2026l\x1b[?2026hB\x1b[?2026l", .ended = true, .held = false },
        .{ .bytes = "\x1b[?2026hA\x1b[?2026h", .ended = false, .held = true },
        .{ .bytes = "A\x1b[?2026l", .ended = false, .held = false },
        .{ .bytes = "A\x1bP=2s\x1b\\", .ended = false, .held = false },
        .{ .bytes = "\x1b[?2026hA\x1bc", .ended = true, .held = false },
    };
    for (cases) |case| {
        for (0..case.bytes.len + 1) |split| {
            var terminal = try Terminal.initWithHistory(std.testing.allocator, 2, 24, 2);
            defer terminal.deinit();
            const first = try terminal.feed(case.bytes[0..split]);
            const second = try terminal.feed(case.bytes[split..]);
            try std.testing.expectEqual(case.ended, first.synchronized_output.ended or second.synchronized_output.ended);
            try std.testing.expectEqual(case.held, terminal.synchronizedOutput());
            // The fact belongs to this feed, not the Terminal's retained state.
            try std.testing.expect(!(try terminal.feed("")).synchronized_output.ended);
        }
    }
}

test "service boundary preserves each synchronized release cut across every split" {
    const cases = [_][]const u8{
        "\x1b[?2026hA\x1b[?2026l",
        "\x1b[?25;2026hA\x1b[?25;2026l",
        "\x1bP=1s\x1b\\A\x1bP=2s\x1b\\",
        "\x1b[?2026hA\x1bc",
    };
    const tail = "\x1b[?2026hB";
    for (cases) |frame| {
        const bytes = try std.mem.concat(std.testing.allocator, u8, &.{ frame, tail });
        defer std.testing.allocator.free(bytes);
        for (0..bytes.len + 1) |split| {
            var terminal = try Terminal.initWithHistory(std.testing.allocator, 2, 24, 2);
            defer terminal.deinit();
            var offset: usize = 0;
            var releases: u8 = 0;
            while (offset < bytes.len) {
                const limit = if (offset < split) split else bytes.len;
                const progress = try terminal.feedAtServiceBoundary(bytes[offset..limit], 1);
                try std.testing.expect(progress.consumed > 0);
                offset += progress.consumed;
                if (progress.summary.synchronized_output.ended) {
                    releases += 1;
                    try std.testing.expectEqual(frame.len, offset);
                    try std.testing.expect(!terminal.synchronizedOutput());
                    try std.testing.expect(!progress.summary.synchronized_output.trailing_effect);
                }
            }
            try std.testing.expectEqual(@as(u8, 1), releases);
            try std.testing.expect(terminal.synchronizedOutput());
            try std.testing.expectEqual(@as(u21, 'B'), terminal.semanticView(0).cellAt(0, if (frame[frame.len - 1] == 'c') 0 else 1));
        }
    }
    var terminal = try Terminal.initWithHistory(std.testing.allocator, 2, 24, 2);
    defer terminal.deinit();
    const no_op = "A\x1b[?2026l\x1bP=2s\x1b\\B";
    const progress = try terminal.feedAtServiceBoundary(no_op, 1);
    try std.testing.expectEqual(no_op.len, progress.consumed);
    try std.testing.expect(!progress.summary.synchronized_output.ended);
}

test "synchronized release remains observable across reply service boundaries" {
    var terminal = try Terminal.initWithHistory(std.testing.allocator, 2, 24, 2);
    defer terminal.deinit();
    const bytes = "\x1b[?2026hA\x1b[6n\x1b[?2026l";
    const query = try terminal.feedAtServiceBoundary(bytes, 1);
    try std.testing.expect(query.consumed < bytes.len);
    try std.testing.expect(!query.summary.synchronized_output.ended);
    try std.testing.expect(terminal.synchronizedOutput());
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    const release = try terminal.feedAtServiceBoundary(bytes[query.consumed..], 2);
    try std.testing.expectEqual(bytes.len, query.consumed + release.consumed);
    try std.testing.expect(release.summary.synchronized_output.ended);
    try std.testing.expect(!terminal.synchronizedOutput());
}

test "synchronized progress preserves ordered tail effects across every split" {
    const Case = struct { suffix: []const u8, tail: bool };
    const frame = "\x1b[?2026hA\x1b[?2026l";
    const cases = [_]Case{
        .{ .suffix = "", .tail = false },
        .{ .suffix = "\x00", .tail = false },
        .{ .suffix = "\x1b[?2026l", .tail = false },
        .{ .suffix = "RAW_PART", .tail = true },
        .{ .suffix = "\r", .tail = true },
        .{ .suffix = "\n\n", .tail = true },
        // Queries remain serviced normally; their reply effect conservatively
        // leaves the exact-end fast path rather than requiring special policy.
        .{ .suffix = "\x1b[6n", .tail = true },
        .{ .suffix = "\x1b[?2026hB", .tail = true },
        .{ .suffix = "RAW\x1b[?2026hB\x1b[?2026l", .tail = false },
        .{ .suffix = "\x1b[6nRAW\x1bP=1s\x1b\\B\x1bP=2s\x1b\\", .tail = false },
    };
    for (cases) |case| {
        var buffer: [128]u8 = undefined;
        @memcpy(buffer[0..frame.len], frame);
        @memcpy(buffer[frame.len..][0..case.suffix.len], case.suffix);
        const bytes = buffer[0 .. frame.len + case.suffix.len];
        for (0..bytes.len + 1) |split| {
            var terminal = try Terminal.initWithHistory(std.testing.allocator, 2, 24, 2);
            defer terminal.deinit();
            var progress = (try terminal.feed(bytes[0..split])).synchronized_output;
            progress.merge((try terminal.feed(bytes[split..])).synchronized_output);
            try std.testing.expect(progress.ended);
            try std.testing.expectEqual(case.tail, progress.trailing_effect);
        }
        var terminal = try Terminal.initWithHistory(std.testing.allocator, 2, 24, 2);
        defer terminal.deinit();
        var progress: Terminal.SynchronizedOutputProgress = .{};
        for (bytes) |byte| progress.merge((try terminal.feed(&.{byte})).synchronized_output);
        try std.testing.expect(progress.ended);
        try std.testing.expectEqual(case.tail, progress.trailing_effect);
    }
}

test "post-release pending-wrap cancellation is a trailing semantic effect" {
    const frame = "\x1bP=1s\x1b\\A\x1bP=2s\x1b\\";
    // DECOM clears pending wrap before setDecMode performs its final cleanup;
    // repeated DECAWM-off and grouped/restored modes use the same owner.
    const tails = [_][]const u8{ "\x1b[?6l", "\x1b[?7l", "\x1b[?6;7l", "\x1b[?6s\x1b[?6r" };
    for (tails) |tail| {
        var buffer: [96]u8 = undefined;
        @memcpy(buffer[0..frame.len], frame);
        @memcpy(buffer[frame.len..][0..tail.len], tail);
        const bytes = buffer[0 .. frame.len + tail.len];
        for (0..bytes.len + 1) |split| {
            var terminal = try Terminal.initWithHistory(std.testing.allocator, 2, 1, 2);
            defer terminal.deinit();
            var progress = (try terminal.feed(bytes[0..split])).synchronized_output;
            progress.merge((try terminal.feed(bytes[split..])).synchronized_output);
            try std.testing.expect(progress.ended);
            try std.testing.expect(progress.trailing_effect);
            try std.testing.expect(!terminal.screen_state.activeConst().wrap_pending);
        }
    }
    var terminal = try Terminal.initWithHistory(std.testing.allocator, 2, 1, 2);
    defer terminal.deinit();
    const complete = try terminal.feed(frame);
    try std.testing.expect(complete.synchronized_output.ended);
    try std.testing.expect(!complete.synchronized_output.trailing_effect);
    try std.testing.expect(terminal.screen_state.activeConst().wrap_pending);
    const tail = try terminal.feed("\x1b[?6l");
    try std.testing.expect(tail.mutations.cursor);
    try std.testing.expect(tail.stateChanged());
    try std.testing.expect(tail.synchronized_output.trailing_effect);
}

test "ASCII row prefixes preserve fragmented feed semantics cursor identities and retained payloads" {
    const scalar_limit = @import("scalar_storage.zig").maximum_scalars;
    const modes = [_][]const u8{
        "",                  "\x1b[4h",                                "\x1b[?7l",        "\x1b[?1049h",
        "\x1b[2;3r\x1b[?6h", "\x1b[?69h\x1b[2;6s",                     "\x1b(0",          "\x1b)0\x0e",
        "\x1b*0\x1bN",       "\x1b[?2026h",                            "\x1b[2;1H\x1b#6", "\x1b]66;s=2:w=2;XY\x1b\\",
        "a\xcc\x81\r",       "\x1b]8;;https://example.invalid/\x1b\\", "\xe4",            "\x1b[",
        "\x1b]2;pending",
    };
    const payload = "abCDEFGHIJK\r\nopqé中á👩🏽‍💻🇿🇦❤️xyz\r\n\xc2\x9c\xed\xa0\x80\xf4\x90\x80\x80\x1b[6n\x1b[?2026l0123456789\r\n";
    for (modes) |mode| {
        var direct = try Terminal.initWithHistory(std.testing.allocator, 3, 7, 8);
        defer direct.deinit();
        var fragmented = try Terminal.initWithHistory(std.testing.allocator, 3, 7, 8);
        defer fragmented.deinit();
        try std.testing.expectEqualDeep(try fragmented.feed("\x1b[1;38;5;196m"), try direct.feed("\x1b[1;38;5;196m"));
        try std.testing.expectEqualDeep(try fragmented.feed(mode), try direct.feed(mode));
        for (0..3) |_| {
            const before = MutationObservation.capture(&fragmented);
            var expected = TerminalFeedSummary{ .mutations = .{} };
            for (payload) |byte| {
                const part = try fragmented.feedAt(&.{byte}, 77);
                var mutations = part.mutations;
                // Cursor and viewport describe net state over one feed boundary.
                mutations.cursor = false;
                mutations.viewport = false;
                expected.mutations.merge(mutations);
                expected.synchronized_output.merge(part.synchronized_output);
            }
            before.mergeInto(MutationObservation.capture(&fragmented), &expected.mutations);
            try std.testing.expectEqualDeep(expected, try direct.feedAt(payload, 77));
            const actual = direct.screen_state.activeConst();
            const reference = fragmented.screen_state.activeConst();
            try std.testing.expectEqualDeep(reference.cursor, actual.cursor);
            try std.testing.expectEqual(reference.wrap_pending, actual.wrap_pending);
            try std.testing.expectEqualDeep(reference.last_graphic, actual.last_graphic);
            try std.testing.expectEqual(reference.next_row_generation, actual.next_row_generation);
            // Derived span precision may differ; canonical generation allocation must not.
            for (reference.row_metadata.?, actual.row_metadata.?) |expected_metadata, actual_metadata|
                try std.testing.expectEqual(expected_metadata.generation, actual_metadata.generation);
            try std.testing.expectEqualDeep(fragmented.charset, direct.charset);
            try std.testing.expectEqualSlices(u8, fragmented.replyBytes(), direct.replyBytes());
            for (0..3) |row| {
                for (0..7) |col| {
                    const r: u16 = @intCast(row);
                    const c: u16 = @intCast(col);
                    try std.testing.expectEqualDeep(reference.cellInfoAt(r, c), actual.cellInfoAt(r, c));
                    var a: [scalar_limit]u32 = undefined;
                    var b: [scalar_limit]u32 = undefined;
                    try std.testing.expectEqualSlices(u32, reference.cellScalarsAt(r, c, &a), actual.cellScalarsAt(r, c, &b));
                }
            }
            try std.testing.expectEqual(reference.historyCount(), actual.historyCount());
            try std.testing.expectEqual(reference.historyRowBase(), actual.historyRowBase());
            for (0..actual.historyCount()) |row| {
                for (0..7) |col|
                    try std.testing.expectEqualDeep(reference.historyCellAt(@intCast(row), @intCast(col)), actual.historyCellAt(@intCast(row), @intCast(col)));
            }
        }
    }
}

test "ground ASCII and Unicode prefixes preserve exact reply and synchronized service boundaries" {
    for ([_][]const u8{ "\x1b[6n", "\x1b[?2026l" }) |boundary| {
        var terminal = try Terminal.initWithHistory(std.testing.allocator, 3, 7, 8);
        defer terminal.deinit();
        try std.testing.expect((try terminal.feed("\x1b[?2026h")).stateChanged());
        var payload_buffer: std.ArrayList(u8) = .empty;
        defer payload_buffer.deinit(std.testing.allocator);
        const prefix = "🦊🇿🇦é中abcdefghijklmnop";
        try payload_buffer.appendSlice(std.testing.allocator, prefix);
        try payload_buffer.appendSlice(std.testing.allocator, boundary);
        try payload_buffer.appendSlice(std.testing.allocator, "remaining");
        const progress = try terminal.feedAtServiceBoundary(payload_buffer.items, 77);
        try std.testing.expectEqual(prefix.len + boundary.len, progress.consumed);
        try std.testing.expect(progress.summary.mutations.text);
        if (std.mem.eql(u8, boundary, "\x1b[6n"))
            try std.testing.expect(terminal.replyBytes().len != 0)
        else
            try std.testing.expect(progress.summary.synchronized_output.ended);
    }
}

test "semantic row borrow matches copied cells through ring history alternate and resize" {
    var terminal = try Terminal.initWithHistory(std.testing.allocator, 2, 4, 8);
    defer terminal.deinit();
    try std.testing.expect((try terminal.feed("abcd\r\nefgh\r\nijkl")).stateChanged());
    const live = terminal.semanticView(0);
    try std.testing.expect(live.history_count > 0);
    for (0..live.rows) |row| {
        const cells = live.rowCells(@intCast(row)).?;
        try std.testing.expectEqual(@as(usize, live.cols), cells.len);
        for (cells, 0..) |cell, col|
            try std.testing.expectEqualDeep(live.cellInfoAt(@intCast(row), @intCast(col)), cell);
    }
    try std.testing.expect(live.rowCells(live.rows) == null);
    const history = terminal.semanticView(1);
    try std.testing.expect(history.rowCells(0) == null);
    try std.testing.expect(history.rowCells(1) != null);
    try std.testing.expect((try terminal.feed("\x1b[?1049h界")).stateChanged());
    const alternate = terminal.semanticView(1);
    const cells = alternate.rowCells(0).?;
    try std.testing.expectEqual(@as(u32, 0x754c), cells[0].codepoint);
    try std.testing.expectEqual(@as(u8, 1), cells[1].x);
    try terminal.resize(3, 6);
    const resized = terminal.semanticView(0);
    for (0..resized.rows) |row| {
        const current = resized.rowCells(@intCast(row)).?;
        try std.testing.expectEqual(@as(usize, 6), current.len);
        for (current, 0..) |cell, col|
            try std.testing.expectEqualDeep(resized.cellInfoAt(@intCast(row), @intCast(col)), cell);
    }
}

test "content identity survives cursor movement and output bracketing but retains every content cut" {
    var terminal = try Terminal.initWithHistory(std.testing.allocator, 3, 8, 8);
    defer terminal.deinit();
    // zig-audit: acknowledge discard
    // reason: This proof observes canonical identities; the per-feed summary is independently covered.
    _ = try terminal.feed("ABCDEFGH\x1b[2;1Hijklmnop");
    const content = terminal.contentSequence();
    const semantic = terminal.semanticSequence();
    for ([_][]const u8{
        "\x1b[1;3H",   "\x1b[3 q",  "\x1b[?25l",   "\x1b[?25h",
        "\x1b[?2026h", "\x1b[2;4H", "\x1b[?2026l", "\x1b[?2026h\x1b[1;2H\x1b[?2026l",
    }) |bytes| {
        // zig-audit: acknowledge discard
        // reason: This proof observes canonical identities; the per-feed summary is independently covered.
        _ = try terminal.feed(bytes);
        try std.testing.expectEqual(content, terminal.observation().contentSequence());
    }
    try std.testing.expect(terminal.semanticSequence() > semantic);
    // A cursor-only tail cannot erase an unseen cell/color/geometry/alternate cut.
    for ([_][]const u8{
        "Z",             "\x1b[2K",         "\x1b]4;1;#102030\x07",
        "\x1b[?2026;5h", "\x1b[?5l",        "\x1b[?1049h",
        "\x1b[?1049l",   "\x1b[1;1H\x1b#6", "\x1bc",
    }) |bytes| {
        const before = terminal.contentSequence();
        // zig-audit: acknowledge discard
        // reason: This proof observes canonical identities; the per-feed summary is independently covered.
        _ = try terminal.feed(bytes);
        const after = terminal.contentSequence();
        try std.testing.expect(after > before);
        // zig-audit: acknowledge discard
        // reason: This proof observes canonical identities; the per-feed summary is independently covered.
        _ = try terminal.feed("\x1b[2;2H");
        try std.testing.expectEqual(after, terminal.contentSequence());
    }
    const before = terminal.contentSequence();
    try terminal.resize(4, 10);
    try std.testing.expect(terminal.contentSequence() > before);
}

test "selected text preflights the byte limit and allocates one exact owned result" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 80);
    defer terminal.deinit();
    try std.testing.expect((try terminal.feed("alpha😀")).stateChanged());
    const range: Terminal.TextRange = .{ .start = .{ .row = 0, .col = 0 }, .end = .{ .row = 0, .col = 5 } };
    try std.testing.expectError(error.TextLimit, terminal.copyText(std.testing.failing_allocator, range, 8));
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1, .resize_fail_index = 0 });
    const bytes = try terminal.copyText(failing.allocator(), range, 9);
    defer failing.allocator().free(bytes);
    try std.testing.expectEqualStrings("alpha😀", bytes);
    try std.testing.expectEqual(@as(usize, 1), failing.alloc_index);
    try std.testing.expectEqual(@as(usize, 9), failing.allocated_bytes);
}

test "ordinary ASCII spans remain exact through TUI edits and skipped ring revolutions" {
    const Proof = struct {
        fn feed(terminal: *Terminal, reference: *Terminal, bytes: []const u8) !void {
            var before_background: [2][4]?u64 = undefined;
            for ([_]*const Screen{ &terminal.screen_state.primary, &terminal.screen_state.alternate }, 0..) |screen, bank| {
                std.debug.assert(screen.rows <= 4);
                for (0..screen.rows) |row| before_background[bank][row] = screen.rowBackgroundGeneration(@intCast(row));
            }
            // zig-audit: acknowledge discard
            // reason: The reference-model proof compares canonical cells, cache truths and BG witnesses after each feed; the transient summary is not its oracle.
            _ = try terminal.feed(bytes);
            for ([_]*const Screen{ &reference.screen_state.primary, &reference.screen_state.alternate }, [_]*const Screen{ &terminal.screen_state.primary, &terminal.screen_state.alternate }, 0..) |before, after, bank| {
                for (0..after.rows) |row| {
                    const identity = before_background[bank][row] orelse continue;
                    if (after.rowBackgroundGeneration(@intCast(row)) != identity) continue;
                    for (0..after.cols) |col| {
                        const old = before.cellInfoAt(@intCast(row), @intCast(col)).attrs;
                        const current = after.cellInfoAt(@intCast(row), @intCast(col)).attrs;
                        try std.testing.expectEqual(old.reverse, current.reverse);
                        try std.testing.expectEqualDeep(if (old.reverse) old.fg else old.bg, if (current.reverse) current.fg else current.bg);
                    }
                }
            }
            // Disable every cached write qualification in the reference before
            // every byte. The old ordinary-cell replacement lane remains the oracle.
            for (bytes) |byte| {
                for ([_]*Screen{ &reference.screen_state.primary, &reference.screen_state.alternate }) |screen| {
                    if (screen.row_metadata) |metadata| for (metadata) |*row| {
                        row.ascii.end = 0;
                        row.ordinary.end = 0;
                        row.background.end = 0;
                    };
                }
                // zig-audit: acknowledge discard
                // reason: The per-byte reference oracle is checked by its resulting full screen, including generations and history.
                _ = try reference.feed(&.{byte});
            }
            for ([_]*const Screen{ &reference.screen_state.primary, &reference.screen_state.alternate }, [_]*const Screen{ &terminal.screen_state.primary, &terminal.screen_state.alternate }) |expected, actual| {
                try std.testing.expectEqualDeep(expected.cursor, actual.cursor);
                try std.testing.expectEqual(expected.wrap_pending, actual.wrap_pending);
                try std.testing.expectEqualDeep(expected.last_graphic, actual.last_graphic);
                try std.testing.expectEqual(expected.next_row_generation, actual.next_row_generation);
                try std.testing.expectEqual(expected.historyCount(), actual.historyCount());
                for (0..actual.rows) |row| {
                    const r: u16 = @intCast(row);
                    try std.testing.expectEqual(expected.rowGeneration(r), actual.rowGeneration(r));
                    try std.testing.expectEqual(expected.lineGeometry(r), actual.lineGeometry(r));
                    try std.testing.expectEqual(expected.rowWrapped(r), actual.rowWrapped(r));
                    for (0..actual.cols) |col| {
                        const c: u16 = @intCast(col);
                        var expected_scalars: [@import("scalar_storage.zig").maximum_scalars]u32 = undefined;
                        var actual_scalars: [@import("scalar_storage.zig").maximum_scalars]u32 = undefined;
                        try std.testing.expectEqualDeep(expected.cellInfoAt(r, c), actual.cellInfoAt(r, c));
                        try std.testing.expectEqualSlices(u32, expected.cellScalarsAt(r, c, &expected_scalars), actual.cellScalarsAt(r, c, &actual_scalars));
                    }
                }
                for (0..actual.historyCount()) |row| for (0..actual.cols) |col| {
                    try std.testing.expectEqualDeep(expected.historyCellAt(@intCast(row), @intCast(col)), actual.historyCellAt(@intCast(row), @intCast(col)));
                };
            }
            try check(terminal);
        }
        fn check(terminal: *const Terminal) !void {
            for ([_]*const Screen{ &terminal.screen_state.primary, &terminal.screen_state.alternate }) |screen| {
                const metadata = screen.row_metadata orelse continue;
                const cells = screen.cells orelse continue;
                for (metadata, 0..) |row, physical| {
                    const span = row.ascii;
                    if (span.start < span.end) {
                        try std.testing.expect(span.end <= screen.cols);
                        for (span.start..span.end) |col| {
                            const cell = cells[physical * screen.cols + col];
                            var expected = Screen.default_cell;
                            if (!span.erased) expected.codepoint = cell.codepoint;
                            expected.attrs = span.attrs;
                            try std.testing.expectEqualDeep(expected, cell);
                        }
                    }
                    const ordinary_span = row.ordinary;
                    if (ordinary_span.start < ordinary_span.end) {
                        try std.testing.expect(ordinary_span.end <= screen.cols);
                        for (ordinary_span.start..ordinary_span.end) |col| {
                            const cell = cells[physical * screen.cols + col];
                            var expected = Screen.default_cell;
                            expected.codepoint = cell.codepoint;
                            expected.attrs = cell.attrs;
                            try std.testing.expectEqualDeep(expected, cell);
                        }
                    }
                    const background = row.background;
                    if (background.start < background.end) {
                        try std.testing.expect(background.end <= screen.cols);
                        for (background.start..background.end) |col| {
                            const cell = cells[physical * screen.cols + col];
                            const color = if (cell.attrs.reverse) cell.attrs.fg else cell.attrs.bg;
                            const source = @as(u64, color.value) | (@as(u64, @backingInt(color.kind)) << 32) |
                                (@as(u64, @intFromBool(cell.attrs.reverse)) << 40);
                            try std.testing.expectEqual(background.source, source);
                            var ordinary = Screen.default_cell;
                            ordinary.codepoint = cell.codepoint;
                            ordinary.attrs = cell.attrs;
                            try std.testing.expectEqualDeep(ordinary, cell);
                        }
                    }
                }
            }
        }
    };
    const edits = [_][]const u8{
        "\x1b[44m\x1b[2J\x1b[0m\x1b[3;1H", "\n\n\n",                                             "\rABCDEFGH",                                               "\rabcdefgh",
        "\x1b[1;1H\x1b[31;44mABCD",        "\r\x1b[32mWXYZ",                                     "\x1b[3G\x1b[K",                                            "\x1b[2K",
        "\x1b[1m0123\r\x1b[22m4567",       "\x1b[2G\x1b[2@",                                     "\x1b[2P",                                                  "\x1b[3X",
        "\x1b[2;1H\x1b[L",                 "\x1b[M",                                             "\x1b[2;3r\n\n\n",                                          "\x1b[r\x1bM",
        "\x1b[1;1H\x1b#6",                 "ABC",                                                "\x1b#5\rDEF",                                              "\x1b[?1049hTEST",
        "\x1b[?1049l",                     "\x1b[1;1Ha\xcc\x81\xcc\x82\xcc\x83\xcc\x84\xcc\x85", "\r1234",                                                   "\xe4\xb8\xad\xe6\x96\x87",
        "\rabcdefgh",                      "\xe2\x9d\xa4\xef\xb8\x8f",                           "\rABCDEFGH",                                               "\x1b]66;s=2:w=2;XY\x1b\\",
        "\x1b[2J",                         "\x1b[1\"qPROTECTED\x1b[0\"q",                        "\x1b[?2J",                                                 "\x1bVISO\x1bW",
        "\x1b[2J",                         "\x1b[7mREVERSE\r\x1b[27mNORMAL",                     "\x1b]8;;https://example.invalid/\x1b\\LINK\x1b]8;;\x1b\\", "\x1b[2J",
        "\x1b[?69h\x1b[2;7s\x1b[2;3r",     "\x1b[1;1HABCDEFGH\nIJKLMNOP",                        "\x1b[?69l\x1b[r",                                          "\x1b[65;1;1;2;4$x",
        "\x1b[1;1;2;4$z",                  "\x1b[1;1;2;4${",                                     "\x1b[1;1;2;4;1;2;2;1$v",                                   "\x1b[1;1;2;4;31;44$r",
        "\x1b[1;1;2;4;7$t",                "\x1b[1;1H\x1b[2'~",                                  "\x1b[2'}",                                                 "\x1bc",
    };
    for ([_]u16{ 0, 8 }) |history| {
        var terminal = try Terminal.initWithHistory(std.testing.allocator, 3, 8, history);
        defer terminal.deinit();
        var reference = try Terminal.initWithHistory(std.testing.allocator, 3, 8, history);
        defer reference.deinit();
        try Proof.check(&terminal);
        for (edits) |edit| {
            try Proof.feed(&terminal, &reference, edit);
        }
        for ([_][2]u16{ .{ 4, 11 }, .{ 1, 1 }, .{ 3, 8 } }) |size| {
            try terminal.resize(size[0], size[1]);
            try reference.resize(size[0], size[1]);
            try Proof.check(&terminal);
            for (edits) |edit| {
                try Proof.feed(&terminal, &reference, edit);
            }
        }
        var random = std.Random.DefaultPrng.init(0x7370616e);
        for (0..512) |_| {
            const edit = edits[random.random().uintLessThan(usize, edits.len)];
            try Proof.feed(&terminal, &reference, edit);
        }
    }
}

test "BG spans preserve independent witnesses through foreground rewrites and matching erasure" {
    var terminal = try Terminal.initWithHistory(std.testing.allocator, 3, 8, 8);
    defer terminal.deinit();
    // zig-audit: acknowledge discard
    // reason: This feed establishes the blue background witness that the following assertions inspect.
    _ = try terminal.feed("\x1b[44mABCDEFGH");
    const before = terminal.semanticView(0).rowBackgroundGeneration(0).?;
    const full_before = terminal.semanticView(0).rowGeneration(0).?;
    // zig-audit: acknowledge discard
    // reason: The assertion tests unchanged background identity after a foreground-only rewrite.
    _ = try terminal.feed("\r\x1b[31mabcdefgh");
    try std.testing.expectEqual(before, terminal.semanticView(0).rowBackgroundGeneration(0).?);
    try std.testing.expect(full_before != terminal.semanticView(0).rowGeneration(0).?);
    // zig-audit: acknowledge discard
    // reason: The assertion verifies that the background witness survives matching erase semantics.
    _ = try terminal.feed("\x1b[2K");
    try std.testing.expectEqual(before, terminal.semanticView(0).rowBackgroundGeneration(0).?);
    try std.testing.expectEqual(before, terminal.observation().semanticView(0).rowBackgroundGeneration(0).?);
    // zig-audit: acknowledge discard
    // reason: The following witness comparison verifies the reversed background changed.
    _ = try terminal.feed("\r\x1b[7mABCDEFGH");
    const reversed = terminal.semanticView(0).rowBackgroundGeneration(0).?;
    try std.testing.expect(before != reversed);
    // zig-audit: acknowledge discard
    // reason: The following assertion verifies the background witness changes on the next color transition.
    _ = try terminal.feed("\r\x1b[32mABCDEFGH");
    try std.testing.expect(reversed != terminal.semanticView(0).rowBackgroundGeneration(0).?);
    try std.testing.expectEqual(@as(?u64, null), terminal.semanticView(0).rowBackgroundGeneration(3));
    // zig-audit: acknowledge discard
    // reason: The final assertion checks out-of-range row-background identity after scroll.
    _ = try terminal.feed("\x1b[0m\x1b[3;1H\n");
    try std.testing.expectEqual(@as(?u64, null), terminal.semanticView(1).rowBackgroundGeneration(0));
}

test "independent observations cannot miss repeated partial row-ring revolutions" {
    for ([_]u16{ 0, 8 }) |history| {
        var terminal = try Terminal.initWithHistory(std.testing.allocator, 3, 4, history);
        defer terminal.deinit();
        // zig-audit: acknowledge discard
        // reason: This initializes the row-ring witness; the test compares subsequent row and background generations.
        _ = try terminal.feed("\x1b[44m\x1b[2J\x1b[0m\x1b[3;1H");
        var full: [3]u64 = undefined;
        var bg: [3]u64 = undefined;
        for (0..3) |row| {
            full[row] = terminal.semanticView(0).rowGeneration(@intCast(row)).?;
            bg[row] = terminal.semanticView(0).rowBackgroundGeneration(@intCast(row)).?;
        }
        // zig-audit: acknowledge discard
        // reason: The assertions compare all row and background generations after a complete ring revolution.
        _ = try terminal.feed("\n\n\n");
        for (0..3) |row| {
            try std.testing.expect(full[row] != terminal.semanticView(0).rowGeneration(@intCast(row)).?);
            try std.testing.expect(bg[row] != terminal.semanticView(0).rowBackgroundGeneration(@intCast(row)).?);
            for (0..4) |col| try std.testing.expectEqual(Screen.ColorKind.default, terminal.semanticView(0).cellInfoAt(@intCast(row), @intCast(col)).attrs.bg.kind);
        }
    }
}

test "ASCII foreground rewrites retain BG identity beyond the retained BG interval" {
    var terminal = try Terminal.initWithHistory(std.testing.allocator, 1, 8, 0);
    defer terminal.deinit();
    const initial = try terminal.feed("\x1b[30;41mA\x1b[42mB\x1b[43mC\x1b[44mD\x1b[45mE\x1b[46mF");
    try std.testing.expect(initial.mutations.text);
    const before_bg = terminal.semanticView(0).rowBackgroundGeneration(0).?;
    const before_row = terminal.semanticView(0).rowGeneration(0).?;
    const rewrite = try terminal.feed("\x1b[1;1H\x1b[92;41ma\x1b[42mb\x1b[43mc\x1b[44md\x1b[45me\x1b[46mf");
    try std.testing.expect(rewrite.mutations.text);
    const view = terminal.semanticView(0);
    try std.testing.expectEqual(before_bg, view.rowBackgroundGeneration(0).?);
    try std.testing.expect(before_row != view.rowGeneration(0).?);
    for ("abcdef", 0..) |byte, col| {
        const cell = view.cellInfoAt(0, @intCast(col));
        try std.testing.expectEqual(@as(u32, byte), cell.codepoint);
        try std.testing.expectEqual(@as(u32, 10), cell.attrs.fg.value);
        try std.testing.expectEqual(@as(u32, @intCast(col + 1)), cell.attrs.bg.value);
    }
}

test "narrow Unicode foreground rewrites retain BG identity outside the retained interval" {
    var terminal = try Terminal.initWithHistory(std.testing.allocator, 1, 8, 0);
    defer terminal.deinit();
    const initial = try terminal.feed("\x1b[30;41mA\x1b[42mB\x1b[43mC\x1b[44mD\x1b[45mE\x1b[46mF");
    try std.testing.expect(initial.mutations.text);
    const before_bg = terminal.semanticView(0).rowBackgroundGeneration(0).?;
    const before_row = terminal.semanticView(0).rowGeneration(0).?;
    const rewrite = try terminal.feed("\x1b[1G\x1b[92;41m\xce\xb1\x1b[42m\xce\xb2\x1b[43m\xce\xb3\x1b[44m\xce\xb4\x1b[45m\xce\xb5\x1b[46m\xce\xb6");
    try std.testing.expect(rewrite.mutations.text);
    const view = terminal.semanticView(0);
    try std.testing.expectEqual(before_bg, view.rowBackgroundGeneration(0).?);
    try std.testing.expect(before_row != view.rowGeneration(0).?);
    for (0..6) |col| {
        const cell = view.cellInfoAt(0, @intCast(col));
        try std.testing.expectEqual(@as(u32, @intCast(0x3b1 + col)), cell.codepoint);
        try std.testing.expectEqual(@as(u32, 10), cell.attrs.fg.value);
        try std.testing.expectEqual(@as(u32, @intCast(col + 1)), cell.attrs.bg.value);
    }
    const recolor = try terminal.feed("\x1b[1G\x1b[47m\xce\xb7");
    try std.testing.expect(recolor.mutations.text);
    try std.testing.expect(before_bg != terminal.semanticView(0).rowBackgroundGeneration(0).?);
    try std.testing.expectEqual(@as(u32, 7), terminal.semanticView(0).cellInfoAt(0, 0).attrs.bg.value);
}

test "one-cell Unicode replacement retains BG through scalar-tail and fractional geometry cleanup" {
    const inputs = [_][]const u8{
        "\x1b[44m\xce\xb1\xcc\x81\xcc\x82\xcc\x83\xcc\x84\xcc\x85",
        "\x1b[44m\x1b]66;s=1:w=1:n=1:d=2:v=1:h=2;\xce\xb1\x1b\\",
    };
    for (inputs, 0..) |fixture, index| {
        var terminal = try Terminal.initWithHistory(std.testing.allocator, 1, 8, 0);
        defer terminal.deinit();
        const initial = try terminal.feed(fixture);
        try std.testing.expect(initial.mutations.text);
        const before = terminal.semanticView(0);
        const old = before.cellInfoAt(0, 0);
        if (index == 0) try std.testing.expect(old.combining_len > old.combining.len) else {
            try std.testing.expectEqual(@as(u4, 1), old.subscale_n);
            try std.testing.expectEqual(@as(u4, 2), old.subscale_d);
        }
        const before_bg = before.rowBackgroundGeneration(0).?;
        const rewrite = try terminal.feed("\x1b[1G\x1b[32m\xce\xb2");
        try std.testing.expect(rewrite.mutations.text);
        const after = terminal.semanticView(0);
        try std.testing.expectEqual(before_bg, after.rowBackgroundGeneration(0).?);
        const cell = after.cellInfoAt(0, 0);
        var expected = Screen.default_cell;
        expected.codepoint = 0x3b2;
        expected.attrs = cell.attrs;
        try std.testing.expectEqualDeep(expected, cell);
    }
}

test "Unicode BG preservation uses the selected reversed color" {
    var terminal = try Terminal.initWithHistory(std.testing.allocator, 1, 8, 0);
    defer terminal.deinit();
    const initial = try terminal.feed("\x1b[34;41;7m\xce\xb1");
    try std.testing.expect(initial.mutations.text);
    const before = terminal.semanticView(0).rowBackgroundGeneration(0).?;
    const foreground = try terminal.feed("\x1b[1G\x1b[42m\xce\xb2");
    try std.testing.expect(foreground.mutations.text);
    try std.testing.expectEqual(before, terminal.semanticView(0).rowBackgroundGeneration(0).?);
    const background = try terminal.feed("\x1b[1G\x1b[31m\xce\xb3");
    try std.testing.expect(background.mutations.text);
    try std.testing.expect(before != terminal.semanticView(0).rowBackgroundGeneration(0).?);
}

test "Unicode wide-cluster replacement and insertion retain conservative BG invalidation" {
    const inputs = [_][]const u8{
        "\x1b[44m\xe4\xb8\xad\x1b[2G",
        "\x1b[44mABCDEFGH\x1b[1G\x1b[4h",
    };
    for (inputs, 0..) |fixture, index| {
        var terminal = try Terminal.initWithHistory(std.testing.allocator, 1, 8, 0);
        defer terminal.deinit();
        const initial = try terminal.feed(fixture);
        try std.testing.expect(initial.mutations.text);
        const before = terminal.semanticView(0).rowBackgroundGeneration(0).?;
        const rewrite = try terminal.feed("\xce\xb2");
        try std.testing.expect(rewrite.mutations.text);
        const after = terminal.semanticView(0);
        try std.testing.expect(before != after.rowBackgroundGeneration(0).?);
        try std.testing.expectEqual(@as(u32, 0x3b2), after.cellInfoAt(0, if (index == 0) 1 else 0).codepoint);
    }
}

test "configured color baseline is queried and restored by OSC, Kitty and iTerm resets" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();
    var defaults: Terminal.ColorDefaults = .{};
    defaults.foreground = .{ .r = 1, .g = 2, .b = 3 };
    defaults.background = .{ .r = 4, .g = 5, .b = 6 };
    defaults.cursor = .{ .r = 7, .g = 8, .b = 9 };
    defaults.palette[1] = .{ .r = 10, .g = 11, .b = 12 };
    terminal.setColorDefaults(defaults);
    const configured = terminal.contentSequence();
    terminal.setColorDefaults(defaults);
    try std.testing.expectEqual(configured, terminal.contentSequence());
    // zig-audit: acknowledge discard
    // reason: Effective presentation assertions below prove a program can replace the host cursor and reset to it across both control families.
    _ = try terminal.feed("\x1b]12;#ffffff\x1b\\\x1b]1337;SetColors=curbg=123456\x1b\\");
    try std.testing.expectEqual(@as(?Terminal.Rgb, .{ .r = 0x12, .g = 0x34, .b = 0x56 }), terminal.presentation().cursor);
    // zig-audit: acknowledge discard
    // reason: This assertion checks effective cursor presentation, including screen shadows, after the configured iTerm cursor reset.
    _ = try terminal.feed("\x1b]1337;SetColors=curbg=default\x1b\\");
    try std.testing.expectEqual(defaults.cursor, terminal.presentation().cursor);

    // zig-audit: acknowledge discard
    // reason: The exact OSC foreground reply below is the proof; feed summary counters are not the query contract.
    _ = try terminal.feed("\x1b]10;?\x1b\\");
    try std.testing.expectEqualStrings("\x1b]10;rgb:0101/0202/0303\x1b\\", terminal.replyBytes());
    try terminal.consumeReplyBytes(terminal.replyBytes().len);
    // zig-audit: acknowledge discard
    // reason: The following unchanged-baseline assertion proves program foreground overrides survive repeated host preference.
    _ = try terminal.feed("\x1b]10;#ffffff\x1b\\\x1b]4;1;#ffffff\x1b\\\x1b]12;#ffffff\x1b\\");
    terminal.setColorDefaults(defaults);
    try std.testing.expectEqual(@as(u8, 255), terminal.presentation().foreground.r);
    // zig-audit: acknowledge discard
    // reason: The following foreground, palette and cursor assertions prove configured OSC resets.
    _ = try terminal.feed("\x1b]110\x1b\\\x1b]104;1\x1b\\\x1b]112\x1b\\");
    try std.testing.expectEqual(defaults.foreground, terminal.presentation().foreground);
    try std.testing.expectEqual(defaults.palette[1], terminal.presentation().palette[1]);
    try std.testing.expectEqual(defaults.cursor, terminal.presentation().cursor);
    // zig-audit: acknowledge discard
    // reason: The following foreground and palette assertions prove configured Kitty resets.
    _ = try terminal.feed("\x1b]21;foreground=#ffffff;1=#ffffff\x1b\\\x1b]21;foreground;1\x1b\\");
    try std.testing.expectEqual(defaults.foreground, terminal.presentation().foreground);
    try std.testing.expectEqual(defaults.palette[1], terminal.presentation().palette[1]);
    // zig-audit: acknowledge discard
    // reason: The following white-color assertions prove the iTerm set actually applied before its reset is exercised.
    _ = try terminal.feed("\x1b]1337;SetColors=fg=ffffff,red=ffffff\x1b\\");
    try std.testing.expectEqual(@as(u8, 255), terminal.presentation().foreground.r);
    try std.testing.expectEqual(@as(u8, 255), terminal.presentation().palette[1].r);
    // zig-audit: acknowledge discard
    // reason: The following foreground and palette assertions prove configured iTerm default resets.
    _ = try terminal.feed("\x1b]1337;SetColors=fg=default,red=default\x1b\\");
    try std.testing.expectEqual(defaults.foreground, terminal.presentation().foreground);
    try std.testing.expectEqual(defaults.palette[1], terminal.presentation().palette[1]);
    // zig-audit: acknowledge discard
    // reason: The following canonical cell assertion proves truecolor remains distinct from palette references.
    _ = try terminal.feed("\x1b[38;2;12;34;56mX");
    try std.testing.expectEqual(Terminal.ColorKind.rgb, terminal.semanticView(0).cellInfoAt(0, 0).attrs.fg.kind);
    // zig-audit: acknowledge discard
    // reason: The following palette and foreground assertions prove full-palette reset and RIS retain configured defaults.
    _ = try terminal.feed("\x1b]104\x1b\\\x1bc\x1b]110\x1b\\");
    try std.testing.expectEqual(defaults.palette[1], terminal.presentation().palette[1]);
    try std.testing.expectEqual(defaults.foreground, terminal.presentation().foreground);
}

test "parameterized SGR preserves synchronized progress noops and failure before colour mutation" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    const held = try terminal.feed("\x1b[?2026h");
    try std.testing.expect(held.stateChanged());
    const prefix = try terminal.feed("\x1b[38;5;");
    try std.testing.expect(!prefix.stateChanged());
    const written = try terminal.feed("196mA");
    try std.testing.expect(written.mutations.text);
    try std.testing.expect(written.synchronized_output.trailing_effect);
    try std.testing.expect(terminal.synchronizedOutput());
    try std.testing.expectEqual(Screen.Color.indexed(196), terminal.screen_state.active().cellInfoAt(0, 0).attrs.fg);

    const noop = try terminal.feed("\x1b[38;5;196m");
    try std.testing.expect(!noop.stateChanged());
    try std.testing.expect(!noop.synchronized_output.trailing_effect);

    const released = try terminal.feed("\x1b[?2026l\x1b[38;5;42m");
    try std.testing.expect(released.synchronized_output.ended);
    try std.testing.expect(released.synchronized_output.trailing_effect);
    try std.testing.expect(!terminal.synchronizedOutput());

    const pending = try terminal.feed("\x1b[38;5;196");
    try std.testing.expect(!pending.stateChanged());
    terminal.stream_state.parser.osc.alloc_failed = true;
    try std.testing.expectError(error.OutOfMemory, terminal.feed("m"));
    const recovered = try terminal.feed("B");
    try std.testing.expect(recovered.mutations.text);
    try std.testing.expectEqual(Screen.Color.indexed(42), terminal.screen_state.active().cellInfoAt(0, 1).attrs.fg);
}

test "configured cursor defaults preserve overrides across screens and reset without touching content" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();
    const content = terminal.contentSequence();
    const before = terminal.semanticSequence();
    terminal.setDefaultCursorStyle(.{ .shape = .bar, .blink = false });
    try std.testing.expectEqual(before + 1, terminal.semanticSequence());
    try std.testing.expectEqual(content, terminal.contentSequence());
    try std.testing.expectEqual(.bar, terminal.semanticView(0).cursor_shape);
    try std.testing.expect(!terminal.semanticView(0).cursor_blink);
    terminal.setDefaultCursorStyle(.{ .shape = .bar, .blink = false });
    try std.testing.expectEqual(before + 1, terminal.semanticSequence());

    // zig-audit: acknowledge discard
    // reason: Effective cursor and content assertions prove the program override independently of feed counters.
    _ = try terminal.feed("\x1b[4 q");
    terminal.setDefaultCursorStyle(.{ .shape = .block, .blink = true });
    try std.testing.expectEqual(.underline, terminal.semanticView(0).cursor_shape);
    try std.testing.expect(!terminal.semanticView(0).cursor_blink);
    try std.testing.expectEqual(content, terminal.contentSequence());
    // zig-audit: acknowledge discard
    // reason: Cursor-style reset must reveal the newly configured baseline.
    _ = try terminal.feed("\x1b[0 q");
    try std.testing.expectEqual(.block, terminal.semanticView(0).cursor_shape);
    try std.testing.expect(terminal.semanticView(0).cursor_blink);
    // zig-audit: acknowledge discard
    // reason: Alternate-screen reset and primary override assertions prove independent screen state.
    _ = try terminal.feed("\x1b[6 q\x1b[?47h");
    try std.testing.expectEqual(.block, terminal.semanticView(0).cursor_shape);
    // zig-audit: acknowledge discard
    // reason: The alternate program override must survive a live default change.
    _ = try terminal.feed("\x1b[3 q");
    terminal.setDefaultCursorStyle(.{ .shape = .bar, .blink = true });
    try std.testing.expectEqual(.underline, terminal.semanticView(0).cursor_shape);
    // zig-audit: acknowledge discard
    // reason: DECSTR restores the active screen's configured cursor defaults.
    _ = try terminal.feed("\x1b[!p");
    try std.testing.expectEqual(.bar, terminal.semanticView(0).cursor_shape);
    try std.testing.expect(terminal.semanticView(0).cursor_blink);
    // zig-audit: acknowledge discard
    // reason: The primary program-selected steady bar survives work on the alternate screen.
    _ = try terminal.feed("\x1b[?47l");
    try std.testing.expectEqual(.bar, terminal.semanticView(0).cursor_shape);
    try std.testing.expect(!terminal.semanticView(0).cursor_blink);
    // zig-audit: acknowledge discard
    // reason: Configured shape must not unhide a program-hidden cursor.
    _ = try terminal.feed("\x1b[?25l");
    terminal.setDefaultCursorStyle(.{ .shape = .underline, .blink = false });
    try std.testing.expect(!terminal.semanticView(0).cursor_visible);
    terminal.hardReset();
    try std.testing.expectEqual(.underline, terminal.semanticView(0).cursor_shape);
    try std.testing.expect(!terminal.semanticView(0).cursor_blink);
    try std.testing.expect(terminal.semanticView(0).cursor_visible);
    // zig-audit: acknowledge discard
    // reason: RIS preserves the configured default on the previously inactive bank too.
    _ = try terminal.feed("\x1b[?47h");
    try std.testing.expectEqual(.underline, terminal.semanticView(0).cursor_shape);
}

test "terminal occurrence identity survives mutations and rejects storage reuse" {
    var terminal: Terminal = undefined;
    var prior: u64 = 0;
    for (0..2) |_| {
        try Terminal.initWithHistoryInto(&terminal, std.testing.allocator, 3, 8, 4);
        defer terminal.deinit();
        const identity = terminal.observation().occurrenceIdentity();
        try std.testing.expect(identity != 0 and identity != prior);
        prior = identity;
        try std.testing.expect((try terminal.feed("before\x1b[?1049hafter")).stateChanged());
        try terminal.resize(4, 12);
        try std.testing.expectEqual(identity, terminal.observation().occurrenceIdentity());
    }
}

test "scalar retaining service keeps consequence relief" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 24);
    defer terminal.deinit();
    for (0..32) |_| try std.testing.expect((try terminal.feed("\x07")).stateChanged());
    const old_head = terminal.consequenceHead().?.id();
    service_boundary_test_relieved_id = 0;
    const progress = try terminal.feedAtServiceBoundaryRelievingConsequences("\x07TAIL", 1, serviceBoundaryTestConsumeHead);
    try std.testing.expect(progress.consequence_pressure_relieved);
    try std.testing.expect(progress.input_blocked == null);
    try std.testing.expectEqual(old_head, service_boundary_test_relieved_id);
    try std.testing.expectEqual(@as(usize, 1), progress.consumed);
    try std.testing.expectEqual(@as(u16, 32), terminal.consequenceCount());
    try std.testing.expectEqual(old_head + 1, terminal.consequenceHead().?.id());
}

test "explicit hard reset discards a pending scalar" {
    var terminal = try Terminal.init(std.testing.allocator, 1, 8);
    defer terminal.deinit();
    terminal.stream_state.pending_input = .{ .work = .{ .codepoint = 0x301 }, .failure = error.OutOfMemory };
    try std.testing.expect(terminal.inputBlocked());
    terminal.hardReset();
    try std.testing.expect(!terminal.inputBlocked());
    try std.testing.expect((try terminal.feed("X")).stateChanged());
    try std.testing.expectEqual(@as(u21, 'X'), terminal.semanticView(0).cellAt(0, 0));
}

test "OSC 9 reserves every selected ConEmu token without notification fallback" {
    for ([_][]const u8{ "\x07", "\x1b\\" }) |term| {
        for (1..13) |subcommand| {
            for ([_][]const u8{ "", ";invalid" }) |suffix| {
                if (subcommand == 4 and suffix.len == 0) continue; // Clear is separately tested.
                var buffer: [64]u8 = undefined;
                const wire = try std.fmt.bufPrint(&buffer, "\x1b]9;{d}{s}{s}", .{ subcommand, suffix, term });
                for (0..wire.len + 1) |split| {
                    var terminal = try Terminal.init(std.testing.allocator, 2, 4);
                    defer terminal.deinit();
                    const before = terminal.semanticSequence();
                    try std.testing.expect(!(try terminal.feed(wire[0..split])).stateChanged());
                    try std.testing.expect(!(try terminal.feed(wire[split..])).stateChanged());
                    try std.testing.expectEqual(before, terminal.semanticSequence());
                    try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
                    try std.testing.expectEqualStrings("", terminal.replyBytes());
                }
            }
        }
        for ([_][]const u8{ "01", "13;hello", "0", "4foo", "1 text", "001;hello", "+1", " 1", "1 ", "12x" }) |message| {
            var buffer: [64]u8 = undefined;
            const wire = try std.fmt.bufPrint(&buffer, "\x1b]9;{s}{s}", .{ message, term });
            for (0..wire.len + 1) |split| {
                var terminal = try Terminal.init(std.testing.allocator, 2, 4);
                defer terminal.deinit();
                const first = try terminal.feed(wire[0..split]);
                const second = try terminal.feed(wire[split..]);
                try std.testing.expect(first.stateChanged() or second.stateChanged());
                try std.testing.expectEqualStrings(message, terminal.consequenceHead().?.notification.payload);
                try std.testing.expectEqual(@as(u16, 1), terminal.consequenceCount());
                try std.testing.expectEqualDeep(Terminal.Progress{}, terminal.taskProgress());
                try std.testing.expectEqualStrings("", terminal.replyBytes());
            }
        }
    }
}

test "OSC 9 progress clear shortcut and unspecified error percentage follow current source" {
    for ([_][]const u8{ "\x07", "\x1b\\" }) |term| {
        for ([_]struct { body: []const u8, expected: Terminal.Progress }{
            .{ .body = "4;2", .expected = .{ .kind = .failure } },
            .{ .body = "4", .expected = .{} },
        }) |case| {
            var buffer: [64]u8 = undefined;
            const wire = try std.fmt.bufPrint(&buffer, "\x1b]9;{s}{s}", .{ case.body, term });
            for (0..wire.len + 1) |split| {
                var terminal = try Terminal.init(std.testing.allocator, 2, 4);
                defer terminal.deinit();
                try std.testing.expect((try terminal.feed("\x1b]9;4;1;73\x07")).stateChanged());
                const first = try terminal.feed(wire[0..split]);
                const second = try terminal.feed(wire[split..]);
                try std.testing.expect(first.stateChanged() or second.stateChanged());
                try std.testing.expect(!first.mutations.text and !second.mutations.text);
                try std.testing.expectEqualDeep(case.expected, terminal.taskProgress());
                try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
                try std.testing.expectEqualStrings("", terminal.replyBytes());
            }
        }
    }
}

test "OSC 9 paused progress retains only present percentages and remains independent of Rex" {
    for ([_][]const u8{ "\x07", "\x1b\\" }) |term| {
        const cases = [_]struct { seed: []const u8, body: []const u8, expected: Terminal.Progress }{
            .{ .seed = "4", .body = "4;4", .expected = .{ .kind = .paused } },
            .{ .seed = "4;1;0", .body = "4;4;", .expected = .{ .kind = .paused, .value = 0 } },
            .{ .seed = "4;1;100", .body = "4;4", .expected = .{ .kind = .paused, .value = 100 } },
            .{ .seed = "4;2", .body = "4;4", .expected = .{ .kind = .paused } },
            .{ .seed = "4;2;63", .body = "4;4", .expected = .{ .kind = .paused, .value = 63 } },
            .{ .seed = "4;3", .body = "4;4", .expected = .{ .kind = .paused } },
            .{ .seed = "4;4;39", .body = "4;4", .expected = .{ .kind = .paused, .value = 39 } },
            .{ .seed = "4;1;88", .body = "4;4;0", .expected = .{ .kind = .paused, .value = 0 } },
        };
        for (cases) |case| {
            var buf: [48]u8 = undefined;
            const wire = try std.fmt.bufPrint(&buf, "\x1b]9;{s}{s}", .{ case.body, term });
            for (0..wire.len + 1) |split| {
                var terminal = try Terminal.init(std.testing.allocator, 2, 4);
                defer terminal.deinit();
                terminal.setProgramStatusConsumer(true);
                var seed_buf: [48]u8 = undefined;
                const seed = try std.fmt.bufPrint(&seed_buf, "\x1b]9;{s}\x07", .{case.seed});
                const seeded = try terminal.feed(seed);
                try std.testing.expect(!seeded.mutations.text);
                try std.testing.expect((try terminal.feed("\x1b]7501;state=working:id=job:progress=27\x07")).stateChanged());
                const id = terminal.consequenceHead().?.id();
                const before = terminal.taskProgress();
                if (split != wire.len) {
                    try std.testing.expect(!(try terminal.feed(wire[0..split])).stateChanged());
                    try std.testing.expectEqualDeep(before, terminal.taskProgress());
                    const result = try terminal.feed(wire[split..]);
                    try std.testing.expect(!result.mutations.text);
                } else {
                    const result = try terminal.feed(wire);
                    try std.testing.expect(!result.mutations.text);
                }
                try std.testing.expectEqualDeep(case.expected, terminal.taskProgress());
                const after = terminal.semanticSequence();
                try std.testing.expect(!(try terminal.feed(wire)).stateChanged());
                try std.testing.expectEqual(after, terminal.semanticSequence());
                for ([_][]const u8{ "\x1b]9;4;4;101\x07", "\x1b]9;4;4;-1\x1b\\", "\x1b]9;4;4;1;2\x07", "\x1b]9;4;4;bad\x07", "\x1b]9;4;4;12\x18", "\x1b]9;4;4;12\x1a" }) |invalid| {
                    try std.testing.expect(!(try terminal.feed(invalid)).stateChanged());
                    try std.testing.expectEqualDeep(case.expected, terminal.taskProgress());
                }
                try std.testing.expectEqual(@as(u16, 1), terminal.consequenceCount());
                const rex = terminal.consequenceHead().?.program_status;
                try std.testing.expectEqual(id, rex.generation);
                try std.testing.expectEqualStrings("job", rex.action.report.id);
                try std.testing.expectEqual(@as(?u8, 27), rex.action.report.progress);
                try std.testing.expectEqualStrings("", terminal.replyBytes());
            }
        }
    }
}

test "visibility enable and host transition allocation failures leave prior facts intact" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, visibilityTransaction, .{});
}

fn visibilityTransaction(allocator: std.mem.Allocator) !void {
    var terminal = try Terminal.init(allocator, 2, 4);
    defer terminal.deinit();
    const before = terminal.semanticSequence();
    const enabled = terminal.feed("\x1b[?2033h") catch |failure| {
        try std.testing.expectEqual(before, terminal.semanticSequence());
        try std.testing.expect(!terminal.modes.visibility_reporting);
        try std.testing.expectEqualStrings("", terminal.replyBytes());
        return failure;
    };
    try std.testing.expect(enabled.stateChanged());
    try std.testing.expectEqualStrings("\x1b[?999;1n", terminal.replyBytes());
    const sequence = terminal.semanticSequence();
    const changed = terminal.setVisibility(.not_visible) catch |failure| {
        try std.testing.expectEqual(sequence, terminal.semanticSequence());
        try std.testing.expectEqual(Terminal.Visibility.potentially_visible, terminal.view_visibility);
        try std.testing.expectEqualStrings("\x1b[?999;1n", terminal.replyBytes());
        return failure;
    };
    try std.testing.expect(changed);
    try std.testing.expectEqualStrings("\x1b[?999;1n\x1b[?999;2n", terminal.replyBytes());
}

test "Kitty animation service excludes inactive screen bank and keeps elapsed resume semantics" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    try terminal.setCellPixelSize(1, 1);
    const ms = std.time.ns_per_ms;
    try std.testing.expect((try terminal.feed("\x1b_Ga=T,i=7,C=1,q=2,s=1,v=1;AQIDBA==\x1b\\\x1b_Ga=f,i=7,r=2,z=50,C=1,q=2;BQYHCA==\x1b\\\x1b_Ga=a,i=7,s=3,r=1,z=40,q=2\x1b\\")).stateChanged());
    try std.testing.expectEqual(@as(?u32, 40), terminal.serviceAnimations(100 * ms).next_ms);
    const primary = terminal.images(0).image(0).?;
    try std.testing.expect((try terminal.feed("\x1b[?47h")).stateChanged());
    const revision = terminal.semanticSequence();
    const hidden = terminal.serviceAnimations(200 * ms);
    try std.testing.expect(!hidden.changed);
    try std.testing.expectEqual(@as(?u32, null), hidden.next_ms);
    try std.testing.expectEqual(revision, terminal.semanticSequence());
    try std.testing.expectEqual(primary.generation, terminal.images(0).image(0).?.generation);
    try std.testing.expect((try terminal.feed("\x1b_Ga=T,i=7,C=1,q=2,s=1,v=1;CQoLDA==\x1b\\\x1b_Ga=f,i=7,r=2,z=90,C=1,q=2;DQ4PEA==\x1b\\\x1b_Ga=a,i=7,s=3,r=1,z=70,q=2\x1b\\")).stateChanged());
    const alternate_start = terminal.serviceAnimations(210 * ms);
    try std.testing.expect(!alternate_start.changed);
    try std.testing.expectEqual(@as(?u32, 70), alternate_start.next_ms);
    try std.testing.expect(terminal.serviceAnimations(280 * ms).changed);
    const alternate = terminal.images(0).image(1).?;
    try std.testing.expectEqualSlices(u8, &.{ 13, 14, 15, 16 }, alternate.pixels);
    try std.testing.expectEqual(primary.generation, terminal.images(0).image(0).?.generation);
    try std.testing.expect((try terminal.feed("\x1b[?47l")).stateChanged());
    const resumed = terminal.serviceAnimations(300 * ms);
    try std.testing.expect(resumed.changed);
    try std.testing.expectEqual(@as(?u32, 50), resumed.next_ms);
    try std.testing.expectEqualSlices(u8, &.{ 5, 6, 7, 8 }, terminal.images(0).image(0).?.pixels);
    try std.testing.expectEqual(alternate.generation, terminal.images(0).image(1).?.generation);
}

test "Kitty live animation visibility retains clipped history tails but ignores fully historical images" {
    var terminal = try Terminal.initWithHistory(std.testing.allocator, 3, 8, 8);
    defer terminal.deinit();
    try terminal.setCellPixelSize(1, 1);
    const ms = std.time.ns_per_ms;
    try std.testing.expect((try terminal.feed("\x1b_Ga=T,i=7,C=1,q=2,s=1,v=2;AQIDBAUGBwg=\x1b\\\x1b_Ga=f,i=7,r=2,z=50,C=1,q=2;CQoLDA0ODxA=\x1b\\\x1b_Ga=a,i=7,s=3,r=1,z=40,q=2\x1b\\")).stateChanged());
    try std.testing.expectEqual(@as(?u32, 40), terminal.serviceAnimations(100 * ms).next_ms);
    try std.testing.expect((try terminal.feed("\x1b[3;1H\n")).stateChanged());
    try std.testing.expectEqual(@as(u32, 1), terminal.semanticView(0).history_count);
    const partial = terminal.images(0);
    var iterator = partial.placementIterator();
    try std.testing.expectEqual(@as(i128, -1), iterator.next().?.top);
    try std.testing.expect(terminal.serviceAnimations(140 * ms).changed);
    const generation = terminal.images(0).image(0).?.generation;
    try std.testing.expect((try terminal.feed("\n")).stateChanged());
    try std.testing.expectEqual(@as(u32, 2), terminal.semanticView(0).history_count);
    const live = terminal.images(0);
    iterator = live.placementIterator();
    try std.testing.expect(iterator.next() == null);
    const revision = terminal.semanticSequence();
    const hidden = terminal.serviceAnimations(190 * ms);
    try std.testing.expect(!hidden.changed);
    try std.testing.expectEqual(@as(?u32, null), hidden.next_ms);
    try std.testing.expectEqual(revision, terminal.semanticSequence());
    try std.testing.expectEqual(generation, terminal.images(0).image(0).?.generation);
    const historical = terminal.images(2);
    iterator = historical.placementIterator();
    try std.testing.expect(iterator.next() != null);
    try std.testing.expect((try terminal.feed("\x1b[1;1H\x1b_Ga=p,i=7,C=1,q=2\x1b\\")).stateChanged());
    const resumed = terminal.serviceAnimations(200 * ms);
    try std.testing.expect(resumed.changed);
    try std.testing.expectEqual(@as(?u32, 40), resumed.next_ms);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, terminal.images(0).image(0).?.pixels);
}

test "Kitty offscreen physical placement cannot mask a visible virtual animation" {
    var terminal = try Terminal.init(std.testing.allocator, 3, 8);
    defer terminal.deinit();
    try terminal.setCellPixelSize(1, 1);
    const ms = std.time.ns_per_ms;
    // The parent has a virtual prototype and the child is positioned
    // entirely outside the right viewport edge. The child also has its
    // own virtual prototype, so its actual visible placeholder can wake it.
    try std.testing.expect((try terminal.feed("\x1b_Ga=T,i=7,p=1,U=1,C=1,q=2,s=1,v=1;AQIDBA==\x1b\\\x1b_Ga=t,i=8,s=1,v=1,q=2;BQYHCA==\x1b\\\x1b_Ga=f,i=8,r=2,z=50,C=1,q=2;CQoLDA==\x1b\\\x1b_Ga=a,i=8,s=3,r=1,z=40,q=2\x1b\\\x1b_Ga=p,i=8,p=2,P=7,Q=1,H=20,q=2\x1b\\\x1b_Ga=p,i=8,p=3,U=1,q=2\x1b\\")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[1;1H\x1b[38;5;7;58;5;1m\xf4\x8e\xbb\xae\xcc\x85\xcc\x85\x1b[0m")).stateChanged());
    try std.testing.expectEqual(@as(?u32, null), terminal.serviceAnimations(100 * ms).next_ms);
    try std.testing.expect((try terminal.feed("\x1b[2;1H\x1b[38;5;8;58;5;3m\xf4\x8e\xbb\xae\xcc\x85\xcc\x85\x1b[0m")).stateChanged());
    try std.testing.expectEqual(@as(?u32, 40), terminal.serviceAnimations(200 * ms).next_ms);
    try std.testing.expect(terminal.serviceAnimations(240 * ms).changed);
    try std.testing.expectEqualSlices(u8, &.{ 9, 10, 11, 12 }, terminal.images(0).image(1).?.pixels);
}

test "Kitty image tail survives bounded history eviction and ED3 without changing source geometry" {
    const cases = [_]struct { history_capacity: u16, clear: []const u8 }{
        .{ .history_capacity = 1, .clear = "\x1b[3;1H\n" },
        .{ .history_capacity = 8, .clear = "\x1b[3J" },
        .{ .history_capacity = 8, .clear = "\x1b[?3J" },
    };
    for (cases) |case| {
        var terminal = try Terminal.initWithHistory(std.testing.allocator, 3, 8, case.history_capacity);
        defer terminal.deinit();
        try terminal.setCellPixelSize(1, 1);
        try std.testing.expect((try terminal.feed("\x1b_Ga=T,i=7,C=1,q=2,s=1,v=3;AQIDBAUGBwgJCgsM\x1b\\\x1b[3;1H\n")).stateChanged());
        try std.testing.expectEqual(@as(u32, 1), terminal.semanticView(0).history_count);
        try std.testing.expect((try terminal.feed("\x1b[2;5HX")).stateChanged());
        const generation = terminal.images(0).generation;
        const content = terminal.images(0).content_generation;
        const image_id = terminal.images(0).image(0).?.id;
        try std.testing.expect((try terminal.feed(case.clear)).stateChanged());
        const view = terminal.semanticView(0);
        try std.testing.expectEqual(@as(u32, 1), view.history_row_base);
        const historical = terminal.images(view.history_count);
        var iterator = historical.placementIterator();
        const tail = iterator.next() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(image_id, tail.placement.image_id);
        try std.testing.expectEqual(@as(i128, -1), tail.top);
        try std.testing.expectEqual(@as(u32, 0), tail.placement.source_y);
        try std.testing.expectEqual(@as(u32, 3), tail.placement.source_height);
        try std.testing.expectEqual(@as(u32, 3), tail.placement.pixel_height);
        try std.testing.expect(iterator.next() == null);
        try std.testing.expectEqual(generation, historical.generation);
        try std.testing.expectEqual(content, historical.content_generation);
        const live = terminal.images(0);
        iterator = live.placementIterator();
        try std.testing.expectEqual(-@as(i128, 1 + view.history_count), (iterator.next() orelse return error.TestUnexpectedResult).top);
        try std.testing.expect(iterator.next() == null);
        if (case.history_capacity != 1) {
            try std.testing.expectEqual(@as(u32, 0), view.history_count);
            try std.testing.expectEqual(@as(u21, 'X'), view.cellAt(1, 4));
            try std.testing.expect(!(try terminal.feed(case.clear)).stateChanged());
        }
        // Advance the retention boundary beyond the complete image, then
        // confirm the placement is gone but its named decoded data remains.
        for (0..3) |_| try std.testing.expect((try terminal.feed("\x1b[3;1H\n")).stateChanged());
        try std.testing.expect((try terminal.feed("\x1b[3J")).stateChanged());
        try std.testing.expect(terminal.semanticView(0).history_row_base >= 3);
        const retired = terminal.images(0);
        try std.testing.expectEqual(@as(usize, 0), retired.placementCount());
        try std.testing.expectEqual(@as(usize, 1), retired.imageCount());
        try std.testing.expectEqual(generation + 1, retired.generation);
        try std.testing.expectEqual(content, retired.content_generation);
        try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 }, retired.image(0).?.pixels);
    }
}

test "Kitty graphics reset distinguishes DECSTR and complete RIS ownership" {
    for ([_]bool{ false, true }) |parsed| {
        var terminal = try Terminal.initWithHistory(std.testing.allocator, 3, 8, 8);
        defer terminal.deinit();
        try terminal.setCellPixelSize(1, 1);
        try std.testing.expect((try terminal.feed("history\x1b[3;1H\n\x1b[1;1H\x1b_Ga=T,i=7,C=1,q=2,s=1,v=1;AQIDBA==\x1b\\\x1b_Ga=f,i=7,r=2,z=50,C=1,q=2;BQYHCA==\x1b\\\x1b_Ga=a,i=7,s=3,r=1,z=40,q=2\x1b\\")).stateChanged());
        try std.testing.expectEqual(@as(?u32, 40), terminal.serviceAnimations(100 * std.time.ns_per_ms).next_ms);
        try std.testing.expect((try terminal.feed("\x1b_Ga=T,i=8,U=1,C=1,q=2,s=1,v=1;CQoLDA==\x1b\\")).stateChanged());
        try std.testing.expect(!(try terminal.feed("\x1b_Ga=t,i=9,q=2,s=1,v=1,m=1;DQ4P\x1b\\")).stateChanged());
        try std.testing.expect((try terminal.feed("\x1b[?47h\x1b_Ga=T,i=7,C=1,q=2,s=1,v=1;ERITFA==\x1b\\\x1b[?1h")).stateChanged());
        try std.testing.expect(!(try terminal.feed("\x1b_Ga=t,i=9,q=2,s=1,v=1,m=1;FRYX\x1b\\")).stateChanged());
        const generation = terminal.graphics.generation();
        const content = terminal.graphics.content_generation;
        const last_id = terminal.graphics.next_image_id;
        const bytes = terminal.graphics.storage_bytes;
        try std.testing.expectEqual(@as(u16, 3), terminal.graphics.image_count);
        try std.testing.expectEqual(@as(u16, 3), terminal.graphics.placement_count);
        try std.testing.expectEqual(@as(u16, 1), terminal.graphics.frame_count);
        try std.testing.expect((try terminal.feed("\x1b[!p")).stateChanged());
        try std.testing.expect(terminal.semanticView(0).is_alternate_screen);
        try std.testing.expectEqual(generation, terminal.graphics.generation());
        try std.testing.expectEqual(content, terminal.graphics.content_generation);
        try std.testing.expectEqual(bytes, terminal.graphics.storage_bytes);
        for (terminal.graphics.loading) |loading| try std.testing.expect(loading != null);
        try std.testing.expectEqual(@as(u32, 1), terminal.screen_state.primary.historyCount());
        if (parsed) {
            try std.testing.expect((try terminal.feed("\x1bc")).stateChanged());
        } else terminal.hardReset();
        try std.testing.expect(!terminal.semanticView(0).is_alternate_screen);
        try std.testing.expectEqual(@as(u32, 0), terminal.semanticView(0).history_count);
        try std.testing.expectEqual(@as(u32, 1), terminal.semanticView(0).history_row_base);
        try std.testing.expectEqual(@as(u21, 0), terminal.semanticView(1).cellAt(0, 0));
        try std.testing.expectEqual(@as(u16, 0), terminal.graphics.image_count);
        try std.testing.expectEqual(@as(u16, 0), terminal.graphics.placement_count);
        try std.testing.expectEqual(@as(u16, 0), terminal.graphics.frame_count);
        try std.testing.expectEqual(@as(usize, 0), terminal.graphics.storage_bytes);
        try std.testing.expectEqual(generation + 1, terminal.graphics.generation());
        try std.testing.expectEqual(terminal.graphics.generation(), terminal.graphics.content_generation);
        for (terminal.graphics.loading) |loading| try std.testing.expect(loading == null);
        try std.testing.expectEqual(@as(?u32, null), terminal.serviceAnimations(200 * std.time.ns_per_ms).next_ms);
        try std.testing.expect(!(try terminal.feed("\x1b_Gm=0,q=2;EA==\x1b\\")).mutations.images);
        try std.testing.expect((try terminal.feed("\x1b[?47h")).stateChanged());
        try std.testing.expect(!(try terminal.feed("\x1b_Gm=0,q=2;GA==\x1b\\")).mutations.images);
        try std.testing.expectEqual(@as(u16, 0), terminal.graphics.image_count);
        try std.testing.expect((try terminal.feed("\x1b_Ga=T,i=7,C=1,q=2,s=1,v=1;CQoLDA==\x1b\\")).stateChanged());
        try std.testing.expect(terminal.images(0).image(0).?.id > last_id);
        try std.testing.expectEqualStrings("", terminal.replyBytes());
    }
}

test "Kitty atomic inventory rolls back at each frame admission failure" {
    const a = std.testing.allocator;
    const padding: [replies.max_bytes]u8 = @splat('p');
    const route: [8192]u8 = @splat('R');
    for (std.enums.values(Terminal.KittyLocation)) |location| {
        const loc = if (location == .primary) ":loc=primary" else "";
        const id = route[0 .. route.len - "type=read:id=;Lg==".len - loc.len];
        const request = try std.fmt.allocPrint(a, "\x1b]5522;type=read{s}:id={s};Lg==\x07", .{ loc, id });
        defer a.free(request);
        const opening = try std.fmt.allocPrint(a, "\x1b]5522;type=read:status=OK{s}:id={s}\x1b\\", .{ loc, id });
        defer a.free(opening);
        const listed = try std.fmt.allocPrint(a, "\x1b]5522;type=read:status=DATA:id={s}:mime=Lg==;YQo=\x1b\\", .{id});
        defer a.free(listed);
        const done = try std.fmt.allocPrint(a, "\x1b]5522;type=read:status=DONE:id={s}\x1b\\", .{id});
        defer a.free(done);
        const expected = try std.mem.concat(a, u8, &.{ opening, listed, done });
        defer a.free(expected);
        var preceding: usize = 0;
        for ([_][]const u8{ opening, listed, done }) |frame| {
            for ([_]Terminal.KittyReadReplyError{ error.OutOfMemory, error.ReplyLimit }) |failure| {
                var failing = std.testing.FailingAllocator.init(a, .{});
                var terminal = try Terminal.init(failing.allocator(), 3, 8);
                defer terminal.deinit();
                try std.testing.expect((try terminal.feed(request)).stateChanged());
                const head = terminal.consequenceHead().?.id();
                const prefix = padding[0..if (failure == error.ReplyLimit) replies.max_bytes - preceding - frame.len + 1 else 4];
                try terminal.reply_buffer.append(prefix);
                try terminal.reply_buffer.bytes_storage.shrinkToLen(failing.allocator());
                if (failure == error.OutOfMemory)
                    try terminal.reply_buffer.bytes_storage.ensureTotalCapacityPrecise(failing.allocator(), prefix.len + preceding);
                const before = terminal.semanticSequence();
                const content = terminal.contentSequence();
                if (failure == error.OutOfMemory) {
                    failing.fail_index = failing.alloc_index;
                    failing.resize_fail_index = failing.resize_index;
                }
                try std.testing.expectError(failure, terminal.replyKittyClipboardInventory(head, location, &.{"a"}));
                try std.testing.expectEqual(failure == error.OutOfMemory, failing.has_induced_failure);
                try std.testing.expectEqualStrings(prefix, terminal.replyBytes());
                try std.testing.expectEqual(before, terminal.semanticSequence());
                try std.testing.expectEqual(content, terminal.contentSequence());
                try std.testing.expectEqual(head, terminal.consequenceHead().?.id());
                try std.testing.expect(!terminal.consequenceHead().?.requiresReply());
                failing.fail_index = std.math.maxInt(usize);
                failing.resize_fail_index = std.math.maxInt(usize);
                const drain = @min(prefix.len, @as(usize, if (prefix.len + expected.len > replies.max_bytes) prefix.len + expected.len - replies.max_bytes else 0));
                try terminal.consumeReplyBytes(drain);
                try terminal.replyKittyClipboardInventory(head, location, &.{"a"});
                try std.testing.expectEqualStrings(prefix[drain..], terminal.replyBytes()[0 .. prefix.len - drain]);
                try std.testing.expectEqualStrings(expected, terminal.replyBytes()[prefix.len - drain ..]);
                try std.testing.expect(terminal.consequenceHead() == null);
                try std.testing.expectError(error.StaleClipboardRequest, terminal.replyKittyClipboardInventory(head, location, &.{}));
            }
            preceding += frame.len;
        }
    }
}

test "Kitty continuation allocation failures discard staging and retain the first routed error" {
    const a = std.testing.allocator;
    const data_a = "\x1b]5522;type=wdata:mime=YQ==;AAH/\x07";
    const alias_a = "\x1b]5522;type=walias:mime=YQ==;YiBj\x07";
    const full_entries = "\x1b]5522;type=walias:mime=YQ==;YiBjIGQgZSBmIGcgaA==\x07";
    const end = "\x1b]5522;type=wdata\x07";
    const successor = "\x1b]5522;type=write:id=fresh\x07";
    const denied = "\x1b]5522;type=write:status=EIO:id=ab+\x1b\\";
    const padding: [replies.max_bytes]u8 = @splat('p');
    const prefix = padding[0 .. replies.max_bytes - denied.len + 1];
    // Deny remap as well as allocation so every growth site has an
    // observable, countable allocation fallback. Prior packets are real
    // staged data, not fabricated writer state.
    const cases = [_]struct { prior: []const u8, packet: []const u8, allocations: usize }{
        .{ .prior = "", .packet = data_a, .allocations = 3 },
        .{ .prior = "", .packet = alias_a, .allocations = 4 },
        .{ .prior = full_entries ++ data_a, .packet = "\x1b]5522;type=walias:mime=aQ==;aiBr\x07", .allocations = 4 },
        .{ .prior = data_a, .packet = data_a, .allocations = 1 },
        .{ .prior = alias_a ++ data_a, .packet = "\x1b]5522;type=wdata:mime=ZA==;AAH/\x07", .allocations = 2 },
    };
    for (std.enums.values(Terminal.KittyLocation)) |location| for (cases) |case| for (0..case.allocations + 1) |offset| {
        var failing = std.testing.FailingAllocator.init(a, .{});
        var terminal = try Terminal.init(failing.allocator(), 3, 8);
        defer terminal.deinit();
        const start = if (location == .primary) "\x1b]5522;type=write:loc=primary:id=a/b+\x07" else "\x1b]5522;type=write:id=a/b+\x07";
        try std.testing.expect((try terminal.feed(start)).stateChanged());
        try terminal.beginKittyClipboardWrite(terminal.consequenceHead().?.id(), location);
        if (case.prior.len != 0) {
            try std.testing.expect((try terminal.feed(case.prior)).stateChanged());
            while (terminal.consequenceHead()) |head|
                try std.testing.expectEqual(Terminal.KittyWriteProgress.staged, try terminal.stageKittyClipboardWrite(head.id()));
        }
        try std.testing.expect((try terminal.feed(case.packet)).stateChanged());
        try std.testing.expect((try terminal.feed(end ++ successor)).stateChanged());
        const head = terminal.consequenceHead().?.id();
        const raw = try a.dupe(u8, terminal.consequenceHead().?.clipboard.payload);
        defer a.free(raw);
        try terminal.reply_buffer.append(prefix);
        try terminal.reply_buffer.bytes_storage.shrinkToLen(failing.allocator());
        const before = terminal.semanticSequence();
        const content = terminal.contentSequence();
        const alloc_index = failing.alloc_index;
        failing.resize_fail_index = failing.resize_index;
        failing.fail_index = alloc_index + offset;
        if (offset == case.allocations) {
            // The positive control pins the complete set of allocation sites.
            try std.testing.expectEqual(Terminal.KittyWriteProgress.staged, try terminal.stageKittyClipboardWrite(head));
            try std.testing.expect(!failing.has_induced_failure);
            try std.testing.expectEqual(alloc_index + case.allocations, failing.alloc_index);
            try std.testing.expectEqualStrings(prefix, terminal.replyBytes());
            try std.testing.expectEqual(@as(u16, 2), terminal.consequenceCount());
            continue;
        }
        try std.testing.expectError(error.ReplyLimit, terminal.stageKittyClipboardWrite(head));
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(alloc_index + offset, failing.alloc_index);
        const writer = terminal.kitty_write.?;
        try std.testing.expectEqual(Terminal.KittyWriteStatus.EIO, writer.failure.?);
        try std.testing.expectEqualStrings("a/b+", writer.route);
        try std.testing.expectEqual(location, writer.contents.location);
        try std.testing.expectEqual(@as(usize, 0), writer.contents.entries.capacity);
        try std.testing.expectEqual(@as(usize, 0), writer.contents.bytes.capacity);
        try std.testing.expect(writer.current == null and writer.tail_len == 0 and !writer.ready and !writer.transferred);
        try std.testing.expectEqual(before, terminal.semanticSequence());
        try std.testing.expectEqual(content, terminal.contentSequence());
        try std.testing.expectEqualStrings(prefix, terminal.replyBytes());
        try std.testing.expectEqual(head, terminal.consequenceHead().?.id());
        try std.testing.expectEqualStrings(raw, terminal.consequenceHead().?.clipboard.payload);
        try std.testing.expectEqual(@as(u16, 3), terminal.consequenceCount());
        try std.testing.expectError(error.ReplyRequired, terminal.consumeConsequence(head));
        try std.testing.expectError(error.InvalidClipboardResponse, terminal.takeKittyClipboardWrite(head));

        try terminal.consumeReplyBytes(1);
        const drained = terminal.semanticSequence();
        const drained_content = terminal.contentSequence();
        try std.testing.expectError(error.OutOfMemory, terminal.stageKittyClipboardWrite(head));
        try std.testing.expectError(error.OutOfMemory, terminal.abortKittyClipboardWrite(.EPERM));
        try std.testing.expectEqual(Terminal.KittyWriteStatus.EIO, writer.failure.?);
        try std.testing.expectEqual(drained, terminal.semanticSequence());
        try std.testing.expectEqual(drained_content, terminal.contentSequence());
        try std.testing.expectEqualStrings(prefix[1..], terminal.replyBytes());
        try std.testing.expectEqual(head, terminal.consequenceHead().?.id());
        try std.testing.expectEqualStrings(raw, terminal.consequenceHead().?.clipboard.payload);
        try std.testing.expectEqual(alloc_index + offset, failing.alloc_index);
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        try std.testing.expectEqual(Terminal.KittyWriteProgress.aborted, try terminal.stageKittyClipboardWrite(head));
        try std.testing.expect(terminal.kitty_write == null);
        try std.testing.expectEqualStrings(prefix[1..], terminal.replyBytes()[0 .. prefix.len - 1]);
        try std.testing.expectEqualStrings(denied, terminal.replyBytes()[prefix.len - 1 ..]);
        try std.testing.expectError(error.StaleClipboardRequest, terminal.stageKittyClipboardWrite(head));
        try std.testing.expectEqual(Terminal.KittyWriteProgress.ignored, try terminal.stageKittyClipboardWrite(terminal.consequenceHead().?.id()));
        try std.testing.expectEqualStrings("type=write:id=fresh", terminal.consequenceHead().?.clipboard.payload);
        try terminal.beginKittyClipboardWrite(terminal.consequenceHead().?.id(), .clipboard);
        try terminal.consumeReplyBytes(terminal.replyBytes().len);
        try std.testing.expect((try terminal.feed(data_a ++ end)).stateChanged());
        try std.testing.expectEqual(Terminal.KittyWriteProgress.staged, try terminal.stageKittyClipboardWrite(terminal.consequenceHead().?.id()));
        const final = terminal.consequenceHead().?.id();
        try std.testing.expectEqual(Terminal.KittyWriteProgress.ready, try terminal.stageKittyClipboardWrite(final));
        var moved = try terminal.takeKittyClipboardWrite(final);
        defer moved.deinit();
        try std.testing.expectEqualSlices(u8, &.{ 0, 1, 255 }, moved.view().get("a").?);
        try std.testing.expectEqual(@as(usize, 1), moved.view().count());
        try terminal.acknowledgeKittyClipboardWrite(final, .DONE);
        try std.testing.expectEqualStrings("\x1b]5522;type=write:status=DONE:id=fresh\x1b\\", terminal.replyBytes());
        try std.testing.expect(terminal.consequenceHead() == null);
    };
}

test "Kitty continuation routing cannot substitute the sanitized start id" {
    for (std.enums.values(Terminal.KittyLocation)) |location| {
        var terminal = try Terminal.init(std.testing.allocator, 3, 8);
        defer terminal.deinit();
        const start = if (location == .primary) "\x1b]5522;type=write:loc=primary:id=a/b+\x07" else "\x1b]5522;type=write:id=a/b+\x07";
        try std.testing.expect((try terminal.feed(start)).stateChanged());
        try terminal.beginKittyClipboardWrite(terminal.consequenceHead().?.id(), location);
        try std.testing.expect((try terminal.feed("\x1b]5522;type=walias:mime=YQ==:id=a/b+;Yg==\x07\x1b]5522;type=wdata:id=ab+:mime=YQ==;QQ==\x07\x1b]5522;type=wdata\x07")).stateChanged());
        try std.testing.expectEqual(Terminal.KittyWriteProgress.staged, try terminal.stageKittyClipboardWrite(terminal.consequenceHead().?.id()));
        try std.testing.expectEqual(Terminal.KittyWriteProgress.aborted, try terminal.stageKittyClipboardWrite(terminal.consequenceHead().?.id()));
        try std.testing.expectEqualStrings("\x1b]5522;type=write:status=EINVAL:id=ab+\x1b\\", terminal.replyBytes());
        try std.testing.expect(terminal.kitty_write == null);
        try std.testing.expectEqual(Terminal.KittyWriteProgress.ignored, try terminal.stageKittyClipboardWrite(terminal.consequenceHead().?.id()));
        try std.testing.expect(terminal.consequenceHead() == null);
    }
}

test "XTQMODKEYS reply pressure preserves prior output and permits exact whole-query retry" {
    const padding: [replies.max_bytes]u8 = @splat('p');
    for ([_]i8{ 0, 1, 2, 3, 127, -1 }) |value| for ([_]bool{ false, true }) |eight_bit| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var terminal = try Terminal.init(failing.allocator(), 4, 8);
        defer terminal.deinit();
        var command: [32]u8 = undefined;
        try std.testing.expect((try terminal.feed("\x1b[1;21mA")).stateChanged());
        const set = if (value == -1) "\x1b[>4n" else try std.fmt.bufPrint(&command, "\x1b[>4;{d}m", .{value});
        try std.testing.expectEqual(value != 0, (try terminal.feed(set)).stateChanged());
        try std.testing.expectEqual(value, terminal.interactionState().modify_other_keys);
        if (eight_bit) try std.testing.expect((try terminal.feed("\x1b G")).stateChanged());
        var expected: [32]u8 = undefined;
        const reply = try std.fmt.bufPrint(&expected, "{s}>4;{d}m", .{ if (eight_bit) "\x9b" else "\x1b[", if (value == -1) @as(u16, 65535) else @as(u16, @intCast(value)) });
        const query = if (eight_bit) "\x9b?4m" else "\x1b[?4m";
        const prefix = padding[0 .. replies.max_bytes - reply.len + 1];
        try terminal.reply_buffer.append(prefix);
        const modes = terminal.interactionState();
        const view = terminal.semanticView(0);
        const cell = view.cellInfoAt(0, 0);
        const before = terminal.semanticSequence();
        const content = terminal.contentSequence();
        try std.testing.expectError(error.ReplyLimit, terminal.feed(query));
        try std.testing.expectEqualStrings(prefix, terminal.replyBytes());
        try std.testing.expectEqual(before, terminal.semanticSequence());
        try std.testing.expectEqual(content, terminal.contentSequence());
        try std.testing.expect(!terminal.inputBlocked());
        try terminal.consumeReplyBytes(1);
        try terminal.reply_buffer.bytes_storage.shrinkToLen(failing.allocator());
        const drained = terminal.semanticSequence();
        const drained_content = terminal.contentSequence();
        failing.fail_index = failing.alloc_index;
        failing.resize_fail_index = failing.resize_index;
        try std.testing.expectError(error.OutOfMemory, terminal.feed(query));
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqualStrings(prefix[1..], terminal.replyBytes());
        try std.testing.expectEqual(drained, terminal.semanticSequence());
        try std.testing.expectEqual(drained_content, terminal.contentSequence());
        try std.testing.expect(!terminal.inputBlocked());
        try std.testing.expectEqualDeep(modes, terminal.interactionState());
        try std.testing.expectEqualDeep(cell, terminal.semanticView(0).cellInfoAt(0, 0));
        try std.testing.expectEqual(view.cursor_row, terminal.semanticView(0).cursor_row);
        try std.testing.expectEqual(view.cursor_col, terminal.semanticView(0).cursor_col);
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        const empty = try terminal.feedAtServiceBoundary("", 0);
        try std.testing.expectEqual(@as(usize, 0), empty.consumed);
        try std.testing.expectEqualStrings(prefix[1..], terminal.replyBytes());
        // These fixed reports return a whole-query failure, not retained
        // input. Retry the complete query explicitly after resource relief.
        const request = if (eight_bit) "\x9b?4mZ" else "\x1b[?4mZ";
        const progress = try terminal.feedAtServiceBoundary(request, 0);
        try std.testing.expectEqual(query.len, progress.consumed);
        try std.testing.expect(progress.input_blocked == null);
        try std.testing.expectEqual(@as(usize, replies.max_bytes), terminal.replyBytes().len);
        try std.testing.expectEqualStrings(prefix[1..], terminal.replyBytes()[0 .. prefix.len - 1]);
        try std.testing.expectEqualStrings(reply, terminal.replyBytes()[prefix.len - 1 ..]);
        try std.testing.expectEqualDeep(modes, terminal.interactionState());
        try terminal.consumeReplyBytes(terminal.replyBytes().len);
        try std.testing.expectEqual(@as(usize, 1), (try terminal.feedAtServiceBoundary("Z", 0)).consumed);
        try std.testing.expectEqual(@as(u21, 'Z'), terminal.semanticView(0).cellAt(0, 1));
        try std.testing.expectEqualStrings("", terminal.replyBytes());
    };
}

test "TBC selected grammar clears exact active stops and preserves unsupported forms across splits" {
    const cases = [_]struct { body: []const u8, effect: enum { current, all, ignored } }{
        .{ .body = "g", .effect = .current },
        .{ .body = "0g", .effect = .current },
        .{ .body = "000g", .effect = .current },
        .{ .body = ";g", .effect = .current },
        .{ .body = "0;g", .effect = .current },
        .{ .body = "3g", .effect = .all },
        .{ .body = "003g", .effect = .all },
        .{ .body = "3;g", .effect = .all },
        .{ .body = "1g", .effect = .ignored },
        .{ .body = "2g", .effect = .ignored },
        .{ .body = "4g", .effect = .ignored },
        .{ .body = "5g", .effect = .ignored },
        .{ .body = "5;g", .effect = .ignored },
        .{ .body = "6g", .effect = .ignored },
        .{ .body = "65535g", .effect = .ignored },
        .{ .body = "2147483647g", .effect = .ignored },
        .{ .body = "2147483648g", .effect = .ignored },
        .{ .body = "0: g", .effect = .ignored },
        .{ .body = "0:g", .effect = .ignored },
        .{ .body = "3:g", .effect = .ignored },
        .{ .body = "0:0g", .effect = .ignored },
        .{ .body = "3:0g", .effect = .ignored },
        .{ .body = "0;0g", .effect = .ignored },
        .{ .body = "3;0g", .effect = .ignored },
        .{ .body = "0;;g", .effect = .ignored },
        .{ .body = "3;;g", .effect = .ignored },
        .{ .body = ";3g", .effect = .ignored },
        .{ .body = ">3g", .effect = .ignored },
        .{ .body = "=3g", .effect = .ignored },
        .{ .body = "<3g", .effect = .ignored },
    };
    const a = std.testing.allocator;
    for ([_]bool{ false, true }) |alternate| for ([_][]const u8{ "\x1b[", "\x9b" }) |csi| for (0..cases.len + 16) |i| {
        var intermediate: [3]u8 = .{ '3', ' ', 'g' };
        const case = if (i < cases.len) cases[i] else value: {
            intermediate[1] += @intCast(i - cases.len);
            break :value @TypeOf(cases[0]){ .body = &intermediate, .effect = .ignored };
        };
        var raw: [64]u8 = undefined;
        const query = try std.fmt.bufPrint(&raw, "{s}{s}", .{ csi, case.body });
        for (0..query.len + 1) |split| {
            var failing = std.testing.FailingAllocator.init(a, .{});
            var terminal = try Terminal.init(failing.allocator(), 3, 20);
            defer terminal.deinit();
            try std.testing.expect((try terminal.feed("\x1b[3g\x1b[6G\x1bH\x1b[11G\x1bH\x1b[?1049h\x1b[3g\x1b[9G\x1bH\x1b[17G\x1bH")).stateChanged());
            if (!alternate) try std.testing.expect((try terminal.feed("\x1b[?1049l")).stateChanged());
            const position = try terminal.feed(if (alternate) "\x1b[9G" else "\x1b[6G");
            try std.testing.expect(!position.historyLost());
            try std.testing.expectEqual(if (alternate) @as(u16, 8) else @as(u16, 5), terminal.screen_state.active().cursor.col);
            // Keep a real earlier reply and exact cursor/mode identity.
            try std.testing.expect((try terminal.feed("\x1b[5n")).stateChanged());
            const primary = terminal.screen_state.primary.tab_stops.stops.?;
            const alt = terminal.screen_state.alternate.tab_stops.stops.?;
            var expected_primary: [20]bool = primary[0..20].*;
            var expected_alt: [20]bool = alt[0..20].*;
            const selected = if (alternate) &expected_alt else &expected_primary;
            const active = terminal.screen_state.active();
            const cursor = active.cursor;
            const wrap = active.wrap_pending;
            const before = terminal.semanticSequence();
            const content = terminal.contentSequence();
            const modes = terminal.interactionState();
            const row_generation = active.rowGeneration(0);
            const cell = active.cellInfoAt(0, 0);
            const changed = case.effect != .ignored;
            switch (case.effect) {
                .current => selected[cursor.col] = false,
                .all => @memset(selected, false),
                .ignored => {},
            }
            const allocation = failing.alloc_index;
            const remap = failing.resize_index;
            failing.fail_index = allocation;
            failing.resize_fail_index = remap;
            const first = try terminal.feed(query[0..split]);
            try std.testing.expectEqual(changed and split == query.len, first.stateChanged());
            if (split != query.len) {
                try std.testing.expectEqual(before, terminal.semanticSequence());
                try std.testing.expectEqual(content, terminal.contentSequence());
            }
            const second = try terminal.feed(query[split..]);
            if (second.stateChanged() != (changed and split != query.len)) {
                std.debug.print("TBC unexpected mutation wire={any} split={d} alternate={any}\n", .{ query, split, alternate });
                return error.TestUnexpectedResult;
            }
            try std.testing.expectEqualSlices(bool, &expected_primary, terminal.screen_state.primary.tab_stops.stops.?);
            try std.testing.expectEqualSlices(bool, &expected_alt, terminal.screen_state.alternate.tab_stops.stops.?);
            try std.testing.expectEqual(primary.ptr, terminal.screen_state.primary.tab_stops.stops.?.ptr);
            try std.testing.expectEqual(alt.ptr, terminal.screen_state.alternate.tab_stops.stops.?.ptr);
            try std.testing.expectEqualDeep(cursor, active.cursor);
            try std.testing.expectEqual(wrap, active.wrap_pending);
            try std.testing.expectEqualDeep(modes, terminal.interactionState());
            try std.testing.expectEqual(row_generation, active.rowGeneration(0));
            try std.testing.expectEqualDeep(cell, active.cellInfoAt(0, 0));
            try std.testing.expectEqualStrings("\x1b[0n", terminal.replyBytes());
            const committed = terminal.semanticSequence();
            try std.testing.expectEqual(before + @as(u64, @intFromBool(changed)), committed);
            try std.testing.expectEqual(allocation, failing.alloc_index);
            try std.testing.expectEqual(remap, failing.resize_index);
            try std.testing.expect(!failing.has_induced_failure);
        }
    };
}

test "TBC bank-local clear survives shrink growth discard and selected resets" {
    for ([_]bool{ false, true }) |alternate| {
        var terminal = try Terminal.init(std.testing.allocator, 3, 20);
        defer terminal.deinit();
        const primary = &terminal.screen_state.primary;
        const alt = &terminal.screen_state.alternate;
        try std.testing.expect((try terminal.feed("\x1b[3g\x1b[6G\x1bH\x1b[18G\x1bH\x1b[?1049h\x1b[3g\x1b[7G\x1bH\x1b[19G\x1bH")).stateChanged());
        if (!alternate) try std.testing.expect((try terminal.feed("\x1b[?1049l")).stateChanged());
        // Clear the low stop in one bank; the other must remain intact.
        const clear = if (alternate) "\x1b[7G\x1b[g" else "\x1b[6G\x1b[0g";
        try std.testing.expect((try terminal.feed(clear)).stateChanged());
        try std.testing.expectEqual(alternate, primary.tabStopAt(5));
        try std.testing.expectEqual(!alternate, alt.tabStopAt(6));
        const before = terminal.semanticSequence();
        const p_ptr = primary.tab_stops.stops.?.ptr;
        const a_ptr = alt.tab_stops.stops.?.ptr;
        var prepared = try terminal.prepareResize(4, 10);
        prepared.deinit();
        try std.testing.expectEqual(before, terminal.semanticSequence());
        try std.testing.expectEqual(p_ptr, primary.tab_stops.stops.?.ptr);
        try std.testing.expectEqual(a_ptr, alt.tab_stops.stops.?.ptr);
        try std.testing.expect(primary.tabStopAt(17) and alt.tabStopAt(18));
        try terminal.resize(4, 10);
        try terminal.resize(3, 26);
        // The truncated stops do not reappear; newly allocated columns
        // start with their defaults, while the surviving prefix is exact.
        for (0..26) |i| {
            const col: u16 = @intCast(i);
            const default_new = col == 16 or col == 24;
            try std.testing.expectEqual(default_new or (alternate and col == 5), primary.tabStopAt(col));
            try std.testing.expectEqual(default_new or (!alternate and col == 6), alt.tabStopAt(col));
        }
        // Private ?g is the independent XTQFMTKEYS report, never TBC.
        try std.testing.expect((try terminal.feed("\x1b[?3g")).stateChanged());
        try std.testing.expectEqualStrings("\x1b[>3;0f", terminal.replyBytes());
        try terminal.consumeReplyBytes(terminal.replyBytes().len);
        for (0..26) |i| {
            const col: u16 = @intCast(i);
            const default_new = col == 16 or col == 24;
            try std.testing.expectEqual(default_new or (alternate and col == 5), primary.tabStopAt(col));
            try std.testing.expectEqual(default_new or (!alternate and col == 6), alt.tabStopAt(col));
        }
        // The two allocated owners survive 47,1047,1049 and cursor
        // savepoints; DECSTR restores defaults only on the active bank.
        for ([_][]const u8{ "\x1b[?47", "\x1b[?1047", "\x1b[?1049" }) |bank| {
            var wire: [24]u8 = undefined;
            const command = try std.fmt.bufPrint(&wire, "{s}{c}", .{ bank, if (alternate) @as(u8, 'l') else 'h' });
            try std.testing.expect((try terminal.feed(command)).stateChanged());
            try std.testing.expectEqual(alternate, primary.tabStopAt(5));
            try std.testing.expectEqual(!alternate, alt.tabStopAt(6));
            const restore = try std.fmt.bufPrint(&wire, "{s}{c}", .{ bank, if (alternate) @as(u8, 'h') else 'l' });
            try std.testing.expect((try terminal.feed(restore)).stateChanged());
        }
        try std.testing.expect((try terminal.feed("\x1b7\x1b[3g\x1b8")).stateChanged());
        try std.testing.expect(!terminal.screen_state.active().tabStopAt(16));
        try std.testing.expect((try terminal.feed("\x1b[!p")).stateChanged());
        const active = terminal.screen_state.active();
        const hidden = if (alternate) primary else alt;
        try std.testing.expect(active.tabStopAt(8) and active.tabStopAt(16) and active.tabStopAt(24));
        try std.testing.expect(!hidden.tabStopAt(8) and hidden.tabStopAt(16) and hidden.tabStopAt(24));
        try std.testing.expect((try terminal.feed("\x1bc")).stateChanged());
        for ([_]*Screen{ primary, alt }) |screen| for (0..26) |i| {
            try std.testing.expectEqual(i != 0 and i % 8 == 0, screen.tabStopAt(@intCast(i)));
        };
    }
}

test "tab owner reports only actual stop mutations and retains pending wrap" {
    for ([_]bool{ false, true }) |alternate| {
        var terminal = try Terminal.init(std.testing.allocator, 3, 20);
        defer terminal.deinit();
        if (alternate) try std.testing.expect((try terminal.feed("\x1b[?1049h")).stateChanged());
        // Install a stop at the physical right edge with wrap pending.
        try std.testing.expect((try terminal.feed("\x1b[20GX\x1bH")).stateChanged());
        const active = terminal.screen_state.active();
        try std.testing.expect(active.wrap_pending and active.tabStopAt(19));
        const commands = [_][]const u8{ "\x1bH", "\x1b[g", "\x1b[0g", "\x1b[3g", "\x1b[3g", "\x1b[?5W", "\x1b[?5W" };
        const mutations = [_]bool{ false, true, false, true, false, true, false };
        for (commands, mutations) |command, changed| {
            const before = terminal.semanticSequence();
            const cursor = active.cursor;
            const cell = active.cellInfoAt(0, 19);
            try std.testing.expectEqual(changed, (try terminal.feed(command)).stateChanged());
            try std.testing.expectEqual(before + @as(u64, @intFromBool(changed)), terminal.semanticSequence());
            try std.testing.expect(active.wrap_pending);
            try std.testing.expectEqualDeep(cursor, active.cursor);
            try std.testing.expectEqualDeep(cell, active.cellInfoAt(0, 19));
        }
        try std.testing.expect(active.tabStopAt(8) and active.tabStopAt(16) and !active.tabStopAt(19));
        try std.testing.expectEqualStrings("", terminal.replyBytes());
    }
}

test "DECXCPR reports exact single-page origin coordinates across framings and splits" {
    const cases = [_]struct {
        setup: []const u8,
        row: u16,
        col: u16,
        coordinates: []const u8,
        origin: bool = false,
        pending_wrap: bool = false,
    }{
        .{ .setup = "\x1b[1;1H", .row = 0, .col = 0, .coordinates = "1;1" },
        .{ .setup = "\x1b[3;7r\x1b[?69h\x1b[4;10s\x1b[5;7H", .row = 4, .col = 6, .coordinates = "5;7" },
        .{ .setup = "\x1b[3;7r\x1b[?6h\x1b[2;7H", .row = 3, .col = 6, .coordinates = "2;7", .origin = true },
        .{ .setup = "\x1b[3;7r\x1b[?69h\x1b[4;10s\x1b[?6h\x1b[2;3H", .row = 3, .col = 5, .coordinates = "2;3", .origin = true },
        .{ .setup = "\x1b[3;7r\x1b[?69h\x1b[4;10s\x1b[?6h\x1b[999;999H", .row = 6, .col = 9, .coordinates = "5;7", .origin = true },
        .{ .setup = "\x1b[?69h\x1b[2;6r\x1b[2;8s\x1b[?6h\x1b[2;2H\x1b7\x1b[5;8r\x1b[7;12s\x1b8", .row = 4, .col = 2, .coordinates = "1;1", .origin = true },
        .{ .setup = "\x1b[8;12HX", .row = 7, .col = 11, .coordinates = "8;12", .pending_wrap = true },
    };
    for (cases) |case| for ([_]bool{ false, true }) |alternate| for ([_][]const u8{ "\x1b[", "\x9b" }) |output_csi| {
        var terminal = try Terminal.init(std.testing.allocator, 8, 12);
        defer terminal.deinit();
        if (alternate) try std.testing.expect((try terminal.feed("\x1b[?1049h")).stateChanged());
        try std.testing.expect((try terminal.feed("\x1b[1;31mA")).stateChanged());
        const setup = try terminal.feed(case.setup);
        try std.testing.expect(!setup.historyLost());
        if (output_csi.len == 1) try std.testing.expect((try terminal.feed("\x1b G")).stateChanged());
        const active = terminal.screen_state.activeConst();
        try std.testing.expectEqual(case.row, active.cursor.row);
        try std.testing.expectEqual(case.col, active.cursor.col);
        try std.testing.expectEqual(case.origin, active.origin_mode);
        try std.testing.expectEqual(case.pending_wrap, active.wrap_pending);
        const before_state = MutationObservation.capture(&terminal);
        const modes = terminal.interactionState();
        const primary_savepoint = terminal.primary_savepoint;
        const alternate_savepoint = terminal.alternate_savepoint;
        const row_generation = active.rowGeneration(case.row);
        const cell = active.cellInfoAt(case.row, case.col);
        const logical = terminal.logicalOutputRange();
        for ([_][]const u8{ "\x1b[", "\x9b" }) |input_csi| for ([_][]const u8{ "?6n", "?0006n", "?6;n", "6n", "0006n", "6;n" }) |body| {
            var request_buf: [20]u8 = undefined;
            const request = try std.fmt.bufPrint(&request_buf, "{s}{s}", .{ input_csi, body });
            var reply_buf: [32]u8 = undefined;
            const expected = try std.fmt.bufPrint(&reply_buf, "{s}{s}{s}{s}R", .{ output_csi, if (body[0] == '?') "?" else "", case.coordinates, if (body[0] == '?') ";1" else "" });
            for (0..request.len + 1) |split| {
                const sequence = terminal.semanticSequence();
                const content = terminal.contentSequence();
                const first = try terminal.feed(request[0..split]);
                try std.testing.expectEqual(split == request.len, first.stateChanged());
                if (split != request.len) {
                    try std.testing.expectEqual(sequence, terminal.semanticSequence());
                    try std.testing.expectEqual(content, terminal.contentSequence());
                    try std.testing.expectEqualStrings("", terminal.replyBytes());
                }
                const second = try terminal.feed(request[split..]);
                try std.testing.expectEqual(split != request.len, second.stateChanged());
                try std.testing.expectEqualStrings(expected, terminal.replyBytes());
                try std.testing.expectEqual(sequence + 1, terminal.semanticSequence());
                try std.testing.expectEqualDeep(before_state, MutationObservation.capture(&terminal));
                try std.testing.expectEqualDeep(modes, terminal.interactionState());
                try std.testing.expectEqualDeep(primary_savepoint, terminal.primary_savepoint);
                try std.testing.expectEqualDeep(alternate_savepoint, terminal.alternate_savepoint);
                try std.testing.expectEqual(row_generation, active.rowGeneration(case.row));
                try std.testing.expectEqualDeep(cell, active.cellInfoAt(case.row, case.col));
                try std.testing.expectEqualDeep(logical, terminal.logicalOutputRange());
                try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
                try terminal.consumeReplyBytes(terminal.replyBytes().len);
            }
        };
    };
}

test "DSR rejects colon syntax without disturbing valid cursor and status reports" {
    const bodies = [_][]const u8{
        "?n",     "?0n",   "?1n",  "?7n",   "?65535n", "?2147483647n", "?2147483648n",
        "?6:n",   "6:n",   "?5:n", "5:n",   "?55:n",   "?56:n",        "?996:n",
        "?998:n", "?6:0n", "6:0n", "?6;0n", "6;0n",    "?6;;n",        "?;6n",
        "?6;55n",
    };
    for ([_][]const u8{ "\x1b[", "\x9b" }) |input_csi| for ([_][]const u8{ "\x1b[", "\x9b" }) |output_csi| {
        var terminal = try Terminal.init(std.testing.allocator, 8, 12);
        defer terminal.deinit();
        try std.testing.expect((try terminal.feed("\x1b[3;7r\x1b[?69h\x1b[4;10s\x1b[?6h\x1b[2;3H\x1b[5n")).stateChanged());
        if (output_csi.len == 1) try std.testing.expect((try terminal.feed("\x1b G")).stateChanged());
        const before = MutationObservation.capture(&terminal);
        const modes = terminal.interactionState();
        const revision = terminal.semanticSequence();
        const content = terminal.contentSequence();
        for (0..bodies.len + 16) |i| {
            var intermediate: [4]u8 = .{ '?', '6', ' ', 'n' };
            const body = if (i < bodies.len) bodies[i] else value: {
                intermediate[2] += @intCast(i - bodies.len);
                break :value &intermediate;
            };
            var request_buf: [32]u8 = undefined;
            const request = try std.fmt.bufPrint(&request_buf, "{s}{s}", .{ input_csi, body });
            for (0..request.len + 1) |split| {
                try std.testing.expect(!(try terminal.feed(request[0..split])).stateChanged());
                if ((try terminal.feed(request[split..])).stateChanged()) {
                    std.debug.print("Unexpected DSR mutation wire={any} split={d}\n", .{ request, split });
                    return error.TestUnexpectedResult;
                }
                try std.testing.expectEqual(revision, terminal.semanticSequence());
                try std.testing.expectEqual(content, terminal.contentSequence());
                try std.testing.expectEqualDeep(before, MutationObservation.capture(&terminal));
                try std.testing.expectEqualDeep(modes, terminal.interactionState());
                try std.testing.expectEqualStrings("\x1b[0n", terminal.replyBytes());
                try std.testing.expectEqual(@as(u16, 0), terminal.consequenceCount());
            }
        }
        // Independent adjacent meanings still work and remain ordered.
        try std.testing.expect((try terminal.feed("\x1b[?6n\x1b[6n\x1b[5n\x1b[?5n\x1b[?55n\x1b[?56n")).stateChanged());
        var expected_buf: [128]u8 = undefined;
        const expected = try std.fmt.bufPrint(&expected_buf, "\x1b[0n{s}?2;3;1R{s}2;3R{s}0n{s}0n{s}?50n{s}?57;1n", .{ output_csi, output_csi, output_csi, output_csi, output_csi, output_csi });
        try std.testing.expectEqualStrings(expected, terminal.replyBytes());
        try std.testing.expectEqualDeep(before, MutationObservation.capture(&terminal));
    };
}

test "DECXCPR atomic reply pressure preserves exact state and explicit whole-query retry" {
    const padding: [replies.max_bytes]u8 = @splat('p');
    for ([_]bool{ false, true }) |alternate| for ([_]bool{ false, true }) |relative| for ([_][]const u8{ "\x1b[", "\x9b" }) |output_csi| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var terminal = try Terminal.init(failing.allocator(), 8, 12);
        defer terminal.deinit();
        if (alternate) try std.testing.expect((try terminal.feed("\x1b[?1049h")).stateChanged());
        try std.testing.expect((try terminal.feed("\x1b[3;7r\x1b[?69h\x1b[4;10s")).stateChanged());
        try std.testing.expect((try terminal.feed(if (relative) "\x1b[?6h\x1b[2;3H" else "\x1b[5;7H")).stateChanged());
        try std.testing.expect((try terminal.feed("\x1b7")).stateChanged());
        if (output_csi.len == 1) try std.testing.expect((try terminal.feed("\x1b G")).stateChanged());
        var reply_buf: [32]u8 = undefined;
        const reply = try std.fmt.bufPrint(&reply_buf, "{s}?{s};1R", .{ output_csi, if (relative) "2;3" else "5;7" });
        const request = if (output_csi.len == 1) "\x1b[?6nZ" else "\x9b?6nZ";
        const query = request[0 .. request.len - 1];
        const prefix = padding[0 .. replies.max_bytes - reply.len + 1];
        try terminal.reply_buffer.append(prefix);
        const before = MutationObservation.capture(&terminal);
        const modes = terminal.interactionState();
        const saved = terminal.activeSavepointConst().*;
        const revision = terminal.semanticSequence();
        const content = terminal.contentSequence();
        try std.testing.expectError(error.ReplyLimit, terminal.feed(query));
        try std.testing.expectEqualStrings(prefix, terminal.replyBytes());
        try std.testing.expectEqual(revision, terminal.semanticSequence());
        try std.testing.expectEqual(content, terminal.contentSequence());
        try std.testing.expect(!terminal.inputBlocked());
        try terminal.consumeReplyBytes(1);
        try terminal.reply_buffer.bytes_storage.shrinkToLen(failing.allocator());
        const drained = terminal.semanticSequence();
        const drained_content = terminal.contentSequence();
        failing.fail_index = failing.alloc_index;
        failing.resize_fail_index = failing.resize_index;
        try std.testing.expectError(error.OutOfMemory, terminal.feedAtServiceBoundary(request, 0));
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqualStrings(prefix[1..], terminal.replyBytes());
        try std.testing.expectEqual(drained, terminal.semanticSequence());
        try std.testing.expectEqual(drained_content, terminal.contentSequence());
        try std.testing.expectEqualDeep(before, MutationObservation.capture(&terminal));
        try std.testing.expectEqualDeep(modes, terminal.interactionState());
        try std.testing.expectEqualDeep(saved, terminal.activeSavepointConst().*);
        try std.testing.expect(!terminal.inputBlocked());
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        try std.testing.expectEqual(@as(usize, 0), (try terminal.feedAtServiceBoundary("", 0)).consumed);
        try std.testing.expectEqualStrings(prefix[1..], terminal.replyBytes());
        const admitted = try terminal.feedAtServiceBoundary(request, 0);
        try std.testing.expectEqual(query.len, admitted.consumed);
        try std.testing.expect(admitted.input_blocked == null);
        try std.testing.expectEqual(@as(usize, replies.max_bytes), terminal.replyBytes().len);
        try std.testing.expectEqualStrings(prefix[1..], terminal.replyBytes()[0 .. prefix.len - 1]);
        try std.testing.expectEqualStrings(reply, terminal.replyBytes()[prefix.len - 1 ..]);
        try std.testing.expectEqualDeep(before, MutationObservation.capture(&terminal));
        try std.testing.expectEqualDeep(modes, terminal.interactionState());
        try std.testing.expectEqualDeep(saved, terminal.activeSavepointConst().*);
        try terminal.consumeReplyBytes(terminal.replyBytes().len);
        try std.testing.expectEqual(@as(usize, 1), (try terminal.feedAtServiceBoundary("Z", 0)).consumed);
        try std.testing.expectEqual(@as(u21, 'Z'), terminal.semanticView(0).cellAt(before.cursor.row, before.cursor.col));
        try std.testing.expectEqualStrings("", terminal.replyBytes());
    };
}

test "SD caret follows xterm default counts and bounded regions across every split" {
    const cases = [_]struct { body: []const u8, count: u16 }{
        .{ .body = "^", .count = 1 },
        .{ .body = "0^", .count = 1 },
        .{ .body = "0000^", .count = 1 },
        .{ .body = "1^", .count = 1 },
        .{ .body = "2^", .count = 2 },
        .{ .body = "2;^", .count = 2 },
        .{ .body = "3^", .count = 3 },
        .{ .body = "4^", .count = 4 },
        .{ .body = "5^", .count = 5 },
        .{ .body = "65535^", .count = 65535 },
        .{ .body = "65536^", .count = 65535 },
        .{ .body = "2147483648^", .count = 65535 },
    };
    const regions = [_]struct { setup: []const u8, top: u16, bottom: u16, left: u16, right: u16 }{
        .{ .setup = "", .top = 0, .bottom = 4, .left = 0, .right = 7 },
        .{ .setup = "\x1b[2;4r", .top = 1, .bottom = 3, .left = 0, .right = 7 },
        .{ .setup = "\x1b[2;4r\x1b[?69h\x1b[3;6s", .top = 1, .bottom = 3, .left = 2, .right = 5 },
    };
    const seed = "\x1b[1;1HAAAAAAAA\x1b[2;1HBBBBBBBB\x1b[3;1HCCCCCCCC\x1b[4;1HDDDDDDDD\x1b[5;1HEEEEEEEE";
    for (cases) |case| for (regions) |region| for ([_]bool{ false, true }) |alternate| for ([_][]const u8{ "\x1b[", "\x9b" }) |csi| {
        var raw: [32]u8 = undefined;
        const wire = try std.fmt.bufPrint(&raw, "{s}{s}", .{ csi, case.body });
        for (0..wire.len + 1) |split| {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
            var terminal = try Terminal.initWithHistory(failing.allocator(), 5, 8, 4);
            defer terminal.deinit();
            try std.testing.expect((try terminal.feed("HISTORY\x1b[S" ++ seed ++ "\x1b[?47h" ++ seed)).stateChanged());
            if (!alternate) try std.testing.expect((try terminal.feed("\x1b[?47l")).stateChanged());
            const setup = try terminal.feed(region.setup);
            try std.testing.expect(!setup.historyLost());
            try std.testing.expect((try terminal.feed("\x1b[5;8HX\x1b[5n")).stateChanged());
            const active = terminal.screen_state.active();
            const hidden = if (alternate) &terminal.screen_state.primary else &terminal.screen_state.alternate;
            try std.testing.expect(active.wrap_pending);
            const primary = &terminal.screen_state.primary;
            try std.testing.expectEqual(@as(u32, 1), primary.historyCount());
            const history = primary.historyCellAt(0, 0);
            try std.testing.expectEqual(@as(u32, 'H'), history.codepoint);
            const frontier = primary.historyRowBase();
            const logical = terminal.logicalOutputRange();
            var original: [5][8]Screen.Cell = undefined;
            var hidden_cells: [5][8]Screen.Cell = undefined;
            var hidden_generations: [5]?u64 = undefined;
            for (0..5) |r| {
                original[r] = active.visibleRowCells(@intCast(r))[0..8].*;
                hidden_cells[r] = hidden.visibleRowCells(@intCast(r))[0..8].*;
                hidden_generations[r] = hidden.rowGeneration(@intCast(r));
            }
            const hidden_cursor = hidden.cursor;
            const hidden_origin = hidden.row_origin;
            const cursor = active.cursor;
            const modes = terminal.interactionState();
            const before = terminal.semanticSequence();
            const content = terminal.contentSequence();
            const primary_saved = terminal.primary_savepoint;
            const alternate_saved = terminal.alternate_savepoint;
            const alloc_index = failing.alloc_index;
            const resize_index = failing.resize_index;
            failing.fail_index = alloc_index;
            failing.resize_fail_index = resize_index;
            const first = try terminal.feed(wire[0..split]);
            if (split != wire.len) {
                try std.testing.expect(!first.stateChanged());
                try std.testing.expectEqual(before, terminal.semanticSequence());
                try std.testing.expectEqual(content, terminal.contentSequence());
            }
            const second = try terminal.feed(wire[split..]);
            if (!first.stateChanged() and !second.stateChanged()) {
                std.debug.print("SD caret refused expected scroll wire={any} split={d}\n", .{ wire, split });
                return error.TestUnexpectedResult;
            }
            try std.testing.expectEqual(before + 1, terminal.semanticSequence());
            try std.testing.expect(!first.historyLost() and !second.historyLost());
            const amount = @min(case.count, region.bottom - region.top + 1);
            for (0..5) |r| {
                for (0..8) |c| {
                    if (r < region.top or r > region.bottom or c < region.left or c > region.right) {
                        try std.testing.expectEqualDeep(original[r][c], active.cellInfoAt(@intCast(r), @intCast(c)));
                    } else if (r < region.top + amount) {
                        try std.testing.expectEqual(@as(u21, 0), active.cellAt(@intCast(r), @intCast(c)));
                    } else {
                        try std.testing.expectEqualDeep(original[r - amount][c], active.cellInfoAt(@intCast(r), @intCast(c)));
                    }
                }
                try std.testing.expectEqualDeep(hidden_cells[r], hidden.visibleRowCells(@intCast(r))[0..8].*);
                try std.testing.expectEqual(hidden_generations[r], hidden.rowGeneration(@intCast(r)));
            }
            try std.testing.expectEqualDeep(cursor, active.cursor);
            try std.testing.expect(!active.wrap_pending);
            try std.testing.expectEqualDeep(hidden_cursor, hidden.cursor);
            try std.testing.expectEqual(hidden_origin, hidden.row_origin);
            try std.testing.expectEqualDeep(modes, terminal.interactionState());
            try std.testing.expectEqualDeep(primary_saved, terminal.primary_savepoint);
            try std.testing.expectEqualDeep(alternate_saved, terminal.alternate_savepoint);
            try std.testing.expectEqual(@as(u32, 1), primary.historyCount());
            try std.testing.expectEqual(frontier, primary.historyRowBase());
            try std.testing.expectEqualDeep(history, primary.historyCellAt(0, 0));
            try std.testing.expectEqualDeep(logical, terminal.logicalOutputRange());
            try std.testing.expectEqualStrings("\x1b[0n", terminal.replyBytes());
            try std.testing.expectEqual(alloc_index, failing.alloc_index);
            try std.testing.expectEqual(resize_index, failing.resize_index);
            try std.testing.expect(!failing.has_induced_failure);
        }
    };
}

test "SD caret rejects unsupported syntax without moving cells graphics or pending wrap" {
    const bodies = [_][]const u8{
        "0:^", "2:^", "2:0^", "2;0^", "2;;^", ";2^",
        "?2^", ">2^", "=2^",  "<2^",  "0T",   "0S",
        "0+T",
    };
    for ([_]bool{ false, true }) |alternate| for ([_][]const u8{ "\x1b[", "\x9b" }) |csi| {
        var terminal = try Terminal.initWithHistory(std.testing.allocator, 5, 8, 4);
        defer terminal.deinit();
        if (alternate) try std.testing.expect((try terminal.feed("\x1b[?47h")).stateChanged());
        try terminal.setCellPixelSize(1, 1);
        try std.testing.expect((try terminal.feed("\x1b[2;3H\x1b_Ga=T,f=32,s=1,v=1,i=9,C=1,q=2;AQIDBA==\x1b\\\x1b[5;8HX\x1b[5n")).stateChanged());
        const active = terminal.screen_state.activeConst();
        try std.testing.expect(active.wrap_pending);
        const observation = MutationObservation.capture(&terminal);
        const revision = terminal.semanticSequence();
        const content = terminal.contentSequence();
        const placement = terminal.images(0).placement(0).?;
        const pixel_generation = terminal.images(0).content_generation;
        const cell = active.cellInfoAt(4, 7);
        for (0..bodies.len + 16) |i| {
            var intermediate: [3]u8 = .{ '2', ' ', '^' };
            const body = if (i < bodies.len) bodies[i] else value: {
                intermediate[1] += @intCast(i - bodies.len);
                break :value &intermediate;
            };
            var raw: [32]u8 = undefined;
            const wire = try std.fmt.bufPrint(&raw, "{s}{s}", .{ csi, body });
            for (0..wire.len + 1) |split| {
                try std.testing.expect(!(try terminal.feed(wire[0..split])).stateChanged());
                if ((try terminal.feed(wire[split..])).stateChanged()) {
                    std.debug.print("SD unexpected mutation wire={any} split={d}\n", .{ wire, split });
                    return error.TestUnexpectedResult;
                }
                try std.testing.expectEqual(revision, terminal.semanticSequence());
                try std.testing.expectEqual(content, terminal.contentSequence());
                try std.testing.expectEqualDeep(observation, MutationObservation.capture(&terminal));
                try std.testing.expectEqualDeep(cell, active.cellInfoAt(4, 7));
                try std.testing.expectEqualDeep(placement, terminal.images(0).placement(0).?);
                try std.testing.expectEqual(pixel_generation, terminal.images(0).content_generation);
                try std.testing.expectEqualStrings("\x1b[0n", terminal.replyBytes());
            }
        }
    };
}

test "SD caret clips and retires only admitted active-bank image placements" {
    // All images are named so removing their placement is not permission
    // to free their decoded content. A horizontal crossing stays stationary.
    const seed =
        "\x1b[2;4H\x1b_Ga=T,f=32,s=1,v=2,i=7,C=1,q=2;AQIDBAUGBwg=\x1b\\" ++
        "\x1b[2;2H\x1b_Ga=T,f=32,s=2,v=1,i=8,C=1,q=2;CQoLDA0ODxA=\x1b\\" ++
        "\x1b[5;4H\x1b_Ga=T,f=32,s=1,v=1,i=9,C=1,q=2;ERITFA==\x1b\\";
    for ([_]bool{ false, true }) |alternate| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var terminal = try Terminal.initWithHistory(failing.allocator(), 5, 8, 4);
        defer terminal.deinit();
        try terminal.setCellPixelSize(1, 1);
        try std.testing.expect((try terminal.feed("HISTORY\x1b[S" ++ seed ++ "\x1b[?47h" ++ seed)).stateChanged());
        if (!alternate) try std.testing.expect((try terminal.feed("\x1b[?47l")).stateChanged());
        try std.testing.expect((try terminal.feed("\x1b[2;4r\x1b[?69h\x1b[3;6s\x1b[5;8HX\x1b[5n")).stateChanged());
        const plane = terminal.graphics;
        try std.testing.expectEqual(@as(usize, 6), terminal.images(0).placementCount());
        const Placement = @TypeOf(plane.placement(0).?);
        var prior: [6]Placement = undefined;
        for (&prior, 0..) |*value, i| value.* = plane.placement(i).?;
        const inside = if (alternate) @as(usize, 3) else 0;
        try std.testing.expectEqual(graphicsBank(&terminal), prior[inside].bank);
        try std.testing.expectEqual(@as(u16, 2), prior[inside].rows);
        const content = plane.imageGeneration();
        const history = terminal.screen_state.primary.historyCellAt(0, 0);
        const logical = terminal.logicalOutputRange();
        const allocations = failing.alloc_index;
        const remaps = failing.resize_index;
        failing.fail_index = allocations;
        failing.resize_fail_index = remaps;
        // Two lines leave only the first pixel row of the admitted image
        // within the vertical margins. Its source allocation is retained.
        try std.testing.expect((try terminal.feed("\x1b[2^")).stateChanged());
        try std.testing.expectEqual(@as(usize, 6), terminal.images(0).placementCount());
        for (prior, 0..) |value, i| {
            var expected = value;
            if (i == inside) {
                expected.row += 2;
                expected.rows = 1;
                expected.pixel_height = 1;
                expected.source_height = 1;
            }
            try std.testing.expectEqualDeep(expected, plane.placement(i).?);
        }
        // Saturate at u16 and then at region height. Only the admitted
        // placement retires; crossing/outside/hidden references survive.
        try std.testing.expect((try terminal.feed("\x9b65536^")).stateChanged());
        try std.testing.expectEqual(@as(usize, 5), terminal.images(0).placementCount());
        for (prior, 0..) |value, i| {
            var found = false;
            for (0..5) |j| {
                const current = plane.placement(j).?;
                if (current.identity != value.identity) continue;
                try std.testing.expectEqualDeep(value, current);
                found = true;
            }
            try std.testing.expectEqual(i != inside, found);
        }
        try std.testing.expectEqual(content, plane.imageGeneration());
        try std.testing.expectEqual(@as(usize, 6), terminal.images(0).imageCount());
        try std.testing.expectEqual(@as(u32, 1), terminal.screen_state.primary.historyCount());
        try std.testing.expectEqualDeep(history, terminal.screen_state.primary.historyCellAt(0, 0));
        try std.testing.expectEqualDeep(logical, terminal.logicalOutputRange());
        try std.testing.expectEqualStrings("\x1b[0n", terminal.replyBytes());
        try std.testing.expectEqual(allocations, failing.alloc_index);
        try std.testing.expectEqual(remaps, failing.resize_index);
        try std.testing.expect(!failing.has_induced_failure);
    }
}

test "ED3 clears only active-bank retained rows across exact scalar grammar and splits" {
    const cases = [_]struct { body: []const u8, valid: bool }{
        .{ .body = "3J", .valid = true },
        .{ .body = "003J", .valid = true },
        .{ .body = "3;J", .valid = true },
        .{ .body = "?3J", .valid = true },
        .{ .body = "?003J", .valid = true },
        .{ .body = "?3;J", .valid = true },
        .{ .body = "3:J", .valid = false },
        .{ .body = "?3:J", .valid = false },
        .{ .body = "3:0J", .valid = false },
        .{ .body = "?3:0J", .valid = false },
        .{ .body = "3;0J", .valid = false },
        .{ .body = "?3;0J", .valid = false },
        .{ .body = "3;;J", .valid = false },
        .{ .body = "?3;;J", .valid = false },
        .{ .body = "4J", .valid = false },
        .{ .body = "?4J", .valid = false },
        .{ .body = "65535J", .valid = false },
        .{ .body = "?2147483648J", .valid = false },
        .{ .body = "3K", .valid = false },
        .{ .body = "?3K", .valid = false },
        .{ .body = "2:J", .valid = false },
        .{ .body = "?2:K", .valid = false },
        .{ .body = ">3J", .valid = false },
        .{ .body = "=3J", .valid = false },
        .{ .body = "<3J", .valid = false },
    };
    for ([_]bool{ false, true }) |alternate| for ([_][]const u8{ "\x1b[", "\x9b" }) |csi| for (0..cases.len + 32) |i| {
        var intermediate: [4]u8 = .{ '?', '3', ' ', 'J' };
        const case = if (i < cases.len) cases[i] else value: {
            intermediate[2] += @intCast((i - cases.len) % 16);
            break :value @TypeOf(cases[0]){ .body = intermediate[if (i < cases.len + 16) @as(usize, 1) else 0..], .valid = false };
        };
        var raw: [40]u8 = undefined;
        const request = try std.fmt.bufPrint(&raw, "{s}{s}", .{ csi, case.body });
        for (0..request.len + 1) |split| {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
            var terminal = try Terminal.initWithHistory(failing.allocator(), 3, 8, 4);
            defer terminal.deinit();
            try terminal.setCellPixelSize(1, 1);
            try std.testing.expect((try terminal.feed("old1\r\nold2\r\nLIVE1\r\nLIVE2\r\nLIVE3\x1b[1;2H\x1b[1\"q\x1b[31mP\x1b[0m\x1b[0\"q\x1b[3;5H\x1b_Ga=T,i=7,C=1,q=2,s=1,v=1;AQIDBA==\x1b\\\x1b7\x1b[?47hALT\x1b7")).stateChanged());
            if (!alternate) try std.testing.expect((try terminal.feed("\x1b[?47l")).stateChanged());
            try std.testing.expect((try terminal.feed("\x1b[5n")).stateChanged());
            const primary = &terminal.screen_state.primary;
            const alt = &terminal.screen_state.alternate;
            const active = terminal.screen_state.activeConst();
            try std.testing.expect(!active.wrap_pending);
            try std.testing.expectEqual(@as(u32, 2), primary.historyCount());
            const base = primary.historyRowBase();
            const loss = primary.history_loss_generation;
            const output = terminal.logicalOutputRange();
            const p_save = terminal.primary_savepoint;
            const a_save = terminal.alternate_savepoint;
            const modes = terminal.interactionState();
            const cursor = active.cursor;
            const p_cursor = primary.cursor;
            const a_cursor = alt.cursor;
            var cells: [2][3][8]Screen.Cell = undefined;
            var generations: [2][3]?u64 = undefined;
            var wrapped: [2][3]bool = undefined;
            for ([_]*const Screen{ primary, alt }, 0..) |screen, bank| {
                for (0..3) |r| {
                    cells[bank][r] = screen.visibleRowCells(@intCast(r))[0..8].*;
                    generations[bank][r] = screen.rowGeneration(@intCast(r));
                    wrapped[bank][r] = screen.rowWrapped(@intCast(r));
                }
            }
            var history: [2][8]Screen.Cell = undefined;
            for (0..2) |r| for (0..8) |c| {
                history[r][c] = primary.historyCellAt(@intCast(r), @intCast(c));
            };
            const placement = terminal.graphics.placement(0).?;
            const image = terminal.graphics.image(0).?;
            const generation = terminal.graphics.generation();
            const content_generation = terminal.graphics.imageGeneration();
            const before = terminal.semanticSequence();
            const content = terminal.contentSequence();
            const allocation = failing.alloc_index;
            const remap = failing.resize_index;
            failing.fail_index = allocation;
            failing.resize_fail_index = remap;
            const first = try terminal.feed(request[0..split]);
            if (split != request.len) {
                try std.testing.expect(!first.stateChanged());
                try std.testing.expectEqual(before, terminal.semanticSequence());
                try std.testing.expectEqual(content, terminal.contentSequence());
                try std.testing.expectEqual(@as(u32, 2), primary.historyCount());
            }
            const last = try terminal.feed(request[split..]);
            const changed = case.valid and !alternate;
            if ((first.stateChanged() or last.stateChanged()) != changed) {
                std.debug.print("ED3 unexpected mutation wire={any} split={d} alternate={any}\n", .{ request, split, alternate });
                return error.TestUnexpectedResult;
            }
            try std.testing.expect(!first.historyLost() and !last.historyLost());
            try std.testing.expectEqual(before + @as(u64, @intFromBool(changed)), terminal.semanticSequence());
            try std.testing.expectEqual(if (changed) @as(u32, 0) else 2, primary.historyCount());
            try std.testing.expectEqual(base + @as(u32, if (changed) 2 else 0), primary.historyRowBase());
            if (!changed) for (0..2) |r| {
                for (0..8) |c| try std.testing.expectEqualDeep(history[r][c], primary.historyCellAt(@intCast(r), @intCast(c)));
            };
            try std.testing.expectEqual(@as(u32, 0), alt.historyCount());
            try std.testing.expectEqual(loss, primary.history_loss_generation);
            try std.testing.expectEqualDeep(output, terminal.logicalOutputRange());
            try std.testing.expectEqualDeep(p_save, terminal.primary_savepoint);
            try std.testing.expectEqualDeep(a_save, terminal.alternate_savepoint);
            try std.testing.expectEqualDeep(modes, terminal.interactionState());
            try std.testing.expectEqualDeep(cursor, active.cursor);
            try std.testing.expectEqualDeep(p_cursor, primary.cursor);
            try std.testing.expectEqualDeep(a_cursor, alt.cursor);
            for ([_]*const Screen{ primary, alt }, 0..) |screen, bank| {
                for (0..3) |r| {
                    try std.testing.expectEqualDeep(cells[bank][r], screen.visibleRowCells(@intCast(r))[0..8].*);
                    try std.testing.expectEqual(generations[bank][r], screen.rowGeneration(@intCast(r)));
                    try std.testing.expectEqual(wrapped[bank][r], screen.rowWrapped(@intCast(r)));
                }
            }
            try std.testing.expectEqualDeep(placement, terminal.graphics.placement(0).?);
            try std.testing.expectEqual(image.id, terminal.graphics.image(0).?.id);
            try std.testing.expectEqual(image.pixels.ptr, terminal.graphics.image(0).?.pixels.ptr);
            try std.testing.expectEqual(generation, terminal.graphics.generation());
            try std.testing.expectEqual(content_generation, terminal.graphics.imageGeneration());
            try std.testing.expectEqualStrings("\x1b[0n", terminal.replyBytes());
            const committed = terminal.semanticSequence();
            const committed_content = terminal.contentSequence();
            try std.testing.expect(!(try terminal.feed(request)).stateChanged());
            try std.testing.expectEqual(committed, terminal.semanticSequence());
            try std.testing.expectEqual(committed_content, terminal.contentSequence());
            try std.testing.expectEqual(allocation, failing.alloc_index);
            try std.testing.expectEqual(remap, failing.resize_index);
            try std.testing.expect(!failing.has_induced_failure);
        }
    };
}

test "ED3 retires expired placements and anonymous bytes without touching surviving resources" {
    for ([_][]const u8{ "\x1b[3J", "\x9b?3J" }) |clear| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var terminal = try Terminal.initWithHistory(failing.allocator(), 3, 8, 4);
        defer terminal.deinit();
        try terminal.setCellPixelSize(1, 1);
        try std.testing.expect((try terminal.feed(
            "OLD\x1b[1;1H\x1b_Ga=T,i=7,C=1,q=2,s=1,v=1;AQIDBA==\x1b\\" ++
                "\x1b[1;2H\x1b_Ga=T,C=1,q=2,s=1,v=1;BQYHCA==\x1b\\" ++
                "\x1b[1;3H\x1b_Ga=T,i=8,C=1,q=2,s=1,v=3;CQoLDA0ODxAREhMU\x1b\\" ++
                "\x1b[3;1H\x1b_Ga=T,i=9,C=1,q=2,s=1,v=1;FRYXGA==\x1b\\\n" ++
                "\x1b[?47h\x1b_Ga=T,i=7,C=1,q=2,s=1,v=1;GRobHA==\x1b\\",
        )).stateChanged());
        const plane = terminal.graphics;
        try std.testing.expectEqual(@as(u16, 5), plane.placement_count);
        try std.testing.expectEqual(@as(u16, 5), plane.image_count);
        try std.testing.expectEqual(@as(u32, 1), terminal.screen_state.primary.historyCount());
        const Placement = @TypeOf(plane.placement(0).?);
        var prior: [5]Placement = undefined;
        for (&prior, 0..) |*value, i| value.* = plane.placement(i).?;
        const anonymous = prior[1].image_id;
        const content = plane.imageGeneration();
        const generation = plane.generation();
        const storage = plane.storage_bytes;
        const base = terminal.screen_state.primary.historyRowBase();
        // Alternate history is empty. This clear cannot reach primary.
        try std.testing.expect(!(try terminal.feed(clear)).stateChanged());
        try std.testing.expectEqual(generation, plane.generation());
        try std.testing.expectEqual(@as(u32, 1), terminal.screen_state.primary.historyCount());
        try std.testing.expect((try terminal.feed("\x1b[?47l\x1b[5n")).stateChanged());
        const cursor = terminal.screen_state.primary.cursor;
        const allocation = failing.alloc_index;
        const remap = failing.resize_index;
        failing.fail_index = allocation;
        failing.resize_fail_index = remap;
        const result = try terminal.feed(clear);
        try std.testing.expect(result.stateChanged() and result.mutations.images and result.mutations.viewport);
        try std.testing.expect(!result.historyLost());
        try std.testing.expectEqual(base + 1, terminal.screen_state.primary.historyRowBase());
        try std.testing.expectEqual(@as(u32, 0), terminal.screen_state.primary.historyCount());
        try std.testing.expectEqual(@as(u16, 3), plane.placement_count);
        try std.testing.expectEqual(@as(u16, 4), plane.image_count);
        try std.testing.expectEqual(storage - 4, plane.storage_bytes);
        try std.testing.expectEqual(generation + 1, plane.generation());
        try std.testing.expect(plane.imageGeneration() > content);
        for (prior, 0..) |old, i| {
            var found = false;
            for (0..plane.placement_count) |j| {
                const current = plane.placement(j).?;
                if (current.identity != old.identity) continue;
                try std.testing.expectEqualDeep(old, current);
                found = true;
            }
            try std.testing.expectEqual(i >= 2, found);
            var decoded = false;
            for (0..plane.image_count) |j| {
                if (plane.image(j).?.id == old.image_id) decoded = true;
                try std.testing.expect(plane.image(j).?.id != anonymous);
            }
            try std.testing.expectEqual(i != 1, decoded);
        }
        try std.testing.expectEqualDeep(cursor, terminal.screen_state.primary.cursor);
        try std.testing.expectEqualStrings("\x1b[0n", terminal.replyBytes());
        try std.testing.expect(!(try terminal.feed(clear)).stateChanged());
        try std.testing.expectEqual(generation + 1, plane.generation());
        try std.testing.expectEqual(allocation, failing.alloc_index);
        try std.testing.expectEqual(remap, failing.resize_index);
        try std.testing.expect(!failing.has_induced_failure);
    }
}

test "ED3 empty history preserves cells and follows existing pending-wrap cancellation" {
    for ([_]u16{ 0, 4 }) |capacity| for ([_]bool{ false, true }) |alternate| for ([_][]const u8{ "\x1b[3J", "\x9b?3J" }) |clear| {
        var terminal = try Terminal.initWithHistory(std.testing.allocator, 2, 8, capacity);
        defer terminal.deinit();
        if (alternate) try std.testing.expect((try terminal.feed("\x1b[?47h")).stateChanged());
        try std.testing.expect((try terminal.feed("\x1b[2;8HX")).stateChanged());
        const screen = terminal.screen_state.activeConst();
        try std.testing.expect(screen.wrap_pending);
        try std.testing.expectEqual(@as(u32, 0), screen.historyCount());
        const cursor = screen.cursor;
        const cell = screen.cellInfoAt(1, 7);
        const row_generation = screen.rowGeneration(1);
        const base = screen.historyRowBase();
        const before = terminal.semanticSequence();
        const result = try terminal.feed(clear);
        try std.testing.expect(result.stateChanged());
        try std.testing.expect(!result.historyLost());
        try std.testing.expect(!screen.wrap_pending);
        try std.testing.expectEqualDeep(cursor, screen.cursor);
        try std.testing.expectEqualDeep(cell, screen.cellInfoAt(1, 7));
        try std.testing.expectEqual(row_generation, screen.rowGeneration(1));
        try std.testing.expectEqual(base, screen.historyRowBase());
        try std.testing.expectEqual(before + 1, terminal.semanticSequence());
        try std.testing.expect(!(try terminal.feed(clear)).stateChanged());
        try std.testing.expectEqual(before + 1, terminal.semanticSequence());
    };
}

test "SGR21 preserves independent rendition fields across both banks framings and splits" {
    // The chosen style is a single underline selector, not Linux-console
    // intensity reset. Other SGR groups keep their existing ownership.
    const cases = [_]struct {
        body: []const u8,
        style: ?Screen.UnderlineStyle = .double,
        intensity_reset: bool = false,
        color_reset: bool = false,
        complete_reset: bool = false,
        indexed_fg: bool = false,
        indexed_underline: bool = false,
    }{
        .{ .body = "21" },
        .{ .body = "00021" },
        .{ .body = "21;" },
        .{ .body = "4:2" },
        .{ .body = "21;22", .intensity_reset = true },
        .{ .body = "22;21", .intensity_reset = true },
        .{ .body = "24;21" },
        .{ .body = "21;24", .style = null },
        .{ .body = "4;21" },
        .{ .body = "21;4", .style = .straight },
        .{ .body = "21;59", .color_reset = true },
        .{ .body = "59;21", .color_reset = true },
        .{ .body = "21;0", .style = null, .complete_reset = true },
        .{ .body = "21:24:22" },
        .{ .body = "999:21", .style = .curly },
        .{ .body = "4:21", .style = .curly },
        .{ .body = "38;5;21", .style = .curly, .indexed_fg = true },
        .{ .body = "58;5;21", .style = .curly, .indexed_underline = true },
        .{ .body = "38:5:21", .style = .curly, .indexed_fg = true },
    };
    for ([_]bool{ false, true }) |alternate| for ([_][]const u8{ "\x1b[", "\x9b" }) |csi| for (cases) |case| {
        var raw: [64]u8 = undefined;
        const wire = try std.fmt.bufPrint(&raw, "{s}{s}m", .{ csi, case.body });
        for (0..wire.len + 1) |split| {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
            var terminal = try Terminal.init(failing.allocator(), 3, 8);
            defer terminal.deinit();
            if (alternate) try std.testing.expect((try terminal.feed("\x1b[?47h")).stateChanged());
            try std.testing.expect((try terminal.feed("\x1b]8;;https://example.invalid\x07\x1b[1\"q\x1b[1;1:2;2;3;4:3;5;7;8;9;31;44;58;2;70;80;90;51;73mA\x1b[5n")).stateChanged());
            const active = terminal.screen_state.active();
            const hidden = if (alternate) &terminal.screen_state.primary else &terminal.screen_state.alternate;
            const before_attrs = active.current_attrs;
            const hidden_attrs = hidden.current_attrs;
            const before_cell = active.cellInfoAt(0, 0);
            const row_generation = active.rowGeneration(0);
            const cursor = active.cursor;
            const modes = terminal.interactionState();
            try std.testing.expect(before_attrs.underline and before_attrs.underline_style == .curly);
            try std.testing.expect(before_attrs.bold and before_attrs.dim and before_attrs.shadow and before_attrs.link_id != 0 and before_attrs.protected != .none);
            var expected = before_attrs;
            if (case.complete_reset) {
                expected = Screen.default_cell_attrs;
                expected.protected = before_attrs.protected;
                expected.link_id = before_attrs.link_id;
            }
            expected.underline = case.style != null;
            expected.underline_style = case.style orelse .straight;
            if (case.intensity_reset) {
                expected.bold = false;
                expected.dim = false;
                expected.shadow = false;
            }
            if (case.color_reset) expected.underline_color = Screen.default_underline_color;
            if (case.indexed_fg) expected.fg = Screen.Color.indexed(21);
            if (case.indexed_underline) expected.underline_color = Screen.Color.indexed(21);
            const changed = !std.meta.eql(expected, before_attrs);
            const sequence = terminal.semanticSequence();
            const allocation = failing.alloc_index;
            const remap = failing.resize_index;
            failing.fail_index = allocation;
            failing.resize_fail_index = remap;
            const first = try terminal.feed(wire[0..split]);
            try std.testing.expectEqual(changed and split == wire.len, first.stateChanged());
            const last = try terminal.feed(wire[split..]);
            try std.testing.expectEqual(changed and split != wire.len, last.stateChanged());
            try std.testing.expectEqualDeep(expected, active.current_attrs);
            try std.testing.expectEqualDeep(hidden_attrs, hidden.current_attrs);
            try std.testing.expectEqualDeep(before_cell, active.cellInfoAt(0, 0));
            try std.testing.expectEqual(row_generation, active.rowGeneration(0));
            try std.testing.expectEqualDeep(cursor, active.cursor);
            try std.testing.expectEqualDeep(modes, terminal.interactionState());
            try std.testing.expectEqual(sequence + @as(u64, @intFromBool(changed)), terminal.semanticSequence());
            try std.testing.expectEqualStrings("\x1b[0n", terminal.replyBytes());
            try std.testing.expect(!(try terminal.feed(wire)).stateChanged());
            try std.testing.expectEqual(allocation, failing.alloc_index);
            try std.testing.expectEqual(remap, failing.resize_index);
            try std.testing.expect(!failing.has_induced_failure);
            try std.testing.expect((try terminal.feed("B")).stateChanged());
            try std.testing.expectEqualDeep(expected, active.cellInfoAt(0, 1).attrs);
        }
    };
}

test "SGR21 decorated spaces participate in caller-clocked blink and retire exactly" {
    for ([_][]const u8{ "\x1b[21;5m", "\x9b4:2;5m", "\x1b[4;5m", "\x1b[9;5m" }) |style| {
        var terminal = try Terminal.init(std.testing.allocator, 2, 8);
        defer terminal.deinit();
        try std.testing.expect((try terminal.feed(style)).stateChanged());
        try std.testing.expect((try terminal.feed(" \x1b[0m")).stateChanged());
        const before = terminal.semanticSequence();
        const content = terminal.contentSequence();
        const cell = terminal.semanticView(0).cellInfoAt(0, 0);
        try std.testing.expectEqual(@as(u32, ' '), cell.codepoint);
        const start = terminal.serviceAnimations(100 * std.time.ns_per_ms);
        try std.testing.expectEqual(@as(?u32, 500), start.next_ms);
        try std.testing.expect(!start.changed and terminal.textBlinkVisible());
        const hidden = terminal.serviceAnimations(600 * std.time.ns_per_ms);
        try std.testing.expect(hidden.changed and !terminal.textBlinkVisible());
        try std.testing.expectEqual(@as(?u32, 500), hidden.next_ms);
        try std.testing.expectEqual(before, terminal.semanticSequence());
        try std.testing.expectEqual(content, terminal.contentSequence());
        try std.testing.expectEqualDeep(cell, terminal.semanticView(0).cellInfoAt(0, 0));
        try std.testing.expect((try terminal.feed("\x1b[H\x1b[2K")).stateChanged());
        try std.testing.expectEqual(@as(?u32, null), terminal.serviceAnimations(1100 * std.time.ns_per_ms).next_ms);
        try std.testing.expect(terminal.textBlinkVisible());
    }
    for ([_][]const u8{ "\x1b[5m ", "\x1b[21;5;8m ", "\x1b[21;5m\x1b[2J" }) |wire| {
        var terminal = try Terminal.init(std.testing.allocator, 2, 8);
        defer terminal.deinit();
        try std.testing.expect((try terminal.feed(wire)).stateChanged());
        try std.testing.expectEqual(@as(?u32, null), terminal.serviceAnimations(0).next_ms);
    }
}

test "SGR21 savepoints bank switches history and resets preserve exact retained rendition" {
    var terminal = try Terminal.initWithHistory(std.testing.allocator, 3, 8, 8);
    defer terminal.deinit();
    try std.testing.expect((try terminal.feed("\x1b[21;1;58;2;70;80;90mA\x1b7\x1b[24;22;59mB\x1b8C")).stateChanged());
    const primary = &terminal.screen_state.primary;
    const alternate = &terminal.screen_state.alternate;
    const expected = primary.cellInfoAt(0, 0).attrs;
    try std.testing.expect(expected.underline and expected.underline_style == .double and expected.bold);
    try std.testing.expectEqualDeep(expected, primary.cellInfoAt(0, 1).attrs);
    try std.testing.expectEqualDeep(expected, primary.current_attrs);
    try std.testing.expect((try terminal.feed("\x1b[?1049h\x1b[4mX\x1b7\x1b[21mY\x1b8Z")).stateChanged());
    try std.testing.expectEqual(Screen.UnderlineStyle.straight, alternate.cellInfoAt(0, 1).attrs.underline_style);
    try std.testing.expectEqualDeep(expected, primary.current_attrs);
    try std.testing.expect((try terminal.feed("\x1b[?1049l\x1b[!p")).stateChanged());
    try std.testing.expect(!primary.current_attrs.underline);
    try std.testing.expectEqualDeep(expected, primary.cellInfoAt(0, 0).attrs);
    try std.testing.expectEqualDeep(expected, primary.cellInfoAt(0, 1).attrs);
    try std.testing.expect((try terminal.feed("\x1b[3;1H\n")).stateChanged());
    try std.testing.expectEqual(@as(u32, 1), primary.historyCount());
    try std.testing.expectEqualDeep(expected, primary.historyCellAt(0, 0).attrs);
    try terminal.resize(3, 10);
    // The widened grid may bring the retained row back into view.
    const oldest = terminal.semanticView(terminal.semanticView(0).history_count);
    try std.testing.expectEqualDeep(expected, oldest.cellInfoAt(0, 0).attrs);
    try std.testing.expect((try terminal.feed("\x1bcN")).stateChanged());
    try std.testing.expectEqualDeep(Screen.default_cell_attrs, primary.cellInfoAt(0, 0).attrs);
    try std.testing.expectEqual(@as(u32, 0), primary.historyCount());
    try std.testing.expect(!primary.current_attrs.underline and !alternate.current_attrs.underline);
}

test "DECCARA omission and explicit reset preserve exact bank cluster and retained history ownership" {
    const cases = [_]struct {
        body: []const u8,
        reset: enum { none, all, wide_lead, scaled_lead, continuation } = .none,
    }{
        .{ .body = "", .reset = .all },
        .{ .body = "0" },
        .{ .body = "1" },
        .{ .body = "1;1" },
        .{ .body = "1;1;4" },
        .{ .body = "1;1;4;8" },
        .{ .body = ";;;;" },
        .{ .body = "1;1;4;8;" },
        .{ .body = "1;1;1;1;0", .reset = .wide_lead },
        .{ .body = "1;1;1;1;;", .reset = .wide_lead },
        .{ .body = "1;1;1;1;0;", .reset = .wide_lead },
        .{ .body = ";;;;;", .reset = .all },
        .{ .body = ";;;;0", .reset = .all },
        .{ .body = "2;3;2;3;0", .reset = .scaled_lead },
        .{ .body = "3;4;3;4;0", .reset = .continuation },
        .{ .body = "1;1;1;1;999" },
        .{ .body = "1;1;1;1;38:2:1:2" },
        .{ .body = "1;1;1;1;48;2;1;2" },
        .{ .body = "1:1;1;1;1;0" },
        .{ .body = "1;1;1;1:0" },
        .{ .body = "1;1;1;1:" },
        .{ .body = "99;1;100;8;0" },
        .{ .body = "4;1;1;8;0" },
        .{ .body = "1;8;1;1;0" },
        .{ .body = "?1;1;4;8;0" },
        .{ .body = ">1;1;4;8;0" },
        .{ .body = "=1;1;4;8;0" },
        .{ .body = "<1;1;4;8;0" },
    };
    const seed =
        "\x1b[2*x\x1b[1;2;3;21;5;7;9;31;44;58;2;70;80;90m\x1b[1\"q\x1b]8;;https://example.invalid\x07" ++
        "\x1b[1;1H中\xcc\x81\xcc\xa7\xcc\x88\xcc\x84" ++
        "\x1b[2;3H\x1b]66;s=2;X\xcc\x81\xcc\xa7\xcc\x88\xcc\x84\x07" ++
        "\x1b[4;8HZ\x1b7";
    for ([_]bool{ false, true }) |alternate| for ([_][]const u8{ "\x1b[", "\x9b" }) |csi| for (cases) |case| {
        var raw: [128]u8 = undefined;
        const wire = try std.fmt.bufPrint(&raw, "{s}{s}$r", .{ csi, case.body });
        for (0..wire.len + 1) |split| {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
            var terminal = try Terminal.initWithHistory(failing.allocator(), 4, 8, 4);
            defer terminal.deinit();
            try terminal.setCellPixelSize(1, 1);
            try std.testing.expect((try terminal.feed("OLD\x1b[S" ++ seed ++ "\x1b[?47h" ++ seed)).stateChanged());
            if (!alternate) {
                try std.testing.expect((try terminal.feed("\x1b[?47l")).stateChanged());
                // Bank switching preserves each pen. Re-establish the
                // primary pending-wrap witness without altering the cluster.
                try std.testing.expect((try terminal.feed("\x1b[4;8HZ")).stateChanged());
            }
            try std.testing.expect((try terminal.feed("\x1b[5n")).stateChanged());
            const active = terminal.screen_state.activeConst();
            const hidden = if (alternate) &terminal.screen_state.primary else &terminal.screen_state.alternate;
            const primary = &terminal.screen_state.primary;
            try std.testing.expect(active.wrap_pending);
            try std.testing.expectEqual(@as(u32, 1), primary.historyCount());
            const history = primary.historyCellAt(0, 0);
            const base = primary.historyRowBase();
            const observation = MutationObservation.capture(&terminal);
            const logical = terminal.logicalOutputRange();
            const modes = terminal.interactionState();
            const active_pen = active.current_attrs;
            const hidden_pen = hidden.current_attrs;
            const saved_primary = terminal.primary_savepoint;
            const saved_alternate = terminal.alternate_savepoint;
            const before = terminal.semanticSequence();
            const content = terminal.contentSequence();
            var expected: [4][8]Screen.Cell = undefined;
            var hidden_cells: [4][8]Screen.Cell = undefined;
            var active_generations: [4]?u64 = undefined;
            var hidden_generations: [4]?u64 = undefined;
            var active_background: [4]?u64 = undefined;
            var hidden_background: [4]?u64 = undefined;
            var affected: [4]bool = @splat(false);
            var dependent: [4]bool = @splat(false);
            for (0..4) |r| {
                active_generations[r] = active.rowGeneration(@intCast(r));
                hidden_generations[r] = hidden.rowGeneration(@intCast(r));
                active_background[r] = active.rowBackgroundGeneration(@intCast(r));
                hidden_background[r] = hidden.rowBackgroundGeneration(@intCast(r));
                hidden_cells[r] = hidden.visibleRowCells(@intCast(r))[0..8].*;
                for (0..8) |c| {
                    const old = active.cellInfoAt(@intCast(r), @intCast(c));
                    expected[r][c] = old;
                    const selected = switch (case.reset) {
                        .none => false,
                        .all => true,
                        .wide_lead => r == 0 and c == 0,
                        .scaled_lead => r == 1 and c == 2,
                        .continuation => r == 2 and c == 3,
                    };
                    if (!selected) continue;
                    var reset = Screen.default_cell_attrs;
                    reset.protected = old.attrs.protected;
                    reset.link_id = old.attrs.link_id;
                    if (!std.meta.eql(reset, old.attrs)) {
                        affected[r] = true;
                        if (old.x == 0 and old.y == 0 and old.height > 1) {
                            for (r + 1..@min(4, r + old.height)) |lower| dependent[lower] = true;
                        }
                    }
                    expected[r][c].attrs = reset;
                }
            }
            try std.testing.expectEqual(@as(u8, 2), expected[0][0].width);
            try std.testing.expectEqual(@as(u8, 2), expected[1][2].height);
            try std.testing.expect(expected[0][0].attrs.link_id != 0 and expected[0][0].attrs.protected == .dec);
            var scalars: [24]u32 = undefined;
            try std.testing.expectEqualSlices(u32, &.{ 0x4e2d, 0x301, 0x327, 0x308, 0x304 }, active.cellScalarsAt(0, 1, &scalars));
            try std.testing.expectEqualSlices(u32, &.{ 'X', 0x301, 0x327, 0x308, 0x304 }, active.cellScalarsAt(2, 3, &scalars));
            const allocation = failing.alloc_index;
            const remap = failing.resize_index;
            failing.fail_index = allocation;
            failing.resize_fail_index = remap;
            const changed = case.reset != .none;
            const first = try terminal.feed(wire[0..split]);
            try std.testing.expectEqual(changed and split == wire.len, first.stateChanged());
            if (split != wire.len) {
                try std.testing.expectEqual(before, terminal.semanticSequence());
                try std.testing.expectEqual(content, terminal.contentSequence());
            }
            const last = try terminal.feed(wire[split..]);
            if (last.stateChanged() != (changed and split != wire.len)) {
                std.debug.print("DECCARA unexpected mutation wire={any} split={d} alternate={any}\n", .{ wire, split, alternate });
                return error.TestUnexpectedResult;
            }
            try std.testing.expectEqual(before + @as(u64, @intFromBool(changed)), terminal.semanticSequence());
            for (0..4) |r| {
                try std.testing.expectEqualDeep(expected[r], active.visibleRowCells(@intCast(r))[0..8].*);
                try std.testing.expectEqualDeep(hidden_cells[r], hidden.visibleRowCells(@intCast(r))[0..8].*);
                try std.testing.expectEqual(affected[r] or dependent[r], active_generations[r] != active.rowGeneration(@intCast(r)));
                try std.testing.expectEqual(affected[r], active_background[r] != active.rowBackgroundGeneration(@intCast(r)));
                try std.testing.expectEqual(hidden_generations[r], hidden.rowGeneration(@intCast(r)));
                try std.testing.expectEqual(hidden_background[r], hidden.rowBackgroundGeneration(@intCast(r)));
            }
            try std.testing.expectEqualSlices(u32, &.{ 0x4e2d, 0x301, 0x327, 0x308, 0x304 }, active.cellScalarsAt(0, 1, &scalars));
            try std.testing.expectEqualSlices(u32, &.{ 'X', 0x301, 0x327, 0x308, 0x304 }, active.cellScalarsAt(2, 3, &scalars));
            try std.testing.expectEqualDeep(observation, MutationObservation.capture(&terminal));
            try std.testing.expectEqualDeep(logical, terminal.logicalOutputRange());
            try std.testing.expectEqualDeep(modes, terminal.interactionState());
            try std.testing.expectEqualDeep(active_pen, active.current_attrs);
            try std.testing.expectEqualDeep(hidden_pen, hidden.current_attrs);
            try std.testing.expectEqualDeep(saved_primary, terminal.primary_savepoint);
            try std.testing.expectEqualDeep(saved_alternate, terminal.alternate_savepoint);
            try std.testing.expectEqual(@as(u32, 1), primary.historyCount());
            try std.testing.expectEqual(base, primary.historyRowBase());
            try std.testing.expectEqualDeep(history, primary.historyCellAt(0, 0));
            try std.testing.expectEqualStrings("\x1b[0n", terminal.replyBytes());
            const committed = terminal.semanticSequence();
            const committed_content = terminal.contentSequence();
            try std.testing.expect(!(try terminal.feed(wire)).stateChanged());
            try std.testing.expectEqual(committed, terminal.semanticSequence());
            try std.testing.expectEqual(committed_content, terminal.contentSequence());
            try std.testing.expectEqual(allocation, failing.alloc_index);
            try std.testing.expectEqual(remap, failing.resize_index);
            try std.testing.expect(!failing.has_induced_failure);
        }
    };
}

test "direct RIS discards incomplete control captures without consuming successor text" {
    const fragments = [_][]const u8{
        "\x1b",                       "\x1b(",                           "\x1b[31",      "\x9b?1049",
        "\x1b]0;retired",             "\x1b]5522;type=write:id=retired", "\x1bP$qm",     "\x90q~~~~",
        "\x1b_Ga=T,i=7,s=1,v=1;AQID", "\x9fretired",                     "\x1b^retired", "\x1bXretired",
        "\x1bkretired",               "\xe2\x82",
    };
    for (fragments) |fragment| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var terminal = try Terminal.initWithHistory(failing.allocator(), 2, 8, 4);
        defer terminal.deinit();
        try std.testing.expect((try terminal.feed("old\r\nline\r\nnew\x1b[5n\x1b]52;c;?\x07")).stateChanged());
        const request = terminal.consequenceHead().?.id();
        const retained = terminal.semanticView(0);
        const logical = terminal.logicalOutputRange();
        const epoch = terminal.resetSequence();
        const incomplete = try terminal.feed(fragment);
        try std.testing.expect(!incomplete.stateChanged());
        const before = terminal.semanticSequence();
        const allocations = failing.alloc_index;
        const remaps = failing.resize_index;
        failing.fail_index = allocations;
        failing.resize_fail_index = remaps;
        terminal.hardReset();
        try std.testing.expectEqual(before + 1, terminal.semanticSequence());
        try std.testing.expectEqual(epoch + 1, terminal.resetSequence());
        try std.testing.expectEqual(retained.history_row_base + retained.history_count, terminal.semanticView(0).history_row_base);
        try std.testing.expectEqualDeep(logical, terminal.logicalOutputRange());
        try std.testing.expect(!terminal.stream_state.dcs.active);
        try std.testing.expect(terminal.stream_state.string.kind == null);
        try std.testing.expectEqual(@as(usize, 0), terminal.stream_state.dcs.bytes.items.len);
        try std.testing.expectEqual(@as(usize, 0), terminal.stream_state.string.bytes.items.len);
        try std.testing.expect(!terminal.inputBlocked());
        const successor = try terminal.feedAtServiceBoundary("Z", 0);
        if (!successor.summary.stateChanged() or terminal.semanticView(0).cellAt(0, 0) != 'Z') {
            std.debug.print("RIS retained incomplete control {any}\n", .{fragment});
            return error.TestUnexpectedResult;
        }
        try std.testing.expectEqual(@as(usize, 1), successor.consumed);
        try std.testing.expectEqual(@as(u21, 'Z'), terminal.semanticView(0).cellAt(0, 0));
        try std.testing.expectEqualStrings("\x1b[0n", terminal.replyBytes());
        try std.testing.expectEqual(@as(u16, 1), terminal.consequenceCount());
        try std.testing.expectEqual(request, terminal.consequenceHead().?.id());
        try std.testing.expectEqual(@as(u16, 0), terminal.graphics.image_count);
        try std.testing.expectEqual(allocations, failing.alloc_index);
        try std.testing.expectEqual(remaps, failing.resize_index);
        try std.testing.expect(!failing.has_induced_failure);
    }
}

test "RIS retires old text blink phase before successor blink admission" {
    for ([_]bool{ false, true }) |parsed| {
        var terminal = try Terminal.init(std.testing.allocator, 2, 8);
        defer terminal.deinit();
        try std.testing.expect((try terminal.feed("\x1b[21;5m ")).stateChanged());
        try std.testing.expectEqual(@as(?u32, 500), terminal.serviceAnimations(100 * std.time.ns_per_ms).next_ms);
        try std.testing.expect(terminal.serviceAnimations(600 * std.time.ns_per_ms).changed);
        try std.testing.expect(!terminal.textBlinkVisible());
        const revision = terminal.semanticSequence();
        if (parsed) {
            try std.testing.expect((try terminal.feed("\x1bc")).stateChanged());
        } else terminal.hardReset();
        try std.testing.expectEqual(revision + 1, terminal.semanticSequence());
        try std.testing.expect(terminal.textBlinkVisible());
        // No idle service is required between reset and new admitted ink.
        try std.testing.expect((try terminal.feed("\x1b[21;5m ")).stateChanged());
        const successor = terminal.serviceAnimations(601 * std.time.ns_per_ms);
        try std.testing.expect(!successor.changed and terminal.textBlinkVisible());
        try std.testing.expectEqual(@as(?u32, 500), successor.next_ms);
        try std.testing.expect(terminal.serviceAnimations(1101 * std.time.ns_per_ms).changed);
        try std.testing.expect(!terminal.textBlinkVisible());
    }
}

test "Kitty top anchored history scroll compensates lower margin crossing roots" {
    const operations = [_][]const u8{ "\n", "\x1bE", "\x1b[S", "\x9bS" };
    for (operations) |wire| for ([_]u16{ 1, 4 }) |capacity| {
        var terminal = try Terminal.initWithHistory(std.testing.allocator, 5, 8, capacity);
        defer terminal.deinit();
        try terminal.setCellPixelSize(1, 1);
        // One contained image follows the retained history row. A two-row
        // image crosses the lower margin, and a third belongs to a fixed row.
        // The alternate bank has an independent image with the same client ID.
        try std.testing.expect((try terminal.feed(
            "\x1b[2;1H\x1b_Ga=T,i=7,C=1,q=2,s=1,v=1;AQIDBA==\x1b\\" ++
                "\x1b[3;3H\x1b_Ga=T,i=8,C=1,q=2,s=1,v=2;BQYHCAkKCww=\x1b\\" ++
                "\x1b[5;5H\x1b_Ga=T,i=9,C=1,q=2,s=1,v=1;DQ4PEA==\x1b\\" ++
                "\x1b[?47h\x1b_Ga=T,i=8,C=1,q=2,s=1,v=1;ERITFA==\x1b\\\x1b[?47l" ++
                "\x1b[1;3r\x1b[3;1H\x1b[5n",
        )).stateChanged());
        const plane = terminal.graphics;
        try std.testing.expectEqual(@as(u16, 4), plane.placement_count);
        const Placement = @TypeOf(plane.placement(0).?);
        var original: [4]Placement = undefined;
        for (&original, 0..) |*p, i| p.* = plane.placement(i).?;
        const content = plane.imageGeneration();
        const storage = plane.storage_bytes;
        for (1..3) |step| {
            try std.testing.expect((try terminal.feed(wire)).stateChanged());
            try std.testing.expectEqual(@as(u64, @intCast(step)), graphicsScreenOrigin(&terminal));
            try std.testing.expectEqual(@as(u32, @intCast(@min(step, capacity))), terminal.semanticView(0).history_count);
            for (original, 0..) |p, i| {
                var expected = p;
                if (i == 1 or i == 2) expected.row += step;
                try std.testing.expectEqualDeep(expected, plane.placement(i).?);
            }
            try std.testing.expectEqual(@as(u16, 2), terminal.images(0).placement(1).?.row);
            try std.testing.expectEqual(@as(u16, 4), terminal.images(0).placement(2).?.row);
            try std.testing.expectEqual(content, plane.imageGeneration());
            try std.testing.expectEqual(storage, plane.storage_bytes);
            try std.testing.expectEqualStrings("\x1b[0n", terminal.replyBytes());
        }
        try std.testing.expect(terminal.images(0).placement(0) == null);
        try std.testing.expectEqual(@as(u16, 0), terminal.images(1).placement(0).?.row);
    };
}

test "Kitty viewport right edge is not an interior horizontal margin" {
    for ([_]bool{ false, true }) |alternate| for ([_]bool{ false, true }) |upward| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var terminal = try Terminal.initWithHistory(failing.allocator(), 5, 8, 4);
        defer terminal.deinit();
        try terminal.setCellPixelSize(1, 1);
        if (alternate) try std.testing.expect((try terminal.feed("\x1b[?47h")).stateChanged());
        // Left crossing remains stationary; the last-column image's
        // off-viewport tail does not cross the configured right page edge.
        try std.testing.expect((try terminal.feed(
            "\x1b[3;2H\x1b_Ga=T,i=7,C=1,q=2,s=2,v=1;AQIDBAUGBwg=\x1b\\" ++
                "\x1b[3;8H\x1b_Ga=T,i=8,C=1,q=2,s=2,v=1;CQoLDA0ODxA=\x1b\\" ++
                "\x1b[?69h\x1b[3;8s\x1b[2;4r\x1b[2;3H",
        )).stateChanged());
        const plane = terminal.graphics;
        const crossing = plane.placement(0).?;
        var edge = plane.placement(1).?;
        try std.testing.expectEqual(@as(u16, 7), edge.col);
        try std.testing.expectEqual(@as(u16, 2), edge.cols);
        const content = plane.imageGeneration();
        const allocation = failing.alloc_index;
        const remap = failing.resize_index;
        failing.fail_index = allocation;
        failing.resize_fail_index = remap;
        try std.testing.expect((try terminal.feed(if (upward) "\x1b[S" else "\x9bT")).stateChanged());
        edge.row = if (upward) 1 else 3;
        try std.testing.expectEqualDeep(crossing, plane.placement(0).?);
        try std.testing.expectEqualDeep(edge, plane.placement(1).?);
        try std.testing.expectEqual(content, plane.imageGeneration());
        try std.testing.expectEqual(allocation, failing.alloc_index);
        try std.testing.expectEqual(remap, failing.resize_index);
        try std.testing.expect(!failing.has_induced_failure);
    };
}

test "configured indexed URL color owns slot 254 independently across banks and program color restores" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var terminal = try Terminal.initWithHistory(failing.allocator(), 3, 8, 4);
    defer terminal.deinit();
    var defaults: Terminal.ColorDefaults = .{};
    defaults.foreground = .{ .r = 1, .g = 2, .b = 3 };
    defaults.url_color = .{ .r = 11, .g = 22, .b = 33 };
    terminal.setColorDefaults(defaults);
    const bank_images = "\x1b_Ga=T,i=7,C=1,q=2,f=16,s=3,v=1;/gD+gP7/\x1b\\" ++
        "\x1b[2;1H\x1b_Ga=T,i=8,C=1,q=2,f=8,s=1,v=1;/w==\x1b\\";
    try std.testing.expect((try terminal.feed(bank_images ++ "\x1b[?47h" ++ bank_images ++ "\x1b[?47l")).stateChanged());
    const plane = terminal.graphics;
    try std.testing.expectEqual(@as(u16, 4), plane.image_count);
    try std.testing.expectEqual(@as(u16, 4), plane.placement_count);
    var ids: [4]u32 = undefined;
    var generations: [4]u64 = undefined;
    var placements: [4]@TypeOf(plane.placement(0).?) = undefined;
    for (0..4) |i| {
        const image = plane.image(i).?;
        ids[i] = image.id;
        generations[i] = image.generation;
        placements[i] = plane.placement(i).?;
        try std.testing.expectEqualSlices(u8, if (i % 2 == 0) &.{ 11, 22, 33, 0, 11, 22, 33, 128, 11, 22, 33, 255 } else &.{ 1, 2, 3, 255 }, image.pixels);
    }
    // A sparse numbered stack and sequential push both predate the host edit.
    try std.testing.expect((try terminal.feed("\x1b[3#P\x1b]30001\x1b\\")).stateChanged());
    const storage = plane.storage_bytes;
    const allocation = failing.alloc_index;
    const remap = failing.resize_index;
    failing.fail_index = allocation;
    failing.resize_fail_index = remap;
    defaults.url_color = .{ .r = 44, .g = 55, .b = 66 };
    terminal.setColorDefaults(defaults);
    const revision = terminal.semanticSequence();
    terminal.setColorDefaults(defaults);
    try std.testing.expectEqual(revision, terminal.semanticSequence());
    for (0..4) |i| {
        const image = plane.image(i).?;
        try std.testing.expectEqual(ids[i], image.id);
        try std.testing.expectEqualDeep(placements[i], plane.placement(i).?);
        try std.testing.expectEqual(i % 2 == 0, image.generation > generations[i]);
        try std.testing.expectEqualSlices(u8, if (i % 2 == 0) &.{ 44, 55, 66, 0, 44, 55, 66, 128, 44, 55, 66, 255 } else &.{ 1, 2, 3, 255 }, image.pixels);
        generations[i] = image.generation;
    }
    // Palette[254] is still a normal SGR palette entry. OSC 10 changes
    // foreground images only; neither operation owns the URL role.
    try std.testing.expect((try terminal.feed("\x1b]4;254;#abcdef\x07\x1b]10;#778899\x07")).stateChanged());
    for (0..4) |i| {
        const image = plane.image(i).?;
        try std.testing.expectEqual(i % 2 != 0, image.generation > generations[i]);
        try std.testing.expectEqualSlices(u8, if (i % 2 == 0) &.{ 44, 55, 66, 0, 44, 55, 66, 128, 44, 55, 66, 255 } else &.{ 119, 136, 153, 255 }, image.pixels);
    }
    try std.testing.expect((try terminal.feed("\x1b]30101\x1b\\")).stateChanged());
    try std.testing.expectEqual(defaults.url_color, terminal.properties.colors.url_color);
    // Restore the old numbered slot and an initialized but never saved hole.
    const pop = try terminal.feed("\x1b[3#Q\x1b[2#Q");
    try std.testing.expect(!pop.historyLost());
    try std.testing.expectEqual(defaults.url_color, terminal.properties.colors.url_color);
    try std.testing.expect((try terminal.feed("\x1b[10#P\x1b[9#Q")).stateChanged());
    try std.testing.expectEqual(defaults.url_color, terminal.properties.colors.url_color);
    for ([_]usize{ 0, 2 }) |i| {
        try std.testing.expectEqualSlices(u8, &.{ 44, 55, 66, 0, 44, 55, 66, 128, 44, 55, 66, 255 }, plane.image(i).?.pixels);
        try std.testing.expectEqual(ids[i], plane.image(i).?.id);
        try std.testing.expectEqualDeep(placements[i], plane.placement(i).?);
    }
    try std.testing.expectEqual(storage, plane.storage_bytes);
    try std.testing.expectEqual(allocation, failing.alloc_index);
    try std.testing.expectEqual(remap, failing.resize_index);
    try std.testing.expect(!failing.has_induced_failure);
    terminal.hardReset();
    try std.testing.expectEqual(defaults.url_color, terminal.properties.colors.url_color);
    try std.testing.expectEqual(@as(u16, 0), plane.image_count);
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    try std.testing.expect((try terminal.feed("\x1b_Ga=T,i=7,C=1,q=2,f=8,s=1,v=1;/g==\x1b\\")).stateChanged());
    try std.testing.expectEqualSlices(u8, &.{ 44, 55, 66, 255 }, plane.image(0).?.pixels);
}

test "rectangle copy retains independent combining tails through overlap and erase" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 4);
    defer terminal.deinit();
    const screen = terminal.screen_state.active();
    const text = "a\u{301}\u{302}\u{303}\u{304}\u{305}";
    try std.testing.expect((try terminal.feed(text)).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[1;1;1;1;1;2;2;1$v")).stateChanged());
    var buffer: [@import("scalar_storage.zig").maximum_scalars]u32 = undefined;
    const scalars = [_]u32{ 'a', 0x301, 0x302, 0x303, 0x304, 0x305 };
    try std.testing.expectEqualSlices(u32, &scalars, screen.cellScalarsAt(1, 1, &buffer));
    try std.testing.expect((try terminal.feed("\x1b[1;1;2;2;1;1;2;1$v")).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[H\x1b[X")).stateChanged());
    try std.testing.expectEqualSlices(u32, &scalars, screen.cellScalarsAt(0, 1, &buffer));
    try std.testing.expectEqualSlices(u32, &scalars, screen.cellScalarsAt(1, 2, &buffer));
    try std.testing.expectEqual(@as(u21, 0), screen.cellAt(1, 1));
    try std.testing.expect((try terminal.feed("\x1b[2J")).stateChanged());
    try std.testing.expect(!screen.scalars.?.hasAllocatedRanges());
}

test "rectangle copy compares overflow values even when every inline field matches" {
    var terminal = try Terminal.init(std.testing.allocator, 2, 8);
    defer terminal.deinit();
    const prefix = "a\u{301}\u{302}\u{303}";
    try std.testing.expect((try terminal.feed(prefix ++ "\u{304}" ++ prefix ++ "\u{305}")).stateChanged());
    const copy = "\x1b[1;2;1;2;1;1;1;1$v";
    try std.testing.expect((try terminal.feed(copy)).stateChanged());
    try std.testing.expect(!(try terminal.feed(copy)).stateChanged());
    try std.testing.expect((try terminal.feed("\x1b[1;3;1;3;1;1;2;1$v")).stateChanged());
    const screen = terminal.screen_state.active();
    var buffer: [@import("scalar_storage.zig").maximum_scalars]u32 = undefined;
    try std.testing.expectEqualSlices(u32, &.{ 'a', 0x301, 0x302, 0x303, 0x305 }, screen.cellScalarsAt(0, 0, &buffer));
    try std.testing.expectEqual(@as(usize, 0), screen.cellScalarsAt(0, 1, &buffer).len);
}

test "rectangle copy rolls back reservations and pending wrap then resumes once" {
    for (0..2) |offset| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var terminal = try Terminal.init(failing.allocator(), 2, 64);
        defer terminal.deinit();
        const screen = terminal.screen_state.active();
        for (0..64) |_| {
            try std.testing.expect((try terminal.feed("a")).stateChanged());
            for (0..23) |_| try std.testing.expect((try terminal.feed("\u{301}")).stateChanged());
        }
        try std.testing.expect(screen.wrap_pending);
        const before = screen.next_row_generation;
        const copy = "\x1b[1;1;1;64;1;2;1;1$v";
        // Fail the reservation table, then page growth after earlier reservations.
        failing.fail_index = failing.alloc_index + offset;
        const failed = try terminal.feedAtServiceBoundary(copy ++ "Z", 1);
        try std.testing.expectEqual(copy.len, failed.consumed);
        try std.testing.expect(failed.input_blocked.? == error.OutOfMemory);
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expect(!failed.summary.stateChanged());
        try std.testing.expect(screen.wrap_pending);
        try std.testing.expectEqual(before, screen.next_row_generation);
        for (0..64) |col| try std.testing.expectEqual(@as(u21, 0), screen.cellAt(1, @intCast(col)));
        failing.fail_index = std.math.maxInt(usize);
        const resumed = try terminal.feedAtServiceBoundary("", 2);
        try std.testing.expectEqual(@as(usize, 0), resumed.consumed);
        try std.testing.expect(resumed.input_blocked == null and resumed.summary.stateChanged());
        try std.testing.expect(!screen.wrap_pending);
        try std.testing.expect(!(try terminal.feedAtServiceBoundary("", 3)).summary.stateChanged());
        var buffer: [@import("scalar_storage.zig").maximum_scalars]u32 = undefined;
        for (0..2) |row| for (0..64) |col| {
            const values = screen.cellScalarsAt(@intCast(row), @intCast(col), &buffer);
            try std.testing.expectEqual(@as(usize, 24), values.len);
            try std.testing.expectEqual(@as(u32, 'a'), values[0]);
            for (values[1..]) |value| try std.testing.expectEqual(@as(u32, 0x301), value);
        };
        try std.testing.expect((try terminal.feed("\x1b[2J")).stateChanged());
        try std.testing.expect(!screen.scalars.?.hasAllocatedRanges());
    }
}
