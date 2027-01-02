//! Owns temporary Win32 keyboard layouts and physical lock restoration.
const std = @import("std");
const abi = @import("win32-abi");
const desktop = @import("desktop.zig");
const Io = std.Io;

const Inventory = struct {
    handles: [32]abi.HKL = @splat(null),
    len: usize = 0,

    fn read() !Inventory {
        var result: Inventory = .{};
        const count = abi.GetKeyboardLayoutList(result.handles.len, &result.handles);
        if (count <= 0 or count >= result.handles.len) return error.KeyboardLayoutInventory;
        result.len = @intCast(count);
        return result;
    }

    fn contains(self: *const Inventory, layout: abi.HKL) bool {
        return std.mem.indexOfScalar(abi.HKL, self.handles[0..self.len], layout) != null;
    }
};

/// The focused helper owns layout loading and restores the exact initial inventory.
pub const Owner = struct {
    io: Io,
    hwnd: abi.HWND,
    original: abi.HKL,
    initial: Inventory,
    num_lock: bool,
    caps_lock: bool,
    added: [3]abi.HKL = @splat(null),
    added_count: usize = 0,

    /// Capture current layouts and lock states before doing any mutations.
    pub fn create(io: Io) !Owner {
        const initial = try Inventory.read();
        const class = std.unicode.utf8ToUtf16LeStringLiteral("STATIC");
        const title = std.unicode.utf8ToUtf16LeStringLiteral("Howl layout qualification");
        const hwnd = abi.CreateWindowExW(0, class, title, abi.WS_OVERLAPPEDWINDOW | abi.WS_VISIBLE, 100, 100, 360, 160, null, null, abi.GetModuleHandleW(null), null) orelse return error.KeyboardLayoutWindow;
        errdefer desktop.require(abi.DestroyWindow(hwnd) != 0);
        try desktop.focus(io, hwnd);
        const original = abi.GetKeyboardLayout(0) orelse return error.KeyboardLayout;
        if (!initial.contains(original)) return error.KeyboardLayoutInventory;
        return .{ .io = io, .hwnd = hwnd, .original = original, .initial = initial, .num_lock = locked(abi.VK_NUMLOCK), .caps_lock = locked(abi.VK_CAPITAL) };
    }

    /// Load only the requested exact layout and remember newly acquired handles.
    pub fn load(self: *Owner, name: [:0]const u16) !abi.HKL {
        std.debug.assert(self.added_count < self.added.len);
        try desktop.focus(self.io, self.hwnd);
        const layout = abi.LoadKeyboardLayoutW(name, 0) orelse return error.KeyboardLayoutLoad;
        if (!self.initial.contains(layout) and std.mem.indexOfScalar(abi.HKL, self.added[0..self.added_count], layout) == null) {
            self.added[self.added_count] = layout;
            self.added_count += 1;
        }
        return layout;
    }

    /// Set the physical locks to the known baseline for independent wire assertions.
    pub fn baseline(self: *Owner) !void {
        try desktop.focus(self.io, self.hwnd);
        try self.setLock(abi.VK_NUMLOCK, false);
        try self.setLock(abi.VK_CAPITAL, false);
    }

    fn setLock(self: *Owner, key: u16, value: bool) !void {
        if (locked(key) == value) return;
        try desktop.chord(self.hwnd, &.{key});
        try desktop.pause(self.io, 200);
        if (locked(key) != value) return error.KeyboardLock;
    }

    /// Retire only layouts acquired by this owner and verify original state.
    pub fn destroy(self: *Owner) !void {
        defer desktop.require(abi.DestroyWindow(self.hwnd) != 0);
        var failed = false;
        // Only inject locks on the owned foreground HWND. A failed lock
        // restoration must still retire every acquired layout.
        if (desktop.focus(self.io, self.hwnd)) |_| {
            self.setLock(abi.VK_NUMLOCK, self.num_lock) catch |failure| {
                std.log.err("restore NumLock: {t}", .{failure});
                failed = true;
            };
            self.setLock(abi.VK_CAPITAL, self.caps_lock) catch |failure| {
                std.log.err("restore CapsLock: {t}", .{failure});
                failed = true;
            };
        } else |failure| {
            std.log.err("restore layout focus: {t}", .{failure});
            failed = true;
        }
        if (abi.ActivateKeyboardLayout(self.original, 0) == null) failed = true;
        var count = self.added_count;
        while (count != 0) {
            count -= 1;
            if (abi.UnloadKeyboardLayout(self.added[count]) == 0) {
                std.log.err("unload qualification layout {x}", .{@intFromPtr(self.added[count])});
                failed = true;
            }
        }
        const final = try Inventory.read();
        if (final.len != self.initial.len or abi.GetKeyboardLayout(0) != self.original or
            locked(abi.VK_NUMLOCK) != self.num_lock or locked(abi.VK_CAPITAL) != self.caps_lock) return error.KeyboardLayoutRestore;
        for (self.initial.handles[0..self.initial.len]) |layout| if (!final.contains(layout)) return error.KeyboardLayoutRestore;
        if (failed) return error.KeyboardLayoutRestore;
        std.debug.print("PASS restored {d} keyboard layouts and original NumLock/CapsLock\n", .{final.len});
    }
};

fn locked(key: u16) bool {
    return abi.GetKeyState(key) & 1 != 0;
}

/// Observe the actual layout selected by the target's native input thread.
pub fn current(hwnd: abi.HWND) !abi.HKL {
    const thread = abi.GetWindowThreadProcessId(hwnd, null);
    if (thread == 0) return error.KeyboardLayoutThread;
    return abi.GetKeyboardLayout(thread) orelse error.KeyboardLayout;
}

/// Establish explicit layout selection on the exact foreground candidate.
pub fn select(io: Io, hwnd: abi.HWND, layout: abi.HKL) !void {
    if (abi.GetForegroundWindow() != hwnd) return error.QualificationFocus;
    if (try current(hwnd) != layout) {
        if (abi.PostMessageW(hwnd, abi.WM_INPUTLANGCHANGEREQUEST, 0, @bitCast(@intFromPtr(layout))) == 0) return error.KeyboardLayoutRequest;
        const deadline = abi.GetTickCount64() + 3000;
        while (abi.GetTickCount64() < deadline) {
            if (try current(hwnd) == layout) break;
            try desktop.pause(io, 50);
        }
        if (try current(hwnd) != layout) return error.KeyboardLayoutSelection;
    }
    try desktop.pause(io, 400);
}

/// Admit a previously installed Japanese input method without installing one.
pub fn japanese() !abi.HKL {
    const inventory = try Inventory.read();
    for (inventory.handles[0..inventory.len]) |layout| {
        if (@intFromPtr(layout) & 0xffff == 0x0411 and abi.ImmIsIME(layout) != 0) return layout;
    }
    return error.JapaneseImeUnavailable;
}
