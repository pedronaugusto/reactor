//! The extended Windows resolver through an overlapped event: on a
//! runtime its wait packet goes to the task's completion port.
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const lookup = @import("../../sys/lookup_windows.zig");
const Scheduler = @import("../../Scheduler.zig");
const Loop = @import("../../Loop.zig");
const perform = @import("../perform.zig");

pub const Error = lookup.Error || Io.Cancelable;

pub fn resolve(io: Io, name: []const u8, port: u16, family: ?Io.net.IpAddress.Family, out: []Io.net.IpAddress, canonical_buffer: ?*[254]u8) Error!lookup.Result {
    var request: lookup.Request = .{};
    defer request.deinit();
    try request.start(name, port, family);
    // Why the wait ended before the answer; the request has ended either way.
    var stopped: ?Error = null;
    if (request.pending) wait(io, &request) catch |err| {
        stopped = err;
    };
    const result = request.finish(out, canonical_buffer) catch |err| return stopped orelse err;
    // An answer that came all the same is kept, and a cancel left for the next point.
    if (stopped) |err| if (err == error.Canceled) io.recancel();
    return result;
}

/// Waits until the pending request has ended. An error says why the wait did
/// not last until the answer: the request was canceled then, and has ended all
/// the same, so Winsock writes no more into the frame that holds it.
pub fn wait(io: Io, request: *lookup.Request) Error!void {
    const event = request.overlapped.event.?;
    if (Scheduler.processor() == null) return waitOutside(io, request);
    signaled(event, .{}) catch |err| {
        request.cancel();
        signaled(event, .{ .cancelable = false }) catch |refused| switch (refused) {
            // The loop has no room for this wait either: the thread makes it,
            // and not for long, as the request is ending.
            error.Canceled, error.SystemResources, error.Unexpected => request.reap(),
        };
        return err;
    };
}

/// The running task waits for `event` on its processor's port.
fn signaled(event: std.os.windows.HANDLE, options: perform.Options) error{ Canceled, SystemResources, Unexpected }!void {
    var op: Loop.Op = .{ .backend = .{ .kind = .{ .wait = .{ .object = event } } } };
    perform.run(&op, options) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        error.SystemResources => error.SystemResources,
        error.Timeout => unreachable, // unreachable: no deadline given
    };
    op.backend.result.wait catch return error.Unexpected;
}

/// On a thread that runs no processor: looks at the event every millisecond.
fn waitOutside(io: Io, request: *lookup.Request) Io.Cancelable!void {
    while (!request.ended()) {
        io.sleep(.fromMilliseconds(1), .awake) catch |err| {
            request.cancel();
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            while (!request.ended()) io.sleep(.fromMilliseconds(1), .awake) catch aegis.assert.never("cancellation is protected");
            return err;
        };
    }
}
