//! The switch a test throws to make reactor's raw calls fatal: one reached
//! while it is thrown stops the run, named. A test that runs reactor under
//! a hooked `Io` (`reactor.testing`) throws it, so a call that slipped past
//! the seam is seen where it runs, not as a wrong answer later.
const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");

/// Whether a raw call may run.
pub const Calls = enum(u8) { allowed, forbidden };

/// Thrown by a test; read by every raw call in a test build.
pub var calls: aegis.Atomic(Calls) = .init(.allowed);

/// Stops the run when `calls` forbids raw calls: `what` is the call's name.
pub inline fn check(comptime what: []const u8) void {
    if (builtin.is_test) if (calls.load(.acquire) == .forbidden) std.debug.panic("reactor: the raw call {s} under a test that forbids raw calls", .{what});
}
