//! Ending every operation under way on a socket, from any task.
const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
const system = @import("system.zig");
const Io = std.Io;

/// A connection shut down both ways, which ends a read or write waiting on
/// it and every one after it, and tells the peer; on Windows an abortive
/// disconnect, since AFD's graceful one leaves a pending receive waiting for
/// the peer. The socket stays open: its owner closes it. Under a hooked
/// `Io` (`reactor.testing`) it is the `Io`'s shutdown on Windows too: a
/// simulation's sockets take no AFD control. It is no cancelation point: a
/// caller whose cancel is asked for ends the socket's operations all the same,
/// and the cancel stays asked for.
///
/// It ends waits on a connection only. A socket with none (a datagram
/// socket, which answers that it is not connected) has nothing a shutdown
/// ends, and a wait on it goes on: such a wait is ended by its own cancel,
/// as `Deadlines` ends one. A connection the peer reset or disconnected, or
/// one both ends have shut, has already ended every wait on it.
///
/// Any other refusal leaves what waits on the socket waiting, and nothing
/// can end it from outside: a Debug build stops there, so the hang is a
/// failure that names its cause. No caller has a way on from one (a
/// server closing its connections, a deadline poisoning one), which is why
/// it is a check and not an error returned.
pub fn abort(io: Io, socket: Io.net.Socket.Handle) void {
    if (builtin.target.os.tag == .windows) if (system.of(io)) |sys| {
        // No connection leaves nothing for it to end: a wait on such a socket
        // is ended by its own cancel, as on POSIX.
        return system.expectDisconnected(sys.call(.afd_reset, .{socket}), "its operations waiting");
    };
    // The system's own shutdown, which names the reset FreeBSD answers; a hooked
    // `Io`'s sockets are its own, shut down its way.
    if (builtin.target.os.tag != .windows) if (system.of(io)) |sys| return shutDown(sys.call(.socket_shutdown, .{socket}));
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection); // what it was is this call's own `.blocked`
    shutDown(io.vtable.netShutdown(io.userdata, socket, .both));
}

/// What a shutdown's answer leaves: nothing, or a Debug build stopped at a
/// refusal that leaves the socket's waits waiting.
fn shutDown(answer: Io.net.ShutdownError!void) void {
    answer catch |err| switch (err) {
        error.Canceled => aegis.assert.never("the system's shutdown reports no cancel, and the Io's is protected from one"),
        // Reset or disconnected: its waits have ended already.
        error.ConnectionAborted, error.ConnectionResetByPeer => {},
        // No connection: nothing for a shutdown to end (see above).
        error.SocketUnconnected => {},
        error.NetworkDown, error.SystemResources, error.Unexpected => aegis.assert.debug(false, "a shutdown the socket refused leaves its operations waiting"),
    };
}
