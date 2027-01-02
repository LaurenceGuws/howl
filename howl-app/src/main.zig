//! Howl on Wattle Window with CPU or explicitly selected GPU panes.
//! Workspace, chrome, terminal input and gestures remain app-owned.
const std = @import("std");
const api = @import("wattle_window");
const win32 = @import("builtin").os.tag == .windows;
const W = if (win32) api else api.Window;
const render = @import("wattle_render");
const ui = @import("wattle_ui");
const options = @import("app_options");
const cli = @import("cli.zig");
// WaylandHost tests inspect CPU pixels. The explicit GPU proofs compare the same cuts on hardware.
const backend: canvas.Backend = if (@import("builtin").is_test) .cpu else options.renderer;
const gpu_window = backend != .cpu;
/// Selected native D3D12 presentation; the CPU host tests keep their CPU renderer.
pub const d3d12_window = win32 and backend == .d3d12;
/// Maximum independently admitted windows for the selected host.
pub const window_limit = if (win32 or backend == .compute_direct or backend == .gles) 8 else 1;
const FramePool = if (!win32 and gpu_window) @import("frame_pool.zig") else void;
const release_poll_capacity = if (!win32 and gpu_window) FramePool.capacity else 0;
const graphics = canvas.drawingModule(backend);
/// The renderer selected by the application build.
pub const Renderer = graphics.Renderer;
const DrawingCanvas = graphics.Canvas;
const Painter = ui.PainterFor(Renderer, DrawingCanvas);
const icons = @import("wattle_icons");
const Catalog = icons.Catalog(&.{ .lucide_x, .lucide_minus, .lucide_plus, .lucide_chevron_right, .lucide_ellipsis, .lucide_search, .lucide_chevron_up, .lucide_chevron_down, .lucide_pencil });
const workspace = @import("workspace.zig");
const fields = @import("field_policy.zig");
const field_view = @import("field_presentation.zig");
const widgets = @import("widgets.zig");
const settings = @import("settings.zig");
const font_chooser = @import("font_chooser.zig");
const settings_input = @import("settings_input.zig");
const settings_paint = @import("settings_paint.zig");
const picker = @import("picker.zig");
const ime = @import("ime.zig");
const selection_clipboard = @import("clipboard.zig");
const clipboard_broker = @import("clipboard_broker.zig");
const clipboard_ui = @import("clipboard_ui.zig");
const find = @import("find.zig");
const terminal = @import("terminal.zig");
const VT = @import("howl_vt").Terminal;
const gestures = @import("workspace_pointer.zig");
const canvas = @import("canvas.zig");
const config = @import("config.zig");
const desktop = @import("desktop.zig");
const fonts_module = @import("fonts.zig");
const wake = @import("host_wake.zig");
const key = @import("keyboard.zig");
const key_input = @import("input.zig");
const mouse = @import("axis.zig");
const bindings_module = @import("keybindings.zig");
const pointer = @import("pointer.zig");
const chrome = @import("chrome.zig");
const layout = @import("layout.zig");
const scrollbar = @import("scrollbar.zig");
const policy = @import("pane_paint.zig");
const toast = @import("status_toast.zig");
const host_status = @import("program_status.zig");
const Color = @import("howl_vt_output_commands").Color;
const allocator = std.heap.smp_allocator;
const linux = std.os.linux;
const Palette = @import("app_palette.zig");
const Header = @import("header_paint.zig");
const HeaderIcon = Header.Icon;
/// Pane storage specialized for the selected renderer.
pub const PaneCanvas = canvas.CanvasFor(backend);
const Pane = workspace.Pane;
/// Shared logical pointer gestures for the app-owned pane.
pub const Gestures = gestures.ForHost(App, Pane);
const ms = std.time.ns_per_ms;

fn rgb(c: Color) render.Rgb {
    return .{ .red = c.r, .green = c.g, .blue = c.b };
}
fn physical(r: layout.Rect, s: f32) render.FractionalRect {
    return .{ .x = @as(f64, r.x) * s, .y = @as(f64, r.y) * s, .width = @as(f64, r.width) * s, .height = @as(f64, r.height) * s };
}
fn clip(r: layout.Rect, s: f32) render.Rect {
    const p = physical(r, s);
    const x = @floor(p.x);
    const y = @floor(p.y);
    return .{ .x = @intFromFloat(x), .y = @intFromFloat(y), .width = @intFromFloat(@max(0, @ceil(p.x + p.width) - x)), .height = @intFromFloat(@max(0, @ceil(p.y + p.height) - y)) };
}
/// Admit one caller-owned physical pixel mapping to the selected CPU renderer.
pub fn target(bytes: []u8, w: u32, h: u32, stride: usize) !render.Target {
    return render.Target.init(bytes, .{ .width_px = w, .height_px = h, .stride_bytes = stride, .max_bytes = bytes.len });
}

// The same configured path recipe as the terminal and UI.
fn painter(renderer: *Renderer, fonts: *const fonts_module.Fonts, scale: f32) !*Painter {
    var fallbacks: [5][]const u8 = undefined;
    var count: usize = 0;
    for (fonts.paths[4..]) |path| {
        if (path.len == 0) continue;
        fallbacks[count] = path;
        count += 1;
    }
    return Painter.initPath(allocator, renderer, .{ .font_size = @intFromFloat(@max(1, @round(15 * scale))), .primary = fonts.paths[0], .fallbacks = fallbacks[0..count] });
}
/// Frame-local chrome painter over the selected renderer.
pub const Chrome = struct {
    app: *App,
    canvas: DrawingCanvas,
    painter: *Painter,
    scale: f32,
    /// Paint shared chrome fill at physical density.
    pub fn fill(self: Chrome, r: layout.Rect, c: Color) !void {
        try self.canvas.fillFractionalRect(physical(r, self.scale), rgb(c));
    }
    fn dividerStroke(self: Chrome, divider: layout.Divider, thickness: f32, color: Color) !void {
        const r = layout.dividerStroke(divider.rect, divider.axis, thickness, .{ self.scale, self.scale });
        try self.canvas.fillFractionalRect(.{ .x = r.x, .y = r.y, .width = r.w, .height = r.h }, rgb(color));
    }
    /// Paint shared rounded chrome at physical density.
    pub fn rounded(self: Chrome, r: layout.Rect, c: Color, radius: f32) !void {
        try self.canvas.roundedRect(physical(r, self.scale), .{ .radius = @as(f64, radius) * self.scale, .color = rgb(c) });
    }
    /// Borrow retained text within the exact clipped label.
    pub fn label(self: Chrome, bytes: []const u8, r: layout.Rect, x: f32, c: Color, density: f32) !void {
        if (bytes.len == 0 or r.width <= 0 or r.height <= 0) return;
        std.debug.assert(density == self.scale);
        const bounds = clip(r, self.scale);
        const child = try self.canvas.child(bounds);
        if (child.clip == null) return;
        const y = r.y + @max(0, (r.height - 18) / 2);
        try self.painter.draw(child, bytes, rgb(c), x * self.scale - @as(f32, @floatFromInt(bounds.x)), y * self.scale - @as(f32, @floatFromInt(bounds.y)));
    }
    /// Draw the common square menu border.
    pub fn outline(self: Chrome, rect: layout.Rect, color: Color) !void {
        try self.canvas.roundedRect(physical(rect, self.scale), .{ .radius = 0, .stroke = self.scale, .color = rgb(color) });
    }
    /// Borrow the current retained label painter.
    pub fn menuLabel(self: Chrome, bytes: []const u8, rect: layout.Rect, x: f32, color: Color) !void {
        try self.label(bytes, rect, x, color, self.scale);
    }
    /// The exact same retained field painter as Rename and Find.
    pub fn field(self: Chrome, rect: layout.Rect, edit: *widgets.Text, bytes: []const u8, placeholder: []const u8, active: bool) !void {
        try self.app.drawField(self, rect, edit, bytes, placeholder, active);
    }
    /// Draw a label in the active application palette.
    pub fn plainLabel(self: Chrome, bytes: []const u8, rect: layout.Rect, x: f32) !void {
        try self.menuLabel(bytes, rect, x, (try self.app.uiPalette()).text);
    }
    /// Draw one free-standing title in root coordinates.
    pub fn text(self: Chrome, bytes: []const u8, x: f32, y: f32) !void {
        try self.painter.draw(self.canvas, bytes, rgb((try self.app.uiPalette()).text), x * self.scale, y * self.scale);
    }
    /// Restrict this frame-local root view to the document viewport.
    pub fn setClip(self: *Chrome, rect: layout.Rect) !void {
        self.clearClip();
        self.canvas.clip = (try self.canvas.child(clip(rect, self.scale))).clip;
    }
    /// Restore root clipping, never extend beyond the frame bounds.
    pub fn clearClip(self: *Chrome) void {
        self.canvas.clip = self.canvas.bounds;
    }
    /// Paint the same retained field with the document's chosen chrome style.
    pub fn fieldStyled(self: Chrome, rect: layout.Rect, edit: *widgets.Text, bytes: []const u8, placeholder: []const u8, active: bool, round_corners: bool) !void {
        try self.app.drawFieldStyled(self, rect, edit, bytes, placeholder, active, round_corners);
    }
    /// Paint shared list highlight policy in the selected renderer.
    pub fn listRow(self: Chrome, rect: layout.Rect, selected: bool, hovered: bool, focused: bool) !void {
        try picker.drawListRow(self.app, self, rect, selected, hovered, focused);
    }
    /// Paint shared list scrollbar policy.
    pub fn listScroll(self: Chrome, rows: widgets.Rows, first: usize, count: usize) !void {
        try picker.drawListScroll(self.app, self, rows, first, count);
    }
    /// Sample the shared icon vocabulary from Wattle's selected catalog.
    pub fn icon(self: Chrome, name: HeaderIcon, r: layout.Rect, c: Color) !void {
        const asset: icons.Name = switch (name) {
            .x => .lucide_x,
            .minus => .lucide_minus,
            .plus => .lucide_plus,
            .chevron_right => .lucide_chevron_right,
            .ellipsis => .lucide_ellipsis,
            .search => .lucide_search,
            .chevron_up => .lucide_chevron_up,
            .chevron_down => .lucide_chevron_down,
            .pencil => .lucide_pencil,
        };
        const side = @min(r.width, r.height);
        if (side <= 0) return;
        const square: layout.Rect = .{ .x = r.x + (r.width - side) / 2, .y = r.y + (r.height - side) / 2, .width = side, .height = side };
        const desired = side * self.scale;
        var size = icons.sizes[0];
        for (icons.sizes[1..]) |candidate| if (@abs(@as(f32, @floatFromInt(candidate)) - desired) < @abs(@as(f32, @floatFromInt(size)) - desired)) {
            size = candidate;
        };
        const sample: render.Sample = .{ .destination = physical(square, self.scale), .filter = .linear };
        if (comptime gpu_window) {
            const index = std.mem.indexOfScalar(icons.Name, Catalog.included, asset) orelse return error.NotIncluded;
            const density = std.mem.indexOfScalar(u16, &icons.sizes, size) orelse return error.UnsupportedSize;
            const slot = &self.app.icon_textures[index][density];
            if (slot.* == null) slot.* = try self.app.renderer.createTexture(try Catalog.view(asset, size));
            try self.canvas.drawTextureMask(slot.*.?, sample, rgb(c));
        } else try self.canvas.drawMask(try Catalog.view(asset, size), sample, rgb(c));
    }
};
const HeaderCache = struct {
    pixels: []u8 = &.{},
    width: u32 = 0,
    height: u32 = 0,
    picture: ?Header.Picture = null,
    fn deinit(self: *HeaderCache) void {
        allocator.free(self.pixels);
        self.* = .{};
    }
    fn prepare(self: *HeaderCache, app: *App) !void {
        if (comptime gpu_window) return; // Direct chrome; no raster header upload.
        if (app.headerHeight() == 0) {
            self.deinit();
            return;
        }
        const picture = try Header.capture(app);
        if (self.picture) |*previous| if (previous.eql(&picture)) return;
        const w: u32 = @intFromFloat(@ceil(picture.width * picture.scale));
        const h: u32 = @intFromFloat(@ceil(chrome.height * picture.scale));
        const bytes = @as(usize, w) * h * 4;
        if (bytes > 2 * 1024 * 1024) {
            self.deinit();
            return;
        }
        if (self.pixels.len != bytes) self.pixels = try allocator.realloc(self.pixels, bytes);
        self.picture = null;
        const drawing = try app.renderer.begin(try target(self.pixels, w, h, @as(usize, w) * 4), null);
        // zig-audit: acknowledge catch_unreachable
        // reason: Exact synchronous frame remains owned until end.
        errdefer drawing.abort() catch unreachable;
        try drawing.clear(rgb(picture.colors.title));
        try Header.draw(Chrome{ .app = app, .canvas = try drawing.canvas(), .painter = app.ui_painter, .scale = app.scale }, &picture);
        try drawing.end();
        self.width = w;
        self.height = h;
        self.picture = picture;
    }
    fn draw(self: *const HeaderCache, app: *App, sink: Chrome) !void {
        if (app.headerHeight() == 0) return;
        if (comptime !gpu_window) {
            if (self.picture != null) {
                const view = try render.PixelView.init(self.pixels, .{ .extent = .{ .width = self.width, .height = self.height }, .stride_bytes = @as(usize, self.width) * 4, .max_bytes = self.pixels.len, .format = .xrgb8888 });
                try sink.canvas.drawImage(view, .{ .destination = .{ .x = 0, .y = 0, .width = @floatFromInt(self.width), .height = @floatFromInt(self.height) }, .filter = .nearest });
                return;
            }
        }
        const picture = try Header.capture(app);
        try Header.draw(sink, &picture);
    }
};

// Complete painted editor context. The wire receipt borrows only this
// copied snapshot during synchronous publication, never a mutable draft.
const FieldContext = struct {
    epoch: u64,
    worker: ?u64 = null,
    surrounding: ime.Surrounding,
    rectangle: api.ime.Rectangle,
    cause: @FieldType(api.ime.Context, "cause"),

    fn wire(self: *const FieldContext) api.ime.Context {
        return .{
            .surrounding = self.surrounding.wire(),
            .content = if (self.worker != null) .{ .hint = .{}, .purpose = .terminal } else null,
            .rectangle = self.rectangle,
            .cause = self.cause,
        };
    }

    fn rectangleAt(rect: render.FractionalRect, scale: f32, width: f32, height: f32) api.ime.Rectangle {
        const x = std.math.clamp(@round(rect.x / scale), 0, @max(0, width - 1));
        const y = std.math.clamp(@round(rect.y / scale), 0, @max(0, height - 1));
        return .{ .x = @intFromFloat(x), .y = @intFromFloat(y), .width = @intFromFloat(@max(1, @min(width - x, @round(rect.width / scale)))), .height = @intFromFloat(@max(1, @min(height - y, @round(rect.height / scale)))) };
    }

    fn capture(epoch: u64, bytes: []const u8, edit: widgets.Text, rect: render.FractionalRect, scale: f32, width: f32, height: f32, cause: @FieldType(api.ime.Context, "cause")) !FieldContext {
        return .{
            .epoch = epoch,
            .surrounding = try ime.Surrounding.capture(bytes, edit),
            .rectangle = rectangleAt(rect, scale, width, height),
            .cause = cause,
        };
    }

    fn captureTerminal(epoch: u64, worker: u64, rect: render.FractionalRect, scale: f32, width: f32, height: f32, cause: @FieldType(api.ime.Context, "cause")) FieldContext {
        return .{
            .epoch = epoch,
            .worker = worker,
            // No terminal-owned surrounding text or edit offsets.
            .surrounding = .{ .source_len = 0, .cursor = 0, .anchor = 0 },
            .rectangle = rectangleAt(rect, scale, width, height),
            .cause = cause,
        };
    }
};

fn innerField(rect: layout.Rect) layout.Rect {
    return .{ .x = rect.x + 7, .y = rect.y + 3, .width = @max(1, rect.width - 14), .height = @max(1, rect.height - 6) };
}

/// Actual Local workspace with selected Window and renderer owners.
pub const App = struct {
    const Selection = union(enum) {
        unavailable,
        unknown,
        oversized,
        known: ?selection_clipboard.Offer,

        /// Only a successfully observed selection can authorize a transfer.
        pub fn availability(self: Selection) clipboard_broker.Broker.Availability {
            return switch (self) {
                .known => .ready,
                .unknown => .unknown,
                .unavailable => .unavailable,
                .oversized => .oversized,
            };
        }
    };
    const WaylandState = struct {
        adapter: key.Adapter = .{},
        axes: mouse.AxisFrame = .{},
        pending_sync: bool = false,
        sync_covers_modifier: bool = false,
        clipboard: ?selection_clipboard.Clipboard = null,
        primary: ?selection_clipboard.Primary = null,
        drop_choice: ?DropChoice = null,
        clipboard_trigger: ?W.DataTrigger = null,
        osc52_trigger: ?W.DataTrigger = null,
        clipboard_selection: Selection = .unavailable,
        primary_selection: Selection = .unavailable,
        clipboard_input_prompt: ?clipboard_broker.Ticket = null,
        clipboard_displayed: ?clipboard_ui.Consent = null,
        clipboard_press: ?clipboard_ui.Press = null,
        clipboard_consume_release: bool = false,
        clipboard_painted: ?clipboard_ui.Consent = null,
        clipboard_candidate: ?clipboard_ui.Consent = null,
        clipboard_configures: u64 = 0,
        clipboard_scale: u32 = 0,
        paste_offers: std.EnumArray(VT.KittyLocation, ?struct { digest: [32]u8, offer: ?selection_clipboard.Offer }) = .initFill(null),
        clipboard_repeat: std.EnumArray(VT.KittyLocation, ?struct { ticket: clipboard_broker.Ticket, offer: selection_clipboard.Offer }) = .initFill(null),
        clipboard_approval: ?struct { ticket: clipboard_broker.Ticket, trigger: W.DataTrigger, offer: ?selection_clipboard.Offer } = null,
        painted_context: ?FieldContext = null,
        published_context: ?FieldContext = null,
        ime_field: ?struct { field: api.ime.Field, epoch: u64, worker: ?u64 = null } = null,
        context_cause: @FieldType(api.ime.Context, "cause") = .other,
    };
    const Win32State = struct {
        const ImeAnchor = struct { epoch: u64, worker: ?u64, caret: api.ImeCaret };
        const ImeField = struct { field: api.ImeField, anchor: ImeAnchor };
        const CutTarget = struct {
            destination: selection_clipboard.Destination,
            range: @import("wattle_ui_editor").Range,
        };
        const ClipboardEffect = union(enum) { paste: selection_clipboard.Destination, publish: ?CutTarget };
        const PendingTransfer = struct {
            transfer: @import("wattle_platform").transfer.Transfer,
            effect: ?ClipboardEffect,
            deadline: u64,
        };
        painted_ime: ?ImeAnchor = null,
        ime_field: ?ImeField = null,
        ime_refused_epoch: ?u64 = null,
        dirty: bool = true,
        closed: bool = false,
        drawable: bool = true,
        pointer_buttons: u8 = 0,
        modifier_holds: @import("win32_host.zig").ModifierHolds = .{},
        clipboard_transfer: ?PendingTransfer = null,
    };
    wayland: if (win32) void else WaylandState = if (win32) {} else .{},
    win32_state: if (win32) Win32State else void = if (win32) .{} else {},
    init: std.process.Init,
    configuration: *config.Config,
    fonts: *fonts_module.Fonts,
    display: *W.Display,
    window: *W.Surface,
    renderer: *Renderer,
    ui_painter: *Painter,
    wake_descriptor: wake.Descriptor,
    new_windows: u8 = 0,
    bindings: bindings_module.Bindings,
    width: f32 = 1000,
    height: f32 = 650,
    scale: f32 = 1,
    now: u64 = 0,
    workspace: workspace.State = .{},
    keyboard: key_input.AppKeyboard = .{},
    focused: bool = false,
    visibility_retry_pending: bool = false,
    rename_editor: ?workspace.RenameEditor = null,
    palette: ?picker.Picker = null,
    settings_editor: ?settings.Editor = null,
    settings_draft: ?config.Config = null,
    chooser: ?*font_chooser.Chooser = null,
    chooser_preview_base: ?config.Config = null,
    chooser_sample: ?struct { key: font_chooser.SampleKey, painter: *Painter } = null,
    broker: ?*clipboard_broker.Broker = null,
    settings_scroll_offset: f32 = 0,
    settings_scroll_grab: ?f32 = null,
    color_drag: ?u8 = null,
    field_workspace: ?*field_view.Workspace = null,
    field_used: bool = false,
    field_epoch: u64 = 1,
    preedit: field_view.Preedit = .{},

    capture: ?Gestures.PointerCapture = null,
    wheel: pointer.WheelOwner(Pane) = .{},
    selecting: ?Gestures.SelectionDrag = null,
    scrolling: ?Gestures.ScrollDrag = null,
    selection_tick: u64 = 0,
    drag: gestures.Drag = .none,
    chrome_pressed: chrome.Button = .none,
    hover_point: ?struct { x: f32, y: f32 } = null,
    hover_divider: ?layout.Drag = null,
    consume_left_release: bool = false,
    window_grab: bool = false,
    cursor_deadline: ?u64 = null,
    notice: [256]u8 = undefined,
    notice_len: usize = 0,
    notice_until: u64 = 0,
    toast_animated: bool = false,
    toast_owner: ?u16 = null,
    toast_last_summary: host_status.Summary = .{},
    toast_done_until: u64 = 0,
    header: HeaderCache = .{},
    icon_textures: if (gpu_window) [Catalog.included.len][icons.sizes.len]?render.Texture else void = if (gpu_window) @splat(@splat(null)) else {},
    /// Construct the shared workspace with the selected native window and borrowed renderer.
    pub fn create(init: std.process.Init, configuration: *config.Config, fonts: *fonts_module.Fonts, display: *W.Display, surface: *W.Surface, renderer: *Renderer, notification: wake.Descriptor, scale: f32) !App {
        return .{ .init = init, .configuration = configuration, .fonts = fonts, .display = display, .window = surface, .renderer = renderer, .wake_descriptor = notification, .bindings = try bindings_module.Bindings.fromOverrides(configuration.value.keybindings), .ui_painter = try painter(renderer, fonts, scale), .scale = scale };
    }
    /// A terminal or UI mutation makes its selected window eligible for repaint.
    pub fn invalidate(self: *App) void {
        if (win32) self.win32_state.dirty = true else self.window.invalidate();
    }
    /// The current host-owned close observation.
    pub fn windowClosed(self: *const App) bool {
        return if (win32) self.win32_state.closed else self.window.closed;
    }
    /// Presentation visibility is independent of keyboard focus.
    pub fn windowVisible(self: *const App) bool {
        return !self.windowClosed() and (if (win32) self.win32_state.drawable else true);
    }
    /// Borrow the current active tab.
    pub const tab = workspace.tab;
    /// Borrow the current active pane.
    pub const pane = workspace.pane;
    /// Return the persisted header visibility policy.
    pub const headerHeight = workspace.headerHeight;
    /// Resolve the exact logical pane layout region.
    pub const terminalBody = workspace.terminalBody;
    /// Map a pointer through the currently held terminal lattice.
    pub const pointerLocation = Gestures.pointerLocation;
    /// Selected retained pane resource owner.
    pub fn makeCanvas(self: *App) PaneCanvas {
        return PaneCanvas.init(allocator, self.renderer, 64 * 1024 * 1024);
    }
    /// Compare deadlines in the exact worker clock domain.
    pub fn clipboardNow(self: *const App) u64 {
        return @intCast(std.Io.Clock.awake.now(self.init.io).toNanoseconds());
    }
    fn checkClipboardTrigger(self: *App, location: VT.KittyLocation, trigger: W.DataTrigger) !void {
        switch (location) {
            .clipboard => try self.display.input.checkDataTrigger(.clipboard, trigger),
            .primary => try self.display.input.checkDataTrigger(.primary, trigger),
        }
    }

    /// Copy metadata from exactly the requested selection.
    pub fn clipboardInventory(self: *App, location: VT.KittyLocation) clipboard_broker.InventoryResult {
        return switch (location) {
            .clipboard => if (self.wayland.clipboard) |*channel| channel.inventory() else .unavailable,
            .primary => if (self.wayland.primary) |*channel| channel.inventory() else .unavailable,
        };
    }
    /// Timed and paste reads can receive only from the original offer.
    /// Neither receives a serial that could authorize publication.
    pub fn beginKittyRead(self: *App, ticket: clipboard_broker.Ticket, admission: clipboard_broker.ReadAdmission) !?*clipboard_broker.Batch {
        const offer: ?selection_clipboard.Offer = switch (admission.authority) {
            .paste => |digest| blk: {
                const saved = self.wayland.paste_offers.get(ticket.location) orelse return error.StaleDataTrigger;
                if (!std.crypto.timing_safe.eql([32]u8, saved.digest, digest)) return error.StaleDataTrigger;
                self.wayland.paste_offers.set(ticket.location, null);
                break :blk saved.offer;
            },
            .timed => |original| blk: {
                const saved = self.wayland.clipboard_repeat.get(ticket.location) orelse return error.StaleDataTrigger;
                if (!std.meta.eql(original, saved.ticket)) return error.StaleDataTrigger;
                break :blk saved.offer;
            },
            .gesture => blk: {
                const approval = self.wayland.clipboard_approval orelse return error.StaleDataTrigger;
                if (!std.meta.eql(approval.ticket, ticket)) return error.StaleDataTrigger;
                try self.checkClipboardTrigger(ticket.location, approval.trigger);
                break :blk approval.offer;
            },
        };
        return switch (ticket.location) {
            .clipboard => if (self.wayland.clipboard) |*channel| channel.beginKitty(&self.broker.?.read_budget, ticket, offer, admission.requested, self.now) else error.ClipboardUnavailable,
            .primary => if (self.wayland.primary) |*channel| channel.beginKitty(&self.broker.?.read_budget, ticket, offer, admission.requested, self.now) else error.ClipboardUnavailable,
        };
    }

    fn kittyReadTurn(self: *App, comptime Channel: type, clipboard: *Channel) void {
        const ticket = clipboard.kittyTicket() orelse return;
        const broker = self.broker.?;
        if (!broker.receiving(ticket, self.clipboardNow())) {
            clipboard.cancel() catch |failure| self.report(failure);
            return;
        }
        const completed = clipboard.kittyTurn(ticket, self.now) catch {
            clipboard.cancel() catch |failure| self.report(failure);
            if (broker.recordRead(ticket, null, self.clipboardNow())) clipboard_ui.wakeClipboardWorkers(self);
            return;
        } orelse return;
        if (broker.recordRead(ticket, completed, self.clipboardNow())) clipboard_ui.wakeClipboardWorkers(self);
    }

    /// Publish using only the real release ticket of this exact consent.
    pub fn clipboardPublish(self: *App, ticket: clipboard_broker.Ticket, data: *VT.KittyWriteData) VT.KittyWriteStatus {
        const approved = self.wayland.clipboard_approval orelse return .EPERM;
        if (!std.meta.eql(approved.ticket, ticket)) return .EPERM;
        return switch (ticket.location) {
            .clipboard => if (self.wayland.clipboard) |*channel| channel.publishKitty(approved.trigger, data) else .ENOSYS,
            .primary => if (self.wayland.primary) |*channel| channel.publishKitty(approved.trigger, data) else .ENOSYS,
        };
    }
    /// Observe only the explicitly requested selection.
    pub fn clipboardSelection(self: *const App, location: VT.KittyLocation) Selection {
        return switch (location) {
            .clipboard => self.wayland.clipboard_selection,
            .primary => self.wayland.primary_selection,
        };
    }

    /// Record the real, already delivered approval release occurrence.
    pub fn admitClipboardApproval(self: *App, ticket: clipboard_broker.Ticket) bool {
        const trigger = self.wayland.clipboard_trigger orelse return false;
        self.checkClipboardTrigger(ticket.location, trigger) catch return false;
        const selected = self.clipboardSelection(ticket.location);
        if (selected != .known) return false;
        self.wayland.clipboard_approval = .{ .ticket = ticket, .trigger = trigger, .offer = selected.known };
        return true;
    }
    /// Retire transport authority independently of the broker's copied payload.
    pub fn retireClipboardApproval(self: *App) void {
        self.wayland.clipboard_approval = null;
        self.wayland.osc52_trigger = null;
        if (self.broker) |broker| broker.setWriteTicket(0);
    }
    /// Clear unarmed paint receipts and modal input without spinning idle.
    pub fn retireClipboardPresentation(self: *App) void {
        const had_prompt = self.wayland.clipboard_input_prompt != null or self.wayland.clipboard_painted != null or self.wayland.clipboard_candidate != null;
        self.wayland.clipboard_painted = null;
        self.wayland.clipboard_candidate = null;
        if (had_prompt) {
            self.keyboard.retireOverlay();
            self.display.input.cancelActiveRepeat();
            self.invalidate();
        }
    }
    /// Yield all current terminal input to the exact consent occurrence.
    pub fn retireClipboardInput(self: *App) !void {
        self.retireFieldPresentation();
        Gestures.cancelPaneDrag(self);
        self.chrome_pressed = .none;
        self.window_grab = false;
        self.wheel.reset();
        self.wayland.axes = .{};
        try Gestures.finishPointer(self);
        self.display.input.cancelActiveRepeat();
        try self.keyboard.releaseTerminal();
        self.invalidate();
    }
    fn setClipboardFocus(self: *App, owner: ?u64) void {
        if (!win32) clipboard_ui.setClipboardFocus(self, owner);
    }
    const clipboardSuperseded = clipboard_ui.clipboardSuperseded;

    fn observeClipboard(self: *App) void {
        var changed = false;
        inline for (.{ &self.wayland.clipboard, &self.wayland.primary }, .{ &self.wayland.clipboard_selection, &self.wayland.primary_selection }, .{ VT.KittyLocation.clipboard, VT.KittyLocation.primary }) |channel, observed, location| {
            if (channel.*) |*owner| {
                const selected: Selection = if (owner.selection()) |offer|
                    .{ .known = offer }
                else |failure| switch (failure) {
                    error.MimeLimit => .oversized,
                    else => .unknown,
                };
                if (!std.meta.eql(selected, observed.*)) {
                    if (observed.* == .known) self.clipboardSuperseded(location);
                    observed.* = selected;
                    changed = true;
                }
            }
        }
        if (!changed) return;
        clipboard_ui.syncClipboardFocus(self);
    }

    fn clipboardGeometryCurrent(self: *const App) bool {
        return self.window.configures == self.wayland.clipboard_configures and self.window.scale == self.wayland.clipboard_scale;
    }

    // A committed draw is not itself input authority. Wait for its frame
    // callback and drain earlier input before arming the visible prompt.
    fn armClipboardConsent(self: *App) void {
        const candidate = self.wayland.clipboard_candidate orelse return;
        if (!self.clipboardGeometryCurrent()) {
            self.wayland.clipboard_displayed = null;
            self.wayland.clipboard_press = null;
            self.retireClipboardPresentation();
            return;
        }
        if (self.window.callback != null or self.display.input.hasFor(self.window.surface)) return;
        const prompt = clipboard_ui.prompt(self) orelse return;
        if (!std.meta.eql(candidate.ticket, prompt.ticket) or !self.focused) return;
        // Includes any un-delivered input tickets still in a framed queue.
        self.display.input.revokeDataTrigger();
        self.wayland.clipboard_displayed = candidate;
        self.wayland.clipboard_candidate = null;
    }

    fn clipboardPointer(self: *App, event: api.input.Event) bool {
        const prompt = clipboard_ui.prompt(self);
        if (prompt) |value| clipboard_ui.admitPrompt(self, value);
        switch (event.value) {
            .pointer_enter => return false,
            .pointer_leave => {
                self.wayland.clipboard_press = null;
                return false;
            },
            .button => |b| {
                if (mouse.button(b.code) != .left) {
                    self.wayland.clipboard_press = null;
                    return prompt != null;
                }
                const x = mouse.logical(b.at.x);
                const y = mouse.logical(b.at.y);
                var fresh = self.clipboardGeometryCurrent();
                if (self.wayland.clipboard_trigger) |trigger| {
                    self.checkClipboardTrigger(if (prompt) |value| value.ticket.location else .clipboard, trigger) catch {
                        fresh = false;
                    };
                } else fresh = false;
                if (b.pressed) return clipboard_ui.press(self, x, y, fresh);
                return clipboard_ui.release(self, x, y, fresh);
            },
            .motion => |e| {
                if (prompt == null) return false;
                self.hover_point = .{ .x = mouse.logical(e.at.x), .y = mouse.logical(e.at.y) };
                return true;
            },
            else => return prompt != null,
        }
    }
    /// Stage the retained painter using the same candidate font recipe.
    pub const ConfigurationPainter = *Painter;
    /// Acquire the new painter before any worker or persisted state changes.
    pub fn stageConfigurationPainter(self: *App, fonts: *const fonts_module.Fonts) !ConfigurationPainter {
        return painter(self.renderer, fonts, self.scale);
    }
    /// Retire old visual caches only after the shared transaction commits.
    pub fn adoptConfigurationPainter(self: *App, replacement: ConfigurationPainter) void {
        self.retireWorkspace();
        self.retireFieldPresentation();
        self.ui_painter.deinit();
        self.ui_painter = replacement;
        self.header.deinit();
    }

    /// Resolve the actual saved palette.
    pub fn uiPalette(self: *const App) !Palette.Palette {
        return Palette.resolve(self.configuration.value.app_theme, self.configuration.value.app_colors);
    }

    /// Retire logical gestures and key holds before the pane dies.
    pub fn retirePane(self: *App, p: *Pane) void {
        if (self.capture) |held| if (held.target == p) {
            Gestures.finishPointer(self) catch |failure| self.report(failure);
            self.capture = null;
        };
        if (self.selecting) |held| if (held.pane == p) {
            self.selecting = null;
        };
        if (self.scrolling) |held| if (held.pane == p) {
            self.scrolling = null;
        };
        if (self.wheel.target == p) self.wheel.reset();
        if (p.owner) |owner| {
            if (win32) {
                if (self.win32_state.ime_field) |held| {
                    if (held.anchor.epoch == self.field_epoch and held.anchor.worker == owner.occurrenceIdentity()) self.retireFieldPresentation();
                }
            } else if (self.wayland.ime_field) |held| {
                if (held.epoch == self.field_epoch and held.worker == owner.occurrenceIdentity()) self.retireFieldPresentation();
            }
            self.keyboard.forget(owner);
        }
    }
    /// Retire geometry-bound gestures without changing the terminal input owner.
    pub fn retireLayoutGestures(self: *App) void {
        Gestures.cancelPaneDrag(self);
        self.hover_divider = null;
    }

    /// Retire the old logical input owner.
    pub fn loseKeyboard(self: *App) !void {
        self.setClipboardFocus(null);
        const was_overlay = self.overlay();
        self.settings_scroll_grab = null;
        self.color_drag = null;
        self.retireFieldPresentation();
        self.keyboard.retireOverlay();
        self.cursor_deadline = null;
        if (self.workspace.tab_count != 0) {
            self.pane().blink.reset();
            self.pane().motion.reset();
        }
        try Gestures.finishPointer(self);
        self.wheel.reset();
        self.retireLayoutGestures();
        if (!win32) self.display.input.cancelActiveRepeat();
        try self.keyboard.releaseTerminal();
        if (self.workspace.tab_count == 0 or !self.focused or was_overlay) return;
        const owner = self.pane().owner orelse return;
        const status = owner.snapshot();
        if (status.failure == null and !status.closed) try owner.submit(.{ .input = .{ .focus = .out } });
    }
    /// Route actual focus only when a terminal owns input.
    pub fn gainKeyboard(self: *App) !void {
        if (!win32) clipboard_ui.syncClipboardFocus(self);
        if (self.workspace.tab_count == 0 or !self.focused or self.overlay()) return;
        const owner = self.pane().owner orelse return;
        const status = owner.snapshot();
        if (status.failure == null and !status.closed) try owner.submit(.{ .input = .{ .focus = .in } });
    }

    /// Rename takes precedence over the other modal owner.
    pub fn closeOtherEditors(self: *App) !void {
        if (self.chooser != null) try font_chooser.chooserCancel(self);
        picker.clearPalette(self);
        if (self.settings_editor != null) settings_input.closeSettings(self);
    }

    /// Check hover against the exact shared control geometry.
    pub fn isHovered(self: *const App, rect: layout.Rect) bool {
        return if (self.hover_point) |point| rect.contains(point.x, point.y) else false;
    }

    /// Immediately retire logical provider authority. The exact wire
    /// field is disabled after draining already queued provider facts.
    pub fn retireFieldPresentation(self: *App) void {
        self.cancelClipboardRead();
        std.debug.assert(self.field_epoch != std.math.maxInt(u64));
        self.field_epoch += 1;
        self.cancelComposition();
        if (!win32) {
            self.wayland.published_context = null;
            self.wayland.context_cause = .other;
        }
    }

    /// Clear transient field composition, not committed bytes.
    pub fn cancelComposition(self: *App) void {
        self.preedit.clear();
        if (win32) self.win32_state.painted_ime = null else self.wayland.painted_context = null;
    }

    /// Whether a local editor currently owns the keyboard.
    pub fn overlay(self: *const App) bool {
        return self.workspace.tab_count != 0 and
            (self.rename_editor != null or self.palette != null or self.settings_editor != null or self.chooser != null or self.workspace.tabs[self.workspace.active].?.panes[self.workspace.tabs[self.workspace.active].?.tree.active].?.finder != null);
    }

    fn localFieldChange(self: *App) void {
        self.cancelClipboardRead();
        if (self.preedit.len != 0) self.retireFieldPresentation() else self.cancelComposition();
        if (!win32) self.wayland.context_cause = .other;
        self.invalidate();
    }

    fn fieldWorkspace(self: *App) !*field_view.Workspace {
        if (self.field_workspace == null) self.field_workspace = try field_view.Workspace.create(allocator);
        return self.field_workspace.?;
    }

    fn retireWorkspace(self: *App) void {
        if (self.field_workspace) |value| {
            value.destroy();
            self.ui_painter.releaseVisualScratch();
        }
        self.field_workspace = null;
    }

    /// Open or toggle the actual application menu.
    pub fn openPalette(self: *App, profile: bool) !void {
        if (self.chooser != null) return error.FontChooserActive;
        if (self.palette) |current| if (current.profile == profile) return picker.closePalette(self);
        try self.loseKeyboard();
        fields.clearRename(self);
        if (self.settings_editor != null) settings_input.closeSettings(self);
        self.palette = .{ .profile = profile };
    }
    /// Read the open draft or live settings when no draft exists.
    pub const settingsConfiguration = settings_input.settingsConfiguration;

    /// Retire logical input ownership on a Settings field transition.
    pub fn settingsFieldBoundary(self: *App) void {
        self.retireFieldPresentation();
        self.keyboard.retireOverlay();
        if (!win32) self.display.input.cancelActiveRepeat();
    }
    /// Retire the exact selected-face painter and its retained glyph resources.
    pub fn retireChooserSample(self: *App) void {
        if (self.chooser_sample) |sample| sample.painter.deinit();
        self.chooser_sample = null;
    }
    /// Paint the selected face independently of the live UI font and terminal recipe.
    pub fn drawChooserSample(self: *App, sink: *Chrome, ink: layout.Rect) !void {
        const chooser = self.chooser.?;
        const identity = try chooser.sampleKey(self.scale);
        if (self.chooser_sample == null or !std.meta.eql(self.chooser_sample.?.key, identity)) {
            self.retireChooserSample();
            const sample = try Painter.initPath(allocator, self.renderer, .{ .font_size = @intFromFloat(@max(1, @round(18 * self.scale))), .primary = try chooser.selectedPath() });
            self.chooser_sample = .{ .key = identity, .painter = sample };
        }
        const region = clip(ink, self.scale);
        const child = try sink.canvas.child(region);
        const colors = try self.uiPalette();
        const origin_x = ink.x * self.scale - @as(f32, @floatFromInt(region.x));
        for (font_chooser.sample_lines, 0..) |line, number| {
            const y = ink.y + 8 + @as(f32, @floatFromInt(number)) * 26;
            if (y >= ink.y + ink.height) break;
            try self.chooser_sample.?.painter.draw(child, line, rgb(colors.text), origin_x, y * self.scale - @as(f32, @floatFromInt(region.y)));
        }
    }

    /// Delegate the admitted URI to the ordinary desktop handler.
    pub fn launchHyperlink(self: *App, bytes: []const u8) !void {
        if (win32) return error.DesktopLaunchUnavailable;
        try desktop.openUri(self.init.io, bytes);
    }
    /// Record a bounded visible notice.
    pub fn setNotice(self: *App, message: []const u8) void {
        self.notice_len = @min(message.len, self.notice.len);
        @memcpy(self.notice[0..self.notice_len], message[0..self.notice_len]);
        self.notice_until = self.now / ms +| 5000;
        self.invalidate();
    }
    /// Expire on the same clock as cursor and status.
    pub fn expireNotice(self: *App, now: u64) void {
        if (now >= self.notice_until) self.notice_len = 0;
    }
    /// Report the precise nonfatal host error.
    // zig-audit: acknowledge anytype
    // reason: Distinct owner errors retain their exact inferred error sets.
    pub fn report(self: *App, failure: anytype) void {
        std.log.warn("Howl: {s}", .{@errorName(failure)});
        self.setNotice(if (std.mem.eql(u8, @errorName(failure), "InvalidFontFaces")) "Font styles need matching terminal metrics" else @errorName(failure));
    }

    /// Expected clipboard and drop refusals must not block the reactor
    // on stderr. Keep unexpected transport and invariant errors visible.
    // zig-audit: acknowledge anyerror
    // reason: Classify only explicit transfer refusals from the composed owners.
    pub fn reportClipboardTransfer(self: *App, failure: anyerror) void {
        switch (failure) {
            error.ClipboardEmpty => self.setNotice("Clipboard is empty"),
            error.ClipboardTextUnavailable, error.MimeUnavailable => self.setNotice("Clipboard format is unavailable"),
            error.ClipboardUnavailable, error.PrimarySelectionUnavailable => self.setNotice("Selection is unavailable"),
            error.ClipboardSuperseded, error.StaleOffer => self.setNotice("Paste cancelled because the selection changed"),
            error.NotFocused, error.StaleDataTrigger, error.NoClipboardDestination, error.PaneUnavailable, error.TerminalStopped, error.ClipboardFocus => self.setNotice("Paste destination or approval is no longer available"),
            error.Timeout => self.setNotice("Clipboard transfer timed out"),
            error.LimitExceeded, error.DropLimit => self.setNotice("Clipboard transfer is too large to paste"),
            error.MimeLimit => self.setNotice("Clipboard offers too many or oversized formats"),
            error.InvalidClipboardText => self.setNotice("Paste requires valid UTF-8 text without NUL bytes"),
            error.InvalidDrop => self.setNotice("Drop requires valid nonempty text or local file URLs"),
            error.StaleDrag, error.StaleDrop => self.setNotice("Drop is no longer available"),
            error.OutOfMemory, error.ReadLimit, error.ReadBudget, error.InputQueueFull, error.InputBackpressured, error.SourceBudget, error.SourceLimit, error.ClipboardBusy => self.setNotice("Clipboard transfer is busy"),
            error.CopyLimit => self.setNotice("Selection exceeds copy capacity"),
            error.NoSelection => self.setNotice("No text selected"),
            error.StaleSelection, error.SelectionContextChanged, error.SelectionEvicted => self.setNotice("Selection is no longer available"),
            error.TextLimit, error.ClipboardLimit => self.setNotice("Clipboard text exceeds capacity"),
            error.ClipboardMemory, error.ClipboardRead, error.ClipboardPublish, error.ClipboardProcess, error.ClipboardMapping => self.setNotice("Native clipboard transfer failed"),
            error.InvalidText => self.setNotice("Paste is not valid for this field"),
            else => self.report(failure),
        }
    }

    /// Dispatch the exact common command registry target.
    pub fn dispatch(self: *App, action: bindings_module.Target) !void {
        if (self.chooser != null) return error.FontChooserActive;
        if (!workspace.targetEnabled(self, action)) return;
        if (!win32 and !self.overlay() and self.wayland.ime_field != null) self.retireFieldPresentation();
        self.notice_len = 0;
        if (!(action == .action and action.action == .rename_tab)) try fields.finishRename(self, false);
        if (self.settings_editor != null and !(action == .action and action.action == .open_settings)) {
            settings_input.closeSettings(self);
            try self.gainKeyboard();
        }
        if (self.palette != null and !(action == .action and
            (action.action == .open_command_palette or action.action == .open_profile_menu))) try picker.closePalette(self);
        if (try workspace.dispatchCommon(self, action)) return;
        switch (action) {
            .action => |a| switch (a) {
                .toggle_fullscreen => if (win32) try self.window.setFullscreen(!(try self.window.status()).fullscreen) else try self.window.setFullscreen(!self.window.toplevel_state.fullscreen),
                .new_window => {
                    if (window_limit == 1) return desktop.newWindow(self.init.io);
                    if (self.new_windows == window_limit) return error.WindowLimit;
                    self.new_windows += 1;
                },
                .rename_tab => try fields.beginRename(self),
                .open_command_palette => try self.openPalette(false),
                .open_profile_menu => try self.openPalette(true),
                .open_settings => try settings_input.toggleSettings(self),
                else => return error.OverlayUnavailable,
            },
            .paste_clipboard => self.beginClipboardPaste(),
            .copy_selection => {
                const owner = self.pane().requireOwner() catch |failure| return self.reportClipboardTransfer(failure);
                const bytes = owner.copySelection(allocator, @import("selection.zig").copy_limit) catch |failure| return self.reportClipboardTransfer(failure);
                defer allocator.free(bytes);
                self.copyClipboard(bytes) catch |failure| self.reportClipboardTransfer(failure);
            },
            .toggle_find => try fields.toggleFind(self),
            else => return error.ActionUnavailable,
        }
    }
    fn clipboardDestination(self: *App) ?selection_clipboard.Destination {
        if (!self.focused or !self.workspace.running or self.workspace.tab_count == 0 or self.windowClosed()) return null;
        const owner = self.pane().owner orelse return null;
        const status = owner.snapshot();
        if (status.closed or status.child_exit != null or status.failure != null) return null;
        if (self.chooser) |chooser| {
            if (chooser.button != null) return null;
        } else if (self.settings_editor != null and self.settingsFieldOwner() == .none) return null;
        return .{ .worker = owner.occurrenceIdentity(), .epoch = self.field_epoch, .field = self.overlay(), .paste_event_generation = if (self.overlay()) null else status.paste_event_generation };
    }

    const DropTarget = struct {
        destination: selection_clipboard.Destination,
        logical: W.Extent,
        scale: u32,

        fn capture(window: *const W.Surface, worker: u64, epoch: u64) DropTarget {
            // Activation can configure the surface without changing the hit test.
            return .{
                .destination = .{ .worker = worker, .epoch = epoch, .field = false },
                .logical = window.logical.?,
                .scale = window.scale,
            };
        }
    };
    const DropChoice = struct {
        id: selection_clipboard.DragId,
        target: ?DropTarget,
        format: ?selection_clipboard.DropFormat,
    };

    fn dropPane(self: *App, x_256: i32, y_256: i32) ?*Pane {
        const logical = self.window.logical orelse return null;
        if (self.width != @as(f32, @floatFromInt(logical.width)) or self.height != @as(f32, @floatFromInt(logical.height)) or
            self.scale != @as(f32, @floatFromInt(self.window.scale)) / 120) return null;
        return self.dropPaneAt(@as(f32, @floatFromInt(x_256)) / 256, @as(f32, @floatFromInt(y_256)) / 256);
    }

    /// Resolve a complete drop to the existing checked terminal pane hit.
    pub fn dropPaneAt(self: *App, x: f32, y: f32) ?*Pane {
        if (!self.workspace.running or self.windowClosed() or self.workspace.tab_count == 0 or
            self.overlay() or clipboard_ui.prompt(self) != null or self.capture != null or
            self.selecting != null or self.scrolling != null or self.drag != .none or self.window_grab) return null;
        const slot = Gestures.pointerPane(self, x, y) orelse return null;
        const p = self.tab().panes[slot] orelse return null;
        const owner = p.owner orelse return null;
        const status = owner.snapshot();
        if (status.closed or status.child_exit != null or status.failure != null or p.finder != null or p.graphics_failure != null) return null;
        if (self.pointerLocation(p, x, y, false) == null) return null;
        return p;
    }

    fn dropTarget(self: *App, x_256: i32, y_256: i32) ?DropTarget {
        const p = self.dropPane(x_256, y_256) orelse return null;
        return DropTarget.capture(self.window, p.owner.?.occurrenceIdentity(), self.field_epoch);
    }

    fn dropTurn(self: *App, clipboard: *selection_clipboard.Clipboard) !void {
        // A retained drop has priority over hover. Recheck the exact
        // destination at the final coordinates, not the current focus.
        if (try clipboard.pendingDrop()) |drop| {
            errdefer {
                if (clipboard.pendingDrop() catch null) |pending| {
                    if (std.meta.eql(pending.id, drop.id)) clipboard.discardDrop(drop.id) catch |failure| self.report(failure);
                }
                self.wayland.drop_choice = null;
            }
            const choice = self.wayland.drop_choice orelse return error.StaleDrop;
            const destination_target = self.dropTarget(drop.x_256, drop.y_256) orelse return error.StaleDrop;
            if (!std.meta.eql(choice.id, drop.id) or !std.meta.eql(choice.target, @as(?DropTarget, destination_target))) return error.StaleDrop;
            const format = choice.format orelse return error.StaleDrop;
            if (drop.phase == .awaiting_read) {
                // Share the ordinary receive lane and revoke any previous
                // primary paste; a drop is never a second pending paste.
                if (self.wayland.primary) |*primary| {
                    if (primary.kittyTicket() == null) try primary.cancel();
                }
                try clipboard.beginDrop(drop.id, destination_target.destination, self.now);
            } else if (drop.phase != .reading) return error.DropNotComplete;
            const complete = (try clipboard.readTurn(destination_target.destination, self.now)) orelse return;
            defer complete.deinit();
            if (!std.meta.eql(complete.drop, @as(?selection_clipboard.DragId, drop.id))) return error.StaleDrop;
            const quoted: []u8 = if (format == .files) try allocator.alloc(u8, selection_clipboard.paste_limit) else &.{};
            defer allocator.free(quoted);
            const bytes = try selection_clipboard.dropPayload(format, complete.bytes(), quoted);
            const p = self.dropPane(drop.x_256, drop.y_256) orelse return error.StaleDrop;
            try p.submit(.{ .input = .{ .paste = bytes } });
            // The worker now owns the complete copied paste intent.
            // No finish for invalid data or a refused worker admission.
            try clipboard.finishDrop(drop.id);
            self.wayland.drop_choice = null;
            if (self.wayland.ime_field != null) self.retireFieldPresentation();
            self.invalidate();
            return;
        }
        const hover = clipboard.hover() catch |failure| switch (failure) {
            error.MimeLimit => null,
            else => return failure,
        } orelse {
            self.wayland.drop_choice = null;
            return;
        };
        const destination_target = if (hover.id.surface == self.window.surface.stamp and hover.copy_offered and clipboard.readIdle())
            self.dropTarget(hover.x_256, hover.y_256)
        else
            null;
        if (self.wayland.drop_choice) |previous| {
            // Motion within the same admitted pane is not a new MIME
            // decision. On a boundary change chooseDrag still receives the
            // exact current hover revision from Platform.
            if (std.meta.eql(previous.id, hover.id) and std.meta.eql(previous.target, destination_target)) return;
        }
        self.wayland.drop_choice = null;
        const format = try clipboard.chooseDrop(hover, destination_target != null);
        self.wayland.drop_choice = .{ .id = hover.id, .target = destination_target, .format = format };
    }

    /// Retire the pending read or deferred cut authority on destination change.
    pub fn cancelClipboardRead(self: *App) void {
        if (win32) {
            if (self.win32_state.clipboard_transfer) |*pending| {
                if (pending.effect) |*effect| switch (effect.*) {
                    .paste => {
                        pending.effect = null;
                        pending.transfer.cancel() catch |failure| self.reportClipboardTransfer(failure);
                    },
                    .publish => |*cut| cut.* = null,
                };
                if (pending.effect == null and (pending.transfer.ready() catch false)) {
                    pending.transfer.deinit();
                    self.win32_state.clipboard_transfer = null;
                }
            }
            return;
        }
        self.wayland.drop_choice = null;
        inline for (.{ &self.wayland.clipboard, &self.wayland.primary }) |slot| {
            if (slot.*) |*channel| {
                if (channel.kittyTicket()) |ticket| {
                    if (self.broker.?.receiving(ticket, self.clipboardNow())) self.clipboardSuperseded(ticket.location);
                }
                channel.cancel() catch |failure| self.report(failure);
            }
        }
    }

    /// Publish the exact completed user selection on primary only.
    /// Unsupported primary managers do not prevent ordinary selection.
    pub fn publishPrimarySelection(self: *App, p: *Pane) !void {
        if (win32) return;
        const primary = if (self.wayland.primary) |*value| value else return;
        if (!self.focused or self.overlay() or clipboard_ui.prompt(self) != null or self.pane() != p) return;
        const trigger = self.wayland.clipboard_trigger orelse return error.NoClipboardTrigger;
        const owner = try p.requireOwner();
        const bytes = owner.copySelectionAt(allocator, @import("selection.zig").copy_limit, p.selection_serial) catch |failure| switch (failure) {
            error.NoSelection => return,
            else => return self.reportClipboardTransfer(failure),
        };
        defer allocator.free(bytes);
        if (bytes.len == 0) return;
        self.clipboardSuperseded(.primary);
        primary.publish(trigger, bytes) catch |failure| self.reportClipboardTransfer(failure);
    }

    // A mode-5522 paste sends metadata only. The provider is never opened
    // for content until the terminal makes a separate, authorized request.
    fn pasteEvent(self: *App, destination: selection_clipboard.Destination, location: VT.KittyLocation) !bool {
        const mode = destination.paste_event_generation orelse return false;
        const broker = self.broker orelse return error.ClipboardUnavailable;
        try self.checkClipboardTrigger(location, self.wayland.clipboard_trigger orelse return error.NoClipboardTrigger);
        clipboard_ui.syncClipboardFocus(self);
        const offer = switch (self.clipboardSelection(location)) {
            .known => |value| value,
            .oversized => return error.MimeLimit,
            .unknown, .unavailable => return error.ClipboardUnavailable,
        };
        const inventory = switch (self.clipboardInventory(location)) {
            .available => |value| value,
            .unavailable => return error.ClipboardUnavailable,
            .busy => return error.MimeLimit,
        };
        var entropy: [24]u8 = undefined;
        defer std.crypto.secureZero(u8, &entropy);
        try self.init.io.randomSecure(&entropy);
        var password: [32]u8 = undefined;
        defer std.crypto.secureZero(u8, &password);
        const encoded = std.base64.url_safe_no_pad.Encoder.encode(&password, &entropy);
        std.debug.assert(encoded.len == password.len);
        var names: [clipboard_broker.Inventory.max_names][]const u8 = undefined;
        const bytes = try VT.encodeKittyPaste(allocator, location, inventory.names(&names), &password);
        defer allocator.free(bytes);
        defer std.crypto.secureZero(u8, bytes);
        const event = broker.reservePaste(destination.worker, mode, location, &password, self.clipboardNow()) orelse return error.NoClipboardDestination;
        self.wayland.paste_offers.set(location, .{ .digest = event.digest, .offer = offer });
        errdefer {
            broker.cancelPaste(event);
            self.wayland.paste_offers.set(location, null);
        }
        try self.pane().submit(.{ .selection_paste = .{ .bytes = bytes, .event = event } });
        return true;
    }

    /// Read only the primary channel into the actual clicked terminal pane.
    pub fn pastePrimarySelection(self: *App, p: *Pane) void {
        if (win32) return self.reportClipboardTransfer(error.PrimarySelectionUnavailable);
        const primary = if (self.wayland.primary) |*value| value else return self.reportClipboardTransfer(error.PrimarySelectionUnavailable);
        if (self.pane() != p or self.overlay() or clipboard_ui.prompt(self) != null) return;
        const destination = self.clipboardDestination() orelse return self.reportClipboardTransfer(error.NoClipboardDestination);
        if (destination.field) return;
        self.cancelClipboardRead();
        if (self.pasteEvent(destination, .primary) catch |failure| return self.reportClipboardTransfer(failure)) return;
        primary.begin(destination, self.now) catch |failure| self.reportClipboardTransfer(failure);
    }

    fn beginClipboardPaste(self: *App) void {
        if (win32) {
            self.pasteWin32() catch |failure| self.reportClipboardTransfer(failure);
            return;
        }
        const clipboard = if (self.wayland.clipboard) |*value| value else return self.reportClipboardTransfer(error.ClipboardUnavailable);
        self.cancelClipboardRead();
        // Retire composed ink before capturing the committed destination.
        if (self.overlay()) self.localFieldChange();
        const destination = self.clipboardDestination() orelse return self.reportClipboardTransfer(error.NoClipboardDestination);
        if (self.pasteEvent(destination, .clipboard) catch |failure| return self.reportClipboardTransfer(failure)) return;
        clipboard.begin(destination, self.now) catch |failure| self.reportClipboardTransfer(failure);
    }

    fn pasteWin32(self: *App) !void {
        if (self.overlay()) self.localFieldChange();
        const destination = self.clipboardDestination() orelse return error.NoClipboardDestination;
        if (destination.paste_event_generation != null) return error.ClipboardUnavailable;
        try self.startWin32Transfer(.{ .read = selection_clipboard.paste_limit }, .{ .paste = destination });
    }

    fn startWin32Transfer(self: *App, request: @import("wattle_platform").transfer.Request, effect: Win32State.ClipboardEffect) !void {
        if (!self.focused or !try @import("win32_host.zig").clipboardFocused(self.window)) return error.NoClipboardDestination;
        self.cancelClipboardRead();
        if (try self.takeWin32Transfer(false)) |completed| {
            defer completed.transfer.deinit();
            if (completed.effect != null) {
                std.debug.assert(completed.effect.? == .publish and completed.effect.?.publish == null);
                if (completed.transfer.collect()) |_| {} else |failure| self.reportClipboardTransfer(failure);
            }
        }
        if (self.win32_state.clipboard_transfer != null) return error.ClipboardBusy;
        const expires = self.clipboardNow() +| std.time.ns_per_s;
        const transfer = try @import("wattle_platform").transfer.Transfer.start(allocator, self.init.io, try self.window.windowHandle(), request);
        self.win32_state.clipboard_transfer = .{ .transfer = transfer, .effect = effect, .deadline = expires };
    }

    fn takeWin32Transfer(self: *App, input_drained: bool) !?Win32State.PendingTransfer {
        const pending = if (self.win32_state.clipboard_transfer) |*value| value else return null;
        if (pending.effect != null and self.clipboardNow() >= pending.deadline) {
            pending.effect = null;
            pending.transfer.cancel() catch |failure| self.reportClipboardTransfer(failure);
            self.reportClipboardTransfer(error.Timeout);
        }
        if (!try pending.transfer.ready()) return null;
        if (!input_drained) if (pending.effect) |effect| switch (effect) {
            .paste => return null,
            .publish => |cut| if (cut != null) return null,
        };
        const completed = pending.*;
        self.win32_state.clipboard_transfer = null;
        return completed;
    }

    /// Service isolated clipboard completion after ordered native input.
    pub fn clipboardWin32Turn(self: *App, input_drained: bool) !void {
        const completed = (try self.takeWin32Transfer(input_drained)) orelse return;
        defer completed.transfer.deinit();
        const effect = completed.effect orelse return;
        const bytes = completed.transfer.collect() catch |failure| switch (failure) {
            error.InvalidText => return error.InvalidClipboardText,
            else => return failure,
        };
        switch (effect) {
            .paste => |destination| {
                try self.checkWin32Destination(destination);
                if (destination.field) try self.fieldKey(null, null, .{}, bytes) else try self.pane().submit(.{ .selection_paste = .{ .bytes = bytes } });
            },
            .publish => |maybe_cut| if (maybe_cut) |cut| {
                try self.checkWin32Destination(cut.destination);
                try self.fieldInput(.{ .confirmed_cut = .{ .range = cut.range, .bytes = bytes } });
            },
        }
        self.invalidate();
    }

    fn checkWin32Destination(self: *App, destination: selection_clipboard.Destination) !void {
        if (!try @import("win32_host.zig").clipboardFocused(self.window) or
            !std.meta.eql(self.clipboardDestination(), @as(?selection_clipboard.Destination, destination))) return error.NoClipboardDestination;
    }

    fn copyClipboard(self: *App, bytes: []const u8) !void {
        if (win32) {
            if (bytes.len > @import("selection.zig").copy_limit) return error.CopyLimit;
            return self.startWin32Transfer(.{ .publish = bytes }, .{ .publish = null });
        }
        const clipboard = if (self.wayland.clipboard) |*value| value else return error.ClipboardUnavailable;
        self.clipboardSuperseded(.clipboard);
        try clipboard.publish(self.wayland.clipboard_trigger, bytes);
    }

    fn clipboardTurn(self: *App) void {
        if (self.broker != null) {
            self.observeClipboard();
            clipboard_ui.turn(self);
            inline for (.{ &self.wayland.clipboard, &self.wayland.primary }) |slot| {
                if (slot.*) |*channel| self.kittyReadTurn(@TypeOf(channel.*), channel);
            }
            if (self.wayland.clipboard_approval) |approved| {
                if (self.broker.?.deadlineFor(approved.ticket.owner) == null) self.retireClipboardApproval();
            }
        }
        if (self.wayland.clipboard) |*clipboard| self.dropTurn(clipboard) catch |failure| self.reportClipboardTransfer(failure);
        // Distinct leases and pipe interests, singular complete-paste
        // admission. Failure or absence of one channel cannot service
        // the other channel's payload or prevent its outgoing progress.
        inline for (.{ &self.wayland.clipboard, &self.wayland.primary }) |slot| {
            if (slot.*) |*channel| {
                channel.sendTurn(self.now) catch |failure| self.report(failure);
                if (!channel.readingDrop()) {
                    const destination = self.clipboardDestination();
                    const completed = channel.readTurn(destination, self.now) catch |failure| blk: {
                        self.reportClipboardTransfer(failure);
                        break :blk null;
                    };
                    if (completed) |value| {
                        defer value.deinit();
                        if (destination.?.field) {
                            // Complete payload, not a manufactured physical key.
                            self.fieldKey(null, null, .{}, value.bytes()) catch |failure| self.reportClipboardTransfer(failure);
                        } else self.pane().submit(.{ .selection_paste = .{ .bytes = value.bytes() } }) catch |failure| self.reportClipboardTransfer(failure);
                        self.invalidate();
                    }
                }
            }
        }
    }

    /// Route a physical fact through the sole keyboard owner and dispatch its effect.
    pub fn route(self: *App, fact: *const key_input.Fact) !bool {
        if (!win32) if (clipboard_ui.prompt(self)) |prompt| {
            clipboard_ui.admitPrompt(self, prompt);
            self.wayland.clipboard_press = null;
            // Retain the shared physical key/held-release bookkeeping but
            // never turn a modal key into an editor or terminal operation.
            // zig-audit: acknowledge discard
            // reason: The consent modal deliberately consumes all text and key routes.
            _ = try key_input.routeFact(&self.keyboard, fact, null, null, true);
            return false;
        };
        if (fact.transition.action != .release) self.cancelClipboardRead();
        if (fact.transition.action == .press) {
            if (!self.overlay() and self.preedit.len != 0 and
                (fact.transition.named == null or !VT.isModifierKey(fact.transition.named.?))) self.retireFieldPresentation();
            const before = self.settingsFieldOwner();
            self.color_drag = null;
            if (self.settings_scroll_grab != null) {
                self.settings_scroll_grab = null;
                self.consume_left_release = true;
            }
            self.reconcileSettingsField(before);
            Gestures.cancelPaneDrag(self);
        }
        const epoch = self.field_epoch;
        const field_owned = self.overlay();
        const command = if (!fact.compose_consumed and self.rename_editor == null and self.chooser == null) blk: {
            const index = self.bindings.find(fact.shortcut, fact.transition.mods.effective) orelse break :blk null;
            if (self.settings_editor) |e| {
                const selected_action = bindings_module.definitions[index].target;
                if (e.editing != null or !(selected_action == .action and selected_action.action == .open_settings)) break :blk null;
            }
            break :blk index;
        } else null;
        const owner = self.pane().owner;
        const result = try key_input.routeFact(&self.keyboard, fact, owner, if (command) |i| bindings_module.definitions[i].target else null, field_owned);
        switch (result.route) {
            .command => |action| self.dispatch(action) catch |failure| self.report(failure),
            .overlay => self.fieldKey(fact.transition.named, fact.shortcut, fact.transition.mods.effective, result.text) catch |failure| self.report(failure),
            .handled => if (result.text) |bytes| if (!field_owned) if (owner) |t| {
                const status = t.snapshot();
                if (status.failure == null and !status.closed) try t.submit(.{ .input = .{ .committed_text = bytes } });
            },
        }
        // Clipboard actions are one-shot; a repeat cannot publish another
        // selection or keep restarting an in-flight read.
        const clipboard_key = if (fact.shortcut) |shortcut| shortcut == .ascii and fact.transition.mods.effective.control and
            (shortcut.ascii == 'c' or shortcut.ascii == 'x' or shortcut.ascii == 'v') else false;
        return !(clipboard_key and field_owned and result.route == .overlay) and (result.route == .handled or result.route == .overlay) and fact.repeatable and fact.transition.action == .press and epoch == self.field_epoch;
    }

    // Apply the existing checked editor, with effects admitted by the
    // selected clipboard owner. A failed copy cannot cut the field.
    fn editField(self: *App, edit: *widgets.Text, buffer: []u8, len: *usize, input: fields.EditInput) !fields.KeyEdit {
        if (input == .confirmed_cut) return fields.completeCut(edit, buffer, len, input.confirmed_cut);
        const key_input_facts = input.key;
        const result = try fields.keyEdit(edit, buffer, len, key_input_facts.shortcut, key_input_facts.mods);
        switch (result) {
            .copy, .cut => {
                const selected = (try edit.editor.selected(buffer[0..len.*])) orelse return .ignored;
                if (win32 and result == .cut) {
                    self.localFieldChange();
                    const destination = self.clipboardDestination() orelse return error.NoClipboardDestination;
                    if (!destination.field) return error.NoClipboardDestination;
                    self.startWin32Transfer(.{ .publish = buffer[selected.start..selected.end] }, .{ .publish = .{ .destination = destination, .range = selected } }) catch |failure| self.reportClipboardTransfer(failure);
                    return .ignored;
                }
                self.copyClipboard(buffer[selected.start..selected.end]) catch |failure| {
                    self.reportClipboardTransfer(failure);
                    return .ignored;
                };
                if (result == .cut) {
                    try edit.erase(buffer, len, false);
                    return .changed;
                }
                return .ignored;
            },
            .paste => {
                self.beginClipboardPaste();
                return .ignored;
            },
            .ignored => if (key_input_facts.bytes) |text_bytes| {
                try edit.insert(buffer, len, text_bytes);
                return .changed;
            },
            else => {},
        }
        return result;
    }

    /// Use actual local text and the same checked editor for Settings.
    pub fn settingsTextInput(self: *App, edit: *widgets.Text, bytes: []u8, len: *usize, input: fields.EditInput) !bool {
        const result = try self.editField(edit, bytes, len, input);
        if (result != .ignored) self.localFieldChange();
        return result == .changed;
    }

    const SettingsField = union(enum) { none, search, edit: settings.Target };
    fn settingsFieldOwner(self: *const App) SettingsField {
        if (self.chooser != null) return .none;
        const e = self.settings_editor orelse return .none;
        if (e.recording or e.button != null or self.color_drag != null) return .none;
        if (e.editing) |field_target| {
            if ((settings.Row{ .page = e.page, .label = "", .target = field_target }).choice()) return .none;
            return .{ .edit = field_target };
        }
        return if (e.search) .search else .none;
    }
    fn reconcileSettingsField(self: *App, before: SettingsField) void {
        if (!std.meta.eql(before, self.settingsFieldOwner())) self.settingsFieldBoundary();
    }

    /// Deliver a named key or an independently admitted text commit to the active editor.
    pub fn fieldKey(self: *App, named: ?VT.NamedKey, shortcut: ?bindings_module.Key, mods: VT.InputModifier, bytes: ?[]const u8) !void {
        return self.fieldInput(.{ .key = .{ .named = named, .shortcut = shortcut, .mods = mods, .bytes = bytes } });
    }

    fn fieldInput(self: *App, input: fields.EditInput) !void {
        const key_input_facts = input.keyFacts();
        const named = key_input_facts.named;
        const mods = key_input_facts.mods;
        if (self.rename_editor) |*editor| {
            if (named == .escape) return fields.finishRename(self, false);
            if (named == .enter) return fields.finishRename(self, true);
            if (try self.editField(&editor.edit, &editor.bytes, &editor.len, input) != .ignored) self.localFieldChange();
            return;
        }
        if (self.chooser != null) return font_chooser.chooserInput(self, input);
        if (self.settings_editor != null) {
            const before = self.settingsFieldOwner();
            defer self.reconcileSettingsField(before);
            return settings_input.settingsInput(self, input);
        }
        if (self.palette) |*value| {
            if (try picker.paletteNavigate(self, named, mods)) {
                try picker.paletteReconcile(self);
                return;
            }
            const result = try self.editField(&value.edit, &value.query, &value.len, input);
            if (result == .changed) value.reset();
            if (result != .ignored) self.localFieldChange();
            try picker.paletteReconcile(self);
            return;
        }
        const p = self.pane();
        if (p.finder == null) return error.NoFieldOwner;
        if (named == .escape) return fields.toggleFind(self);
        if (named == .enter or named == .keypad_enter or named == .up or named == .down) {
            self.localFieldChange();
            return fields.findRequest(self, p, .{ .serial = 0, .kind = if (named == .up or mods.shift) .previous else .next });
        }
        var candidate = p.finder.?;
        const result = try self.editField(&candidate.edit, &candidate.bytes, &candidate.len, input);
        if (result == .ignored) return;
        // Retire preedit before findRequest clears it. Do not publish a
        // candidate query unless the actual worker admits its serial.
        self.localFieldChange();
        if (result == .changed) {
            try fields.findRequest(self, p, try find.Request.query(0, candidate.bytes[0..candidate.len]));
            candidate.serial = p.selection_serial;
        }
        p.finder = candidate;
    }

    fn fieldHit(self: *App, rect: layout.Rect, edit: *widgets.Text, bytes: []const u8, x: f32, extend: bool) !void {
        defer self.consume_left_release = true;
        // A click on composed ink cancels that occurrence; it cannot
        // reinterpret its display-only offset as a committed source byte.
        if (self.preedit.len != 0) {
            self.localFieldChange();
            return;
        }
        const surface = render.Rect{ .x = 0, .y = 0, .width = @intFromFloat(@round(self.width * self.scale)), .height = @intFromFloat(@round(self.height * self.scale)) };
        const inner = clip(innerField(rect), self.scale).intersect(surface) orelse return;
        const offset = x * self.scale - @as(f32, @floatFromInt(inner.x)) + edit.scroll * self.scale;
        const w = try self.fieldWorkspace();
        const hit = try w.hit(self.ui_painter, bytes, offset);
        try edit.editor.jump(bytes, hit.byte, extend);
        edit.affinity = if (hit.side == .upstream) .upstream else .downstream;
        self.localFieldChange();
    }

    /// Give the active editor first admission of a local pointer press.
    pub fn fieldPointer(self: *App, x: f32, y: f32, button: VT.MouseButton, mods: VT.InputModifier, clicks: u8) !bool {
        if (self.rename_editor) |*editor| {
            if (button == .middle) return true;
            const rect = try fields.renameField(self);
            if (button == .left and rect.contains(x, y)) {
                if (clicks >= 2 and self.preedit.len == 0) {
                    try editor.edit.editor.selectAll(editor.bytes[0..editor.len]);
                    editor.edit.affinity = .downstream;
                    self.localFieldChange();
                    self.consume_left_release = true;
                } else try self.fieldHit(rect, &editor.edit, editor.bytes[0..editor.len], x, mods.shift);
                return true;
            }
            try fields.finishRename(self, true);
            if (y >= self.headerHeight()) {
                if (button == .left) self.consume_left_release = true;
                return true;
            }
        }
        if (self.chooser) |chooser| {
            if (button == .left) {
                self.consume_left_release = true;
                const rect = font_chooser.chooserField(self);
                if (rect.contains(x, y)) {
                    if (chooser.button != null) self.settingsFieldBoundary();
                    chooser.button = null;
                    try self.fieldHit(rect, &chooser.edit, chooser.query[0..chooser.query_len], x, mods.shift);
                } else try font_chooser.chooserClick(self, x, y);
            }
            return true;
        }
        if (self.settings_editor) |*editor| {
            if (button == .left) {
                self.consume_left_release = true;
                const before = self.settingsFieldOwner();
                defer self.reconcileSettingsField(before);
                const rect = settings_input.settingsField(self);
                switch (before) {
                    .edit => if (settings_input.settingsBody(self).contains(x, y) and rect.contains(x, y)) {
                        try self.fieldHit(rect, &editor.edit, editor.buffer[0..editor.len], x, mods.shift);
                        return true;
                    },
                    .search => if (rect.contains(x, y)) {
                        try self.fieldHit(rect, &editor.query_edit, editor.query[0..editor.query_len], x, mods.shift);
                        return true;
                    },
                    .none => {},
                }
                try settings_input.settingsClick(self, x, y, clicks);
            }
            return true;
        }
        if (self.palette) |*value| {
            if (button == .left) {
                self.consume_left_release = true;
                const rect = picker.paletteField(self);
                if (rect.contains(x, y)) try self.fieldHit(rect, &value.edit, value.query[0..value.len], x, mods.shift) else try picker.paletteClick(self, x, y);
            }
            return true;
        }
        if (button != .left or self.capture != null or self.selecting != null or self.scrolling != null or self.drag != .none) return false;
        var places: [layout.pane_limit]layout.Placement = undefined;
        var dividers: [layout.pane_limit - 1]layout.Divider = undefined;
        const visible = self.tab().tree.layout(self.terminalBody(), &places, &dividers);
        for (places[0..visible.panes]) |place| {
            const p = self.tab().panes[place.pane].?;
            if (p.finder == null) continue;
            const bar = gestures.findField(gestures.terminalContent(place.rect, p.snapshot().closed));
            if (!bar.contains(x, y)) continue;
            try workspace.focusPane(self, place.pane);
            const query = fields.findQuery(bar);
            if (query.contains(x, y)) {
                const editor = &p.finder.?;
                try self.fieldHit(query, &editor.edit, editor.bytes[0..editor.len], x, mods.shift);
            }
            self.consume_left_release = true;
            return true;
        }
        return false;
    }

    fn drawField(self: *App, sink: Chrome, rect: layout.Rect, edit: *widgets.Text, bytes: []const u8, placeholder: []const u8, active: bool) !void {
        return self.drawFieldStyled(sink, rect, edit, bytes, placeholder, active, false);
    }

    fn drawFieldStyled(self: *App, sink: Chrome, rect: layout.Rect, edit: *widgets.Text, bytes: []const u8, placeholder: []const u8, active: bool, rounded: bool) !void {
        self.field_used = true;
        const colors = try self.uiPalette();
        const inset: layout.Rect = .{ .x = rect.x + 1, .y = rect.y + 1, .width = @max(0, rect.width - 2), .height = @max(0, rect.height - 2) };
        if (rounded) {
            try sink.rounded(rect, if (active) colors.accent else colors.border, chrome.Geometry.chip_radius);
            try sink.rounded(inset, colors.panel, chrome.Geometry.chip_radius - 1);
        } else {
            try sink.fill(rect, if (active) colors.accent else colors.border);
            try sink.fill(inset, colors.panel);
        }
        const inner = innerField(rect);
        const admitted = clip(inner, self.scale).intersect(sink.canvas.bounds) orelse return;
        const child = try sink.canvas.child(admitted);
        const visible = child.clip orelse return;
        const w = try self.fieldWorkspace();
        const anchor = w.paint(self.ui_painter, child, bytes, edit, if (active and self.focused) &self.preedit else null, placeholder, colors, self.scale, active, self.focused) catch |failure| {
            if (!field_view.isPresentationRefusal(failure)) return failure;
            // Refusal is visible and never silently changes source text.
            try sink.label(@errorName(failure), inner, inner.x, colors.accent, self.scale);
            return;
        };
        const caret: render.Rect = .{ .x = @intFromFloat(@floor(anchor.x)), .y = @intFromFloat(@floor(anchor.y)), .width = @intFromFloat(@ceil(anchor.width)), .height = @intFromFloat(@ceil(anchor.height)) };
        if (active and self.focused and std.meta.eql(visible.intersect(caret), @as(?render.Rect, caret))) {
            if (win32) self.recordWin32Caret(null, anchor, visible) else self.wayland.painted_context = try FieldContext.capture(self.field_epoch, bytes, edit.*, anchor, self.scale, self.width, self.height, self.wayland.context_cause);
        }
    }

    /// Terminal composition is eligible only over its exact live visible cut.
    pub fn terminalImeOwner(self: *App) ?*terminal.Terminal {
        if (!self.focused or !self.workspace.running or self.windowClosed() or self.workspace.tab_count == 0 or
            self.overlay() or clipboard_ui.prompt(self) != null) return null;
        const p = self.pane();
        const owner = p.owner orelse return null;
        const status = owner.snapshot();
        if (status.closed or status.child_exit != null or status.failure != null or status.presentation_failure != null or p.graphics_failure != null) return null;
        if (status.history_pending != 0 or status.history_offset != 0) return null;
        const cut = p.canvas.frame() orelse return null;
        if (cut.history_offset != 0 or cut.surface.width == 0 or cut.surface.height == 0) return null;
        return owner;
    }

    fn recordWin32Caret(self: *App, worker: ?u64, anchor: render.FractionalRect, visible: render.Rect) void {
        const caret: render.Rect = .{
            .x = @intFromFloat(@floor(anchor.x)),
            .y = @intFromFloat(@floor(anchor.y)),
            .width = @intFromFloat(@max(1, @ceil(anchor.width))),
            .height = @intFromFloat(@ceil(anchor.height)),
        };
        if (caret.height == 0 or !std.meta.eql(visible.intersect(caret), @as(?render.Rect, caret))) return;
        self.win32_state.painted_ime = .{ .epoch = self.field_epoch, .worker = worker, .caret = .{ .x = caret.x, .y = caret.y, .width = caret.width, .height = caret.height } };
    }

    fn paintTerminalIme(self: *App, sink: Chrome, p: *Pane, cut: @import("frame_info.zig").Info, status: terminal.Status, bounds: render.Rect) !void {
        const owner = self.terminalImeOwner() orelse return;
        if (p.owner != owner or bounds.width == 0 or bounds.height == 0 or cut.cell_size.width == 0 or cut.cell_size.height == 0) return;
        // Visible cursor geometry belongs to the accepted cut, not its
        // animated cursor effect. A hidden cursor may use copied canonical
        // coordinates only when they identify the same accepted revision.
        const cell: @import("howl_vt_output_commands").Rect = if (cut.cursor) |cursor| cursor.rect else blk: {
            if (status.revision != cut.terminal_revision) return;
            const x: u32 = @as(u32, status.cursor_col) * cut.cell_size.width;
            const y: u32 = @as(u32, status.cursor_row) * cut.cell_size.height;
            if (x >= cut.surface.width or y >= cut.surface.height) return;
            break :blk .{ .x = @intCast(x), .y = @intCast(y), .width = @intCast(cut.cell_size.width), .height = @intCast(cut.cell_size.height) };
        };
        if (cell.x < 0 or cell.y < 0 or @as(u32, @intCast(cell.x)) >= bounds.width or @as(u32, @intCast(cell.y)) >= bounds.height) return;
        const available: render.Rect = .{
            .x = bounds.x + cell.x,
            .y = bounds.y + cell.y,
            .width = bounds.width - @as(u32, @intCast(cell.x)),
            .height = @min(cut.cell_size.height, bounds.height - @as(u32, @intCast(cell.y))),
        };
        const visible = available.intersect(sink.canvas.bounds) orelse return;
        var anchor: render.FractionalRect = .{
            .x = @floatFromInt(visible.x),
            .y = @floatFromInt(visible.y),
            .width = @min(@as(f64, @floatFromInt(visible.width)), @max(1, self.scale)),
            .height = @floatFromInt(visible.height),
        };
        if (self.preedit.len != 0) {
            self.field_used = true;
            const retained = try self.fieldWorkspace();
            const colors = try self.uiPalette();
            var view: widgets.Text = .{};
            const content = retained.content(self.ui_painter, "", view, &self.preedit) catch |failure| {
                if (!field_view.isPresentationRefusal(failure)) return failure;
                // Refusal leaves the canonical grid unchanged; keep a
                // bounded visible diagnostic instead of a hidden commit.
                const child = try sink.canvas.child(visible);
                try child.fill(rgb(colors.panel));
                try self.ui_painter.draw(child, @errorName(failure), rgb(colors.accent), 0, 0);
                if (win32) self.recordWin32Caret(owner.occurrenceIdentity(), anchor, visible) else self.wayland.painted_context = FieldContext.captureTerminal(self.field_epoch, owner.occurrenceIdentity(), anchor, self.scale, self.width, self.height, self.wayland.context_cause);
                return;
            };
            const width = self.ui_painter.logicalPosition(try content.line.width());
            const extent: render.Rect = .{
                .x = visible.x,
                .y = visible.y,
                .width = @min(visible.width, @as(u32, @intFromFloat(@max(1, @ceil(@min(width + @max(1, self.scale), @as(f32, @floatFromInt(visible.width)))))))),
                .height = visible.height,
            };
            const child = try sink.canvas.child(extent);
            try child.fill(rgb(colors.panel));
            anchor = try retained.paint(self.ui_painter, child, "", &view, &self.preedit, "", colors, self.scale, true, true);
        }
        if (win32) self.recordWin32Caret(owner.occurrenceIdentity(), anchor, visible) else self.wayland.painted_context = FieldContext.captureTerminal(self.field_epoch, owner.occurrenceIdentity(), anchor, self.scale, self.width, self.height, self.wayland.context_cause);
    }

    /// Apply an independently admitted composition result to the exact logical field.
    /// Native Windows supplies preedit and committed text, with no surrounding deletion.
    pub fn applyWin32Composition(self: *App, epoch: u64, worker: ?u64, tx: *const api.ImeTransaction) !void {
        if (epoch != self.field_epoch or !self.focused or !self.windowVisible()) return;
        var next = self.preedit;
        if (tx.preedit) |value| {
            const cursor: ?[2]u32 = if (value.cursor) |position| .{ position, position } else null;
            try next.set(value.text.utf8(), cursor);
        } else if (tx.kind != .update) next.clear();
        const commit = if (tx.commit) |*value| value.utf8() else "";
        if (worker) |identity| {
            const owner = self.terminalImeOwner() orelse return;
            if (owner.occurrenceIdentity() != identity) return;
            if (commit.len != 0) try owner.submit(.{ .input = .{ .committed_text = commit } });
        } else {
            if (!self.overlay()) return;
            if (commit.len != 0) {
                // The provider's valid commit replaces its old preedit; the existing
                // editor commit path then preserves the current logical field epoch.
                self.preedit.clear();
                try self.fieldKey(null, null, .{}, commit);
                if (epoch != self.field_epoch) return;
            }
        }
        self.keyboard.beginComposition();
        self.preedit = next;
        self.win32_state.painted_ime = null;
        self.invalidate();
    }

    fn admitProviderEdit(self: *App, held: api.ime.Field, tx: *const api.ime.Transaction, edit: *widgets.Text, bytes: []u8, len: *usize) !?ime.Prepared {
        if (!std.meta.eql(held, tx.field)) return null;
        if (tx.batch.before != 0 or tx.batch.after != 0) {
            const published = if (self.wayland.published_context) |*value| value else return error.NoImeSurroundingText;
            try published.surrounding.guardDeletion(bytes[0..len.*], edit.*, &tx.batch);
        }
        return ime.applyEditor(held, tx, edit, bytes, len);
    }

    fn providerEvent(self: *App, event: *const api.ime.Event) !void {
        switch (event.*) {
            .enter => self.invalidate(),
            .leave => |focus| {
                if (self.wayland.ime_field) |held| if (std.meta.eql(held.field.focus, focus)) {
                    self.wayland.ime_field = null;
                    self.retireFieldPresentation();
                    self.invalidate();
                };
            },
            .transaction => |*tx| {
                const held = self.wayland.ime_field orelse return;
                if (held.epoch != self.field_epoch or !self.focused or !std.meta.eql(held.field, tx.field)) return;
                var next = self.preedit;
                if (held.worker) |worker| {
                    const owner = self.terminalImeOwner() orelse return;
                    if (owner.occurrenceIdentity() != worker) return;
                    const admitted = (try ime.applyTerminal(held.field, tx, &self.keyboard, owner)) orelse return;
                    try next.set(admitted.preedit.bytes, admitted.preedit.cursor);
                    const changed = next.len != self.preedit.len or !std.mem.eql(u8, next.bytes[0..next.len], self.preedit.bytes[0..self.preedit.len]) or !std.meta.eql(next.cursor, self.preedit.cursor);
                    self.preedit = next;
                    if (changed or (admitted.commit != null and admitted.commit.?.len != 0)) {
                        self.display.input.cancelActiveRepeat();
                        self.wayland.context_cause = .input_method;
                        self.wayland.painted_context = null;
                        self.invalidate();
                    }
                    return;
                }
                if (!self.overlay()) return;
                var changed = false;
                if (self.rename_editor) |*editor| {
                    var candidate = editor.*;
                    const admitted = (try self.admitProviderEdit(held.field, tx, &candidate.edit, &candidate.bytes, &candidate.len)) orelse return;
                    try next.set(admitted.preedit.bytes, admitted.preedit.cursor);
                    changed = candidate.len != editor.len or !std.mem.eql(u8, candidate.bytes[0..candidate.len], editor.bytes[0..editor.len]) or !std.meta.eql(candidate.edit.editor, editor.edit.editor) or candidate.edit.affinity != editor.edit.affinity;
                    editor.* = candidate;
                } else if (self.chooser) |chooser| {
                    if (chooser.button != null) return;
                    var edit = chooser.edit;
                    var query = chooser.query;
                    var len = chooser.query_len;
                    const admitted = (try self.admitProviderEdit(held.field, tx, &edit, query[0 .. query.len - 1], &len)) orelse return;
                    try next.set(admitted.preedit.bytes, admitted.preedit.cursor);
                    const query_changed = len != chooser.query_len or !std.mem.eql(u8, query[0..len], chooser.query[0..chooser.query_len]);
                    changed = query_changed or !std.meta.eql(edit.editor, chooser.edit.editor) or edit.affinity != chooser.edit.affinity;
                    chooser.edit = edit;
                    chooser.query = query;
                    chooser.query_len = len;
                    if (query_changed) {
                        chooser.list = .{};
                        chooser.refresh();
                    }
                } else if (self.settings_editor) |*editor| {
                    var candidate = editor.*;
                    switch (self.settingsFieldOwner()) {
                        .none => return,
                        .search => {
                            const admitted = (try self.admitProviderEdit(held.field, tx, &candidate.query_edit, &candidate.query, &candidate.query_len)) orelse return;
                            try next.set(admitted.preedit.bytes, admitted.preedit.cursor);
                            const query_changed = candidate.query_len != editor.query_len or !std.mem.eql(u8, candidate.query[0..candidate.query_len], editor.query[0..editor.query_len]);
                            changed = query_changed or !std.meta.eql(candidate.query_edit.editor, editor.query_edit.editor) or candidate.query_edit.affinity != editor.query_edit.affinity;
                            if (query_changed) {
                                candidate.list = .{};
                                candidate.delete_pending = null;
                            }
                        },
                        .edit => {
                            const admitted = (try self.admitProviderEdit(held.field, tx, &candidate.edit, candidate.buffer[0 .. candidate.buffer.len - 1], &candidate.len)) orelse return;
                            try next.set(admitted.preedit.bytes, admitted.preedit.cursor);
                            changed = candidate.len != editor.len or !std.mem.eql(u8, candidate.buffer[0..candidate.len], editor.buffer[0..editor.len]) or !std.meta.eql(candidate.edit.editor, editor.edit.editor) or candidate.edit.affinity != editor.edit.affinity;
                        },
                    }
                    editor.* = candidate;
                } else if (self.palette) |*value| {
                    var candidate = value.*;
                    const admitted = (try self.admitProviderEdit(held.field, tx, &candidate.edit, &candidate.query, &candidate.len)) orelse return;
                    try next.set(admitted.preedit.bytes, admitted.preedit.cursor);
                    const query_changed = candidate.len != value.len or !std.mem.eql(u8, candidate.query[0..candidate.len], value.query[0..value.len]);
                    changed = query_changed or !std.meta.eql(candidate.edit.editor, value.edit.editor) or candidate.edit.affinity != value.edit.affinity;
                    if (query_changed) candidate.reset();
                    value.* = candidate;
                } else {
                    const p = self.pane();
                    const prior = p.finder.?;
                    var candidate = prior;
                    const admitted = (try self.admitProviderEdit(held.field, tx, &candidate.edit, &candidate.bytes, &candidate.len)) orelse return;
                    try next.set(admitted.preedit.bytes, admitted.preedit.cursor);
                    const query_changed = candidate.len != prior.len or !std.mem.eql(u8, candidate.bytes[0..candidate.len], prior.bytes[0..prior.len]);
                    changed = query_changed or !std.meta.eql(candidate.edit.editor, prior.edit.editor) or candidate.edit.affinity != prior.edit.affinity;
                    if (query_changed) {
                        try fields.findRequest(self, p, try find.Request.query(0, candidate.bytes[0..candidate.len]));
                        candidate.serial = p.selection_serial;
                    }
                    p.finder = candidate;
                }
                const preedit_changed = next.len != self.preedit.len or !std.mem.eql(u8, next.bytes[0..next.len], self.preedit.bytes[0..self.preedit.len]) or !std.meta.eql(next.cursor, self.preedit.cursor);
                self.preedit = next;
                if (changed or preedit_changed) {
                    self.keyboard.beginComposition();
                    self.wayland.context_cause = .input_method;
                    self.wayland.painted_context = null;
                    self.invalidate();
                }
            },
        }
    }

    fn imeTurn(self: *App) !void {
        const focus = self.display.input.imeFocus();
        const worker: ?u64 = if (self.terminalImeOwner()) |owner| owner.occurrenceIdentity() else null;
        const eligible = self.focused and clipboard_ui.prompt(self) == null and (self.overlay() or worker != null);
        if (self.wayland.ime_field) |held| {
            if (focus == null or !std.meta.eql(held.field.focus, focus.?)) {
                self.wayland.ime_field = null;
                self.retireFieldPresentation();
                self.invalidate();
            } else if (held.epoch != self.field_epoch or !eligible or held.worker != worker) {
                if (held.epoch == self.field_epoch) {
                    self.retireFieldPresentation();
                    self.invalidate();
                }
                self.display.disableIme(held.field) catch |failure| switch (failure) {
                    error.ImeTransitionPending => return,
                    else => return failure,
                };
                self.wayland.ime_field = null;
                self.wayland.published_context = null;
            }
        }
        if (focus == null or !eligible or self.display.input.imeTransitionPending() or self.window.dirty) return;
        const context = self.wayland.painted_context orelse {
            // No admitted visual geometry: retire provider authority
            // rather than inventing a candidate anchor.
            if (self.wayland.ime_field) |held| {
                self.retireFieldPresentation();
                self.display.disableIme(held.field) catch |failure| switch (failure) {
                    error.ImeTransitionPending => return,
                    else => return failure,
                };
                self.wayland.ime_field = null;
                self.invalidate();
            }
            return;
        };
        if (context.epoch != self.field_epoch or context.worker != worker) return;
        if (self.wayland.ime_field) |held| {
            if (self.wayland.published_context) |*published| {
                if (std.meta.eql(published.*, context)) return;
                if (published.surrounding.available != context.surrounding.available) {
                    self.retireFieldPresentation();
                    self.invalidate();
                    return;
                }
            }
            if (!try self.display.updateIme(held.field, context.wire())) return;
        } else {
            const field = self.display.enableIme(focus.?, context.wire()) catch |failure| switch (failure) {
                error.ImeTransitionPending => return,
                else => return failure,
            };
            self.wayland.ime_field = .{ .field = field, .epoch = self.field_epoch, .worker = worker };
        }
        self.wayland.published_context = context;
    }

    fn finishModifier(self: *App) !void {
        if (self.wayland.adapter.finishFence()) |fact| {
            self.wayland.sync_covers_modifier = false;
            // zig-audit: acknowledge discard
            // reason: Modifier transitions never arm repeat.
            _ = try self.route(&fact);
        }
    }
    fn pointerHover(self: *App) !void {
        self.hover_divider = null;
        const focus = self.display.input.cursorFocus() orelse return;
        const hover: gestures.Hover = if (self.window_grab or clipboard_ui.prompt(self) != null) .{} else try Gestures.hover(self);
        self.hover_divider = hover.preview;
        const shape: api.cursor.Shape = switch (hover.shape) {
            .default => .default,
            .text => .text,
            .ew_resize => .ew_resize,
            .ns_resize => .ns_resize,
            .move => .move,
        };
        self.display.setCursor(focus, shape) catch |failure| switch (failure) {
            // The SHM cursor is a single immutable arrow.
            error.CursorShapeUnavailable => try self.display.setCursor(focus, .default),
            else => return failure,
        };
    }

    /// Retire every gesture whose native pointer occurrence has ended.
    pub fn pointerLeave(self: *App) !void {
        try Gestures.finishPointer(self);
        Gestures.cancelPaneDrag(self);
        self.wheel.reset();
        self.hover_point = null;
        self.settings_scroll_grab = null;
        self.color_drag = null;
        if (self.chooser) |chooser| chooser.list.hovered = null;
        if (self.settings_editor) |*editor| editor.list.hovered = null;
        if (self.palette) |*value| value.list.hovered = null;
        self.chrome_pressed = .none;
        self.window_grab = false;
        self.consume_left_release = false;
    }

    /// Apply logical pointer motion to the current editor or terminal gesture.
    pub fn pointerMotion(self: *App, x: f32, y: f32, mods: VT.InputModifier) !void {
        self.hover_point = .{ .x = x, .y = y };
        if (self.window_grab or self.chrome_pressed != .none) return;
        if (self.chooser != null) {
            font_chooser.chooserHover(self, x, y);
            return;
        }
        if (self.settings_editor != null) {
            if (self.settings_scroll_grab != null) settings_input.settingsScrollbarMove(self, y) else if (self.color_drag) |channel| {
                self.localFieldChange();
                try settings_input.colorPoint(self, channel, x);
            } else try settings_input.settingsHover(self, x, y);
            return;
        }
        if (self.palette != null) {
            try picker.paletteHover(self, x, y);
            return;
        }
        if (self.rename_editor == null and !try Gestures.moveGesture(self, x, y, mods)) try Gestures.terminalMotion(self, x, y, mods);
    }

    /// Complete the held logical gesture and any settings edit.
    pub fn pointerRelease(self: *App, x: f32, y: f32, button: VT.MouseButton, mods: VT.InputModifier) !void {
        if (button == .left and self.settings_scroll_grab != null) {
            settings_input.settingsScrollbarMove(self, y);
            self.settings_scroll_grab = null;
        }
        if (button == .left and self.color_drag != null) {
            const channel = self.color_drag.?;
            self.color_drag = null;
            self.localFieldChange();
            try settings_input.colorPoint(self, channel, x);
        }
        try Gestures.pointerBodyUp(self, x, y, button, mods);
    }

    /// Route a bounded vertical wheel sample to its current local owner.
    pub fn pointerScroll(self: *App, scroll: pointer.Scroll) !void {
        if (self.rename_editor != null) self.wheel.reset() else if (self.chooser != null) font_chooser.chooserScroll(self, scroll.detents()) else if (self.settings_editor != null) try settings_input.settingsWheel(self, scroll) else if (self.palette != null) try picker.paletteScroll(self, scroll.detents()) else try Gestures.wheelTerminal(self, scroll);
    }

    fn pointerFact(self: *App, event: api.input.Event) !void {
        if (self.clipboardPointer(event)) return;
        if (try self.wayland.axes.observe(event)) |batch| {
            if (batch.samples.len != 0) {
                if (!self.overlay() and self.wayland.ime_field != null) self.retireFieldPresentation() else self.cancelClipboardRead();
            }
            if (batch.reset_before) self.wheel.reset();
            for (batch.samples) |scroll| try self.pointerScroll(scroll);
            if (batch.reset_after) self.wheel.reset();
        }
        const mods = key.modifiers(event.pointer_modifiers);
        switch (event.value) {
            .pointer_enter => |e| {
                self.hover_point = .{ .x = mouse.logical(e.at.x), .y = mouse.logical(e.at.y) };
                self.consume_left_release = false;
            },
            .pointer_leave => try self.pointerLeave(),
            .motion => |e| try self.pointerMotion(mouse.logical(e.at.x), mouse.logical(e.at.y), mods),
            .button => |b| {
                const button = mouse.button(b.code) orelse return;
                const x = mouse.logical(b.at.x);
                const y = mouse.logical(b.at.y);
                if (self.window_grab) {
                    if (!b.pressed and button == .left) self.window_grab = false;
                    return;
                }
                if (b.pressed) {
                    if (!self.overlay() and self.wayland.ime_field != null) self.retireFieldPresentation() else self.cancelClipboardRead();
                    if (try self.fieldPointer(x, y, button, mods, b.clicks)) return;
                    if (try Gestures.continueCapture(self, x, y, button, mods)) return;
                    if (button == .left and self.drag == .none) {
                        const hit = chrome.hit(x, y, self.width, self.height, workspace.headerTabs(self, self.width), .{ .maximized = self.window.toplevel_state.maximized, .fullscreen = self.window.toplevel_state.fullscreen }, self.headerHeight() != 0);
                        if (hit != .normal) {
                            self.window_grab = true;
                            const trigger = event.toplevelTrigger() orelse return error.StaleToplevelTrigger;
                            if (hit == .move) try self.window.requestMove(trigger) else try self.window.requestResize(trigger, switch (hit) {
                                .top_left => .top_left,
                                .top_right => .top_right,
                                .bottom_left => .bottom_left,
                                .bottom_right => .bottom_right,
                                .top => .top,
                                .bottom => .bottom,
                                .left => .left,
                                .right => .right,
                                else => return error.UnexpectedHostAction,
                            });
                            return;
                        }
                        if (self.headerHeight() != 0) {
                            self.chrome_pressed = chrome.buttonAt(x, y, self.width);
                            if (self.chrome_pressed != .none) return;
                        }
                    }
                    if (self.chrome_pressed == .none) try Gestures.pointerBodyDown(self, x, y, button, mods, b.clicks);
                } else {
                    if (self.chrome_pressed != .none) {
                        if (button == .left) {
                            const pressed = self.chrome_pressed;
                            self.chrome_pressed = .none;
                            if (chrome.buttonAt(x, y, self.width) == pressed) switch (pressed) {
                                .minimize => try self.window.minimize(),
                                .maximize => if (!self.window.toplevel_state.fullscreen) try self.window.setMaximized(!self.window.toplevel_state.maximized),
                                .close => self.workspace.running = false,
                                .none => {},
                            };
                        }
                        return;
                    }
                    try self.pointerRelease(x, y, button, mods);
                }
            },
            else => {},
        }
    }

    fn drain(self: *App) !void {
        self.observeClipboard();
        if ((self.wayland.clipboard_displayed != null or self.wayland.clipboard_candidate != null) and !self.clipboardGeometryCurrent()) {
            self.wayland.clipboard_displayed = null;
            self.wayland.clipboard_press = null;
            self.retireClipboardPresentation();
        }
        while (self.display.input.popDeliveryFor(self.window.surface)) |delivery| {
            if (!self.workspace.running) return;
            const event = switch (delivery) {
                .ime => |provider| {
                    if (provider == .transaction) {
                        const batch = &provider.transaction.batch;
                        if (batch.before != 0 or batch.after != 0 or batch.commit.length != 0 or batch.preedit.text.length != 0 or self.preedit.len != 0)
                            self.cancelClipboardRead();
                    }
                    if (self.wayland.adapter.needsFence()) try self.finishModifier();
                    self.providerEvent(&provider) catch |failure| self.report(failure);
                    continue;
                },
                .input => |event| event,
            };
            // Non-owning pointer activity is not a keyboard fence.
            if (self.wayland.adapter.needsFence()) switch (event.value) {
                .key, .keyboard_enter, .keyboard_leave, .keyboard_map, .inherited_release, .button => try self.finishModifier(),
                else => {},
            };
            self.wayland.clipboard_trigger = event.dataTrigger();
            defer self.wayland.clipboard_trigger = null;
            if (self.wayland.clipboard_approval != null and (self.wayland.clipboard_trigger != null or event.value == .keyboard_map or event.value == .pointer_leave))
                self.clipboardSuperseded(self.wayland.clipboard_approval.?.ticket.location);
            // Keep the delivered occurrence for asynchronous terminal output.
            // Window owns the serial and consumes it once per selection.
            if (self.broker) |broker| {
                if (self.wayland.clipboard_trigger) |trigger| {
                    self.wayland.osc52_trigger = trigger;
                    broker.setWriteTicket(trigger.ticket);
                } else if (event.value == .keyboard_map or event.value == .pointer_leave) {
                    self.wayland.osc52_trigger = null;
                    broker.setWriteTicket(0);
                }
            }
            switch (event.value) {
                .keyboard_enter => {
                    self.focused = true;
                    try self.gainKeyboard();
                },
                .keyboard_leave => {
                    try self.loseKeyboard();
                    try self.wayland.adapter.retireOccurrence(&self.keyboard);
                    self.focused = false;
                },
                .keyboard_map => |map| {
                    self.retireFieldPresentation();
                    try self.wayland.adapter.replaceMap(&self.keyboard, map.modifiers);
                },
                .inherited_release => |m| {
                    try self.wayland.adapter.inheritedRelease(m);
                    self.keyboard.observeModifiers(self.wayland.adapter.modifierState());
                },
                .modifiers => |m| {
                    if (try self.wayland.adapter.observe(m)) |fact| {
                        self.wayland.sync_covers_modifier = false;
                        // zig-audit: acknowledge discard
                        // reason: Resolved modifiers are not repeat candidates.
                        _ = try self.route(&fact);
                    } else self.keyboard.observeModifiers(self.wayland.adapter.modifierState());
                },
                .key => |k| if (try self.wayland.adapter.key(&k)) |fact| {
                    if (try self.route(&fact)) {
                        // zig-audit: acknowledge discard
                        // reason: False denotes an explicitly declined/stale repeat ticket.
                        _ = try self.display.armRepeat(event, self.now, 60);
                    }
                },
                else => self.pointerFact(event) catch |failure| self.report(failure),
            }
            self.invalidate();
        }
        if (self.wayland.pending_sync and self.display.sync == null) {
            self.wayland.pending_sync = false;
            if (self.wayland.sync_covers_modifier) try self.finishModifier();
        }
        if (self.wayland.adapter.needsFence() and !self.wayland.pending_sync) {
            try self.display.barrier();
            self.wayland.pending_sync = true;
            self.wayland.sync_covers_modifier = true;
        }
        self.armClipboardConsent();
    }
    fn configure(self: *App, width: f32, height: f32, scale: f32) !void {
        self.width = width;
        self.height = height;
        if (scale == self.scale) return;
        const replacement = try painter(self.renderer, self.fonts, scale);
        self.retireWorkspace();
        if (!win32) self.wayland.painted_context = null;
        self.ui_painter.deinit();
        self.ui_painter = replacement;
        self.scale = scale;
        self.header.deinit();
        for (self.workspace.tabs[0..self.workspace.tab_count]) |t| for (t.?.panes) |maybe| if (maybe) |p| {
            const status = p.snapshot();
            if (p.owner == null or status.failure != null or status.closed) continue;
            workspace.configureFont(self, p, p.font_size, true) catch |failure| self.report(failure);
        };
    }
    // The first bounded retention lane admits only a sole visible pane.
    // Splits retain direct replay, so no optional cache can interfere
    // with another visible pane's canonical texture admission.
    fn retentionPane(self: *App) ?*Pane {
        if (comptime !gpu_window or d3d12_window) return null;
        var places: [layout.pane_limit]layout.Placement = undefined;
        var dividers: [layout.pane_limit - 1]layout.Divider = undefined;
        const result = self.tab().tree.layout(self.terminalBody(), &places, &dividers);
        return if (result.panes == 1 and self.pane().graphics_failure == null) self.pane() else null;
    }

    // Return hidden GPU residency before admission or output resize.
    // The worker and immutable cut remain independently owned.
    /// Retire hidden pane residency and optional targets outside a recording.
    pub fn retainOnly(self: *App, keep: ?*Pane) !void {
        if (comptime gpu_window) {
            var retired = false;
            for (self.workspace.tabs[0..self.workspace.tab_count], 0..) |t, index| for (t.?.panes, 0..) |maybe, slot| if (maybe) |p| {
                if (!workspace.panePotentiallyVisible(self, index, slot)) {
                    if (try p.canvas.releaseResidency()) retired = true;
                } else if (p != keep) try p.canvas.releaseRetention();
            };
            if (comptime backend != .gles and backend != .d3d12) if (retired) try self.renderer.flushUploads();
        }
    }

    /// Prepare the exact visible pane cuts and chrome for the selected surface geometry.
    pub fn prepare(self: *App, width: f32, height: f32, scale: f32) !void {
        try self.configure(width, height, scale);
        var places: [layout.pane_limit]layout.Placement = undefined;
        var dividers: [layout.pane_limit - 1]layout.Divider = undefined;
        const result = self.tab().tree.layout(self.terminalBody(), &places, &dividers);
        for (places[0..result.panes]) |place| {
            const p = self.tab().panes[place.pane].?;
            if (p.owner) |owner| {
                if (comptime gpu_window) {
                    switch (try p.canvas.prepareVisible(owner)) {
                        .waiting => {},
                        .ready => p.graphics_failure = null,
                        .refused => |failure| {
                            if (p.graphics_failure == null or p.graphics_failure.? != @as(workspace.GraphicsFailure, failure)) {
                                self.retirePane(p);
                                std.log.warn("GPU pane admission: {t}", .{failure});
                            }
                            p.graphics_failure = failure;
                        },
                    }
                } else if (p.graphics_failure == null) {
                    p.canvas.update(owner) catch |failure| {
                        p.graphics_failure = failure;
                    };
                    if (p.graphics_failure == null) p.canvas.prepare() catch |failure| {
                        p.graphics_failure = failure;
                    };
                }
            }
            if (self.selecting) |dragging| if (dragging.pane == p and dragging.edge != 0) try Gestures.extendSelection(self, p, dragging.x, dragging.y);
            if (p.owner) |owner| if (owner.takeInputActivity()) p.blink.reset();
            const status = p.snapshot();
            if (place.pane == self.tab().tree.active and status.selection_serial == p.selection_serial and status.selection_failure != null and p.selection_failure_reported != status.selection_serial) {
                p.selection_failure_reported = status.selection_serial;
                self.report(status.selection_failure.?);
            }
            if (p.canvas.frame()) |frame| try Gestures.resizePane(self, p, gestures.terminalContent(place.rect, status.closed), frame, status);
        }
        try self.header.prepare(self);
    }
    /// Paint the shared scene into one admitted CPU render target.
    pub fn paint(self: *App, pixels: render.Target) !void {
        const colors = try self.uiPalette();
        const drawing = try self.renderer.begin(pixels, null);
        // zig-audit: acknowledge catch_unreachable
        // reason: Exact frame borrow ends at successful completion.
        errdefer drawing.abort() catch unreachable;
        try self.paintScene(drawing, colors);
        try drawing.end();
    }
    /// Record chrome and panes into the exact selected renderer frame.
    pub fn paintScene(self: *App, drawing: graphics.Frame, colors: Palette.Palette) !void {
        const root = try drawing.canvas();
        const sink = Chrome{ .app = self, .canvas = root, .painter = self.ui_painter, .scale = self.scale };
        self.cursor_deadline = null;
        if (win32) self.win32_state.painted_ime = null else self.wayland.painted_context = null;
        self.field_used = false;
        var places: [layout.pane_limit]layout.Placement = undefined;
        var dividers: [layout.pane_limit - 1]layout.Divider = undefined;
        const result = self.tab().tree.layout(self.terminalBody(), &places, &dividers);
        // A single full-window panel can supply the frame clear directly.
        const full_panel = result.panes == 1 and self.headerHeight() == 0 and
            std.meta.eql(physical(places[0].rect, self.scale), render.FractionalRect.fromRect(root.bounds));
        try drawing.clear(rgb(if (full_panel) colors.panel else colors.window));
        try self.header.draw(self, sink);
        for (places[0..result.panes]) |place| {
            const p = self.tab().panes[place.pane].?;
            const status = p.snapshot();
            const rect = gestures.terminalContent(place.rect, status.closed);
            if (!full_panel) try sink.fill(place.rect, colors.panel);
            if (p.canvas.frame()) |cut| {
                const placed = pointer.placement(rect, cut.surface, self.scale);
                const focused = self.focused and place.pane == self.tab().tree.active and !self.overlay() and clipboard_ui.prompt(self) == null and !status.closed and p.graphics_failure == null;
                const cfg = self.configuration.value;
                const now = self.now / ms;
                const composing = focused and self.preedit.len != 0;
                const show = p.blink.update(now, cut, focused and !composing, .{ .policy = cfg.cursor_blink, .interval_ms = cfg.cursor_blink_interval_ms, .idle_ms = cfg.cursor_blink_idle_ms });
                const mode: policy.CursorDisplay = if (!focused) .outline else if (show and !composing) .shown else .hidden;
                const visual = p.motion.update(now, cut, focused and show and !composing, .{ .enabled = cfg.cursor_motion, .duration_ms = cfg.cursor_motion_ms, .easing = cfg.cursor_easing, .effect = cfg.cursor_effect }, .{ placed.x, placed.y, placed.width, placed.height });
                if (p.blink.deadline) |d| self.cursor_deadline = @min(self.cursor_deadline orelse d, d);
                if (p.motion.deadline) |d| self.cursor_deadline = @min(self.cursor_deadline orelse d, d);
                const bounds = render.Rect{ .x = @intFromFloat(@round(placed.x * self.scale)), .y = @intFromFloat(@round(placed.y * self.scale)), .width = @intFromFloat(@floor(placed.width * self.scale)), .height = @intFromFloat(@floor(placed.height * self.scale)) };
                if (p.graphics_failure == null and bounds.width != 0 and bounds.height != 0)
                    p.canvas.draw(root, bounds, mode, workspace.cursorStroke(@intFromFloat(@round(@as(f32, @floatFromInt(p.font_size)) * self.scale)), cfg.cursor_outline_pixels), visual) catch |failure| {
                        if (comptime gpu_window) return failure;
                        p.graphics_failure = failure;
                    };
                if (p.graphics_failure == null) if (scrollbar.Bar.fromFrame(placed, cut, self.scale)) |bar| {
                    const dragging = if (self.scrolling) |held| held.pane == p else false;
                    try sink.fill(bar.track, if (dragging or self.isHovered(bar.track)) Palette.hover(colors.idle) else colors.idle);
                    try sink.fill(bar.thumb, if (dragging or self.isHovered(bar.thumb)) Palette.hover(colors.border) else colors.border);
                };
                if (focused and p.graphics_failure == null) try self.paintTerminalIme(sink, p, cut, status, bounds);
            }
            if (p.finder) |*editor| {
                const field = gestures.findField(rect);
                try sink.fill(field, colors.active);
                const active = place.pane == self.tab().tree.active and self.rename_editor == null and self.palette == null and self.settings_editor == null;
                try self.drawField(sink, fields.findQuery(field), &editor.edit, editor.bytes[0..editor.len], "Find — type text", active);
                var buffer: [128]u8 = undefined;
                const info = fields.findInfo(field);
                try sink.label(try fields.findLabel(status.search, editor.serial, &buffer), info, info.x, colors.text, self.scale);
            }
            const failure = if (p.creation_failure) |f| @errorName(f) else if (p.graphics_failure) |f| @errorName(f) else if (status.failure) |f| @errorName(f) else if (status.presentation_failure) |f| @errorName(f) else if (p.font_failure) |f| @errorName(f) else null;
            if (failure != null or status.closed) {
                const banner = layout.Rect{ .x = place.rect.x, .y = place.rect.y, .width = place.rect.width, .height = @min(28, place.rect.height) };
                const failed_exit = if (status.child_exit) |exit| exit != .code or exit.code != 0 else false;
                if (failure != null or failed_exit) try sink.fill(banner, .{ .r = 96, .g = 35, .b = 43, .a = 255 });
                var exit_buf: [96]u8 = undefined;
                const exit_label = if (status.child_exit) |exit| switch (exit) {
                    .code => |code| try std.fmt.bufPrint(&exit_buf, "Exited ({d}) - Ctrl+Shift+R to restart", .{code}),
                    .signal => |signal| try std.fmt.bufPrint(&exit_buf, "Terminated (signal {d}) - Ctrl+Shift+R to restart", .{signal}),
                } else "PTY closed - awaiting child exit";
                try sink.label(failure orelse exit_label, banner, banner.x + 8, colors.text, self.scale);
            }
            if (result.panes > 1 and place.pane == self.tab().tree.active) try root.roundedRect(physical(place.rect, self.scale), .{ .radius = 0, .stroke = @as(f64, self.scale), .color = rgb(colors.border) });
        }
        for (dividers[0..result.dividers]) |divider| {
            const active = self.drag == .divider and self.drag.divider.contains(divider.node);
            try sink.dividerStroke(divider, if (active) 2 else 1, if (active) colors.accent else colors.border);
        }
        if (self.hover_divider) |held| {
            for (held.dividers[0..held.count]) |divider| try sink.dividerStroke(divider, 2, colors.accent);
        }
        if (workspace.toastState(self, self.now / ms)) |view| {
            const width = try self.ui_painter.width(view.text()) / self.scale;
            if (toast.geometry(self.width, self.height, self.headerHeight(), width, self.configuration.value.status_toast_position)) |rect| {
                try sink.rounded(rect, colors.border, chrome.Geometry.chip_radius);
                const inner = layout.Rect{ .x = rect.x + 1, .y = rect.y + 1, .width = @max(0, rect.width - 2), .height = @max(0, rect.height - 2) };
                try sink.rounded(inner, colors.title, chrome.Geometry.chip_radius - 1);
                try sink.label(view.text(), inner, inner.x + 12, colors.text, self.scale);
            }
        }
        if (self.rename_editor) |*editor|
            try self.drawField(sink, try fields.renameField(self), &editor.edit, editor.bytes[0..editor.len], "Automatic title", true);
        if (self.palette != null) try picker.drawPalette(self, sink);
        if (self.chooser != null) {
            var chooser_sink = sink;
            try font_chooser.drawChooser(self, &chooser_sink);
        } else if (self.settings_editor != null) {
            var settings_sink = sink;
            try settings_paint.drawSettings(self, &settings_sink);
        }
        if (!self.field_used) self.retireWorkspace();
        if (!win32) {
            var consent_sink = sink;
            self.wayland.clipboard_painted = try clipboard_ui.draw(self, &consent_sink);
        }
    }
    /// Refuse the complete unsubmitted visible scene while preserving workers.
    pub fn refuseVisibleCuts(self: *App, failure: workspace.GraphicsFailure) !void {
        std.log.warn("GPU scene admission: {t}", .{failure});
        for (self.tab().panes, 0..) |maybe, slot| if (maybe) |p| {
            if (workspace.panePotentiallyVisible(self, self.workspace.active, slot) and p.canvas.frame() != null) {
                self.retirePane(p);
                try p.canvas.refuseCut();
                p.graphics_failure = failure;
            }
        };
    }

    /// Give visible terminal workers publication credit after presentation.
    pub fn presented(self: *App) void {
        if (!win32) {
            if (self.wayland.clipboard_painted) |consent| {
                if (!std.meta.eql(self.wayland.clipboard_displayed, @as(?clipboard_ui.Consent, consent))) {
                    self.wayland.clipboard_displayed = null;
                    self.wayland.clipboard_press = null;
                    self.wayland.clipboard_candidate = consent;
                    self.wayland.clipboard_configures = self.window.configures;
                    self.wayland.clipboard_scale = self.window.scale;
                }
            } else {
                self.wayland.clipboard_displayed = null;
                self.wayland.clipboard_press = null;
                self.wayland.clipboard_candidate = null;
            }
        }
        for (self.tab().panes, 0..) |maybe, i| if (maybe) |p| {
            // A GPU admission banner earns normal credit for subsequent
            // canonical changes. The worker only publishes pending output.
            if (workspace.panePotentiallyVisible(self, self.workspace.active, i) and (gpu_window or p.graphics_failure == null)) if (p.owner) |owner| owner.requestFrame();
        };
    }
    fn publishOsc52(self: *App, owner: *terminal.Terminal, sets: terminal.ClipboardSets) void {
        const trigger = self.wayland.osc52_trigger orelse return;
        const broker = self.broker orelse return;
        if (broker.writeTicket(owner.occurrenceIdentity()) != trigger.ticket) return;
        inline for (.{ sets.clipboard, sets.primary }, .{ &self.wayland.clipboard, &self.wayland.primary }) |pending, channel| {
            if (pending) |set| {
                if (set.ticket == trigger.ticket) {
                    if (channel.*) |*selection| selection.publishOsc52(trigger, set.bytes) catch |failure| self.report(failure);
                }
            }
        }
    }

    /// Deliver queued worker consequences before a retiring pane loses its owner.
    pub fn consequences(self: *App) !void {
        if (!win32) try self.display.serviceActivation();
        var attention = false;
        for (self.workspace.tabs[0..self.workspace.tab_count]) |t| for (t.?.panes) |p| if (p) |value| if (value.owner) |owner| {
            const sets = owner.takeClipboardSets();
            defer sets.deinit();
            if (!win32 and (sets.clipboard != null or sets.primary != null)) self.publishOsc52(owner, sets);
            if (owner.takeAttention()) attention = true;
        };
        if (!win32 and attention and !self.focused) {
            // zig-audit: acknowledge discard
            // reason: Window owns the exact pending/coalesced token receipt; no caller serial or focus grant.
            _ = self.display.requestAttention(self.window.surface) catch |failure| {
                self.report(failure);
                return;
            };
        }
    }
    /// Combine the host deadline with eligible app-owned paint and gesture clocks.
    pub fn deadline(self: *const App, earliest: u64, paint_clock_eligible: bool) u64 {
        var due = earliest;
        if (win32) if (self.win32_state.clipboard_transfer) |pending| {
            if (pending.effect != null) due = @min(due, pending.deadline);
        };
        if (paint_clock_eligible) {
            if (self.cursor_deadline) |d| due = @min(due, d * ms);
            if (self.notice_len != 0) due = @min(due, self.notice_until * ms);
            if (self.toast_done_until != 0) due = @min(due, self.toast_done_until * ms);
            if (self.toast_animated) due = @min(due, (self.now / ms / toast.frame_ms + 1) * toast.frame_ms * ms);
        }
        if (self.selecting) |dragging| if (dragging.edge != 0) {
            due = @min(due, self.selection_tick + 50 * ms);
        };
        return due;
    }
    /// Retire editors, panes and painter before the host releases their borrowed resources.
    pub fn deinit(self: *App) void {
        self.setClipboardFocus(null);
        if (win32) if (self.win32_state.clipboard_transfer) |pending| {
            pending.transfer.deinit();
            self.win32_state.clipboard_transfer = null;
        };
        if (!win32) {
            if (self.wayland.clipboard) |*clipboard| clipboard.close() catch |failure| std.log.err("retire clipboard: {s}", .{@errorName(failure)});
            self.wayland.clipboard = null;
            if (self.wayland.primary) |*primary| primary.close() catch |failure| std.log.err("retire primary selection: {s}", .{@errorName(failure)});
            self.wayland.primary = null;
        }
        if (self.chooser != null) font_chooser.releaseChooser(self);
        settings_input.discardSettings(self);
        for (self.workspace.tabs[0..self.workspace.tab_count]) |value| workspace.destroyTab(self, value.?);
        self.header.deinit();
        self.retireWorkspace();
        self.ui_painter.deinit();
        if (comptime gpu_window) for (&self.icon_textures) |*sizes| for (sizes) |texture| {
            if (texture) |value| {
                // zig-audit: acknowledge catch_unreachable
                // reason: Each cache slot owns exactly one live texture identity.
                self.renderer.destroyTexture(value) catch unreachable;
            }
        };
    }
};

/// Open the selected CPU renderer with the common host texture budget.
pub fn openCpuRenderer() !*Renderer {
    return Renderer.init(allocator, .{ .backend = .cpu, .limits = .{ .max_textures = 64 * 260 + 256, .max_texture_bytes = 64 * 1024 * 1024, .max_total_texture_bytes = 256 * 1024 * 1024 } });
}

// Each surface owns its own export pool and borrows the process renderer.
const Presentation = struct {
    renderer: *Renderer,
    frames: FramePool = if (gpu_window) .{} else {},

    fn extent(surface: *W.Surface) !render.Extent {
        const dimensions = (try surface.dmabufLayout()).extent;
        if (dimensions.width > 4096 or dimensions.height > 4096) return error.InvalidExtent;
        return .{ .width = dimensions.width, .height = dimensions.height };
    }

    fn openRenderer(surface: *W.Surface, host: *WaylandHost) !*Renderer {
        if (comptime !gpu_window) return openCpuRenderer();
        if (comptime backend == .gles) {
            const read = host.init.environ_map.get("HOWL_GLES_READ") orelse return error.GlesReadRequired;
            const destination_read = std.meta.stringToEnum(graphics.DestinationRead, read) orelse return error.InvalidGlesRead;
            const opened = linux.openat(linux.AT.FDCWD, host.render_node.?, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
            if (linux.errno(opened) != .SUCCESS) return error.RenderNodeUnavailable;
            const fd: i32 = @intCast(opened);
            defer wake.close(fd);
            return Renderer.init(allocator, .{
                .device = .{ .render_fd = fd, .destination_read = destination_read },
                .max_extent = .{ .width = 4096, .height = 4096 },
                .max_targets = (FramePool.capacity + 1) * window_limit,
                .max_target_bytes = 192 * 1024 * 1024,
                .limits = .{ .max_textures = 512, .max_texture_bytes = VT.maximum_image_bytes, .max_total_texture_bytes = 64 * 1024 * 1024 },
                .max_commands = 65536,
                .max_coordinates = 2 * 1024 * 1024,
            });
        }
        const size = try extent(surface);
        const device = try surface.display.dmabufNode();
        const RendererOptions = @typeInfo(@TypeOf(Renderer.init)).@"fn".param_types[1].?;
        var renderer_options: RendererOptions = .{
            .extent = size,
            // One internal target and at most one retained pane per window.
            .max_targets = 1 + window_limit,
            .sample_targets = true,
            .max_textures = 512 - (1 + window_limit),
            // Canonical images are bounded at 16 MiB; the admitted terminal
            // and UI atlases are smaller. Keep the aggregate device budget.
            .max_texture_bytes = VT.maximum_image_bytes,
            .max_commands = 65536,
            .mapping_coordinates = 2 * 1024 * 1024,
            .max_allocation_bytes = 256 * 1024 * 1024,
            .cold_upload_bytes = 4 * 1024 * 1024,
            .overlap_upload_bytes = canvas.background_upload_bytes,
            .rounded_geometry = true,
            .composite = true,
            .compute_tiles = true,
            .dmabuf = .{ .render_major = device.major, .render_minor = device.minor, .max_images = FramePool.capacity * window_limit },
        };
        if (FramePool.direct) {
            renderer_options.extent = .{ .width = 1, .height = 1 };
            renderer_options.reserve_tile_extent = .{ .width = 4096, .height = 4096 };
        }
        return Renderer.init(allocator, renderer_options);
    }

    // A deterministic scene refusal may occur during recording or the
    // final tile/coordinate admission. This scope owns the abort before
    // the caller releases any referenced resources.
    fn recordScene(self: *Presentation, app: *App, index: usize, staged: bool) !graphics.ExportWrite {
        const drawing = try self.frames.begin(index, self.renderer, staged);
        {
            // zig-audit: acknowledge catch_unreachable
            // reason: Exact recording lease until completion.
            errdefer drawing.abort() catch unreachable;
            try app.paintScene(drawing, try app.uiPalette());
            if (FramePool.direct) return try self.frames.submit(index, app.window, self.renderer, drawing);
            try drawing.end();
        }
        return self.frames.submit(index, app.window, self.renderer, {});
    }

    const Slot = if (gpu_window) usize else void;
    const Admission = union(enum) { idle, blocked, ready: Slot };

    fn canPaint(surface: *const W.Surface) bool {
        if (comptime gpu_window) return !surface.closed and surface.logical != null and surface.callback == null;
        return surface.canDraw();
    }

    fn acquire(self: *Presentation, app: *App, host: *WaylandHost) !Admission {
        const paint = canPaint(app.window) and app.window.dirty;
        if (comptime !gpu_window) return if (paint) .{ .ready = {} } else .idle;

        const size = try extent(app.window);
        const acquired = self.frames.acquire(app.window, self.renderer, size, paint) catch |failure| retry: {
            // Export allocation hit the shared budget before import.
            // Recheck the pool once, outside any recording lease.
            if (failure != error.MemoryBudget or !try host.evictOptional()) return failure;
            break :retry try self.frames.acquire(app.window, self.renderer, size, paint);
        };
        if (!paint) return .idle;
        const slot = acquired orelse return .blocked;
        if (!FramePool.direct and !std.meta.eql(self.renderer.extent(), size)) {
            try app.retainOnly(null);
            try self.renderer.resizeWithExecution(size);
        } else {
            try app.retainOnly(app.retentionPane());
        }
        return .{ .ready = slot };
    }

    fn paintCpu(app: *App, frame: W.Frame) !void {
        try app.paint(try target(std.mem.sliceAsBytes(frame.pixels), frame.layout.extent.width, frame.layout.extent.height, frame.layout.stride));
    }

    fn draw(self: *Presentation, app: *App, frame_slot: Slot) !void {
        if (comptime !gpu_window) {
            if (try app.window.draw(app, paintCpu) == .presented) app.presented();
            return;
        }
        const retained_pane = app.retentionPane();
        try app.retainOnly(retained_pane);
        if (retained_pane) |pane| try pane.canvas.prepareRetention(self.frames.sizeOf(frame_slot), if (backend == .gles) try self.frames.modifierOf(frame_slot, self.renderer) else {});
        const staged = if (retained_pane) |pane| pane.canvas.stagesBackground() else false;
        const write = self.recordScene(app, frame_slot, staged) catch |failure| switch (failure) {
            error.CommandBudget, error.MappingBudget => retry: {
                // All scene commands are refused together. Do not guess
                // which pane alone exceeded the shared capacity. Retire
                // exact cuts (and their hit/IME authority), not workers.
                try app.refuseVisibleCuts(if (failure == error.CommandBudget) error.CommandBudget else error.MappingBudget);
                // A single bounded diagnostic attempt uses the same UI
                // and banner policy. No partial scene or silent fallback.
                break :retry try self.recordScene(app, frame_slot, false);
            },
            else => return failure,
        };
        try self.frames.present(frame_slot, app.window, self.renderer, write);
        errdefer self.renderer.finishExport(write) catch |failure| std.debug.panic("producer retirement: {t}", .{failure});
        app.presented();
        // Publication gives the independent terminal worker its next credit.
        // The shared renderer must retire this exact write before reuse.
        try self.renderer.finishExport(write);
    }
};

// One independently closable Wayland connection owns each window's input,
// selection transfers and release receipts. Only the event loop uses the GPU.
const Window = struct {
    configuration: config.Config,
    selection: cli.Selection,
    fonts: fonts_module.Fonts,
    display: *W.Display,
    surface: ?*W.Surface = null,
    fd: std.posix.fd_t,
    broker: clipboard_broker.Broker,
    startup_deadline: u64,
    presentation: Presentation = undefined,
    app: App = undefined,
    live: bool = false,
    observe_exit: bool = true,
    blocked: bool = false,
    scheduled: bool = true,

    fn destroy(self: *Window) void {
        if (self.live) self.app.deinit();
        self.broker.deinit();
        if (self.surface) |surface| {
            if (gpu_window) {
                if (self.live) {
                    self.presentation.frames.deinit(surface, self.app.renderer) catch |failure| std.debug.panic("frame pool retirement: {t}", .{failure});
                } else {
                    if (self.display.conn.failure() != null)
                        self.display.terminateDmaBuf() catch |failure| std.log.err("retire DMA-BUF connection: {t}", .{failure});
                    surface.retireDmaBuf() catch |failure| std.log.err("retire empty DMA-BUF role: {t}", .{failure});
                }
            }
            surface.destroy() catch |failure| std.log.err("retire surface: {t}", .{failure});
        }
        self.display.destroy() catch |failure| std.log.err("retire display: {t}", .{failure});
        wake.close(self.fd);
        self.fonts.deinit();
        self.configuration.deinit();
        allocator.destroy(self);
    }

    fn start(self: *Window, host: *WaylandHost) !void {
        if (try api.wait.nowNs() >= self.startup_deadline) return error.DisplayTimeout;
        const display = self.display;
        if (!display.ready()) return;
        if (self.surface == null) {
            const create = if (gpu_window) W.Surface.createDmaBuf else W.Surface.create;
            self.surface = try create(display, .{ .width = 1000, .height = 650 }, .{ .toplevel = .{ .title = "Howl", .app_id = "io.github.laurenceguws.howl" } });
        }
        const surface = self.surface.?;
        if (surface.closed or (gpu_window and surface.logical == null)) return;
        if (host.renderer == null) host.renderer = try Presentation.openRenderer(surface, host);
        const renderer = host.renderer.?;
        self.presentation = .{ .renderer = renderer };
        const app = &self.app;
        app.* = try App.create(host.init, &self.configuration, &self.fonts, display, surface, renderer, self.fd, 1);
        errdefer app.deinit();
        app.wayland.clipboard = selection_clipboard.Clipboard.open(display) catch |failure| switch (failure) {
            error.ClipboardUnavailable, error.SeatRequired => null,
            else => return failure,
        };
        app.wayland.primary = selection_clipboard.Primary.open(display) catch |failure| switch (failure) {
            error.PrimarySelectionUnavailable, error.SeatRequired => null,
            else => return failure,
        };
        self.broker.paste_events = app.wayland.clipboard != null;
        if (app.wayland.clipboard != null or app.wayland.primary != null) app.broker = &self.broker;
        app.now = try api.wait.nowNs();
        try workspace.createTab(app, self.selection.profile, null, self.selection.origin);
        self.live = true;
    }

    fn turn(self: *Window, host: *WaylandHost) !void {
        self.scheduled = false;
        if (self.surface) |surface| if (surface.closed) return;
        if (!self.live) {
            try self.start(host);
            if (!self.live) return;
        }
        const app = &self.app;
        const surface = app.window;
        app.now = try api.wait.nowNs();
        if (!self.display.input.hasFor(surface.surface) and !app.wayland.adapter.needsFence()) {
            if (try self.display.advanceRepeat(app.now, repeatAllowed)) surface.invalidate();
        }
        try app.drain();
        if (!app.workspace.running or surface.closed) return;
        if (app.visibility_retry_pending) workspace.syncVisible(app);
        try app.consequences();
        if (self.observe_exit) {
            try workspace.reapExited(app);
            if (!app.workspace.running) return;
            self.observe_exit = false;
        }
        app.now = try api.wait.nowNs();
        app.clipboardTurn();
        try Gestures.selectionTick(app);
        const admission = try self.presentation.acquire(app, host);
        self.blocked = admission == .blocked;
        if (admission == .ready) {
            const logical = surface.logical.?;
            try app.prepare(@floatFromInt(logical.width), @floatFromInt(logical.height), @as(f32, @floatFromInt(surface.scale)) / 120);
        }
        if (surface.dirty) app.pointerHover() catch |failure| app.report(failure);
        if (admission == .ready) try self.presentation.draw(app, admission.ready);
        try app.imeTurn();
    }
};

const selection_fds = selection_clipboard.interest_count;
const PollSet = [2 + 2 * selection_fds + release_poll_capacity]linux.pollfd;

const Pending = struct {
    interest: ?api.client.Owner.Interest = null,
    deadline: u64 = std.math.maxInt(u64),

    fn prepare(self: *Pending, window: *Window, fds: *PollSet) !void {
        const display = window.display;
        if (try display.conn.dispatchPending() != 0) window.scheduled = true;
        switch (try display.flushSome()) {
            .idle, .transferred, .blocked, .interrupted => {},
        }
        self.deadline = window.startup_deadline;
        if (window.live) {
            const app = &window.app;
            var due = display.repeatDeadline() orelse std.math.maxInt(u64);
            if (display.activationDeadline()) |deadline| due = @min(due, deadline);
            // A dirty surface already requests its next available draw.
            // Do not spin on an expired paint clock behind a frame callback.
            self.deadline = app.deadline(due, !app.window.dirty or (Presentation.canPaint(app.window) and !window.blocked));
            fds[1] = .{ .fd = window.fd, .events = linux.POLL.IN, .revents = 0 };
            if (app.wayland.clipboard) |*channel| try channel.interests(fds[2..][0..selection_fds], &self.deadline);
            if (app.wayland.primary) |*channel| try channel.interests(fds[2 + selection_fds ..][0..selection_fds], &self.deadline);
            if (gpu_window and !app.window.closed and try window.presentation.frames.interests(app.window, try Presentation.extent(app.window), window.blocked, fds[2 + 2 * selection_fds ..])) window.scheduled = true;
        }
        if (window.scheduled) return;
        self.interest = try display.interest();
        fds[0] = self.interest.?.poll;
    }

    fn cancel(self: *Pending, display: *W.Display) void {
        if (self.interest) |interest| display.cancel(interest) catch |failure| std.log.err("retire interest: {t}", .{failure});
        self.interest = null;
    }

    fn deliver(self: *Pending, window: *Window, fds: *const PollSet, now: u64) !void {
        if (fds[0].revents != 0) {
            var interest = self.interest.?;
            self.interest = null;
            interest.poll = fds[0];
            try window.display.advance(interest);
        } else if (self.interest != null) self.cancel(window.display);
        if (fds[1].revents != 0 and try wake.drain(window.fd) != 0) window.observe_exit = true;
        const expired = now >= self.deadline;
        if (expired) window.scheduled = true;
        for (fds) |item| if (item.revents != 0) {
            window.scheduled = true;
            break;
        };
        if (window.live and (expired or window.observe_exit)) window.app.window.invalidate();
    }
};

const WaylandHost = struct {
    init: std.process.Init,
    domain: api.Domain = api.Domain.init(window_limit),
    render_node: ?[:0]const u8 = null,
    renderer: ?*Renderer = null,
    windows: [window_limit]?*Window = @splat(null),
    count: usize = 0,

    fn deinit(self: *WaylandHost) void {
        for (self.windows) |entry| if (entry) |window| window.destroy();
        if (self.renderer) |renderer| {
            if (gpu_window) renderer.deinit() catch |failure| std.debug.panic("renderer retirement: {t}", .{failure}) else renderer.deinit();
        }
        self.domain.deinit() catch |failure| std.debug.panic("display domain retirement: {t}", .{failure});
    }

    fn open(self: *WaylandHost, request: cli.Launch) !void {
        const slot = for (&self.windows) |*entry| {
            if (entry.* == null) break entry;
        } else return error.WindowLimit;
        const init = self.init;
        var configuration = try config.Config.load(allocator, init.io, init.environ_map);
        errdefer configuration.deinit();
        const selection = try cli.select(init.arena.allocator(), init.io, init.environ_map, &configuration, request);
        if (gpu_window and self.render_node == null) {
            self.render_node = try FramePool.renderNode(init.io, init.arena.allocator(), init.environ_map.get("HOWL_RENDER_NODE"));
        }
        var fonts = try fonts_module.Fonts.discover(allocator, init.environ_map, configuration.value.font.paths());
        errdefer fonts.deinit();
        const fd = try wake.open();
        errdefer wake.close(fd);
        const window = try allocator.create(Window);
        errdefer allocator.destroy(window);
        const deadline = try api.wait.nowNs() + 5 * std.time.ns_per_s;
        const display = try W.Display.open(allocator, &self.domain, init.environ_map, .{ .surfaces = 1, .buffers_per_surface = if (gpu_window) FramePool.capacity else 2, .dmabuf = if (gpu_window) .{ .render_node = self.render_node.?, .max_import_bytes = 128 * 1024 * 1024, .bridge = .timeline } else null, .max_side = 8192, .max_buffer_bytes = 128 * 1024 * 1024, .mapped_bytes = 256 * 1024 * 1024, .seat_name = init.environ_map.get("HOWL_SEAT") orelse "seat0", .extended_keyboard = true, .compose_locale = "C.UTF-8", .cursor_mode = .prefer_shape, .ime = true, .clipboard = true, .primary_selection = true, .activation = true });
        window.* = .{ .configuration = configuration, .selection = selection, .fonts = fonts, .display = display, .fd = fd, .broker = clipboard_broker.Broker.initFocusedWrites(init.io), .startup_deadline = deadline };
        slot.* = window;
        self.count += 1;
    }

    // All windows share one device budget. No frame is recording here.
    fn evictOptional(self: *WaylandHost) !bool {
        var evicted = false;
        for (self.windows) |entry| {
            const window = entry orelse continue;
            if (!window.live) continue;
            const space = &window.app.workspace;
            for (space.tabs[0..space.tab_count]) |tab| for (tab.?.panes) |pane| if (pane) |p| {
                if (try p.canvas.evictOptional()) evicted = true;
            };
        }
        if (comptime backend != .gles) if (evicted) try self.renderer.?.flushUploads();
        return evicted;
    }

    fn close(self: *WaylandHost, entry: *?*Window) void {
        entry.*.?.destroy();
        entry.* = null;
        self.count -= 1;
    }

    fn wait(self: *WaylandHost) !void {
        var pending: [window_limit]Pending = @splat(.{});
        defer for (self.windows, &pending) |entry, *p| {
            if (entry) |window| p.cancel(window.display);
        };
        var sets: [window_limit]PollSet = @splat(@splat(.{ .fd = -1, .events = 0, .revents = 0 }));
        var due: u64 = std.math.maxInt(u64);
        for (&self.windows, &pending, &sets) |*entry, *p, *fds| {
            const window = entry.* orelse continue;
            p.prepare(window, fds) catch |failure| {
                if (self.count == 1) return failure;
                std.log.err("window prepare: {t}", .{failure});
                self.close(entry);
                return;
            };
            due = if (window.scheduled) 0 else @min(due, p.deadline);
        }
        const all = std.mem.asBytes(&sets);
        const fds = std.mem.bytesAsSlice(linux.pollfd, all);
        var result = try api.wait.until(fds, due);
        if (result == .timeout) result = try api.wait.readyNow(fds);
        const now = try api.wait.nowNs();
        for (&self.windows, &pending, &sets) |*entry, *p, *group| {
            if (entry.*) |window| p.deliver(window, group, now) catch |failure| {
                if (self.count == 1) return failure;
                std.log.err("window deliver: {t}", .{failure});
                self.close(entry);
            };
        }
    }

    fn serve(self: *WaylandHost) !void {
        while (self.count != 0) {
            for (&self.windows) |*entry| {
                const window = entry.* orelse continue;
                if (!window.scheduled) continue;
                window.turn(self) catch |failure| {
                    if (self.count == 1) return failure;
                    std.log.err("window turn: {t}", .{failure});
                    self.close(entry);
                    continue;
                };
                if (window.live) {
                    while (window.app.new_windows != 0) {
                        window.app.new_windows -= 1;
                        self.open(.{}) catch |failure| {
                            window.app.new_windows = 0;
                            window.app.report(failure);
                        };
                    }
                }
                if ((window.surface != null and window.surface.?.closed) or (window.live and !window.app.workspace.running)) {
                    self.close(entry);
                }
            }
            if (self.count != 0) try self.wait();
        }
    }
};

fn repeatAllowed(k: api.input.Key) bool {
    return k.pressed and !k.compose_consumed;
}

/// Selected Local executable entrypoint. The default launch needs no grammar scratch.
pub fn main(initial: std.process.Init) !u8 {
    if (@import("builtin").os.tag == .windows) return dispatchArguments(initial);
    const args = initial.minimal.args.vector;
    if (args.len == 1) return run(initial, .{});
    return dispatchArguments(initial);
}

noinline fn dispatchArguments(init: std.process.Init) !u8 {
    var argv: [cli.argument_capacity][]const u8 = undefined;
    const count = if (@import("builtin").os.tag == .windows) count: {
        const args = try init.minimal.args.toSlice(init.arena.allocator());
        const transfer = @import("wattle_platform").transfer;
        if (args.len == 4 and std.mem.eql(u8, args[1], transfer.argument)) return transfer.serve(args[2], args[3]);
        if (args.len == 1) return run(init, .{});
        if (args.len == 0 or args.len - 1 > cli.argument_capacity) return cli.writeError(init, "too many arguments");
        for (args[1..], 0..) |arg, index| argv[index] = arg;
        break :count args.len - 1;
    } else count: {
        const args = init.minimal.args.vector;
        if (args.len == 0 or args.len - 1 > cli.argument_capacity) return cli.writeError(init, "too many arguments");
        for (args[1..], 0..) |arg, index| argv[index] = std.mem.span(arg);
        break :count args.len - 1;
    };
    return switch (try cli.dispatch(init, argv[0..count])) {
        .exit => |code| code,
        .launch => |request| run(init, request),
    };
}

fn run(initial: std.process.Init, request: cli.Launch) !u8 {
    var init = initial;
    const inherited = if (win32) init.minimal.environ else try workspace.profileEnvironment(allocator, init.environ_map, &.{});
    defer if (!win32) inherited.block.deinit(allocator);
    var threaded = std.Io.Threaded.init(allocator, .{ .environ = inherited });
    defer threaded.deinit();
    init.minimal.environ = inherited;
    init.io = threaded.io();
    if (win32) return @import("win32_host.zig").serve(init, request);
    var host: WaylandHost = .{ .init = init };
    defer host.deinit();
    host.open(request) catch |failure| return cli.writeError(init, @errorName(failure));
    try host.serve();
    return 0;
}

test {
    if (win32) return error.SkipZigTest;
    std.testing.refAllDecls(cli);
    std.testing.refAllDecls(field_view);
    std.testing.refAllDecls(canvas);
    std.testing.refAllDecls(key);
    std.testing.refAllDecls(mouse);
    std.testing.refAllDecls(terminal);
    std.testing.refAllDecls(fonts_module);
    std.testing.refAllDecls(layout);
    std.testing.refAllDecls(pointer);
    std.testing.refAllDecls(bindings_module);
    std.testing.refAllDecls(config);
    std.testing.refAllDecls(settings);
    std.testing.refAllDecls(picker);
    std.testing.refAllDecls(desktop);
    std.testing.refAllDecls(selection_clipboard);
    std.testing.refAllDecls(clipboard_broker);
    std.testing.refAllDecls(Header);
    std.testing.refAllDecls(Palette);
    std.testing.refAllDecls(@import("selection.zig"));
    std.testing.refAllDecls(@import("discovery.zig"));
    std.testing.refAllDecls(@import("settings_ui_test.zig"));
}

test "hover tracks stationary pointers, split junctions, grabs and modal fields" {
    if (win32) return error.SkipZigTest;
    var cfg = config.Config.defaults(std.testing.allocator);
    defer cfg.deinit();
    cfg.value.hide_single_tab = true;
    var tab: workspace.Tab = .{ .recipe = undefined };
    var app: App = .{ .init = undefined, .configuration = &cfg, .fonts = undefined, .display = undefined, .window = undefined, .renderer = undefined, .wake_descriptor = 0, .bindings = try bindings_module.Bindings.init(), .ui_painter = undefined, .workspace = .{ .tab_count = 1 } };
    app.workspace.tabs[0] = &tab;
    app.hover_point = .{ .x = 500, .y = 325 };
    try std.testing.expectEqual(.default, (try Gestures.hover(&app)).shape);
    try std.testing.expectEqual(1, try tab.tree.split(.horizontal));
    const split = try Gestures.hover(&app);
    try std.testing.expectEqual(.ew_resize, split.shape);
    try std.testing.expectEqual(1, split.preview.?.count);
    app.width = 1200;
    try std.testing.expectEqual(.default, (try Gestures.hover(&app)).shape);
    app.width = 1000;
    try std.testing.expectEqual(2, try tab.tree.split(.vertical));
    tab.tree.active = 0;
    try std.testing.expectEqual(3, try tab.tree.split(.vertical));
    const before = tab.tree;
    const corner = try Gestures.hover(&app);
    try std.testing.expectEqual(.move, corner.shape);
    try std.testing.expectEqual(3, corner.preview.?.count);
    app.hover_point = .{ .x = 500, .y = 100 };
    const segment = try Gestures.hover(&app);
    try std.testing.expectEqual(1, segment.preview.?.count);
    try std.testing.expect(segment.preview.?.dividers[0].rect.height < app.height);
    try std.testing.expectEqualDeep(before, tab.tree);
    app.hover_point = .{ .x = 100, .y = 325 };
    try std.testing.expectEqual(.ns_resize, (try Gestures.hover(&app)).shape);
    app.drag = .{ .divider = tab.tree.grab(app.terminalBody(), 100, 325).? };
    app.hover_point = .{ .x = 30, .y = 20 };
    const held = try Gestures.hover(&app);
    try std.testing.expectEqual(.ns_resize, held.shape);
    try std.testing.expect(held.preview == null);
    app.drag = .none;
    app.rename_editor = .{ .tab = &tab };
    try std.testing.expectEqual(.text, (try Gestures.hover(&app)).shape);
    app.hover_point = .{ .x = 500, .y = 325 };
    try std.testing.expectEqual(.default, (try Gestures.hover(&app)).shape);
    app.rename_editor = null;
    app.hover_point = null;
    try std.testing.expectEqualDeep(gestures.Hover{}, try Gestures.hover(&app));
}

test "painted context keeps committed scalar offsets and clamps physical anchor to surface" {
    if (win32) return error.SkipZigTest;
    const bytes = "e\xcc\x81";
    const edit: widgets.Text = .{ .editor = try @import("wattle_ui_editor").Editor.init(bytes, 1, 0) };
    const context = try FieldContext.capture(7, bytes, edit, .{ .x = 321, .y = 15, .width = 1.5, .height = 27 }, 1.5, 214, 30, .other);
    const wire = context.wire();
    try std.testing.expectEqualStrings(bytes, wire.surrounding.?.text);
    try std.testing.expectEqual(@as(i32, 1), wire.surrounding.?.cursor);
    try std.testing.expectEqual(@as(i32, 0), wire.surrounding.?.anchor);
    try std.testing.expectEqual(api.ime.Rectangle{ .x = 213, .y = 10, .width = 1, .height = 18 }, wire.rectangle.?);
}

test "terminal context exposes only the exact worker and bounded candidate geometry" {
    if (win32) return error.SkipZigTest;
    const context = FieldContext.captureTerminal(9, 71, .{ .x = 321, .y = 15, .width = 1.5, .height = 27 }, 1.5, 214, 30, .other);
    const wire = context.wire();
    try std.testing.expectEqual(@as(?u64, 71), context.worker);
    try std.testing.expectEqual(@as(u64, 9), context.epoch);
    try std.testing.expect(wire.surrounding == null);
    try std.testing.expectEqual(@as(u32, 13), @as(u32, @backingInt(wire.content.?.purpose)));
    try std.testing.expectEqual(api.ime.Rectangle{ .x = 213, .y = 10, .width = 1, .height = 18 }, wire.rectangle.?);
    try std.testing.expectError(error.NoImeSurroundingText, context.surrounding.guardDeletion("", .{}, &.{ .before = 1 }));
}

test "shared configuration transaction stages the actual Wattle painter and workers before persistence" {
    if (win32) return error.SkipZigTest;
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const primary = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_fonts").normal_ligature_font, a);
    defer a.free(primary);
    const replacement = try std.Io.Dir.cwd().realPathFileAlloc(io, @import("test_fonts").primary_font, a);
    defer a.free(replacement);
    const font: config.Font = .{ .regular = primary, .fallback = replacement, .secondary_fallback = replacement };
    var current = try config.Config.fromValue(a, io, .{ .schema = 1, .terminal_font_pixels = 15, .font = font });
    defer current.deinit();
    var fonts = try fonts_module.Fonts.discover(a, &env, font.paths());
    defer fonts.deinit();
    const renderer = try render.Renderer.init(a, .{ .limits = .{ .max_textures = 1024, .max_texture_bytes = 64 * 1024 * 1024, .max_total_texture_bytes = 128 * 1024 * 1024 } });
    defer renderer.deinit();
    var panes: [2]Pane = undefined;
    var count: usize = 0;
    defer for (panes[0..count]) |*p| {
        p.canvas.deinit();
        p.owner.?.destroy();
        p.recipe.deinit();
    };
    for (&panes, 0..) |*p, i| {
        var recipe = try config.Recipe.copy(a, try current.profile(0));
        errdefer recipe.deinit();
        const size: u16 = if (i == 0) 15 else 17;
        const owner = try terminal.Terminal.create(a, io, std.testing.environ, .{
            .shell = "/bin/sh",
            .command = "read start; i=0; while [ \"$i\" -lt 40 ]; do printf '%s\\n' \"$i\"; i=$((i+1)); done; printf '\\033]0;READY\\007'; while read line; do size=$(stty size); printf '\\033]0;%s:%s\\007' \"$line\" \"$size\"; done",
            .rows = 4,
            .columns = 20,
            .history_rows = 64,
        }, try fonts.config(io, size), null, true);
        p.* = .{ .owner = owner, .recipe = recipe, .canvas = PaneCanvas.init(a, renderer, 16 * 1024 * 1024), .font_size = size, .font_overridden = i != 0, .rows = 4, .columns = 20 };
        count += 1;
    }
    var tab_value: workspace.Tab = .{ .recipe = try config.Recipe.copy(a, try current.profile(0)) };
    defer tab_value.recipe.deinit();
    const second = try tab_value.tree.split(.horizontal);
    tab_value.panes[0] = &panes[0];
    tab_value.panes[second] = &panes[1];
    var app: App = .{ .init = undefined, .configuration = &current, .fonts = &fonts, .display = undefined, .window = undefined, .renderer = renderer, .wake_descriptor = 0, .bindings = try bindings_module.Bindings.init(), .ui_painter = try painter(renderer, &fonts, 1), .workspace = .{ .tab_count = 1 } };
    defer app.ui_painter.deinit();
    app.init.io = io;
    app.init.environ_map = &env;
    app.workspace.tabs[0] = &tab_value;
    for (&panes) |*p| try p.submit(.{ .input = .{ .bytes = "START\n" } });
    var ready = false;
    for (0..5000) |_| {
        for (&panes) |*p| try p.canvas.update(p.owner.?);
        if (panes[0].canvas.frame() != null and panes[1].canvas.frame() != null and panes[0].canvas.frame().?.history_count >= 30 and panes[1].canvas.frame().?.history_count >= 30) {
            ready = true;
            break;
        }
        for (&panes) |*p| p.owner.?.requestFrame();
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try std.testing.expect(ready);
    const held = panes[0].canvas.frame().?;
    const old_painter = app.ui_painter;
    var schema = current.value;
    schema.terminal_font_pixels = 23;
    schema.font.regular = replacement;
    schema.cursor_stroke_pixels = 4;
    var candidate = try config.Config.fromValue(a, io, schema);
    defer candidate.deinit();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.createDir(io, "occupied", .default_dir);
    try std.testing.expectError(error.IsDir, workspace.applyConfigurationAt(&app, &candidate, temporary.dir, "occupied"));
    try std.testing.expectEqual(@as(i32, 15), current.value.terminal_font_pixels);
    try std.testing.expectEqualStrings(primary, current.value.font.regular);
    try std.testing.expect(app.ui_painter == old_painter);
    try std.testing.expectEqual(@as(u16, 15), panes[0].font_size);
    try std.testing.expectEqual(@as(u16, 17), panes[1].font_size);
    try std.testing.expectEqual(held.presentation_generation, panes[0].canvas.frame().?.presentation_generation);
    try std.testing.expectEqual(held.history_count, panes[0].canvas.frame().?.history_count);
    for (&panes) |*p| {
        try std.testing.expect(!p.font_repair_pending);
        try std.testing.expectEqual(@as(u16, 4), p.rows);
        try std.testing.expectEqual(@as(u16, 20), p.columns);
    }

    // Preview swaps the live candidate but must not persist it; restoring
    // through the same transaction returns the previous configuration.
    try workspace.updateConfiguration(&app, &candidate, temporary.dir, "preview.json", false);
    try std.testing.expectEqualStrings(replacement, fonts.paths[0]);
    try std.testing.expect(app.ui_painter != old_painter);
    try std.testing.expectEqual(@as(u16, 23), panes[0].font_size);
    try std.testing.expectEqual(@as(u16, 17), panes[1].font_size);
    try std.testing.expect(panes[1].font_overridden);
    try std.testing.expectError(error.FileNotFound, temporary.dir.access(io, "preview.json", .{}));
    try workspace.updateConfiguration(&app, &candidate, temporary.dir, "preview.json", false);
    try std.testing.expectEqualStrings(primary, fonts.paths[0]);
    try std.testing.expectEqual(@as(u16, 15), panes[0].font_size);
    try std.testing.expectEqual(@as(u16, 17), panes[1].font_size);
    try std.testing.expectError(error.FileNotFound, temporary.dir.access(io, "preview.json", .{}));

    try workspace.applyConfigurationAt(&app, &candidate, temporary.dir, "app.json");
    var reopened = try config.Config.loadAt(a, io, temporary.dir, "app.json");
    defer reopened.deinit();
    try std.testing.expectEqual(@as(i32, 23), reopened.value.terminal_font_pixels);
    try std.testing.expectEqual(@as(u8, 4), reopened.value.cursor_stroke_pixels);
    try std.testing.expectEqualStrings(replacement, reopened.value.font.regular);
    try std.testing.expectEqual(@as(u16, 17), panes[1].font_size);
    for (&panes) |*p| try p.submit(.{ .input = .{ .bytes = "CHECK\n" } });
    ready = false;
    for (0..5000) |_| {
        for (&panes) |*p| try p.canvas.update(p.owner.?);
        const first = panes[0].snapshot();
        const other = panes[1].snapshot();
        if (std.mem.eql(u8, first.title[0..first.title_len], "CHECK:4 20") and std.mem.eql(u8, other.title[0..other.title_len], "CHECK:4 20") and panes[0].canvas.frame().?.terminal_revision >= first.revision) {
            ready = true;
            break;
        }
        for (&panes) |*p| p.owner.?.requestFrame();
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    try std.testing.expect(ready);
    try std.testing.expect(panes[0].canvas.frame().?.history_count >= held.history_count);
    try std.testing.expect(panes[0].canvas.frame().?.presentation_generation > held.presentation_generation);
}

/// Test fixture for application state without a compositor connection.
pub fn testApp(display: *W.Display, window: *W.Surface, cfg: *config.Config) !App {
    display.input = .{};
    window.closed = false;
    window.dirty = false;
    var app: App = .{ .init = undefined, .configuration = cfg, .fonts = undefined, .display = display, .window = window, .renderer = undefined, .wake_descriptor = -1, .bindings = try bindings_module.Bindings.init(), .ui_painter = undefined };
    app.init.io = std.testing.io;
    return app;
}
/// Test-owned deterministic fonts for host and settings proofs.
pub fn testFonts(a: std.mem.Allocator) !fonts_module.Fonts {
    var fonts: fonts_module.Fonts = .{ .allocator = a };
    errdefer fonts.deinit();
    for (&fonts.paths) |*path| path.* = try a.dupe(u8, @import("test_fonts").primary_font);
    return fonts;
}
test "Local child keeps copied profile environment after caller retirement and terminal identity stays canonical" {
    if (win32) return error.SkipZigTest;
    const a = std.testing.allocator;
    var parent = try std.process.Environ.createMap(std.testing.environ, a);
    defer parent.deinit();
    try parent.put("HOWL_BASE", "inherited");
    var provided = try workspace.profileEnvironment(a, &parent, &.{
        .{ .name = "HOWL_BASE", .value = "overridden" },
        .{ .name = "HOWL_OVERRIDE", .value = "界 south" },
        .{ .name = "HOWL_EMPTY", .value = "" },
        .{ .name = "TERM", .value = "must-not-replace-terminal-identity" },
    });
    var provided_live = true;
    defer if (provided_live) provided.block.deinit(a);
    var fonts = try testFonts(a);
    defer fonts.deinit();
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const owner = try terminal.Terminal.create(a, threaded.io(), provided, .{
        .shell = "/bin/sh",
        .command = "stty -echo; read line; printf '\\033]0;%s|%s|%s|%s\\007' \"$HOWL_BASE\" \"$HOWL_OVERRIDE\" \"$HOWL_EMPTY\" \"$TERM\"; sleep 30",
        .rows = 4,
        .columns = 20,
    }, try fonts.config(threaded.io(), 15), null, false);
    defer owner.destroy();
    provided.block.deinit(a);
    provided_live = false;
    try parent.put("HOWL_BASE", "changed-after-launch");
    try owner.submit(.{ .input = .{ .bytes = "GO\n" } });
    var attempts: u16 = 0;
    while (attempts < 5000) : (attempts += 1) {
        const status = owner.snapshot();
        if (status.failure) |failure| return failure;
        if (std.mem.eql(u8, status.title[0..status.title_len], "overridden|界 south||xterm-256color")) break;
        try std.Io.sleep(threaded.io(), .fromMilliseconds(1), .awake);
    }
    try std.testing.expect(attempts < 5000);
    try std.testing.expectEqualStrings("changed-after-launch", parent.get("HOWL_BASE").?);
}

test "large discovered menus filter and page independently of saved settings" {
    if (win32) return error.SkipZigTest;
    var configuration = config.Config.defaults(std.testing.allocator);
    defer configuration.deinit();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var cached: [100]config.ScannedProfile = undefined;
    for (&cached, 0..) |*entry, i| entry.* = .{ .kind = .ssh, .recipe = .{
        .id = try std.fmt.allocPrint(arena.allocator(), "auto.ssh.{d:0>3}", .{i}),
        .name = try std.fmt.allocPrint(arena.allocator(), "host-{d:0>3}", .{i}),
        .shell = "/usr/bin/ssh",
        .arguments = &.{ "-t", "--", "literal-alias" },
    } };
    var display: W.Display = undefined;
    var window: W.Surface = undefined;
    var app = try testApp(&display, &window, &configuration);
    app.palette = .{ .profile = true };
    var indices: [picker.limit]usize = undefined;
    configuration.value.scanned_profiles = &.{};
    try std.testing.expectEqual(@as(usize, 3), picker.paletteRows(&app));
    configuration.value.scanned_profiles = &cached;
    const count = try app.palette.?.indices(&configuration, &indices);
    try std.testing.expectEqual(@as(usize, 103), count);
    try std.testing.expect(try picker.paletteNavigate(&app, .end, .{ .control = true }));
    try std.testing.expectEqual(count - 1, app.palette.?.list.selected);
    try std.testing.expect(picker.paletteStart(&app, count) + picker.paletteRows(&app) <= count);
    try std.testing.expect(try picker.paletteNavigate(&app, .page_up, .{}));
    try std.testing.expectEqual(count - 1 - picker.paletteRows(&app), app.palette.?.list.selected);
    const query = "HOST-099";
    @memcpy(app.palette.?.query[0..query.len], query);
    app.palette.?.len = query.len;
    try std.testing.expectEqual(@as(usize, 1), try app.palette.?.indices(&configuration, &indices));
    try std.testing.expectEqualStrings("host-099", (try picker.menuProfile(&app, indices[0])).name);
    try std.testing.expectEqual(@as(u8, 1), configuration.profileCount());
    try app.palette.?.erase(true);
    app.palette.?.list.selected = 2;
    const hovered = picker.paletteRow(&app, 4);
    try picker.paletteHover(&app, hovered.x + 10, hovered.y + 10);
    try std.testing.expectEqual(@as(usize, 2), app.palette.?.list.selected);
    try std.testing.expectEqual(@as(?usize, 4), app.palette.?.list.hovered);
    const remote = picker.paletteFilterRect(&app, @backingInt(picker.Filter.remote));
    try picker.paletteClick(&app, remote.x + 10, remote.y + 10);
    try std.testing.expectEqual(picker.Filter.remote, app.palette.?.filter);
    try std.testing.expect(try picker.paletteNavigate(&app, .tab, .{ .shift = true }));
    try std.testing.expectEqual(picker.Filter.repl, app.palette.?.filter);
    try std.testing.expectEqual(@as(usize, 0), try app.palette.?.indices(&configuration, &indices));
    // Refused actions cannot launch an unrelated recipe or close the menu.
    try std.testing.expectError(error.InvalidPickerIndex, picker.choosePalette(&app, picker.menuProfileCount(&app) + 2));
    cached[0].enabled = false;
    try std.testing.expectError(error.InactiveScannedProfile, picker.choosePalette(&app, 1));
    try std.testing.expect(app.palette != null);
    app.palette = .{};
    try std.testing.expectError(error.InvalidPickerIndex, picker.choosePalette(&app, bindings_module.definitions.len));
    try std.testing.expect(app.palette != null);
}

test "session visibility follows tab zoom and explicit window state not focus" {
    if (win32) return error.SkipZigTest;
    var first: workspace.Tab = .{ .recipe = undefined };
    var second: workspace.Tab = .{ .recipe = undefined };
    const split_slot = try first.tree.split(.horizontal);
    var cfg = config.Config.defaults(std.testing.allocator);
    defer cfg.deinit();
    var display: W.Display = undefined;
    var window: W.Surface = undefined;
    var app = try testApp(&display, &window, &cfg);
    app.workspace.tab_count = 2;
    app.workspace.tabs[0] = &first;
    app.workspace.tabs[1] = &second;
    try std.testing.expect(workspace.panePotentiallyVisible(&app, 0, 0));
    try std.testing.expect(workspace.panePotentiallyVisible(&app, 0, split_slot));
    try std.testing.expect(!workspace.panePotentiallyVisible(&app, 1, 0));
    app.focused = false;
    try std.testing.expect(workspace.panePotentiallyVisible(&app, 0, 0));
    first.tree.zoomed = true;
    first.tree.active = split_slot;
    try std.testing.expect(!workspace.panePotentiallyVisible(&app, 0, 0));
    try std.testing.expect(workspace.panePotentiallyVisible(&app, 0, split_slot));
    app.workspace.active = 1;
    try std.testing.expect(!workspace.panePotentiallyVisible(&app, 0, split_slot));
    try std.testing.expect(workspace.panePotentiallyVisible(&app, 1, 0));
    window.closed = true;
    try std.testing.expect(!workspace.panePotentiallyVisible(&app, 1, 0));
}

test "rename and preedit retire with the exact tab while notices expire once" {
    if (win32) return error.SkipZigTest;
    var cfg = config.Config.defaults(std.testing.allocator);
    defer cfg.deinit();
    var display: W.Display = undefined;
    var window: W.Surface = undefined;
    var app = try testApp(&display, &window, &cfg);
    var first: workspace.Tab = .{ .recipe = undefined };
    var second: workspace.Tab = .{ .recipe = undefined };
    app.workspace.tab_count = 2;
    app.workspace.tabs[0] = &first;
    app.workspace.tabs[1] = &second;
    app.rename_editor = .{ .tab = &first };
    try app.preedit.set("界", null);
    try app.fieldKey(null, null, .{}, "dev");
    try std.testing.expectEqual(@as(usize, 0), app.preedit.len);
    app.workspace.active = 1;
    try app.fieldKey(.enter, null, .{}, null);
    try std.testing.expectEqualStrings("dev", first.title.resolve("shell"));
    try std.testing.expectEqualStrings("shell", second.title.resolve("shell"));
    try std.testing.expect(app.rename_editor == null);
    app.rename_editor = .{ .tab = &second };
    try app.fieldKey(.escape, null, .{}, null);
    try std.testing.expect(app.rename_editor == null);
    app.now = 17 * ms;
    app.setNotice("ready");
    app.expireNotice(5016);
    try std.testing.expectEqualStrings("ready", app.notice[0..app.notice_len]);
    app.expireNotice(5017);
    try std.testing.expectEqual(@as(usize, 0), app.notice_len);
}

test "clipboard transfer refusals use the bounded window notice" {
    if (win32) return error.SkipZigTest;
    var cfg = config.Config.defaults(std.testing.allocator);
    defer cfg.deinit();
    var display: W.Display = undefined;
    var window: W.Surface = undefined;
    var app = try testApp(&display, &window, &cfg);
    const refusals = .{
        .{ error.ClipboardEmpty, "Clipboard is empty" },
        .{ error.ClipboardTextUnavailable, "Clipboard format is unavailable" },
        .{ error.ClipboardSuperseded, "Paste cancelled because the selection changed" },
        .{ error.Timeout, "Clipboard transfer timed out" },
        .{ error.LimitExceeded, "Clipboard transfer is too large to paste" },
        .{ error.MimeLimit, "Clipboard offers too many or oversized formats" },
        .{ error.InvalidClipboardText, "Paste requires valid UTF-8 text without NUL bytes" },
        .{ error.InvalidDrop, "Drop requires valid nonempty text or local file URLs" },
        .{ error.StaleDrop, "Drop is no longer available" },
        .{ error.InputQueueFull, "Clipboard transfer is busy" },
        .{ error.OutOfMemory, "Clipboard transfer is busy" },
        .{ error.SourceBudget, "Clipboard transfer is busy" },
        .{ error.CopyLimit, "Selection exceeds copy capacity" },
        .{ error.NoSelection, "No text selected" },
        .{ error.SelectionEvicted, "Selection is no longer available" },
        .{ error.TextLimit, "Clipboard text exceeds capacity" },
        .{ error.InvalidText, "Paste is not valid for this field" },
    };
    app.now = 17 * ms;
    inline for (refusals) |entry| {
        app.reportClipboardTransfer(entry[0]);
        try std.testing.expectEqualStrings(entry[1], app.notice[0..app.notice_len]);
        app.expireNotice(5017);
        try std.testing.expectEqual(@as(usize, 0), app.notice_len);
    }
}

test "clipboard worker preserves ordered replies and revokes consent on focus loss" {
    if (win32) return error.SkipZigTest;
    const a = std.testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    var broker = clipboard_broker.Broker.initFocusedWrites(threaded.io());
    defer broker.deinit();
    const fd = try wake.open();
    defer wake.close(fd);
    var fonts = try testFonts(a);
    defer fonts.deinit();
    const child = "stty raw -echo; printf '\\033]0;READY\\007'; IFS= read -r go; " ++
        "printf '\\033]5522;type=write:id=route\\007\\033]5522;type=wdata:mime=dGV4dC9wbGFpbg==;AAEC/w==\\007\\033]5522;type=walias:mime=dGV4dC9wbGFpbg==;dGV4dC9odG1s\\007\\033]5522;type=wdata\\007\\033[5n'; " ++
        "actual=$(dd bs=1 count=44 2>/dev/null | od -An -v -tx1 | tr -d ' \\n'); " ++
        "if [ \"$actual\" = '1b5d353532323b747970653d77726974653a7374617475733d444f4e453a69643d726f7574651b5c1b5b306e' ]; then printf '\\033]0;ACK\\007'; else printf '\\033]0;BAD\\007'; fi; " ++
        "IFS= read -r go; printf '\\033]5522;type=write:id=second\\007\\033[5n'; " ++
        "actual=$(dd bs=1 count=46 2>/dev/null | od -An -v -tx1 | tr -d ' \\n'); " ++
        "if [ \"$actual\" = '1b5d353532323b747970653d77726974653a7374617475733d455045524d3a69643d7365636f6e641b5c1b5b306e' ]; then printf '\\033]0;DENIED\\007'; else printf '\\033]0;BAD\\007'; fi; sleep 30";
    const owner = try terminal.Terminal.createSelected(a, threaded.io(), std.testing.environ, .{
        .shell = "/bin/sh",
        .command = child,
        .rows = 4,
        .columns = 20,
        .history_rows = 8,
    }, try fonts.config(threaded.io(), 15), fd, false, &broker);
    defer owner.destroy();

    var cfg = config.Config.defaults(a);
    defer cfg.deinit();
    var display: W.Display = undefined;
    var window: W.Surface = undefined;
    var app = try testApp(&display, &window, &cfg);
    app.init.io = threaded.io();
    app.broker = &broker;
    app.wayland.clipboard_selection = .{ .known = null };
    app.focused = true;
    var pane: Pane = .{ .owner = owner, .recipe = undefined, .canvas = undefined };
    var tab: workspace.Tab = .{ .recipe = undefined };
    tab.panes[0] = &pane;
    app.workspace.tabs[0] = &tab;
    app.workspace.tab_count = 1;
    clipboard_ui.syncClipboardFocus(&app);
    const Helper = struct {
        fn waitTitle(worker: *terminal.Terminal, io: std.Io, expected: []const u8) !void {
            for (0..5000) |_| {
                const status = worker.snapshot();
                if (status.failure) |failure| return failure;
                if (std.mem.eql(u8, status.title[0..status.title_len], expected)) return;
                if (std.mem.eql(u8, status.title[0..status.title_len], "BAD")) return error.InvalidClipboardResponse;
                try std.Io.sleep(io, .fromMilliseconds(1), .awake);
            }
            return error.Timeout;
        }

        fn awaitNotice(b: *clipboard_broker.Broker, worker: *terminal.Terminal, event_fd: std.posix.fd_t, wanted: std.meta.Tag(clipboard_broker.Notice)) !clipboard_broker.Notice {
            var fds = [_]std.posix.pollfd{.{ .fd = event_fd, .events = std.posix.POLL.IN, .revents = 0 }};
            for (0..100) |_| {
                if (try std.posix.poll(&fds, 50) == 0) continue;
                if (try wake.drain(event_fd) == 0) continue;
                if (worker.snapshot().failure) |failure| return failure;
                const notice = b.noticeFor(worker.occurrenceIdentity()) orelse continue;
                if (std.meta.activeTag(notice) == wanted) return notice;
            }
            return error.Timeout;
        }
    };
    try Helper.waitTitle(owner, threaded.io(), "READY");
    try owner.submit(.{ .input = .{ .bytes = "go\n" } });
    const first = (try Helper.awaitNotice(&broker, owner, fd, .prompt)).prompt;
    try std.testing.expectEqual(owner.occurrenceIdentity(), first.ticket.owner);
    clipboard_ui.turn(&app);
    const buttons = clipboard_ui.clipboardButtons(clipboard_ui.clipboardBox(&app));
    const x = buttons.allow.x + 5;
    const y = buttons.allow.y + 5;
    try std.testing.expect(clipboard_ui.press(&app, x, y, true));
    try std.testing.expect(app.wayland.clipboard_press == null);
    try std.testing.expect(clipboard_ui.release(&app, x, y, true));
    app.wayland.clipboard_displayed = .{ .ticket = first.ticket, .buttons = buttons };
    try std.testing.expect(clipboard_ui.press(&app, x, y, false));
    try std.testing.expect(app.wayland.clipboard_press == null);
    try std.testing.expect(clipboard_ui.release(&app, x, y, true));
    try std.testing.expect(!app.admitClipboardApproval(first.ticket));

    // Exercise the worker handshake without fabricating a Wayland input serial.
    try std.testing.expect(broker.decide(first.ticket, .once, app.clipboardNow()));
    owner.wakeClipboard();
    const ready = (try Helper.awaitNotice(&broker, owner, fd, .prepared)).prepared;
    try std.testing.expectEqualDeep(first.ticket, ready);
    var publication = broker.takePublication(ready, app.clipboardNow()) orelse return error.MissingPublication;
    defer publication.data.deinit();
    const view = publication.data.view();
    const payload = view.get("text/plain").?;
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 255 }, payload);
    try std.testing.expect(payload.ptr == view.get("text/html").?.ptr);
    try std.testing.expect(broker.recordOutcome(publication.completion, .DONE));
    owner.wakeClipboard();
    try Helper.waitTitle(owner, threaded.io(), "ACK");
    try owner.submit(.{ .input = .{ .bytes = "go\n" } });
    const second = (try Helper.awaitNotice(&broker, owner, fd, .prompt)).prompt;
    try std.testing.expect(!broker.decide(first.ticket, .once, app.clipboardNow()));
    clipboard_ui.turn(&app);
    app.wayland.clipboard_displayed = .{ .ticket = second.ticket, .buttons = buttons };
    try std.testing.expect(clipboard_ui.press(&app, x, y, true));
    try std.testing.expect(app.wayland.clipboard_press != null);
    app.focused = false;
    clipboard_ui.syncClipboardFocus(&app);
    try std.testing.expect(app.wayland.clipboard_press == null);
    try std.testing.expect(!broker.decide(second.ticket, .once, app.clipboardNow()));
    try Helper.waitTitle(owner, threaded.io(), "DENIED");
}

test "drop survives a configure with unchanged geometry but never changes destination" {
    if (win32) return error.SkipZigTest;
    var window: W.Surface = undefined;
    window.logical = .{ .width = 800, .height = 600 };
    window.scale = 120;
    window.configures = 1;
    const entered = App.DropTarget.capture(&window, 7, 3);
    window.configures += 1;
    try std.testing.expectEqualDeep(entered, App.DropTarget.capture(&window, 7, 3));
    try std.testing.expect(!std.meta.eql(entered, App.DropTarget.capture(&window, 8, 3)));
    try std.testing.expect(!std.meta.eql(entered, App.DropTarget.capture(&window, 7, 4)));
    window.scale = 150;
    try std.testing.expect(!std.meta.eql(entered, App.DropTarget.capture(&window, 7, 3)));
    window.scale = 120;
    window.logical.?.width += 1;
    try std.testing.expect(!std.meta.eql(entered, App.DropTarget.capture(&window, 7, 3)));
}

test "paint clock eligibility preserves the independent selection deadline" {
    if (win32) return error.SkipZigTest;
    var cfg = config.Config.defaults(std.testing.allocator);
    defer cfg.deinit();
    var display: W.Display = undefined;
    var window: W.Surface = undefined;
    var app = try testApp(&display, &window, &cfg);
    const never = std.math.maxInt(u64);
    app.now = 100 * ms;
    try std.testing.expectEqual(never, app.deadline(never, true));
    app.cursor_deadline = 120;
    app.setNotice("pending");
    try std.testing.expectEqual(120 * ms, app.deadline(never, true));
    try std.testing.expectEqual(never, app.deadline(never, false));
    try std.testing.expectEqual(110 * ms, app.deadline(110 * ms, true));
    var pane: Pane = undefined;
    app.selecting = .{ .pane = &pane, .x = 0, .y = 0, .edge = 1 };
    app.selection_tick = app.now;
    try std.testing.expectEqual(150 * ms, app.deadline(never, false));
    app.selecting = null;
}

test "worker readiness schedules only its window and drains the wake" {
    if (win32) return error.SkipZigTest;
    const fd = try wake.open();
    defer wake.close(fd);
    var pending = Pending{ .deadline = 10 };
    var fds: PollSet = @splat(.{ .fd = -1, .events = 0, .revents = 0 });
    fds[1] = .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 };
    const window = try std.testing.allocator.create(Window);
    defer std.testing.allocator.destroy(window);
    window.live = false;
    window.scheduled = false;
    window.observe_exit = false;
    window.fd = fd;
    try std.testing.expect(wake.signal(fd));
    try std.testing.expect(try api.wait.readyNow(&fds) == .ready);
    try pending.deliver(window, &fds, 9);
    try std.testing.expect(window.scheduled and window.observe_exit);
    try std.testing.expectEqual(0, try wake.drain(fd));

    window.scheduled = false;
    window.observe_exit = false;
    try std.testing.expect(try api.wait.readyNow(&fds) == .timeout);
    try pending.deliver(window, &fds, 9);
    try std.testing.expect(!window.scheduled and !window.observe_exit);
    try pending.deliver(window, &fds, 10);
    try std.testing.expect(window.scheduled and !window.observe_exit);
}
