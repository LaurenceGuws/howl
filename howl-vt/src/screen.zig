//! Owns screen-bank cells, cursor, margins, history, reflow, and SGR state.

const std = @import("std");
const cell_values = @import("cell.zig");

// One bounded exact fact about ordinary cells in a physical row; end == 0 is unknown.
const AsciiSpan = struct {
    start: u16 = 0,
    end: u16 = 0,
    attrs: cell_values.CellAttrs = cell_values.default_attrs,
    // While the span is valid, every codepoint is known to be zero.
    erased: bool = false,
};
// Known ordinary cells with one exact BG source; end == 0 is unknown.
// This proves ordinary occupancy as well as color, so styled writes can reuse it.
const BackgroundSpan = struct {
    start: u16 = 0,
    end: u16 = 0,
    source: u64 = 0,

    fn blank(cols: u16) BackgroundSpan {
        return .{ .end = cols };
    }

    inline fn covers(self: *const BackgroundSpan, first: u16, after: u16, source: u64) bool {
        return self.start < self.end and self.start <= first and after <= self.end and self.source == source;
    }

    fn write(self: *BackgroundSpan, first: u16, after: u16, source: u64) void {
        if (first < after and !self.covers(first, after, source)) self.writeUncovered(first, after, source);
    }

    fn writeUncovered(self: *BackgroundSpan, first: u16, after: u16, source: u64) void {
        if (Screen.retainSpan(&self.start, &self.end, first, after, self.source == source)) self.source = source;
    }
};
// Geometry only: default cell fields except codepoint and attributes.
// Generic mutations discard this fact; accepted ordinary writes can extend it.
const OrdinarySpan = struct {
    start: u16 = 0,
    end: u16 = 0,
    fn remember(self: *OrdinarySpan, first: u16, after: u16) void {
        if (self.start < self.end and first <= self.end and after >= self.start) {
            self.start = @min(self.start, first);
            self.end = @max(self.end, after);
        } else if (after - first >= self.end -| self.start) {
            self.start = first;
            self.end = after;
        }
    }
};
const BackgroundWrite = enum { cached, unchanged, changed };
const RowMetadata = struct {
    generation: u64,
    background_generation: u64 = 0,
    ascii: AsciiSpan = .{},
    ordinary: OrdinarySpan = .{},
    background: BackgroundSpan = .{},

    fn rememberErase(self: *RowMetadata, first: u16, after: u16, attrs: cell_values.CellAttrs) void {
        self.ascii = .{ .start = first, .end = after, .attrs = attrs, .erased = true };
        self.background.write(first, after, Screen.backgroundSource(&attrs));
    }
};
// A bank-local negative proof over the write rendition and live cells.
// History admission and reflow explicitly reopen it; no cell carries cache data.
const BlinkPresence = struct {
    generation: u64 = 0,
    possible: bool = false,
    present: bool = false,
};
const history_store_mod = @import("history_store.zig");
const scalar_storage = @import("scalar_storage.zig");
const sized_text = @import("sized_text.zig");
const tab_stops_mod = @import("tab_stops.zig");
const unicode = @import("unicode_17.zig");

// File map:
//   - scalar sidecar helpers and shared bounds
//   - the public Screen owner, storage, lifecycle, and mutation districts
//   - logical text projection and the cell-value model
//   - Unicode ownership proofs
//   - resize/reflow machinery and history/output integration proofs

// =============================================================================
// Scalar sidecar helpers and shared bounds
// =============================================================================

fn acceptedTail(
    storage: *const scalar_storage.Storage,
    cell: usize,
    combining_len: u8,
) []const u32 {
    return storage.tail(cell, combining_len) catch
        // zig-audit: acknowledge panic
        // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
        @panic("accepted scalar range/count mismatch");
}

inline fn clearAcceptedTail(
    storage: *scalar_storage.Storage,
    cell: usize,
    combining_len: u8,
) void {
    storage.clear(cell, combining_len) catch
        // zig-audit: acknowledge panic
        // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
        @panic("accepted scalar range/count mismatch");
}

const logical_output_line_bytes_max: usize = 1024 * 1024;

// =============================================================================
// Public Screen owner
// =============================================================================

/// Terminal screen state for cursor, cells, margins, and history.
pub const Screen = struct {
    // -------------------------------------------------------------------------
    // Public vocabulary
    // -------------------------------------------------------------------------

    /// Maximum aggregate bytes retained across finalized logical-output lines.
    pub const retained_output_bytes_max: usize = logical_output_line_bytes_max;

    comptime {
        std.debug.assert(retained_output_bytes_max <= std.math.maxInt(u32));
    }

    /// Failure while validating dimensions or allocating owned Screen storage.
    const InitError = error{ InvalidDimensions, OutOfMemory };

    // Canonical cell, color, and cursor values.

    /// Uses the canonical terminal RGB value for screen state.
    pub const Rgb = ScreenRgb;
    /// Uses the canonical default, indexed, or RGB terminal color.
    pub const Color = ScreenColor;
    /// Uses the semantic terminal-color class without exposing storage layout.
    pub const ColorKind = ScreenColorKind;
    /// Uses the canonical terminal underline style.
    pub const UnderlineStyle = ScreenUnderlineStyle;
    /// Uses the canonical terminal baseline displacement.
    pub const Baseline = ScreenBaseline;
    /// Uses the canonical terminal enclosure style.
    pub const Enclosure = cell_values.Enclosure;
    /// Uses the canonical complete cell attribute value.
    pub const CellAttrs = ScreenCellAttrs;
    /// Uses the canonical terminal cell value.
    pub const Cell = ScreenCell;
    /// Uses the canonical cursor shape.
    pub const CursorShape = ScreenCursorShape;
    /// Uses the canonical cursor style.
    pub const CursorStyle = ScreenCursorStyle;
    const SemanticCursor = ScreenSemanticCursor;
    /// Provides the canonical default cursor style.
    pub const default_cursor_style = initial_cursor_style;
    /// Provides the canonical default foreground color.
    const default_bg = default_cell_background;
    /// Provides the canonical default underline color.
    pub const default_underline_color = default_cell_underline_color;
    /// Provides the canonical default cell attributes.
    pub const default_cell_attrs = initial_cell_attrs;
    /// Provides the canonical blank terminal cell.
    pub const default_cell = blank_cell;
    /// Describes one row's DEC presentation geometry without prescribing caller presentation.
    pub const LineGeometry = cell_values.LineGeometry;
    /// Resolved inclusive physical bounds for one rectangular operation.
    pub const RectBounds = struct {
        top: u16,
        left: u16,
        bottom: u16,
        right: u16,
    };

    // Screen-local row projection and routed mutation values.

    const RetainedRow = struct {
        owner: *const Screen,
        source: union(enum) {
            history: u32,
            // Borrowed for synchronous reads before the next Screen mutation.
            visible: struct {
                row: u16,
                cells: []const Cell,
            },
        },
        wrapped: bool,
        geometry: LineGeometry,

        fn cellInfoAt(self: RetainedRow, col: u16) Cell {
            return switch (self.source) {
                .history => |logical| if (self.owner.history_store) |*store|
                    store.cellAtLogical(logical, col)
                else
                    blank_cell,
                .visible => |visible| if (col < visible.cells.len) visible.cells[col] else blank_cell,
            };
        }

        fn cellScalarsAt(
            self: RetainedRow,
            col: u16,
            output: *[scalar_storage.maximum_scalars]u32,
        ) []const u32 {
            return switch (self.source) {
                .history => |logical| if (self.owner.history_store) |*store|
                    store.scalarsAtLogical(logical, col, output)
                else
                    &.{},
                .visible => |visible| self.owner.cellScalarsAt(visible.row, col, output),
            };
        }

        fn externalScalarsForCell(
            self: RetainedRow,
            col: u16,
            cell: Cell,
            output: *[scalar_storage.maximum_scalars]u32,
        ) []const u32 {
            const external_count = sidecarCount(cell);
            if (external_count == 0) return &.{};
            const sequence = self.cellScalarsAt(col, output);
            const direct = @min(@as(usize, cell.combining_len), cell.combining.len);
            std.debug.assert(sequence.len == 1 + @as(usize, cell.combining_len));
            const external_start: usize = @as(usize, 1) + direct;
            return sequence[external_start..][0..external_count];
        }
    };
    const RetainedLineRange = struct {
        start: u32,
        end: u32,
    };
    /// Finite terminal-semantic mutations owned directly by one screen bank.
    pub const Action = union(enum) {
        cursor_up: u16,
        cursor_down: u16,
        cursor_forward: u16,
        cursor_back: u16,
        cursor_next_line: u16,
        cursor_prev_line: u16,
        cursor_horizontal_absolute: u16,
        cursor_vertical_absolute: u16,
        cursor_position: struct { row: u16, col: u16 },
        write_text: []const u8,
        write_codepoint: u21,
        line_feed,
        next_line,
        carriage_return,
        backspace,
        horizontal_tab,
        horizontal_tab_forward: u16,
        horizontal_tab_back: u16,
        horizontal_tab_set,
        tab_clear_current,
        tab_clear_all,
        reset_default_tab_stops,
        cursor_visible: bool,
        cursor_style: CursorStyleCommand,
        cursor_shape: Screen.CursorShape,
        cursor_color: ?Screen.Rgb,
        cursor_text_color: ?Screen.Rgb,
        auto_wrap: bool,
        origin_mode: bool,
        insert_mode: bool,
        left_right_margin_mode: bool,
        hard_reset,
    };
    /// Borrows SGR values and records semantic colon adjacency independently
    /// of parser storage.
    pub const SgrOperands = struct {
        /// Maximum values and separator positions accepted by Screen SGR.
        pub const capacity: usize = @bitSizeOf(u32);

        values: []const i32,
        colon_after: u32 = 0,
        omitted: u32 = 0,

        fn colonAfter(self: SgrOperands, index: u8) bool {
            if (index >= capacity) return false;
            return self.colon_after & (@as(u32, 1) << @intCast(index)) != 0;
        }
    };
    const EraseMode = ScreenEraseMode;
    const CellPixelSize = struct {
        width: u32,
        height: u32,
    };
    const row_wrapped_bit: u8 = 1;
    const row_geometry_shift: u3 = 1;
    const row_geometry_mask: u8 = 0b110;
    // Five spare physical-row flag bits hold a non-semantic scan hint.
    // Zero means unknown and therefore falls back to the complete row scan.
    const row_scan_shift: u3 = 3;
    const row_scan_mask: u8 = 0b1111_1000;
    const row_scan_known_empty: u8 = 1;
    const row_scan_positive_buckets: u8 = 30;
    const row_semantic_mask: u8 = row_wrapped_bit | row_geometry_mask;

    // -------------------------------------------------------------------------
    // Retained screen-bank owners
    // -------------------------------------------------------------------------

    // Geometry, cursor, modes, margins, and row orientation.
    allocator: ?std.mem.Allocator,
    rows: u16,
    cols: u16,
    cursor: SemanticCursor,
    wrap_pending: bool,
    auto_wrap: bool,
    origin_mode: bool,
    insert_mode: bool,
    left_right_margin_mode: bool,
    left_margin: u16,
    right_margin: u16,
    attr_change_extent_rect: bool,
    view_padding_rows: u16,
    row_origin: u16,
    scroll_top: u16,
    scroll_bottom: u16,

    // Visible cell plane and scalar sidecar.
    cells: ?[]Cell,
    scalars: ?scalar_storage.Storage,
    row_flags: ?[]u8,
    // Non-consuming visible-row mutation identities. Physical-row storage moves
    // with the retained cell row; observers keep their own prior identities.
    row_metadata: ?[]RowMetadata,
    next_row_generation: u64,
    blink_presence: BlinkPresence = .{},
    // Conservative fast-path hint. Once nonsemantic multicell state is
    // admitted, boundary cleanup remains enabled for this Screen lifetime.
    nonsemantic_clusters_possible: bool,

    // Compact projected scrollback owner and live-grid scalar restore plans.
    history_store: ?history_store_mod.Store,
    history_restore_plan: ?[]scalar_storage.Range,
    history_restore_outgoing: ?[]u8,
    history_restore_incoming: ?[]u8,
    history_capacity: u16,

    // Bounded prefix of the one logical line cut by the oldest retained row.
    history_boundary_text: ?[]u8,
    history_boundary_stored: usize,
    history_boundary_total: usize,
    history_boundary_active: bool,

    // Finalized logical-output descriptors and circular text storage.
    output_lines: ?[]OutputLine,
    output_lines_start: u32,
    output_lines_count: u16,
    output_text: ?[]u8,
    output_text_start: u32,
    output_bytes: usize,
    next_output_id: u64,

    // Loss identity, repeat source, rendition, tab, and pixel-size state.
    history_loss_generation: u64,
    last_graphic: ?LastGraphic,
    // The negotiated profile changes continuation policy, not cell layout.
    grapheme_clustering: bool = false,
    unicode_origin: ?UnicodeOrigin = null,
    current_attrs: CellAttrs,
    tab_stops: tab_stops_mod.State,
    cell_pixel_size: ?CellPixelSize,

    // -------------------------------------------------------------------------
    // Construction and owned storage
    // -------------------------------------------------------------------------

    fn cellCount(rows: u16, cols: u16) u32 {
        return @as(u32, rows) * @as(u32, cols);
    }

    fn initBase(
        allocator: ?std.mem.Allocator,
        rows: u16,
        cols: u16,
        cursor_style_default: CursorStyle,
        cells: ?[]Cell,
        row_flags: ?[]u8,
        history_capacity: u16,
        tab_stops: tab_stops_mod.State,
    ) Screen {
        return .{
            .allocator = allocator,
            .rows = rows,
            .cols = cols,
            .cursor = ScreenSemanticCursor.init(cursor_style_default),
            .wrap_pending = false,
            .auto_wrap = true,
            .origin_mode = false,
            .insert_mode = false,
            .left_right_margin_mode = false,
            .left_margin = 0,
            .right_margin = cols -| 1,
            .attr_change_extent_rect = false,
            .view_padding_rows = 0,
            .row_origin = 0,
            .scroll_top = 0,
            .scroll_bottom = rows -| 1,
            .cells = cells,
            .scalars = null,
            .row_flags = row_flags,
            .row_metadata = null,
            .next_row_generation = 1,
            .nonsemantic_clusters_possible = false,
            .history_store = null,
            .history_restore_plan = null,
            .history_restore_outgoing = null,
            .history_restore_incoming = null,
            .history_capacity = history_capacity,
            .history_boundary_text = null,
            .history_boundary_stored = 0,
            .history_boundary_total = 0,
            .history_boundary_active = false,
            .output_lines = null,
            .output_lines_start = 0,
            .output_lines_count = 0,
            .output_text = null,
            .output_text_start = 0,
            .output_bytes = 0,
            .next_output_id = 1,
            .history_loss_generation = 0,
            .last_graphic = null,
            .current_attrs = initial_cell_attrs,
            .tab_stops = tab_stops,
            .cell_pixel_size = null,
        };
    }

    /// Initialize cursor-only grid state.
    pub fn init(rows: u16, cols: u16) Screen {
        return initWithDefaultCursorStyle(rows, cols, initial_cursor_style);
    }

    fn initWithDefaultCursorStyle(rows: u16, cols: u16, cursor_style_default: CursorStyle) Screen {
        return initBase(null, rows, cols, cursor_style_default, null, null, 0, .empty);
    }

    /// Initialize screen with owned cell storage.
    pub fn initWithCells(allocator: std.mem.Allocator, rows: u16, cols: u16) InitError!Screen {
        return initWithCellsAndDefaultCursorStyle(allocator, rows, cols, initial_cursor_style);
    }

    fn initOwnedVisibleGrid(
        allocator: std.mem.Allocator,
        rows: u16,
        cols: u16,
        cursor_style_default: CursorStyle,
    ) InitError!Screen {
        if (rows == 0 or cols == 0) return error.InvalidDimensions;
        const cell_count = cellCount(rows, cols);
        const cells: ?[]Cell = if (cell_count > 0) blk: {
            const buf = try allocator.alloc(Cell, @intCast(cell_count));
            @memset(buf, blank_cell);
            break :blk buf;
        } else null;
        errdefer if (cells) |c| allocator.free(c);
        const row_flags: ?[]u8 = if (rows > 0) blk: {
            const buf = try allocator.alloc(u8, rows);
            @memset(buf, 0);
            break :blk buf;
        } else null;
        errdefer if (row_flags) |buf| allocator.free(buf);
        const row_metadata = try allocator.alloc(RowMetadata, rows);
        errdefer allocator.free(row_metadata);
        for (row_metadata, 1..) |*metadata, value| metadata.* = .{ .generation = value, .background_generation = value, .ascii = .{ .end = cols, .erased = true }, .ordinary = .{ .end = cols }, .background = BackgroundSpan.blank(cols) };
        var tab_stops = try tab_stops_mod.State.init(allocator, cols);
        errdefer tab_stops.deinit(allocator);
        var result = initBase(
            allocator,
            rows,
            cols,
            cursor_style_default,
            cells,
            row_flags,
            0,
            tab_stops,
        );
        result.scalars = scalar_storage.Storage.init(allocator, cell_count) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCapacity => return error.InvalidDimensions,
        };
        errdefer if (result.scalars) |*storage| storage.deinit();
        result.row_metadata = row_metadata;
        result.next_row_generation = @as(u64, rows) + 1;
        return result;
    }

    fn initWithCellsAndDefaultCursorStyle(
        allocator: std.mem.Allocator,
        rows: u16,
        cols: u16,
        cursor_style_default: CursorStyle,
    ) InitError!Screen {
        return initOwnedVisibleGrid(allocator, rows, cols, cursor_style_default);
    }

    /// Initialize screen with cells and history storage.
    pub fn initWithCellsAndHistory(
        allocator: std.mem.Allocator,
        rows: u16,
        cols: u16,
        history_capacity: u16,
    ) InitError!Screen {
        return initWithCellsHistoryAndDefaultCursorStyle(allocator, rows, cols, history_capacity, initial_cursor_style);
    }

    fn initWithCellsHistoryAndDefaultCursorStyle(
        allocator: std.mem.Allocator,
        rows: u16,
        cols: u16,
        history_capacity: u16,
        cursor_style_default: CursorStyle,
    ) InitError!Screen {
        var screen = try initOwnedVisibleGrid(allocator, rows, cols, cursor_style_default);
        errdefer screen.deinit(allocator);

        screen.history_capacity = if (screen.cells != null) history_capacity else 0;
        try screen.allocateHistoryAuthority(allocator, 0);
        try screen.allocateOutputAuthority(allocator);
        return screen;
    }

    /// Release owned cell and history buffers.
    pub fn deinit(self: *Screen, allocator: std.mem.Allocator) void {
        if (self.cells) |c| allocator.free(c);
        self.cells = null;
        if (self.scalars) |*storage| storage.deinit();
        self.scalars = null;
        if (self.row_flags) |buf| allocator.free(buf);
        self.row_flags = null;
        if (self.row_metadata) |buf| allocator.free(buf);
        self.row_metadata = null;
        self.tab_stops.deinit(allocator);
        if (self.history_store) |*store| store.deinit();
        self.history_store = null;
        if (self.history_restore_plan) |plan| allocator.free(plan);
        self.history_restore_plan = null;
        if (self.history_restore_outgoing) |counts| allocator.free(counts);
        self.history_restore_outgoing = null;
        if (self.history_restore_incoming) |counts| allocator.free(counts);
        self.history_restore_incoming = null;
        if (self.history_boundary_text) |text| allocator.free(text);
        self.history_boundary_text = null;
        if (self.output_text) |text| allocator.free(text);
        self.output_text = null;
        if (self.output_lines) |lines| allocator.free(lines);
        self.output_lines = null;
    }

    // -------------------------------------------------------------------------
    // Resize authority and replacement installation
    // -------------------------------------------------------------------------

    /// Replace this screen with a reflowed grid of the requested dimensions.
    ///
    /// Allocation failure leaves this screen unchanged. Successful replacement
    /// preserves logical content and configured cursor defaults, resets margins
    /// and physical-row geometry to the full new grid, and releases old storage.
    pub fn resize(self: *Screen, allocator: std.mem.Allocator, rows: u16, cols: u16) ReflowError!void {
        var replacement = try self.prepareResize(allocator, rows, cols);
        std.mem.swap(Screen, self, &replacement);
        replacement.deinit(allocator);
    }

    /// Build complete reflowed screen state without mutating this screen.
    ///
    /// The caller owns the returned Screen and must call `deinit` unless it
    /// transfers ownership by swapping it into a Screen owner.
    pub fn prepareResize(
        self: *const Screen,
        allocator: std.mem.Allocator,
        rows: u16,
        cols: u16,
    ) ReflowError!Screen {
        var lines = try self.collectLogicalSnapshot(allocator);
        defer lines.deinit(allocator);
        var preserves_rows = !self.nonsemantic_clusters_possible or cols == self.cols;
        if (!preserves_rows) {
            // If every retained physical row fits and none participates in a
            // soft wrap, reflow leaves row/column positions unchanged.
            preserves_rows = true;
            var row: u32 = 0;
            while (row < self.retainedRowCount()) : (row += 1) {
                const retained = self.retainedRowAt(row);
                if (retained.wrapped or self.retainedRowStateLen(retained) > cols) {
                    preserves_rows = false;
                    break;
                }
            }
        }
        for (lines.logical_lines.items) |*line| {
            for (line.cells.items, 0..) |*cell, index| {
                if (cell.height > rows or (!preserves_rows and cell.height > 1)) {
                    if (sidecarCount(cell.*) != 0) {
                        if (line.scalars) |*storage| {
                            clearAcceptedTail(storage, index, cell.combining_len);
                        } else {
                            // zig-audit: acknowledge panic
                            // reason: Accepted external scalars require their logical snapshot owner.
                            @panic("accepted logical scalar owner missing");
                        }
                    }
                    cell.* = blank_cell;
                }
            }
        }
        omitUnrepresentableSemanticWidths(&lines, cols);

        var reflow = try reflowLogicalLines(allocator, lines, cols);
        defer reflow.deinit(allocator);

        const projection = projectViewport(screenCount32(lines.logical_lines.items.len), reflow, rows);
        const history_row_base = self.historyRowBase();
        var buffers = try allocResizeBuffers(allocator, rows, cols, self.tab_stops);
        errdefer buffers.deinit(allocator);

        try copyVisibleRows(&buffers, reflow, projection, cols);
        var replacement = self.replacementBase(allocator);
        replacement.installResizeState(rows, cols, buffers.take());
        replacement.markAllRowsChanged();
        errdefer replacement.deinit(allocator);
        try replacement.allocateHistoryAuthority(allocator, history_row_base);
        try replacement.allocateOutputAuthority(allocator);
        replacement.cloneOutputAuthority(self);
        try replacement.rebuildResizeAuthority(reflow, projection);
        replacement.restoreResizeCursor(rows, cols, reflow, projection);
        return replacement;
    }

    fn allocateHistoryAuthority(
        self: *Screen,
        allocator: std.mem.Allocator,
        row_base: u32,
    ) std.mem.Allocator.Error!void {
        if (self.history_capacity == 0) return;
        std.debug.assert(self.history_store == null);
        std.debug.assert(self.history_restore_plan == null);
        std.debug.assert(self.history_restore_outgoing == null);
        std.debug.assert(self.history_restore_incoming == null);

        var store = try history_store_mod.Store.init(
            allocator,
            self.history_capacity,
            self.cols,
            row_base,
        );
        errdefer store.deinit();
        const plan = try allocator.alloc(scalar_storage.Range, self.cols);
        errdefer allocator.free(plan);
        @memset(plan, .none);
        const outgoing = try allocator.alloc(u8, self.cols);
        errdefer allocator.free(outgoing);
        @memset(outgoing, 0);
        const incoming = try allocator.alloc(u8, self.cols);
        @memset(incoming, 0);

        self.history_store = store;
        self.history_restore_plan = plan;
        self.history_restore_outgoing = outgoing;
        self.history_restore_incoming = incoming;
    }

    fn allocateOutputAuthority(
        self: *Screen,
        allocator: std.mem.Allocator,
    ) std.mem.Allocator.Error!void {
        if (self.history_capacity == 0) return;
        std.debug.assert(self.output_lines == null);
        std.debug.assert(self.output_text == null);
        std.debug.assert(self.history_boundary_text == null);
        std.debug.assert(self.output_lines_count == 0);
        std.debug.assert(self.output_bytes == 0);

        const lines = try allocator.alloc(OutputLine, self.history_capacity);
        errdefer allocator.free(lines);
        for (lines) |*line| line.* = OutputLine.empty;
        const text = try allocator.alloc(u8, retained_output_bytes_max);
        errdefer allocator.free(text);
        const boundary_text = try allocator.alloc(u8, retained_output_bytes_max);

        self.output_lines = lines;
        self.output_text = text;
        self.history_boundary_text = boundary_text;
        self.output_lines_start = 0;
        self.output_text_start = 0;
    }

    fn replacementBase(self: *const Screen, allocator: std.mem.Allocator) Screen {
        var replacement = self.*;
        replacement.allocator = allocator;
        replacement.unicode_origin = null;
        replacement.cells = null;
        replacement.scalars = null;
        replacement.row_flags = null;
        replacement.row_metadata = null;
        replacement.tab_stops = .empty;
        replacement.history_store = null;
        replacement.history_restore_plan = null;
        replacement.history_restore_outgoing = null;
        replacement.history_restore_incoming = null;
        replacement.history_boundary_text = null;
        replacement.history_boundary_stored = 0;
        replacement.history_boundary_total = 0;
        replacement.history_boundary_active = false;
        replacement.output_lines = null;
        replacement.output_lines_start = 0;
        replacement.output_lines_count = 0;
        replacement.output_text = null;
        replacement.output_text_start = 0;
        replacement.output_bytes = 0;
        return replacement;
    }

    fn installResizeState(self: *Screen, rows: u16, cols: u16, buffers: ResizeBuffers) void {
        self.rows = rows;
        self.cols = cols;
        self.cells = buffers.cells;
        self.scalars = buffers.scalars;
        self.row_flags = buffers.row_flags;
        self.row_metadata = buffers.row_metadata;
        self.blink_presence = .{ .possible = true };
        self.tab_stops = buffers.tab_stops;
        self.history_store = null;
        self.history_restore_plan = null;
        self.history_restore_outgoing = null;
        self.history_restore_incoming = null;
        self.row_origin = 0;
        self.view_padding_rows = 0;
        self.scroll_top = 0;
        self.scroll_bottom = rows -| 1;
        self.left_right_margin_mode = false;
        self.left_margin = 0;
        self.right_margin = cols -| 1;
        self.attr_change_extent_rect = false;

        std.debug.assert(self.rows == rows);
        std.debug.assert(self.cols == cols);
        std.debug.assert((self.cells != null) == (rows > 0 and cols > 0));
        std.debug.assert((self.scalars != null) == (rows > 0 and cols > 0));
        std.debug.assert((self.row_flags != null) == (rows > 0));
        std.debug.assert((self.row_metadata != null) == (rows > 0));
        std.debug.assert(self.tab_stops.ownsColumns(cols));
        if (self.cells) |buf| std.debug.assert(buf.len == cellCount(rows, cols));
        if (self.row_flags) |buf| std.debug.assert(buf.len == rows);
        if (self.row_metadata) |buf| std.debug.assert(buf.len == rows);
        std.debug.assert(self.historyCount() == 0);
        std.debug.assert(self.row_origin == 0);
        std.debug.assert(self.view_padding_rows == 0);
        std.debug.assert(self.scroll_top == 0);
        std.debug.assert(self.scroll_bottom == rows -| 1);
        std.debug.assert(self.left_right_margin_mode == false);
        std.debug.assert(self.left_margin == 0);
        std.debug.assert(self.right_margin == cols -| 1);
    }

    fn cloneOutputAuthority(self: *Screen, source: *const Screen) void {
        if (self.history_capacity == 0) {
            std.debug.assert(self.output_lines == null);
            std.debug.assert(self.output_text == null);
            std.debug.assert(self.history_boundary_text == null);
            std.debug.assert(source.output_lines == null);
            std.debug.assert(source.output_text == null);
            std.debug.assert(source.history_boundary_text == null);
            return;
        }
        // zig-audit: acknowledge orelse_unreachable
        // reason: The owner invariant established before this lookup guarantees the value exists; absence would mean internal state corruption.
        const lines = self.output_lines orelse unreachable;
        // zig-audit: acknowledge orelse_unreachable
        // reason: The owner invariant established before this lookup guarantees the value exists; absence would mean internal state corruption.
        const source_lines = source.output_lines orelse unreachable;
        // zig-audit: acknowledge orelse_unreachable
        // reason: The owner invariant established before this lookup guarantees the value exists; absence would mean internal state corruption.
        const text = self.output_text orelse unreachable;
        // zig-audit: acknowledge orelse_unreachable
        // reason: The owner invariant established before this lookup guarantees the value exists; absence would mean internal state corruption.
        const source_text = source.output_text orelse unreachable;
        // zig-audit: acknowledge orelse_unreachable
        // reason: The owner invariant established before this lookup guarantees the value exists; absence would mean internal state corruption.
        const boundary_text = self.history_boundary_text orelse unreachable;
        // zig-audit: acknowledge orelse_unreachable
        // reason: The owner invariant established before this lookup guarantees the value exists; absence would mean internal state corruption.
        const source_boundary_text = source.history_boundary_text orelse unreachable;
        std.debug.assert(lines.len == source_lines.len);
        std.debug.assert(text.len == source_text.len);
        std.debug.assert(boundary_text.len == source_boundary_text.len);
        for (lines, source_lines) |*destination, value| destination.* = value;
        if (source.output_bytes != 0) {
            const start: usize = source.output_text_start;
            const first_len = @min(source.output_bytes, source_text.len - start);
            @memcpy(text[start..][0..first_len], source_text[start..][0..first_len]);
            const second_len = source.output_bytes - first_len;
            if (second_len != 0) {
                @memcpy(text[0..second_len], source_text[0..second_len]);
            }
        }
        if (source.history_boundary_stored != 0) {
            @memcpy(
                boundary_text[0..source.history_boundary_stored],
                source_boundary_text[0..source.history_boundary_stored],
            );
        }
        self.history_boundary_stored = source.history_boundary_stored;
        self.history_boundary_total = source.history_boundary_total;
        self.history_boundary_active = source.history_boundary_active;
        self.output_lines_start = source.output_lines_start;
        self.output_lines_count = source.output_lines_count;
        self.output_text_start = source.output_text_start;
        self.output_bytes = source.output_bytes;
    }

    fn rebuildResizeAuthority(
        self: *Screen,
        reflow: ReflowState,
        projection: ResizeProjection,
    ) ReflowError!void {
        std.debug.assert(projection.total_rows == screenCount32(reflow.rewrapped.items.len));
        try self.installResizeProjection(reflow, projection);
    }

    fn installResizeProjection(
        self: *Screen,
        reflow: ReflowState,
        projection: ResizeProjection,
    ) ReflowError!void {
        std.debug.assert(self.historyCount() == 0);
        if (self.history_capacity == 0 or self.cols == 0) return;

        std.debug.assert(projection.visible_start <= screenCount32(reflow.rewrapped.items.len));
        var row_index: u32 = 0;
        while (row_index < projection.visible_start) : (row_index += 1) {
            const row = reflow.rewrapped.items[@intCast(row_index)];
            const row_end = row.start + self.cols;
            std.debug.assert(row.len <= self.cols);
            std.debug.assert(row_end <= screenCount32(reflow.flat_rows.items.len));
            const store = if (self.history_store) |*value|
                value
            else
                return error.OutOfMemory;
            var prepared = store.preparePush(.{
                .generation = self.nextRowGeneration(),
                .cells = reflow.flat_rows.items[@intCast(row.start)..@intCast(row.start + row.len)],
                .scalars = &reflow.scalars.?,
                .scalar_start = row.start,
                .wrapped = row.wrapped,
                .geometry = row.geometry,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Capacity => return error.ScalarCapacity,
                // zig-audit: acknowledge panic
                // reason: Reflow rows and scalar ownership are produced by this module and must satisfy HistoryStore's canonical source contract.
                error.InvalidSource => @panic("resize history source invalid"),
            };
            if (prepared.dropsOldest()) self.recordDroppedProjectedRows(1);
            store.commitPush(&prepared);
        }
    }

    fn restoreResizeCursor(self: *Screen, rows: u16, cols: u16, reflow: ReflowState, projection: ResizeProjection) void {
        if (rows == 0 or cols == 0 or projection.total_rows == 0) {
            self.cursor.setPositionStructural(0, 0);
            self.wrap_pending = false;
            std.debug.assert(self.cursor.row == 0);
            std.debug.assert(self.cursor.col == 0);
            std.debug.assert(self.wrap_pending == false);
            return;
        }

        const last_visible_row = projection.visible_start + projection.visible_rows_kept - 1;
        const clamped_cursor_row = std.math.clamp(reflow.global_cursor_row, projection.visible_start, last_visible_row);
        const cursor_row: u16 = @intCast(clamped_cursor_row - projection.visible_start);
        self.cursor.setPositionStructural(
            cursor_row,
            @min(reflow.global_cursor_col, self.lineRightBoundary(cursor_row)),
        );
        self.wrap_pending = reflow.next_wrap_pending and
            self.cursor.row < rows and self.cursor.col == self.lineRightBoundary(self.cursor.row);

        std.debug.assert(projection.visible_rows_kept > 0);
        std.debug.assert(clamped_cursor_row >= projection.visible_start);
        std.debug.assert(clamped_cursor_row <= last_visible_row);
        std.debug.assert(self.cursor.row < rows);
        std.debug.assert(self.cursor.col < cols);
        if (self.wrap_pending) std.debug.assert(self.cursor.col == self.lineRightBoundary(self.cursor.row));
    }

    // -------------------------------------------------------------------------
    // Projected history and logical-output retention
    // -------------------------------------------------------------------------

    /// Retain one visible row only after all authority and projection allocations succeed.
    /// Failure leaves the row and existing history intact for the caller to handle.
    fn storeHistoryRow(self: *Screen, row: u16) error{ OutOfMemory, Capacity }!void {
        if (self.history_capacity == 0) return;
        const source = self.historyRowSource(row, false);
        const store = if (self.history_store) |*value| value else return;
        var prepared = store.preparePush(source) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Capacity => return error.Capacity,
            // zig-audit: acknowledge panic
            // reason: A live Screen row and its scalar sidecar are canonical internal owners; rejection proves invariant corruption.
            error.InvalidSource => @panic("visible history source invalid"),
        };
        if (prepared.dropsOldest()) self.recordDroppedProjectedRows(1);
        store.commitPush(&prepared);
    }

    /// Counts the used viewport prefix eligible for ED22 archival.
    /// Alternate screen has no history. Partial vertical margins do not
    /// authorize an archive; the terminal still performs the display erase.
    pub fn displayArchiveRows(self: *const Screen) u16 {
        if (self.history_capacity == 0 or self.scroll_top != 0 or self.scrollBottom() != self.rows -| 1) return 0;
        var count = self.rows;
        while (count != 0 and self.visibleRowStateLen(count - 1) == 0) : (count -= 1) {}
        return count;
    }

    /// Archives the first physical row without clearing a crossing cluster.
    /// Admission is completed before any mutation, regardless of DECSLRM.
    pub fn archiveDisplayRow(self: *Screen) error{ OutOfMemory, Capacity }!void {
        std.debug.assert(self.history_capacity != 0 and self.scroll_top == 0 and self.scrollBottom() == self.rows - 1);
        var prepared = try self.prepareScrollHistoryOne(0, self.rows - 1, false);
        defer self.discardPreparedHistory(&prepared);
        // Full viewport archival retains every row, including continuations.
        self.wrap_pending = false;
        self.scrollUpPrepared(if (prepared) |*row| row else null);
    }

    // The full semantic row is required when reserving before cluster clearing;
    // the actual retained extent is selected again after that clearing.
    fn historyRowSource(self: *const Screen, row: u16, full: bool) history_store_mod.Source {
        const start = self.rowStart(row);
        const len = if (full) self.lineColumnCount(row) else self.visibleRowStateLen(row);
        return .{
            .generation = self.rowGeneration(row) orelse 0,
            .cells = self.cells.?[start..][0..len],
            .scalars = &self.scalars.?,
            .scalar_start = start,
            .wrapped = self.rowWrapped(row),
            .geometry = self.lineGeometry(row),
        };
    }

    fn commitClearedHistoryRow(self: *Screen, row: u16, prepared: *history_store_mod.Store.Prepared) void {
        if (prepared.must_rebind) {
            const source = self.historyRowSource(row, false);
            self.history_store.?.rebindCleared(prepared, source) catch
                // zig-audit: acknowledge panic
                // reason: The full-row reservation covers every possible cleared row; a mismatch is an internal ownership breach.
                @panic("cleared history row exceeds its reservation");
        }
        const store = &self.history_store.?;
        if (prepared.dropsOldest()) self.recordDroppedProjectedRows(1);
        store.commitPush(prepared);
    }

    fn recordHistoryLoss(self: *Screen) void {
        self.history_loss_generation = std.math.add(
            u64,
            self.history_loss_generation,
            1,
            // zig-audit: acknowledge panic
            // reason: This process-lifetime identity/revision space is deliberately non-wrapping; exhaustion is an unrecoverable invariant breach.
        ) catch @panic("terminal history loss generation exhausted");
    }

    /// Finalizes the primary screen's current logical output line.
    pub fn finalizeOutputLine(self: *Screen) void {
        if (self.history_capacity == 0) return;
        if (self.output_lines_count == self.history_capacity)
            self.evictOldestOutputLine();
        const start = self.outputTextTail();
        var writer = StagedOutputTextWriter.init(
            self.output_text.?,
            start,
            retained_output_bytes_max - self.output_bytes,
        );
        writeOpenOutputLineStaged(self, &writer);
        if (writer.total > logical_output_line_bytes_max) {
            self.retainOutputLoss(writer.total);
            return;
        }
        if (writer.stored == writer.total) {
            self.commitOutputLine(.{ .text = .{
                .start = start,
                .len = @intCast(writer.total),
            } });
            return;
        }
        self.retainOpenOutputText(writer.total);
    }

    // Finalized output is copied separately because logical-history rows are
    // retained only after leaving the projection, while output identity belongs
    // to the earlier line-finalization boundary and must survive later reflow.
    fn retainOpenOutputText(self: *Screen, byte_count: usize) void {
        std.debug.assert(byte_count <= logical_output_line_bytes_max);
        self.prepareOutputLine(byte_count);
        const start = self.outputTextTail();
        var writer = OutputTextWriter.init(self.output_text.?, start);
        writeOpenOutputLine(self, &writer);
        std.debug.assert(writer.count == byte_count);
        self.commitOutputLine(.{ .text = .{
            .start = start,
            .len = @intCast(byte_count),
        } });
    }

    fn retainOutputText(self: *Screen, text: []const u8) void {
        std.debug.assert(text.len <= logical_output_line_bytes_max);
        self.prepareOutputLine(text.len);
        const start = self.outputTextTail();
        var writer = OutputTextWriter.init(self.output_text.?, start);
        writer.write(text);
        self.commitOutputLine(.{ .text = .{
            .start = start,
            .len = @intCast(text.len),
        } });
    }

    fn retainOutputLoss(self: *Screen, byte_count: usize) void {
        std.debug.assert(byte_count > logical_output_line_bytes_max);
        self.prepareOutputLine(0);
        self.commitOutputLine(.{ .loss = .{
            .byte_count = byte_count,
            .reason = .line_too_long,
        } });
    }

    fn prepareOutputLine(self: *Screen, byte_count: usize) void {
        std.debug.assert(self.history_capacity > 0);
        std.debug.assert(byte_count <= retained_output_bytes_max);
        while (self.output_lines_count == self.history_capacity or
            byte_count > retained_output_bytes_max - self.output_bytes)
        {
            self.evictOldestOutputLine();
        }
    }

    fn commitOutputLine(self: *Screen, value: OutputLine.Value) void {
        // zig-audit: acknowledge orelse_unreachable
        // reason: The owner invariant established before this lookup guarantees the value exists; absence would mean internal state corruption.
        const lines = self.output_lines orelse unreachable;
        std.debug.assert(self.output_lines_count < self.history_capacity);
        const slot_index = (self.output_lines_start + self.output_lines_count) %
            @as(u32, @intCast(lines.len));
        const slot = &lines[@intCast(slot_index)];
        std.debug.assert(slot.id == 0);
        slot.* = .{
            .id = self.takeOutputId(),
            .value = value,
        };
        self.output_lines_count += 1;
        self.output_bytes += value.retainedBytes();
        std.debug.assert(self.output_bytes <= retained_output_bytes_max);
    }

    fn evictOldestOutputLine(self: *Screen) void {
        // zig-audit: acknowledge orelse_unreachable
        // reason: The owner invariant established before this lookup guarantees the value exists; absence would mean internal state corruption.
        const lines = self.output_lines orelse unreachable;
        std.debug.assert(self.output_lines_count > 0);
        const slot = &lines[@intCast(self.output_lines_start)];
        std.debug.assert(slot.id != 0);
        switch (slot.value) {
            .text => |text| {
                std.debug.assert(text.start == self.output_text_start);
                self.output_bytes -= text.len;
                self.output_text_start = @intCast(
                    (@as(usize, text.start) + text.len) % retained_output_bytes_max,
                );
            },
            .loss => {},
        }
        slot.* = OutputLine.empty;
        self.output_lines_count -= 1;
        self.output_lines_start = (self.output_lines_start + 1) %
            @as(u32, @intCast(lines.len));
        if (self.output_lines_count == 0) {
            std.debug.assert(self.output_bytes == 0);
            self.output_lines_start = 0;
            self.output_text_start = 0;
        }
    }

    fn outputTextTail(self: *const Screen) u32 {
        std.debug.assert(self.output_text != null);
        return @intCast(
            (@as(usize, self.output_text_start) + self.output_bytes) %
                retained_output_bytes_max,
        );
    }

    fn takeOutputId(self: *Screen) u64 {
        const id = self.next_output_id;
        self.next_output_id = std.math.add(u64, id, 1) catch
            // zig-audit: acknowledge panic
            // reason: This process-lifetime identity/revision space is deliberately non-wrapping; exhaustion is an unrecoverable invariant breach.
            @panic("terminal logical output identity exhausted");
        return id;
    }

    /// Clone the finite projected-history and visible rows into one resize snapshot.
    ///
    /// Allocation failure releases partial clones and leaves this Screen unchanged.
    /// Rows older than `history_row_base` are not part of the snapshot and cannot
    /// return after widening.
    fn collectLogicalSnapshot(
        self: *const Screen,
        allocator: std.mem.Allocator,
    ) std.mem.Allocator.Error!LogicalSnapshot {
        var result = LogicalSnapshot{};
        errdefer result.deinit(allocator);
        var current_line = LogicalLine{};
        defer current_line.deinit(allocator);

        const cursor_row = self.historyCount() + self.cursor.row;
        const total = self.retainedRowCount();
        var logical_row: u32 = 0;
        while (logical_row < total) : (logical_row += 1) {
            const row = self.retainedRowAt(logical_row);
            if (logical_row == cursor_row) {
                current_line.cursor_offset =
                    @as(u32, @intCast(current_line.cells.items.len)) +
                    self.cursorOffsetInRow();
            }
            const content_len = self.retainedRowStateLen(row);
            try appendLogicalRetainedRow(
                allocator,
                &current_line,
                row,
                content_len,
            );

            if (!row.wrapped) {
                if (current_line.cursor_offset) |offset| {
                    result.cursor_found = true;
                    result.cursor_line_index = @intCast(result.logical_lines.items.len);
                    result.cursor_offset = offset;
                }
                try result.logical_lines.append(allocator, current_line);
                current_line = .{};
            }
        }

        if (current_line.cells.items.len > 0 or
            current_line.cursor_offset != null or
            result.logical_lines.items.len == 0)
        {
            if (current_line.cursor_offset) |offset| {
                result.cursor_found = true;
                result.cursor_line_index = @intCast(result.logical_lines.items.len);
                result.cursor_offset = offset;
            }
            try result.logical_lines.append(allocator, current_line);
            current_line = .{};
        }

        while (result.logical_lines.items.len > 1) {
            const last_idx = result.logical_lines.items.len - 1;
            const last = &result.logical_lines.items[last_idx];
            if (last.cells.items.len > 0) break;
            if (result.cursor_found and result.cursor_line_index == last_idx) break;
            last.deinit(allocator);
            result.logical_lines.items.len = last_idx;
        }
        return result;
    }

    fn cursorOffsetInRow(self: *const Screen) u32 {
        if (self.cols == 0) return 0;
        const line_cols = self.lineColumnCount(self.cursor.row);
        if (self.wrap_pending and self.cursor.col == line_cols - 1) return line_cols;
        return self.cursor.col;
    }

    /// Reports blank columns between retained row content and the cursor anchor.
    ///
    /// Screen reflow intentionally bounds the live cursor to retained logical
    /// content. Terminal savepoints additionally need this trailing distance so
    /// a saved cursor in blank space can preserve its horizontal anchor across
    /// a resize without changing the content projection itself.
    pub fn cursorTrailingBlankColumns(self: *const Screen) u16 {
        if (self.rows == 0 or self.cols == 0) return 0;
        const cursor_offset = self.cursorOffsetInRow();
        const content_len: u32 = self.visibleRowStateLen(self.cursor.row);
        if (cursor_offset <= content_len) return 0;
        return @intCast(cursor_offset - content_len);
    }

    const RetainedExtent = enum {
        state,
        text,
    };

    inline fn retainedCellExtends(cell: *const Cell, extent: RetainedExtent) bool {
        return switch (extent) {
            .state => !cell_values.cellsEqual(cell, &blank_cell),
            .text => cell.codepoint != 0,
        };
    }

    fn retainedCellsLen(
        cells: []const Cell,
        line_cols: u16,
        wrapped: bool,
        extent: RetainedExtent,
    ) u16 {
        var col = line_cols;
        while (col > 0) {
            const idx = col - 1;
            const cell = &cells[idx];
            if (retainedCellExtends(cell, extent)) {
                if (isSemanticWideLead(cell.*)) return @min(
                    line_cols,
                    col + @as(u16, cell.width) - 1,
                );
                return col;
            }
            col -= 1;
        }
        if (wrapped and line_cols > 0) return line_cols;
        return 0;
    }

    fn encodeRowScanEnd(end: u16, line_cols: u16) u8 {
        if (end == 0 or line_cols == 0) return row_scan_known_empty;
        const bounded = @min(end, line_cols);
        const scaled = @as(u32, bounded) * row_scan_positive_buckets;
        const bucket = (scaled + line_cols - 1) / line_cols;
        return row_scan_known_empty + @as(u8, @intCast(bucket));
    }

    fn decodeRowScanEnd(code: u8, line_cols: u16) u16 {
        std.debug.assert(code != 0);
        if (code == row_scan_known_empty or line_cols == 0) return 0;
        const bucket: u32 = code - row_scan_known_empty;
        const scaled = bucket * line_cols;
        return @intCast((scaled + row_scan_positive_buckets - 1) / row_scan_positive_buckets);
    }

    fn rowScanEnd(self: *const Screen, row: u16) u16 {
        const line_cols = self.lineColumnCount(row);
        const flags = self.row_flags orelse return line_cols;
        const physical = self.rowWrapIndex(row) orelse return line_cols;
        const code = (flags[@intCast(physical)] & row_scan_mask) >> row_scan_shift;
        return if (code == 0) line_cols else decodeRowScanEnd(code, line_cols);
    }

    fn retainedVisibleCellsLen(
        self: *const Screen,
        row: u16,
        extent: RetainedExtent,
    ) u16 {
        const line_cols = self.lineColumnCount(row);
        const found = retainedCellsLen(
            self.visibleRowCells(row),
            self.rowScanEnd(row),
            false,
            extent,
        );
        if (found != 0) return found;
        return if (self.rowWrapped(row) and line_cols != 0) line_cols else 0;
    }

    fn extendKnownRowScanEnd(self: *Screen, physical: u32, end: u16) void {
        const flags = self.row_flags orelse return;
        const slot = &flags[physical];
        const current = (slot.* & row_scan_mask) >> row_scan_shift;
        if (current == 0) return;
        const next = encodeRowScanEnd(end, self.columnCountForGeometry(geometryForRowFlags(slot.*)));
        if (next <= current) return;
        slot.* = (slot.* & ~row_scan_mask) | (next << row_scan_shift);
    }

    fn forgetRowScanEnd(self: *Screen, row: u16) void {
        if (self.history_capacity == 0) return;
        const flags = self.row_flags orelse return;
        const physical = self.rowWrapIndex(row) orelse return;
        flags[@intCast(physical)] &= ~row_scan_mask;
    }

    fn forgetAllRowScanEnds(self: *Screen) void {
        if (self.history_capacity == 0) return;
        const flags = self.row_flags orelse return;
        for (flags) |*value| value.* &= ~row_scan_mask;
    }

    fn establishEmptyRowScanEnd(self: *Screen, row: u16) void {
        const flags = self.row_flags orelse return;
        const physical = self.rowWrapIndex(row) orelse return;
        const slot = &flags[@intCast(physical)];
        slot.* = (slot.* & ~row_scan_mask) | (row_scan_known_empty << row_scan_shift);
    }

    fn visibleRowStateLen(self: *const Screen, row: u16) u16 {
        return self.retainedVisibleCellsLen(row, .state);
    }

    fn dropOldestProjectedRows(self: *Screen, row_count: u32) void {
        const history_count = self.historyCount();
        if (row_count == 0 or history_count == 0) return;

        const drop = @min(row_count, history_count);
        self.recordDroppedProjectedRows(drop);
        const store = if (self.history_store) |*value|
            value
        else
            // zig-audit: acknowledge panic
            // reason: A nonzero accepted history count requires its sole HistoryStore owner.
            @panic("accepted projected-history store missing");
        store.dropOldest(drop);
    }

    // -------------------------------------------------------------------------
    // Reset and borrowed observation
    // -------------------------------------------------------------------------

    /// Reset the grid and discard saved lines without recycling row identity.
    pub fn reset(self: *Screen) void {
        if (self.history_store) |*store| store.dropOldest(store.count());
        self.clearHistoryBoundary();
        self.cursor.reset();
        self.wrap_pending = false;
        self.auto_wrap = true;
        self.origin_mode = false;
        self.insert_mode = false;
        self.left_right_margin_mode = false;
        self.left_margin = 0;
        self.right_margin = self.cols -| 1;
        self.attr_change_extent_rect = false;
        self.view_padding_rows = 0;
        self.row_origin = 0;
        self.scroll_top = 0;
        self.scroll_bottom = self.rows -| 1;
        self.last_graphic = null;
        self.grapheme_clustering = false;
        self.unicode_origin = null;
        self.current_attrs = initial_cell_attrs;
        self.blink_presence = .{};
        if (self.cells) |c| @memset(c, blank_cell);
        if (self.scalars) |*storage| storage.clearAll();
        if (self.row_flags) |buf| @memset(buf, 0);
        self.tab_stops.reset();
        self.markAllRowsChanged();
    }

    // Applies DECSTR's bank-local defaults without erasing cells or moving the cursor.
    /// Resets soft terminal state while preserving cells and retained history.
    pub fn softReset(self: *Screen) bool {
        const cursor_before = self.cursor;
        var changed = self.wrap_pending or !self.auto_wrap or self.origin_mode or
            self.attr_change_extent_rect or self.scroll_top != 0 or self.scroll_bottom != self.rows -| 1 or
            !std.meta.eql(self.current_attrs, initial_cell_attrs);

        self.wrap_pending = false;
        self.auto_wrap = true;
        self.origin_mode = false;
        self.attr_change_extent_rect = false;
        self.scroll_top = 0;
        self.scroll_bottom = self.rows -| 1;
        self.current_attrs = initial_cell_attrs;
        self.cursor.restoreDefaultStyle();
        changed = !std.meta.eql(cursor_before, self.cursor) or changed;

        changed = self.tab_stops.resetChanged() or changed;
        var row: u16 = 0;
        while (row < self.rows) : (row += 1) {
            if (self.lineGeometry(row) != .single_width) changed = true;
            self.resetLineGeometry(row);
        }
        return changed;
    }

    /// Replaces the configured cursor default on this screen.
    pub fn setDefaultCursorStyle(self: *Screen, style: CursorStyle) void {
        self.cursor.setDefaultStyle(style);
    }

    /// Read visible cell value by row and column.
    pub fn cellAt(self: *const Screen, row: u16, col: u16) u21 {
        return @intCast(self.cellInfoAt(row, col).codepoint);
    }

    /// Returns a copied visible cell, or the blank default outside the grid.
    pub fn cellInfoAt(self: *const Screen, row: u16, col: u16) Cell {
        const c = self.cells orelse return blank_cell;
        if (row >= self.rows or col >= self.cols) return blank_cell;
        const start = self.rowStart(row);
        return c[@intCast(start + @as(u32, col))];
    }

    /// Copies one complete visible lead-cell scalar sequence.
    ///
    /// Continuation coordinates resolve to their exact lead cell. The returned
    /// slice borrows caller storage and remains valid independently of Screen
    /// mutation.
    pub fn cellScalarsAt(
        self: *const Screen,
        row: u16,
        col: u16,
        output: *[scalar_storage.maximum_scalars]u32,
    ) []const u32 {
        if (row >= self.rows or col >= self.cols) return &.{};
        const cells = self.cells orelse return &.{};
        const start = self.rowStart(row);
        const observed = &cells[start + col];
        const lead_start = if (observed.y == 0) start else self.rowStart(row -| observed.y);
        const index = lead_start + @as(u32, col -| observed.x);
        return self.copyLeadScalars(&cells[index], index, output);
    }

    fn copyLeadScalars(
        self: *const Screen,
        lead: *const Cell,
        index: u32,
        output: *[scalar_storage.maximum_scalars]u32,
    ) []const u32 {
        if (lead.codepoint == 0) return &.{};
        output[0] = lead.codepoint;
        if (lead.combining_len == 0) return output[0..1];
        const direct: usize = @min(
            @as(usize, lead.combining_len),
            lead.combining.len,
        );
        @memcpy(output[1..][0..direct], lead.combining[0..direct]);
        const tail = acceptedTail(&self.scalars.?, index, lead.combining_len);
        @memcpy(output[1 + direct ..][0..tail.len], tail);
        return output[0 .. 1 + direct + tail.len];
    }

    /// Return whether `col` is a configured stop, using default eight-column stops without storage.
    pub fn tabStopAt(self: *const Screen, col: u16) bool {
        return self.tab_stops.at(col);
    }

    /// Read history cell by recency index and column.
    pub fn historyRowAt(self: *const Screen, history_idx: u32, col: u16) u21 {
        return @intCast(self.historyCellAt(history_idx, col).codepoint);
    }

    /// Returns a copied history cell by recency, or a blank cell out of range.
    pub fn historyCellAt(self: *const Screen, history_idx: u32, col: u16) Cell {
        const store = if (self.history_store) |*value| value else return blank_cell;
        return store.cellAtRecency(history_idx, col);
    }

    /// Reads a cell by oldest-first retained row, spanning history and live rows.
    pub fn retainedCellInfoAt(self: *const Screen, row: u32, col: u16) ?Cell {
        if (row >= self.retainedRowCount() or col >= self.cols) return null;
        return self.retainedRowAt(row).cellInfoAt(col);
    }

    /// Copies a lead sequence by oldest-first retained row into caller storage.
    pub fn retainedCellScalarsAt(self: *const Screen, row: u32, col: u16, output: *[scalar_storage.maximum_scalars]u32) []const u32 {
        if (row >= self.retainedRowCount() or col >= self.cols) return &.{};
        return self.retainedRowAt(row).cellScalarsAt(col, output);
    }

    /// Copies one complete retained-history lead scalar sequence.
    pub fn historyCellScalarsAt(
        self: *const Screen,
        history_idx: u32,
        col: u16,
        output: *[scalar_storage.maximum_scalars]u32,
    ) []const u32 {
        const store = if (self.history_store) |*value| value else return &.{};
        return store.scalarsAtRecency(history_idx, col, output);
    }

    fn nextRowGeneration(self: *Screen) u64 {
        const result = self.next_row_generation;
        self.next_row_generation = std.math.add(u64, result, 1) catch
            // zig-audit: acknowledge panic
            // reason: This process-lifetime identity/revision space is deliberately non-wrapping; exhaustion is an unrecoverable invariant breach.
            @panic("row mutation identity exhausted");
        return result;
    }

    inline fn backgroundSource(attrs: *const CellAttrs) u64 {
        const color = if (attrs.reverse) attrs.fg else attrs.bg;
        return @as(u64, color.value) | (@as(u64, @backingInt(color.kind)) << 32) |
            (@as(u64, @intFromBool(attrs.reverse)) << 40);
    }

    inline fn backgroundSpanCovers(self: *const Screen, row: u16, first: u16, after: u16, source: u64) bool {
        const metadata = self.row_metadata orelse return false;
        const physical = self.rowWrapIndex(row) orelse return false;
        return metadata[physical].background.covers(first, after, source);
    }

    inline fn markRowChangedWithBackground(self: *Screen, logical_row: u16, background_changed: bool) void {
        const row = self.advanceRow(logical_row) orelse return;
        if (background_changed) {
            row.background_generation = row.generation;
            row.background.end = 0;
        }
    }

    inline fn markRowChangedRetainingBackground(self: *Screen, logical_row: u16, background_changed: bool) void {
        const row = self.advanceRow(logical_row) orelse return;
        if (background_changed) row.background_generation = row.generation;
    }

    inline fn advanceRow(self: *Screen, logical_row: u16) ?*RowMetadata {
        const metadata = self.row_metadata orelse return null;
        const index = self.rowWrapIndex(logical_row) orelse return null;
        const row = &metadata[index];
        row.generation = self.nextRowGeneration();
        row.ascii.end = 0;
        row.ordinary.end = 0;
        return row;
    }

    // Metadata-only changes preserve exact facts about the retained cell values.
    fn refreshRowIdentity(self: *Screen, row: u16) void {
        const metadata = self.row_metadata orelse return;
        const physical = self.rowWrapIndex(row) orelse return;
        metadata[physical].generation = self.nextRowGeneration();
    }

    /// Advances one visible logical row's non-consuming mutation identity.
    pub fn markRowChanged(self: *Screen, logical_row: u16) void {
        self.markRowChangedWithBackground(logical_row, true);
    }

    /// Advances every visible logical row. Conservative callers may use this
    /// when a structural edit changes an unknown or broad row set.
    pub fn markAllRowsChanged(self: *Screen) void {
        var row: u16 = 0;
        while (row < self.rows) : (row += 1) self.markRowChanged(row);
    }

    /// Returns a non-consuming identity for one currently visible screen row.
    pub fn rowGeneration(self: *const Screen, logical_row: u16) ?u64 {
        const generations = self.row_metadata orelse return null;
        const index = self.rowWrapIndex(logical_row) orelse return null;
        return generations[index].generation;
    }

    /// Returns a non-consuming ordinary-cell BG-source witness for this live row.
    /// Palette/default dependencies remain separate. This is not a display-pixel ID:
    /// while global reverse is enabled, foreground writes can change displayed BG
    /// without changing this witness, so consumers must use full rows or scan.
    pub fn rowBackgroundGeneration(self: *const Screen, logical_row: u16) ?u64 {
        const metadata = self.row_metadata orelse return null;
        const index = self.rowWrapIndex(logical_row) orelse return null;
        return metadata[index].background_generation;
    }

    fn noteRowChange(self: *Screen, row: u16, changed: bool) bool {
        if (changed) {
            self.forgetRowScanEnd(row);
            self.markRowChanged(row);
        }
        return changed;
    }

    fn noteRowRangeChange(self: *Screen, top: u16, bottom_inclusive: u16, changed: bool) bool {
        if (!changed or self.rows == 0) return changed;
        var row = top;
        const bottom = @min(bottom_inclusive, self.rows - 1);
        while (row <= bottom) : (row += 1) {
            self.forgetRowScanEnd(row);
            self.markRowChanged(row);
            if (row == bottom) break;
        }
        return changed;
    }

    fn noteAllRowsChange(self: *Screen, changed: bool) bool {
        if (changed) {
            self.forgetAllRowScanEnds();
            self.markAllRowsChanged();
        }
        return changed;
    }

    /// Borrows one visible row from this screen bank.
    pub fn visibleRowCells(self: *const Screen, row: u16) []const Cell {
        std.debug.assert(row < self.rows);
        // zig-audit: acknowledge orelse_unreachable
        // reason: The owner invariant established before this lookup guarantees the value exists; absence would mean internal state corruption.
        const cells = self.cells orelse unreachable;
        const start: usize = @intCast(self.rowStart(row));
        return cells[start..][0..self.cols];
    }

    /// Returns the live row mutation identity preserved by immutable history admission.
    pub fn historyRowGeneration(self: *const Screen, history_idx: u32) ?u64 {
        const store = if (self.history_store) |*value| value else return null;
        return store.generationRecency(history_idx);
    }

    /// Return retained history row count.
    pub fn historyCount(self: *const Screen) u32 {
        return if (self.history_store) |*store| store.count() else 0;
    }

    /// Returns the oldest projected history row identity.
    pub fn historyRowBase(self: *const Screen) u32 {
        return if (self.history_store) |*store| store.base() else 0;
    }

    /// Return configured history capacity.
    pub fn historyCapacity(self: *const Screen) u16 {
        return self.history_capacity;
    }

    // -------------------------------------------------------------------------
    // Action routing and cursor movement
    // -------------------------------------------------------------------------

    /// Apply one routed screen mutation request to this Screen.
    pub fn applyScreen(self: *Screen, event: Screen.Action) void {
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
            => self.applyCursorMove(event),
            .write_text, .write_codepoint => self.applyRetainedState(event),
            .line_feed,
            .next_line,
            .carriage_return,
            .backspace,
            .horizontal_tab,
            .horizontal_tab_forward,
            .horizontal_tab_back,
            => self.applyFlowMove(event),
            .horizontal_tab_set,
            .tab_clear_current,
            .tab_clear_all,
            .reset_default_tab_stops,
            => {
                // zig-audit: acknowledge discard
                // reason: This convenience action lane deliberately omits mutation reporting; the terminal uses applyTabState directly.
                _ = self.applyTabState(event);
            },
            .cursor_visible,
            .cursor_style,
            .cursor_shape,
            .cursor_color,
            .cursor_text_color,
            .auto_wrap,
            .origin_mode,
            .insert_mode,
            .left_right_margin_mode,
            => self.applyScreenState(event),
            .hard_reset => self.applyLineEdit(event),
        }
    }

    fn applyCursorMove(self: *Screen, event: Screen.Action) void {
        self.breakUnicodeStream();
        self.wrap_pending = false;
        switch (event) {
            .cursor_up => |n| self.setCursorRowClamped(@max(self.cursor.row -| n, self.cursorTopBoundary())),
            .cursor_down => |n| self.setCursorRowClamped(@min(self.cursor.row +| n, self.cursorBottomBoundary())),
            .cursor_forward => |n| self.cursor.setColByClient(@min(self.cursor.col +| n, self.cursorRightBoundary())),
            .cursor_back => |n| self.applyCursorBack(n, .none),
            .cursor_next_line => |n| self.cursor.setPositionByClient(
                @min(self.cursor.row +| n, self.cursorBottomBoundary()),
                self.relativeLineHomeCol(),
            ),
            .cursor_prev_line => |n| self.cursor.setPositionByClient(
                @max(self.cursor.row -| n, self.cursorTopBoundary()),
                self.relativeLineHomeCol(),
            ),
            .cursor_horizontal_absolute => |col| self.cursor.setColByClient(
                @min(self.resolveAbsoluteCol(col), self.lineRightBoundary(self.cursor.row)),
            ),
            .cursor_vertical_absolute => |row| {
                self.setCursorRowClamped(self.resolveAbsoluteRow(row));
                self.cursor.markAbsolutePositionTimestamp();
            },
            .cursor_position => |pos| self.applyCursorPosition(pos.row, pos.col),
            // zig-audit: acknowledge unreachable
            // reason: The surrounding validation and exhaustive state machine exclude this branch; reaching it would prove an internal invariant violation.
            else => unreachable,
        }
    }

    fn applyCursorPosition(self: *Screen, row: u16, col: u16) void {
        self.breakUnicodeStream();
        const resolved_row = @min(self.resolveAbsoluteRow(row), self.rows -| 1);
        self.cursor.setPositionByClient(
            resolved_row,
            @min(self.resolveAbsoluteCol(col), self.lineRightBoundary(resolved_row)),
        );
        self.cursor.markAbsolutePositionTimestamp();
    }

    /// Applies one absolute cursor position and reports exact cursor or pending-wrap mutation.
    pub inline fn moveCursorPosition(self: *Screen, row: u16, col: u16) bool {
        const row_before = self.cursor.row;
        const col_before = self.cursor.col;
        const timestamp_before = self.cursor.position_changed_timestamp_ns;
        const wrap_changed = self.cancelPendingWrap();
        self.applyCursorPosition(row, col);
        // Client movement identity advances only when these coordinates change.
        return wrap_changed or row_before != self.cursor.row or col_before != self.cursor.col or
            timestamp_before != self.cursor.position_changed_timestamp_ns;
    }

    // Applies one cursor-positioning event and reports exact position or pending-wrap mutation.
    /// Applies one cursor-motion action and reports semantic change.
    pub fn moveCursor(self: *Screen, event: Screen.Action) bool {
        const cursor_before = self.cursor;
        const wrap_before = self.wrap_pending;
        self.applyCursorMove(event);
        return !std.meta.eql(cursor_before, self.cursor) or wrap_before != self.wrap_pending;
    }

    fn applyRetainedState(self: *Screen, event: Screen.Action) void {
        switch (event) {
            .write_text => |text| self.writeText(text),
            .write_codepoint => |codepoint| self.writeCell(codepoint),
            // zig-audit: acknowledge unreachable
            // reason: The surrounding validation and exhaustive state machine exclude this branch; reaching it would prove an internal invariant violation.
            else => unreachable,
        }
    }

    fn applyFlowMove(self: *Screen, event: Screen.Action) void {
        self.breakUnicodeStream();
        self.wrap_pending = false;
        switch (event) {
            .line_feed => {
                self.setRowWrapped(self.cursor.row, false);
                self.lineFeed();
            },
            .next_line => {
                self.setRowWrapped(self.cursor.row, false);
                self.cursor.setColByClient(0);
                self.lineFeed();
            },
            .carriage_return => self.cursor.setColByClient(0),
            .backspace => self.applyCursorBack(1, .none),
            .horizontal_tab => self.horizontalTabForward(1),
            .horizontal_tab_forward => |count| self.horizontalTabForward(count),
            .horizontal_tab_back => |count| self.horizontalTabBack(count),
            // zig-audit: acknowledge unreachable
            // reason: The surrounding validation and exhaustive state machine exclude this branch; reaching it would prove an internal invariant violation.
            else => unreachable,
        }
    }

    /// Applies a tab-stop action and reports only actual stored-state mutation.
    pub fn applyTabState(self: *Screen, event: Screen.Action) bool {
        return switch (event) {
            .horizontal_tab_set => self.tab_stops.set(self.cursor.col),
            .tab_clear_current => self.tab_stops.clear(self.cursor.col),
            .tab_clear_all => self.tab_stops.clearAll(),
            .reset_default_tab_stops => self.tab_stops.resetChanged(),
            // zig-audit: acknowledge unreachable
            // reason: The surrounding validation and exhaustive state machine exclude this branch; reaching it would prove an internal invariant violation.
            else => unreachable,
        };
    }

    /// Backward movement follows the selected terminal wrapping mode.
    pub const ReverseWrap = enum { none, logical, extended };

    /// Applies BS/CUB motion and reports exact cursor or pending-wrap mutation.
    pub fn moveCursorBack(self: *Screen, count: u16, requested: ReverseWrap) bool {
        const cursor_before = self.cursor;
        const pending_before = self.wrap_pending;
        self.applyCursorBack(count, requested);
        return !std.meta.eql(cursor_before, self.cursor) or pending_before != self.wrap_pending;
    }

    fn applyCursorBack(self: *Screen, count: u16, requested: ReverseWrap) void {
        self.breakUnicodeStream();
        const wrap: ReverseWrap = if (self.auto_wrap) requested else .none;
        var remaining = count;
        if (wrap != .none and self.wrap_pending) remaining -|= 1;
        self.wrap_pending = false;

        const left = self.cursorLeftBoundary();
        if (wrap == .none or self.rows == 0 or self.cols == 0) {
            self.cursor.setColByClient(@max(self.cursor.col -| remaining, left));
            return;
        }

        const top = self.cursorTopBoundary();
        var row = self.cursor.row;
        var col = self.cursor.col;
        while (remaining != 0) {
            const within_row = @min(remaining, col -| left);
            col -= within_row;
            remaining -= within_row;
            if (remaining == 0) break;

            const previous_row = if (row == top) next: {
                if (wrap != .extended or top != self.scroll_top) break;
                break :next self.scrollBottom();
            } else next: {
                if (wrap == .logical and !self.rowWrapped(row - 1)) break;
                break :next row - 1;
            };
            const line_right = self.lineRightBoundary(previous_row);
            const right = if (self.left_right_margin_mode) @min(self.right_margin, line_right) else line_right;
            if (right < left) break;
            row = previous_row;
            col = right;
            remaining -= 1;
        }
        self.cursor.setPositionByClient(row, col);
    }

    fn applyScreenState(self: *Screen, event: Screen.Action) void {
        switch (event) {
            .cursor_visible => |visible| self.cursor.visible = visible,
            .cursor_style => |cursor_style| switch (cursor_style) {
                .restore_default => self.cursor.restoreDefaultStyle(),
                .program_override => |style| self.cursor.setProgramStyle(style),
            },
            .cursor_shape => |shape| self.cursor.setProgramShape(shape),
            .cursor_color => |value| self.cursor.cursor_color = value,
            .cursor_text_color => |value| self.cursor.cursor_text_color = value,
            .auto_wrap => |enabled| {
                self.auto_wrap = enabled;
                if (!enabled) self.wrap_pending = false;
            },
            .origin_mode => |enabled| {
                self.origin_mode = enabled;
                self.wrap_pending = false;
                self.cursor.setPositionByClient(if (enabled) self.scroll_top else 0, self.lineHomeCol());
            },
            .insert_mode => |enabled| self.insert_mode = enabled,
            .left_right_margin_mode => |enabled| {
                if (self.setLeftRightMarginMode(enabled)) return;
            },
            // zig-audit: acknowledge unreachable
            // reason: The surrounding validation and exhaustive state machine exclude this branch; reaching it would prove an internal invariant violation.
            else => unreachable,
        }
    }

    fn applyLineEdit(self: *Screen, event: Screen.Action) void {
        switch (event) {
            .hard_reset => self.reset(),
            // zig-audit: acknowledge unreachable
            // reason: The surrounding validation and exhaustive state machine exclude this branch; reaching it would prove an internal invariant violation.
            else => unreachable,
        }
    }

    // -------------------------------------------------------------------------
    // Erase, rectangular, line, and column editing
    // -------------------------------------------------------------------------

    /// Erases one display mode, preserving protected cells when requested.
    /// Returns whether cells, row state, history, or pending wrap changed; it cannot fail.
    pub fn eraseDisplay(self: *Screen, mode: EraseMode, protected: bool) bool {
        var changed = self.cancelPendingWrap();
        if (self.cells == null) return changed;
        if (self.rows == 0 or self.cols == 0) return changed;
        switch (mode) {
            .cursor_to_end => {
                changed = self.eraseRowRange(
                    self.cursor.row,
                    self.cursor.col,
                    self.lineColumnCount(self.cursor.row),
                    protected,
                ) or changed;
                if (self.cursor.col < self.lineColumnCount(self.cursor.row)) {
                    changed = self.clearRowContinuation(self.cursor.row) or changed;
                }
                var row = self.cursor.row + 1;
                while (row < self.rows) : (row += 1) {
                    changed = self.eraseFullDisplayRow(row, protected) or changed;
                }
            },
            .start_to_cursor => {
                var row: u16 = 0;
                while (row < self.cursor.row) : (row += 1) {
                    changed = self.eraseFullDisplayRow(row, protected) or changed;
                }
                changed = self.eraseRowRange(self.cursor.row, 0, self.cursor.col + 1, protected) or changed;
            },
            .all => {
                var row: u16 = 0;
                while (row < self.rows) : (row += 1) {
                    changed = self.eraseFullDisplayRow(row, protected) or changed;
                }
            },
            .scrollback => return self.clearScrollback() or changed,
        }
        return changed;
    }

    fn eraseFullDisplayRow(self: *Screen, row: u16, protected: bool) bool {
        var changed = self.eraseRowRange(row, 0, self.lineColumnCount(row), protected);
        changed = self.clearRowContinuation(row) or changed;
        if (self.lineGeometry(row) != .single_width) {
            self.resetLineGeometry(row);
            changed = true;
        }
        return changed;
    }

    /// Cancels latent autowrap and reports whether it was pending.
    pub fn cancelPendingWrap(self: *Screen) bool {
        const changed = self.wrap_pending;
        self.wrap_pending = false;
        return changed;
    }

    // Row continuation is published metadata, so changing it dirties the complete row.
    fn clearRowContinuation(self: *Screen, row: u16) bool {
        if (!self.rowWrapped(row)) return false;
        self.setRowWrapped(row, false);
        return true;
    }

    /// Set the hyperlink identity copied into subsequent cells and report exact mutation.
    /// Selects the hyperlink identity stored by subsequent cells.
    pub fn setCurrentLinkId(self: *Screen, link_id: u32) bool {
        if (self.current_attrs.link_id == link_id) return false;
        self.current_attrs.link_id = link_id;
        return true;
    }

    /// Resolve a zero-based row against the active origin region, saturating at its bottom.
    fn resolveAbsoluteRow(self: *const Screen, row: u16) u16 {
        if (!self.origin_mode) return row;
        const bottom = if (self.rows == 0) 0 else @min(self.scroll_bottom, self.rows - 1);
        const region_len = bottom - self.scroll_top;
        return self.scroll_top + @min(row, region_len);
    }

    /// Resolve a zero-based column against active origin-mode horizontal margins.
    fn resolveAbsoluteCol(self: *const Screen, col: u16) u16 {
        if (!(self.origin_mode and self.left_right_margin_mode)) return col;
        const region_len = self.right_margin - self.left_margin;
        return self.left_margin + @min(col, region_len);
    }

    /// Return the line-home column selected by origin and horizontal-margin modes.
    fn lineHomeCol(self: *const Screen) u16 {
        return if (self.origin_mode and self.left_right_margin_mode) self.left_margin else 0;
    }

    fn relativeLineHomeCol(self: *const Screen) u16 {
        return if (self.left_right_margin_mode) self.left_margin else 0;
    }

    // Relative movement follows iTerm2's directional margin rule: movement toward an active
    // margin stops there even when starting beyond the opposite margin.
    fn cursorTopBoundary(self: *const Screen) u16 {
        return if (self.cursor.row >= self.scroll_top) self.scroll_top else 0;
    }

    fn cursorBottomBoundary(self: *const Screen) u16 {
        const bottom = self.scrollBottom();
        return if (self.cursor.row <= bottom) bottom else self.rows -| 1;
    }

    fn cursorLeftBoundary(self: *const Screen) u16 {
        if (!self.left_right_margin_mode) return 0;
        if (self.cursor.col >= self.left_margin) return self.left_margin;
        return 0;
    }

    fn cursorRightBoundary(self: *const Screen) u16 {
        return self.cursorRightBoundaryAt(self.cursor.row, self.cursor.col);
    }

    // CUP beyond the right margin uses the row edge until wrapping re-enters the region.
    inline fn cursorRightBoundaryAt(self: *const Screen, row: u16, col: u16) u16 {
        const line_right = self.lineRightBoundary(row);
        if (!self.left_right_margin_mode) return line_right;
        return if (col <= self.right_margin) @min(self.right_margin, line_right) else line_right;
    }

    /// Clears visible cells and marks the complete screen dirty.
    /// Clears the visible grid without discarding retained history.
    pub fn clearVisibleCells(self: *Screen) void {
        self.blink_presence = .{ .possible = self.current_attrs.blink };
        if (self.cells) |cells| @memset(cells, blank_cell);
        if (self.scalars) |*storage| storage.clearAll();
        if (self.row_flags) |flags| @memset(flags, 0);
        self.markAllRowsChanged();
    }

    /// Moves the alternate-screen cursor to origin and clears pending wrap.
    pub fn resetCursorForAltEntry(self: *Screen) void {
        self.breakUnicodeStream();
        self.cursor.resetForAltEntry();
        self.wrap_pending = false;
        self.current_attrs = initial_cell_attrs;
    }

    /// Supplies the monotonic timestamp available to an absolute-position
    /// command parsed in the next terminal feed.
    pub fn setCursorMovementTimestamp(self: *Screen, timestamp_ns: u64) void {
        self.cursor.setMovementTimestamp(timestamp_ns);
    }

    /// Returns the monotonic timestamp of the latest absolute-position command.
    pub fn cursorMovementTimestamp(self: *const Screen) u64 {
        return self.cursor.position_changed_timestamp_ns;
    }

    /// Return the active horizontal editing boundary on the left.
    /// Returns the effective left margin for cursor motion.
    pub fn leftBoundary(self: *const Screen) u16 {
        return if (self.left_right_margin_mode) self.left_margin else 0;
    }

    /// Return the active horizontal editing boundary on the right.
    /// Returns the effective right margin for cursor motion.
    pub fn rightBoundary(self: *const Screen) u16 {
        return if (self.left_right_margin_mode)
            @min(self.right_margin, self.lineRightBoundary(self.cursor.row))
        else
            self.lineRightBoundary(self.cursor.row);
    }

    /// Returns the effective right boundary for one physical row.
    pub fn lineRightBoundary(self: *const Screen, row: u16) u16 {
        return self.lineColumnCount(row) -| 1;
    }

    fn setCursorRowClamped(self: *Screen, row: u16) void {
        const bounded_row = @min(row, self.rows -| 1);
        self.cursor.setPositionByClient(
            bounded_row,
            @min(self.cursor.col, self.lineRightBoundary(bounded_row)),
        );
    }

    /// Clears retained scrollback while preserving the visible grid.
    pub fn clearScrollback(self: *Screen) bool {
        const history_count = self.historyCount();
        const changed = history_count != 0;
        self.dropOldestProjectedRows(history_count);
        std.debug.assert(self.historyCount() == 0);
        return changed;
    }

    /// Stores one nonzero caller cell-pixel size for terminal protocol reports.
    pub fn setCellPixelSize(self: *Screen, width: u32, height: u32) void {
        std.debug.assert(width > 0);
        std.debug.assert(height > 0);
        self.cell_pixel_size = .{ .width = width, .height = height };
    }

    /// Returns configured nonzero cell pixels, when supplied by the embedding caller.
    pub fn cellPixelSize(self: *const Screen) ?CellPixelSize {
        return self.cell_pixel_size;
    }

    /// Reports the accepted erased logical range independently from a mutation.
    /// A caller must not infer the affected graphics columns from a physical
    /// screen width or the `changed` flag.
    pub const EraseResult = struct {
        changed: bool,
        range: ?struct { row: u16, left: u16, right: u16 } = null,
    };

    /// Erases one active-line mode, preserving protected cells when `selective` is set.
    /// Returns exact logical cell admission even when text is already blank.
    pub fn eraseLine(self: *Screen, mode: EraseMode, selective: bool) EraseResult {
        var changed = self.cancelPendingWrap();
        if (self.cells == null) return .{ .changed = changed };
        if (self.rows == 0 or self.cols == 0) return .{ .changed = changed };
        const line_cols = self.lineColumnCount(self.cursor.row);
        const range: [2]u16 = switch (mode) {
            .cursor_to_end => .{ self.cursor.col, line_cols },
            .start_to_cursor => .{ @as(u16, 0), self.cursor.col + 1 },
            .all => .{ @as(u16, 0), line_cols },
            .scrollback => return .{ .changed = changed },
        };
        changed = self.eraseRowRange(self.cursor.row, range[0], range[1], selective) or changed;
        if (mode == .all or mode == .cursor_to_end) {
            if (range[1] == line_cols) {
                changed = self.clearRowContinuation(self.cursor.row) or changed;
            }
        }
        if (changed) {
            self.forgetRowScanEnd(self.cursor.row);
            self.refreshRowIdentity(self.cursor.row);
        }
        const right_exclusive = @min(range[1], line_cols);
        return .{
            .changed = changed,
            .range = if (range[0] < right_exclusive)
                .{ .row = self.cursor.row, .left = range[0], .right = right_exclusive - 1 }
            else
                null,
        };
    }

    /// Erases at least one character through the logical row edge and tells
    /// consumers the exact accepted range, independent of text-cell mutation.
    pub fn eraseChars(self: *Screen, count: u16) EraseResult {
        var changed = self.cancelPendingWrap();
        if (self.rows == 0 or self.cols == 0) return .{ .changed = changed };
        const line_cols = self.lineColumnCount(self.cursor.row);
        if (self.cursor.col >= line_cols) return .{ .changed = changed };
        const amount = @min(@max(count, 1), line_cols - self.cursor.col);
        const right = self.cursor.col + amount - 1;
        changed = self.eraseRowRange(self.cursor.row, self.cursor.col, self.cursor.col + amount, false) or changed;
        if (self.cursor.col + amount == line_cols) {
            changed = self.clearRowContinuation(self.cursor.row) or changed;
        }
        if (changed) {
            self.forgetRowScanEnd(self.cursor.row);
            self.refreshRowIdentity(self.cursor.row);
        }
        return .{ .changed = changed, .range = .{ .row = self.cursor.row, .left = self.cursor.col, .right = right } };
    }

    /// Select ISO, DEC, or unprotected provenance for subsequently written cells.
    /// Returns false when the retained protection state is already identical.
    pub fn setCharacterProtection(self: *Screen, protection: ScreenProtection) bool {
        if (self.current_attrs.protected == protection) return false;
        self.current_attrs.protected = protection;
        return true;
    }

    /// Select rectangular or stream extent for subsequent rectangle-attribute changes.
    /// Returns false when the retained extent is already identical.
    pub fn setRectAttrExtent(self: *Screen, rectangular: bool) bool {
        if (self.attr_change_extent_rect == rectangular) return false;
        self.attr_change_extent_rect = rectangular;
        return true;
    }

    const RenditionRegion = struct {
        bounds: RectBounds,
        ends_in_page: bool = true,
    };

    // Originating extended DECCARA offsets vertical coordinates under
    // DECOM, but uses physical page bounds rather than scroll margins.
    // Keep the requested bottom's admission fact for stream extent:
    // an off-page endpoint does not truncate the final visible row.
    fn deccaraRegion(self: *const Screen, area: RectArea) ?RenditionRegion {
        if (self.rows == 0 or self.cols == 0) return null;
        const offset: u32 = if (self.origin_mode) self.scroll_top else 0;
        const top = offset + area.top;
        const bottom = offset + (area.bottom orelse self.rows - 1);
        if (top >= self.rows or top > bottom) return null;
        const left = @min(area.left, self.cols - 1);
        const right = @min(area.right orelse self.cols - 1, self.cols - 1);
        if ((self.attr_change_extent_rect or top == bottom) and left > right) return null;
        return .{
            .bounds = .{ .top = @intCast(top), .bottom = @intCast(@min(bottom, self.rows - 1)), .left = left, .right = right },
            .ends_in_page = bottom < self.rows,
        };
    }

    /// Apply shared SGR changes or DEC reverse selectors to existing cells.
    /// Cluster geometry and scalar ownership remain intact even at an edge.
    pub fn changeRectAttrs(self: *Screen, area: RectArea, operands: SgrOperands, reverse: bool) bool {
        // DECCARA is a rendition-only operation, including pending wrap.
        // Retain the existing distinct DECRARA motion and bounds policy.
        var changed = if (reverse) self.cancelPendingWrap() else false;
        const cells = self.cells orelse return changed;
        if (reverse and operands.values.len == 0) return changed;
        const region = if (reverse)
            RenditionRegion{ .bounds = self.rectBounds(area) orelse return changed }
        else
            self.deccaraRegion(area) orelse return changed;
        const bounds = region.bounds;
        var patch: SgrPatch = .{};
        if (!reverse) {
            Sgr(SgrPatch).apply(&patch, operands);
            if (patch.written == 0) return changed;
        }
        // Reverse selectors may introduce blink independently of the pen.
        if (reverse or patch.values.blink) self.blink_presence.possible = true;

        // A sized glyph's other rows depend on the lead's ink rendition.
        // Mark each dependent row once, without mutating its cell attributes.
        var dependent_after = bounds.top;
        var row = bounds.top;
        while (row <= bounds.bottom or row < dependent_after) : (row += 1) {
            var row_changed = false;
            if (row <= bounds.bottom) {
                const row_start = self.rowStart(row);
                const start_col = if (self.attr_change_extent_rect or row == bounds.top) bounds.left else 0;
                const requested_end = if (self.attr_change_extent_rect or (row == bounds.bottom and region.ends_in_page)) bounds.right else self.cols -| 1;
                // DEC double-width/height rows expose character columns,
                // not the inaccessible backing slots beyond their extent.
                // Keep DECRARA's separate, existing coordinate policy.
                const end_col = if (reverse) requested_end else @min(requested_end, self.lineColumnCount(row) - 1);
                var col = start_col;
                while (col <= end_col) : (col += 1) {
                    const cell = &cells[@intCast(row_start + @as(u32, col))];
                    const cell_changed = if (reverse)
                        reverseRectAttrOps(&cell.attrs, operands.values)
                    else
                        patch.apply(&cell.attrs);
                    if (cell_changed and cell.x == 0 and cell.y == 0 and cell.height > 1)
                        dependent_after = @max(dependent_after, @min(self.rows, row +| cell.height));
                    row_changed = cell_changed or row_changed;
                }
            }
            changed = self.noteRowChange(row, row_changed) or changed;
            if (!row_changed and row < dependent_after) self.markRowChangedWithBackground(row, false);
        }
        return changed;
    }

    /// Erase one clipped rectangle under ISO or DEC protection rules.
    /// Returns exact cell, row-continuation, or pending-wrap mutation.
    pub fn eraseRect(self: *Screen, area: RectArea, selective: bool) bool {
        var changed = self.cancelPendingWrap();
        const bounds = self.rectBounds(area) orelse return changed;
        var row = bounds.top;
        while (row <= bounds.bottom) : (row += 1) {
            changed = self.eraseRowRange(row, bounds.left, bounds.right + 1, selective) or changed;
            if (bounds.left == 0 and bounds.right + 1 == self.cols) {
                changed = self.clearRowContinuation(row) or changed;
            }
        }
        return self.noteAllRowsChange(changed);
    }

    /// Fill a clipped rectangle with `codepoint` and the current write attributes.
    /// Returns exact cell or pending-wrap mutation.
    pub fn fillRect(self: *Screen, area: RectArea, codepoint: u21) bool {
        var changed = self.cancelPendingWrap();
        const cells = self.cells orelse return changed;
        const bounds = self.rectBounds(area) orelse return changed;
        changed = self.clearClustersIntersecting(
            bounds.top,
            bounds.bottom + 1,
            bounds.left,
            bounds.right + 1,
        ) or changed;
        const fill = Cell{ .codepoint = codepoint, .attrs = self.current_attrs };
        var row = bounds.top;
        while (row <= bounds.bottom) : (row += 1) {
            const start = self.rowStart(row);
            var col = bounds.left;
            while (col <= bounds.right) : (col += 1) {
                const cell = &cells[start + col];
                if (std.meta.eql(cell.*, fill)) continue;
                clearAcceptedTail(&self.scalars.?, start + col, cell.combining_len);
                cell.* = fill;
                changed = true;
            }
        }
        return self.noteAllRowsChange(changed);
    }

    /// Copy one clipped page-one rectangle in overlap-safe row and column order.
    ///
    /// Unsupported pages and missing storage leave the destination unchanged.
    /// Returns exact destination-cell or pending-wrap mutation.
    pub fn copyRect(self: *Screen, request: RectCopy) error{ OutOfMemory, ScalarCapacity }!bool {
        const pending = self.wrap_pending;
        errdefer self.wrap_pending = pending;
        var changed = self.cancelPendingWrap();
        const cells = self.cells orelse return changed;
        if (request.source_page != 1 or request.dest_page != 1) return changed;
        const source = self.rectBounds(request.area) orelse return changed;
        const origin = self.activeOriginBounds();
        const dest_top = origin.top + @min(request.dest_top, origin.bottom - origin.top);
        const dest_left = origin.left + @min(request.dest_left, origin.right - origin.left);
        const height: u16 = source.bottom - source.top + 1;
        const width: u16 = source.right - source.left + 1;
        const copy_height = @min(height, origin.bottom - dest_top + 1);
        const copy_width = @min(width, origin.right - dest_left + 1);
        if (copy_height == 0 or copy_width == 0) return changed;
        if (dest_top == source.top and dest_left == source.left) return changed;
        var tail_count: usize = 0;
        var different = false;
        for (0..copy_height) |offset| {
            const row: u16 = @intCast(offset);
            const from = self.rowStart(source.top + row) + source.left;
            const to = self.rowStart(dest_top + row) + dest_left;
            for (0..copy_width) |col| {
                const src = &cells[from + col];
                if (src.width != 1 or src.height != 1 or src.x != 0 or src.y != 0) return changed;
                if (src.combining_len >= scalar_storage.inline_scalars) tail_count += 1;
                if (!different and !@call(.always_inline, cell_values.cellsEqual, .{ &cells[to + col], src })) different = true;
            }
        }
        if (!different and tail_count == 0) return changed;
        changed = changed or different;
        // Reserve independent tails before clearing any destination. Growth
        // can move scalar pages, so borrow each source only for its reservation.
        const storage = &self.scalars.?;
        const tails = try storage.allocator.alloc(scalar_storage.Prepared, tail_count);
        var reserved: usize = 0;
        defer {
            for (tails[0..reserved]) |*tail| tail.deinit();
            storage.allocator.free(tails);
        }
        if (tail_count != 0) {
            for (0..copy_height) |offset| {
                const row: u16 = @intCast(offset);
                const from = self.rowStart(source.top + row) + source.left;
                const to = self.rowStart(dest_top + row) + dest_left;
                for (0..copy_width) |col| {
                    const count = cells[from + col].combining_len;
                    if (count < scalar_storage.inline_scalars) continue;
                    const values = acceptedTail(storage, from + col, count);
                    const old = acceptedTail(storage, to + col, cells[to + col].combining_len);
                    if (!std.mem.eql(u32, values, old)) changed = true;
                    tails[reserved] = try storage.prepareGrowing(values);
                    reserved += 1;
                }
            }
        }
        changed = self.clearClustersIntersecting(
            dest_top,
            dest_top + copy_height,
            dest_left,
            dest_left + copy_width,
        ) or changed;

        // Reverse both axes together so the same order also consumes the
        // reserved tails from the correct end across the physical row ring.
        const reverse = dest_top > source.top or (dest_top == source.top and dest_left > source.left);
        var next: usize = if (reverse) reserved else 0;
        for (0..copy_height) |y| {
            const row: u16 = @intCast(if (reverse) copy_height - 1 - y else y);
            const from = self.rowStart(source.top + row) + source.left;
            const to = self.rowStart(dest_top + row) + dest_left;
            for (0..copy_width) |x| {
                const col = if (reverse) copy_width - 1 - x else x;
                const src = &cells[from + col];
                const dst = &cells[to + col];
                if (src.combining_len >= scalar_storage.inline_scalars) {
                    if (reverse) next -= 1;
                    tails[next].commit(to + col, dst.combining_len) catch
                        // zig-audit: acknowledge panic
                        // reason: This destination is visited once and its old count still owns its exact range.
                        @panic("accepted rectangle destination scalar mismatch");
                    if (!reverse) next += 1;
                } else if (dst.combining_len >= scalar_storage.inline_scalars) {
                    clearAcceptedTail(storage, to + col, dst.combining_len);
                }
                dst.* = src.*;
            }
        }
        std.debug.assert(next == if (reverse) @as(usize, 0) else reserved);
        return self.noteAllRowsChange(changed);
    }

    /// Inserts columns from the cursor through the active right margin across the vertical region.
    /// Returns exact cell, continuation, or pending-wrap mutation; an outside cursor changes no rows.
    pub fn insertColumns(self: *Screen, count: u16) bool {
        var changed = self.cancelPendingWrap();
        const bottom = self.scrollBottom();
        if (self.rows == 0 or self.cols == 0 or self.scroll_top > bottom) return changed;
        if (self.cursor.row < self.scroll_top or self.cursor.row > bottom) return changed;
        if (!self.cursorWithinHorizontalMargins()) return changed;
        var row = self.scroll_top;
        while (row <= bottom) : (row += 1) changed = self.insertColumnsInRow(row, count) or changed;
        return self.noteAllRowsChange(changed);
    }

    /// Deletes columns from the cursor through the active right margin across the vertical region.
    /// Returns exact cell, continuation, or pending-wrap mutation; an outside cursor changes no rows.
    pub fn deleteColumns(self: *Screen, count: u16) bool {
        var changed = self.cancelPendingWrap();
        const bottom = self.scrollBottom();
        if (self.rows == 0 or self.cols == 0 or self.scroll_top > bottom) return changed;
        if (self.cursor.row < self.scroll_top or self.cursor.row > bottom) return changed;
        if (!self.cursorWithinHorizontalMargins()) return changed;
        var row = self.scroll_top;
        while (row <= bottom) : (row += 1) changed = self.deleteColumnsInRow(row, count) or changed;
        return self.noteAllRowsChange(changed);
    }

    /// The direction of an entire scroll-region column shift.
    pub const ColumnShift = enum { left, right };
    /// Reports the exact rows and columns admitted by one column shift.
    pub const ColumnShiftResult = struct {
        changed: bool,
        region: ?struct { top: u16, bottom: u16, left: u16, right: u16, amount: u16 } = null,
    };

    /// Shift active scroll-region columns once and return the admitted region.
    /// Changes to pending wrap alone do not authorize graphics movement.
    pub fn shiftColumns(self: *Screen, direction: ColumnShift, count: u16) ColumnShiftResult {
        const changed = self.cancelPendingWrap();
        const top = self.scroll_top;
        const bottom = self.scrollBottom();
        const left = self.leftBoundary();
        const right = self.rightBoundary();
        if (self.rows == 0 or self.cols == 0 or count == 0 or top > bottom or left > right or right >= self.cols)
            return .{ .changed = changed };
        const amount: u16 = @intCast(@min(@as(u32, count), @as(u32, right) - left + 1));
        const shifted = switch (direction) {
            .left => self.shiftColumnsLeftInBounds(amount, left, right),
            .right => self.shiftColumnsRightInBounds(amount, left, right),
        };
        return .{
            .changed = shifted or changed,
            .region = .{ .top = top, .bottom = bottom, .left = left, .right = right, .amount = amount },
        };
    }

    fn shiftColumnsLeftInBounds(self: *Screen, count: u16, left: u16, right: u16) bool {
        const bottom = self.scrollBottom();
        if (self.cols == 0 or left > right or right >= self.cols or self.scroll_top > bottom) return false;
        var changed = false;
        var row = self.scroll_top;
        while (row <= bottom) : (row += 1) changed = self.shiftRowLeft(row, count, left, right) or changed;
        return self.noteAllRowsChange(changed);
    }

    fn shiftColumnsRightInBounds(self: *Screen, count: u16, left: u16, right: u16) bool {
        const bottom = self.scrollBottom();
        if (self.cols == 0 or left > right or right >= self.cols or self.scroll_top > bottom) return false;
        var changed = false;
        var row = self.scroll_top;
        while (row <= bottom) : (row += 1) changed = self.shiftRowRight(row, count, left, right) or changed;
        return self.noteAllRowsChange(changed);
    }

    /// Insert at least one erase cell at the cursor within the right boundary.
    /// Returns exact cell, continuation, or pending-wrap mutation.
    pub fn insertChars(self: *Screen, count: u16) bool {
        var changed = self.cancelPendingWrap();
        if (self.rows == 0 or self.cols == 0) return changed;
        if (self.cursor.col >= self.cols) return changed;
        if (!self.cursorWithinHorizontalMargins()) return changed;
        const right = self.rightBoundary();
        if (self.cursor.col > right) return changed;

        const amount = @min(@max(count, 1), right - self.cursor.col + 1);
        changed = self.prepareCellShift(self.cursor.row, self.cursor.col, right, amount, false) or changed;
        const row = self.rowCells(self.cursor.row) orelse return changed;
        const src_col = screenColCount(self.cursor.col);
        const dst_col = src_col + screenColCount(amount);
        const move_len = screenColCount(right + 1) - dst_col;

        std.debug.assert(src_col <= dst_col);
        std.debug.assert(dst_col <= screenColCount(right + 1));
        std.debug.assert(dst_col + move_len == screenColCount(right + 1));
        std.debug.assert(src_col + move_len <= row.len);
        std.debug.assert(dst_col + move_len <= row.len);
        std.debug.assert(src_col + screenColCount(amount) <= row.len);

        const erase = self.eraseCell();
        var cells_changed = false;
        var col = src_col;
        const end = screenColCount(right + 1);
        while (col < end) : (col += 1) {
            const replacement = if (col < dst_col) erase else row[@intCast(col - screenColCount(amount))];
            if (!std.meta.eql(row[@intCast(col)], replacement)) cells_changed = true;
        }
        if (move_len > 0) {
            const base = self.rowStart(self.cursor.row);
            self.moveCells(
                base + dst_col,
                base + src_col,
                move_len,
                true,
            );
        }
        self.clearScalarCells(
            self.rowStart(self.cursor.row) + src_col,
            screenColCount(amount),
        );
        @memset(row[@intCast(src_col)..@intCast(src_col + screenColCount(amount))], erase);
        cells_changed = self.clearRowContinuation(self.cursor.row) or cells_changed;
        return self.noteRowChange(self.cursor.row, cells_changed or changed);
    }

    /// Delete at least one cell at the cursor within the right boundary.
    /// Returns exact cell, continuation, or pending-wrap mutation.
    pub fn deleteChars(self: *Screen, count: u16) bool {
        var changed = self.cancelPendingWrap();
        if (self.rows == 0 or self.cols == 0) return changed;
        if (self.cursor.col >= self.cols) return changed;
        if (!self.cursorWithinHorizontalMargins()) return changed;
        const right = self.rightBoundary();
        if (self.cursor.col > right) return changed;

        const amount = @min(@max(count, 1), right - self.cursor.col + 1);
        changed = self.prepareCellShift(self.cursor.row, self.cursor.col, right, amount, true) or changed;
        const row = self.rowCells(self.cursor.row) orelse return changed;
        const dst_col = screenColCount(self.cursor.col);
        const src_col = @min(dst_col + screenColCount(amount), screenColCount(right + 1));
        const move_len = screenColCount(right + 1) - src_col;
        const tail_start = screenColCount(right + 1) - screenColCount(amount);
        const tail_end = screenColCount(right + 1);

        std.debug.assert(dst_col <= src_col);
        std.debug.assert(src_col <= tail_end);
        std.debug.assert(src_col + move_len == tail_end);
        std.debug.assert(dst_col + move_len <= row.len);
        std.debug.assert(src_col + move_len <= row.len);
        std.debug.assert(tail_start <= tail_end);
        std.debug.assert(tail_end <= row.len);

        const erase = self.eraseCell();
        var cells_changed = false;
        var col = dst_col;
        while (col < tail_end) : (col += 1) {
            const replacement = if (col < tail_start) row[@intCast(col + screenColCount(amount))] else erase;
            if (!std.meta.eql(row[@intCast(col)], replacement)) cells_changed = true;
        }
        if (move_len > 0) {
            const base = self.rowStart(self.cursor.row);
            self.moveCells(base + dst_col, base + src_col, move_len, false);
        }
        self.clearScalarCells(
            self.rowStart(self.cursor.row) + tail_start,
            screenColCount(amount),
        );
        @memset(row[@intCast(tail_start)..@intCast(tail_end)], erase);
        cells_changed = self.clearRowContinuation(self.cursor.row) or cells_changed;
        return self.noteRowChange(self.cursor.row, cells_changed or changed);
    }

    fn insertColumnsInRow(self: *Screen, row: u16, count: u16) bool {
        const line_cols = self.lineColumnCount(row);
        const line_right = line_cols - 1;
        const right = if (self.left_right_margin_mode) @min(self.right_margin, line_right) else line_right;
        if (self.cursor.col > right) return false;
        const amount = @min(@max(count, 1), right - self.cursor.col + 1);
        var changed = self.prepareCellShift(row, self.cursor.col, right, amount, false);
        const amount_cols = screenColCount(amount);
        const cells = self.rowCells(row) orelse return false;
        const cursor_col = screenColCount(self.cursor.col);
        const dst_col = cursor_col + amount_cols;
        const end = screenColCount(right + 1);
        const move_len = end - dst_col;
        const erase = self.eraseCell();
        var col = cursor_col;
        while (col < end) : (col += 1) {
            const replacement = if (col < dst_col) erase else cells[@intCast(col - amount_cols)];
            if (!std.meta.eql(cells[@intCast(col)], replacement)) changed = true;
        }

        std.debug.assert(cursor_col <= dst_col);
        std.debug.assert(dst_col <= end);
        std.debug.assert(dst_col + move_len == end);
        std.debug.assert(cursor_col + move_len <= cells.len);
        std.debug.assert(dst_col + move_len <= cells.len);
        std.debug.assert(cursor_col + amount_cols <= cells.len);

        if (move_len > 0) {
            const base = self.rowStart(row);
            self.moveCells(
                base + dst_col,
                base + cursor_col,
                move_len,
                true,
            );
        }
        self.clearScalarCells(
            self.rowStart(row) + cursor_col,
            amount_cols,
        );
        @memset(cells[@intCast(cursor_col)..@intCast(cursor_col + amount_cols)], erase);
        changed = self.clearRowContinuation(row) or changed;
        return changed;
    }

    fn deleteColumnsInRow(self: *Screen, row: u16, count: u16) bool {
        const line_cols = self.lineColumnCount(row);
        const line_right = line_cols - 1;
        const right = if (self.left_right_margin_mode) @min(self.right_margin, line_right) else line_right;
        if (self.cursor.col > right) return false;
        const amount = @min(@max(count, 1), right - self.cursor.col + 1);
        var changed = self.prepareCellShift(row, self.cursor.col, right, amount, true);
        const amount_cols = screenColCount(amount);
        const cells = self.rowCells(row) orelse return false;
        const cursor_col = screenColCount(self.cursor.col);
        const end = screenColCount(right + 1);
        const src_col = cursor_col + amount_cols;
        const move_len = end - src_col;
        const tail_start = end - amount_cols;
        const erase = self.eraseCell();
        var col = cursor_col;
        while (col < end) : (col += 1) {
            const replacement = if (col < tail_start) cells[@intCast(col + amount_cols)] else erase;
            if (!std.meta.eql(cells[@intCast(col)], replacement)) changed = true;
        }

        std.debug.assert(cursor_col <= src_col);
        std.debug.assert(src_col <= end);
        std.debug.assert(src_col + move_len == end);
        std.debug.assert(cursor_col + move_len <= cells.len);
        std.debug.assert(src_col + move_len <= cells.len);

        if (move_len > 0) {
            const base = self.rowStart(row);
            self.moveCells(
                base + cursor_col,
                base + src_col,
                move_len,
                false,
            );
        }
        self.clearScalarCells(
            self.rowStart(row) + tail_start,
            amount_cols,
        );
        @memset(
            cells[@intCast(tail_start)..@intCast(end)],
            erase,
        );
        changed = self.clearRowContinuation(row) or changed;
        return changed;
    }

    fn shiftRowLeft(self: *Screen, row: u16, count: u16, left: u16, right: u16) bool {
        if (left > right or right >= self.cols) return false;

        const width = right - left + 1;
        const amount = @min(@max(count, 1), width);
        var changed = self.prepareCellShift(row, left, right, amount, true);
        const cells = self.rowCells(row) orelse return false;
        const left_idx = screenColCount(left);
        const move_len = screenColCount(width - amount);
        const end = left_idx + screenColCount(width);
        const erase = self.eraseCell();
        var col = left_idx;
        while (col < end) : (col += 1) {
            const replacement = if (col < left_idx + move_len)
                cells[@intCast(col + screenColCount(amount))]
            else
                erase;
            if (!std.meta.eql(cells[@intCast(col)], replacement)) changed = true;
        }

        std.debug.assert(width > 0);
        std.debug.assert(amount <= width);
        std.debug.assert(right + 1 <= self.cols);
        std.debug.assert(left_idx + screenColCount(width) <= cells.len);
        std.debug.assert(left_idx + screenColCount(amount) + move_len <= cells.len);
        std.debug.assert(left_idx + move_len <= left_idx + screenColCount(width));

        if (move_len > 0) {
            const source_start = left_idx + screenColCount(amount);
            const base = self.rowStart(row);
            self.moveCells(
                base + left_idx,
                base + source_start,
                move_len,
                false,
            );
        }
        self.clearScalarCells(
            self.rowStart(row) + left_idx + move_len,
            screenColCount(amount),
        );
        @memset(cells[@intCast(left_idx + move_len)..@intCast(end)], erase);
        changed = self.clearRowContinuation(row) or changed;
        return changed;
    }

    fn shiftRowRight(self: *Screen, row: u16, count: u16, left: u16, right: u16) bool {
        if (left > right or right >= self.cols) return false;

        const width = right - left + 1;
        const amount = @min(@max(count, 1), width);
        var changed = self.prepareCellShift(row, left, right, amount, false);
        const cells = self.rowCells(row) orelse return false;
        const left_idx = screenColCount(left);
        const move_len = screenColCount(width - amount);
        const amount_cols = screenColCount(amount);
        const end = left_idx + screenColCount(width);
        const erase = self.eraseCell();
        var col = left_idx;
        while (col < end) : (col += 1) {
            const replacement = if (col < left_idx + amount_cols) erase else cells[@intCast(col - amount_cols)];
            if (!std.meta.eql(cells[@intCast(col)], replacement)) changed = true;
        }

        std.debug.assert(width > 0);
        std.debug.assert(amount <= width);
        std.debug.assert(right + 1 <= self.cols);
        std.debug.assert(left_idx + screenColCount(width) <= cells.len);
        std.debug.assert(left_idx + screenColCount(amount) + move_len <= cells.len);
        std.debug.assert(left_idx + screenColCount(amount) <= left_idx + screenColCount(width));

        if (move_len > 0) {
            const destination_start = left_idx + amount_cols;
            const base = self.rowStart(row);
            self.moveCells(
                base + destination_start,
                base + left_idx,
                move_len,
                true,
            );
        }
        self.clearScalarCells(
            self.rowStart(row) + left_idx,
            amount_cols,
        );
        @memset(cells[@intCast(left_idx)..@intCast(left_idx + amount_cols)], erase);
        changed = self.clearRowContinuation(row) or changed;
        return changed;
    }

    // -------------------------------------------------------------------------
    // Cell and scalar mutation support
    // -------------------------------------------------------------------------

    fn rowCells(self: *Screen, row: u16) ?[]Cell {
        const cells = self.cells orelse return null;
        const start = self.rowStart(row);
        std.debug.assert(row < self.rows);
        std.debug.assert(start + screenColCount(self.cols) <= cells.len);
        return cells[@intCast(start)..@intCast(start + screenColCount(self.cols))];
    }

    fn clearScalarCells(self: *Screen, start: u32, count: u32) void {
        const storage = if (self.scalars) |*value| value else return;
        if (!storage.hasAllocatedRanges()) return;
        const cells = self.cells orelse return;
        var index = start;
        while (index < start + count) : (index += 1)
            clearAcceptedTail(storage, index, cells[index].combining_len);
    }

    fn moveCells(
        self: *Screen,
        destination: u32,
        source: u32,
        count: u32,
        backwards: bool,
    ) void {
        const storage = if (self.scalars) |*value| value else return;
        const cells = self.cells orelse return;
        if (source == destination or count == 0) return;
        std.debug.assert(if (backwards) destination > source else destination < source);
        if (!storage.hasAllocatedRanges()) {
            if (backwards)
                std.mem.copyBackwards(Cell, cells[destination..][0..count], cells[source..][0..count])
            else
                std.mem.copyForwards(Cell, cells[destination..][0..count], cells[source..][0..count]);
            return;
        }
        var preflight: u32 = 0;
        while (preflight < count) : (preflight += 1) {
            const source_count = storage.validate(
                source + preflight,
                cells[source + preflight].combining_len,
                // zig-audit: acknowledge panic
                // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
            ) catch @panic("accepted source scalar mismatch");
            const destination_count = storage.validate(
                destination + preflight,
                cells[destination + preflight].combining_len,
                // zig-audit: acknowledge panic
                // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
            ) catch @panic("accepted destination scalar mismatch");
            if (source_count > scalar_storage.maximum_tail_scalars or
                destination_count > scalar_storage.maximum_tail_scalars)
                // zig-audit: acknowledge unreachable
                // reason: The surrounding validation and exhaustive state machine exclude this branch; reaching it would prove an internal invariant violation.
                unreachable;
        }
        if (backwards) {
            var remaining = count;
            while (remaining != 0) {
                remaining -= 1;
                storage.move(
                    source + remaining,
                    cells[source + remaining].combining_len,
                    destination + remaining,
                    cells[destination + remaining].combining_len,
                    // zig-audit: acknowledge catch_unreachable
                    // reason: The operation runs on state or storage already validated/reserved by this owner; failure would contradict the established invariant.
                ) catch unreachable;
                cells[destination + remaining] = cells[source + remaining];
                cells[source + remaining] = blank_cell;
            }
        } else {
            var index: u32 = 0;
            while (index < count) : (index += 1) {
                storage.move(
                    source + index,
                    cells[source + index].combining_len,
                    destination + index,
                    cells[destination + index].combining_len,
                    // zig-audit: acknowledge catch_unreachable
                    // reason: The operation runs on state or storage already validated/reserved by this owner; failure would contradict the established invariant.
                ) catch unreachable;
                cells[destination + index] = cells[source + index];
                cells[source + index] = blank_cell;
            }
        }
    }

    // -------------------------------------------------------------------------
    // Text and grapheme admission
    // -------------------------------------------------------------------------

    const GraphicPosition = struct { row: u16, col: u16 };
    const UnicodeOrigin = struct {
        lead: GraphicPosition,
        cursor_col: u16,
        cursor_row: u16,
        wrap: bool,
        movement: u64,
        generation: u64,
    };

    /// Selects the negotiated Contour profile without changing existing cells.
    pub fn setGraphemeClustering(self: *Screen, enabled: bool) bool {
        if (self.grapheme_clustering == enabled) return false;
        self.grapheme_clustering = enabled;
        self.unicode_origin = null;
        return true;
    }

    /// Ends a consecutive graphic stream when a caller addresses another cut.
    pub fn breakUnicodeStream(self: *Screen) void {
        if (self.grapheme_clustering) self.unicode_origin = null;
    }

    fn rememberUnicodeOrigin(self: *Screen, row: u16, col: u16) void {
        if (!self.grapheme_clustering) return;
        const generation = self.rowGeneration(row) orelse {
            self.unicode_origin = null;
            return;
        };
        self.unicode_origin = .{
            .lead = .{ .row = row, .col = col },
            .cursor_col = self.cursor.col,
            .cursor_row = self.cursor.row,
            .wrap = self.wrap_pending,
            .movement = self.cursor.position_changed_by_client_at,
            .generation = generation,
        };
    }

    fn unicodeContinuation(self: *const Screen) ?GraphicPosition {
        const origin = self.unicode_origin orelse return null;
        if (origin.movement != self.cursor.position_changed_by_client_at or
            origin.cursor_row != self.cursor.row or origin.cursor_col != self.cursor.col or
            origin.wrap != self.wrap_pending or self.rowGeneration(origin.lead.row) != origin.generation)
            return null;
        return origin.lead;
    }

    /// Write one byte per cell through the terminal's graphic write path.
    pub fn writeText(self: *Screen, text: []const u8) void {
        for (text) |byte| self.writeCell(@intCast(byte));
    }

    /// Writes one printable ASCII scalar when the ordinary 1x1 cell path is exact.
    /// Returns false when the caller must use the canonical Unicode writer.
    pub fn tryWritePlainAscii(self: *Screen, byte: u8) bool {
        std.debug.assert(byte >= 0x20 and byte <= 0x7e);
        return self.writePlainAsciiPrefix(&.{byte}) == 1;
    }

    /// Writes an ordinary printable prefix within the current physical row.
    /// Proven matching attributes stay in the codepoint-only loop; styled work has its own call boundary.
    /// Stops before controls, Unicode, wrapping or any cell requiring the canonical writer.
    pub fn writePlainAsciiPrefix(self: *Screen, bytes: []const u8) usize {
        if (self.cols == 0 or self.rows == 0 or self.wrap_pending or self.insert_mode or
            self.left_right_margin_mode) return 0;
        const cells = self.cells orelse return 0;
        // Prepend and other non-ASCII clusters must be allowed to join the
        // first ASCII scalar before a fast prefix overwrites the next cell.
        if (self.grapheme_clustering) {
            if (self.unicodeContinuation()) |origin| {
                const lead = cells[self.rowStart(origin.row) + origin.col];
                if (lead.codepoint < 0x20 or lead.codepoint > 0x7e or lead.combining_len != 0) return 0;
            }
        }
        const flags = self.row_flags orelse return 0;
        var physical_row = @as(u32, self.row_origin) + @as(u32, self.cursor.row);
        if (physical_row >= self.rows) physical_row -= self.rows;
        const physical_flags = flags[physical_row];
        if (physical_flags & row_geometry_mask != 0) return 0;
        const col = self.cursor.col;
        const start = physical_row * @as(u32, self.cols) + @as(u32, col);
        const limit = @min(bytes.len, self.cols - col);
        const scan_code = (physical_flags & row_scan_mask) >> row_scan_shift;
        const default_empty_row =
            scan_code == row_scan_known_empty and
            cell_values.attrsEqual(&self.current_attrs, &initial_cell_attrs);
        const metadata = self.row_metadata orelse return 0;
        const span = &metadata[physical_row].ascii;
        var count: usize = 0;
        if (default_empty_row) {
            while (count < limit) : (count += 1) {
                const byte = bytes[count];
                if (byte < 0x20 or byte > 0x7e) break;
                cells[start + count].codepoint = byte;
            }
        } else {
            const matching_span = span.start < span.end and cell_values.attrsEqual(&span.attrs, &self.current_attrs);
            if (matching_span and col >= span.start and col < span.end) {
                const span_limit = @min(limit, span.end - col);
                while (count < span_limit) : (count += 1) {
                    const byte = bytes[count];
                    if (byte < 0x20 or byte > 0x7e) break;
                    cells[start + count].codepoint = byte;
                }
            } else {
                return @call(.never_inline, Screen.writeStyledAsciiPrefix, .{ self, bytes, physical_row, col, matching_span });
            }
        }
        if (count == 0) return 0;
        @call(.always_inline, Screen.finishAsciiPrefix, .{ self, physical_row, col, count, bytes[count - 1] });
        return count;
    }

    fn finishAsciiPrefix(self: *Screen, physical_row: u32, col: u16, count: usize, last: u8) void {
        if (self.last_graphic) |*graphic| {
            graphic.codepoint = last;
            graphic.width = 1;
            graphic.combining_len = 0;
        } else {
            self.last_graphic = .{ .codepoint = last, .width = 1 };
        }
        const right = self.cols - 1;
        const after = col + @as(u16, @intCast(count));
        if (self.history_capacity != 0)
            @call(.never_inline, Screen.extendKnownRowScanEnd, .{ self, physical_row, after });
        // Every scalar write moves one column except the final right-edge write.
        self.cursor.position_changed_by_client_at +|= @intCast(@min(count, right - col));
        self.cursor.setPositionStructural(self.cursor.row, @min(after, right));
        if (after > right and self.auto_wrap) self.wrap_pending = true;
        // Preserve the exact identities allocated by the scalar ASCII path.
        if (self.row_metadata) |generations| {
            const next = std.math.add(u64, self.next_row_generation, @intCast(count)) catch
                // zig-audit: acknowledge panic
                // reason: Row mutation identities are non-wrapping; this bounded batch reserves exactly one per accepted scalar.
                @panic("row mutation identity exhausted");
            generations[physical_row].generation = next - 1;
            generations[physical_row].ascii.erased = false;
            self.next_row_generation = next;
        }
        self.rememberUnicodeOrigin(self.cursor.row, after - 1);
    }

    fn writeStyledAsciiPrefix(self: *Screen, bytes: []const u8, physical_row: u32, col: u16, matching_span: bool) usize {
        const cells = self.cells.?;
        const row = &self.row_metadata.?[physical_row];
        const start = physical_row * @as(u32, self.cols) + @as(u32, col);
        const limit = @min(bytes.len, self.cols - col);
        const geometry_known = col >= row.ordinary.start and col < row.ordinary.end;
        var ordinary_after = if (geometry_known) row.ordinary.end else col;
        if (!geometry_known) {
            if (col >= row.ascii.start and col < row.ascii.end) ordinary_after = row.ascii.end;
            const background = row.background;
            if (col >= background.start and col < background.end) ordinary_after = @max(ordinary_after, background.end);
        }
        var count: usize = 0;
        var background_write: BackgroundWrite = .unchanged;
        const background_source = backgroundSource(&self.current_attrs);
        if (ordinary_after > col) {
            const ordinary_limit = @min(limit, ordinary_after - col);
            const after = col + @as(u16, @intCast(ordinary_limit));
            const background = row.background;
            var background_known = false;
            if (background.start <= col and after <= background.end) {
                background_known = true;
                background_write = if (background.source == background_source) .cached else .changed;
            } else if (row.ascii.start <= col and after <= row.ascii.end) {
                background_known = true;
                background_write = if (backgroundSource(&row.ascii.attrs) == background_source) .unchanged else .changed;
            }
            const attrs = self.current_attrs;
            if (background_known) {
                while (count < ordinary_limit) : (count += 1) {
                    const byte = bytes[count];
                    if (byte < 0x20 or byte > 0x7e) break;
                    cells[start + count].codepoint = byte;
                    cells[start + count].attrs = attrs;
                }
            } else {
                while (count < ordinary_limit) : (count += 1) {
                    const byte = bytes[count];
                    if (byte < 0x20 or byte > 0x7e) break;
                    const target = &cells[start + count];
                    if (background_write != .changed and backgroundSource(&target.attrs) != background_source)
                        background_write = .changed;
                    target.codepoint = byte;
                    target.attrs = attrs;
                }
            }
        } else {
            var template = blank_cell;
            template.attrs = self.current_attrs;
            while (count < limit) : (count += 1) {
                const byte = bytes[count];
                if (byte < 0x20 or byte > 0x7e) break;
                const target = &cells[start + count];
                if (target.width != 1 or target.height != 1 or target.x != 0 or target.y != 0 or target.combining_len != 0) break;
                if (background_write != .changed and backgroundSource(&target.attrs) != background_source)
                    background_write = .changed;
                target.* = template;
                target.codepoint = byte;
            }
        }
        if (count == 0) return 0;
        @call(.always_inline, Screen.finishAsciiPrefix, .{ self, physical_row, col, count, bytes[count - 1] });
        const after = col + @as(u16, @intCast(count));
        if (!geometry_known) row.ordinary.remember(col, after);
        @call(.always_inline, Screen.rememberAsciiSpan, .{ self, physical_row, col, after, matching_span, background_write });
        return count;
    }

    fn rememberAsciiSpan(self: *Screen, physical_row: u32, first: u16, after: u16, same_attrs: bool, background_write: BackgroundWrite) void {
        const metadata = self.row_metadata orelse return;
        if (background_write == .changed) metadata[physical_row].background_generation = metadata[physical_row].generation;
        if (background_write != .cached) metadata[physical_row].background.write(first, after, backgroundSource(&self.current_attrs));
        const span = &metadata[physical_row].ascii;
        if (retainSpan(&span.start, &span.end, first, after, same_attrs)) span.attrs = self.current_attrs;
    }

    // Returns true only when the newly written interval supplies the retained value.
    inline fn retainSpan(start: *u16, end: *u16, first: u16, after: u16, same: bool) bool {
        if (same and start.* < end.* and first <= end.* and after >= start.*) {
            start.* = @min(start.*, first);
            end.* = @max(end.*, after);
            return false;
        }
        const left_end = @min(end.*, first);
        const left_len = left_end -| start.*;
        const right_start = @max(start.*, after);
        const right_len = end.* -| right_start;
        const written_len = after - first;
        if (left_len >= written_len and left_len >= right_len) {
            end.* = left_end;
        } else if (right_len >= written_len) {
            start.* = right_start;
        } else {
            start.* = first;
            end.* = after;
            return true;
        }
        return false;
    }

    /// Applies one Unicode scalar and reports exact accepted semantic mutation.
    pub fn writeCodepoint(self: *Screen, codepoint: u21) bool {
        return self.writeCellDisposition(codepoint, false);
    }

    /// Writes a scalar, returning storage pressure without losing the old cell.
    pub fn writeCodepointGrowing(self: *Screen, codepoint: u21) error{ OutOfMemory, ScalarCapacity, HistoryCapacity }!bool {
        return self.writeCellDisposition(codepoint, true);
    }

    /// Repeat the complete bounded preceding glyph using the current rendition.
    ///
    /// A zero count has the protocol default of one. The result is false when
    /// no preceding graphic exists or when scalar pressure prevents the first
    /// replay; true means at least one complete repetition committed. Accepted
    /// repetition owns its ordinary wrapping, insertion, and dirty state.
    pub fn repeatPreceding(self: *Screen, count: u16) bool {
        const graphic = self.last_graphic orelse return false;
        var remaining = @max(count, 1);
        var committed = false;
        while (remaining > 0) : (remaining -= 1) {
            if (!self.writeRepeatedGraphic(graphic, false)) break;
            committed = true;
        }
        return committed;
    }

    /// Progress for a repeat command that can stop at scalar pressure.
    pub const RepeatProgress = struct {
        completed: u16 = 0,
        blocked: ?error{ OutOfMemory, ScalarCapacity, HistoryCapacity } = null,
    };

    /// Repeats until complete or storage pressure; committed repetitions stay applied.
    pub fn repeatPrecedingGrowing(self: *Screen, count: u16) RepeatProgress {
        const graphic = self.last_graphic orelse return .{};
        const total = @max(count, 1);
        var result: RepeatProgress = .{};
        while (result.completed < total) {
            const accepted = self.writeRepeatedGraphic(graphic, true) catch |failure| {
                result.blocked = failure;
                return result;
            };
            if (!accepted) return result;
            result.completed += 1;
        }
        return result;
    }

    fn writeRepeatedGraphic(self: *Screen, graphic: LastGraphic, comptime grow: bool) (if (grow) error{ OutOfMemory, ScalarCapacity, HistoryCapacity }!bool else bool) {
        if (self.cols == 0 or self.rows == 0) return false;
        const direct = @min(
            @as(usize, graphic.combining_len),
            scalar_storage.inline_scalars - 1,
        );
        var prepared: ?scalar_storage.Prepared = null;
        if (graphic.combining_len > direct) {
            var tail: [scalar_storage.maximum_tail_scalars]u32 = undefined;
            for (
                graphic.combining[direct..graphic.combining_len],
                0..,
            ) |scalar, index| tail[index] = scalar;
            const values = tail[0 .. graphic.combining_len - direct];
            prepared = if (grow)
                try self.scalars.?.prepareGrowing(values)
            else
                self.scalars.?.prepare(values) catch return false;
        }
        defer if (prepared) |*range| range.deinit();

        const placement = self.planGraphicPlacement(graphic.width, self.cursorRightBoundary()) orelse return false;
        if (grow) try self.commitGraphicPlacement(placement, true) else self.commitGraphicPlacement(placement, false);
        const right = placement.right;
        if (self.insert_mode) {
            const inserted = self.insertChars(graphic.width);
            std.debug.assert(inserted or !self.wrap_pending);
        }

        // zig-audit: acknowledge orelse_unreachable
        // reason: The owner invariant established before this lookup guarantees the value exists; absence would mean internal state corruption.
        const cells = self.cells orelse unreachable;
        const physical_row = self.rowWrapIndex(self.cursor.row).?;
        const index = @as(u32, physical_row) * @as(u32, self.cols) + self.cursor.col;
        var offset: u8 = 0;
        while (offset < graphic.width) : (offset += 1) {
            const col = self.cursor.col + offset;
            const target = cells[index + offset];
            if (target.width != 1 or target.height != 1 or
                target.x != 0 or target.y != 0)
            {
                std.debug.assert(self.clearClusterAt(
                    self.cursor.row,
                    col,
                    col != self.clusterAnchorCol(self.cursor.row, col),
                ));
            } else if (target.combining_len != 0) {
                clearAcceptedTail(
                    &self.scalars.?,
                    @intCast(index + offset),
                    target.combining_len,
                );
            }
        }
        var replay = Cell{
            .codepoint = graphic.codepoint,
            .width = graphic.width,
            .semantic_width = graphic.width == 2,
            .combining_len = graphic.combining_len,
            .attrs = self.current_attrs,
        };
        for (graphic.combining[0..direct], 0..) |scalar, scalar_index|
            replay.combining[scalar_index] = scalar;
        cells[index] = replay;
        if (prepared) |*range| {
            // zig-audit: acknowledge catch_unreachable
            // reason: The operation runs on state or storage already validated/reserved by this owner; failure would contradict the established invariant.
            range.commit(index, 0) catch unreachable;
        }
        if (graphic.width == 2) {
            cells[index + 1] = .{
                .codepoint = 0,
                .width = 2,
                .x = 1,
                .semantic_width = graphic.width == 2,
                .attrs = self.current_attrs,
            };
        }
        self.last_graphic = graphic;
        const written_col = self.cursor.col;
        const after = written_col + graphic.width;
        if (self.history_capacity != 0)
            @call(.never_inline, Screen.extendKnownRowScanEnd, .{ self, physical_row, after });
        if (after <= right) {
            self.cursor.setColByClient(after);
        } else if (self.auto_wrap) {
            self.cursor.setColByClient(right);
            self.wrap_pending = true;
        } else {
            self.cursor.setColByClient(right);
        }
        self.markRowChanged(self.cursor.row);
        self.rememberUnicodeOrigin(self.cursor.row, written_col);
        return true;
    }

    /// Progress within the text portion of a validated OSC 66 payload.
    pub const SizedTextProgress = struct {
        next_offset: usize = 0,
        changed: bool = false,
        blocked: ?error{ OutOfMemory, ScalarCapacity, HistoryCapacity } = null,
    };

    /// Applies one validated OSC 66 sized-text payload without growing storage.
    pub fn writeSizedText(self: *Screen, payload: []const u8) bool {
        return self.writeSizedTextFrom(payload, 0, false).changed;
    }

    /// Applies sized clusters from a retained payload until storage pressure.
    pub fn writeSizedTextGrowing(self: *Screen, payload: []const u8, offset: usize) SizedTextProgress {
        return self.writeSizedTextFrom(payload, offset, true);
    }

    fn writeSizedTextFrom(self: *Screen, payload: []const u8, offset: usize, comptime grow: bool) SizedTextProgress {
        const parsed = sized_text.parse(payload) orelse return .{};
        std.debug.assert(offset <= parsed.text.len);
        var result: SizedTextProgress = .{ .next_offset = offset };
        if (offset == parsed.text.len) return result;
        // Replaying the bounded cluster iterator from the beginning keeps
        // RI parity and zero-width attachment identical on every retry.
        var clusters = sized_text.Clusters.init(parsed);
        // zig-audit: acknowledge catch_unreachable
        // reason: parse() validated the entire payload using this exact iterator.
        while (clusters.next() catch unreachable) |cluster| {
            if (cluster.start < offset) continue;
            const changed = if (grow)
                self.writeSizedCluster(parsed, cluster.text(), cluster.width, true) catch |failure| {
                    result.next_offset = cluster.start;
                    result.blocked = failure;
                    return result;
                }
            else
                self.writeSizedCluster(parsed, cluster.text(), cluster.width, false);
            result.changed = changed or result.changed;
        }
        result.next_offset = parsed.text.len;
        return result;
    }

    fn writeSizedCluster(
        self: *Screen,
        parsed: sized_text.Value,
        scalars: []const u21,
        width_cells: u8,
        comptime grow: bool,
    ) (if (grow) error{ OutOfMemory, ScalarCapacity, HistoryCapacity }!bool else bool) {
        std.debug.assert(scalars.len > 0 and
            scalars.len <= scalar_storage.maximum_scalars);
        const physical_width = @as(u16, parsed.scale) * width_cells;
        const height: u16 = parsed.scale;
        const available_height = self.scrollBottom() - self.scroll_top + 1;
        if (height > available_height) return false;
        const placement = self.planGraphicPlacement(physical_width, self.rightBoundary()) orelse return false;
        const right = placement.right;
        var prepared_tail: ?scalar_storage.Prepared = null;
        if (scalars.len > 1 + @as(usize, 3)) {
            var tail: [scalar_storage.maximum_tail_scalars]u32 = undefined;
            for (scalars[4..], 0..) |cp, index| tail[index] = cp;
            const values = tail[0 .. scalars.len - 4];
            prepared_tail = if (grow)
                try self.scalars.?.prepareGrowing(values)
            else
                self.scalars.?.prepare(values) catch return false;
        }
        defer if (prepared_tail) |*prepared| prepared.deinit();
        var changed = self.wrap_pending or placement.feeds != 0 or placement.col != self.cursor.col;
        if (grow) try self.commitGraphicPlacement(placement, true) else self.commitGraphicPlacement(placement, false);
        const bottom = self.scrollBottom();
        if (self.cursor.row > bottom) {
            // The fixed region below DECSTBM cannot scroll. Fit the block
            // against the physical screen bottom instead.
            if (@as(u32, self.cursor.row) + height > self.rows) {
                self.cursor.setPositionByClient(self.rows - height, self.cursor.col);
                changed = true;
            }
        } else if (@as(u32, self.cursor.row) + height - 1 > bottom) {
            const full_width = !self.left_right_margin_mode or
                (self.left_margin == 0 and self.right_margin + 1 == self.cols);
            if (grow and self.scroll_top == 0 and self.history_capacity != 0 and full_width) {
                // Each committed row adjusts the cursor immediately. If the next
                // admission fails, retry recomputes only the remaining scroll.
                while (self.cursor.row + height - 1 > bottom) {
                    changed = (self.tryScrollUpRegionOne(self.scroll_top, bottom) catch |failure| switch (failure) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Capacity => return error.HistoryCapacity,
                    }) or changed;
                    self.cursor.setPositionByClient(self.cursor.row - 1, self.cursor.col);
                }
            } else {
                const amount = self.cursor.row + height - 1 - bottom;
                changed = self.scrollUpRegion(self.scroll_top, bottom, amount) or changed;
                self.cursor.setPositionByClient(self.cursor.row - amount, self.cursor.col);
            }
        }
        if (physical_width > 1 or height > 1)
            self.nonsemantic_clusters_possible = true;

        const cells = self.cells orelse return changed;
        const top = self.cursor.row;
        const start_col = self.cursor.col;
        if (self.insert_mode) {
            for (top..top + height) |row|
                changed = self.insertColumnsInRow(@intCast(row), physical_width) or changed;
        }
        const lead_index = self.rowStart(top) + start_col;
        const old_lead = cells[lead_index];
        const candidate_tail = if (scalars.len > scalar_storage.inline_scalars)
            scalars[scalar_storage.inline_scalars..]
        else
            &.{};
        const old_tail = acceptedTail(
            &self.scalars.?,
            lead_index,
            old_lead.combining_len,
        );
        var tail_changed = old_tail.len != candidate_tail.len;
        if (!tail_changed) {
            for (old_tail, candidate_tail) |old_scalar, candidate_scalar| {
                if (old_scalar != candidate_scalar) {
                    tail_changed = true;
                    break;
                }
            }
        }
        var row = top;
        while (row < top + height) : (row += 1) {
            var col = start_col;
            while (col < start_col + physical_width) : (col += 1) {
                const observed = cells[self.rowStart(row) + col];
                changed = self.clearClusterAt(row, col, observed.x != 0 or observed.y != 0) or changed;
            }
        }

        var cell = Cell{
            .codepoint = 0,
            .combining_len = 0,
            .width = @intCast(physical_width),
            .height = parsed.scale,
            .subscale_n = parsed.subscale_n,
            .subscale_d = parsed.subscale_d,
            .vertical_align = parsed.vertical_align,
            .horizontal_align = parsed.horizontal_align,
            .explicit_width = parsed.width != 0,
            .attrs = self.current_attrs,
        };
        row = top;
        while (row < top + height) : (row += 1) {
            cell.y = @intCast(row - top);
            var col = start_col;
            while (col < start_col + physical_width) : (col += 1) {
                cell.x = @intCast(col - start_col);
                const index = self.rowStart(row) + col;
                if (row == top and col == start_col) {
                    cell.codepoint = scalars[0];
                    cell.combining_len = @intCast(scalars.len - 1);
                    const direct = @min(scalars.len - 1, cell.combining.len);
                    for (scalars[1..][0..direct], 0..) |cp, scalar_index|
                        cell.combining[scalar_index] = cp;
                    if (prepared_tail) |*prepared| prepared.commit(
                        index,
                        cells[index].combining_len,
                        // zig-audit: acknowledge catch_unreachable
                        // reason: The operation runs on state or storage already validated/reserved by this owner; failure would contradict the established invariant.
                    ) catch unreachable else clearAcceptedTail(
                        &self.scalars.?,
                        index,
                        cells[index].combining_len,
                    );
                } else {
                    clearAcceptedTail(
                        &self.scalars.?,
                        index,
                        cells[index].combining_len,
                    );
                    cell.codepoint = 0;
                    cell.combining_len = 0;
                    @memset(&cell.combining, 0);
                }
                if (!std.meta.eql(cells[@intCast(index)], cell)) {
                    cells[@intCast(index)] = cell;
                    changed = true;
                }
            }
        }
        changed = tail_changed or changed;
        self.last_graphic = null;
        if (start_col + physical_width <= right) {
            self.cursor.setColByClient(start_col + physical_width);
        } else if (self.auto_wrap) {
            self.cursor.setColByClient(right);
            self.wrap_pending = true;
        } else {
            self.cursor.setColByClient(right);
        }
        const mutated = self.noteRowRangeChange(top, top + height - 1, changed);
        self.rememberUnicodeOrigin(top, start_col);
        return mutated;
    }

    /// Write one codepoint with Unicode occupancy, insertion, wrapping, dirty, and cursor semantics.
    fn writeCell(self: *Screen, cp: u21) void {
        if (!self.writeCellDisposition(cp, false)) return;
    }

    fn writeCellDisposition(self: *Screen, cp: u21, comptime grow: bool) (if (grow) error{ OutOfMemory, ScalarCapacity, HistoryCapacity }!bool else bool) {
        if (self.cols == 0 or self.rows == 0) return false;
        const properties = unicode.properties(cp);
        if (properties.isInvalid()) return false;
        const grapheme = if (grow)
            try self.appendGraphemeToLeadCell(cp, properties, true)
        else
            self.appendGraphemeToLeadCell(cp, properties, false);
        if (grapheme) |changed| return changed;
        if (properties.width() == 0) return false;

        const width: u8 = if (properties.width() == 2) 2 else 1;
        const placement = self.planGraphicPlacement(width, self.cursorRightBoundary()) orelse return false;
        if (grow) try self.commitGraphicPlacement(placement, true) else self.commitGraphicPlacement(placement, false);
        const right = placement.right;
        if (self.insert_mode) {
            const inserted = self.insertChars(width);
            std.debug.assert(inserted or !self.wrap_pending);
        }
        const physical_row = self.rowWrapIndex(self.cursor.row);
        const row_metadata = if (self.row_metadata) |metadata|
            if (physical_row) |physical| &metadata[physical] else null
        else
            null;
        // One-cell replacement can prove its BG source from the destination
        // already inspected below; insertion and cluster clearing stay conservative.
        var background_unchanged = false;
        if (self.cells) |cells| {
            const start = @as(u32, physical_row.?) * @as(u32, self.cols);
            var offset: u8 = 0;
            while (offset < width) : (offset += 1) {
                const col = self.cursor.col + offset;
                const target = cells[@intCast(start + @as(u32, col))];
                if (target.width != 1 or target.height != 1 or
                    target.x != 0 or target.y != 0)
                {
                    std.debug.assert(self.clearClusterAt(
                        self.cursor.row,
                        col,
                        col != self.clusterAnchorCol(self.cursor.row, col),
                    ));
                } else {
                    if (width == 1 and !self.insert_mode)
                        background_unchanged = backgroundSource(&target.attrs) == backgroundSource(&self.current_attrs);
                    if (target.combining_len != 0) clearAcceptedTail(
                        &self.scalars.?,
                        start + @as(u32, col),
                        target.combining_len,
                    );
                }
            }
            const index = start + @as(u32, self.cursor.col);
            cells[@intCast(index)] = .{
                .codepoint = cp,
                .width = width,
                .semantic_width = width == 2,
                .attrs = self.current_attrs,
            };
            if (width == 2) {
                cells[@intCast(index + 1)] = .{
                    .codepoint = 0,
                    .width = 2,
                    .x = 1,
                    .semantic_width = true,
                    .attrs = self.current_attrs,
                };
            }
        }
        self.last_graphic = .{ .codepoint = cp, .width = width };
        const written_col = self.cursor.col;
        const after = written_col + width;
        if (self.history_capacity != 0)
            @call(.never_inline, Screen.extendKnownRowScanEnd, .{ self, physical_row.?, after });
        if (after <= right) {
            self.cursor.setColByClient(after);
        } else if (self.auto_wrap) {
            self.cursor.setColByClient(right);
            self.wrap_pending = true;
        } else {
            self.cursor.setColByClient(right);
        }
        if (row_metadata) |row| {
            row.generation = self.nextRowGeneration();
            row.ascii.end = 0;
            row.ordinary.end = 0;
            if (!background_unchanged) {
                row.background_generation = row.generation;
                row.background.end = 0;
            }
        }
        self.rememberUnicodeOrigin(self.cursor.row, written_col);
        return true;
    }

    // Reconstruct the retained logical sequence only after the ordinary
    // Other/Extend/Hangul shortcuts refuse. Keep this bounded replay out
    // of the common writer's instruction footprint.
    noinline fn replayGrapheme(accepted: []const u32, next: unicode.Properties) bool {
        var state: unicode.GraphemeState = .{};
        for (accepted) |scalar| {
            // zig-audit: acknowledge discard
            // reason: Establish the preceding context before testing the next property.
            _ = state.pushProperty(unicode.properties(@intCast(scalar)).graphemeProperty());
        }
        return !state.pushProperty(next.graphemeProperty());
    }

    fn appendGraphemeToLeadCell(
        self: *Screen,
        cp: u21,
        properties: unicode.Properties,
        comptime grow: bool,
    ) (if (grow) error{ OutOfMemory, ScalarCapacity, HistoryCapacity }!?bool else ?bool) {
        const pos = (if (self.grapheme_clustering) self.unicodeContinuation() else self.previousLeadCellPos()) orelse return null;
        const cells = self.cells orelse return null;
        const start = self.rowStart(pos.row);
        const observed = &cells[start + pos.col];
        // A retained continuation whose lead is already in immutable
        // history is not an invitation to append to an unrelated live cell.
        if (observed.y > pos.row) return null;
        const anchor_row = pos.row - observed.y;
        const anchor_col = pos.col -| observed.x;
        const anchor_start = if (observed.y == 0) start else self.rowStart(anchor_row);
        const idx = anchor_start + @as(u32, anchor_col);
        const lead_cell = &cells[@intCast(idx)];
        if (lead_cell.codepoint == 0) return null;

        // A single GCB None/Other lead followed by another None/Other scalar
        // always breaks. Avoid reconstructing and replaying its grapheme state.
        if (lead_cell.combining_len == 0 and
            properties.separatesSingleOther(unicode.properties(@intCast(lead_cell.codepoint))))
            return null;

        var previous: ?unicode.Properties = null;
        const fast_join = if (properties.isGraphemeExtend() or properties.isHangulJamoContinuation()) fast: {
            // Extend and a narrow Hangul Jamo GB6-GB8 path need the preceding scalar,
            // not reconstruction of the entire retained grapheme.
            const last: u32 = if (lead_cell.combining_len == 0)
                lead_cell.codepoint
            else if (lead_cell.combining_len <= lead_cell.combining.len)
                lead_cell.combining[lead_cell.combining_len - 1]
            else tail: {
                const retained = acceptedTail(&self.scalars.?, idx, lead_cell.combining_len);
                break :tail retained[retained.len - 1];
            };
            previous = unicode.properties(@intCast(last));
            break :fast properties.extendJoinsAfter(previous.?) or properties.hangulJoinsAfter(previous.?);
        } else false;
        if (!fast_join) {
            var scalars: [scalar_storage.maximum_scalars]u32 = undefined;
            const accepted = self.copyLeadScalars(lead_cell, idx, &scalars);
            std.debug.assert(accepted.len != 0);
            if (!replayGrapheme(accepted, properties)) return null;
            if (cp == 0xfe0f or cp == 0xfe0e)
                previous = unicode.properties(@intCast(accepted[accepted.len - 1]));
        }
        if (lead_cell.combining_len + 1 >= scalar_storage.maximum_scalars) {
            if (grow) return error.ScalarCapacity;
            return false;
        }
        // VS16 and positive spacing marks only widen an unscaled cell.
        // VS15 may reduce natural width from two to one scaled columns
        // across the entire rectangle, but application-assigned width wins.
        const lead_height = lead_cell.height;
        const can_widen = !lead_cell.explicit_width and lead_height == 1 and
            lead_cell.subscale_n == 0 and lead_cell.subscale_d == 0 and
            lead_cell.vertical_align == 0 and lead_cell.horizontal_align == 0;
        const presentation_base = if (previous) |last| last.isEmojiPresentationBase() else false;
        const widens = can_widen and lead_cell.width == 1 and
            ((cp == 0xfe0f and (self.grapheme_clustering or presentation_base)) or
                (!self.grapheme_clustering and properties.isSpacingMark() and properties.width() > 0));
        const narrows = !self.grapheme_clustering and !lead_cell.explicit_width and cp == 0xfe0e and
            lead_cell.width == 2 * @as(u16, lead_height) and presentation_base;
        const widening = if (widens)
            self.planGraphicPlacementFrom(2, self.cursorRightBoundaryAt(anchor_row, anchor_col), anchor_row, anchor_col, false) orelse return false
        else
            null;

        // The placement plan accounts for every obstructing lower strip,
        // including a scroll reached only after skipping several rows.
        // Reserve history before the selector can change the old lead.
        var history: ?history_store_mod.Store.Prepared = null;
        if (grow and widening != null and widening.?.scrolls) {
            history = self.prepareScrollHistoryOne(self.scroll_top, self.scrollBottom(), true) catch |failure| switch (failure) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Capacity => return error.HistoryCapacity,
            };
        }
        defer self.discardPreparedHistory(&history);

        const combining_index = lead_cell.combining_len;
        if (combining_index < lead_cell.combining.len) {
            lead_cell.combining[combining_index] = cp;
        } else {
            var candidate: [scalar_storage.maximum_tail_scalars]u32 = undefined;
            const old = acceptedTail(
                &self.scalars.?,
                idx,
                lead_cell.combining_len,
            );
            @memcpy(candidate[0..old.len], old);
            candidate[old.len] = cp;
            if (grow) {
                self.scalars.?.setGrowing(idx, lead_cell.combining_len, candidate[0 .. old.len + 1]) catch |failure| switch (failure) {
                    // zig-audit: acknowledge panic
                    // reason: The existing lead cell and its retained scalar range must agree before appending.
                    error.InvalidRange => @panic("accepted scalar range mismatch"),
                    error.OutOfMemory => return error.OutOfMemory,
                    error.ScalarCapacity => return error.ScalarCapacity,
                };
            } else {
                self.scalars.?.set(idx, lead_cell.combining_len, candidate[0 .. old.len + 1]) catch return false;
            }
        }
        lead_cell.combining_len = combining_index + 1;
        var final_width = lead_cell.width;
        var final_pos: GraphicPosition = .{ .row = anchor_row, .col = anchor_col };
        if (widening) |placement| {
            final_pos = self.widenPresentation(anchor_row, anchor_col, placement, &history);
            final_width = 2;
        } else if (narrows) {
            self.narrowPresentation(anchor_row, anchor_col);
            final_width = lead_height;
        }
        if (self.last_graphic) |*graphic| {
            if (graphic.combining_len < graphic.combining.len) {
                graphic.combining[graphic.combining_len] = cp;
                graphic.combining_len += 1;
                graphic.width = final_width;
            }
        }
        // Combining and presentation-width edits are uncommon enough that the
        // scan hint can safely fall back to the canonical full-row calculation.
        const changed = self.noteRowRangeChange(final_pos.row, final_pos.row + lead_height - 1, true);
        self.rememberUnicodeOrigin(final_pos.row, final_pos.col);
        return changed;
    }

    fn widenPresentation(self: *Screen, row: u16, col: u16, placement: GraphicPlacement, history: *?history_store_mod.Store.Prepared) GraphicPosition {
        const cells = self.cells.?;
        const lead_index = self.rowStart(row) + col;
        var lead = cells[lead_index];
        std.debug.assert(row == self.cursor.row and lead.width == 1 and lead.height == 1);
        const relocates = placement.feeds != 0 or placement.col != col;
        if (relocates) {
            // The complete scalar sequence fits the already admitted range.
            // Clear its old coordinate before any row moves, then reinstall
            // that same bounded sequence with the released storage.
            var cluster: [scalar_storage.maximum_scalars]u32 = undefined;
            const accepted = self.cellScalarsAt(row, col, &cluster);
            clearAcceptedTail(&self.scalars.?, lead_index, lead.combining_len);
            cells[lead_index] = blank_cell;
            self.forgetRowScanEnd(row);
            self.markRowChanged(row);
            self.commitPlannedGraphicPlacement(placement, history);
            const destination = self.rowStart(self.cursor.row) + placement.col;
            // zig-audit: acknowledge discard
            // reason: Replacement ownership cleanup is mandatory even when the target was already blank.
            _ = self.clearReplacementOwnershipAt(self.cursor.row, placement.col);
            // zig-audit: acknowledge discard
            // reason: The second cell must also relinquish any previous scalar or cluster ownership.
            _ = self.clearReplacementOwnershipAt(self.cursor.row, placement.col + 1);
            if (accepted.len > scalar_storage.inline_scalars) {
                self.scalars.?.set(destination, 0, accepted[scalar_storage.inline_scalars..]) catch
                    // zig-audit: acknowledge panic
                    // reason: The exact admitted scalar range was released above; reinstalling it cannot require growth.
                    @panic("accepted presentation relocation lost capacity");
            }
        } else {
            // zig-audit: acknowledge discard
            // reason: The retained lead stays in place; clear its new continuation unconditionally.
            _ = self.clearReplacementOwnershipAt(row, col + 1);
        }
        const destination = self.rowStart(self.cursor.row) + placement.col;
        lead.width = 2;
        lead.semantic_width = true;
        cells[destination] = lead;
        cells[destination + 1] = .{
            .codepoint = 0,
            .width = 2,
            .x = 1,
            .semantic_width = true,
            .attrs = lead.attrs,
        };
        const after = placement.col + 2;
        self.wrap_pending = after > placement.right and self.auto_wrap;
        self.cursor.setColByClient(@min(after, placement.right));
        return .{ .row = self.cursor.row, .col = placement.col };
    }

    fn narrowPresentation(self: *Screen, row: u16, col: u16) void {
        const cells = self.cells orelse return;
        const lead = cells[self.rowStart(row) + col];
        const width: u16 = lead.width;
        const reduced: u16 = lead.height;
        std.debug.assert(!lead.explicit_width and width == reduced * 2);
        std.debug.assert(@as(u32, col) + width <= self.cols);
        const end_row = @min(@as(u32, self.rows), @as(u32, row) + lead.height);
        for (row..end_row) |strip| {
            const start = self.rowStart(@intCast(strip)) + col;
            for (cells[start..][0..reduced]) |*cell| {
                cell.width = @intCast(reduced);
                cell.semantic_width = false;
            }
            // The released half contains continuations only; the lead and
            // its scalar sidecar remain at the original physical coordinate.
            @memset(cells[start + reduced ..][0 .. width - reduced], blank_cell);
        }
        if (self.cursor.row == row) {
            const new_limit = col + reduced;
            const old_limit = col + width;
            if (self.wrap_pending) {
                self.wrap_pending = false;
                self.cursor.setColByClient(new_limit);
            } else if (self.cursor.col >= old_limit) {
                self.cursor.setColByClient(self.cursor.col - (width - reduced));
            } else if (self.cursor.col > new_limit) {
                self.cursor.setColByClient(new_limit);
            }
        }
    }

    fn previousLeadCellPos(self: *const Screen) ?GraphicPosition {
        const right = self.cursorRightBoundary();
        if (self.wrap_pending) return .{ .row = self.cursor.row, .col = right };
        if (!self.auto_wrap and self.cursor.col == right) {
            const cells = self.cells orelse return null;
            const current = cells[@intCast(self.rowStart(self.cursor.row) + right)];
            if (self.last_graphic) |graphic| {
                if (current.codepoint == graphic.codepoint and
                    current.width == graphic.width and current.x == 0)
                    return .{ .row = self.cursor.row, .col = right };
            }
        }

        if (self.cursor.col == 0) return null;
        return .{ .row = self.cursor.row, .col = self.cursor.col - 1 };
    }

    // -------------------------------------------------------------------------
    // Rendition
    // -------------------------------------------------------------------------

    /// Applies one indexed foreground/background rendition with canonical SGR clamping.
    pub inline fn applyIndexedColor(self: *Screen, value: i32, foreground: bool) bool {
        const color = if (foreground) &self.current_attrs.fg else &self.current_attrs.bg;
        const before = color.*;
        color.* = .indexed(clampByte(value));
        return !std.meta.eql(before, color.*);
    }

    /// Replace the pen after a validated rendition or savepoint restore.
    pub fn setCurrentAttrs(self: *Screen, attrs: CellAttrs) void {
        self.current_attrs = attrs;
        if (attrs.blink) self.blink_presence.possible = true;
    }

    /// Apply SGR parameters to the retained attributes used by subsequent writes.
    pub fn applySgr(self: *Screen, operands: SgrOperands) bool {
        const before = self.current_attrs;
        Sgr(CellAttrs).apply(&self.current_attrs, operands);
        if (self.current_attrs.blink) self.blink_presence.possible = true;
        return !std.meta.eql(before, self.current_attrs);
    }

    /// Exact live-grid ink presence, independent of observers and clocks.
    /// Ordinary writes cannot invalidate a proof that neither their pen nor
    /// any retained live cell has blink. Concealed/empty blinking cells keep
    /// the conservative proof open because later edits can expose ink.
    pub fn hasBlinkingInk(self: *Screen) bool {
        const proof = &self.blink_presence;
        if (!proof.possible) return false;
        if (proof.generation == self.next_row_generation) return proof.present;
        proof.present = false;
        proof.possible = self.current_attrs.blink;
        if (self.cells) |cells| for (cells) |*cell| {
            if (!cell.attrs.blink) continue;
            proof.possible = true;
            if (!cell.attrs.invisible and cell.x == 0 and
                (cell.codepoint != 0 and cell.codepoint != ' ' and cell.codepoint != 0x10eeee or
                    cell.combining_len != 0 or
                    (cell.codepoint != 0 and (cell.attrs.underline or cell.attrs.strikethrough)) or
                    (cell.y == 0 and cell.attrs.enclosure != .none)))
            {
                proof.present = true;
                break;
            }
        };
        proof.generation = self.next_row_generation;
        return proof.present;
    }

    // One bounded set of field assignments for a region, plus relative
    // script-bit enables when no reset superseded them.
    // Decode once, without retaining another rendition state or reparsing
    // color groups for each cell. Protection and hyperlink are not SGR fields.
    const SgrPatch = struct {
        const fields = std.meta.fieldNames(CellAttrs);

        comptime {
            if (fields.len > 32) @compileError("SGR patch field mask exceeds u32");
        }

        values: CellAttrs = initial_cell_attrs,
        written: u32 = 0,
        // Script selectors set independent bits. An explicit reset makes
        // their subsequent composition absolute rather than relative.
        baseline_relative: bool = true,

        fn fieldBit(comptime name: []const u8) u32 {
            inline for (fields, 0..) |field, index| {
                if (comptime std.mem.eql(u8, name, field))
                    return @as(u32, 1) << @as(u5, @intCast(index));
            }
            @compileError("unknown SGR field");
        }

        inline fn set(self: *SgrPatch, comptime name: []const u8, value: @FieldType(CellAttrs, name)) void {
            @field(self.values, name) = value;
            self.written |= comptime fieldBit(name);
            if (comptime std.mem.eql(u8, name, "baseline")) self.baseline_relative = false;
        }

        fn addBaseline(self: *SgrPatch, flags: ScreenBaseline) void {
            self.values.baseline = self.values.baseline.merge(flags);
            self.written |= comptime fieldBit("baseline");
        }

        fn apply(self: *const SgrPatch, target: *CellAttrs) bool {
            var changed = false;
            inline for (fields) |field| {
                if (comptime isRenditionField(field)) {
                    if (self.written & (comptime fieldBit(field)) != 0) {
                        const existing = &@field(target.*, field);
                        const value = if (comptime std.mem.eql(u8, field, "baseline"))
                            if (self.baseline_relative) existing.*.merge(self.values.baseline) else self.values.baseline
                        else
                            @field(self.values, field);
                        if (!std.meta.eql(existing.*, value)) {
                            existing.* = value;
                            changed = true;
                        }
                    }
                }
            }
            return changed;
        }
    };

    fn isRenditionField(comptime name: []const u8) bool {
        return !std.mem.eql(u8, name, "protected") and !std.mem.eql(u8, name, "link_id");
    }

    // Compile one decoder for the two exact mutation targets. Ordinary SGR
    // writes current_attrs directly; DECCARA records bounded field assignments.
    fn Sgr(comptime Target: type) type {
        comptime {
            if (Target != CellAttrs and Target != SgrPatch)
                @compileError("invalid SGR rendition target");
        }
        return struct {
            inline fn setRenditionField(target: *Target, comptime name: []const u8, value: @FieldType(CellAttrs, name)) void {
                comptime {
                    if (!isRenditionField(name)) @compileError("SGR cannot mutate non-rendition identity");
                }
                if (Target == CellAttrs) {
                    @field(target.*, name) = value;
                } else {
                    target.set(name, value);
                }
            }

            fn apply(target: *Target, operands: SgrOperands) void {
                const params = operands.values;
                if (params.len == 0) {
                    resetRendition(target);
                    return;
                }

                std.debug.assert(params.len <= SgrOperands.capacity);
                const param_len: u8 = @intCast(params.len);
                var idx: u8 = 0;
                while (idx < param_len) : (idx += 1) {
                    const param = params[idxOf(idx)];
                    switch (param) {
                        1 => {
                            if (operands.colonAfter(idx) and idx + 1 < param_len and params[idxOf(idx + 1)] == 2) {
                                setRenditionField(target, "shadow", true);
                            } else {
                                // Retain the existing local first-selector
                                // interpretation of other colon groups.
                                applyBasicSgr(target, param);
                            }
                        },
                        4 => applyUnderlineStyle(target, operands, &idx),
                        38 => applyExtendedColor(target, operands, &idx, "fg"),
                        48 => applyExtendedColor(target, operands, &idx, "bg"),
                        58 => applyExtendedColor(target, operands, &idx, "underline_color"),
                        else => applyBasicSgr(target, param),
                    }
                    // The remaining colon subparameters belong to this
                    // selector, even if it used only its first value or
                    // is unsupported. Only semicolons start a new SGR.
                    while (idx + 1 < param_len and operands.colonAfter(idx)) idx += 1;
                }
            }

            // SGR owns neither character protection nor OSC 8 link identity.
            fn resetRendition(target: *Target) void {
                if (Target == CellAttrs) {
                    const protection = target.protected;
                    const link_id = target.link_id;
                    target.* = initial_cell_attrs;
                    target.protected = protection;
                    target.link_id = link_id;
                } else {
                    inline for (SgrPatch.fields) |field| {
                        if (comptime isRenditionField(field))
                            setRenditionField(target, field, @field(initial_cell_attrs, field));
                    }
                }
            }

            fn applyBasicSgr(target: *Target, param: i32) void {
                switch (param) {
                    0 => resetRendition(target),
                    1 => setRenditionField(target, "bold", true),
                    2 => setRenditionField(target, "dim", true),
                    3 => setRenditionField(target, "italic", true),
                    5 => setRenditionField(target, "blink", true),
                    7 => setRenditionField(target, "reverse", true),
                    8 => setRenditionField(target, "invisible", true),
                    9 => setRenditionField(target, "strikethrough", true),
                    10...19 => setRenditionField(target, "font", @intCast(param - 10)),
                    21 => setUnderline(target, .double),
                    22 => {
                        setRenditionField(target, "bold", false);
                        setRenditionField(target, "dim", false);
                        setRenditionField(target, "shadow", false);
                    },
                    221 => setRenditionField(target, "bold", false),
                    222 => setRenditionField(target, "dim", false),
                    23 => setRenditionField(target, "italic", false),
                    24 => clearUnderline(target),
                    25 => {
                        setRenditionField(target, "blink", false);
                        setRenditionField(target, "blink_fast", false);
                    },
                    27 => setRenditionField(target, "reverse", false),
                    28 => setRenditionField(target, "invisible", false),
                    29 => setRenditionField(target, "strikethrough", false),
                    30...37 => setRenditionField(target, "fg", screenAnsi16Color(@intCast(param - 30))),
                    39 => setRenditionField(target, "fg", initial_cell_attrs.fg),
                    40...47 => setRenditionField(target, "bg", screenAnsi16Color(@intCast(param - 40))),
                    49 => setRenditionField(target, "bg", initial_cell_attrs.bg),
                    51 => setRenditionField(target, "enclosure", .framed),
                    52 => setRenditionField(target, "enclosure", .encircled),
                    54 => setRenditionField(target, "enclosure", .none),
                    59 => setRenditionField(target, "underline_color", default_cell_underline_color),
                    73, 74 => {
                        const flags: ScreenBaseline = if (param == 73) .raised else .lowered;
                        if (Target == CellAttrs) target.baseline = target.baseline.merge(flags) else target.addBaseline(flags);
                    },
                    75 => setRenditionField(target, "baseline", .normal),
                    90...97 => setRenditionField(target, "fg", screenAnsi16Color(@intCast((param - 90) + 8))),
                    100...107 => setRenditionField(target, "bg", screenAnsi16Color(@intCast((param - 100) + 8))),
                    else => {},
                }
            }

            fn applyUnderlineStyle(target: *Target, operands: SgrOperands, idx: *u8) void {
                const params = operands.values;
                const next = idx.* + 1;
                if (next < params.len and operands.colonAfter(idx.*)) {
                    switch (params[idxOf(next)]) {
                        0 => clearUnderline(target),
                        1 => setUnderline(target, .straight),
                        2 => setUnderline(target, .double),
                        3 => setUnderline(target, .curly),
                        4 => setUnderline(target, .dotted),
                        5 => setUnderline(target, .dashed),
                        else => {},
                    }
                    idx.* += 1;
                    return;
                }
                setUnderline(target, .straight);
            }

            fn setUnderline(target: *Target, underline_style: UnderlineStyle) void {
                setRenditionField(target, "underline", true);
                setRenditionField(target, "underline_style", underline_style);
            }

            fn clearUnderline(target: *Target) void {
                setRenditionField(target, "underline", false);
                setRenditionField(target, "underline_style", .straight);
            }

            fn applyExtendedColor(
                target: *Target,
                operands: SgrOperands,
                idx: *u8,
                comptime field: []const u8,
            ) void {
                const sgr_color = decodeExtendedColor(operands, idx) orelse return;
                setRenditionField(target, field, sgr_color);
            }
        };
    }

    // -------------------------------------------------------------------------
    // Tabs, scrolling, margins, and history restoration
    // -------------------------------------------------------------------------

    /// Move forward through at most `count` tab stops, clamping at the last column.
    fn horizontalTabForward(self: *Screen, count: u16) void {
        if (self.cols == 0) return;
        const line_cols = self.lineColumnCount(self.cursor.row);
        var remaining = count;
        while (remaining > 0) : (remaining -= 1) {
            if (self.cursor.col >= line_cols - 1) break;
            var col = self.cursor.col + 1;
            while (col < line_cols and !self.tabStopAt(col)) : (col += 1) {}
            self.cursor.setColByClient(if (col < line_cols) col else line_cols - 1);
        }
    }

    /// Move backward through at most `count` tab stops, clamping at column zero.
    fn horizontalTabBack(self: *Screen, count: u16) void {
        var remaining = count;
        while (remaining > 0) : (remaining -= 1) {
            if (self.cursor.col == 0) break;
            var col = self.cursor.col - 1;
            while (col > 0 and !self.tabStopAt(col)) : (col -= 1) {}
            self.cursor.setColByClient(if (self.tabStopAt(col)) col else 0);
        }
    }

    /// Advance within the scroll region, scrolling it upward at its bottom edge.
    /// Applies one terminal line feed within the active vertical margins.
    pub fn lineFeed(self: *Screen) void {
        if (self.rows == 0) return;
        const bottom = self.scrollBottom();
        if (self.cursor.row < bottom) {
            self.setCursorRowClamped(self.cursor.row + 1);
            return;
        }
        if (self.cursor.row == bottom) {
            // A valid scroll over already-blank/equivalent rows may have no
            // retained mutation. The boolean reports mutation, not validity.
            const retained_mutation = self.scrollUpRegion(self.scroll_top, bottom, 1);
            if (!retained_mutation) return;
            return;
        }
        if (self.cursor.row < self.rows - 1) self.setCursorRowClamped(self.cursor.row + 1);
    }

    /// Move upward, scrolling the active region downward at its top edge.
    pub fn reverseIndex(self: *Screen) bool {
        const changed = self.cancelPendingWrap();
        if (self.rows == 0) return changed;
        if (self.cursor.row == self.scroll_top) {
            return self.scrollDownRegion(self.scroll_top, self.scrollBottom(), 1) or changed;
        }
        const row = self.cursor.row;
        self.setCursorRowClamped(row -| 1);
        return self.cursor.row != row or changed;
    }

    /// Selects the DECFI or DECBI movement, including a shift at the row edge.
    pub const HorizontalIndex = enum { forward, backward };
    /// Reports exactly which columns the owning Screen shifted, if any.
    pub const HorizontalIndexResult = struct {
        changed: bool = false,
        shift: ?struct { left: u16, right: u16 } = null,
    };

    /// Applies horizontal index once, returning the actual row-shift region.
    /// A cursor beyond DECSLRM uses the physical row edge, not the margin.
    pub fn indexHorizontal(self: *Screen, direction: HorizontalIndex) HorizontalIndexResult {
        var changed = self.cancelPendingWrap();
        if (self.rows == 0 or self.cols == 0) return .{ .changed = changed };
        const inside = self.cursorWithinHorizontalMargins();
        const left = if (inside and self.left_right_margin_mode) self.left_margin else 0;
        const right = if (inside and self.left_right_margin_mode) self.right_margin else self.cols - 1;
        const moves = switch (direction) {
            .forward => self.cursor.col < right,
            .backward => self.cursor.col > left,
        };
        if (moves) {
            self.cursor.setColByClient(if (direction == .forward) self.cursor.col + 1 else self.cursor.col - 1);
            return .{ .changed = true };
        }
        const at_edge = switch (direction) {
            .forward => self.cursor.col == right,
            .backward => self.cursor.col == left,
        };
        if (!at_edge) return .{ .changed = changed };
        changed = (if (direction == .forward)
            self.shiftColumnsLeftInBounds(1, left, right)
        else
            self.shiftColumnsRightInBounds(1, left, right)) or changed;
        return .{ .changed = changed, .shift = .{ .left = left, .right = right } };
    }

    fn scrollUp(self: *Screen) void {
        self.scrollUpPrepared(null);
    }

    fn scrollUpPrepared(self: *Screen, prepared: ?*history_store_mod.Store.Prepared) void {
        const cells = self.cells orelse return;
        if (self.rows == 0 or self.cols == 0) return;
        const history_dropped = if (prepared) |row| row.dropsOldest() else false;
        // The outgoing physical row becomes the cleared bottom row after rotation.
        const recycled = if (self.row_metadata) |metadata| &metadata[self.row_origin] else null;
        const clear_cols = self.rowScanEnd(0);
        const background_unchanged = if (recycled) |row| row.background.covers(0, clear_cols, 0) else false;
        if (prepared) |row| self.commitClearedHistoryRow(0, row) else self.storeHistoryRow(0) catch self.recordHistoryLoss();
        self.row_origin = (self.row_origin + 1) % self.rows;
        const bottom_start = self.rowStart(self.rows - 1);
        self.clearScalarCells(bottom_start, clear_cols);
        @memset(cells[@intCast(bottom_start)..@intCast(bottom_start + clear_cols)], blank_cell);
        self.setRowWrapped(self.rows - 1, false);
        self.resetLineGeometry(self.rows - 1);
        if (self.history_capacity != 0)
            self.establishEmptyRowScanEnd(self.rows - 1);
        if (recycled) |row| {
            row.generation = self.nextRowGeneration();
            if (!background_unchanged) {
                row.background_generation = row.generation;
                if (clear_cols != 0) row.background.writeUncovered(0, clear_cols, 0);
            }
            row.ascii = .{ .end = clear_cols, .erased = true };
            row.ordinary = .{ .end = clear_cols };
        }
        if (history_dropped and self.nonsemantic_clusters_possible) self.clearEvictedLiveFragments();
    }

    // Once the oldest retained row drops the lead, its live continuation no
    // longer has text to project. Retire it and advance the affected row IDs.
    fn clearEvictedLiveFragments(self: *Screen) void {
        const cells = self.cells orelse return;
        const history = self.historyCount();
        // Only rows whose distance from the retained frontier could exceed
        // an admitted cell's maximum y can contain an evicted lead.
        const maximum_y = @as(u32, sized_text.maximum_scale) - 1;
        if (history >= maximum_y) return;
        const limit: u16 = @intCast(@min(self.rows, maximum_y - history));
        var row: u16 = 0;
        while (row < limit) : (row += 1) {
            var col: u16 = 0;
            while (col < self.cols) : (col += 1) {
                const cell = cells[self.rowStart(row) + col];
                if (cell.y > @as(u32, history) + row) {
                    // zig-audit: acknowledge discard
                    // reason: Cluster cleanup advances row identity when it changes the grid.
                    _ = self.clearClusterAt(row, col, false);
                }
            }
        }
    }

    /// Returns the effective lower vertical margin.
    pub fn scrollBottom(self: *const Screen) u16 {
        return if (self.rows == 0) 0 else @min(self.scroll_bottom, self.rows - 1);
    }

    /// Set zero-based vertical margins after clamping them to the grid.
    ///
    /// An unordered result changes nothing. A valid command homes the cursor,
    /// cancels pending wrap, and reports whether any retained state changed.
    pub fn setScrollRegion(self: *Screen, top: u16, bottom: ?u16) bool {
        if (self.rows == 0) {
            const changed = self.scroll_top != 0 or self.scroll_bottom != 0 or
                self.cursor.row != 0 or self.cursor.col != 0 or self.wrap_pending;
            self.scroll_top = 0;
            self.scroll_bottom = 0;
            self.cursor.setPositionByClient(0, 0);
            self.wrap_pending = false;
            return changed;
        }

        const new_top = @min(top, self.rows - 1);
        const new_bottom = if (bottom) |value| @min(value, self.rows - 1) else self.rows - 1;
        if (new_top >= new_bottom) return false;

        const home_row = if (self.origin_mode) new_top else 0;
        const home_col = self.lineHomeCol();
        const changed = self.scroll_top != new_top or self.scroll_bottom != new_bottom or
            self.cursor.row != home_row or self.cursor.col != home_col or self.wrap_pending;
        self.scroll_top = new_top;
        self.scroll_bottom = new_bottom;
        self.cursor.setPositionByClient(home_row, home_col);
        self.wrap_pending = false;
        return changed;
    }

    /// Enable horizontal margins, or disable them and restore full-width defaults.
    ///
    /// Every enable clears physical-row geometry, including repeated sets after
    /// a screen-bank switch. The result reports every resulting state mutation.
    /// Selects DEC left/right margin mode and restores full-width margins.
    pub fn setLeftRightMarginMode(self: *Screen, enabled: bool) bool {
        var changed = self.left_right_margin_mode != enabled;
        self.left_right_margin_mode = enabled;
        if (enabled) {
            var row: u16 = 0;
            while (row < self.rows) : (row += 1) {
                if (self.lineGeometry(row) == .single_width) continue;
                self.resetLineGeometry(row);
                changed = true;
            }
        }
        if (!enabled) {
            changed = changed or self.left_margin != 0 or self.right_margin != self.cols -| 1;
            self.left_margin = 0;
            self.right_margin = self.cols -| 1;
        }
        return changed;
    }

    /// Set zero-based horizontal margins while left-right margin mode is active.
    ///
    /// Disabled, undersized, or unordered input changes nothing. A valid command
    /// homes the cursor, cancels pending wrap, and reports exact retained mutation.
    pub fn setLeftRightMargins(self: *Screen, left: u16, right: ?u16) bool {
        if (!self.left_right_margin_mode or self.cols < 2) return false;
        if (left >= self.cols - 1) return false;
        if (right) |value| if (left >= value) return false;
        const new_left = @min(left, self.cols - 2);
        const new_right = if (right) |value| @min(value, self.cols - 1) else self.cols - 1;
        if (new_left >= new_right) return false;
        const home_row = if (self.origin_mode) self.scroll_top else 0;
        const home_col = if (self.origin_mode) new_left else 0;
        const changed = self.left_margin != new_left or self.right_margin != new_right or
            self.cursor.row != home_row or self.cursor.col != home_col or self.wrap_pending;
        self.left_margin = new_left;
        self.right_margin = new_right;
        self.wrap_pending = false;
        self.cursor.setPositionByClient(home_row, home_col);
        return changed;
    }

    /// Selects one row-edit direction without transferring admission policy.
    pub const LineEdit = enum { insert, delete };
    /// Separates cursor/margin admission from exact retained-state mutation.
    pub const LineEditResult = struct {
        /// Whether the cursor was inside both active margins.
        admitted: bool = false,
        /// Exact cell, cursor, or pending-wrap mutation, independent of admission.
        changed: bool = false,
    };

    /// Admit CSI IL/DL once, perform its ordered row edit, and report both
    /// admission and mutation. Callers must not derive admission from change:
    /// clearing pending wrap can change state while the row edit is rejected.
    pub fn editLines(self: *Screen, kind: LineEdit, count: u16) LineEditResult {
        const changed = self.cancelPendingWrap();
        const bottom = self.scrollBottom();
        if (self.cursor.row < self.scroll_top or self.cursor.row > bottom or
            !self.cursorWithinHorizontalMargins()) return .{ .changed = changed };
        const scrolled = switch (kind) {
            .insert => self.scrollDownRegion(self.cursor.row, bottom, @max(count, 1)),
            .delete => self.scrollUpRegion(self.cursor.row, bottom, @max(count, 1)),
        };
        const previous_col = self.cursor.col;
        self.cursor.setColByClient(if (self.left_right_margin_mode) self.left_margin else 0);
        return .{ .admitted = true, .changed = scrolled or changed or self.cursor.col != previous_col };
    }

    fn cursorWithinHorizontalMargins(self: *const Screen) bool {
        if (!self.left_right_margin_mode) return true;
        return self.cursor.col >= self.left_margin and self.cursor.col <= self.right_margin;
    }

    /// Scroll an ordered region upward by at most its bounded row count.
    /// Returns exact cell, row, history, damage, or pending-wrap mutation.
    pub fn scrollUpRegion(self: *Screen, top: u16, bottom: u16, count: u16) bool {
        // History-crossing multicell clusters need the same admitted row
        // transition as input retries; ordinary bulk scrolling stays direct.
        const full_width = !self.left_right_margin_mode or (self.left_margin == 0 and self.right_margin + 1 == self.cols);
        if (count != 0 and self.rows != 0 and top == 0 and bottom >= self.rows - 1 and full_width and
            self.history_capacity != 0 and self.nonsemantic_clusters_possible)
        {
            var remaining = @min(count, self.rows);
            var changed = false;
            while (remaining != 0) : (remaining -= 1) {
                const row_changed = self.tryScrollUpRegionOne(top, bottom) catch {
                    // This non-fallible API retains its existing best-effort
                    // history-loss policy when admission is unavailable.
                    return self.scrollUpRegionPrepared(top, bottom, remaining, null) or changed;
                };
                changed = row_changed or changed;
            }
            return changed;
        }
        return self.scrollUpRegionPrepared(top, bottom, count, null);
    }

    fn prepareScrollHistoryOne(self: *Screen, top: u16, bottom: u16, changes_cursor_row: bool) error{ OutOfMemory, Capacity }!?history_store_mod.Store.Prepared {
        if (self.rows == 0 or self.cols == 0 or top >= self.rows or top > bottom) return null;
        const bounded_bottom = @min(bottom, self.rows - 1);
        const full_screen = top == 0 and bounded_bottom == self.rows - 1;
        const full_width = !self.left_right_margin_mode or (self.left_margin == 0 and self.right_margin + 1 == self.cols);
        if (self.history_capacity == 0 or top != 0 or (!full_screen and !full_width)) return null;
        // With no multicell clusters, scrolling cannot alter the outgoing row.
        // A one-row region is different: LF/wrap may change that row's flags.
        const may_change = self.nonsemantic_clusters_possible or (changes_cursor_row and self.cursor.row == 0);
        const source = self.historyRowSource(0, may_change);
        const store = &self.history_store.?;
        return (if (may_change) store.preparePushForClear(source) else store.preparePush(source)) catch |failure| switch (failure) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Capacity => return error.Capacity,
            // zig-audit: acknowledge panic
            // reason: A live full row and its scalar sidecar are canonical internal owners.
            error.InvalidSource => @panic("visible history source invalid"),
        };
    }

    fn discardPreparedHistory(self: *Screen, prepared: *?history_store_mod.Store.Prepared) void {
        if (prepared.*) |*row| self.history_store.?.discardPrepared(row);
        prepared.* = null;
    }

    const GraphicPlacement = struct {
        col: u16,
        right: u16,
        feeds: u16,
        scrolls: bool = false,
    };

    // Plan the complete incoming span before changing cursor, rows or
    // history. A lower continuation is protected even without DECAWM.
    // Until the bottom margin is reached the grid is immutable. One
    // bottom-margin scroll exposes an empty span, so at most one history
    // reservation is required for horizontal placement.
    fn planGraphicPlacement(self: *const Screen, width: u16, initial_right: u16) ?GraphicPlacement {
        return self.planGraphicPlacementFrom(width, initial_right, self.cursor.row, self.cursor.col, self.wrap_pending);
    }

    fn planGraphicPlacementFrom(self: *const Screen, width: u16, initial_right: u16, start_row: u16, start_col: u16, wrap_pending: bool) ?GraphicPlacement {
        const left = self.leftBoundary();
        if (@as(u32, left) + width > @as(u32, initial_right) + 1) return null;
        const bottom = self.scrollBottom();
        const wrap_right = if (self.left_right_margin_mode) self.right_margin else self.cols - 1;
        var row = start_row;
        var col = start_col;
        var right = initial_right;
        var feeds: u16 = 0;
        var pending = wrap_pending and self.auto_wrap and col == right;
        while (true) {
            const fits = @as(u32, left) + width <= @as(u32, right) + 1;
            if (fits and !pending) {
                if (@as(u32, col) + width > @as(u32, right) + 1 and !self.auto_wrap)
                    col = right - (width - 1);
                if (self.freeGraphicSpan(row, col, right, width)) |destination|
                    return .{ .col = destination, .right = right, .feeds = feeds };
            }
            if (row == bottom) {
                // The scroll clears the active bottom span. Full-width
                // scrolling also resets that row's DEC line geometry.
                const full_width = left == 0 and wrap_right + 1 == self.cols;
                const next_right = if (full_width or (self.scroll_top == 0 and bottom == self.rows - 1))
                    wrap_right
                else
                    @min(wrap_right, self.lineRightBoundary(row));
                if (@as(u32, left) + width > @as(u32, next_right) + 1) return null;
                return .{ .col = left, .right = next_right, .feeds = feeds + 1, .scrolls = true };
            }
            if (row == self.rows - 1) {
                // No further line feed can move the cursor below DECSTBM.
                // The author's last-line fallback makes space at the edge.
                if (!fits) return null;
                return .{ .col = right - (width - 1), .right = right, .feeds = feeds };
            }
            row += 1;
            feeds += 1;
            col = left;
            right = @min(wrap_right, self.lineRightBoundary(row));
            pending = false;
        }
    }

    fn freeGraphicSpan(self: *const Screen, row: u16, start: u16, right: u16, width: u16) ?u16 {
        var candidate = @as(u32, start);
        const after = @as(u32, right) + 1;
        if (candidate + width > after) return null;
        if (!self.nonsemantic_clusters_possible) return start;
        const cells = self.cells orelse return start;
        const base = self.rowStart(row);
        while (candidate + width <= after) {
            var next = candidate;
            for (candidate..candidate + width) |col| {
                const observed = cells[base + col];
                if (observed.y == 0) continue;
                next = @intCast(col -| observed.x + observed.width);
                std.debug.assert(next > col);
                break;
            }
            if (next == candidate) return @intCast(candidate);
            candidate = next;
        }
        return null;
    }

    inline fn commitGraphicPlacement(self: *Screen, placement: GraphicPlacement, comptime grow: bool) (if (grow) error{ OutOfMemory, HistoryCapacity }!void else void) {
        if (grow and placement.scrolls) return self.commitGraphicScrollPlacement(placement);
        self.commitPlannedGraphicPlacement(placement, null);
    }

    // Ordinary placement has no reservation to construct or discard.
    noinline fn commitGraphicScrollPlacement(self: *Screen, placement: GraphicPlacement) error{ OutOfMemory, HistoryCapacity }!void {
        var history = self.prepareScrollHistoryOne(self.scroll_top, self.scrollBottom(), true) catch |failure| switch (failure) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Capacity => return error.HistoryCapacity,
        };
        defer self.discardPreparedHistory(&history);
        self.commitPlannedGraphicPlacement(placement, &history);
    }

    fn commitPlannedGraphicPlacement(self: *Screen, placement: GraphicPlacement, history: ?*?history_store_mod.Store.Prepared) void {
        self.wrap_pending = false;
        for (0..placement.feeds) |_| {
            self.setRowWrapped(self.cursor.row, true);
            self.lineFeedWithHistory(history);
            self.cursor.setColByClient(self.leftBoundary());
        }
        self.cursor.setColByClient(placement.col);
    }

    fn lineFeedWithHistory(self: *Screen, history: ?*?history_store_mod.Store.Prepared) void {
        if (history) |prepared| {
            if (prepared.*) |*row| {
                if (self.cursor.row == self.scrollBottom()) {
                    // zig-audit: acknowledge discard
                    // reason: The caller observes the completed graphic write, not the scroll witness.
                    _ = self.scrollUpRegionPrepared(self.scroll_top, self.scrollBottom(), 1, row);
                    prepared.* = null;
                    return;
                }
            }
        }
        self.lineFeed();
    }

    /// Prepares history before any part of a single-row scroll can mutate.
    pub fn tryScrollUpRegionOne(self: *Screen, top: u16, bottom: u16) error{ OutOfMemory, Capacity }!bool {
        var prepared = try self.prepareScrollHistoryOne(top, bottom, false);
        defer self.discardPreparedHistory(&prepared);
        return self.scrollUpRegionPrepared(top, bottom, 1, if (prepared) |*row| row else null);
    }

    /// One synchronously staged line feed. The screen must not mutate until
    /// commit or discard, including through another history operation.
    pub const PreparedLineFeed = struct {
        history: ?history_store_mod.Store.Prepared = null,
        scrolls: bool,
        top: u16,
        bottom: u16,
    };

    /// Reserves outgoing history before cursor, wrap, cluster or row mutation.
    pub fn prepareLineFeed(self: *Screen) error{ OutOfMemory, Capacity }!PreparedLineFeed {
        const bottom = self.scrollBottom();
        const scrolls = self.rows != 0 and self.cursor.row == bottom;
        return .{
            .history = if (scrolls) try self.prepareScrollHistoryOne(self.scroll_top, bottom, true) else null,
            .scrolls = scrolls,
            .top = self.scroll_top,
            .bottom = bottom,
        };
    }

    /// Discards an uncommitted line-feed reservation without changing the grid.
    pub fn discardLineFeed(self: *Screen, prepared: *PreparedLineFeed) void {
        self.discardPreparedHistory(&prepared.history);
    }

    /// Commits an immediately prepared LF or NEL without allocating history.
    pub fn commitLineFeed(self: *Screen, prepared: *PreparedLineFeed, next_line: bool) void {
        self.breakUnicodeStream();
        self.wrap_pending = false;
        self.setRowWrapped(self.cursor.row, false);
        if (next_line) self.cursor.setColByClient(0);
        if (prepared.scrolls) {
            // zig-audit: acknowledge discard
            // reason: Line-feed semantics do not depend on the mutation witness.
            _ = self.scrollUpRegionPrepared(prepared.top, prepared.bottom, 1, if (prepared.history) |*row| row else null);
        } else self.lineFeed();
        self.discardLineFeed(prepared);
    }

    fn scrollUpRegionPrepared(self: *Screen, top: u16, bottom: u16, count: u16, prepared: ?*history_store_mod.Store.Prepared) bool {
        var changed = self.cancelPendingWrap();
        if (self.rows == 0 or self.cols == 0 or top >= self.rows or top > bottom) return changed;
        const bounded_bottom = @min(bottom, self.rows - 1);
        const region_len: u16 = bounded_bottom - top + 1;
        const amount = @min(count, region_len);
        if (amount == 0) return changed;
        const full_width = !self.left_right_margin_mode or
            (self.left_margin == 0 and self.right_margin + 1 == self.cols);
        // An admitted full-screen row move retains the cluster's lead in
        // history and leaves its remaining rows live. Other moves still clear
        // clusters where they can be split by a boundary.
        const retain_fragments = prepared != null and top == 0 and bounded_bottom == self.rows - 1 and full_width;
        if (!retain_fragments) {
            changed = self.clearNonSemanticClustersIntersecting(
                top,
                top + amount,
                0,
                self.cols,
                full_width,
            ) or changed;
            // A full-screen upward move has no cells below the bottom edge:
            // a block wholly inside the moved rows remains intact.
            if (bounded_bottom + 1 < self.rows and full_width)
                changed = self.clearClustersCrossingRow(bounded_bottom + 1) or changed;
        }

        if (top == 0 and bounded_bottom == self.rows - 1) {
            var remaining = amount;
            while (remaining > 0) : (remaining -= 1) {
                self.scrollUpPrepared(prepared);
                std.debug.assert(prepared == null or remaining == 1);
            }
            // scrollUp refreshes every recycled physical row, including across
            // multiple partial operations between independent observations.
            return true;
        }

        const left = if (self.left_right_margin_mode) self.left_margin else 0;
        const right = if (self.left_right_margin_mode) self.right_margin else self.cols -| 1;

        // Terminal-native inline UIs keep a fixed composer below a scrolling
        // top region. Rows leaving a full-width region anchored at screen row
        // zero belong to primary scrollback even when the lower margin stops
        // above the physical screen bottom.
        if (top == 0 and left == 0 and right + 1 == self.cols and self.history_capacity != 0) {
            var history_row: u16 = 0;
            while (history_row < amount) : (history_row += 1) {
                if (prepared) |row| {
                    std.debug.assert(amount == 1 and history_row == 0);
                    self.commitClearedHistoryRow(history_row, row);
                } else self.storeHistoryRow(history_row) catch self.recordHistoryLoss();
            }
            changed = true;
        }

        if (left != 0 or right + 1 != self.cols) {
            changed = self.clearClustersIntersecting(top, bounded_bottom + 1, left, right + 1) or changed;
        }

        var dst = top;
        while (dst + amount <= bounded_bottom) : (dst += 1) {
            changed = self.moveRowRange(dst, dst + amount, left, right + 1) or changed;
        }

        var clear_row = bounded_bottom - (amount - 1);
        while (clear_row <= bounded_bottom) : (clear_row += 1) {
            changed = self.clearStructuralRowRange(clear_row, left, right + 1) or changed;
        }
        return self.noteAllRowsChange(changed);
    }

    /// Scroll an ordered region downward by at most its bounded row count.
    /// Returns exact cell, row, damage, or pending-wrap mutation.
    pub fn scrollDownRegion(self: *Screen, top: u16, bottom: u16, count: u16) bool {
        return self.scrollDownRegionRestoring(top, bottom, count, false);
    }

    fn scrollDownRegionRestoring(self: *Screen, top: u16, bottom: u16, count: u16, restoring: bool) bool {
        var changed = self.cancelPendingWrap();
        if (self.rows == 0 or self.cols == 0 or top >= self.rows or top > bottom) return changed;
        const bounded_bottom = @min(bottom, self.rows - 1);
        const region_len: u16 = bounded_bottom - top + 1;
        const amount = @min(count, region_len);
        if (amount == 0) return changed;
        changed = self.clearClustersIntersecting(
            bounded_bottom - (amount - 1),
            bounded_bottom + 1,
            0,
            self.cols,
        ) or changed;
        const full_width = !self.left_right_margin_mode or (self.left_margin == 0 and self.right_margin + 1 == self.cols);
        const restore_full_screen = restoring and top == 0 and bounded_bottom == self.rows - 1 and full_width;
        const full_screen = top == 0 and bounded_bottom == self.rows - 1 and full_width;
        if (full_screen or (full_width and !restoring)) {
            if (!restoring) {
                // A continuation whose lead lies above this region would
                // split when its row moves. A complete multicell lead
                // beginning at the top edge, however, can move intact.
                // Kitty's IL boundary cleanup makes this same distinction;
                // do not erase its lead merely because it is at the edge.
                changed = self.clearClustersCrossingRow(top) or changed;
            }
        } else {
            changed = self.clearClustersIntersecting(top, top + 1, 0, self.cols) or changed;
        }

        if (top == 0 and bounded_bottom == self.rows - 1 and (!self.left_right_margin_mode or restore_full_screen)) {
            self.row_origin = @intCast((@as(u32, self.row_origin) + @as(u32, self.rows) - @as(u32, amount)) % @as(u32, self.rows));
            var clear_row: u16 = 0;
            while (clear_row < amount) : (clear_row += 1) {
                changed = self.clearStructuralRowRange(clear_row, 0, self.cols) or changed;
            }
            self.markAllRowsChanged();
            return true;
        }

        const left = if (self.left_right_margin_mode) self.left_margin else 0;
        const right = if (self.left_right_margin_mode) self.right_margin else self.cols -| 1;
        if (left != 0 or right + 1 != self.cols) {
            changed = self.clearClustersIntersecting(top, bounded_bottom + 1, left, right + 1) or changed;
        }

        var dst = bounded_bottom;
        while (dst >= top + amount) {
            changed = self.moveRowRange(dst, dst - amount, left, right + 1) or changed;
            if (dst == top + amount) break;
            dst -= 1;
        }

        var clear_row = top;
        while (clear_row < top + amount) : (clear_row += 1) {
            changed = self.clearStructuralRowRange(clear_row, left, right + 1) or changed;
        }
        return self.noteAllRowsChange(changed);
    }

    // Removes the newest projected history row after its cells and scalar tails
    // have been restored into the visible grid. The oldest retained frontier and
    // its bounded output-only prefix are unchanged.
    fn consumeNewestHistoryRow(self: *Screen) void {
        std.debug.assert(self.historyCount() > 0);
        const store = if (self.history_store) |*value|
            value
        else
            // zig-audit: acknowledge panic
            // reason: A nonzero accepted history count requires its sole HistoryStore owner.
            @panic("accepted newest projected-history store missing");
        store.popNewest();
    }

    /// Returns only admitted reverse-scroll facts from the canonical Screen.
    /// The terminal may compose graphics for ordinary steps without guessing
    /// whether a history row was successfully restored or preflight blocked.
    pub const HistoryScrollResult = struct {
        changed: bool = false,
        restored: u16 = 0,
        without_history: u16 = 0,
    };

    /// Reverse-scroll and restore newest primary scrollback rows when available.
    /// Restores up to `count` retained rows into the visible grid.
    pub fn scrollDownFromHistory(self: *Screen, count: u16) HistoryScrollResult {
        var result: HistoryScrollResult = .{ .changed = self.cancelPendingWrap() };
        if (self.rows == 0 or self.cols == 0 or count == 0) return result;
        const limit = @max(@as(u32, self.rows), self.historyCount());
        var remaining: u32 = @min(@as(u32, count), limit);
        while (remaining > 0) : (remaining -= 1) {
            const has_history = self.historyCount() != 0;
            const restored_flags = if (has_history)
                rowFlags(self.historyRowWrapped(0), self.historyLineGeometry(0))
            else
                0;
            if (has_history and !self.preflightHistoryRestore()) break;
            result.changed = self.scrollDownRegionRestoring(self.scroll_top, self.scrollBottom(), 1, has_history) or result.changed;
            if (has_history) {
                const destination = self.rowStart(self.scroll_top);
                self.commitHistoryRestore(destination);
                var col: u16 = 0;
                while (col < self.cols) : (col += 1)
                    self.cells.?[@intCast(destination + col)] = self.historyCellAt(0, col);
                self.row_flags.?[@intCast(self.rowWrapIndex(self.scroll_top).?)] = restored_flags;
                self.consumeNewestHistoryRow();
                self.blink_presence.possible = true;
                result.restored += 1;
                result.changed = true;
            } else {
                result.without_history += 1;
            }
        }
        result.changed = self.noteAllRowsChange(result.changed);
        return result;
    }

    fn preflightHistoryRestore(self: *Screen) bool {
        if (self.historyCount() == 0) return false;
        const visible = self.cells orelse return false;
        const visible_scalars = if (self.scalars) |*storage|
            storage
        else
            return false;
        const plans = self.history_restore_plan orelse return false;
        const outgoing = self.history_restore_outgoing orelse return false;
        const incoming = self.history_restore_incoming orelse return false;
        if (plans.len != self.cols or outgoing.len != self.cols or
            incoming.len != self.cols)
            return false;
        const released = self.rowStart(self.scrollBottom());
        if (released + self.cols > visible.len)
            return false;
        @memset(plans, .none);
        // Every outgoing cell will be released together before restoration.
        // Include the whole row in every plan, not just earlier columns.
        var col: usize = 0;
        while (col < self.cols) : (col += 1) {
            outgoing[col] = visible[released + col].combining_len;
            if (!visible_scalars.validRange(released + col, outgoing[col]))
                // zig-audit: acknowledge panic
                // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
                @panic("accepted history restore scalar mismatch");
        }
        col = 0;
        while (col < self.cols) : (col += 1) {
            incoming[col] = self.historyCellAt(0, @intCast(col)).combining_len;
            const count = @as(usize, incoming[col]) -|
                (scalar_storage.inline_scalars - 1);
            if (count == 0) continue;
            var retained: [scalar_storage.maximum_scalars]u32 = undefined;
            const sequence = self.historyCellScalarsAt(0, @intCast(col), &retained);
            if (sequence.len != 1 + @as(usize, incoming[col]))
                // zig-audit: acknowledge panic
                // reason: Accepted cold history must decode the exact scalar count owned by its canonical lead cell.
                @panic("accepted cold history scalar mismatch");
            while (true) {
                plans[col] = visible_scalars.planFirstFit(
                    count,
                    released,
                    outgoing,
                    plans[0..col],
                    incoming[0..col],
                ) catch |err| switch (err) {
                    error.InvalidRange => return false,
                    error.ScalarCapacity => {
                        // Planning has not changed cells or history. Add a
                        // page and retry this range; failure leaves the row
                        // available for a later restore attempt.
                        visible_scalars.growOnePage() catch return false;
                        continue;
                    },
                };
                break;
            }
        }
        return true;
    }

    fn commitHistoryRestore(self: *Screen, destination: u32) void {
        const visible = self.cells.?;
        const visible_scalars = &self.scalars.?;
        const plans = self.history_restore_plan.?;
        const incoming = self.history_restore_incoming.?;
        var col: usize = 0;
        while (col < self.cols) : (col += 1) {
            const count = @as(usize, incoming[col]) -|
                (scalar_storage.inline_scalars - 1);
            if (count == 0) continue;
            var retained: [scalar_storage.maximum_scalars]u32 = undefined;
            const sequence = self.historyCellScalarsAt(0, @intCast(col), &retained);
            const direct = @min(
                @as(usize, incoming[col]),
                scalar_storage.inline_scalars - 1,
            );
            if (sequence.len != 1 + @as(usize, incoming[col]))
                // zig-audit: acknowledge panic
                // reason: Restore commit consumes the same accepted cold row validated by preflight.
                @panic("history restore cold scalar preflight diverged");
            const external_start: usize = @as(usize, 1) + direct;
            const values = sequence[external_start..];
            std.debug.assert(values.len == count);
            var prepared = visible_scalars.prepare(values) catch
                // zig-audit: acknowledge panic
                // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
                @panic("history restore preflight diverged");
            prepared.commitPlanned(
                plans[col],
                destination + col,
                visible[destination + col].combining_len,
                // zig-audit: acknowledge panic
                // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
            ) catch @panic("history restore first-fit plan diverged");
        }
    }

    // -------------------------------------------------------------------------
    // Row geometry and structural ownership
    // -------------------------------------------------------------------------

    fn rowStart(self: *const Screen, logical_row: u16) u32 {
        if (self.rows == 0) return 0;
        const physical_row = (@as(u32, self.row_origin) + @as(u32, logical_row)) % @as(u32, self.rows);
        return @as(u32, physical_row) * @as(u32, self.cols);
    }

    fn rowWrapIndex(self: *const Screen, logical_row: u16) ?u16 {
        if (self.row_flags == null) return null;
        if (self.rows == 0 or logical_row >= self.rows) return null;
        return @intCast((@as(u32, self.row_origin) + @as(u32, logical_row)) % @as(u32, self.rows));
    }

    /// Reports whether a visible row continues into the next row.
    pub fn rowWrapped(self: *const Screen, logical_row: u16) bool {
        const flags = self.row_flags orelse return false;
        const idx = self.rowWrapIndex(logical_row) orelse return false;
        return flags[@intCast(idx)] & row_wrapped_bit != 0;
    }

    /// Returns one visible row's DEC geometry, defaulting outside retained state.
    pub fn lineGeometry(self: *const Screen, logical_row: u16) LineGeometry {
        const flags = self.row_flags orelse return .single_width;
        const idx = self.rowWrapIndex(logical_row) orelse return .single_width;
        return geometryForRowFlags(flags[idx]);
    }

    fn geometryForRowFlags(flags: u8) LineGeometry {
        return @fromBackingInt(@intCast((flags & row_geometry_mask) >> row_geometry_shift));
    }

    fn setLineGeometry(self: *Screen, logical_row: u16, geometry: LineGeometry) bool {
        const flags = self.row_flags orelse return false;
        const idx = self.rowWrapIndex(logical_row) orelse return false;
        const previous = self.lineGeometry(logical_row);
        if (previous == geometry) return false;
        flags[@intCast(idx)] = (flags[@intCast(idx)] & ~row_geometry_mask) |
            (@as(u8, @backingInt(geometry)) << row_geometry_shift);
        self.forgetRowScanEnd(logical_row);
        const width = self.lineColumnCount(logical_row);
        if (self.cells != null and width < self.cols) self.clearRowRange(logical_row, width, self.cols);
        if (self.cursor.row == logical_row) {
            self.cursor.setColByClient(@min(self.cursor.col, width -| 1));
            self.wrap_pending = false;
        }
        self.markRowChanged(logical_row);
        return true;
    }

    /// Applies one DEC line-presentation geometry at the cursor row.
    pub fn applyLineGeometry(self: *Screen, geometry: LineGeometry) bool {
        if (self.left_right_margin_mode) return false;
        return self.setLineGeometry(self.cursor.row, geometry);
    }

    fn resetLineGeometry(self: *Screen, row: u16) void {
        if (self.lineGeometry(row) == .single_width) return;
        std.debug.assert(self.setLineGeometry(row, .single_width));
    }

    /// Applies the DEC screen-alignment fill and reports semantic change.
    pub fn alignmentDisplay(self: *Screen) bool {
        const cells = self.cells orelse return false;
        const fill = Cell{ .codepoint = 'E', .attrs = self.current_attrs };
        const erased = self.eraseCell();
        var changed = self.wrap_pending;
        self.wrap_pending = false;
        var row: u16 = 0;
        while (row < self.rows) : (row += 1) {
            const start = self.rowStart(row);
            const line_cols = self.lineColumnCount(row);
            var row_changed = false;
            for (
                cells[@intCast(start)..@intCast(start + line_cols)],
                0..,
            ) |*cell, col| {
                if (std.meta.eql(cell.*, fill)) continue;
                clearAcceptedTail(
                    &self.scalars.?,
                    start + @as(u32, @intCast(col)),
                    cell.combining_len,
                );
                cell.* = fill;
                row_changed = true;
            }
            for (
                cells[@intCast(start + line_cols)..@intCast(start + self.cols)],
                line_cols..,
            ) |*cell, col| {
                if (std.meta.eql(cell.*, erased)) continue;
                clearAcceptedTail(
                    &self.scalars.?,
                    start + @as(u32, @intCast(col)),
                    cell.combining_len,
                );
                cell.* = erased;
                row_changed = true;
            }
            if (self.row_flags) |flags| {
                // zig-audit: acknowledge orelse_unreachable
                // reason: The owner invariant established before this lookup guarantees the value exists; absence would mean internal state corruption.
                const idx = self.rowWrapIndex(row) orelse unreachable;
                if (flags[@intCast(idx)] & row_wrapped_bit != 0) {
                    flags[@intCast(idx)] &= ~row_wrapped_bit;
                    row_changed = true;
                }
            }
            if (row_changed) {
                self.markRowChanged(row);
                changed = true;
            }
        }
        return changed;
    }

    fn lineColumnCount(self: *const Screen, logical_row: u16) u16 {
        return self.columnCountForGeometry(self.lineGeometry(logical_row));
    }

    fn setRowWrapped(self: *Screen, logical_row: u16, wrapped: bool) void {
        const flags = self.row_flags orelse return;
        const idx = self.rowWrapIndex(logical_row) orelse return;
        const before = flags[@intCast(idx)] & row_wrapped_bit != 0;
        if (before == wrapped) return;
        if (wrapped)
            flags[@intCast(idx)] |= row_wrapped_bit
        else
            flags[@intCast(idx)] &= ~row_wrapped_bit;
        self.refreshRowIdentity(logical_row);
    }

    fn rowFlags(wrapped: bool, geometry: LineGeometry) u8 {
        return (if (wrapped) row_wrapped_bit else 0) |
            (@as(u8, @backingInt(geometry)) << row_geometry_shift);
    }

    fn columnCountForGeometry(self: *const Screen, geometry: LineGeometry) u16 {
        return switch (geometry) {
            .single_width => self.cols,
            .double_width, .double_height_top, .double_height_bottom => @max(@as(u16, 1), self.cols / 2),
        };
    }

    fn retainedRowCount(self: *const Screen) u32 {
        return std.math.add(u32, self.historyCount(), self.rows) catch
            // zig-audit: acknowledge panic
            // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
            @panic("retained terminal row count overflow");
    }

    fn retainedRowAt(self: *const Screen, logical_row: u32) RetainedRow {
        std.debug.assert(logical_row < self.retainedRowCount());
        const history_count = self.historyCount();
        if (logical_row < history_count) {
            const store = if (self.history_store) |*value|
                value
            else
                // zig-audit: acknowledge panic
                // reason: A nonzero accepted history count requires its sole HistoryStore owner.
                @panic("accepted projected-history store missing");
            return .{
                .owner = self,
                .source = .{ .history = logical_row },
                .wrapped = store.wrappedLogical(logical_row),
                .geometry = store.geometryLogical(logical_row),
            };
        }

        const visible_row: u16 = @intCast(logical_row - history_count);
        return .{
            .owner = self,
            .source = .{ .visible = .{
                .row = visible_row,
                .cells = self.visibleRowCells(visible_row),
            } },
            .wrapped = self.rowWrapped(visible_row),
            .geometry = self.lineGeometry(visible_row),
        };
    }

    fn retainedRowStateLen(self: *const Screen, row: RetainedRow) u16 {
        return self.retainedRowLen(row, .state);
    }

    fn retainedRowTextLen(self: *const Screen, row: RetainedRow) u16 {
        return self.retainedRowLen(row, .text);
    }

    fn retainedRowLen(
        self: *const Screen,
        row: RetainedRow,
        extent: RetainedExtent,
    ) u16 {
        const line_cols = self.columnCountForGeometry(row.geometry);
        switch (row.source) {
            .visible => |visible| {
                std.debug.assert(line_cols == self.lineColumnCount(visible.row));
                return self.retainedVisibleCellsLen(visible.row, extent);
            },
            .history => {},
        }
        var col = line_cols;
        while (col > 0) {
            const value = row.cellInfoAt(col - 1);
            if (retainedCellExtends(&value, extent)) {
                if (isSemanticWideLead(value)) return @min(
                    line_cols,
                    col + @as(u16, value.width) - 1,
                );
                return col;
            }
            col -= 1;
        }
        if (row.wrapped and line_cols > 0) return line_cols;
        return 0;
    }

    fn currentRetainedLineRange(self: *const Screen) RetainedLineRange {
        const total = self.retainedRowCount();
        std.debug.assert(total > 0);
        var start = self.historyCount() + self.cursor.row;
        std.debug.assert(start < total);
        while (start > 0 and self.retainedRowAt(start - 1).wrapped) start -= 1;

        var end = start + 1;
        while (end < total and self.retainedRowAt(end - 1).wrapped) end += 1;
        return .{ .start = start, .end = end };
    }

    fn clearHistoryBoundary(self: *Screen) void {
        self.history_boundary_stored = 0;
        self.history_boundary_total = 0;
        self.history_boundary_active = false;
    }

    fn appendHistoryBoundaryRow(self: *Screen, row: RetainedRow) void {
        // zig-audit: acknowledge orelse_unreachable
        // reason: The owner invariant established before this lookup guarantees the value exists; absence would mean internal state corruption.
        const storage = self.history_boundary_text orelse unreachable;
        if (!self.history_boundary_active) {
            self.history_boundary_stored = 0;
            self.history_boundary_total = 0;
            self.history_boundary_active = true;
        }
        var writer = HistoryBoundaryWriter{
            .storage = storage,
            .stored = self.history_boundary_stored,
            .total = self.history_boundary_total,
        };
        writeRetainedRowText(self, row, .{ .history_boundary = &writer });
        self.history_boundary_stored = writer.stored;
        self.history_boundary_total = writer.total;
    }

    fn recordDroppedProjectedRows(self: *Screen, row_count: u32) void {
        const drop = @min(row_count, self.historyCount());
        var logical_row: u32 = 0;
        while (logical_row < drop) : (logical_row += 1) {
            const row = self.retainedRowAt(logical_row);
            if (row.wrapped) {
                self.appendHistoryBoundaryRow(row);
            } else {
                self.clearHistoryBoundary();
            }
        }
    }

    /// Returns retained DEC line geometry by newest-first history recency.
    pub fn historyLineGeometry(self: *const Screen, history_idx: u32) LineGeometry {
        const store = if (self.history_store) |*value| value else return .single_width;
        return store.geometryRecency(history_idx);
    }

    /// Reports whether one retained history row continues into its successor.
    pub fn historyRowWrapped(self: *const Screen, history_idx: u32) bool {
        const store = if (self.history_store) |*value| value else return false;
        return store.wrappedRecency(history_idx);
    }

    /// Fill an assumed in-bounds row range with the current erase cell.
    fn clearRowRange(self: *Screen, row: u16, start_col: u16, end_col_exclusive: u16) void {
        const cells = self.cells orelse return;
        const start = self.rowStart(row);
        const erase_cell = self.eraseCell();
        const source = backgroundSource(&erase_cell.attrs);
        const background_unchanged = self.backgroundSpanCovers(row, start_col, end_col_exclusive, source);
        self.clearScalarCells(
            start + start_col,
            end_col_exclusive - start_col,
        );
        @memset(
            cells[@intCast(start + @as(u32, start_col))..@intCast(start + @as(u32, end_col_exclusive))],
            erase_cell,
        );
        self.markRowChangedRetainingBackground(row, !background_unchanged);
        self.row_metadata.?[self.rowWrapIndex(row).?].rememberErase(start_col, end_col_exclusive, erase_cell.attrs);
    }

    // Clear one structural-edit range and its row state, reporting only observable mutation.
    fn clearStructuralRowRange(self: *Screen, row: u16, start_col: u16, end_col_exclusive: u16) bool {
        const cells = self.cells orelse return false;
        const start = self.rowStart(row);
        const erase = self.eraseCell();
        var changed = false;
        var col = start_col;
        while (col < end_col_exclusive) : (col += 1) {
            const cell = &cells[@intCast(start + @as(u32, col))];
            if (cell_values.cellsEqual(cell, &erase)) continue;
            clearAcceptedTail(&self.scalars.?, start + col, cell.combining_len);
            cell.* = erase;
            changed = true;
        }
        changed = self.clearRowContinuation(row) or changed;
        if (start_col == 0 and end_col_exclusive == self.cols and self.lineGeometry(row) != .single_width) {
            self.resetLineGeometry(row);
            changed = true;
        }
        return self.noteRowChange(row, changed);
    }

    // Erases one bounded row range and reports exact cell mutation.
    fn eraseRowRange(
        self: *Screen,
        row: u16,
        start_col: u16,
        end_col_exclusive: u16,
        selective: bool,
    ) bool {
        const cells = self.cells orelse return false;
        if (start_col >= end_col_exclusive) return false;
        const physical = self.rowWrapIndex(row).?;
        const start = @as(u32, physical) * self.cols;
        const metadata = &self.row_metadata.?[physical];
        const erase_cell = self.eraseCell();
        const source = backgroundSource(&erase_cell.attrs);
        const background_unchanged = metadata.background.covers(start_col, end_col_exclusive, source);
        var changed = false;
        var ordinary_erased = true;
        const span = &metadata.ascii;
        if (span.start <= start_col and end_col_exclusive <= span.end and span.attrs.protected == .none) {
            const range = cells[start + start_col .. start + end_col_exclusive];
            if (!cell_values.attrsEqual(&span.attrs, &erase_cell.attrs)) {
                // Every cell differs, with no cluster or scalar tail to retire.
                @memset(range, erase_cell);
                changed = true;
            } else {
                if (span.erased) return false;
                for (range) |*cell| {
                    if (cell.codepoint == 0) continue;
                    cell.codepoint = 0;
                    changed = true;
                }
            }
        } else {
            var col = start_col;
            while (col < end_col_exclusive) : (col += 1) {
                const cell = &cells[@intCast(start + @as(u32, col))];
                if (cell.attrs.protected == .iso or (selective and cell.attrs.protected == .dec)) {
                    ordinary_erased = false;
                    continue;
                }
                if (cell.width != 1 or cell.height != 1 or cell.x != 0 or cell.y != 0) {
                    ordinary_erased = false;
                    changed = self.clearClusterAt(row, col, false) or changed;
                    continue;
                }
                if (@call(.always_inline, cell_values.cellsEqual, .{ cell, &erase_cell })) continue;
                clearAcceptedTail(&self.scalars.?, start + col, cell.combining_len);
                cell.* = erase_cell;
                changed = true;
            }
        }
        if (changed) {
            self.forgetRowScanEnd(row);
            if (ordinary_erased)
                self.markRowChangedRetainingBackground(row, !background_unchanged)
            else
                self.markRowChangedWithBackground(row, !background_unchanged);
        }
        if (ordinary_erased) metadata.rememberErase(start_col, end_col_exclusive, erase_cell.attrs);
        return changed;
    }

    /// Reject an inverted rectangle, then clamp it to the active origin bounds.
    /// Resolves protocol rectangle coordinates against the active grid.
    pub fn rectBounds(self: *const Screen, area: RectArea) ?RectBounds {
        if (self.rows == 0 or self.cols == 0) return null;
        if (area.bottom) |bottom| if (area.top > bottom) return null;
        if (area.right) |right| if (area.left > right) return null;
        const origin = self.activeOriginBounds();
        const row_span = origin.bottom - origin.top;
        const col_span = origin.right - origin.left;
        const top = origin.top + @min(area.top, row_span);
        const bottom = origin.top + @min(area.bottom orelse row_span, row_span);
        const left = origin.left + @min(area.left, col_span);
        const right = origin.left + @min(area.right orelse col_span, col_span);
        if (top > bottom or left > right) return null;
        return .{ .top = top, .left = left, .bottom = bottom, .right = right };
    }

    // Returns the page bounds used to resolve origin-relative rectangle coordinates.
    fn activeOriginBounds(self: *const Screen) RectBounds {
        std.debug.assert(self.rows > 0 and self.cols > 0);
        const horizontal = self.origin_mode and self.left_right_margin_mode;
        return .{
            .top = if (self.origin_mode) self.scroll_top else 0,
            .left = if (horizontal) self.left_margin else 0,
            .bottom = if (self.origin_mode) self.scrollBottom() else self.rows - 1,
            .right = if (horizontal) self.right_margin else self.cols - 1,
        };
    }

    /// Construct an empty cell carrying the current erase attributes.
    fn eraseCell(self: *const Screen) Cell {
        var attrs = self.current_attrs;
        attrs.protected = .none;
        return .{ .codepoint = 0, .attrs = attrs };
    }

    fn clusterAnchorCol(self: *const Screen, row: u16, col: u16) u16 {
        const cells = self.cells orelse return col;
        if (row >= self.rows or col >= self.cols) return col;
        const cell = cells[@intCast(self.rowStart(row) + col)];
        return col -| cell.x;
    }

    // Clears one complete bounded multicell cluster intersecting an in-bounds cell.
    fn clearClusterAt(self: *Screen, row: u16, col: u16, replace_with_space: bool) bool {
        const cells = self.cells orelse return false;
        if (row >= self.rows or col >= self.cols) return false;
        const observed = cells[@intCast(self.rowStart(row) + col)];
        if (observed.width == 1 and observed.height == 1 and observed.x == 0 and observed.y == 0)
            return false;
        if (observed.width == 0 or observed.height == 0 or observed.x >= observed.width or
            observed.y >= observed.height or col < observed.x)
        {
            clearAcceptedTail(
                &self.scalars.?,
                self.rowStart(row) + col,
                observed.combining_len,
            );
            cells[@intCast(self.rowStart(row) + col)] = self.eraseCell();
            self.markRowChanged(row);
            return true;
        }
        // A full-width scroll can leave the lead in immutable history and a
        // continuation in the live grid. Clear only the live fragment; history
        // is not a mutable extension of the current screen.
        const missing_rows = @as(u16, observed.y) -| row;
        const top = row -| observed.y;
        const left = col - observed.x;
        const bottom = @min(self.rows, top + observed.height - missing_rows);
        const right = @min(self.cols, left + observed.width);
        const replacement = if (replace_with_space) Cell{
            .codepoint = ' ',
            .attrs = self.current_attrs,
        } else self.eraseCell();
        var changed = false;
        var y = top;
        while (y < bottom) : (y += 1) {
            var first: ?u16 = null;
            var last: u16 = left;
            var x = left;
            while (x < right) : (x += 1) {
                const candidate = &cells[@intCast(self.rowStart(y) + x)];
                if (candidate.width != observed.width or candidate.height != observed.height or
                    candidate.x != x - left or candidate.y != y - top + missing_rows)
                    continue;
                if (!std.meta.eql(candidate.*, replacement)) {
                    clearAcceptedTail(
                        &self.scalars.?,
                        self.rowStart(y) + x,
                        candidate.combining_len,
                    );
                    candidate.* = replacement;
                    if (first == null) first = x;
                    last = x;
                    changed = true;
                }
            }
            if (first != null) self.markRowChanged(y);
        }
        return changed;
    }

    // Unconditionally clears exact cell or cluster ownership before internal
    // replacement; protocol erase protection does not govern owner cleanup.
    fn clearReplacementOwnershipAt(self: *Screen, row: u16, col: u16) bool {
        const cells = self.cells orelse return false;
        if (row >= self.rows or col >= self.cols) return false;
        const index = self.rowStart(row) + col;
        const observed = cells[@intCast(index)];
        if (observed.width != 1 or observed.height != 1 or
            observed.x != 0 or observed.y != 0)
            return self.clearClusterAt(row, col, false);
        clearAcceptedTail(&self.scalars.?, index, observed.combining_len);
        cells[@intCast(index)] = self.eraseCell();
        return self.noteRowChange(row, !std.meta.eql(observed, cells[@intCast(index)]));
    }

    // A one-row horizontal shift moves complete single-row glyphs. Only
    // clusters bisected at the edited edges must be erased; multiline
    // clusters cannot move on one row without corrupting their other rows.
    // Unlike a general rectangular overwrite, do not erase whole downstream
    // wide glyphs before the cells are moved.
    fn prepareCellShift(
        self: *Screen,
        row: u16,
        left: u16,
        right: u16,
        amount: u16,
        toward_left: bool,
    ) bool {
        std.debug.assert(left <= right and right < self.cols);
        std.debug.assert(amount > 0 and amount <= right - left + 1);
        var changed = self.clearNonSemanticClustersIntersecting(row, row + 1, left, right + 1, true);
        changed = self.clearClusterCrossingColumn(row, left) or changed;
        const cut = if (toward_left) left + amount else right - (amount - 1);
        changed = self.clearClusterCrossingColumn(row, cut) or changed;
        changed = self.clearClusterCrossingColumn(row, right + 1) or changed;
        return changed;
    }

    // Only a lower-row continuation crosses this horizontal cut.
    // A complete rectangle on either side must survive the row movement.
    fn clearClustersCrossingRow(self: *Screen, row: u16) bool {
        if (!self.nonsemantic_clusters_possible or row >= self.rows) return false;
        const cells = self.cells orelse return false;
        var changed = false;
        for (0..self.cols) |col| {
            if (cells[self.rowStart(row) + col].y != 0)
                changed = self.clearClusterAt(row, @intCast(col), false) or changed;
        }
        return changed;
    }

    // An x>0 continuation means the glyph began before this boundary.
    // A lead starting at the boundary is wholly on its own side and survives.
    fn clearClusterCrossingColumn(self: *Screen, row: u16, boundary: u16) bool {
        if (boundary == 0 or boundary >= self.cols) return false;
        const cells = self.cells orelse return false;
        const observed = cells[@intCast(self.rowStart(row) + boundary)];
        if (observed.x == 0) return false;
        return self.clearClusterAt(row, boundary, false);
    }

    // Removes every multicell intersecting one bounded mutation rectangle.
    fn clearClustersIntersecting(
        self: *Screen,
        top: u16,
        bottom_exclusive: u16,
        left: u16,
        right_exclusive: u16,
    ) bool {
        const cells = self.cells orelse return false;
        var changed = false;
        var row = top;
        while (row < @min(bottom_exclusive, self.rows)) : (row += 1) {
            const row_start = self.rowStart(row);
            var col = left;
            while (col < @min(right_exclusive, self.cols)) : (col += 1) {
                const cell = &cells[@intCast(row_start + col)];
                if (cell.width == 1 and cell.height == 1 and cell.x == 0 and cell.y == 0)
                    continue;
                changed = self.clearClusterAt(row, col, false) or changed;
            }
        }
        return changed;
    }

    fn clearNonSemanticClustersIntersecting(
        self: *Screen,
        top: u16,
        bottom_exclusive: u16,
        left: u16,
        right_exclusive: u16,
        preserve_single_row: bool,
    ) bool {
        if (!self.nonsemantic_clusters_possible) return false;
        const cells = self.cells orelse return false;
        var changed = false;
        var row = top;
        while (row < bottom_exclusive) : (row += 1) {
            const row_start = self.rowStart(row);
            const boundary = cells[@intCast(row_start + left)..@intCast(row_start + right_exclusive)];
            for (boundary, left..) |*cell, col| {
                if (cell.width == 1 and cell.height == 1 and cell.x == 0 and cell.y == 0)
                    continue;
                // A full-width row move cannot split a one-row cluster.
                if (preserve_single_row and cell.height == 1) continue;
                if (isSemanticWideCell(cell.*)) continue;
                changed = self.clearClusterAt(row, @intCast(col), false) or changed;
            }
        }
        return changed;
    }

    fn moveRowRange(self: *Screen, dst_row: u16, src_row: u16, start_col: u16, end_col_exclusive: u16) bool {
        const cells = self.cells orelse return false;
        const dst_start = self.rowStart(dst_row);
        const src_start = self.rowStart(src_row);
        const start = @as(u32, start_col);
        const end = @as(u32, end_col_exclusive);
        const dst = cells[@intCast(dst_start + start)..@intCast(dst_start + end)];
        const src = cells[@intCast(src_start + start)..@intCast(src_start + end)];
        var changed = false;
        var inline_only = true;
        for (dst, src) |destination, source| {
            if (destination.combining_len >= scalar_storage.inline_scalars or
                source.combining_len >= scalar_storage.inline_scalars)
            {
                inline_only = false;
                break;
            }
        }
        if (inline_only) {
            for (dst, src) |destination, source| {
                if (!std.meta.eql(destination, source)) {
                    changed = true;
                    break;
                }
            }
            std.mem.copyForwards(Cell, dst, src);
        } else {
            var col = start;
            while (col < end) : (col += 1) {
                const dst_index = dst_start + col;
                const src_index = src_start + col;
                const source = cells[@intCast(src_index)];
                const destination = cells[@intCast(dst_index)];
                if (!std.meta.eql(destination, source)) changed = true;

                if (self.scalars) |*storage| {
                    const source_tail = storage.tail(src_index, source.combining_len) catch
                        // zig-audit: acknowledge panic
                        // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
                        @panic("accepted source scalar mismatch");
                    const destination_tail = storage.tail(dst_index, destination.combining_len) catch
                        // zig-audit: acknowledge panic
                        // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
                        @panic("accepted destination scalar mismatch");
                    if (!std.mem.eql(u32, source_tail, destination_tail)) changed = true;
                    storage.move(
                        src_index,
                        source.combining_len,
                        dst_index,
                        destination.combining_len,
                        // zig-audit: acknowledge panic
                        // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
                    ) catch @panic("accepted scalar move mismatch");
                    if (source.combining_len >= scalar_storage.inline_scalars) {
                        cells[@intCast(src_index)].combining_len = scalar_storage.inline_scalars - 1;
                    }
                }
                cells[@intCast(dst_index)] = source;
            }
        }
        if (start_col == 0 and end_col_exclusive == self.cols) {
            changed = self.rowFlagsValue(dst_row) != self.rowFlagsValue(src_row) or changed;
            self.copyRowFlags(dst_row, src_row);
        } else {
            changed = self.clearRowContinuation(dst_row) or changed;
        }
        if (changed) {
            self.markRowChanged(dst_row);
            if (src_row != dst_row) self.markRowChanged(src_row);
        }
        return changed;
    }

    fn rowFlagsValue(self: *const Screen, row: u16) u8 {
        const flags = self.row_flags orelse return 0;
        const idx = self.rowWrapIndex(row) orelse return 0;
        return flags[@intCast(idx)] & row_semantic_mask;
    }

    fn copyRowFlags(self: *Screen, dst_row: u16, src_row: u16) void {
        const flags = self.row_flags orelse return;
        const dst = self.rowWrapIndex(dst_row) orelse return;
        const src = self.rowWrapIndex(src_row) orelse return;
        flags[@intCast(dst)] = flags[@intCast(src)];
    }
};

// =============================================================================
// Logical text projection helpers
// =============================================================================

fn screenColCount(value: u16) u32 {
    return value;
}

fn cellsHaveExternalScalars(cells: []const ScreenCell) bool {
    for (cells) |cell| {
        if (sidecarCount(cell) != 0) return true;
    }
    return false;
}

fn appendLogicalRetainedRow(
    allocator: std.mem.Allocator,
    line: *LogicalLine,
    row: Screen.RetainedRow,
    content_len: u16,
) std.mem.Allocator.Error!void {
    if (content_len == 0) return;
    const old_len = line.cells.items.len;
    const appended_len: usize = content_len;
    const new_len = std.math.add(usize, old_len, appended_len) catch
        return error.OutOfMemory;
    var candidate = LogicalLine{
        .cursor_offset = line.cursor_offset,
    };
    errdefer candidate.deinit(allocator);
    try candidate.cells.ensureTotalCapacity(allocator, new_len);
    candidate.cells.appendSliceAssumeCapacity(line.cells.items);

    var tail_scalars: usize = 0;
    for (line.cells.items) |cell| {
        tail_scalars = std.math.add(usize, tail_scalars, sidecarCount(cell)) catch return error.OutOfMemory;
    }
    var appended_have_external_scalars = false;
    var col: u16 = 0;
    while (col < content_len) : (col += 1) {
        const value = row.cellInfoAt(col);
        candidate.cells.appendAssumeCapacity(value);
        const count = sidecarCount(value);
        tail_scalars = std.math.add(usize, tail_scalars, count) catch return error.OutOfMemory;
        appended_have_external_scalars = appended_have_external_scalars or count != 0;
    }

    std.debug.assert((line.scalars != null) == cellsHaveExternalScalars(line.cells.items));
    if (line.scalars != null or appended_have_external_scalars) {
        candidate.scalars = scalar_storage.Storage.initForCopy(
            allocator,
            new_len,
            tail_scalars,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // zig-audit: acknowledge unreachable
            // reason: A nonempty logical line length is already validated by the caller-owned ArrayList capacity.
            error.InvalidCapacity => unreachable,
        };
        if (line.scalars) |*source| {
            copyScalarCells(
                source,
                line.cells.items,
                0,
                &candidate.scalars.?,
                0,
                old_len,
                // zig-audit: acknowledge panic
                // reason: Existing accepted logical-line scalar ownership was validated when the line was built.
            ) catch @panic("logical scalar clone mismatch");
        }

        if (appended_have_external_scalars) {
            var scalars: [scalar_storage.maximum_scalars]u32 = undefined;
            col = 0;
            while (col < content_len) : (col += 1) {
                const value = row.cellInfoAt(col);
                if (sidecarCount(value) == 0) continue;
                const external = row.externalScalarsForCell(col, value, &scalars);
                candidate.scalars.?.set(
                    old_len + col,
                    0,
                    external,
                ) catch |err| switch (err) {
                    // zig-audit: acknowledge panic
                    // reason: Retained-row scalar lookup and the fresh candidate cell index were validated before this exact copy.
                    error.InvalidRange => @panic("retained row scalar clone mismatch"),
                    // zig-audit: acknowledge panic
                    // reason: The replacement preserves the same bounded scalar-per-cell contract as accepted retained rows.
                    error.ScalarCapacity => @panic("retained row scalar capacity mismatch"),
                };
            }
        }
    }

    line.deinit(allocator);
    line.* = candidate;
    candidate = .{};
}

fn appendLogicalCells(
    allocator: std.mem.Allocator,
    line: *LogicalLine,
    appended: []const ScreenCell,
    appended_scalars: *const scalar_storage.Storage,
    appended_start: usize,
) std.mem.Allocator.Error!void {
    if (appended.len == 0) return;
    const old_len = line.cells.items.len;
    const new_len = std.math.add(usize, old_len, appended.len) catch
        return error.OutOfMemory;
    var candidate = LogicalLine{
        .cursor_offset = line.cursor_offset,
    };
    errdefer candidate.deinit(allocator);
    try candidate.cells.ensureTotalCapacity(allocator, new_len);
    candidate.cells.appendSliceAssumeCapacity(line.cells.items);
    candidate.cells.appendSliceAssumeCapacity(appended);
    std.debug.assert((line.scalars != null) == cellsHaveExternalScalars(line.cells.items));
    const appended_have_external_scalars = cellsHaveExternalScalars(appended);
    if (line.scalars != null or appended_have_external_scalars) {
        candidate.scalars = scalar_storage.Storage.init(
            allocator,
            new_len,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // zig-audit: acknowledge unreachable
            // reason: The surrounding validation and exhaustive state machine exclude this branch; reaching it would prove an internal invariant violation.
            error.InvalidCapacity => unreachable,
        };
        if (line.scalars) |*source| {
            copyScalarCells(
                source,
                line.cells.items,
                0,
                &candidate.scalars.?,
                0,
                old_len,
                // zig-audit: acknowledge panic
                // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
            ) catch @panic("logical scalar clone mismatch");
        }
        if (appended_have_external_scalars) {
            copyScalarCells(
                appended_scalars,
                appended,
                appended_start,
                &candidate.scalars.?,
                old_len,
                appended.len,
                // zig-audit: acknowledge panic
                // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
            ) catch @panic("visible scalar clone mismatch");
        }
    }
    line.deinit(allocator);
    line.* = candidate;
    candidate = .{};
}

fn copyScalarCells(
    source: *const scalar_storage.Storage,
    cells: []const ScreenCell,
    source_start: usize,
    destination: *scalar_storage.Storage,
    destination_start: usize,
    count: usize,
) error{ InvalidRange, ScalarCapacity }!void {
    if (count > cells.len) return error.InvalidRange;
    var copied: usize = 0;
    errdefer {
        var rollback: usize = 0;
        while (rollback < copied) : (rollback += 1) {
            const cell = cells[rollback];
            destination.clear(
                destination_start + rollback,
                cell.combining_len,
                // zig-audit: acknowledge panic
                // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
            ) catch @panic("candidate scalar rollback mismatch");
        }
    }
    while (copied < count) : (copied += 1) {
        const cell = cells[copied];
        try scalar_storage.Storage.copy(
            source,
            source_start + copied,
            cell.combining_len,
            destination,
            destination_start + copied,
            0,
        );
    }
}

const HistoryBoundaryWriter = struct {
    storage: []u8,
    stored: usize,
    total: usize,

    fn write(self: *HistoryBoundaryWriter, bytes: []const u8) void {
        if (self.stored < self.storage.len) {
            const copied = @min(bytes.len, self.storage.len - self.stored);
            @memcpy(self.storage[self.stored..][0..copied], bytes[0..copied]);
            self.stored += copied;
        }
        self.total = std.math.add(usize, self.total, bytes.len) catch
            // zig-audit: acknowledge panic
            // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
            @panic("history boundary text byte count overflow");
        std.debug.assert(self.stored == @min(self.total, self.storage.len));
    }
};

const OutputTextWriter = struct {
    storage: []u8,
    start: u32,
    count: usize = 0,

    fn init(storage: []u8, start: u32) OutputTextWriter {
        std.debug.assert(storage.len == Screen.retained_output_bytes_max);
        std.debug.assert(start < storage.len);
        return .{ .storage = storage, .start = start };
    }

    fn write(self: *OutputTextWriter, bytes: []const u8) void {
        std.debug.assert(bytes.len <= self.storage.len - self.count);
        if (bytes.len == 0) return;
        const offset = (@as(usize, self.start) + self.count) % self.storage.len;
        const first_len = @min(bytes.len, self.storage.len - offset);
        @memcpy(self.storage[offset..][0..first_len], bytes[0..first_len]);
        const second_len = bytes.len - first_len;
        if (second_len != 0) {
            @memcpy(self.storage[0..second_len], bytes[first_len..]);
        }
        self.count += bytes.len;
    }
};

const StagedOutputTextWriter = struct {
    storage: []u8,
    start: u32,
    capacity: usize,
    stored: usize = 0,
    total: usize = 0,

    fn init(storage: []u8, start: u32, capacity: usize) StagedOutputTextWriter {
        std.debug.assert(storage.len == Screen.retained_output_bytes_max);
        std.debug.assert(start < storage.len);
        std.debug.assert(capacity <= storage.len);
        return .{ .storage = storage, .start = start, .capacity = capacity };
    }

    fn write(self: *StagedOutputTextWriter, bytes: []const u8) void {
        if (self.stored < self.capacity) {
            const copied = @min(bytes.len, self.capacity - self.stored);
            const offset = (@as(usize, self.start) + self.stored) % self.storage.len;
            const first_len = @min(copied, self.storage.len - offset);
            @memcpy(self.storage[offset..][0..first_len], bytes[0..first_len]);
            const second_len = copied - first_len;
            if (second_len != 0)
                @memcpy(self.storage[0..second_len], bytes[first_len..][0..second_len]);
            self.stored += copied;
        }
        self.total = std.math.add(usize, self.total, bytes.len) catch
            // zig-audit: acknowledge panic
            // reason: A bounded terminal logical line cannot exhaust process usize identity.
            @panic("staged logical output byte count overflow");
    }
};

const RetainedTextWriter = union(enum) {
    history_boundary: *HistoryBoundaryWriter,
    output: *OutputTextWriter,
    staged_output: *StagedOutputTextWriter,

    fn write(self: RetainedTextWriter, bytes: []const u8) void {
        switch (self) {
            .history_boundary => |writer| writer.write(bytes),
            .output => |writer| writer.write(bytes),
            .staged_output => |writer| writer.write(bytes),
        }
    }
};

fn externalCellScalars(
    storage: ?*const scalar_storage.Storage,
    cell_index: usize,
    cell: ScreenCell,
) []const u32 {
    const expected = sidecarCount(cell);
    if (expected == 0) {
        if (storage) |owner| {
            if (!owner.validRange(cell_index, cell.combining_len))
                // zig-audit: acknowledge panic
                // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
                @panic("accepted output scalar range/count mismatch");
        }
        return &.{};
    }
    const owner = storage orelse
        // zig-audit: acknowledge panic
        // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
        @panic("accepted output scalar owner missing");
    const tail = acceptedTail(owner, cell_index, cell.combining_len);
    std.debug.assert(tail.len == expected);
    return tail;
}

fn writeScalarText(writer: RetainedTextWriter, scalar: u32) void {
    var encoded: [4]u8 = undefined;
    // zig-audit: acknowledge orelse_unreachable
    // reason: The owner invariant established before this lookup guarantees the value exists; absence would mean internal state corruption.
    const codepoint = std.math.cast(u21, scalar) orelse unreachable;
    // zig-audit: acknowledge catch_unreachable
    // reason: The destination and encoded value are already bounded to fit; failure would contradict the established capacity/value invariant.
    const length = std.unicode.utf8Encode(codepoint, &encoded) catch unreachable;
    writer.write(encoded[0..length]);
}

fn writeCellText(
    writer: RetainedTextWriter,
    cell: ScreenCell,
    external: []const u32,
) void {
    if (isCellContinuation(cell)) return;
    const direct = @min(@as(usize, cell.combining_len), cell.combining.len);
    std.debug.assert(direct + external.len == cell.combining_len);
    writeScalarText(writer, if (cell.codepoint == 0) ' ' else cell.codepoint);
    for (cell.combining[0..direct]) |combining| writeScalarText(writer, combining);
    for (external) |combining| writeScalarText(writer, combining);
}

fn writeRetainedRowText(
    screen: *const Screen,
    row: Screen.RetainedRow,
    writer: RetainedTextWriter,
) void {
    const content_len = screen.retainedRowTextLen(row);
    const visible_cells = switch (row.source) {
        .visible => |visible| visible.cells,
        .history => null,
    };
    var scalars: [scalar_storage.maximum_scalars]u32 = undefined;
    var ascii: [256]u8 = undefined;
    var ascii_len: usize = 0;
    var col: u16 = 0;
    while (col < content_len) : (col += 1) {
        var decoded: ScreenCell = undefined;
        const cell = if (visible_cells) |cells| &cells[col] else blk: {
            decoded = row.cellInfoAt(col);
            break :blk &decoded;
        };
        if (cell.x != 0 or cell.y != 0) continue;
        if (cell.codepoint < 0x80 and cell.combining_len == 0) {
            ascii[ascii_len] = if (cell.codepoint == 0) ' ' else @intCast(cell.codepoint);
            ascii_len += 1;
            if (ascii_len == ascii.len) {
                writer.write(&ascii);
                ascii_len = 0;
            }
            continue;
        }
        if (ascii_len != 0) {
            writer.write(ascii[0..ascii_len]);
            ascii_len = 0;
        }
        writeCellText(
            writer,
            cell.*,
            row.externalScalarsForCell(col, cell.*, &scalars),
        );
    }
    if (ascii_len != 0) writer.write(ascii[0..ascii_len]);
}

fn writeOpenOutputLine(screen: *const Screen, writer: *OutputTextWriter) void {
    const text_writer = RetainedTextWriter{ .output = writer };
    const range = screen.currentRetainedLineRange();
    if (range.start == 0 and screen.history_boundary_active) {
        std.debug.assert(screen.history_boundary_total <= Screen.retained_output_bytes_max);
        std.debug.assert(screen.history_boundary_stored == screen.history_boundary_total);
        writer.write(screen.history_boundary_text.?[0..screen.history_boundary_stored]);
    }
    var row_index = range.start;
    while (row_index < range.end) : (row_index += 1) {
        writeRetainedRowText(screen, screen.retainedRowAt(row_index), text_writer);
    }
}

fn writeOpenOutputLineStaged(screen: *const Screen, writer: *StagedOutputTextWriter) void {
    const text_writer = RetainedTextWriter{ .staged_output = writer };
    const range = screen.currentRetainedLineRange();
    if (range.start == 0 and screen.history_boundary_active) {
        std.debug.assert(screen.history_boundary_stored == @min(
            screen.history_boundary_total,
            Screen.retained_output_bytes_max,
        ));
        writer.write(screen.history_boundary_text.?[0..screen.history_boundary_stored]);
        if (screen.history_boundary_total > screen.history_boundary_stored)
            writer.total += screen.history_boundary_total - screen.history_boundary_stored;
    }
    var row_index = range.start;
    while (row_index < range.end) : (row_index += 1)
        writeRetainedRowText(screen, screen.retainedRowAt(row_index), text_writer);
}

fn appendScalarTextBounded(
    allocator: std.mem.Allocator,
    bytes: *std.ArrayList(u8),
    scalar: u32,
    limit: usize,
) (std.mem.Allocator.Error || error{LineTooLong})!void {
    var encoded: [4]u8 = undefined;
    // zig-audit: acknowledge orelse_unreachable
    // reason: The owner invariant established before this lookup guarantees the value exists; absence would mean internal state corruption.
    const value = std.math.cast(u21, scalar) orelse unreachable;
    // zig-audit: acknowledge catch_unreachable
    // reason: The destination and encoded value are already bounded to fit; failure would contradict the established capacity/value invariant.
    const length = std.unicode.utf8Encode(value, &encoded) catch unreachable;
    if (length > limit -| bytes.items.len) return error.LineTooLong;
    try bytes.appendSlice(allocator, encoded[0..length]);
}

fn appendCellTextBounded(
    allocator: std.mem.Allocator,
    bytes: *std.ArrayList(u8),
    cell: ScreenCell,
    external: []const u32,
    limit: usize,
) (std.mem.Allocator.Error || error{LineTooLong})!void {
    if (isCellContinuation(cell)) return;
    try appendScalarTextBounded(
        allocator,
        bytes,
        if (cell.codepoint == 0) ' ' else cell.codepoint,
        limit,
    );
    const direct_count = @min(@as(usize, cell.combining_len), cell.combining.len);
    for (cell.combining[0..direct_count]) |scalar|
        try appendScalarTextBounded(allocator, bytes, scalar, limit);
    for (external) |scalar|
        try appendScalarTextBounded(allocator, bytes, scalar, limit);
    std.debug.assert(direct_count + external.len == cell.combining_len);
}

fn scalarTextByteCount(scalar: u32) usize {
    var encoded: [4]u8 = undefined;
    // zig-audit: acknowledge orelse_unreachable
    // reason: The owner invariant established before this lookup guarantees the value exists; absence would mean internal state corruption.
    const value = std.math.cast(u21, scalar) orelse unreachable;
    // zig-audit: acknowledge catch_unreachable
    // reason: The destination and encoded value are already bounded to fit; failure would contradict the established capacity/value invariant.
    return std.unicode.utf8Encode(value, &encoded) catch unreachable;
}

fn cellTextByteCount(cell: ScreenCell, external: []const u32) usize {
    if (isCellContinuation(cell)) return 0;
    var count = scalarTextByteCount(if (cell.codepoint == 0) ' ' else cell.codepoint);
    const direct_count = @min(@as(usize, cell.combining_len), cell.combining.len);
    for (cell.combining[0..direct_count]) |scalar| {
        count = std.math.add(usize, count, scalarTextByteCount(scalar)) catch
            // zig-audit: acknowledge panic
            // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
            @panic("resident logical output byte count overflow");
    }
    for (external) |scalar| {
        count = std.math.add(usize, count, scalarTextByteCount(scalar)) catch
            // zig-audit: acknowledge panic
            // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
            @panic("resident logical output byte count overflow");
    }
    std.debug.assert(direct_count + external.len == cell.combining_len);
    return count;
}

fn retainedRowTextByteCount(screen: *const Screen, row: Screen.RetainedRow) usize {
    var count: usize = 0;
    const content_len = screen.retainedRowTextLen(row);
    const visible_cells = switch (row.source) {
        .visible => |visible| visible.cells,
        .history => null,
    };
    var scalars: [scalar_storage.maximum_scalars]u32 = undefined;
    var col: u16 = 0;
    while (col < content_len) : (col += 1) {
        var decoded: ScreenCell = undefined;
        const cell = if (visible_cells) |cells| &cells[col] else blk: {
            decoded = row.cellInfoAt(col);
            break :blk &decoded;
        };
        if (cell.x != 0 or cell.y != 0) continue;
        // One row has at most maxInt(u16) cells, so these byte increments are bounded.
        if (cell.codepoint < 0x80 and cell.combining_len == 0) {
            count += 1;
            continue;
        }
        const external = row.externalScalarsForCell(col, cell.*, &scalars);
        count = std.math.add(usize, count, cellTextByteCount(cell.*, external)) catch
            // zig-audit: acknowledge panic
            // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
            @panic("resident logical output byte count overflow");
    }
    return count;
}

fn openOutputLineByteCount(screen: *const Screen) usize {
    const range = screen.currentRetainedLineRange();
    var count: usize = if (range.start == 0 and screen.history_boundary_active)
        screen.history_boundary_total
    else
        0;
    var row_index = range.start;
    while (row_index < range.end) : (row_index += 1) {
        count = std.math.add(
            usize,
            count,
            retainedRowTextByteCount(screen, screen.retainedRowAt(row_index)),
            // zig-audit: acknowledge panic
            // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
        ) catch @panic("resident logical output byte count overflow");
    }
    return count;
}

/// Exact failures while copying one unfinished logical output line.
pub const CopyOpenOutputLineError = error{ OutOfMemory, LineTooLong };

// Appends one retained row to caller-owned bounded output.
fn appendRetainedRowTextBounded(
    allocator: std.mem.Allocator,
    bytes: *std.ArrayList(u8),
    screen: *const Screen,
    row: Screen.RetainedRow,
    limit: usize,
) CopyOpenOutputLineError!void {
    const content_len = screen.retainedRowTextLen(row);
    var scalars: [scalar_storage.maximum_scalars]u32 = undefined;
    var col: u16 = 0;
    while (col < content_len) : (col += 1) {
        const cell = row.cellInfoAt(col);
        try appendCellTextBounded(
            allocator,
            bytes,
            cell,
            row.externalScalarsForCell(col, cell, &scalars),
            limit,
        );
    }
}

/// Copies the current unfinished logical line into caller-owned storage.
pub fn copyOpenOutputLine(
    allocator: std.mem.Allocator,
    screen: *const Screen,
    limit: usize,
) CopyOpenOutputLineError![]u8 {
    var bytes = std.ArrayList(u8).empty;
    errdefer bytes.deinit(allocator);
    const range = screen.currentRetainedLineRange();
    if (range.start == 0 and screen.history_boundary_active) {
        if (screen.history_boundary_total > limit) return error.LineTooLong;
        std.debug.assert(screen.history_boundary_stored == screen.history_boundary_total);
        try bytes.appendSlice(
            allocator,
            screen.history_boundary_text.?[0..screen.history_boundary_stored],
        );
    }
    var row_index = range.start;
    while (row_index < range.end) : (row_index += 1) {
        try appendRetainedRowTextBounded(
            allocator,
            &bytes,
            screen,
            screen.retainedRowAt(row_index),
            limit,
        );
    }
    return bytes.toOwnedSlice(allocator);
}

// =============================================================================
// Cell rendition and semantic value model
// =============================================================================

fn decodeExtendedColor(
    operands: Screen.SgrOperands,
    idx: *u8,
) ?ScreenColor {
    const params = operands.values;
    const next = idx.* + 1;
    if (next >= params.len) return null;
    const mode = params[idxOf(next)];
    if (operands.colonAfter(idx.*)) return decodeColonColor(operands, idx, mode);
    if (mode == 6) {
        // RGBA is colon-only. Retire the unsupported semicolon group
        // without letting a colon suffix become ordinary SGR setters.
        // When the mode itself starts a colon group, its end is explicit;
        // otherwise consume up to four channel operands and their tail.
        var end: u8 = if (operands.colonAfter(next))
            next
        else
            @intCast(@min(@as(usize, idx.*) + 5, params.len - 1));
        while (end + 1 < params.len and operands.colonAfter(end)) end += 1;
        idx.* = end;
        return null;
    }
    if (mode == 5) {
        if (idx.* + 2 >= params.len) {
            idx.* = @intCast(params.len - 1);
            return null;
        }
        idx.* += 2;
        return .indexed(clampByte(params[idxOf(idx.*)]));
    }
    if (mode == 2) {
        if (idx.* + 4 >= params.len) {
            idx.* = @intCast(params.len - 1);
            return null;
        }
        idx.* += 4;
        return ScreenColor.rgb(.{
            .r = clampByte(params[idxOf(idx.* - 2)]),
            .g = clampByte(params[idxOf(idx.* - 1)]),
            .b = clampByte(params[idxOf(idx.*)]),
        });
    }
    idx.* += 1;
    return null;
}

// Decodes one colon-delimited color group and consumes every owned subparameter.
fn decodeColonColor(
    operands: Screen.SgrOperands,
    idx: *u8,
    mode: i32,
) ?ScreenColor {
    const params = operands.values;
    var end = idx.*;
    while (end + 1 < params.len and operands.colonAfter(end)) end += 1;
    defer idx.* = end;

    const count = end - idx.* + 1;
    if (mode == 5) {
        if (count < 3) return null;
        return .indexed(clampByte(params[idxOf(idx.* + 2)]));
    }
    if (mode == 6) {
        // Selector and mode, optional numeric/empty colorspace, then
        // exactly four present byte-valued components. A final colon
        // with no following retained parameter is also incomplete.
        if ((count != 6 and count != 7) or operands.colonAfter(end)) return null;
        const red = idx.* + if (count == 6) @as(u8, 2) else 3;
        const missing = (@as(u32, 0xf) << @as(u5, @intCast(red))) & operands.omitted;
        if (missing != 0) return null;
        var channels: [4]u8 = undefined;
        for (&channels, 0..) |*channel, i| {
            const value = params[@as(usize, red) + i];
            if (value < 0 or value > 255) return null;
            channel.* = @intCast(value);
        }
        return ScreenColor.rgba(.{ .r = channels[0], .g = channels[1], .b = channels[2], .a = channels[3] });
    }
    if (mode != 2 or count < 5) return null;

    // Five fields are the widespread 2:R:G:B form. Six or more carry a
    // color-space field before RGB; unsupported trailing tolerance fields are ignored.
    const red = idx.* + if (count == 5) @as(u8, 2) else 3;
    if (red + 2 > end) return null;
    return ScreenColor.rgb(.{
        .r = clampByte(params[idxOf(red)]),
        .g = clampByte(params[idxOf(red + 1)]),
        .b = clampByte(params[idxOf(red + 2)]),
    });
}

fn idxOf(value: u8) usize {
    return @intCast(value);
}

fn clampByte(value: i32) u8 {
    return @intCast(@max(0, @min(255, value)));
}

fn screenAnsi16Color(idx: u8) ScreenColor {
    return switch (idx) {
        0...15 => .indexed(idx),
        else => initial_cell_attrs.fg,
    };
}

const ScreenUnderlineStyle = cell_values.UnderlineStyle;
const ScreenBaseline = cell_values.Baseline;
/// Distinguishes ISO guarded areas from DEC selective-erase protection.
pub const ScreenProtection = cell_values.Protection;
/// Uses the canonical complete terminal-cell attribute value.
pub const ScreenCellAttrs = cell_values.CellAttrs;
const ScreenCell = cell_values.Cell;

fn sidecarCount(cell: ScreenCell) usize {
    return @as(usize, cell.combining_len) -| (scalar_storage.inline_scalars - 1);
}

// Retains the complete bounded graphic cluster consumed by REP.
const LastGraphic = struct {
    codepoint: u21,
    width: u8 = 1,
    combining_len: u8 = 0,
    combining: [scalar_storage.maximum_scalars - 1]u21 =
        @splat(0),
};

fn isCellContinuation(cell: ScreenCell) bool {
    return cell_values.isContinuation(cell);
}

fn isSemanticWideLead(cell: ScreenCell) bool {
    return cell_values.isSemanticWideLead(cell);
}

fn isSemanticWideCell(cell: ScreenCell) bool {
    return cell_values.isSemanticWideCell(cell);
}

const initial_cell_attrs = cell_values.default_attrs;
const blank_cell = cell_values.blank;

// =============================================================================
// Unicode cell and projected-history proofs
// =============================================================================

test "screen retains twenty four scalars and REP owns an independent copy" {
    var screen = try Screen.initWithCells(std.testing.allocator, 1, 4);
    defer screen.deinit(std.testing.allocator);
    screen.writeCell('a');
    var scalar_value: u21 = 0x0300;
    while (scalar_value < 0x0300 + 23) : (scalar_value += 1)
        screen.writeCell(scalar_value);

    var first_storage: [scalar_storage.maximum_scalars]u32 = undefined;
    const first = screen.cellScalarsAt(0, 0, &first_storage);
    try std.testing.expectEqual(@as(usize, 24), first.len);
    try std.testing.expectEqual(@as(u32, 'a'), first[0]);
    for (first[1..], 0x0300..) |value, expected|
        try std.testing.expectEqual(@as(u32, @intCast(expected)), value);

    const before = screen.cellInfoAt(0, 0);
    const before_tail = screen.scalars.?.ranges[0];
    screen.writeCell(0x0317);
    try std.testing.expectEqualDeep(before, screen.cellInfoAt(0, 0));
    try std.testing.expectEqual(before_tail, screen.scalars.?.ranges[0]);

    try std.testing.expect(screen.repeatPreceding(1));
    var repeated_storage: [scalar_storage.maximum_scalars]u32 = undefined;
    const repeated = screen.cellScalarsAt(0, 1, &repeated_storage);
    try std.testing.expectEqualSlices(u32, first, repeated);
    try std.testing.expect(screen.scalars.?.ranges[0] != screen.scalars.?.ranges[1]);
}

test "Unicode 17 semantic width owns canonical lead and continuation cells" {
    var screen = try Screen.initWithCells(std.testing.allocator, 2, 4);
    defer screen.deinit(std.testing.allocator);

    screen.writeCell(0x754c);
    try std.testing.expectEqual(@as(u32, 0x754c), screen.cells.?[0].codepoint);
    try std.testing.expectEqual(@as(u8, 2), screen.cells.?[0].width);
    try std.testing.expectEqual(@as(u32, 0), screen.cells.?[1].codepoint);
    try std.testing.expectEqual(@as(u8, 0), screen.cells.?[1].combining_len);
    try std.testing.expectEqual(@as(u8, 2), screen.cells.?[1].width);
    try std.testing.expectEqual(@as(u8, 1), screen.cells.?[1].x);
    try std.testing.expectEqual(@as(u16, 2), screen.cursor.col);

    screen.writeCell('a');
    try std.testing.expectEqual(@as(u32, 'a'), screen.cells.?[2].codepoint);
    try std.testing.expectEqual(@as(u8, 1), screen.cells.?[2].width);
}

test "Unicode 17 grapheme transitions admit zero width scalars exactly" {
    var screen = try Screen.initWithCells(std.testing.allocator, 1, 4);
    defer screen.deinit(std.testing.allocator);

    screen.writeCell('a');
    screen.writeCell(0x0301);
    var scalars: [scalar_storage.maximum_scalars]u32 = undefined;
    try std.testing.expectEqualSlices(
        u32,
        &.{ 'a', 0x0301 },
        screen.cellScalarsAt(0, 0, &scalars),
    );
    const before = screen.cells.?[0];
    screen.writeCell(0x200b);
    try std.testing.expectEqualDeep(before, screen.cells.?[0]);
    try std.testing.expectEqual(@as(u16, 1), screen.cursor.col);
}

test "Unicode 17 variation selectors transactionally change emoji occupancy" {
    var screen = try Screen.initWithCells(std.testing.allocator, 1, 4);
    defer screen.deinit(std.testing.allocator);

    screen.writeCell(0x263a);
    try std.testing.expectEqual(@as(u8, 1), screen.cells.?[0].width);
    screen.writeCell(0xfe0f);
    try std.testing.expectEqual(@as(u8, 2), screen.cells.?[0].width);
    try std.testing.expect(screen.cells.?[0].semantic_width);
    try std.testing.expectEqual(@as(u8, 1), screen.cells.?[1].x);
    try std.testing.expectEqual(@as(u16, 2), screen.cursor.col);

    screen.writeCell(0xfe0e);
    try std.testing.expectEqual(@as(u8, 2), screen.cells.?[0].width);

    screen.clearVisibleCells();
    screen.cursor.setPositionByClient(0, 0);
    screen.writeCell(0x1f610);
    screen.writeCell(0xfe0e);
    try std.testing.expectEqual(@as(u8, 1), screen.cells.?[0].width);
    try std.testing.expectEqualDeep(blank_cell, screen.cells.?[1]);
    try std.testing.expectEqual(@as(u16, 1), screen.cursor.col);

    screen.clearVisibleCells();
    screen.cursor.setPositionByClient(0, 0);
    screen.writeCell(0x25b6);
    screen.writeCell(0xfe0f);
    screen.writeCell(0xfe0e);
    try std.testing.expectEqual(@as(u8, 2), screen.cells.?[0].width);
}

test "VS16 interior widening releases displaced single-cell scalar ownership" {
    var screen = try Screen.initWithCells(std.testing.allocator, 1, 6);
    defer screen.deinit(std.testing.allocator);

    screen.cursor.setPositionByClient(0, 1);
    screen.writeCell('x');
    for ([_]u21{ 0x0300, 0x0301, 0x0302, 0x0303 }) |cp| screen.writeCell(cp);
    try std.testing.expect(screen.scalars.?.ranges[1] != .none);
    screen.cursor.setPositionByClient(0, 3);
    screen.writeCell('R');

    screen.cursor.setPositionByClient(0, 0);
    screen.writeCell(0x26a0);
    screen.writeCell(0xfe0f);

    try std.testing.expectEqual(@as(u32, 0x26a0), screen.cells.?[0].codepoint);
    try std.testing.expectEqual(@as(u8, 2), screen.cells.?[0].width);
    try std.testing.expectEqual(@as(u8, 2), screen.cells.?[1].width);
    try std.testing.expectEqual(@as(u8, 1), screen.cells.?[1].x);
    try std.testing.expectEqual(scalar_storage.Range.none, screen.scalars.?.ranges[1]);
    try std.testing.expectEqual(@as(u32, 'R'), screen.cells.?[3].codepoint);
    try std.testing.expectEqual(@as(u16, 2), screen.cursor.col);
    var accepted: [scalar_storage.maximum_scalars]u32 = undefined;
    try std.testing.expectEqualSlices(u32, &.{ 0x26a0, 0xfe0f }, screen.cellScalarsAt(0, 0, &accepted));
}

test "VS16 interior widening clears a protected multicell neighbor" {
    var screen = try Screen.initWithCells(std.testing.allocator, 1, 6);
    defer screen.deinit(std.testing.allocator);

    screen.cursor.setPositionByClient(0, 1);
    screen.writeCell(0x754c);
    screen.cells.?[1].attrs.protected = .iso;
    screen.cells.?[2].attrs.protected = .iso;

    screen.cursor.setPositionByClient(0, 0);
    screen.writeCell(0x26a0);
    screen.writeCell(0xfe0f);

    try std.testing.expectEqual(@as(u32, 0x26a0), screen.cells.?[0].codepoint);
    try std.testing.expectEqual(@as(u8, 2), screen.cells.?[0].width);
    try std.testing.expectEqual(@as(u8, 1), screen.cells.?[1].x);
    try std.testing.expectEqualDeep(blank_cell, screen.cells.?[2]);
    try std.testing.expectEqual(@as(u16, 2), screen.cursor.col);
}

test "Unicode 17 presentation widening relocates the last-column cluster" {
    var screen = try Screen.initWithCells(std.testing.allocator, 2, 3);
    defer screen.deinit(std.testing.allocator);
    screen.writeCell('*');
    screen.writeCell(0xfe0f);
    screen.writeCell('*');
    screen.writeCell(0xfe0f);

    try std.testing.expectEqual(@as(u8, 2), screen.cells.?[0].width);
    try std.testing.expectEqualDeep(blank_cell, screen.cells.?[2]);
    try std.testing.expectEqual(@as(u32, '*'), screen.cells.?[3].codepoint);
    try std.testing.expectEqual(@as(u8, 2), screen.cells.?[3].width);
    try std.testing.expect(screen.cells.?[3].semantic_width);
    try std.testing.expectEqual(@as(u8, 1), screen.cells.?[4].x);
    try std.testing.expectEqual(@as(u16, 1), screen.cursor.row);
    try std.testing.expectEqual(@as(u16, 2), screen.cursor.col);
}

test "VS16 right-edge relocation without autowrap preserves exact ownership" {
    var screen = try Screen.initWithCellsAndHistory(
        std.testing.allocator,
        2,
        4,
        2,
    );
    defer screen.deinit(std.testing.allocator);
    screen.auto_wrap = false;

    const destination: usize = 2;
    var outgoing_tail: [scalar_storage.maximum_tail_scalars]u32 = undefined;
    for (&outgoing_tail, 0..) |*scalar, index|
        scalar.* = 0x0400 + @as(u32, @intCast(index));
    try screen.scalars.?.set(destination, 0, &outgoing_tail);
    var outgoing = blank_cell;
    outgoing.codepoint = 'x';
    outgoing.combining = .{ 0x0300, 0x0301, 0x0302 };
    outgoing.combining_len = scalar_storage.maximum_scalars - 1;
    outgoing.attrs.protected = .iso;
    screen.cells.?[destination] = outgoing;

    screen.cursor.setPositionByClient(0, 3);
    screen.writeCell(0x263a);
    screen.writeCell(0xfe0f);

    try std.testing.expectEqual(@as(u32, 0x263a), screen.cells.?[2].codepoint);
    try std.testing.expectEqual(@as(u8, 2), screen.cells.?[2].width);
    try std.testing.expect(screen.cells.?[2].semantic_width);
    try std.testing.expectEqual(@as(u8, 1), screen.cells.?[3].x);
    try std.testing.expect(screen.cells.?[3].semantic_width);
    var accepted: [scalar_storage.maximum_scalars]u32 = undefined;
    try std.testing.expectEqualSlices(
        u32,
        &.{ 0x263a, 0xfe0f },
        screen.cellScalarsAt(0, 2, &accepted),
    );
    try std.testing.expectEqual(scalar_storage.Range.none, screen.scalars.?.ranges[3]);
    try std.testing.expectEqual(@as(u16, 0), screen.cursor.row);
    try std.testing.expectEqual(@as(u16, 3), screen.cursor.col);
    try std.testing.expect(!screen.wrap_pending);
    try std.testing.expectEqual(@as(u32, 0), screen.historyCount());
    try std.testing.expect(!screen.rowWrapped(0));
}

test "VS16 non-wrapping relocation clears protected OSC 66 ownership" {
    var screen = try Screen.initWithCells(std.testing.allocator, 2, 4);
    defer screen.deinit(std.testing.allocator);
    screen.auto_wrap = false;

    var osc_lead = blank_cell;
    osc_lead.codepoint = 'o';
    osc_lead.height = 2;
    osc_lead.attrs.protected = .iso;
    screen.cells.?[2] = osc_lead;
    var osc_continuation = blank_cell;
    osc_continuation.height = 2;
    osc_continuation.y = 1;
    osc_continuation.attrs.protected = .iso;
    screen.cells.?[6] = osc_continuation;

    screen.cursor.setPositionByClient(0, 3);
    screen.writeCell(0x263a);
    screen.writeCell(0xfe0f);

    try std.testing.expectEqual(@as(u32, 0x263a), screen.cells.?[2].codepoint);
    try std.testing.expect(screen.cells.?[2].semantic_width);
    try std.testing.expectEqual(@as(u8, 1), screen.cells.?[3].x);
    try std.testing.expectEqualDeep(blank_cell, screen.cells.?[6]);
    try std.testing.expectEqual(@as(u16, 0), screen.cursor.row);
    try std.testing.expectEqual(@as(u16, 3), screen.cursor.col);
    try std.testing.expect(!screen.wrap_pending);
}

test "VS16 wrapping relocation clears destination scalar and OSC 66 ownership" {
    var screen = try Screen.initWithCellsAndHistory(
        std.testing.allocator,
        2,
        4,
        2,
    );
    defer screen.deinit(std.testing.allocator);

    const destination = screen.rowStart(1);
    var outgoing_tail: [scalar_storage.maximum_tail_scalars]u32 = undefined;
    for (&outgoing_tail, 0..) |*value, index|
        value.* = 0x0400 + @as(u32, @intCast(index));
    try screen.scalars.?.set(destination, 0, &outgoing_tail);
    var outgoing = blank_cell;
    outgoing.codepoint = 'x';
    outgoing.combining = .{ 0x0300, 0x0301, 0x0302 };
    outgoing.combining_len = scalar_storage.maximum_scalars - 1;
    outgoing.attrs.protected = .iso;
    screen.cells.?[@intCast(destination)] = outgoing;
    var osc_lead = blank_cell;
    osc_lead.codepoint = 'o';
    osc_lead.width = 2;
    osc_lead.attrs.protected = .iso;
    screen.cells.?[@intCast(destination + 1)] = osc_lead;
    var osc_continuation = blank_cell;
    osc_continuation.width = 2;
    osc_continuation.x = 1;
    osc_continuation.attrs.protected = .iso;
    screen.cells.?[@intCast(destination + 2)] = osc_continuation;

    screen.cursor.setPositionByClient(0, 3);
    screen.writeCell(0x263a);
    screen.writeCell(0xfe0f);

    try std.testing.expectEqual(@as(u32, 0x263a), screen.cells.?[@intCast(destination)].codepoint);
    try std.testing.expect(screen.cells.?[@intCast(destination)].semantic_width);
    try std.testing.expectEqual(@as(u8, 1), screen.cells.?[@intCast(destination + 1)].x);
    try std.testing.expectEqualDeep(blank_cell, screen.cells.?[@intCast(destination + 2)]);
    var accepted: [scalar_storage.maximum_scalars]u32 = undefined;
    try std.testing.expectEqualSlices(
        u32,
        &.{ 0x263a, 0xfe0f },
        screen.cellScalarsAt(1, 0, &accepted),
    );
    try std.testing.expectEqual(scalar_storage.Range.none, screen.scalars.?.ranges[3]);
    try std.testing.expectEqual(scalar_storage.Range.none, screen.scalars.?.ranges[destination + 1]);
    try std.testing.expectEqual(scalar_storage.Range.none, screen.scalars.?.ranges[destination + 2]);
    try std.testing.expect(screen.rowWrapped(0));
    try std.testing.expectEqual(@as(u16, 1), screen.cursor.row);
    try std.testing.expectEqual(@as(u16, 2), screen.cursor.col);
    try std.testing.expectEqual(@as(u32, 0), screen.historyCount());
}

test "VS16 semantic width survives history restoration reflow and resize" {
    var screen = try Screen.initWithCellsAndHistory(
        std.testing.allocator,
        2,
        4,
        4,
    );
    defer screen.deinit(std.testing.allocator);
    screen.writeCell(0x263a);
    screen.writeCell(0xfe0f);
    screen.cursor.setColByClient(0);
    screen.lineFeed();
    screen.lineFeed();

    try std.testing.expectEqual(@as(u8, 2), screen.historyCellAt(0, 0).width);
    try std.testing.expect(screen.historyCellAt(0, 0).semantic_width);
    try std.testing.expect(screen.scrollDownFromHistory(1).changed);
    var lead: usize = 0;
    while (lead < screen.cells.?.len and screen.cells.?[lead].codepoint != 0x263a) : (lead += 1) {}
    try std.testing.expect(lead < screen.cells.?.len);
    try std.testing.expect(screen.cells.?[lead].semantic_width);
    try screen.resize(std.testing.allocator, 3, 3);
    lead = 0;
    while (lead < screen.cells.?.len and screen.cells.?[lead].codepoint != 0x263a) : (lead += 1) {}
    try std.testing.expect(lead + 1 < screen.cells.?.len);
    try std.testing.expectEqual(@as(u8, 2), screen.cells.?[lead].width);
    try std.testing.expect(screen.cells.?[lead].semantic_width);
    try std.testing.expectEqual(@as(u8, 1), screen.cells.?[lead + 1].x);
    var accepted: [scalar_storage.maximum_scalars]u32 = undefined;
    try std.testing.expectEqualSlices(
        u32,
        &.{ 0x263a, 0xfe0f },
        screen.cellScalarsAt(
            @intCast(lead / screen.cols),
            @intCast(lead % screen.cols),
            &accepted,
        ),
    );
}

test "REP preserves Unicode semantic occupancy independently" {
    var screen = try Screen.initWithCells(std.testing.allocator, 1, 4);
    defer screen.deinit(std.testing.allocator);
    screen.writeCell(0x754c);
    try std.testing.expect(screen.repeatPreceding(1));

    try std.testing.expectEqual(@as(u32, 0x754c), screen.cells.?[2].codepoint);
    try std.testing.expectEqual(@as(u8, 2), screen.cells.?[2].width);
    try std.testing.expectEqual(@as(u32, 0), screen.cells.?[3].codepoint);
    try std.testing.expectEqual(@as(u8, 1), screen.cells.?[3].x);

    screen.clearVisibleCells();
    screen.cursor.setPositionByClient(0, 0);
    screen.writeCell('a');
    try std.testing.expect(screen.repeatPreceding(1));
    try std.testing.expect(!screen.cells.?[1].semantic_width);
}

test "Unicode semantic occupancy and scalars survive history restoration" {
    var screen = try Screen.initWithCellsAndHistory(
        std.testing.allocator,
        2,
        4,
        4,
    );
    defer screen.deinit(std.testing.allocator);
    screen.writeCell(0x754c);
    screen.cursor.setColByClient(0);
    screen.lineFeed();
    screen.lineFeed();

    try std.testing.expectEqual(@as(u32, 1), screen.historyCount());
    try std.testing.expectEqual(@as(u8, 2), screen.historyCellAt(0, 0).width);
    try std.testing.expectEqual(@as(u8, 1), screen.historyCellAt(0, 1).x);
    try std.testing.expect(screen.scrollDownFromHistory(1).changed);
    try std.testing.expectEqual(@as(u32, 0x754c), screen.cellInfoAt(0, 0).codepoint);
    try std.testing.expectEqual(@as(u8, 2), screen.cellInfoAt(0, 0).width);
    try std.testing.expectEqual(@as(u8, 1), screen.cellInfoAt(0, 1).x);
}

test "Unicode semantic occupancy reflows without splitting a wide cluster" {
    var screen = try Screen.initWithCells(std.testing.allocator, 2, 4);
    defer screen.deinit(std.testing.allocator);
    screen.writeText("aa");
    screen.writeCell(0x754c);
    var scalar_value: u21 = 0x0300;
    while (scalar_value < 0x0300 + 23) : (scalar_value += 1)
        screen.writeCell(scalar_value);

    try screen.resize(std.testing.allocator, 3, 3);
    try std.testing.expectEqual(@as(u32, 'a'), screen.cellInfoAt(0, 0).codepoint);
    try std.testing.expectEqual(@as(u32, 'a'), screen.cellInfoAt(0, 1).codepoint);
    try std.testing.expectEqualDeep(blank_cell, screen.cellInfoAt(0, 2));
    try std.testing.expectEqual(@as(u32, 0x754c), screen.cellInfoAt(1, 0).codepoint);
    try std.testing.expectEqual(@as(u8, 2), screen.cellInfoAt(1, 0).width);
    try std.testing.expectEqual(@as(u8, 1), screen.cellInfoAt(1, 1).x);
    var scalars: [scalar_storage.maximum_scalars]u32 = undefined;
    try std.testing.expectEqual(
        @as(usize, scalar_storage.maximum_scalars),
        screen.cellScalarsAt(1, 0, &scalars).len,
    );
}

test "one-column resize transactionally omits unrepresentable semantic widths" {
    var screen = try oneColumnOmissionFixture();
    defer screen.deinit(std.testing.allocator);

    const cells_before = try std.testing.allocator.dupe(ScreenCell, screen.cells.?);
    defer std.testing.allocator.free(cells_before);
    const ranges_before = try std.testing.allocator.dupe(
        scalar_storage.Range,
        screen.scalars.?.ranges,
    );
    defer std.testing.allocator.free(ranges_before);
    const pages_before = try std.testing.allocator.dupe(
        u8,
        std.mem.sliceAsBytes(screen.scalars.?.pages),
    );
    defer std.testing.allocator.free(pages_before);
    const history_before = try copyProjectedHistory(std.testing.allocator, &screen);
    defer std.testing.allocator.free(history_before);
    const cursor_before = screen.cursor;
    const history_count_before = screen.historyCount();

    var discarded = try screen.prepareResize(std.testing.allocator, 4, 1);
    try std.testing.expectEqualSlices(ScreenCell, cells_before, screen.cells.?);
    try std.testing.expectEqualSlices(
        scalar_storage.Range,
        ranges_before,
        screen.scalars.?.ranges,
    );
    try std.testing.expectEqualSlices(
        u8,
        pages_before,
        std.mem.sliceAsBytes(screen.scalars.?.pages),
    );
    const history_after_discard = try copyProjectedHistory(std.testing.allocator, &screen);
    defer std.testing.allocator.free(history_after_discard);
    try std.testing.expectEqualSlices(ScreenCell, history_before, history_after_discard);
    try std.testing.expectEqualDeep(cursor_before, screen.cursor);
    try std.testing.expectEqual(history_count_before, screen.historyCount());
    discarded.deinit(std.testing.allocator);

    var replacement = try screen.prepareResize(std.testing.allocator, 4, 1);
    std.mem.swap(Screen, &screen, &replacement);
    replacement.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 1), screen.cols);
    try std.testing.expect(screen.cursor.col < screen.cols);
    try std.testing.expect(!containsCodepoint(&screen, 0x754c));
    try std.testing.expect(!containsCodepoint(&screen, 0x8a9e));
    try std.testing.expect(containsCodepoint(&screen, 'A'));
    try std.testing.expect(containsCodepoint(&screen, 'B'));
    for (screen.cells.?, 0..) |cell, index| {
        const retained = try screen.scalars.?.validate(index, cell.combining_len);
        try std.testing.expectEqual(sidecarCount(cell), retained);
    }
    var logical_row: u32 = 0;
    while (logical_row < screen.historyCount()) : (logical_row += 1) {
        const recency = screen.historyCount() - 1 - logical_row;
        var col: u16 = 0;
        while (col < screen.cols) : (col += 1) {
            const cell = screen.historyCellAt(recency, col);
            var retained: [scalar_storage.maximum_scalars]u32 = undefined;
            const sequence = screen.historyCellScalarsAt(recency, col, &retained);
            if (cell.codepoint == 0) {
                try std.testing.expectEqual(@as(usize, 0), sequence.len);
                continue;
            }
            try std.testing.expectEqual(
                @as(usize, 1) + @as(usize, cell.combining_len),
                sequence.len,
            );
            const direct = @min(@as(usize, cell.combining_len), cell.combining.len);
            try std.testing.expectEqual(
                sidecarCount(cell),
                sequence.len - @as(usize, 1) - direct,
            );
        }
    }

    try screen.resize(std.testing.allocator, 4, 4);
    try std.testing.expect(!containsCodepoint(&screen, 0x754c));
    try std.testing.expect(!containsCodepoint(&screen, 0x8a9e));
}

test "one-column omission releases every failed prepared resize candidate" {
    const backing_bytes = try std.testing.allocator.alloc(
        u8,
        Screen.retained_output_bytes_max * 4,
    );
    defer std.testing.allocator.free(backing_bytes);
    var deterministic = std.heap.FixedBufferAllocator.init(backing_bytes);
    try std.testing.checkAllAllocationFailures(
        deterministic.allocator(),
        oneColumnOmissionAllocation,
        .{},
    );
}

fn oneColumnOmissionAllocation(allocator: std.mem.Allocator) !void {
    var screen = try oneColumnOmissionFixture();
    defer screen.deinit(std.testing.allocator);
    const cells_before = try std.testing.allocator.dupe(ScreenCell, screen.cells.?);
    defer std.testing.allocator.free(cells_before);
    const ranges_before = try std.testing.allocator.dupe(
        scalar_storage.Range,
        screen.scalars.?.ranges,
    );
    defer std.testing.allocator.free(ranges_before);
    const pages_before = try std.testing.allocator.dupe(
        u8,
        std.mem.sliceAsBytes(screen.scalars.?.pages),
    );
    defer std.testing.allocator.free(pages_before);
    const cursor_before = screen.cursor;
    const history_count_before = screen.historyCount();

    var candidate = screen.prepareResize(allocator, 4, 1) catch |err| {
        try std.testing.expectEqualSlices(ScreenCell, cells_before, screen.cells.?);
        try std.testing.expectEqualSlices(
            scalar_storage.Range,
            ranges_before,
            screen.scalars.?.ranges,
        );
        try std.testing.expectEqualSlices(
            u8,
            pages_before,
            std.mem.sliceAsBytes(screen.scalars.?.pages),
        );
        try std.testing.expectEqualDeep(cursor_before, screen.cursor);
        try std.testing.expectEqual(history_count_before, screen.historyCount());
        return err;
    };
    candidate.deinit(allocator);
}

fn oneColumnOmissionFixture() !Screen {
    var screen = try Screen.initWithCellsAndHistory(
        std.testing.allocator,
        2,
        4,
        4,
    );
    errdefer screen.deinit(std.testing.allocator);
    screen.writeCell(0x8a9e);
    screen.writeCell('H');
    screen.cursor.setColByClient(0);
    screen.lineFeed();
    screen.lineFeed();
    screen.writeCell('A');
    screen.writeCell(0x754c);
    var scalar: u21 = 0x0300;
    while (scalar < 0x0300 + 23) : (scalar += 1)
        screen.writeCell(scalar);
    screen.writeCell('B');
    return screen;
}

fn copyProjectedHistory(
    allocator: std.mem.Allocator,
    screen: *const Screen,
) std.mem.Allocator.Error![]ScreenCell {
    const cell_count = @as(usize, screen.historyCount()) * screen.cols;
    const result = try allocator.alloc(ScreenCell, cell_count);
    var logical_row: u32 = 0;
    while (logical_row < screen.historyCount()) : (logical_row += 1) {
        const destination = @as(usize, logical_row) * screen.cols;
        const recency = screen.historyCount() - 1 - logical_row;
        var col: u16 = 0;
        while (col < screen.cols) : (col += 1)
            result[destination + col] = screen.historyCellAt(recency, col);
    }
    return result;
}

fn containsCodepoint(screen: *const Screen, codepoint: u32) bool {
    for (screen.cells orelse &.{}) |cell|
        if (cell.codepoint == codepoint) return true;
    var logical_row: u32 = 0;
    while (logical_row < screen.historyCount()) : (logical_row += 1) {
        const recency = screen.historyCount() - 1 - logical_row;
        var col: u16 = 0;
        while (col < screen.cols) : (col += 1)
            if (screen.historyCellAt(recency, col).codepoint == codepoint) return true;
    }
    return false;
}

test "Unicode scalar pressure preserves wide occupancy and terminal state" {
    var screen = try Screen.initWithCells(std.testing.allocator, 1, 3);
    defer screen.deinit(std.testing.allocator);
    screen.writeCell(0x754c);
    var scalar_value: u21 = 0x0300;
    while (scalar_value < 0x0300 + 23) : (scalar_value += 1)
        screen.writeCell(scalar_value);

    const cells_before = try std.testing.allocator.dupe(
        ScreenCell,
        screen.cells.?,
    );
    defer std.testing.allocator.free(cells_before);
    const cursor_before = screen.cursor;
    const wrap_before = screen.wrap_pending;
    const graphic_before = screen.last_graphic;
    const ranges_before = try std.testing.allocator.dupe(
        scalar_storage.Range,
        screen.scalars.?.ranges,
    );
    defer std.testing.allocator.free(ranges_before);
    const pages_before = try std.testing.allocator.dupe(
        u8,
        std.mem.sliceAsBytes(screen.scalars.?.pages),
    );
    defer std.testing.allocator.free(pages_before);

    screen.writeCell(0x0317);
    try std.testing.expectEqualSlices(ScreenCell, cells_before, screen.cells.?);
    try std.testing.expectEqualDeep(cursor_before, screen.cursor);
    try std.testing.expectEqual(wrap_before, screen.wrap_pending);
    try std.testing.expectEqualDeep(graphic_before, screen.last_graphic);
    try std.testing.expectEqualSlices(
        scalar_storage.Range,
        ranges_before,
        screen.scalars.?.ranges,
    );
    try std.testing.expectEqualSlices(
        u8,
        pages_before,
        std.mem.sliceAsBytes(screen.scalars.?.pages),
    );
}

test "printable ASCII fast owner falls back without mutation on pending wrap" {
    var screen = try Screen.initWithCells(std.testing.allocator, 1, 2);
    defer screen.deinit(std.testing.allocator);
    screen.writeText("ab");
    const cells_before = try std.testing.allocator.dupe(ScreenCell, screen.cells.?);
    defer std.testing.allocator.free(cells_before);
    const cursor_before = screen.cursor;
    const graphic_before = screen.last_graphic;
    const wrap_before = screen.wrap_pending;
    try std.testing.expect(!screen.tryWritePlainAscii('c'));
    try std.testing.expectEqualSlices(ScreenCell, cells_before, screen.cells.?);
    try std.testing.expectEqualDeep(cursor_before, screen.cursor);
    try std.testing.expectEqualDeep(graphic_before, screen.last_graphic);
    try std.testing.expectEqual(wrap_before, screen.wrap_pending);
}

test "printable ASCII fast owner resets REP combining length without clearing dead storage" {
    var screen = try Screen.initWithCells(std.testing.allocator, 1, 4);
    defer screen.deinit(std.testing.allocator);
    screen.writeCell('a');
    screen.writeCell(0x0300);
    try std.testing.expectEqual(@as(u8, 1), screen.last_graphic.?.combining_len);

    try std.testing.expect(screen.tryWritePlainAscii('B'));
    try std.testing.expectEqual(@as(u8, 0), screen.last_graphic.?.combining_len);
    try std.testing.expect(screen.repeatPreceding(1));
    try std.testing.expectEqual(@as(u21, 'B'), screen.cellAt(0, 1));
    try std.testing.expectEqual(@as(u21, 'B'), screen.cellAt(0, 2));
    var scalars: [scalar_storage.maximum_scalars]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 1), screen.cellScalarsAt(0, 2, &scalars).len);
}

test "REP reports no preceding graphic separately from scalar pressure" {
    var empty = try Screen.initWithCells(std.testing.allocator, 1, 1);
    defer empty.deinit(std.testing.allocator);
    try std.testing.expect(!empty.repeatPreceding(1));
    try std.testing.expect(empty.last_graphic == null);

    const cols: u16 = 102;
    var pressured = try Screen.initWithCells(
        std.testing.allocator,
        1,
        cols,
    );
    defer pressured.deinit(std.testing.allocator);
    pressured.writeCell('a');
    var scalar_value: u21 = 0x0300;
    while (scalar_value < 0x0300 + 23) : (scalar_value += 1)
        pressured.writeCell(scalar_value);
    try std.testing.expect(pressured.last_graphic != null);

    var tail: [scalar_storage.maximum_tail_scalars]u32 = undefined;
    for (&tail, 0..) |*scalar, index|
        scalar.* = 0x0400 + @as(u32, @intCast(index));
    var cell: usize = 1;
    while (cell < cols) : (cell += 1) {
        try pressured.scalars.?.set(cell, 0, &tail);
        pressured.cells.?[cell] = .{
            .codepoint = 'b',
            .combining_len = scalar_storage.maximum_scalars - 1,
            .combining = .{ 0x0400, 0x0401, 0x0402 },
            .attrs = initial_cell_attrs,
        };
    }

    const cells_before = try std.testing.allocator.dupe(
        ScreenCell,
        pressured.cells.?,
    );
    defer std.testing.allocator.free(cells_before);
    const ranges_before = try std.testing.allocator.dupe(
        scalar_storage.Range,
        pressured.scalars.?.ranges,
    );
    defer std.testing.allocator.free(ranges_before);
    const pages_before = try std.testing.allocator.dupe(
        u8,
        std.mem.sliceAsBytes(pressured.scalars.?.pages),
    );
    defer std.testing.allocator.free(pages_before);
    const cursor_before = pressured.cursor;
    const wrap_before = pressured.wrap_pending;
    const graphic_before = pressured.last_graphic;
    try std.testing.expect(!pressured.repeatPreceding(1));
    try std.testing.expectEqualSlices(ScreenCell, cells_before, pressured.cells.?);
    try std.testing.expectEqualSlices(
        scalar_storage.Range,
        ranges_before,
        pressured.scalars.?.ranges,
    );
    try std.testing.expectEqualSlices(
        u8,
        pages_before,
        std.mem.sliceAsBytes(pressured.scalars.?.pages),
    );
    try std.testing.expectEqualDeep(cursor_before, pressured.cursor);
    try std.testing.expectEqual(wrap_before, pressured.wrap_pending);
    try std.testing.expectEqualDeep(graphic_before, pressured.last_graphic);
}

test "first projected admission ignores untouched future slots" {
    const backing = try std.heap.page_allocator.alloc(u8, 3 * 1024 * 1024);
    defer std.heap.page_allocator.free(backing);
    @memset(backing, 0xa5);
    var fixed = std.heap.FixedBufferAllocator.init(backing);
    const allocator = fixed.allocator();

    var screen = try Screen.initWithCellsAndHistory(allocator, 2, 2, 4);
    defer screen.deinit(allocator);
    var cell = blank_cell;
    cell.codepoint = 'P';
    screen.cells.?[@intCast(screen.rowStart(0))] = cell;

    try screen.storeHistoryRow(0);
    try std.testing.expectEqual(@as(u64, 0), screen.history_loss_generation);
    try std.testing.expectEqual(@as(u32, 1), screen.historyCount());
    try std.testing.expectEqual(@as(u21, 'P'), screen.historyRowAt(0, 0));
}

test "inline combining history round trips without external scalar payload" {
    var screen = try Screen.initWithCellsAndHistory(
        std.testing.allocator,
        2,
        4,
        4,
    );
    defer screen.deinit(std.testing.allocator);

    var inline_cell = blank_cell;
    inline_cell.codepoint = 'a';
    inline_cell.combining_len = scalar_storage.inline_scalars - 1;
    inline_cell.combining = .{ 0x0300, 0x0301, 0x0302 };
    screen.cells.?[@intCast(screen.rowStart(0))] = inline_cell;

    try screen.storeHistoryRow(0);
    try std.testing.expectEqual(@as(u32, 1), screen.historyCount());
    try std.testing.expectEqualDeep(inline_cell, screen.historyCellAt(0, 0));
    var cold_scalars: [scalar_storage.maximum_scalars]u32 = undefined;
    try std.testing.expectEqualSlices(
        u32,
        &.{ 'a', 0x0300, 0x0301, 0x0302 },
        screen.historyCellScalarsAt(0, 0, &cold_scalars),
    );

    screen.clearRowRange(0, 0, screen.cols);
    try std.testing.expect(screen.scrollDownFromHistory(1).changed);
    try std.testing.expectEqual(@as(u32, 0), screen.historyCount());
    try std.testing.expectEqualDeep(inline_cell, screen.cellInfoAt(0, 0));
}

test "twenty four scalars cross projected history and reflow page boundaries" {
    const old_cols: u16 = scalar_storage.page_cells + 1;
    var screen = try Screen.initWithCellsAndHistory(
        std.testing.allocator,
        2,
        old_cols,
        4,
    );
    defer screen.deinit(std.testing.allocator);

    const lead: usize = scalar_storage.page_cells - 1;
    var cell_value = blank_cell;
    cell_value.codepoint = 'a';
    cell_value.combining_len = scalar_storage.maximum_scalars - 1;
    cell_value.combining = .{ 0x0300, 0x0301, 0x0302 };
    var tail: [scalar_storage.maximum_tail_scalars]u32 = undefined;
    for (&tail, 0..) |*scalar, index| scalar.* = 0x0303 + @as(u32, @intCast(index));
    try screen.scalars.?.set(lead, 0, &tail);
    screen.cells.?[lead] = cell_value;

    try screen.storeHistoryRow(0);
    try std.testing.expectEqual(@as(u32, 1), screen.historyCount());
    var projected_scalars: [scalar_storage.maximum_scalars]u32 = undefined;
    const projected = screen.historyCellScalarsAt(
        0,
        @intCast(lead),
        &projected_scalars,
    );
    try std.testing.expectEqual(@as(usize, scalar_storage.maximum_scalars), projected.len);
    try std.testing.expectEqual(@as(u32, 'a'), projected[0]);
    try std.testing.expectEqualSlices(u32, &cell_value.combining, projected[1..4]);
    try std.testing.expectEqualSlices(
        u32,
        &tail,
        projected[4..],
    );
    screen.clearRowRange(0, 0, old_cols);
    try std.testing.expect(screen.scrollDownFromHistory(1).changed);
    const restored_lead = screen.rowStart(0) + @as(u32, @intCast(lead));
    try std.testing.expectEqualSlices(
        u32,
        &tail,
        try screen.scalars.?.tail(restored_lead, cell_value.combining_len),
    );
    try std.testing.expectEqual(@as(u32, 0), screen.historyCount());

    try screen.resize(std.testing.allocator, 3, 2048);
    var found: ?usize = null;
    for (screen.cells.?, 0..) |cell, index| {
        if (cell.codepoint == 'a') {
            found = index;
            break;
        }
    }
    const resized_lead = found orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(
        u32,
        &tail,
        try screen.scalars.?.tail(
            resized_lead,
            screen.cells.?[resized_lead].combining_len,
        ),
    );
}

test "projected history scalar pressure preserves accepted ownership and later reuses it" {
    const cols: u16 = 102;
    var screen = try Screen.initWithCellsAndHistory(
        std.testing.allocator,
        2,
        cols,
        2,
    );
    defer screen.deinit(std.testing.allocator);
    // Exercise the transactional failure path with an intentionally tight
    // history budget; normal history admits every valid per-cell tail.
    screen.history_store.?.scalars.max_items = scalar_storage.scalar_slots;
    var tail: [scalar_storage.maximum_tail_scalars]u32 = undefined;
    for (&tail, 0..) |*scalar, index| scalar.* = 0x0400 + @as(u32, @intCast(index));
    const second_row = screen.rowStart(1);

    // Keep the oldest slot scalar-free. The newer slot consumes all but eight
    // external scalar slots in the fixed projected-history page.
    var light = blank_cell;
    light.codepoint = 'x';
    screen.cells.?[second_row] = light;
    try screen.storeHistoryRow(1);

    screen.clearRowRange(1, 0, cols);
    var col: usize = 0;
    while (col < cols) : (col += 1) {
        var value = blank_cell;
        value.codepoint = 'b';
        value.combining_len = scalar_storage.maximum_scalars - 2;
        value.combining = .{ 0x0310, 0x0311, 0x0312 };
        try screen.scalars.?.set(second_row + col, 0, tail[0..19]);
        screen.cells.?[second_row + col] = value;
    }
    try screen.storeHistoryRow(1);
    try std.testing.expectEqual(@as(u64, 0), screen.history_loss_generation);
    try std.testing.expectEqual(@as(u32, screen.history_capacity), screen.historyCount());

    // Replacing the scalar-free oldest row now needs six complete tails, but
    // the retained newer row leaves only eight scalar slots. Preflight must
    // fail without evicting or partially mutating accepted projected state.
    screen.clearRowRange(1, 0, cols);
    col = 0;
    while (col < 6) : (col += 1) {
        var value = blank_cell;
        value.codepoint = 'c';
        value.combining_len = scalar_storage.maximum_scalars - 1;
        value.combining = .{ 0x0320, 0x0321, 0x0322 };
        try screen.scalars.?.set(second_row + col, 0, &tail);
        screen.cells.?[second_row + col] = value;
    }

    const before_cells = try copyProjectedHistory(std.testing.allocator, &screen);
    defer std.testing.allocator.free(before_cells);
    var before_scalar_storage: [scalar_storage.maximum_scalars]u32 = undefined;
    const before_scalars = screen.historyCellScalarsAt(0, 0, &before_scalar_storage);
    var before_scalar_copy: [scalar_storage.maximum_scalars]u32 = undefined;
    @memcpy(before_scalar_copy[0..before_scalars.len], before_scalars);
    const before_history_count = screen.historyCount();
    const before_history_row_base = screen.historyRowBase();
    const before_oldest_wrapped = screen.historyRowWrapped(1);
    const before_newest_wrapped = screen.historyRowWrapped(0);
    const before_oldest_geometry = screen.historyLineGeometry(1);
    const before_newest_geometry = screen.historyLineGeometry(0);
    const before_boundary_stored = screen.history_boundary_stored;
    const before_boundary_total = screen.history_boundary_total;
    const before_boundary_active = screen.history_boundary_active;

    try std.testing.expectError(error.Capacity, screen.storeHistoryRow(1));
    try std.testing.expectEqual(@as(u64, 0), screen.history_loss_generation);
    const after_cells = try copyProjectedHistory(std.testing.allocator, &screen);
    defer std.testing.allocator.free(after_cells);
    try std.testing.expectEqualSlices(ScreenCell, before_cells, after_cells);
    var after_scalar_storage: [scalar_storage.maximum_scalars]u32 = undefined;
    const after_scalars = screen.historyCellScalarsAt(0, 0, &after_scalar_storage);
    try std.testing.expectEqualSlices(
        u32,
        before_scalar_copy[0..before_scalars.len],
        after_scalars,
    );
    try std.testing.expectEqual(before_history_count, screen.historyCount());
    try std.testing.expectEqual(before_history_row_base, screen.historyRowBase());
    try std.testing.expectEqual(before_oldest_wrapped, screen.historyRowWrapped(1));
    try std.testing.expectEqual(before_newest_wrapped, screen.historyRowWrapped(0));
    try std.testing.expectEqual(before_oldest_geometry, screen.historyLineGeometry(1));
    try std.testing.expectEqual(before_newest_geometry, screen.historyLineGeometry(0));
    try std.testing.expectEqual(before_boundary_stored, screen.history_boundary_stored);
    try std.testing.expectEqual(before_boundary_total, screen.history_boundary_total);
    try std.testing.expectEqual(before_boundary_active, screen.history_boundary_active);

    try std.testing.expect(screen.clearScrollback());
    try screen.storeHistoryRow(1);
    try std.testing.expectEqual(@as(u32, 1), screen.historyCount());
    try std.testing.expectEqual(@as(u64, 0), screen.history_loss_generation);
}

// =============================================================================
// Color and cursor value types
// =============================================================================

const ScreenRgb = cell_values.Rgb;
/// Classifies one terminal color independently from its internal storage.
pub const ScreenColorKind = cell_values.ColorKind;
const ScreenColor = cell_values.Color;

const default_cell_foreground = cell_values.default_foreground;
const default_cell_background = cell_values.default_background;
const default_cell_underline_color = cell_values.default_underline_color;

/// Identifies block, underline, bar, or hidden cursor presentation.
pub const ScreenCursorShape = enum {
    block,
    underline,
    bar,
    none,
};

// Stores cursor shape and blink state.
const ScreenCursorStyle = struct {
    shape: ScreenCursorShape,
    blink: bool,
};

/// Selects a program override or restoration to configured default style.
pub const CursorStyleCommand = union(enum) {
    restore_default,
    program_override: ScreenCursorStyle,
};

// Provides the default blinking block cursor.
const initial_cursor_style = ScreenCursorStyle{ .shape = .block, .blink = true };

// Owns cursor position, style layers, and client-movement identity.
const ScreenSemanticCursor = struct {
    row: u16,
    col: u16,
    visible: bool,
    effective_shape: ScreenCursorShape,
    blink_intent: bool,
    default_style: ScreenCursorStyle,
    program_override_style: ?ScreenCursorStyle,
    cursor_color: ?ScreenRgb,
    cursor_text_color: ?ScreenRgb,
    position_changed_by_client_at: u64,
    /// Monotonic timestamp captured when the latest absolute-position command parsed.
    position_changed_timestamp_ns: u64,
    /// Timestamp supplied for the current parser turn; consumed by an
    /// absolute-position command and ignored by structural movement.
    movement_timestamp_ns: u64,

    /// Initializes a cursor at the origin with the supplied default style.
    pub fn init(default_style: ScreenCursorStyle) ScreenSemanticCursor {
        return .{
            .row = 0,
            .col = 0,
            .visible = true,
            .effective_shape = default_style.shape,
            .blink_intent = default_style.blink,
            .default_style = default_style,
            .program_override_style = null,
            .cursor_color = null,
            .cursor_text_color = null,
            .position_changed_by_client_at = 0,
            .position_changed_timestamp_ns = 0,
            .movement_timestamp_ns = 0,
        };
    }

    /// Returns position and style to terminal-reset defaults and advances client identity.
    pub fn reset(self: *ScreenSemanticCursor) void {
        const default_style = self.default_style;
        const movement_timestamp_ns = self.movement_timestamp_ns;
        self.* = init(default_style);
        self.movement_timestamp_ns = movement_timestamp_ns;
    }

    /// Returns the cursor position and style to the alternate-screen origin;
    /// the enclosing Screen owns pending-wrap reset.
    fn resetForAltEntry(self: *ScreenSemanticCursor) void {
        self.row = 0;
        self.col = 0;
        // Alternate-screen entry clears the program override, matching Kitty's
        // NO_CURSOR_SHAPE sentinel while retaining the configured default for
        // the next visible cursor publication.
        self.effective_shape = self.default_style.shape;
        self.blink_intent = self.default_style.blink;
        self.program_override_style = null;
        self.position_changed_by_client_at = 0;
        self.position_changed_timestamp_ns = 0;
    }

    /// Returns the program override when present, otherwise the configured default.
    pub fn effectiveStyle(self: *const ScreenSemanticCursor) ScreenCursorStyle {
        return .{ .shape = self.effective_shape, .blink = self.blink_intent };
    }

    /// Replaces the configured default without disturbing a program override.
    pub fn setDefaultStyle(self: *ScreenSemanticCursor, style: ScreenCursorStyle) void {
        self.default_style = style;
        if (self.program_override_style == null) self.applyStyle(style);
    }

    /// Installs a program cursor-style override.
    pub fn setProgramStyle(self: *ScreenSemanticCursor, style: ScreenCursorStyle) void {
        self.program_override_style = style;
        self.applyStyle(style);
    }

    /// Replaces only the program-selected shape while preserving blink intent.
    fn setProgramShape(self: *ScreenSemanticCursor, shape: ScreenCursorShape) void {
        self.setProgramStyle(.{ .shape = shape, .blink = self.blink_intent });
    }

    // Replaces blink intent while preserving the active shape and style layer.
    /// Selects effective cursor blinking and reports semantic change.
    pub fn setBlink(self: *ScreenSemanticCursor, enabled: bool) bool {
        if (self.blink_intent == enabled) return false;
        self.blink_intent = enabled;
        if (self.program_override_style) |*style| style.blink = enabled;
        return true;
    }

    /// Restores a previously saved effective style as the program override.
    pub fn restoreSavedStyle(self: *ScreenSemanticCursor, style: ScreenCursorStyle) void {
        self.program_override_style = if (style.shape == self.default_style.shape and
            style.blink == self.default_style.blink)
            null
        else
            style;
        self.applyStyle(style);
    }

    /// Clears the program override and exposes the configured default.
    pub fn restoreDefaultStyle(self: *ScreenSemanticCursor) void {
        self.program_override_style = null;
        self.applyStyle(self.default_style);
    }

    /// Moves to exact bounded coordinates and advances client-movement identity.
    pub fn setPositionByClient(self: *ScreenSemanticCursor, row: u16, col: u16) void {
        if (self.row != row or self.col != col) self.position_changed_by_client_at +|= 1;
        self.row = row;
        self.col = col;
    }

    /// Supplies the monotonic VT parse timestamp available to the next
    /// absolute-position command. Structural movement never consumes it.
    pub fn setMovementTimestamp(self: *ScreenSemanticCursor, timestamp_ns: u64) void {
        self.movement_timestamp_ns = timestamp_ns;
    }

    /// Records Kitty's absolute-position command timestamp even when the
    /// resulting coordinates are unchanged.
    pub fn markAbsolutePositionTimestamp(self: *ScreenSemanticCursor) void {
        self.position_changed_timestamp_ns = self.movement_timestamp_ns;
    }

    /// Moves to exact bounded coordinates without changing client identity.
    pub fn setPositionStructural(self: *ScreenSemanticCursor, row: u16, col: u16) void {
        self.row = row;
        self.col = col;
    }

    /// Moves the row and advances client-movement identity.
    pub fn setRowByClient(self: *ScreenSemanticCursor, row: u16) void {
        self.setPositionByClient(row, self.col);
    }

    /// Moves the column and advances client-movement identity.
    pub fn setColByClient(self: *ScreenSemanticCursor, col: u16) void {
        self.setPositionByClient(self.row, col);
    }

    fn applyStyle(self: *ScreenSemanticCursor, style: ScreenCursorStyle) void {
        self.effective_shape = style.shape;
        self.blink_intent = style.blink;
    }
};

/// Erase extent selected by CSI display and line erase controls.
pub const ScreenEraseMode = enum(u2) {
    cursor_to_end = 0,
    start_to_cursor = 1,
    all = 2,
    scrollback = 3,
};

// =============================================================================
// Resize and reflow engine
// =============================================================================

// Convert a checked standard-library length to the history/reflow domain.
fn screenCount32(len: usize) u32 {
    std.debug.assert(len <= std.math.maxInt(u32));
    return @intCast(len);
}

// Return rows needed for `cell_count`, or zero when no columns exist.
fn rowCountForCells(cell_count: u32, cols: u16) u32 {
    if (cols == 0) return 0;
    // zig-audit: acknowledge catch_unreachable
    // reason: The operation runs on state or storage already validated/reserved by this owner; failure would contradict the established invariant.
    return @max(@as(u32, 1), std.math.divCeil(u32, cell_count, cols) catch unreachable);
}

// Owned logical terminal line used while reflowing retained content.
const LogicalLine = struct {
    cells: std.ArrayListUnmanaged(ScreenCell) = .empty,
    scalars: ?scalar_storage.Storage = null,
    cursor_offset: ?u32 = null,

    /// Release cloned cells and reset the line.
    fn deinit(self: *LogicalLine, allocator: std.mem.Allocator) void {
        if (self.scalars) |*storage| storage.deinit();
        self.cells.deinit(allocator);
        self.* = .{};
    }
};

/// Owned logical-content snapshot and cursor location used by resize.
const LogicalSnapshot = struct {
    logical_lines: std.ArrayListUnmanaged(LogicalLine) = .empty,
    cursor_found: bool = false,
    cursor_line_index: u32 = 0,
    cursor_offset: u32 = 0,

    /// Release every cloned line and reset the snapshot.
    fn deinit(self: *LogicalSnapshot, allocator: std.mem.Allocator) void {
        for (self.logical_lines.items) |*line| line.deinit(allocator);
        self.logical_lines.deinit(allocator);
        self.* = .{};
    }
};

/// Identifies why one finalized logical-output line could not be retained.
pub const OutputLossReason = enum { line_too_long };

const OutputLoss = struct {
    byte_count: usize,
    reason: OutputLossReason,
};

const OutputText = struct {
    start: u32,
    len: u32,

    /// Borrows the ordered physical slices backing one circular text range.
    pub fn slices(self: OutputText, storage: []const u8) [2][]const u8 {
        std.debug.assert(storage.len == Screen.retained_output_bytes_max);
        std.debug.assert(self.start < storage.len);
        std.debug.assert(self.len <= storage.len);
        const start: usize = self.start;
        const len: usize = self.len;
        const first_len = @min(len, storage.len - start);
        return .{
            storage[start..][0..first_len],
            storage[0 .. len - first_len],
        };
    }
};

// Owns one bounded finalized primary-screen result and its stable identity.
const OutputLine = struct {
    const Value = union(enum) {
        text: OutputText,
        loss: OutputLoss,

        fn retainedBytes(self: Value) usize {
            return switch (self) {
                .text => |text| text.len,
                .loss => 0,
            };
        }
    };

    const empty: OutputLine = .{
        .id = 0,
        .value = .{ .loss = .{
            .byte_count = 0,
            .reason = .line_too_long,
        } },
    };

    id: u64,
    value: Value,
};

// Borrows one row range from a reflowed logical line.
const RewrappedRow = struct {
    start: u32,
    len: u16,
    wrapped: bool,
    geometry: Screen.LineGeometry = .single_width,
};

// Finds the logical line containing a projected row within parallel bounded arrays.
fn firstLineForRowBounded(line_row_starts: []const u32, line_row_counts: []const u16, row_index: u32) ?u32 {
    std.debug.assert(line_row_starts.len == line_row_counts.len);
    for (line_row_starts, line_row_counts, 0..) |row_start, row_count, line_idx| {
        if (row_count == 0) continue;
        if (row_index < row_start + row_count) return @intCast(line_idx);
    }
    return null;
}

/// Zero-based rectangular area whose optional lower bounds extend to the page edge.
pub const RectArea = struct {
    top: u16,
    left: u16,
    bottom: ?u16,
    right: ?u16,
};

/// Page-qualified rectangular copy request.
pub const RectCopy = struct {
    area: RectArea,
    source_page: u16,
    dest_top: u16,
    dest_left: u16,
    dest_page: u16,
};

/// Owned reflow rows, line projections, and projected cursor state.
const ReflowState = struct {
    flat_rows: std.ArrayListUnmanaged(ScreenCell) = .empty,
    scalars: ?scalar_storage.Storage = null,
    rewrapped: std.ArrayListUnmanaged(RewrappedRow) = .empty,
    line_row_starts: std.ArrayListUnmanaged(u32) = .empty,
    line_row_counts: std.ArrayListUnmanaged(u16) = .empty,
    global_cursor_row: u32 = 0,
    global_cursor_col: u16 = 0,
    next_wrap_pending: bool = false,

    /// Release every reflow allocation and reset the value.
    fn deinit(self: *ReflowState, allocator: std.mem.Allocator) void {
        self.flat_rows.deinit(allocator);
        if (self.scalars) |*storage| storage.deinit();
        self.rewrapped.deinit(allocator);
        self.line_row_starts.deinit(allocator);
        self.line_row_counts.deinit(allocator);
        self.* = .{};
    }
};

const ReflowError = std.mem.Allocator.Error || error{ScalarCapacity};

// Derived projection range into complete reflow output.
const ResizeProjection = struct {
    total_rows: u32,
    visible_rows_kept: u16,
    visible_start: u32,
    first_visible_line: u32,
    hidden_rows_in_first_visible_line: u16,
};

/// Owned visible-grid buffers transferred together into a replacement Screen.
const ResizeBuffers = struct {
    cells: ?[]ScreenCell,
    scalars: ?scalar_storage.Storage,
    row_flags: ?[]u8,
    row_metadata: ?[]RowMetadata,
    tab_stops: tab_stops_mod.State,

    const empty: ResizeBuffers = .{
        .cells = null,
        .scalars = null,
        .row_flags = null,
        .row_metadata = null,
        .tab_stops = .empty,
    };

    /// Release every owned buffer and reset the value.
    fn deinit(self: *ResizeBuffers, allocator: std.mem.Allocator) void {
        if (self.cells) |buf| allocator.free(buf);
        if (self.scalars) |*storage| storage.deinit();
        if (self.row_flags) |buf| allocator.free(buf);
        if (self.row_metadata) |buf| allocator.free(buf);
        self.tab_stops.deinit(allocator);
        self.* = empty;
    }

    /// Transfer all buffers to one owner and leave this value empty.
    fn take(self: *ResizeBuffers) ResizeBuffers {
        const owned = self.*;
        self.* = empty;
        return owned;
    }
};

/// Reflow one borrowed logical snapshot to allocator-owned rows without consuming it.
///
/// Allocation failure releases partial output and leaves the snapshot reusable.
fn reflowLogicalLines(
    allocator: std.mem.Allocator,
    lines: LogicalSnapshot,
    cols: u16,
) ReflowError!ReflowState {
    var result = ReflowState{};
    errdefer result.deinit(allocator);

    var total_rows: usize = 0;
    for (lines.logical_lines.items) |line| {
        const rows = rowCountForSemanticCells(line.cells.items, cols);
        total_rows = std.math.add(usize, total_rows, rows) catch
            return error.OutOfMemory;
    }
    const total_cells = std.math.mul(usize, total_rows, cols) catch
        return error.OutOfMemory;
    if (total_cells > 0) {
        result.scalars = scalar_storage.Storage.init(
            allocator,
            total_cells,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCapacity => return error.OutOfMemory,
        };
    }

    var row_cursor_base: u32 = 0;
    for (lines.logical_lines.items, 0..) |line, line_idx| {
        const rewrapped_before = result.rewrapped.items.len;
        const has_cursor = lines.cursor_found and lines.cursor_line_index == line_idx;
        const line_cursor_offset = boundedCursorOffset(line, has_cursor, lines.cursor_offset);
        const row_count: u16 = @intCast(
            rowCountForSemanticCells(line.cells.items, cols),
        );
        try result.line_row_starts.append(allocator, @intCast(result.rewrapped.items.len));
        try result.line_row_counts.append(allocator, row_count);
        updateSemanticCursor(
            &result,
            row_cursor_base,
            line.cells.items,
            line_cursor_offset,
            cols,
            has_cursor,
        );
        try appendRewrappedRows(allocator, &result, line, row_count, cols);
        row_cursor_base += row_count;

        std.debug.assert(result.line_row_starts.items.len == result.line_row_counts.items.len);
        std.debug.assert(result.rewrapped.items.len == rewrapped_before + row_count);
        std.debug.assert(result.rewrapped.items.len == row_cursor_base);
        std.debug.assert(result.flat_rows.items.len == result.rewrapped.items.len * screenResizeColCount(cols));
    }

    std.debug.assert(result.line_row_starts.items.len == lines.logical_lines.items.len);
    std.debug.assert(result.line_row_counts.items.len == lines.logical_lines.items.len);
    return result;
}

fn appendRewrappedRows(
    allocator: std.mem.Allocator,
    result: *ReflowState,
    line: LogicalLine,
    row_count: u16,
    cols: u16,
) ReflowError!void {
    if (cols == 0) return;
    // zig-audit: acknowledge unreachable
    // reason: The surrounding validation and exhaustive state machine exclude this branch; reaching it would prove an internal invariant violation.
    if (row_count == 0) unreachable;

    const flat_rows_before = screenCount32(result.flat_rows.items.len);
    const rewrapped_before = result.rewrapped.items.len;
    var row_idx: u16 = 0;
    while (row_idx < row_count) : (row_idx += 1) {
        try result.rewrapped.append(allocator, .{
            .start = screenCount32(result.flat_rows.items.len),
            .len = 0,
            .wrapped = row_idx + 1 < row_count,
        });
        try appendBlankRow(allocator, &result.flat_rows, cols);
    }

    var source_index: usize = 0;
    var destination_row: usize = 0;
    var destination_col: u16 = 0;
    while (source_index < line.cells.items.len) {
        const cell = line.cells.items[source_index];
        if (isReflowWideCell(cell) and isCellContinuation(cell)) {
            source_index += 1;
            continue;
        }
        const span: u16 = if (isReflowWideLead(cell)) cell.width else 1;
        if (span > cols) {
            std.debug.assert(source_index + span <= line.cells.items.len);
            source_index += span;
            continue;
        }
        if (destination_col + span > cols) {
            destination_row += 1;
            destination_col = 0;
        }
        std.debug.assert(destination_row < row_count);
        const destination =
            @as(usize, flat_rows_before) +
            destination_row * @as(usize, cols) +
            destination_col;
        result.flat_rows.items[destination] = cell;
        if (span > 1) {
            std.debug.assert(source_index + span <= line.cells.items.len);
            for (1..span) |offset| {
                const continuation = line.cells.items[source_index + offset];
                std.debug.assert(isReflowWideCell(continuation) and continuation.x == offset);
                result.flat_rows.items[destination + offset] = continuation;
            }
        }
        if (sidecarCount(cell) != 0) {
            copyScalarCells(
                if (line.scalars) |*storage|
                    storage
                else
                    // zig-audit: acknowledge panic
                    // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
                    @panic("accepted logical scalar owner missing"),
                line.cells.items[source_index..][0..1],
                @intCast(source_index),
                &result.scalars.?,
                destination,
                1,
            ) catch |err| switch (err) {
                error.ScalarCapacity => return error.ScalarCapacity,
                // zig-audit: acknowledge panic
                // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
                error.InvalidRange => @panic("accepted logical scalar mismatch"),
            };
        }
        destination_col += span;
        result.rewrapped.items[rewrapped_before + destination_row].len =
            destination_col;
        source_index += span;
    }

    std.debug.assert(
        screenCount32(result.flat_rows.items.len) ==
            flat_rows_before + @as(u32, row_count) * screenResizeColCount(cols),
    );
}

fn appendBlankRow(
    allocator: std.mem.Allocator,
    flat_rows: *std.ArrayListUnmanaged(ScreenCell),
    cols: u16,
) std.mem.Allocator.Error!void {
    var col_idx: u16 = 0;
    while (col_idx < cols) : (col_idx += 1)
        try flat_rows.append(allocator, blank_cell);
}

fn updateSemanticCursor(
    result: *ReflowState,
    row_cursor_base: u32,
    cells: []const ScreenCell,
    line_cursor_offset: u32,
    cols: u16,
    has_cursor: bool,
) void {
    if (!has_cursor) return;
    if (cols == 0) {
        result.global_cursor_row = 0;
        result.global_cursor_col = 0;
        result.next_wrap_pending = false;
        return;
    }

    var source_index: u32 = 0;
    var row: u32 = 0;
    var col: u16 = 0;
    while (source_index < line_cursor_offset and source_index < cells.len) {
        const cell = cells[source_index];
        if (isReflowWideCell(cell) and isCellContinuation(cell)) {
            source_index += 1;
            continue;
        }
        const span: u16 = if (isReflowWideLead(cell)) cell.width else 1;
        if (span > cols) {
            const span_end = source_index + span;
            if (line_cursor_offset <= span_end) {
                source_index = line_cursor_offset;
                break;
            }
            source_index = span_end;
            continue;
        }
        if (col + span > cols) {
            row += 1;
            col = 0;
        }
        const remaining = line_cursor_offset - source_index;
        if (remaining < span) {
            col += @intCast(remaining);
            source_index = line_cursor_offset;
            break;
        }
        col += span;
        source_index += span;
        if (col == cols and source_index < line_cursor_offset) {
            row += 1;
            col = 0;
        }
    }
    if (col == cols) {
        result.global_cursor_row = row_cursor_base + row;
        result.global_cursor_col = cols - 1;
        result.next_wrap_pending = true;
    } else {
        result.global_cursor_row = row_cursor_base + row;
        result.global_cursor_col = col;
        result.next_wrap_pending = false;
    }
}

// One-row OSC 66 items and ordinary wide glyphs reflow as atomic spans.
fn isReflowWideCell(cell: ScreenCell) bool {
    return cell.height == 1 and cell.width > 1 and cell.x < cell.width and cell.y == 0;
}

fn isReflowWideLead(cell: ScreenCell) bool {
    return isReflowWideCell(cell) and cell.x == 0;
}

fn rowCountForSemanticCells(cells: []const ScreenCell, cols: u16) u32 {
    if (cols == 0) return 0;
    if (cells.len == 0) return 1;
    var rows: u32 = 1;
    var col: u16 = 0;
    var index: usize = 0;
    while (index < cells.len) {
        const cell = cells[index];
        if (isReflowWideCell(cell) and isCellContinuation(cell)) {
            index += 1;
            continue;
        }
        const span: u16 = if (isReflowWideLead(cell)) cell.width else 1;
        if (span > cols) {
            std.debug.assert(index + span <= cells.len);
            index += span;
            continue;
        }
        if (col + span > cols) {
            rows += 1;
            col = 0;
        }
        col += span;
        index += span;
        if (col == cols and index < cells.len) {
            rows += 1;
            col = 0;
        }
    }
    return rows;
}

// Removes semantic spans that cannot fit the destination grid from the private
// logical snapshot. Scalar ranges compact with their lead cells, and the
// accepted Screen remains unchanged until the prepared replacement is swapped.
fn omitUnrepresentableSemanticWidths(
    lines: *LogicalSnapshot,
    cols: u16,
) void {
    for (lines.logical_lines.items, 0..) |*line, line_index| {
        const storage: ?*scalar_storage.Storage = if (line.scalars) |*owner|
            owner
        else
            null;
        const original_len = line.cells.items.len;
        var source: usize = 0;
        var destination: usize = 0;
        var adjusted_cursor = if (lines.cursor_found and
            lines.cursor_line_index == line_index)
            lines.cursor_offset
        else
            0;
        while (source < original_len) {
            const cell = line.cells.items[source];
            if (isReflowWideCell(cell) and isCellContinuation(cell)) {
                // zig-audit: acknowledge panic
                // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
                @panic("accepted logical continuation missing its lead");
            }
            const span: usize = if (isReflowWideLead(cell)) cell.width else 1;
            if (span > cols) {
                std.debug.assert(source + span <= original_len);
                const continuation = line.cells.items[source + 1];
                if (!isReflowWideCell(continuation) or
                    !isCellContinuation(continuation))
                    // zig-audit: acknowledge panic
                    // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
                    @panic("accepted logical semantic span mismatch");
                if (storage) |owner| {
                    clearAcceptedTail(owner, source, cell.combining_len);
                } else if (sidecarCount(cell) != 0) {
                    // zig-audit: acknowledge panic
                    // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
                    @panic("accepted logical scalar owner missing");
                }
                for (0..span) |offset| line.cells.items[source + offset] = blank_cell;
                if (lines.cursor_found and lines.cursor_line_index == line_index and lines.cursor_offset > source) {
                    const removed_before_cursor = @min(span, lines.cursor_offset - source);
                    adjusted_cursor -= @intCast(removed_before_cursor);
                }
                source += span;
                continue;
            }

            var offset: usize = 0;
            while (offset < span) : (offset += 1) {
                const source_cell = source + offset;
                const destination_cell = destination + offset;
                if (source_cell == destination_cell) continue;
                if (storage) |owner| {
                    owner.move(
                        source_cell,
                        line.cells.items[source_cell].combining_len,
                        destination_cell,
                        line.cells.items[destination_cell].combining_len,
                        // zig-audit: acknowledge panic
                        // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
                    ) catch @panic("accepted logical scalar compaction mismatch");
                } else if (sidecarCount(line.cells.items[source_cell]) != 0 or
                    sidecarCount(line.cells.items[destination_cell]) != 0)
                {
                    // zig-audit: acknowledge panic
                    // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
                    @panic("accepted logical scalar owner missing");
                }
                line.cells.items[destination_cell] = line.cells.items[source_cell];
                line.cells.items[source_cell] = blank_cell;
            }
            source += span;
            destination += span;
        }
        line.cells.items.len = destination;
        if (lines.cursor_found and lines.cursor_line_index == line_index)
            lines.cursor_offset = @intCast(@min(adjusted_cursor, destination));
    }
}

// Select the visible tail and hidden-history boundary from reflow output.
fn projectViewport(logical_line_count: u32, reflow: ReflowState, rows: u16) ResizeProjection {
    const total_rows: u32 = @intCast(reflow.rewrapped.items.len);
    const visible_rows_kept: u16 = @intCast(@min(@as(u32, rows), total_rows));
    const visible_start = total_rows - visible_rows_kept;
    const first_visible_line = firstLineForRowBounded(
        reflow.line_row_starts.items,
        reflow.line_row_counts.items,
        visible_start,
    ) orelse logical_line_count;
    const hidden_rows_in_first_visible_line: u16 = if (first_visible_line < logical_line_count)
        @intCast(visible_start - reflow.line_row_starts.items[@intCast(first_visible_line)])
    else
        0;

    std.debug.assert(visible_rows_kept <= rows);
    std.debug.assert(visible_rows_kept <= total_rows);
    std.debug.assert(visible_start <= total_rows);
    std.debug.assert(visible_start + visible_rows_kept == total_rows);
    std.debug.assert(first_visible_line <= logical_line_count);
    if (total_rows == 0) {
        std.debug.assert(first_visible_line == logical_line_count);
        std.debug.assert(hidden_rows_in_first_visible_line == 0);
    } else {
        std.debug.assert(first_visible_line < logical_line_count);
        std.debug.assert(reflow.line_row_starts.items[@intCast(first_visible_line)] <= visible_start);
        std.debug.assert(
            hidden_rows_in_first_visible_line <
                reflow.line_row_counts.items[@intCast(first_visible_line)],
        );
    }

    return .{
        .total_rows = total_rows,
        .visible_rows_kept = visible_rows_kept,
        .visible_start = visible_start,
        .first_visible_line = first_visible_line,
        .hidden_rows_in_first_visible_line = hidden_rows_in_first_visible_line,
    };
}

/// Allocate complete visible-grid replacement buffers for transfer to one Screen.
///
/// Allocation failure releases every completed buffer and returns no owner.
fn allocResizeBuffers(
    allocator: std.mem.Allocator,
    rows: u16,
    cols: u16,
    old_tab_stops: tab_stops_mod.State,
) std.mem.Allocator.Error!ResizeBuffers {
    const cell_count = resizeCellCount(rows, cols);
    var cells: ?[]ScreenCell = null;
    if (cell_count > 0) {
        const buf = try allocator.alloc(ScreenCell, cell_count);
        @memset(buf, blank_cell);
        cells = buf;
    }
    errdefer if (cells) |buf| allocator.free(buf);
    var scalars: ?scalar_storage.Storage = null;
    if (cell_count > 0) {
        scalars = scalar_storage.Storage.init(allocator, cell_count) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // zig-audit: acknowledge unreachable
            // reason: The surrounding validation and exhaustive state machine exclude this branch; reaching it would prove an internal invariant violation.
            error.InvalidCapacity => unreachable,
        };
    }
    errdefer if (scalars) |*storage| storage.deinit();

    var row_flags: ?[]u8 = null;
    if (rows > 0) {
        const buf = try allocator.alloc(u8, rows);
        @memset(buf, 0);
        row_flags = buf;
    }
    errdefer if (row_flags) |buf| allocator.free(buf);
    var row_metadata: ?[]RowMetadata = null;
    if (rows > 0) {
        const buf = try allocator.alloc(RowMetadata, rows);
        @memset(buf, .{ .generation = 0 });
        row_metadata = buf;
    }
    errdefer if (row_metadata) |buf| allocator.free(buf);

    var tab_stops = try tab_stops_mod.State.initCopied(allocator, cols, old_tab_stops);
    errdefer tab_stops.deinit(allocator);

    std.debug.assert((cells != null) == (cell_count > 0));
    std.debug.assert((row_flags != null) == (rows > 0));
    std.debug.assert(tab_stops.ownsColumns(cols));
    if (cells) |buf| std.debug.assert(buf.len == cell_count);
    if (row_flags) |buf| std.debug.assert(buf.len == rows);
    if (row_metadata) |buf| std.debug.assert(buf.len == rows);

    return .{
        .cells = cells,
        .scalars = scalars,
        .row_flags = row_flags,
        .row_metadata = row_metadata,
        .tab_stops = tab_stops,
    };
}

// Copy the selected visible rows into allocated replacement buffers.
fn copyVisibleRows(
    buffers: *ResizeBuffers,
    reflow: ReflowState,
    projection: ResizeProjection,
    cols: u16,
) error{ScalarCapacity}!void {
    const dst = buffers.cells orelse return;
    const dst_flags = buffers.row_flags orelse return;

    std.debug.assert(projection.visible_start + projection.visible_rows_kept <= projection.total_rows);
    std.debug.assert(projection.total_rows == screenCount32(reflow.rewrapped.items.len));
    std.debug.assert(screenCount32(dst_flags.len) >= projection.visible_rows_kept);
    std.debug.assert(screenCount32(dst.len) >= resizeCellCount(projection.visible_rows_kept, cols));
    std.debug.assert(
        screenCount32(reflow.flat_rows.items.len) ==
            screenCount32(reflow.rewrapped.items.len) * screenResizeColCount(cols),
    );

    var src_row = projection.visible_start;
    var view_row: u16 = 0;
    while (view_row < projection.visible_rows_kept) : (view_row += 1) {
        const src = reflow.rewrapped.items[@intCast(src_row)];
        const dst_start = rowStart(view_row, cols);
        std.debug.assert(dst_start + screenResizeColCount(cols) <= screenCount32(dst.len));
        @memcpy(
            dst[@intCast(dst_start)..@intCast(dst_start + screenResizeColCount(cols))],
            flatRowSlice(reflow.flat_rows.items, src, cols),
        );
        copyScalarCells(
            &reflow.scalars.?,
            flatRowSlice(reflow.flat_rows.items, src, cols),
            src.start,
            &buffers.scalars.?,
            dst_start,
            cols,
        ) catch |err| switch (err) {
            error.ScalarCapacity => return error.ScalarCapacity,
            // zig-audit: acknowledge panic
            // reason: This path represents an internal invariant breach with no safe caller recovery; continuing would corrupt owned state.
            error.InvalidRange => @panic("accepted reflow scalar mismatch"),
        };
        dst_flags[@intCast(view_row)] = Screen.rowFlags(src.wrapped, src.geometry);
        src_row += 1;
    }

    std.debug.assert(src_row == projection.visible_start + projection.visible_rows_kept);
}

// =============================================================================
// Resize and reflow proofs
// =============================================================================

test "resize allocation owners release partial state and remain reusable" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, collectSnapshotAllocation, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, reflowAllocation, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, resizeBuffersAllocation, .{});
}

fn collectSnapshotAllocation(allocator: std.mem.Allocator) !void {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 2, 4, 8);
    defer screen.deinit(std.testing.allocator);
    screen.applyScreen(.{ .write_text = "ABCDEFGHIJ" });

    var snapshot = screen.collectLogicalSnapshot(allocator) catch |err| {
        var retry = try screen.collectLogicalSnapshot(std.testing.allocator);
        retry.deinit(std.testing.allocator);
        return err;
    };
    snapshot.deinit(allocator);
}

fn reflowAllocation(allocator: std.mem.Allocator) !void {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 2, 4, 8);
    defer screen.deinit(std.testing.allocator);
    screen.applyScreen(.{ .write_text = "ABCDEFGHIJ" });
    var snapshot = try screen.collectLogicalSnapshot(std.testing.allocator);
    defer snapshot.deinit(std.testing.allocator);

    var state = reflowLogicalLines(allocator, snapshot, 3) catch |err| {
        var retry = try reflowLogicalLines(std.testing.allocator, snapshot, 3);
        retry.deinit(std.testing.allocator);
        return err;
    };
    state.deinit(allocator);
}

fn resizeBuffersAllocation(allocator: std.mem.Allocator) !void {
    var buffers = allocResizeBuffers(allocator, 3, 5, .empty) catch |err| {
        var retry = try allocResizeBuffers(std.testing.allocator, 3, 5, .empty);
        retry.deinit(std.testing.allocator);
        return err;
    };
    buffers.deinit(allocator);
}

fn canonicalLogicalStream(allocator: std.mem.Allocator, screen: *const Screen) ![]u21 {
    var snapshot = try screen.collectLogicalSnapshot(allocator);
    defer snapshot.deinit(allocator);

    var lines: std.ArrayList(u21) = .empty;
    defer lines.deinit(allocator);
    for (snapshot.logical_lines.items) |line| {
        try lines.append(allocator, 0);
        for (line.cells.items) |cell| try lines.append(allocator, @intCast(cell.codepoint));
    }
    return lines.toOwnedSlice(allocator);
}

test "reflow retains only the finite projected suffix when narrowing saturates history" {
    const allocator = std.testing.allocator;
    var screen = try Screen.initWithCellsAndHistory(allocator, 2, 6, 4);
    defer screen.deinit(allocator);

    screen.applyScreen(.{ .write_text = "AAAAAA\nBBBBBB\nCCCCCC\nDDDDDD\nEEEEEE" });
    const before = try canonicalLogicalStream(allocator, &screen);
    defer allocator.free(before);

    try screen.resize(allocator, 5, 3);
    try std.testing.expectEqual(@as(u32, 4), screen.historyCount());

    const narrowed = try canonicalLogicalStream(allocator, &screen);
    defer allocator.free(narrowed);
    try std.testing.expect(narrowed.len < before.len);
    try std.testing.expectEqual(@as(u21, 0), narrowed[0]);
    try std.testing.expectEqualSlices(
        u21,
        before[before.len - (narrowed.len - 1) ..],
        narrowed[1..],
    );

    try screen.resize(allocator, 5, 6);
    const widened = try canonicalLogicalStream(allocator, &screen);
    defer allocator.free(widened);
    try std.testing.expectEqualSlices(u21, narrowed, widened);
}

fn boundedCursorOffset(line: LogicalLine, has_cursor: bool, cursor_offset: u32) u32 {
    if (!has_cursor) return 0;
    return @min(cursor_offset, @as(u32, @intCast(line.cells.items.len)));
}

fn flatRowSlice(flat_rows: []const ScreenCell, row: RewrappedRow, cols: u16) []const ScreenCell {
    const start = row.start;
    std.debug.assert(start + screenResizeColCount(cols) <= screenCount32(flat_rows.len));
    return flat_rows[@intCast(start)..@intCast(start + screenResizeColCount(cols))];
}

fn resizeCellCount(rows: u16, cols: u16) u32 {
    return @as(u32, rows) * @as(u32, cols);
}

fn rowStart(row: u16, cols: u16) u32 {
    return @as(u32, row) * @as(u32, cols);
}

fn screenResizeColCount(cols: u16) u32 {
    return cols;
}

// DECRARA reverses selected attributes rather than applying SGR setters.
fn reverseRectAttrOps(target: *ScreenCellAttrs, attrs: []const i32) bool {
    const before = target.*;
    for (attrs) |attr| {
        switch (attr) {
            0 => {
                target.bold = !target.bold;
                target.underline = !target.underline;
                target.underline_style = .straight;
                target.blink = !target.blink;
                target.blink_fast = false;
                target.reverse = !target.reverse;
            },
            1 => target.bold = !target.bold,
            2 => target.dim = !target.dim,
            3 => target.italic = !target.italic,
            4 => {
                target.underline = !target.underline;
                if (target.underline) target.underline_style = .straight;
            },
            5 => target.blink = !target.blink,
            7 => target.reverse = !target.reverse,
            8 => target.invisible = !target.invisible,
            9 => target.strikethrough = !target.strikethrough,
            else => {},
        }
    }
    return !std.meta.eql(before, target.*);
}

// =============================================================================
// Projected history and logical-output proofs
// =============================================================================

test "shared SGR patch matches direct rendition across supported selectors" {
    var styled = initial_cell_attrs;
    styled.fg = .indexed(231);
    styled.bg = .rgbComponents(7, 8, 9);
    styled.font = 4;
    styled.baseline = .raised;
    styled.shadow = true;
    styled.enclosure = .encircled;
    styled.bold = true;
    styled.dim = true;
    styled.italic = true;
    styled.blink = true;
    styled.blink_fast = true;
    styled.reverse = true;
    styled.invisible = true;
    styled.underline = true;
    styled.strikethrough = true;
    styled.underline_style = .curly;
    styled.underline_color = .rgbComponents(1, 2, 3);
    styled.protected = .dec;
    styled.link_id = 42;

    const cases = [_]Screen.SgrOperands{
        .{ .values = &.{} },
        .{ .values = &.{ 0, 1, 38, 5, 17, 4, 3 }, .colon_after = 1 << 5 },
        .{ .values = &.{ 38, 2, 1, 2, 3, 48, 5, 11, 58, 2, 9, 8, 7 } },
        .{ .values = &.{ 38, 2, 0, 4, 5, 6, 48, 5, 99, 58, 5, 17 }, .colon_after = 0b011_011_011111 },
        .{ .values = &.{ 4, 0 }, .colon_after = 1 },
        .{ .values = &.{ 4, 5 }, .colon_after = 1 },
        .{ .values = &.{ 38, 2, 1, 2 } },
        .{ .values = &.{ 48, 2, 1, 2 }, .colon_after = 0b111 },
        .{ .values = &.{ 1, 2, 221, 222, 1, 0, 7, 104, 22, 59 } },
        .{ .values = &.{ 73, 74 } },
        .{ .values = &.{ 74, 73, 75, 74 } },
        .{ .values = &.{ 73, 0, 74 } },
        .{ .values = &.{ 1, 2 }, .colon_after = 1 },
        .{ .values = &.{ 1, 2, 22, 1, 2 }, .colon_after = 0b1001 },
    };
    var lowered = styled;
    lowered.baseline = .lowered;
    var small = styled;
    small.baseline = .small;
    const seeds = [_]ScreenCellAttrs{ initial_cell_attrs, styled, lowered, small };
    for (seeds) |seed| {
        for (0..256) |param| {
            const value: i32 = @intCast(param);
            try expectSgrPatchMatches(seed, .{ .values = &.{value} });
        }
        for (cases) |case| try expectSgrPatchMatches(seed, case);
    }
}

fn expectSgrPatchMatches(seed: ScreenCellAttrs, operands: Screen.SgrOperands) !void {
    var direct = seed;
    Screen.Sgr(ScreenCellAttrs).apply(&direct, operands);
    var patch: Screen.SgrPatch = .{};
    Screen.Sgr(Screen.SgrPatch).apply(&patch, operands);
    var actual = seed;
    try std.testing.expectEqual(!std.meta.eql(seed, direct), patch.apply(&actual));
    try std.testing.expectEqualDeep(direct, actual);
    try std.testing.expectEqual(seed.protected, actual.protected);
    try std.testing.expectEqual(seed.link_id, actual.link_id);
    try std.testing.expect(!patch.apply(&actual));
}

test "styled blank state survives projected history and newest restore" {
    var screen = try Screen.initWithCellsAndHistory(
        std.testing.allocator,
        2,
        10,
        4,
    );
    defer screen.deinit(std.testing.allocator);

    screen.current_attrs.bg = Screen.Color.rgbComponents(10, 20, 30);
    screen.cursor.setPositionByClient(0, 5);
    try std.testing.expect(screen.eraseChars(1).changed);

    const before = screen.cellInfoAt(0, 5);
    try std.testing.expectEqual(@as(u32, 0), before.codepoint);
    try std.testing.expect(!std.meta.eql(before, blank_cell));

    screen.cursor.setPositionByClient(1, 0);
    screen.lineFeed();

    try std.testing.expectEqual(@as(u32, 1), screen.historyCount());
    try std.testing.expectEqualDeep(before, screen.historyCellAt(0, 5));

    try std.testing.expect(screen.scrollDownFromHistory(1).changed);
    try std.testing.expectEqual(@as(u32, 0), screen.historyCount());
    try std.testing.expectEqualDeep(before, screen.cellInfoAt(0, 5));
}

test "OSC 66 long cluster round trips through compact history" {
    var screen = try Screen.initWithCellsAndHistory(
        std.testing.allocator,
        2,
        8,
        4,
    );
    defer screen.deinit(std.testing.allocator);

    screen.current_attrs.bold = true;
    screen.current_attrs.link_id = 77;
    try std.testing.expect(screen.writeSizedText(
        "s=2:w=2:n=3:d=4:v=2:h=1;a\xcc\x81\xcc\x82\xcc\x83\xcc\x84\xcc\x85",
    ));

    const lead = screen.cellInfoAt(0, 0);
    const continuation = screen.cellInfoAt(0, 3);
    try std.testing.expectEqual(@as(u32, 'a'), lead.codepoint);
    try std.testing.expectEqual(@as(u8, 5), lead.combining_len);
    try std.testing.expectEqual(@as(u8, 4), lead.width);
    try std.testing.expectEqual(@as(u8, 2), lead.height);
    try std.testing.expectEqual(@as(u4, 3), lead.subscale_n);
    try std.testing.expectEqual(@as(u4, 4), lead.subscale_d);
    try std.testing.expectEqual(@as(u2, 2), lead.vertical_align);
    try std.testing.expectEqual(@as(u2, 1), lead.horizontal_align);
    try std.testing.expect(lead.attrs.bold);
    try std.testing.expectEqual(@as(u32, 77), lead.attrs.link_id);
    try std.testing.expectEqual(@as(u8, 3), continuation.x);

    var before_scalars: [scalar_storage.maximum_scalars]u32 = undefined;
    const before = screen.cellScalarsAt(0, 0, &before_scalars);
    try std.testing.expectEqual(@as(usize, 6), before.len);

    // Full-grid scrolling deliberately clears non-semantic multicell clusters
    // that would be split by the scroll boundary. Exercise cold storage itself
    // directly here so the store must preserve every rare cell field exactly.
    try screen.storeHistoryRow(0);
    try std.testing.expectEqual(@as(u32, 1), screen.historyCount());
    try std.testing.expectEqualDeep(lead, screen.historyCellAt(0, 0));
    try std.testing.expectEqualDeep(continuation, screen.historyCellAt(0, 3));

    var cold_scalars: [scalar_storage.maximum_scalars]u32 = undefined;
    try std.testing.expectEqualSlices(
        u32,
        before,
        screen.historyCellScalarsAt(0, 0, &cold_scalars),
    );

    // zig-audit: acknowledge discard
    // reason: This test invokes the structural cleanup only to establish a blank restore target; its mutation boolean is not under test.
    _ = screen.clearNonSemanticClustersIntersecting(0, 2, 0, screen.cols, false);
    try std.testing.expect(screen.scrollDownFromHistory(1).changed);
    try std.testing.expectEqual(@as(u32, 0), screen.historyCount());
    try std.testing.expectEqualDeep(lead, screen.cellInfoAt(0, 0));
    try std.testing.expectEqualDeep(continuation, screen.cellInfoAt(0, 3));
    var restored_scalars: [scalar_storage.maximum_scalars]u32 = undefined;
    try std.testing.expectEqualSlices(
        u32,
        before,
        screen.cellScalarsAt(0, 0, &restored_scalars),
    );
}

test "DEC row geometry round trips through compact history" {
    var screen = try Screen.initWithCellsAndHistory(
        std.testing.allocator,
        2,
        8,
        2,
    );
    defer screen.deinit(std.testing.allocator);

    screen.writeText("AB");
    try std.testing.expect(screen.applyLineGeometry(.double_width));
    try screen.storeHistoryRow(0);
    try std.testing.expectEqual(@as(u32, 1), screen.historyCount());
    try std.testing.expectEqual(Screen.LineGeometry.double_width, screen.historyLineGeometry(0));
    try std.testing.expectEqual(@as(u21, 'A'), screen.historyRowAt(0, 0));
    try std.testing.expectEqual(@as(u21, 'B'), screen.historyRowAt(0, 1));

    screen.clearRowRange(0, 0, screen.cols);
    // zig-audit: acknowledge discard
    // reason: This test only needs to replace the live row geometry before proving compact-history restoration; the setter's change boolean is not under test.
    _ = screen.setLineGeometry(0, .single_width);
    try std.testing.expect(screen.scrollDownFromHistory(1).changed);
    try std.testing.expectEqual(@as(u32, 0), screen.historyCount());
    try std.testing.expectEqual(Screen.LineGeometry.double_width, screen.lineGeometry(0));
    try std.testing.expectEqual(@as(u21, 'A'), screen.cellAt(0, 0));
    try std.testing.expectEqual(@as(u21, 'B'), screen.cellAt(0, 1));
}

test "resize preserves styled blank state without extending logical output text" {
    var screen = try Screen.initWithCellsAndHistory(
        std.testing.allocator,
        2,
        10,
        4,
    );
    defer screen.deinit(std.testing.allocator);

    screen.writeText("A");
    screen.current_attrs.bg = Screen.Color.rgbComponents(10, 20, 30);
    screen.cursor.setPositionByClient(0, 5);
    try std.testing.expect(screen.eraseChars(1).changed);

    const before = screen.cellInfoAt(0, 5);
    try std.testing.expectEqual(@as(u32, 0), before.codepoint);
    try std.testing.expect(!std.meta.eql(before, blank_cell));

    const text_before = try copyOpenOutputLine(
        std.testing.allocator,
        &screen,
        64,
    );
    defer std.testing.allocator.free(text_before);
    try std.testing.expectEqualStrings("A", text_before);

    try screen.resize(std.testing.allocator, 2, 12);

    try std.testing.expectEqualDeep(before, screen.cellInfoAt(0, 5));
    const text_after = try copyOpenOutputLine(
        std.testing.allocator,
        &screen,
        64,
    );
    defer std.testing.allocator.free(text_after);
    try std.testing.expectEqualStrings("A", text_after);
}

test "lazy projected history allocation failure loses only incoming row and later succeeds" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var screen = try Screen.initWithCellsAndHistory(failing.allocator(), 1, 2, 4);
    defer screen.deinit(failing.allocator());
    var value = blank_cell;
    value.codepoint = 'a';
    screen.cells.?[0] = value;

    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, screen.storeHistoryRow(0));
    try std.testing.expectEqual(@as(u64, 0), screen.history_loss_generation);
    try std.testing.expectEqual(@as(u32, 'a'), screen.cells.?[0].codepoint);
    failing.fail_index = failing.alloc_index;
    screen.scrollUp();
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(@as(u64, 1), screen.history_loss_generation);
    try std.testing.expectEqual(@as(u32, 0), screen.historyCount());
    try std.testing.expectEqual(@as(u32, 0), screen.historyRowBase());

    failing.fail_index = std.math.maxInt(usize);
    screen.writeText("a");
    try screen.storeHistoryRow(0);
    try std.testing.expectEqual(@as(u64, 1), screen.history_loss_generation);
    try std.testing.expectEqual(@as(u32, 1), screen.historyCount());
    try std.testing.expectEqual(@as(u21, 'a'), screen.historyRowAt(0, 0));
}

test "history constructor releases every partially acquired scalar owner" {
    const allocation_failure_limit = 32;
    var fail_index: usize = 0;
    while (fail_index < allocation_failure_limit) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(
            std.testing.allocator,
            .{ .fail_index = fail_index },
        );
        var screen = Screen.initWithCellsAndHistory(
            failing.allocator(),
            2,
            4,
            8,
        ) catch |failure| {
            try std.testing.expectEqual(error.OutOfMemory, failure);
            try std.testing.expect(failing.has_induced_failure);
            continue;
        };
        screen.deinit(failing.allocator());
        try std.testing.expect(!failing.has_induced_failure);
        break;
    }
    try std.testing.expect(fail_index < allocation_failure_limit);
}

test "projected eviction freezes only the incomplete oldest logical prefix" {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 1, 2, 2);
    defer screen.deinit(std.testing.allocator);

    const rows = [_]struct { text: [2]u8, wrapped: bool }{
        .{ .text = "AA".*, .wrapped = true },
        .{ .text = "BB".*, .wrapped = true },
        .{ .text = "CC".*, .wrapped = true },
        .{ .text = "DD".*, .wrapped = false },
        .{ .text = "EE".*, .wrapped = false },
        .{ .text = "FF".*, .wrapped = false },
    };
    for (rows, 0..) |row, index| {
        screen.clearRowRange(0, 0, screen.cols);
        screen.cells.?[0].codepoint = row.text[0];
        screen.cells.?[1].codepoint = row.text[1];
        screen.setRowWrapped(0, row.wrapped);
        try screen.storeHistoryRow(0);
        switch (index) {
            2 => {
                try std.testing.expect(screen.history_boundary_active);
                try std.testing.expectEqualStrings(
                    "AA",
                    screen.history_boundary_text.?[0..screen.history_boundary_stored],
                );
            },
            3 => try std.testing.expectEqualStrings(
                "AABB",
                screen.history_boundary_text.?[0..screen.history_boundary_stored],
            ),
            4 => try std.testing.expectEqualStrings(
                "AABBCC",
                screen.history_boundary_text.?[0..screen.history_boundary_stored],
            ),
            5 => {
                try std.testing.expect(!screen.history_boundary_active);
                try std.testing.expectEqual(@as(usize, 0), screen.history_boundary_total);
            },
            else => {},
        }
    }
    try std.testing.expectEqual(@as(u32, 4), screen.historyRowBase());
}

test "logical output byte bound evicts complete oldest lines" {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 2, 2, 4);
    defer screen.deinit(std.testing.allocator);
    const line_bytes = Screen.retained_output_bytes_max / 2 + 1;
    const first = try std.testing.allocator.alloc(u8, line_bytes);
    defer std.testing.allocator.free(first);
    @memset(first, 'a');
    screen.retainOutputText(first);
    const second = try std.testing.allocator.alloc(u8, line_bytes);
    defer std.testing.allocator.free(second);
    @memset(second, 'b');
    screen.retainOutputText(second);

    try std.testing.expectEqual(@as(u16, 1), screen.output_lines_count);
    try std.testing.expectEqual(@as(u64, 2), screen.output_lines.?[@intCast(screen.output_lines_start)].id);
    try std.testing.expectEqual(line_bytes, screen.output_bytes);
}

test "logical output byte ring preserves payload across physical wrap" {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 2, 2, 4);
    defer screen.deinit(std.testing.allocator);
    const first_len = 600 * 1024;
    const later_len = 300 * 1024;
    const first = try std.testing.allocator.alloc(u8, first_len);
    defer std.testing.allocator.free(first);
    @memset(first, 'a');
    const second = try std.testing.allocator.alloc(u8, later_len);
    defer std.testing.allocator.free(second);
    @memset(second, 'b');
    const third = try std.testing.allocator.alloc(u8, later_len);
    defer std.testing.allocator.free(third);
    @memset(third, 'c');

    screen.retainOutputText(first);
    screen.retainOutputText(second);
    screen.retainOutputText(third);

    try std.testing.expectEqual(@as(u16, 2), screen.output_lines_count);
    try std.testing.expectEqual(@as(usize, later_len * 2), screen.output_bytes);
    const lines = screen.output_lines.?;
    const second_line = lines[@intCast(screen.output_lines_start)];
    const third_slot = (screen.output_lines_start + 1) % @as(u32, @intCast(lines.len));
    const third_line = lines[@intCast(third_slot)];
    try std.testing.expectEqual(@as(u64, 2), second_line.id);
    try std.testing.expectEqual(@as(u64, 3), third_line.id);
    const storage = screen.output_text.?;
    const second_text = switch (second_line.value) {
        .text => |text| text,
        .loss => return error.UnexpectedOutputLoss,
    };
    const third_text = switch (third_line.value) {
        .text => |text| text,
        .loss => return error.UnexpectedOutputLoss,
    };
    const second_slices = second_text.slices(storage);
    try std.testing.expectEqual(@as(usize, later_len), second_slices[0].len);
    try std.testing.expectEqual(@as(usize, 0), second_slices[1].len);
    try std.testing.expectEqualSlices(u8, second, second_slices[0]);
    const third_slices = third_text.slices(storage);
    try std.testing.expect(third_slices[0].len > 0);
    try std.testing.expect(third_slices[1].len > 0);
    try std.testing.expectEqual(later_len, third_slices[0].len + third_slices[1].len);
    try std.testing.expectEqualSlices(u8, third[0..third_slices[0].len], third_slices[0]);
    try std.testing.expectEqualSlices(u8, third[third_slices[0].len..], third_slices[1]);
}

test "resize preserves a physically wrapped logical output ring" {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 2, 2, 4);
    defer screen.deinit(std.testing.allocator);
    const first_len = 600 * 1024;
    const later_len = 300 * 1024;
    const first = try std.testing.allocator.alloc(u8, first_len);
    defer std.testing.allocator.free(first);
    @memset(first, 'a');
    const second = try std.testing.allocator.alloc(u8, later_len);
    defer std.testing.allocator.free(second);
    @memset(second, 'b');
    const third = try std.testing.allocator.alloc(u8, later_len);
    defer std.testing.allocator.free(third);
    @memset(third, 'c');

    screen.retainOutputText(first);
    screen.retainOutputText(second);
    screen.retainOutputText(third);
    try screen.resize(std.testing.allocator, 3, 3);

    try std.testing.expectEqual(@as(u16, 2), screen.output_lines_count);
    const lines = screen.output_lines.?;
    const second_line = lines[@intCast(screen.output_lines_start)];
    const third_slot = (screen.output_lines_start + 1) % @as(u32, @intCast(lines.len));
    const third_line = lines[@intCast(third_slot)];
    const storage = screen.output_text.?;
    const second_text = switch (second_line.value) {
        .text => |text| text,
        .loss => return error.UnexpectedOutputLoss,
    };
    const third_text = switch (third_line.value) {
        .text => |text| text,
        .loss => return error.UnexpectedOutputLoss,
    };
    const second_slices = second_text.slices(storage);
    try std.testing.expectEqualSlices(u8, second, second_slices[0]);
    try std.testing.expectEqual(@as(usize, 0), second_slices[1].len);
    const third_slices = third_text.slices(storage);
    try std.testing.expectEqualSlices(u8, third[0..third_slices[0].len], third_slices[0]);
    try std.testing.expectEqualSlices(u8, third[third_slices[0].len..], third_slices[1]);
}

test "logical output accepts its exact per-line byte bound" {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 2, 2, 2);
    defer screen.deinit(std.testing.allocator);
    const maximum = try std.testing.allocator.alloc(u8, logical_output_line_bytes_max);
    defer std.testing.allocator.free(maximum);
    @memset(maximum, 'x');
    screen.retainOutputText(maximum);

    try std.testing.expectEqual(@as(u16, 1), screen.output_lines_count);
    try std.testing.expectEqual(logical_output_line_bytes_max, screen.output_bytes);
}

test "logical line scalar sidecar stays lazy until external scalars arrive" {
    var source = try scalar_storage.Storage.init(std.testing.allocator, 3);
    defer source.deinit();

    var inline_cell = blank_cell;
    inline_cell.codepoint = 'a';
    inline_cell.combining_len = scalar_storage.inline_scalars - 1;
    inline_cell.combining = .{ 0x0300, 0x0301, 0x0302 };

    var line = LogicalLine{};
    defer line.deinit(std.testing.allocator);
    try appendLogicalCells(
        std.testing.allocator,
        &line,
        &.{inline_cell},
        &source,
        0,
    );
    try std.testing.expect(line.scalars == null);
    try std.testing.expectEqualDeep(inline_cell, line.cells.items[0]);

    var external_cell = blank_cell;
    external_cell.codepoint = 'b';
    external_cell.combining_len = scalar_storage.inline_scalars;
    external_cell.combining = .{ 0x0310, 0x0311, 0x0312 };
    const external_tail = [_]u32{0x0313};
    try source.set(1, 0, &external_tail);
    try appendLogicalCells(
        std.testing.allocator,
        &line,
        &.{external_cell},
        &source,
        1,
    );
    try std.testing.expect(line.scalars != null);
    try std.testing.expectEqualSlices(
        u32,
        &external_tail,
        try line.scalars.?.tail(1, external_cell.combining_len),
    );

    var later_inline = blank_cell;
    later_inline.codepoint = 'c';
    try appendLogicalCells(
        std.testing.allocator,
        &line,
        &.{later_inline},
        &source,
        2,
    );
    try std.testing.expectEqual(@as(usize, 3), line.cells.items.len);
    try std.testing.expectEqualSlices(
        u32,
        &external_tail,
        try line.scalars.?.tail(1, external_cell.combining_len),
    );
    try std.testing.expectEqualDeep(later_inline, line.cells.items[2]);
}

test "scroll rows preserve scalar tails while transferring cell metadata" {
    var screen = try Screen.initWithCells(std.testing.allocator, 3, 2);
    defer screen.deinit(std.testing.allocator);

    var source = blank_cell;
    source.codepoint = 'a';
    source.combining_len = scalar_storage.maximum_scalars - 1;
    source.combining = .{ 0x0300, 0x0301, 0x0302 };
    var tail: [scalar_storage.maximum_tail_scalars]u32 = undefined;
    for (&tail, 0..) |*scalar, index|
        scalar.* = 0x0400 + @as(u32, @intCast(index));
    try screen.scalars.?.set(0, 0, &tail);
    screen.cells.?[0] = source;

    try std.testing.expect(screen.scrollDownRegion(0, 2, 1));
    try std.testing.expectEqual(blank_cell, screen.cells.?[@intCast(screen.rowStart(0))]);
    const middle = screen.rowStart(1);
    try std.testing.expectEqual(source, screen.cells.?[@intCast(middle)]);
    try std.testing.expectEqualSlices(
        u32,
        &tail,
        try screen.scalars.?.tail(middle, source.combining_len),
    );

    try std.testing.expect(screen.scrollUpRegion(0, 2, 1));
    const top = screen.rowStart(0);
    try std.testing.expectEqual(source, screen.cells.?[@intCast(top)]);
    try std.testing.expectEqualSlices(
        u32,
        &tail,
        try screen.scalars.?.tail(top, source.combining_len),
    );
}

test "only full-width scroll regions anchored at row zero feed projected history" {
    var anchored = try Screen.initWithCellsAndHistory(std.testing.allocator, 4, 4, 8);
    defer anchored.deinit(std.testing.allocator);
    anchored.cells.?[@intCast(anchored.rowStart(0))].codepoint = 'A';
    try std.testing.expect(anchored.scrollUpRegion(0, 2, 1));
    try std.testing.expectEqual(@as(u32, 1), anchored.historyCount());
    try std.testing.expectEqual(@as(u21, 'A'), anchored.historyRowAt(0, 0));

    var lower = try Screen.initWithCellsAndHistory(std.testing.allocator, 4, 4, 8);
    defer lower.deinit(std.testing.allocator);
    lower.cells.?[@intCast(lower.rowStart(1))].codepoint = 'B';
    try std.testing.expect(lower.scrollUpRegion(1, 2, 1));
    try std.testing.expectEqual(@as(u32, 0), lower.historyCount());

    var narrowed = try Screen.initWithCellsAndHistory(std.testing.allocator, 4, 4, 8);
    defer narrowed.deinit(std.testing.allocator);
    narrowed.left_right_margin_mode = true;
    narrowed.left_margin = 1;
    narrowed.right_margin = 2;
    narrowed.cells.?[@intCast(narrowed.rowStart(0) + 1)].codepoint = 'C';
    try std.testing.expect(narrowed.scrollUpRegion(0, 2, 1));
    try std.testing.expectEqual(@as(u32, 0), narrowed.historyCount());
}

test "partial row scroll preserves inline grapheme cells without scalar tails" {
    var screen = try Screen.initWithCells(std.testing.allocator, 4, 3);
    defer screen.deinit(std.testing.allocator);

    var source = blank_cell;
    source.codepoint = 'a';
    source.combining_len = 2;
    source.combining[0] = 0x0300;
    source.combining[1] = 0x0301;
    screen.cells.?[@intCast(screen.rowStart(1))] = source;

    try std.testing.expect(screen.scrollDownRegion(1, 3, 1));
    try std.testing.expectEqual(source, screen.cells.?[@intCast(screen.rowStart(2))]);
    try std.testing.expectEqual(scalar_storage.Range.none, screen.scalars.?.ranges[@intCast(screen.rowStart(2))]);
}

test "vertical absolute cursor movement clamps to the retained grid" {
    var screen = try Screen.initWithCells(std.testing.allocator, 2, 4);
    defer screen.deinit(std.testing.allocator);

    try std.testing.expect(screen.moveCursor(.{ .cursor_vertical_absolute = 21 }));
    try std.testing.expectEqual(@as(u16, 1), screen.cursor.row);
    try std.testing.expectEqual(@as(u16, 0), screen.cursor.col);
}

test "bulk retained text matches scalar projection across batches ring wrap and geometry" {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 2, 768, 4);
    defer screen.deinit(std.testing.allocator);
    for (screen.rowCells(0).?, 0..) |*cell, index| {
        cell.* = blank_cell;
        cell.codepoint = 'A' + @as(u32, @intCast(index % 26));
    }
    screen.cursor.setPositionByClient(0, 253);
    try std.testing.expect(screen.writeCodepoint(0xe9));
    try std.testing.expect(screen.writeCodepoint(0x4e2d));
    try std.testing.expect(screen.writeCodepoint('a'));
    for (0..23) |_| try std.testing.expect(screen.writeCodepoint(0x301));
    screen.cursor.setPositionByClient(0, 510);
    try std.testing.expect(screen.writeSizedText("s=2:w=2;X"));
    for (screen.rowCells(0).?[300..305]) |*cell| {
        cell.codepoint = 0;
        cell.attrs.bg = .indexed(2);
    }
    try screen.storeHistoryRow(0);
    try std.testing.expectEqual(@as(u32, 1), screen.historyCount());

    for (0..3) |projection| {
        if (projection == 2) {
            screen.cursor.setPositionByClient(0, 0);
            try std.testing.expect(screen.applyLineGeometry(.double_width));
        }
        const row = screen.retainedRowAt(if (projection == 1) 0 else screen.historyCount());
        var expected: std.ArrayList(u8) = .empty;
        defer expected.deinit(std.testing.allocator);
        var scalars: [scalar_storage.maximum_scalars]u32 = undefined;
        var col: u16 = 0;
        const content_len = screen.retainedRowTextLen(row);
        while (col < content_len) : (col += 1) {
            const cell = row.cellInfoAt(col);
            try appendCellTextBounded(std.testing.allocator, &expected, cell, row.externalScalarsForCell(col, cell, &scalars), 4096);
        }
        try std.testing.expectEqual(expected.items.len, retainedRowTextByteCount(&screen, row));
        const start: u32 = Screen.retained_output_bytes_max - 150;
        var output = OutputTextWriter.init(screen.output_text.?, start);
        writeRetainedRowText(&screen, row, .{ .output = &output });
        try std.testing.expectEqual(expected.items.len, output.count);
        const first_len = @min(expected.items.len, screen.output_text.?.len - start);
        try std.testing.expectEqualSlices(u8, expected.items[0..first_len], screen.output_text.?[start..][0..first_len]);
        try std.testing.expectEqualSlices(u8, expected.items[first_len..], screen.output_text.?[0 .. expected.items.len - first_len]);
        var boundary: [300]u8 = undefined;
        var prefix = HistoryBoundaryWriter{ .storage = &boundary, .stored = 0, .total = 0 };
        writeRetainedRowText(&screen, row, .{ .history_boundary = &prefix });
        try std.testing.expectEqual(expected.items.len, prefix.total);
        try std.testing.expectEqual(@min(expected.items.len, boundary.len), prefix.stored);
        try std.testing.expectEqualSlices(u8, expected.items[0..prefix.stored], boundary[0..prefix.stored]);
    }
}

test "row scan buckets are conservative upper bounds" {
    var line_cols: u16 = 1;
    while (line_cols <= 512) : (line_cols += 1) {
        try std.testing.expectEqual(
            @as(u16, 0),
            Screen.decodeRowScanEnd(
                Screen.encodeRowScanEnd(0, line_cols),
                line_cols,
            ),
        );
        var end: u16 = 1;
        while (end <= line_cols) : (end += 1) {
            const code = Screen.encodeRowScanEnd(end, line_cols);
            try std.testing.expect(code > Screen.row_scan_known_empty);
            const decoded = Screen.decodeRowScanEnd(code, line_cols);
            try std.testing.expect(decoded >= end);
            try std.testing.expect(decoded <= line_cols);
        }
    }
}

test "row scan hints preserve canonical state and text extents" {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 3, 16, 4);
    defer screen.deinit(std.testing.allocator);

    const Oracle = struct {
        fn expectRow(value: *const Screen, row: u16) !void {
            const cells = value.visibleRowCells(row);
            const line_cols = value.lineColumnCount(row);
            const wrapped = value.rowWrapped(row);
            try std.testing.expectEqual(
                Screen.retainedCellsLen(cells, line_cols, wrapped, .state),
                value.retainedVisibleCellsLen(row, .state),
            );
            try std.testing.expectEqual(
                Screen.retainedCellsLen(cells, line_cols, wrapped, .text),
                value.retainedVisibleCellsLen(row, .text),
            );
        }

        fn expectAll(value: *const Screen) !void {
            var row: u16 = 0;
            while (row < value.rows) : (row += 1)
                try expectRow(value, row);
        }
    };

    // Fresh rows are deliberately unknown. Even direct internal mutation that
    // bypasses hint maintenance therefore falls back to the canonical scan.
    screen.cells.?[@intCast(screen.rowStart(0) + 14)].codepoint = 'Z';
    try std.testing.expectEqual(@as(u16, 16), screen.rowScanEnd(0));
    try Oracle.expectAll(&screen);

    screen.clearVisibleCells();
    screen.cursor.setPositionByClient(screen.rows - 1, 0);
    screen.scrollUp();

    // The newly reused physical row is canonical blank and therefore becomes
    // the only kind of row allowed to start with a known-empty hint.
    try std.testing.expectEqual(@as(u16, 0), screen.rowScanEnd(screen.rows - 1));
    try Oracle.expectAll(&screen);

    try std.testing.expectEqual(
        @as(usize, 5),
        screen.writePlainAsciiPrefix("HELLO"),
    );
    try std.testing.expect(screen.rowScanEnd(screen.rows - 1) >= 5);
    try std.testing.expect(screen.rowScanEnd(screen.rows - 1) < screen.cols);
    try Oracle.expectAll(&screen);

    // Shrinking/structural mutation discards the hint instead of repairing it.
    screen.cursor.setPositionByClient(screen.rows - 1, 2);
    try std.testing.expect(screen.eraseChars(3).changed);
    try std.testing.expectEqual(screen.cols, screen.rowScanEnd(screen.rows - 1));
    try Oracle.expectAll(&screen);

    // Wrapping changes retained extent semantics but never depends on the hint.
    screen.setRowWrapped(screen.rows - 1, true);
    try Oracle.expectAll(&screen);
}

test "full scroll carries shifted row identities and refreshes recycled rows" {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 4, 4, 8);
    defer screen.deinit(std.testing.allocator);

    var before: [4]u64 = undefined;
    for (&before, 0..) |*generation, row|
        generation.* = screen.rowGeneration(@intCast(row)).?;
    for (before, 0..) |generation, row|
        for (before[row + 1 ..]) |other| try std.testing.expect(generation != other);

    try std.testing.expect(screen.scrollUpRegion(0, screen.rows - 1, 2));

    try std.testing.expectEqual(before[2], screen.rowGeneration(0).?);
    try std.testing.expectEqual(before[3], screen.rowGeneration(1).?);
    const first_recycled = screen.rowGeneration(2).?;
    const second_recycled = screen.rowGeneration(3).?;
    for (before) |generation| {
        try std.testing.expect(generation != first_recycled);
        try std.testing.expect(generation != second_recycled);
    }
    try std.testing.expect(first_recycled != second_recycled);
}

test "one BG fact forgets uncovered colors rather than inventing coverage" {
    var fact = BackgroundSpan.blank(64);
    var truth: [64]u64 = @splat(0);
    fact.write(16, 48, 1);
    @memset(truth[16..48], 1);
    try std.testing.expect(fact.covers(16, 48, 1));
    try std.testing.expect(!fact.covers(0, 16, 0));
    try std.testing.expect(!fact.covers(48, 64, 0));
    fact.write(16, 48, 0);
    @memset(truth[16..48], 0);
    try std.testing.expect(!fact.covers(0, 64, 0));
    fact.write(0, 64, 0);
    try std.testing.expect(fact.covers(0, 64, 0));
    var random = std.Random.DefaultPrng.init(0x62677370616e);
    for (0..4096) |iteration| {
        const first = random.random().uintLessThan(u16, 64);
        const after = first + 1 + random.random().uintLessThan(u16, 64 - first);
        const source = random.random().uintLessThan(u64, 8);
        fact.write(first, after, source);
        @memset(truth[first..after], source);
        try std.testing.expect(fact.start < fact.end and fact.end <= truth.len);
        for (truth[fact.start..fact.end]) |actual| try std.testing.expectEqual(actual, fact.source);
        for (0..8) |offset| {
            const start: u16 = @intCast((iteration + offset * 7) % 64);
            const end: u16 = @intCast(@min(@as(usize, start) + offset + 1, 64));
            if (fact.covers(start, end, truth[start])) {
                for (truth[start..end]) |actual| try std.testing.expectEqual(truth[start], actual);
            }
        }
    }
}

test "complete row-ring revolution refreshes every generation" {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 3, 4, 8);
    defer screen.deinit(std.testing.allocator);

    var before: [3]u64 = undefined;
    for (&before, 0..) |*generation, row|
        generation.* = screen.rowGeneration(@intCast(row)).?;

    try std.testing.expect(screen.scrollUpRegion(0, screen.rows - 1, screen.rows));

    for (before, 0..) |generation, row|
        try std.testing.expect(generation != screen.rowGeneration(@intCast(row)).?);
}

test "nonsemantic cluster hint arms only after multicell sized text" {
    var screen = try Screen.initWithCells(std.testing.allocator, 4, 8);
    defer screen.deinit(std.testing.allocator);

    try std.testing.expect(!screen.nonsemantic_clusters_possible);
    screen.writeText("ABC");
    try std.testing.expect(!screen.nonsemantic_clusters_possible);

    try std.testing.expect(screen.writeSizedText("s=1;Z"));
    try std.testing.expect(!screen.nonsemantic_clusters_possible);

    screen.cursor.setPositionByClient(1, 0);
    try std.testing.expect(screen.writeSizedText("s=2:w=2;Hi"));
    try std.testing.expect(screen.nonsemantic_clusters_possible);
    try std.testing.expect(screen.clearClustersIntersecting(1, 3, 0, 4));
    try std.testing.expect(screen.nonsemantic_clusters_possible);
}

test "full scroll clears only conservative retained-state prefix and preserves blank suffix" {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 3, 16, 8);
    defer screen.deinit(std.testing.allocator);

    screen.reset();
    screen.establishEmptyRowScanEnd(0);
    try std.testing.expectEqual(@as(usize, 3), screen.writePlainAsciiPrefix("ABC"));
    try std.testing.expect(screen.rowScanEnd(0) >= 3);
    try std.testing.expect(screen.rowScanEnd(0) < screen.cols);

    const outgoing_physical = screen.row_origin;
    const suffix_start = @as(u32, outgoing_physical) * @as(u32, screen.cols) + screen.rowScanEnd(0);
    for (screen.cells.?[@intCast(suffix_start)..@intCast((@as(u32, outgoing_physical) + 1) * screen.cols)]) |cell|
        try std.testing.expectEqualDeep(blank_cell, cell);

    try std.testing.expect(screen.scrollUpRegion(0, screen.rows - 1, 1));
    const bottom = screen.rows - 1;
    for (screen.visibleRowCells(bottom)) |cell|
        try std.testing.expectEqualDeep(blank_cell, cell);
    try std.testing.expectEqual(@as(u16, 0), screen.rowScanEnd(bottom));
}

test "staged output writer wraps physical storage without publishing metadata" {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 2, 8, 4);
    defer screen.deinit(std.testing.allocator);

    const start: u32 = Screen.retained_output_bytes_max - 2;
    var writer = StagedOutputTextWriter.init(
        screen.output_text.?,
        start,
        4,
    );
    writer.write("ABCD");

    try std.testing.expectEqual(@as(usize, 4), writer.stored);
    try std.testing.expectEqual(@as(usize, 4), writer.total);
    try std.testing.expectEqualStrings(
        "AB",
        screen.output_text.?[Screen.retained_output_bytes_max - 2 ..],
    );
    try std.testing.expectEqualStrings("CD", screen.output_text.?[0..2]);
    try std.testing.expectEqual(@as(u16, 0), screen.output_lines_count);
    try std.testing.expectEqual(@as(usize, 0), screen.output_bytes);
}

test "staged output under byte pressure preserves retained owner until fallback" {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 2, 8, 4);
    defer screen.deinit(std.testing.allocator);

    const line_len = 600 * 1024;
    const first = try std.testing.allocator.alloc(u8, line_len);
    defer std.testing.allocator.free(first);
    @memset(first, 'a');
    const second = try std.testing.allocator.alloc(u8, line_len);
    defer std.testing.allocator.free(second);
    @memset(second, 'b');

    screen.retainOutputText(first);
    const start = screen.outputTextTail();
    var writer = StagedOutputTextWriter.init(
        screen.output_text.?,
        start,
        Screen.retained_output_bytes_max - screen.output_bytes,
    );
    writer.write(second);

    try std.testing.expect(writer.stored < writer.total);
    try std.testing.expectEqual(@as(u16, 1), screen.output_lines_count);
    try std.testing.expectEqual(line_len, screen.output_bytes);
    const retained = screen.output_lines.?[@intCast(screen.output_lines_start)];
    const retained_text = switch (retained.value) {
        .text => |text| text,
        .loss => return error.UnexpectedOutputLoss,
    };
    const retained_slices = retained_text.slices(screen.output_text.?);
    try std.testing.expectEqualSlices(u8, first, retained_slices[0]);
    try std.testing.expectEqual(@as(usize, 0), retained_slices[1].len);

    screen.retainOutputText(second);
    try std.testing.expectEqual(@as(u16, 1), screen.output_lines_count);
    try std.testing.expectEqual(line_len, screen.output_bytes);
    const replacement = screen.output_lines.?[@intCast(screen.output_lines_start)];
    try std.testing.expectEqual(@as(u64, 2), replacement.id);
    const replacement_text = switch (replacement.value) {
        .text => |text| text,
        .loss => return error.UnexpectedOutputLoss,
    };
    const replacement_slices = replacement_text.slices(screen.output_text.?);
    try std.testing.expectEqualSlices(u8, second, replacement_slices[0]);
    try std.testing.expectEqual(@as(usize, 0), replacement_slices[1].len);
}

test "plain ASCII uses canonical empty-row state without losing attribute fallback" {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 2, 8, 4);
    defer screen.deinit(std.testing.allocator);

    screen.clearVisibleCells();
    screen.establishEmptyRowScanEnd(0);
    screen.cursor.setPositionByClient(0, 0);
    try std.testing.expectEqual(@as(usize, 3), screen.writePlainAsciiPrefix("ABC"));
    var expected = blank_cell;
    expected.codepoint = 'A';
    try std.testing.expectEqualDeep(expected, screen.visibleRowCells(0)[0]);
    expected.codepoint = 'B';
    try std.testing.expectEqualDeep(expected, screen.visibleRowCells(0)[1]);
    expected.codepoint = 'C';
    try std.testing.expectEqualDeep(expected, screen.visibleRowCells(0)[2]);

    screen.clearVisibleCells();
    screen.establishEmptyRowScanEnd(1);
    screen.cursor.setPositionByClient(1, 0);
    screen.current_attrs.bold = true;
    try std.testing.expectEqual(@as(usize, 1), screen.writePlainAsciiPrefix("Z"));
    try std.testing.expect(screen.visibleRowCells(1)[0].attrs.bold);
}

test "ordinary ASCII overwrite replaces complete rendition and stops before controls" {
    var screen = try Screen.initWithCells(std.testing.allocator, 2, 8);
    defer screen.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 8), screen.writePlainAsciiPrefix("ABCDEFGH"));
    screen.cursor.setColByClient(0);
    screen.wrap_pending = false;
    var attrs = initial_cell_attrs;
    attrs.fg = .{ .kind = .rgb, .value = 0x123456 };
    attrs.bg = .{ .kind = .indexed, .value = 5 };
    attrs.font = 9;
    attrs.baseline = .raised;
    attrs.bold = true;
    attrs.dim = true;
    attrs.italic = true;
    attrs.blink = true;
    attrs.blink_fast = true;
    attrs.reverse = true;
    attrs.invisible = true;
    attrs.underline = true;
    attrs.strikethrough = true;
    attrs.underline_style = .curly;
    attrs.underline_color = .{ .kind = .rgb, .value = 0xabcdef };
    attrs.protected = .iso;
    attrs.link_id = 42;
    screen.current_attrs = attrs;
    try std.testing.expectEqual(@as(usize, 3), screen.writePlainAsciiPrefix("xyz\n"));
    for ("xyz", 0..) |byte, col| {
        var expected = blank_cell;
        expected.codepoint = byte;
        expected.attrs = attrs;
        try std.testing.expectEqualDeep(expected, screen.cellInfoAt(0, @intCast(col)));
    }
    try std.testing.expectEqual(@as(u16, 3), screen.cursor.col);
    try std.testing.expectEqual(@as(u32, 'D'), screen.cellInfoAt(0, 3).codepoint);
    try std.testing.expectEqualDeep(initial_cell_attrs, screen.cellInfoAt(0, 3).attrs);
}

test "maximum-height rotated rows preserve cell metadata and ASCII destinations" {
    var screen = try Screen.initWithCells(std.testing.allocator, std.math.maxInt(u16), 1);
    defer screen.deinit(std.testing.allocator);
    const cells = screen.cells.?;
    cells[0].codepoint = 'A';
    cells[1].codepoint = 'B';
    cells[32767].codepoint = 'C';
    cells[32768].codepoint = 'D';
    cells[65533].codepoint = 'E';
    cells[65534].codepoint = 'F';
    screen.row_flags.?[1] |= Screen.row_wrapped_bit;
    screen.row_origin = 32768;
    try std.testing.expectEqual(@as(u32, 'D'), screen.cellInfoAt(0, 0).codepoint);
    try std.testing.expectEqual(@as(u32, 'B'), screen.cellInfoAt(32768, 0).codepoint);
    try std.testing.expectEqual(@as(?u64, 2), screen.rowGeneration(32768));
    try std.testing.expect(screen.rowWrapped(32768));
    screen.cursor.setPositionStructural(32768, 0);
    try std.testing.expectEqual(@as(usize, 1), screen.writePlainAsciiPrefix("Z"));
    try std.testing.expectEqual(@as(u32, 'Z'), cells[1].codepoint);
    screen.row_origin = 65534;
    try std.testing.expectEqual(@as(u32, 'F'), screen.cellInfoAt(0, 0).codepoint);
    try std.testing.expectEqual(@as(u32, 'A'), screen.cellInfoAt(1, 0).codepoint);
    try std.testing.expectEqual(@as(u32, 'E'), screen.cellInfoAt(65534, 0).codepoint);
    try std.testing.expectEqual(@as(u32, 0), screen.cellInfoAt(65535, 0).codepoint);
    try std.testing.expect(screen.rowGeneration(65535) == null);
    try std.testing.expect(!screen.rowWrapped(65535));
}

test "row-ring rotations keep cell flags and identity in one physical order" {
    var screen = try Screen.initWithCells(std.testing.allocator, 7, 1);
    defer screen.deinit(std.testing.allocator);
    var expected = [_]u32{ 'a', 'b', 'c', 'd', 'e', 'f', 'g' };
    for (expected, 0..) |cp, i| {
        screen.cells.?[i].codepoint = cp;
        if (i % 2 == 1) screen.row_flags.?[i] |= Screen.row_wrapped_bit;
    }
    for (0..expected.len) |origin| {
        screen.row_origin = @intCast(origin);
        for (expected, 0..) |cp, row| {
            try std.testing.expectEqual(cp, screen.cellInfoAt(@intCast(row), 0).codepoint);
            try std.testing.expectEqual(@as(?u64, cp - 'a' + 1), screen.rowGeneration(@intCast(row)));
            try std.testing.expectEqual((cp - 'a') % 2 == 1, screen.rowWrapped(@intCast(row)));
        }
        const first = expected[0];
        @memmove(expected[0 .. expected.len - 1], expected[1..]);
        expected[expected.len - 1] = first;
    }
    const empty = Screen.init(0, 0);
    try std.testing.expectEqual(@as(u32, 0), empty.rowStart(0));
    try std.testing.expect(!empty.rowWrapped(0));
    try std.testing.expect(empty.rowGeneration(0) == null);
}

test "experimental growing screen preserves graphemes across allocation failure" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var screen = try Screen.initWithCells(failing.allocator(), 1, 512);
    defer screen.deinit(failing.allocator());
    failing.fail_index = failing.alloc_index;
    var failed = false;
    for (0..512) |_| {
        try std.testing.expect(try screen.writeCodepointGrowing('e'));
        for (0..8) |_| {
            const accepted = screen.writeCodepointGrowing(0x301) catch |failure| switch (failure) {
                error.OutOfMemory => blk: {
                    try std.testing.expect(!failed);
                    failed = true;
                    failing.fail_index = std.math.maxInt(usize);
                    break :blk try screen.writeCodepointGrowing(0x301);
                },
                error.ScalarCapacity, error.HistoryCapacity => return failure,
            };
            try std.testing.expect(accepted);
        }
    }
    try std.testing.expect(failed);
    const expected = [_]u32{ 'e', 0x301, 0x301, 0x301, 0x301, 0x301, 0x301, 0x301, 0x301 };
    var actual: [scalar_storage.maximum_scalars]u32 = undefined;
    for (0..512) |col| try std.testing.expectEqualSlices(u32, &expected, screen.cellScalarsAt(0, @intCast(col), &actual));
}

test "growing REP reports partial progress and resumes without repeating twice" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var screen = try Screen.initWithCells(failing.allocator(), 1, 512);
    defer screen.deinit(failing.allocator());
    try std.testing.expect(try screen.writeCodepointGrowing('e'));
    for (0..8) |_| try std.testing.expect(try screen.writeCodepointGrowing(0x301));
    failing.fail_index = failing.alloc_index;
    const partial = screen.repeatPrecedingGrowing(511);
    try std.testing.expect(partial.completed > 0 and partial.completed < 511);
    try std.testing.expectEqual(error.OutOfMemory, partial.blocked.?);
    const held_cursor = screen.cursor;
    const blocked = screen.repeatPrecedingGrowing(511 - partial.completed);
    try std.testing.expectEqual(@as(u16, 0), blocked.completed);
    try std.testing.expectEqual(error.OutOfMemory, blocked.blocked.?);
    try std.testing.expectEqualDeep(held_cursor, screen.cursor);
    failing.fail_index = std.math.maxInt(usize);
    const rest = screen.repeatPrecedingGrowing(511 - partial.completed);
    try std.testing.expectEqual(@as(u16, 511) - partial.completed, rest.completed);
    try std.testing.expect(rest.blocked == null);
    const expected = [_]u32{ 'e', 0x301, 0x301, 0x301, 0x301, 0x301, 0x301, 0x301, 0x301 };
    var actual: [scalar_storage.maximum_scalars]u32 = undefined;
    for (0..512) |col| try std.testing.expectEqualSlices(u32, &expected, screen.cellScalarsAt(0, @intCast(col), &actual));
}

test "growing OSC 66 resumes at the first uncommitted cluster" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var screen = try Screen.initWithCells(failing.allocator(), 1, 512);
    defer screen.deinit(failing.allocator());
    const cluster = "e\u{0301}\u{0302}\u{0303}\u{0304}\u{0305}\u{0306}\u{0307}\u{0308}";
    var payload: [8192]u8 = undefined;
    @memcpy(payload[0..4], "s=1;");
    var length: usize = 4;
    for (0..210) |_| {
        @memcpy(payload[length..][0..cluster.len], cluster);
        length += cluster.len;
    }
    const seed = screen.writeSizedTextGrowing(payload[0..length], 0);
    try std.testing.expect(seed.changed and seed.blocked == null);
    try std.testing.expectEqual(length - 4, seed.next_offset);
    try std.testing.expectEqual(@as(u16, 210), screen.cursor.col);
    length = 4;
    for (0..240) |_| {
        @memcpy(payload[length..][0..cluster.len], cluster);
        length += cluster.len;
    }
    failing.fail_index = failing.alloc_index;
    const partial = screen.writeSizedTextGrowing(payload[0..length], 0);
    try std.testing.expectEqual(error.OutOfMemory, partial.blocked.?);
    try std.testing.expect(partial.changed and partial.next_offset > 0 and partial.next_offset < length - 4);
    const held_cursor = screen.cursor;
    const still_blocked = screen.writeSizedTextGrowing(payload[0..length], partial.next_offset);
    try std.testing.expectEqual(error.OutOfMemory, still_blocked.blocked.?);
    try std.testing.expectEqual(partial.next_offset, still_blocked.next_offset);
    try std.testing.expect(!still_blocked.changed);
    try std.testing.expectEqualDeep(held_cursor, screen.cursor);
    failing.fail_index = std.math.maxInt(usize);
    const resumed = screen.writeSizedTextGrowing(payload[0..length], partial.next_offset);
    try std.testing.expect(resumed.blocked == null);
    try std.testing.expectEqual(length - 4, resumed.next_offset);
    const expected = [_]u32{ 'e', 0x301, 0x302, 0x303, 0x304, 0x305, 0x306, 0x307, 0x308 };
    var actual: [scalar_storage.maximum_scalars]u32 = undefined;
    for (0..450) |col| try std.testing.expectEqualSlices(u32, &expected, screen.cellScalarsAt(0, @intCast(col), &actual));
}

test "history scroll returns only committed restore and ordinary step counts" {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 3, 4, 4);
    defer screen.deinit(std.testing.allocator);
    screen.writeText("held");
    try screen.storeHistoryRow(0);
    try std.testing.expectEqual(@as(u32, 1), screen.historyCount());

    const mixed = screen.scrollDownFromHistory(3);
    try std.testing.expect(mixed.changed);
    try std.testing.expectEqual(@as(u16, 1), mixed.restored);
    try std.testing.expectEqual(@as(u16, 2), mixed.without_history);
    try std.testing.expectEqual(@as(u32, 0), screen.historyCount());

    const empty = screen.scrollDownFromHistory(2);
    try std.testing.expect(empty.changed);
    try std.testing.expectEqual(@as(u16, 0), empty.restored);
    try std.testing.expectEqual(@as(u16, 2), empty.without_history);

    const no_op = screen.scrollDownFromHistory(0);
    try std.testing.expectEqual(@as(u16, 0), no_op.restored);
    try std.testing.expectEqual(@as(u16, 0), no_op.without_history);
}

test "history restore grows scalar storage for accepted dense row" {
    const cols: u16 = 102;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var screen = try Screen.initWithCellsAndHistory(failing.allocator(), 2, cols, 2);
    defer screen.deinit(failing.allocator());
    const tail: [scalar_storage.maximum_tail_scalars]u32 = @splat(0x301);
    var value = blank_cell;
    value.codepoint = 'e';
    value.combining = .{ 0x301, 0x301, 0x301 };
    value.combining_len = scalar_storage.maximum_scalars - 1;
    const source = screen.rowStart(1);
    for (0..cols) |col| {
        try screen.scalars.?.setGrowing(source + col, 0, &tail);
        screen.cells.?[source + col] = value;
    }
    try screen.storeHistoryRow(1);
    try std.testing.expectEqual(@as(u32, 1), screen.historyCount());
    screen.clearRowRange(1, 0, cols);
    const retained = screen.rowStart(0);
    for (0..100) |col| {
        try screen.scalars.?.setGrowing(retained + col, 0, &tail);
        screen.cells.?[retained + col] = value;
    }
    failing.fail_index = failing.alloc_index;
    const blocked = screen.scrollDownFromHistory(1);
    try std.testing.expect(!blocked.changed);
    try std.testing.expectEqual(@as(u16, 0), blocked.restored);
    try std.testing.expectEqual(@as(u16, 0), blocked.without_history);
    try std.testing.expectEqual(@as(u32, 1), screen.historyCount());
    for (0..100) |col| {
        var scalars: [scalar_storage.maximum_scalars]u32 = undefined;
        const actual = screen.cellScalarsAt(0, @intCast(col), &scalars);
        try std.testing.expectEqual(@as(usize, scalar_storage.maximum_scalars), actual.len);
        try std.testing.expectEqual(@as(u32, 'e'), actual[0]);
        for (actual[1..]) |scalar| try std.testing.expectEqual(@as(u32, 0x301), scalar);
    }
    failing.fail_index = std.math.maxInt(usize);
    const restored = screen.scrollDownFromHistory(1);
    try std.testing.expect(restored.changed);
    try std.testing.expectEqual(@as(u16, 1), restored.restored);
    try std.testing.expectEqual(@as(u16, 0), restored.without_history);
    try std.testing.expectEqual(@as(u32, 0), screen.historyCount());
    for (0..cols) |col| {
        var scalars: [scalar_storage.maximum_scalars]u32 = undefined;
        const actual = screen.cellScalarsAt(0, @intCast(col), &scalars);
        try std.testing.expectEqual(@as(usize, scalar_storage.maximum_scalars), actual.len);
        try std.testing.expectEqual(@as(u32, 'e'), actual[0]);
        for (actual[1..]) |scalar| try std.testing.expectEqual(@as(u32, 0x301), scalar);
    }
}

test "history restore reuses all outgoing row scalar ranges without allocating" {
    const cols: u16 = 102;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var screen = try Screen.initWithCellsAndHistory(failing.allocator(), 2, cols, 2);
    defer screen.deinit(failing.allocator());
    const tail: [scalar_storage.maximum_tail_scalars]u32 = @splat(0x301);
    var value = blank_cell;
    value.codepoint = 'e';
    value.combining = .{ 0x301, 0x301, 0x301 };
    value.combining_len = scalar_storage.maximum_scalars - 1;
    const bottom = screen.rowStart(1);
    try screen.scalars.?.setGrowing(bottom, 0, &tail);
    screen.cells.?[bottom] = value;
    try screen.storeHistoryRow(1);
    try std.testing.expectEqual(@as(u32, 1), screen.historyCount());
    screen.clearRowRange(1, 0, cols);
    const top = screen.rowStart(0);
    for (0..101) |col| {
        try screen.scalars.?.setGrowing(top + col, 0, &tail);
        screen.cells.?[top + col] = value;
    }
    try screen.scalars.?.setGrowing(bottom + 101, 0, &tail);
    screen.cells.?[bottom + 101] = value;
    failing.fail_index = failing.alloc_index;
    try std.testing.expect(screen.scrollDownFromHistory(1).changed);
    try std.testing.expectEqual(@as(u32, 0), screen.historyCount());
    var actual: [scalar_storage.maximum_scalars]u32 = undefined;
    const restored = screen.cellScalarsAt(0, 0, &actual);
    try std.testing.expectEqual(@as(usize, scalar_storage.maximum_scalars), restored.len);
    try std.testing.expectEqual(@as(u32, 'e'), restored[0]);
    for (restored[1..]) |scalar| try std.testing.expectEqual(@as(u32, 0x301), scalar);
}

test "single scroll reserves history before cluster clearing and retries" {
    for ([_]u16{ 1, 2 }) |bottom| {
        var failures: usize = 0;
        for (0..8) |offset| {
            var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
            var screen = try Screen.initWithCellsAndHistory(failing.allocator(), 3, 8, 4);
            defer screen.deinit(failing.allocator());
            var reference = try Screen.initWithCellsAndHistory(std.testing.allocator, 3, 8, 4);
            defer reference.deinit(std.testing.allocator);
            try std.testing.expect(screen.writeSizedText("s=2:w=2;X\u{0301}\u{0301}\u{0301}\u{0301}"));
            try std.testing.expect(reference.writeSizedText("s=2:w=2;X\u{0301}\u{0301}\u{0301}\u{0301}"));
            screen.current_attrs.bold = true;
            reference.current_attrs.bold = true;
            screen.wrap_pending = true;
            reference.wrap_pending = true;
            const before = try std.testing.allocator.dupe(Screen.Cell, screen.cells.?);
            defer std.testing.allocator.free(before);
            const cursor = screen.cursor;
            failing.fail_index = failing.alloc_index + offset;
            const attempt = screen.tryScrollUpRegionOne(0, bottom);
            if (attempt) |changed| {
                failing.fail_index = std.math.maxInt(usize);
                try std.testing.expect(changed);
                try std.testing.expect(failures >= 3);
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                failures += 1;
                try std.testing.expectEqualSlices(Screen.Cell, before, screen.cells.?);
                try std.testing.expectEqualDeep(cursor, screen.cursor);
                try std.testing.expect(screen.wrap_pending);
                try std.testing.expectEqual(@as(u32, 0), screen.historyCount());
                try std.testing.expectEqual(@as(u64, 0), screen.history_loss_generation);
                failing.fail_index = std.math.maxInt(usize);
                try std.testing.expect(try screen.tryScrollUpRegionOne(0, bottom));
                try std.testing.expect(reference.scrollUpRegion(0, bottom, 1));
                for (0..screen.rows) |row| for (0..screen.cols) |col| {
                    try std.testing.expectEqualDeep(reference.cellInfoAt(@intCast(row), @intCast(col)), screen.cellInfoAt(@intCast(row), @intCast(col)));
                };
                try std.testing.expectEqual(reference.historyCount(), screen.historyCount());
                for (0..screen.cols) |col| try std.testing.expectEqualDeep(reference.historyCellAt(0, @intCast(col)), screen.historyCellAt(0, @intCast(col)));
            }
        } else return error.NoSuccessfulScroll;
    }
}

test "line feed stages history before resetting wrap or cursor" {
    for ([_]bool{ false, true }) |next_line| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var screen = try Screen.initWithCellsAndHistory(failing.allocator(), 2, 8, 4);
        defer screen.deinit(failing.allocator());
        var reference = try Screen.initWithCellsAndHistory(std.testing.allocator, 2, 8, 4);
        defer reference.deinit(std.testing.allocator);
        try std.testing.expect(screen.writeSizedText("s=2:w=2;X"));
        try std.testing.expect(reference.writeSizedText("s=2:w=2;X"));
        screen.cursor.setPositionByClient(1, 4);
        reference.cursor.setPositionByClient(1, 4);
        screen.wrap_pending = true;
        reference.wrap_pending = true;
        const before = try std.testing.allocator.dupe(Screen.Cell, screen.cells.?);
        defer std.testing.allocator.free(before);
        const cursor = screen.cursor;
        failing.fail_index = failing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, screen.prepareLineFeed());
        try std.testing.expectEqualSlices(Screen.Cell, before, screen.cells.?);
        try std.testing.expectEqualDeep(cursor, screen.cursor);
        try std.testing.expect(screen.wrap_pending);
        failing.fail_index = std.math.maxInt(usize);
        var prepared = try screen.prepareLineFeed();
        defer screen.discardLineFeed(&prepared);
        screen.commitLineFeed(&prepared, next_line);
        reference.applyScreen(if (next_line) .next_line else .line_feed);
        try std.testing.expectEqualDeep(reference.cursor, screen.cursor);
        try std.testing.expectEqual(reference.wrap_pending, screen.wrap_pending);
        for (0..screen.rows) |row| for (0..screen.cols) |col| {
            try std.testing.expectEqualDeep(reference.cellInfoAt(@intCast(row), @intCast(col)), screen.cellInfoAt(@intCast(row), @intCast(col)));
        };
        try std.testing.expectEqual(reference.historyCount(), screen.historyCount());
        for (0..screen.cols) |col| try std.testing.expectEqualDeep(reference.historyCellAt(0, @intCast(col)), screen.historyCellAt(0, @intCast(col)));
    }
}

test "ordinary line feed reserves the unchanged row without a second shape" {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 2, 8, 4);
    defer screen.deinit(std.testing.allocator);
    var reference = try Screen.initWithCellsAndHistory(std.testing.allocator, 2, 8, 4);
    defer reference.deinit(std.testing.allocator);
    screen.writeText("ABCD");
    reference.writeText("ABCD");
    screen.cursor.setPositionByClient(1, 4);
    reference.cursor.setPositionByClient(1, 4);
    var prepared = try screen.prepareLineFeed();
    defer screen.discardLineFeed(&prepared);
    try std.testing.expect(!prepared.history.?.must_rebind);
    screen.commitLineFeed(&prepared, false);
    reference.applyScreen(.line_feed);
    try std.testing.expectEqual(reference.historyCount(), screen.historyCount());
    for (0..screen.cols) |col| try std.testing.expectEqualDeep(reference.historyCellAt(0, @intCast(col)), screen.historyCellAt(0, @intCast(col)));
}

test "bottom graphic escapes multicell cluster only after history reservation" {
    for ([_]u16{ 2, 3 }) |rows| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var screen = try Screen.initWithCellsAndHistory(failing.allocator(), rows, 4, 4);
        defer screen.deinit(failing.allocator());
        var reference = try Screen.initWithCellsAndHistory(std.testing.allocator, rows, 4, 4);
        defer reference.deinit(std.testing.allocator);
        screen.scroll_bottom = 1;
        reference.scroll_bottom = 1;
        screen.cursor.setPositionByClient(0, 2);
        reference.cursor.setPositionByClient(0, 2);
        try std.testing.expect(screen.writeSizedText("s=2;X"));
        try std.testing.expect(reference.writeSizedText("s=2;X"));
        screen.cursor.setPositionByClient(1, 2);
        reference.cursor.setPositionByClient(1, 2);
        screen.wrap_pending = false;
        reference.wrap_pending = false;
        const before = try std.testing.allocator.dupe(Screen.Cell, screen.cells.?);
        defer std.testing.allocator.free(before);
        const cursor = screen.cursor;
        failing.fail_index = failing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, screen.writeCodepointGrowing('B'));
        try std.testing.expectEqualSlices(Screen.Cell, before, screen.cells.?);
        try std.testing.expectEqualDeep(cursor, screen.cursor);
        try std.testing.expectEqual(@as(u32, 0), screen.historyCount());
        failing.fail_index = std.math.maxInt(usize);
        try std.testing.expect(try screen.writeCodepointGrowing('B'));
        try std.testing.expect(reference.writeCodepoint('B'));
        try std.testing.expectEqualDeep(reference.cursor, screen.cursor);
        try std.testing.expectEqual(reference.historyCount(), screen.historyCount());
        for (0..screen.rows) |row| for (0..screen.cols) |col| {
            try std.testing.expectEqualDeep(reference.cellInfoAt(@intCast(row), @intCast(col)), screen.cellInfoAt(@intCast(row), @intCast(col)));
        };
        for (0..screen.cols) |col| try std.testing.expectEqualDeep(reference.historyCellAt(0, @intCast(col)), screen.historyCellAt(0, @intCast(col)));
    }
}

test "chained graphic scroll reserves history before the first cursor move" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var screen = try Screen.initWithCellsAndHistory(failing.allocator(), 3, 4, 4);
    defer screen.deinit(failing.allocator());
    var reference = try Screen.initWithCellsAndHistory(std.testing.allocator, 3, 4, 4);
    defer reference.deinit(std.testing.allocator);
    try std.testing.expect(screen.writeSizedText("s=3;X"));
    try std.testing.expect(reference.writeSizedText("s=3;X"));
    screen.cursor.setPositionByClient(1, 3);
    reference.cursor.setPositionByClient(1, 3);
    try std.testing.expect(screen.writeCodepoint('A'));
    try std.testing.expect(reference.writeCodepoint('A'));
    try std.testing.expect(screen.wrap_pending);
    const before = try std.testing.allocator.dupe(Screen.Cell, screen.cells.?);
    defer std.testing.allocator.free(before);
    const cursor = screen.cursor;
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, screen.writeCodepointGrowing(0x4e2d));
    try std.testing.expectEqualSlices(Screen.Cell, before, screen.cells.?);
    try std.testing.expectEqualDeep(cursor, screen.cursor);
    try std.testing.expect(screen.wrap_pending);
    try std.testing.expectEqual(@as(u32, 0), screen.historyCount());
    failing.fail_index = std.math.maxInt(usize);
    try std.testing.expect(try screen.writeCodepointGrowing(0x4e2d));
    try std.testing.expect(reference.writeCodepoint(0x4e2d));
    try std.testing.expectEqualDeep(reference.cursor, screen.cursor);
    try std.testing.expectEqual(reference.historyCount(), screen.historyCount());
    for (0..screen.rows) |row| for (0..screen.cols) |col| {
        try std.testing.expectEqualDeep(reference.cellInfoAt(@intCast(row), @intCast(col)), screen.cellInfoAt(@intCast(row), @intCast(col)));
    };
    for (0..screen.cols) |col| try std.testing.expectEqualDeep(reference.historyCellAt(0, @intCast(col)), screen.historyCellAt(0, @intCast(col)));
}

test "single-row scroll sequence matches bulk scroll across multicell boundaries" {
    const Case = struct { top: u16, bottom: u16, count: u16, cluster_row: u16, partial_width: bool };
    const cases = [_]Case{
        .{ .top = 0, .bottom = 4, .count = 2, .cluster_row = 0, .partial_width = false },
        .{ .top = 0, .bottom = 4, .count = 3, .cluster_row = 2, .partial_width = false },
        .{ .top = 0, .bottom = 3, .count = 2, .cluster_row = 2, .partial_width = false },
        .{ .top = 1, .bottom = 4, .count = 2, .cluster_row = 1, .partial_width = false },
        .{ .top = 0, .bottom = 4, .count = 2, .cluster_row = 1, .partial_width = true },
    };
    for (cases) |case| {
        var bulk = try Screen.initWithCellsAndHistory(std.testing.allocator, 5, 8, 8);
        defer bulk.deinit(std.testing.allocator);
        var single = try Screen.initWithCellsAndHistory(std.testing.allocator, 5, 8, 8);
        defer single.deinit(std.testing.allocator);
        for ([_]*Screen{ &bulk, &single }) |screen| {
            for (0..5) |row| {
                screen.cursor.setPositionByClient(@intCast(row), 0);
                screen.wrap_pending = false;
                screen.writeText("abcdef");
            }
            screen.cursor.setPositionByClient(case.cluster_row, 2);
            screen.wrap_pending = false;
            try std.testing.expect(screen.writeSizedText("s=2;X"));
            if (case.partial_width) {
                screen.left_right_margin_mode = true;
                screen.left_margin = 1;
                screen.right_margin = 6;
            }
            screen.cursor.setPositionByClient(4, 0);
            screen.wrap_pending = false;
        }
        try std.testing.expect(bulk.scrollUpRegion(case.top, case.bottom, case.count));
        for (0..case.count) |_| try std.testing.expect(try single.tryScrollUpRegionOne(case.top, case.bottom));
        try std.testing.expectEqual(bulk.historyCount(), single.historyCount());
        try std.testing.expectEqualDeep(bulk.cursor, single.cursor);
        for (0..bulk.rows) |row| {
            try std.testing.expectEqual(bulk.rowWrapped(@intCast(row)), single.rowWrapped(@intCast(row)));
            for (0..bulk.cols) |col| try std.testing.expectEqualDeep(bulk.cellInfoAt(@intCast(row), @intCast(col)), single.cellInfoAt(@intCast(row), @intCast(col)));
        }
        for (0..bulk.historyCount()) |offset| for (0..bulk.cols) |col| try std.testing.expectEqualDeep(bulk.historyCellAt(@intCast(offset), @intCast(col)), single.historyCellAt(@intCast(offset), @intCast(col)));
    }
}

test "IL retains a complete multiline lead at the insertion edge" {
    var screen = try Screen.initWithCells(std.testing.allocator, 5, 8);
    defer screen.deinit(std.testing.allocator);
    try std.testing.expect(screen.setScrollRegion(1, 4));
    screen.cursor.setPositionByClient(1, 2);
    try std.testing.expect(screen.writeSizedText("s=2:w=2;X"));
    const before = screen.cellInfoAt(1, 2);
    try std.testing.expectEqual(@as(u32, 'X'), before.codepoint);
    try std.testing.expectEqual(@as(u8, 2), before.height);
    screen.cursor.setPositionByClient(1, 0);

    // In pinned Kitty, an IL only nukes a multiline cluster at its top
    // border if that row contains the continuation of a lead above it.
    // A lead beginning at the insertion row can move down intact.
    try std.testing.expect(screen.editLines(.insert, 1).changed);
    try std.testing.expectEqual(@as(u32, 'X'), screen.cellInfoAt(2, 2).codepoint);
    for (0..before.height) |y| for (0..before.width) |x| {
        const cell = screen.cellInfoAt(@intCast(2 + y), @intCast(2 + x));
        try std.testing.expectEqual(before.width, cell.width);
        try std.testing.expectEqual(before.height, cell.height);
        try std.testing.expectEqual(@as(u8, @intCast(x)), cell.x);
        try std.testing.expectEqual(@as(u8, @intCast(y)), cell.y);
    };
    try std.testing.expectEqual(@as(u32, 0), screen.cellInfoAt(1, 2).codepoint);
}

test "line-edit admission is independent of pending-wrap mutation" {
    for ([_]Screen.LineEdit{ .insert, .delete }) |kind| {
        var screen = try Screen.initWithCells(std.testing.allocator, 4, 8);
        defer screen.deinit(std.testing.allocator);
        try std.testing.expect(screen.setScrollRegion(1, 3));
        screen.cursor.setPositionByClient(0, 2);
        screen.wrap_pending = true;
        const rejected = screen.editLines(kind, 1);
        try std.testing.expect(!rejected.admitted);
        try std.testing.expect(rejected.changed);
        try std.testing.expect(!screen.wrap_pending);
        try std.testing.expectEqual(@as(u16, 0), screen.cursor.row);
        try std.testing.expectEqual(@as(u16, 2), screen.cursor.col);

        screen.cursor.setPositionByClient(1, 2);
        const admitted = screen.editLines(kind, 1);
        try std.testing.expect(admitted.admitted);
        try std.testing.expect(admitted.changed);
        try std.testing.expectEqual(@as(u16, 1), screen.cursor.row);
        try std.testing.expectEqual(@as(u16, 0), screen.cursor.col);
    }
}

test "horizontal index reports physical or margin shift geometry from its owner" {
    var screen = try Screen.initWithCells(std.testing.allocator, 2, 6);
    defer screen.deinit(std.testing.allocator);
    try std.testing.expect(screen.setLeftRightMarginMode(true));
    try std.testing.expect(screen.setLeftRightMargins(1, 3));

    screen.cursor.setPositionByClient(0, 3);
    const right_margin = screen.indexHorizontal(.forward);
    try std.testing.expect(right_margin.shift != null);
    try std.testing.expectEqual(@as(u16, 1), right_margin.shift.?.left);
    try std.testing.expectEqual(@as(u16, 3), right_margin.shift.?.right);

    screen.cursor.setPositionByClient(0, 5);
    const physical_right = screen.indexHorizontal(.forward);
    try std.testing.expect(physical_right.shift != null);
    try std.testing.expectEqual(@as(u16, 0), physical_right.shift.?.left);
    try std.testing.expectEqual(@as(u16, 5), physical_right.shift.?.right);

    screen.cursor.setPositionByClient(0, 0);
    const physical_left = screen.indexHorizontal(.backward);
    try std.testing.expect(physical_left.shift != null);
    try std.testing.expectEqual(@as(u16, 0), physical_left.shift.?.left);
    try std.testing.expectEqual(@as(u16, 5), physical_left.shift.?.right);

    screen.cursor.setPositionByClient(0, 2);
    const movement = screen.indexHorizontal(.forward);
    try std.testing.expect(movement.changed);
    try std.testing.expect(movement.shift == null);
    try std.testing.expectEqual(@as(u16, 3), screen.cursor.col);
}

test "IL and DL clear crossing multiline fragments but retain intact neighbors" {
    for ([_]struct { insert: bool, lead_row: u16, edit_row: u16, should_retain: bool, expected_row: u16 }{
        .{ .insert = true, .lead_row = 0, .edit_row = 1, .should_retain = false, .expected_row = 0 },
        .{ .insert = true, .lead_row = 3, .edit_row = 2, .should_retain = false, .expected_row = 0 },
        .{ .insert = false, .lead_row = 1, .edit_row = 1, .should_retain = false, .expected_row = 0 },
        .{ .insert = false, .lead_row = 2, .edit_row = 1, .should_retain = true, .expected_row = 1 },
    }) |case| {
        var screen = try Screen.initWithCells(std.testing.allocator, 5, 8);
        defer screen.deinit(std.testing.allocator);
        try std.testing.expect(screen.setScrollRegion(1, 4));
        screen.cursor.setPositionByClient(case.lead_row, 2);
        try std.testing.expect(screen.writeSizedText("s=2;X"));
        const old_lead = screen.cellInfoAt(case.lead_row, 2);
        try std.testing.expectEqual(@as(u8, 2), old_lead.height);
        screen.cursor.setPositionByClient(case.edit_row, 0);

        const changed = screen.editLines(if (case.insert) .insert else .delete, 1).changed;
        try std.testing.expect(changed);
        try std.testing.expectEqual(@as(u16, case.edit_row), screen.cursor.row);
        try std.testing.expectEqual(@as(u16, 0), screen.cursor.col);
        if (case.should_retain) {
            const lead = screen.cellInfoAt(case.expected_row, 2);
            try std.testing.expectEqual(@as(u32, 'X'), lead.codepoint);
            try std.testing.expectEqual(old_lead.width, lead.width);
            try std.testing.expectEqual(old_lead.height, lead.height);
            for (0..old_lead.height) |y| for (0..old_lead.width) |x| {
                const cell = screen.cellInfoAt(@intCast(case.expected_row + y), @intCast(2 + x));
                try std.testing.expectEqual(@as(u8, @intCast(x)), cell.x);
                try std.testing.expectEqual(@as(u8, @intCast(y)), cell.y);
            };
        } else {
            for (0..screen.rows) |row| for (0..screen.cols) |col| {
                const cell = screen.cellInfoAt(@intCast(row), @intCast(col));
                try std.testing.expectEqual(@as(u32, 0), cell.codepoint);
                try std.testing.expectEqual(@as(u8, 1), cell.width);
                try std.testing.expectEqual(@as(u8, 1), cell.height);
                try std.testing.expectEqual(@as(u8, 0), cell.x);
                try std.testing.expectEqual(@as(u8, 0), cell.y);
            };
        }
    }
}

test "repeated single scroll matches bulk across seeded small grids" {
    var random = std.Random.DefaultPrng.init(0x756e6966696564);
    for (0..256) |case_index| {
        const top = random.random().uintLessThan(u16, 4);
        const bottom = top + random.random().uintLessThan(u16, 4 - top);
        const count = 1 + random.random().uintLessThan(u16, bottom - top + 1);
        const scale: u16 = if (random.random().boolean()) 2 else 3;
        const cluster_row = random.random().uintLessThan(u16, 5 - scale);
        const cluster_col = random.random().uintLessThan(u16, 7 - scale);
        const partial = random.random().boolean();
        var bulk = try Screen.initWithCellsAndHistory(std.testing.allocator, 4, 6, 8);
        defer bulk.deinit(std.testing.allocator);
        var single = try Screen.initWithCellsAndHistory(std.testing.allocator, 4, 6, 8);
        defer single.deinit(std.testing.allocator);
        for ([_]*Screen{ &bulk, &single }) |screen| {
            for (0..4) |row| {
                screen.cursor.setPositionByClient(@intCast(row), 0);
                screen.wrap_pending = false;
                screen.current_attrs.bold = row % 2 == 0;
                screen.writeText("abcde");
            }
            screen.cursor.setPositionByClient(cluster_row, cluster_col);
            screen.wrap_pending = false;
            try std.testing.expect(screen.writeSizedText(if (scale == 2) "s=2;X\u{0301}\u{0302}\u{0303}\u{0304}" else "s=3;X\u{0301}\u{0302}\u{0303}\u{0304}"));
            if (partial) {
                screen.left_right_margin_mode = true;
                screen.left_margin = 1;
                screen.right_margin = 4;
            }
            for (0..4) |row| screen.setRowWrapped(@intCast(row), (row + case_index) % 2 == 0);
            screen.cursor.setPositionByClient(3, 0);
            screen.wrap_pending = false;
        }
        // zig-audit: acknowledge discard
        // reason: The oracle compares resulting cells and history, not this witness.
        _ = bulk.scrollUpRegion(top, bottom, count);
        for (0..count) |_| {
            // zig-audit: acknowledge discard
            // reason: The oracle compares resulting cells and history, not this witness.
            _ = try single.tryScrollUpRegionOne(top, bottom);
        }
        std.testing.expectEqual(bulk.historyCount(), single.historyCount()) catch |err| {
            std.debug.print("scroll case {d}: top={d} bottom={d} count={d} cluster={d},{d} scale={d} partial={}\\n", .{ case_index, top, bottom, count, cluster_row, cluster_col, scale, partial });
            return err;
        };
        for (0..bulk.rows) |row| {
            try std.testing.expectEqual(bulk.rowWrapped(@intCast(row)), single.rowWrapped(@intCast(row)));
            try std.testing.expectEqual(bulk.lineGeometry(@intCast(row)), single.lineGeometry(@intCast(row)));
            for (0..bulk.cols) |col| {
                std.testing.expectEqualDeep(bulk.cellInfoAt(@intCast(row), @intCast(col)), single.cellInfoAt(@intCast(row), @intCast(col))) catch |err| {
                    std.debug.print("scroll case {d}: top={d} bottom={d} count={d} cluster={d},{d} scale={d} partial={} at {d},{d}\\n", .{ case_index, top, bottom, count, cluster_row, cluster_col, scale, partial, row, col });
                    return err;
                };
                var expected: [scalar_storage.maximum_scalars]u32 = undefined;
                var actual: [scalar_storage.maximum_scalars]u32 = undefined;
                try std.testing.expectEqualSlices(u32, bulk.cellScalarsAt(@intCast(row), @intCast(col), &expected), single.cellScalarsAt(@intCast(row), @intCast(col), &actual));
            }
        }
        for (0..bulk.historyCount()) |offset| {
            try std.testing.expectEqual(bulk.historyRowWrapped(@intCast(offset)), single.historyRowWrapped(@intCast(offset)));
            try std.testing.expectEqual(bulk.historyLineGeometry(@intCast(offset)), single.historyLineGeometry(@intCast(offset)));
            for (0..bulk.cols) |col| {
                try std.testing.expectEqualDeep(bulk.historyCellAt(@intCast(offset), @intCast(col)), single.historyCellAt(@intCast(offset), @intCast(col)));
                var expected: [scalar_storage.maximum_scalars]u32 = undefined;
                var actual: [scalar_storage.maximum_scalars]u32 = undefined;
                try std.testing.expectEqualSlices(u32, bulk.historyCellScalarsAt(@intCast(offset), @intCast(col), &expected), single.historyCellScalarsAt(@intCast(offset), @intCast(col), &actual));
            }
        }
    }
}

test "clearing a live fragment leaves its historical lead intact" {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 3, 8, 4);
    defer screen.deinit(std.testing.allocator);
    try std.testing.expect(screen.writeSizedText("s=2;X"));
    // Model one already-admitted full-width scroll without the current
    // pre-scroll cluster erasure, so this tests the fragment operation alone.
    screen.scrollUpPrepared(null);
    try std.testing.expectEqual(@as(u32, 'X'), screen.historyCellAt(0, 0).codepoint);
    try std.testing.expectEqual(@as(u8, 1), screen.cellInfoAt(0, 0).y);
    try std.testing.expect(screen.clearClusterAt(0, 0, false));
    try std.testing.expectEqual(@as(u8, 1), screen.cellInfoAt(0, 0).width);
    try std.testing.expectEqual(@as(u8, 1), screen.cellInfoAt(0, 1).width);
    try std.testing.expectEqual(@as(u32, 'X'), screen.historyCellAt(0, 0).codepoint);
}

test "clearing any cell of a taller live fragment clears the whole fragment" {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 4, 8, 4);
    defer screen.deinit(std.testing.allocator);
    try std.testing.expect(screen.writeSizedText("s=3;X"));
    screen.scrollUpPrepared(null);
    try std.testing.expectEqual(@as(u8, 2), screen.cellInfoAt(1, 2).y);
    try std.testing.expect(screen.clearClusterAt(1, 2, false));
    for (0..2) |row| for (0..3) |col| {
        const cell = screen.cellInfoAt(@intCast(row), @intCast(col));
        try std.testing.expectEqual(@as(u8, 1), cell.width);
        try std.testing.expectEqual(@as(u8, 1), cell.height);
        try std.testing.expectEqual(@as(u8, 0), cell.x);
        try std.testing.expectEqual(@as(u8, 0), cell.y);
    };
    try std.testing.expectEqual(@as(u32, 'X'), screen.historyCellAt(0, 0).codepoint);
}

test "reverse history scroll restores the whole crossing cluster" {
    for ([_]bool{ false, true }) |margins_enabled| {
        var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 3, 8, 4);
        defer screen.deinit(std.testing.allocator);
        screen.left_right_margin_mode = margins_enabled;
        try std.testing.expect(screen.writeSizedText("s=2;X"));
        try std.testing.expect(try screen.tryScrollUpRegionOne(0, 2));
        try std.testing.expectEqual(@as(u32, 'X'), screen.historyCellAt(0, 0).codepoint);
        try std.testing.expect(screen.scrollDownFromHistory(1).changed);
        try std.testing.expectEqual(@as(u32, 0), screen.historyCount());
        try std.testing.expectEqual(@as(u32, 'X'), screen.cellInfoAt(0, 0).codepoint);
        for (0..2) |y| for (0..2) |x| {
            const cell = screen.cellInfoAt(@intCast(y), @intCast(x));
            try std.testing.expectEqual(@as(u8, 2), cell.width);
            try std.testing.expectEqual(@as(u8, 2), cell.height);
            try std.testing.expectEqual(@as(u8, @intCast(x)), cell.x);
            try std.testing.expectEqual(@as(u8, @intCast(y)), cell.y);
        };
    }
}

test "reverse history scroll reassembles a three-row crossing cluster" {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 4, 8, 4);
    defer screen.deinit(std.testing.allocator);
    try std.testing.expect(screen.writeSizedText("s=3;X"));
    try std.testing.expect(try screen.tryScrollUpRegionOne(0, 3));
    try std.testing.expect(try screen.tryScrollUpRegionOne(0, 3));
    try std.testing.expectEqual(@as(u32, 2), screen.historyCount());
    try std.testing.expect(screen.scrollDownFromHistory(2).changed);
    try std.testing.expectEqual(@as(u32, 0), screen.historyCount());
    try std.testing.expectEqual(@as(u32, 'X'), screen.cellInfoAt(0, 0).codepoint);
    for (0..3) |y| for (0..3) |x| {
        const cell = screen.cellInfoAt(@intCast(y), @intCast(x));
        try std.testing.expectEqual(@as(u8, 3), cell.width);
        try std.testing.expectEqual(@as(u8, 3), cell.height);
        try std.testing.expectEqual(@as(u8, @intCast(x)), cell.x);
        try std.testing.expectEqual(@as(u8, @intCast(y)), cell.y);
    };
}

test "zero-count scroll still cancels pending wrap after multicell admission" {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 3, 8, 4);
    defer screen.deinit(std.testing.allocator);
    try std.testing.expect(screen.writeSizedText("s=2;X"));
    screen.wrap_pending = true;
    try std.testing.expect(screen.scrollUpRegion(0, 2, 0));
    try std.testing.expect(!screen.wrap_pending);
    try std.testing.expectEqual(@as(u32, 0), screen.historyCount());
}

test "OSC 66 explicit width ownership survives compact history restore and reflow" {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 2, 8, 4);
    defer screen.deinit(std.testing.allocator);
    try std.testing.expect(screen.writeSizedText("w=1;☺"));
    try std.testing.expect(screen.cellInfoAt(0, 0).explicit_width);
    try std.testing.expect(try screen.tryScrollUpRegionOne(0, 1));
    try std.testing.expect(screen.historyCellAt(0, 0).explicit_width);
    try std.testing.expect(screen.scrollDownFromHistory(1).changed);
    try screen.resize(std.testing.allocator, 3, 6);
    var found = false;
    for (0..screen.rows) |row| {
        for (0..screen.cols) |col| {
            const r: u16 = @intCast(row);
            const c: u16 = @intCast(col);
            const cell = screen.cellInfoAt(r, c);
            if (cell.codepoint != 0x263a) continue;
            try std.testing.expect(!found);
            found = true;
            try std.testing.expect(cell.explicit_width);
            screen.cursor.setPositionByClient(r, c + 1);
            try std.testing.expect(screen.writeCodepoint(0xfe0f));
            try std.testing.expectEqual(@as(u8, 1), screen.cellInfoAt(r, c).width);
            try std.testing.expectEqual(@as(u16, c + 1), screen.cursor.col);
            var scalars: [scalar_storage.maximum_scalars]u32 = undefined;
            try std.testing.expectEqualSlices(u32, &.{ 0x263a, 0xfe0f }, screen.cellScalarsAt(r, c, &scalars));
        }
    }
    try std.testing.expect(found);
}

test "OSC 66 later combining preserves scaled rectangle and invalidates every strip" {
    var screen = try Screen.initWithCells(std.testing.allocator, 4, 8);
    defer screen.deinit(std.testing.allocator);
    try std.testing.expect(screen.writeSizedText("s=2;☺"));
    const first = screen.rowGeneration(0).?;
    const second = screen.rowGeneration(1).?;
    try std.testing.expect(screen.writeCodepoint(0xfe0e));
    var scalars: [scalar_storage.maximum_scalars]u32 = undefined;
    try std.testing.expectEqualSlices(u32, &.{ 0x263a, 0xfe0e }, screen.cellScalarsAt(0, 0, &scalars));
    for (0..2) |row| for (0..2) |col| {
        const cell = screen.cellInfoAt(@intCast(row), @intCast(col));
        try std.testing.expectEqual(@as(u8, 2), cell.width);
        try std.testing.expectEqual(@as(u8, 2), cell.height);
        try std.testing.expectEqual(@as(u8, @intCast(row)), cell.y);
        try std.testing.expectEqual(@as(u8, @intCast(col)), cell.x);
    };
    try std.testing.expect(screen.rowGeneration(0).? > first);
    try std.testing.expect(screen.rowGeneration(1).? > second);
    try std.testing.expectEqual(@as(u16, 2), screen.cursor.col);
}

test "graphic placement reserves history before skipping multiple obstructed rows" {
    for ([_]bool{ false, true }) |sized| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var screen = try Screen.initWithCellsAndHistory(failing.allocator(), 3, 8, 4);
        defer screen.deinit(failing.allocator());
        screen.cursor.setPositionByClient(0, 1);
        try std.testing.expect(screen.writeSizedText("s=3:w=2;A"));
        screen.cursor.setPositionByClient(1, 0);
        const before = try std.testing.allocator.dupe(Screen.Cell, screen.cells.?);
        defer std.testing.allocator.free(before);
        const cursor = screen.cursor;
        const revisions = [_]u64{ screen.rowGeneration(0).?, screen.rowGeneration(1).?, screen.rowGeneration(2).? };
        failing.fail_index = failing.alloc_index;
        if (sized) {
            const blocked = screen.writeSizedTextGrowing("w=2;B", 0);
            try std.testing.expectEqual(error.OutOfMemory, blocked.blocked.?);
            try std.testing.expect(!blocked.changed);
            try std.testing.expectEqual(@as(usize, 0), blocked.next_offset);
        } else try std.testing.expectError(error.OutOfMemory, screen.writeCodepointGrowing(0x754c));
        try std.testing.expectEqualSlices(Screen.Cell, before, screen.cells.?);
        try std.testing.expectEqualDeep(cursor, screen.cursor);
        for (revisions, 0..) |revision, row|
            try std.testing.expectEqual(revision, screen.rowGeneration(@intCast(row)).?);
        try std.testing.expectEqual(@as(u32, 0), screen.historyCount());
        failing.fail_index = std.math.maxInt(usize);
        if (sized) {
            const accepted = screen.writeSizedTextGrowing("w=2;B", 0);
            try std.testing.expect(accepted.changed and accepted.blocked == null);
        } else try std.testing.expect(try screen.writeCodepointGrowing(0x754c));
        try std.testing.expectEqual(@as(u32, 1), screen.historyCount());
        try std.testing.expectEqual(@as(u32, 'A'), screen.historyCellAt(0, 1).codepoint);
        try std.testing.expectEqual(@as(u8, 2), screen.cellInfoAt(1, 6).y);
        try std.testing.expectEqual(@as(u32, if (sized) 'B' else 0x754c), screen.cellInfoAt(2, 0).codepoint);
        try std.testing.expectEqual(@as(u8, 2), screen.cellInfoAt(2, 0).width);
        try std.testing.expectEqual(@as(u16, 2), screen.cursor.col);
        try std.testing.expectEqual(@as(u64, 0), screen.history_loss_generation);
    }
}

test "placement without scrolling and transactional scroll share the same commit semantics" {
    const Case = struct { row: u16, col: u16, pending: bool, obstructed: bool, narrow_margin: bool };
    const cases = [_]Case{
        .{ .row = 0, .col = 0, .pending = false, .obstructed = false, .narrow_margin = false },
        .{ .row = 0, .col = 7, .pending = true, .obstructed = false, .narrow_margin = false },
        .{ .row = 1, .col = 0, .pending = false, .obstructed = true, .narrow_margin = false },
        .{ .row = 2, .col = 7, .pending = true, .obstructed = false, .narrow_margin = false },
        .{ .row = 2, .col = 6, .pending = true, .obstructed = false, .narrow_margin = true },
    };
    for (cases) |case| {
        var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 3, 8, 4);
        defer screen.deinit(std.testing.allocator);
        var reference = try Screen.initWithCellsAndHistory(std.testing.allocator, 3, 8, 4);
        defer reference.deinit(std.testing.allocator);
        for ([_]*Screen{ &screen, &reference }) |owner| {
            if (case.obstructed) {
                owner.cursor.setPositionByClient(0, 1);
                try std.testing.expect(owner.writeSizedText("s=3:w=2;A"));
            } else {
                owner.writeText("history");
            }
            if (case.narrow_margin) {
                owner.left_right_margin_mode = true;
                owner.left_margin = 1;
                owner.right_margin = 6;
            }
            owner.cursor.setPositionByClient(case.row, case.col);
            owner.wrap_pending = case.pending;
        }
        const plan = screen.planGraphicPlacement(2, screen.cursorRightBoundary()).?;
        const expected = reference.planGraphicPlacement(2, reference.cursorRightBoundary()).?;
        try std.testing.expectEqualDeep(expected, plan);
        // Independently reproduce the prior owner path: prepare only when
        // required, consume during each line feed, then commit the column.
        var history: ?history_store_mod.Store.Prepared = if (expected.scrolls)
            try reference.prepareScrollHistoryOne(reference.scroll_top, reference.scrollBottom(), true)
        else
            null;
        defer reference.discardPreparedHistory(&history);
        reference.wrap_pending = false;
        for (0..expected.feeds) |_| {
            reference.setRowWrapped(reference.cursor.row, true);
            reference.lineFeedWithHistory(&history);
            reference.cursor.setColByClient(reference.leftBoundary());
        }
        reference.cursor.setColByClient(expected.col);
        try screen.commitGraphicPlacement(plan, true);
        try std.testing.expectEqualDeep(reference.cursor, screen.cursor);
        try std.testing.expectEqual(reference.wrap_pending, screen.wrap_pending);
        try std.testing.expectEqual(reference.historyCount(), screen.historyCount());
        try std.testing.expectEqual(reference.history_loss_generation, screen.history_loss_generation);
        for (0..screen.rows) |row| {
            try std.testing.expectEqual(reference.rowGeneration(@intCast(row)), screen.rowGeneration(@intCast(row)));
            try std.testing.expectEqual(reference.rowWrapped(@intCast(row)), screen.rowWrapped(@intCast(row)));
            for (0..screen.cols) |col| try std.testing.expectEqualDeep(reference.cellInfoAt(@intCast(row), @intCast(col)), screen.cellInfoAt(@intCast(row), @intCast(col)));
        }
        for (0..screen.historyCount()) |row| for (0..screen.cols) |col|
            try std.testing.expectEqualDeep(reference.historyCellAt(@intCast(row), @intCast(col)), screen.historyCellAt(@intCast(row), @intCast(col)));
    }
}

test "resolved scalar lead crosses physical row wrap without changing ownership" {
    const empty = Screen.init(2, 8);
    var actual: [scalar_storage.maximum_scalars]u32 = undefined;
    try std.testing.expectEqualSlices(u32, &.{}, empty.cellScalarsAt(0, 0, &actual));
    for ([_]bool{ false, true }) |grow| {
        var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 4, 8, 4);
        defer screen.deinit(std.testing.allocator);
        try std.testing.expect(screen.scrollDownRegion(0, 3, 1));
        try std.testing.expectEqual(@as(u16, 3), screen.row_origin);
        try std.testing.expect(screen.writeSizedText("s=2;A\u{0301}\u{0302}\u{0303}\u{0304}"));
        const initial = [_]u32{ 'A', 0x0301, 0x0302, 0x0303, 0x0304 };
        for (0..2) |row| for (0..2) |col| {
            try std.testing.expectEqualSlices(u32, &initial, screen.cellScalarsAt(@intCast(row), @intCast(col), &actual));
        };
        // The lower-right continuation lies on physical row zero; the lead
        // and its overflow range belong to physical row three.
        screen.cursor.setPositionByClient(1, 2);
        try std.testing.expect(if (grow) try screen.writeCodepointGrowing(0x200d) else screen.writeCodepoint(0x200d));
        const joined = initial ++ [_]u32{0x200d};
        for (0..2) |row| for (0..2) |col| {
            try std.testing.expectEqualSlices(u32, &joined, screen.cellScalarsAt(@intCast(row), @intCast(col), &actual));
        };
        try std.testing.expectEqualSlices(u32, joined[4..], try screen.scalars.?.tail(24, 5));
        try std.testing.expectEqualSlices(u32, &.{}, screen.cellScalarsAt(1, 2, &actual));
        try std.testing.expectEqualSlices(u32, &.{}, screen.cellScalarsAt(4, 0, &actual));
        try std.testing.expect(if (grow) try screen.writeCodepointGrowing('B') else screen.writeCodepoint('B'));
        try std.testing.expectEqualSlices(u32, &joined, screen.cellScalarsAt(0, 0, &actual));
        try std.testing.expectEqualSlices(u32, &.{'B'}, screen.cellScalarsAt(1, 2, &actual));
    }
}

test "write scan hints follow the post-placement physical row and DEC geometry" {
    var cursor_only = Screen.init(2, 8);
    try std.testing.expect(try cursor_only.writeCodepointGrowing(0x00e9));
    try std.testing.expectEqual(@as(u16, 1), cursor_only.cursor.col);
    const geometry_cases = [_]Screen.LineGeometry{ .single_width, .double_width, .double_height_top, .double_height_bottom };
    for (geometry_cases) |geometry| for ([_]bool{ false, true }) |grow| {
        var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 3, 16, 4);
        defer screen.deinit(std.testing.allocator);
        screen.cursor.setPositionByClient(2, 0);
        screen.scrollUp();
        try std.testing.expectEqual(@as(u16, 1), screen.row_origin);
        if (geometry != .single_width) {
            try std.testing.expect(screen.applyLineGeometry(geometry));
            screen.establishEmptyRowScanEnd(2);
        }
        const before = screen.next_row_generation;
        const neighbor_flags = screen.row_flags.?[1..3].*;
        const neighbor_metadata = screen.row_metadata.?[1..3].*;
        try std.testing.expect(if (grow) try screen.writeCodepointGrowing(0x754c) else screen.writeCodepoint(0x754c));
        if (grow) {
            const progress = screen.repeatPrecedingGrowing(1);
            try std.testing.expectEqual(@as(u16, 1), progress.completed);
            try std.testing.expect(progress.blocked == null);
        } else try std.testing.expect(screen.repeatPreceding(1));
        if (geometry == .single_width) {
            try std.testing.expectEqual(@as(usize, 2), screen.writePlainAsciiPrefix("AB"));
        } else {
            try std.testing.expect(if (grow) try screen.writeCodepointGrowing('A') else screen.writeCodepoint('A'));
            try std.testing.expect(if (grow) try screen.writeCodepointGrowing('B') else screen.writeCodepoint('B'));
        }
        try std.testing.expectEqual(@as(u16, 6), screen.cursor.col);
        try std.testing.expectEqual(@as(u64, before + 4), screen.next_row_generation);
        try std.testing.expectEqual(@as(u64, before + 3), screen.row_metadata.?[0].generation);
        try std.testing.expectEqualDeep(neighbor_flags, screen.row_flags.?[1..3].*);
        try std.testing.expectEqualDeep(neighbor_metadata, screen.row_metadata.?[1..3].*);
        try std.testing.expectEqual(geometry, screen.lineGeometry(2));
        try std.testing.expectEqual(@as(u32, 0x754c), screen.cells.?[0].codepoint);
        try std.testing.expectEqual(@as(u32, 0x754c), screen.cells.?[2].codepoint);
        try std.testing.expectEqual(@as(u32, 'B'), screen.cells.?[5].codepoint);
        const line_cols: u16 = if (geometry == .single_width) 16 else 8;
        try std.testing.expectEqual(@as(u16, 6), Screen.retainedCellsLen(screen.visibleRowCells(2), line_cols, false, .state));
        try std.testing.expectEqual(@as(u16, 6), screen.retainedVisibleCellsLen(2, .state));
        try std.testing.expect(screen.rowScanEnd(2) >= 6);
        try std.testing.expect(screen.rowScanEnd(2) <= line_cols);
        screen.cursor.setPositionByClient(2, line_cols - 1);
        try std.testing.expect(if (grow) try screen.writeCodepointGrowing('Z') else screen.writeCodepoint('Z'));
        try std.testing.expect(screen.wrap_pending);
        try std.testing.expect(if (grow) try screen.writeCodepointGrowing('Q') else screen.writeCodepoint('Q'));
        try std.testing.expectEqual(@as(u16, 2), screen.row_origin);
        try std.testing.expectEqual(Screen.LineGeometry.single_width, screen.lineGeometry(2));
        try std.testing.expectEqual(@as(u32, 'Q'), screen.cells.?[16].codepoint);
        try std.testing.expectEqual(@as(u16, 1), screen.retainedVisibleCellsLen(2, .state));
        try std.testing.expectEqual(geometry, screen.lineGeometry(1));
        try std.testing.expectEqual(@as(u32, 'Z'), screen.cells.?[line_cols - 1].codepoint);
    };
}

test "RIS drops the evicted wrapped prefix and retained history before new output" {
    var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 1, 2, 1);
    defer screen.deinit(std.testing.allocator);
    screen.writeText("ABCDEF");
    try std.testing.expect(screen.history_boundary_active);
    try std.testing.expect(screen.historyCount() != 0);
    const old_base = screen.historyRowBase();
    const count = screen.historyCount();
    const old_text = try copyOpenOutputLine(std.testing.allocator, &screen, 64);
    defer std.testing.allocator.free(old_text);
    try std.testing.expectEqualStrings("ABCDEF", old_text);
    screen.reset();
    try std.testing.expectEqual(@as(u32, 0), screen.historyCount());
    try std.testing.expectEqual(old_base + count, screen.historyRowBase());
    try std.testing.expect(!screen.history_boundary_active);
    try std.testing.expectEqual(@as(usize, 0), screen.history_boundary_stored);
    try std.testing.expectEqual(@as(usize, 0), screen.history_boundary_total);
    screen.writeText("X");
    const new_text = try copyOpenOutputLine(std.testing.allocator, &screen, 64);
    defer std.testing.allocator.free(new_text);
    try std.testing.expectEqualStrings("X", new_text);
}

test "erase distinguishes written and erased spans across rotation, protection and attributes" {
    const cols = 8;
    for ([_]u16{ 0, 4 }) |history| {
        var screen = try Screen.initWithCellsAndHistory(std.testing.allocator, 3, cols, history);
        defer screen.deinit(std.testing.allocator);
        for ([_]ScreenProtection{ .none, .dec, .iso }) |protection| {
            for ([_]bool{ false, true }) |selective| {
                for ([_]bool{ false, true }) |restyle| {
                    for (0..cols) |first| for (first + 1..cols + 1) |after| {
                        screen.scrollUp();
                        screen.cursor.setPositionByClient(2, 0);
                        screen.wrap_pending = false;
                        screen.current_attrs = cell_values.default_attrs;
                        screen.current_attrs.protected = protection;
                        try std.testing.expectEqual(cols, screen.writePlainAsciiPrefix("ABCDEFGH"));
                        const written = screen.current_attrs;
                        screen.current_attrs.bold = restyle;
                        screen.current_attrs.link_id = if (restyle) 42 else 0;
                        const before = screen.next_row_generation;
                        const background = screen.rowBackgroundGeneration(2);
                        const allowed = protection == .none or (protection == .dec and !selective);
                        try std.testing.expectEqual(allowed, screen.eraseRowRange(2, @intCast(first), @intCast(after), selective));
                        try std.testing.expect(!screen.eraseRowRange(2, @intCast(first), @intCast(after), selective));
                        try std.testing.expectEqual(before + @as(u64, @intFromBool(allowed)), screen.next_row_generation);
                        try std.testing.expectEqual(background, screen.rowBackgroundGeneration(2));
                        for (0..cols) |col| {
                            var expected: Screen.Cell = .{ .codepoint = @intCast('A' + col), .attrs = written };
                            if (allowed and first <= col and col < after) {
                                expected = cell_values.blank;
                                expected.attrs.bold = restyle;
                                expected.attrs.link_id = if (restyle) 42 else 0;
                            }
                            try std.testing.expectEqualDeep(expected, screen.cellInfoAt(2, @intCast(col)));
                        }
                    };
                }
            }
        }
    }
}
