//! Bounds and validates the terminal-side TUI Zoo workload contract.
const std = @import("std");
const live = @import("live.zig");

/// Independent producer lanes on a common output and terminal lattice.
pub const Workload = enum { cells, cursor, rain, unicode };
/// The cells producer's glyph choices.
pub const GlyphSet = enum { printable, alnum, unicode };
/// The Unicode producer's source corpus identities.
pub const UnicodeCase = enum {
    ascii,
    utf8,
    combining,
    wide,
    emoji,
    scripts,
    presentation,
    churn,
    @"grapheme-churn",
    @"grapheme-repeat",
    @"emoji-zwj",
    @"indic-conjunct",
    @"arabic-join",
    @"hangul-nfc",
    @"hangul-nfd",
    @"world-scripts",
    mixed,
};
/// The Unicode producer's slot order.
pub const Pattern = enum { random, sequential };

/// One bounded geometry, workload, and sampling contract.
pub const Track = struct {
    width: u32 = 1920,
    height: u32 = 1080,
    refresh_mhz: u32 = 60000,
    cols: u16 = 60,
    rows: u16 = 16,
    fps: u32 = 60,
    frames: ?u32 = 120,
    duration_ms: ?u32 = null,
    dose: u32 = 128,
    seed: u64 = 20261020,
    workload: Workload = .cells,
    glyph_set: GlyphSet = .printable,
    unicode_case: UnicodeCase = .mixed,
    pattern: Pattern = .random,
    foreground: bool = false,
    background: bool = false,
    synchronized_output: bool = false,
    exact_grid: bool = false,
    sample_ms: u32 = 100,
    settle_ms: u32 = 750,
    render_node: []const u8 = "/dev/dri/renderD128",
    config_root: ?[]const u8 = null,
    physical: ?live.Scope = null,

    /// Refuse unsupported combinations before admitting a display or producer.
    pub fn validate(self: Track) !void {
        if (self.width < 320 or self.width > 4096 or self.height < 200 or self.height > 4096) return error.TrackLimit;
        if (self.refresh_mhz < 1000 or self.refresh_mhz > 1_000_000) return error.TrackLimit;
        if (self.cols == 0 or self.rows == 0 or @as(u32, self.cols) * self.rows > 65536) return error.TrackLimit;
        if (self.fps == 0 or self.fps > 1000 or self.dose == 0 or self.dose > 65536) return error.TrackLimit;
        if (self.sample_ms < 50 or self.sample_ms > 1000 or self.settle_ms > 10000) return error.TrackLimit;
        if (!std.fs.path.isAbsolute(self.render_node)) return error.InvalidPath;
        if (self.config_root) |root| if (!std.fs.path.isAbsolute(root)) return error.InvalidPath;
        if (self.physical) |scope| try scope.validate();
        if (self.frames) |frames| {
            if (self.duration_ms != null or frames == 0 or frames > self.fps * 60) return error.TrackLimit;
        } else if (self.duration_ms) |duration| {
            if (duration == 0 or duration > 60000) return error.TrackLimit;
        } else return error.TrackLimit;
        switch (self.workload) {
            .cells => {},
            .cursor => if (self.background or self.glyph_set == .unicode) return error.WorkloadOptions,
            .rain => if (self.background or self.glyph_set != .printable) return error.WorkloadOptions,
            .unicode => if (self.cols < 2 or self.glyph_set != .printable) return error.WorkloadOptions,
        }
        if (self.workload != .unicode and (self.unicode_case != .mixed or self.pattern != .random or self.foreground))
            return error.WorkloadOptions;
    }

    /// Absolute upper bound for a producer, including finite-frame backpressure.
    pub fn deadlineMs(self: Track) u32 {
        std.debug.assert(self.fps > 0);
        const nominal = self.duration_ms orelse (self.frames.? * 1000 + self.fps - 1) / self.fps;
        return if (self.duration_ms != null) nominal + 5000 else nominal * 2 + 5000;
    }

    fn oracle(self: Track) bool {
        return self.frames != null and (self.workload == .cells or self.workload == .cursor) and
            !self.background and self.glyph_set != .unicode;
    }

    /// Construct the exact producer argv without an intermediate shell.
    pub fn arguments(self: Track, a: std.mem.Allocator, executable: []const u8) ![]const []const u8 {
        try self.validate();
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(a, &.{ executable, switch (self.workload) {
            .cells, .cursor => "cells",
            .rain => "rain",
            .unicode => "unicode",
        }, "--fps", try number(a, self.fps), "--cols", try number(a, self.cols), "--rows", try number(a, self.rows), "--seed", try number(a, self.seed), "--no-alt-screen" });
        if (self.frames) |frames| {
            try args.appendSlice(a, &.{ "--frames", try number(a, frames) });
        } else {
            try args.appendSlice(a, &.{ "--duration-ms", try number(a, self.duration_ms.?) });
        }
        if (self.workload != .rain) try args.appendSlice(a, &.{ "--dose", try number(a, self.dose) });
        switch (self.workload) {
            .cells, .cursor => {
                try args.appendSlice(a, &.{ "--glyph-set", @tagName(self.glyph_set) });
                if (self.workload == .cursor) try args.append(a, "--cursor-only");
                if (self.oracle()) try args.append(a, "--oracle");
            },
            .unicode => {
                try args.appendSlice(a, &.{ "--case", @tagName(self.unicode_case), "--pattern", @tagName(self.pattern) });
                if (self.foreground) try args.append(a, "--foreground");
                if (self.frames != null) try args.append(a, "--digest");
            },
            .rain => {},
        }
        if (self.background) try args.append(a, "--background");
        if (self.synchronized_output) try args.append(a, "--synchronized-output");
        return args.toOwnedSlice(a);
    }

    /// Validate the producer's completed receipt against the admitted workload.
    pub fn validateReceipt(self: Track, receipt: Producer) !void {
        const expected_type = switch (self.workload) {
            .cells, .cursor => "tui_zoo.cells/v1",
            .rain => "tui_zoo.rain/v1",
            .unicode => "tui_zoo.unicode/v1",
        };
        if (!std.mem.eql(u8, receipt.type, expected_type) or receipt.frames == 0 or
            receipt.target_fps != @as(f64, @floatFromInt(self.fps)) or !std.math.isFinite(receipt.actual_fps) or
            receipt.actual_fps <= 0 or receipt.synchronized_output != self.synchronized_output) return error.InvalidProducerReceipt;
        if (self.frames) |frames| {
            if (receipt.frames != frames) return error.InvalidProducerReceipt;
        } else {
            const maximum = (@as(u64, self.duration_ms.?) * self.fps + 999) / 1000 + 1;
            if (receipt.frames > maximum) return error.InvalidProducerReceipt;
        }
        if (self.workload == .rain) {
            if (receipt.changed_cells == null) return error.InvalidProducerReceipt;
            return;
        }
        if (receipt.cols != self.cols or receipt.rows != self.rows or receipt.dose != self.dose or
            receipt.writes != @as(u64, receipt.frames) * self.dose or receipt.background != self.background) return error.InvalidProducerReceipt;
        if (self.workload == .unicode) {
            if (receipt.case != self.unicode_case or receipt.pattern != self.pattern or receipt.seed != self.seed or
                receipt.foreground != self.foreground or receipt.digest != (self.frames != null)) return error.InvalidProducerReceipt;
            if (self.frames != null and (!validDigest(receipt.positions_sha256) or !validDigest(receipt.text_sha256))) return error.InvalidProducerReceipt;
        } else {
            if (receipt.glyph_set != self.glyph_set or receipt.cursor_only != (self.workload == .cursor)) return error.InvalidProducerReceipt;
            if (self.oracle() and !validDigest(receipt.oracle_sha256)) return error.InvalidProducerReceipt;
        }
    }
};

fn number(a: std.mem.Allocator, value: u64) ![]const u8 {
    return std.fmt.allocPrint(a, "{d}", .{value});
}

fn validDigest(value: ?[]const u8) bool {
    const bytes = value orelse return false;
    if (bytes.len != 64) return false;
    for (bytes) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

/// Common producer fields plus the optional fields owned by each lane.
/// Complete original producer output is retained separately.
pub const Producer = struct {
    type: []const u8,
    frames: u32,
    skipped_slots: u64,
    target_fps: f64,
    actual_fps: f64,
    synchronized_output: bool,
    cols: ?u16 = null,
    rows: ?u16 = null,
    writes: ?u64 = null,
    dose: ?u32 = null,
    background: ?bool = null,
    cursor_only: ?bool = null,
    glyph_set: ?GlyphSet = null,
    oracle_sha256: ?[]const u8 = null,
    changed_cells: ?u64 = null,
    case: ?UnicodeCase = null,
    pattern: ?Pattern = null,
    seed: ?u64 = null,
    foreground: ?bool = null,
    digest: ?bool = null,
    positions_sha256: ?[]const u8 = null,
    text_sha256: ?[]const u8 = null,
};

test "track admission bounds dimensions, duration and combinations" {
    try (Track{}).validate();
    try std.testing.expectError(error.TrackLimit, (Track{ .frames = 3601 }).validate());
    try std.testing.expectError(error.TrackLimit, (Track{ .cols = 65535, .rows = 65535 }).validate());
    try std.testing.expectError(error.TrackLimit, (Track{ .width = 4097 }).validate());
    try std.testing.expectError(error.TrackLimit, (Track{ .fps = 0 }).validate());
    try std.testing.expectError(error.TrackLimit, (Track{ .duration_ms = 1000 }).validate());
    try std.testing.expectError(error.WorkloadOptions, (Track{ .workload = .cursor, .background = true }).validate());
    try (Track{ .frames = null, .duration_ms = 60000, .workload = .rain }).validate();
    try std.testing.expectEqual(@as(u32, 65000), (Track{ .frames = null, .duration_ms = 60000 }).deadlineMs());
}

test "cells receipt refuses a missing oracle or changed geometry" {
    const track: Track = .{};
    var receipt: Producer = .{ .type = "tui_zoo.cells/v1", .frames = 120, .skipped_slots = 0, .target_fps = 60, .actual_fps = 59.99, .synchronized_output = false, .cols = 60, .rows = 16, .writes = 15360, .dose = 128, .background = false, .cursor_only = false, .glyph_set = .printable, .oracle_sha256 = "0000000000000000000000000000000000000000000000000000000000000000" };
    try track.validateReceipt(receipt);
    receipt.cols = 61;
    try std.testing.expectError(error.InvalidProducerReceipt, track.validateReceipt(receipt));
    receipt.cols = 60;
    receipt.oracle_sha256 = null;
    try std.testing.expectError(error.InvalidProducerReceipt, track.validateReceipt(receipt));
}
