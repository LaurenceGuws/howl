//! Incumbent SDL host notification adapter. Terminal workers have no
//! dependency on SDL or its event types.
const std = @import("std");
const c = @import("desktop");
const host_wake = @import("host_wake.zig");

/// Borrow the registered SDL event type from the live GUI host.
pub fn notification(event_type: u32) host_wake.Notification {
    return .{ .cookie = event_type, .send = send };
}

fn send(event_type: u32) bool {
    var event: c.SDL_Event = std.mem.zeroes(c.SDL_Event);
    event.type = event_type;
    return c.SDL_PushEvent(&event);
}
