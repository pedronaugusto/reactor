//! Ending a connection so that its peer knows it was cut.
const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
const system = @import("system.zig");
const Io = std.Io;

/// Ends a connection with a reset: linger 0, then close. The peer reads
/// what reached it before the reset, or less, and then its read fails: it
/// never sees a clean end. What was written and not yet sent is dropped.
///
/// macOS (27.2) may lose the reset of a connection whose peer has yet to
/// acknowledge what was written: this end is gone, and the peer is told at
/// its next write, or by its own timeout where it only reads. A shutdown
/// before the close is no way round it, as the peer may then read a clean end.
///
/// The socket is closed: its owner gives it up first. Not after `abort`: a
/// FIN already sent is a clean end to the peer.
///
/// A TCP connection's: a Unix socket's protocol has no reset, and its peer
/// reads the end. Neither has a hooked `Io` (`reactor.testing`), whose
/// sockets take no option: there it is the `Io`'s shutdown and close.
///
/// A connection the peer has reset already is only closed. Any other
/// refusal would leave the close a clean end, which this promises not to
/// make: a Debug build stops there.
pub fn reset(io: Io, socket: Io.net.Socket) void {
    defer socket.close(io);
    const sys = system.of(io) orelse {
        io.vtable.netShutdown(io.userdata, socket.handle, .both) catch |err| switch (err) {
            // A cancel stays asked for.
            error.Canceled => io.recancel(),
            // The close ends it.
            else => {},
        };
        return;
    };
    if (builtin.target.os.tag == .windows) {
        // Winsock keeps a socket's linger in the process and disconnects by
        // it at `closesocket`; a socket of `std.Io` is AFD's, whose abortive
        // disconnect is that reset.
        aegis.assert.debug(system.disconnectAnswered(sys.call(.afd_reset, .{socket.handle})), "an abortive disconnect the socket refused leaves its close a clean end");
        return;
    }
    sys.call(.option_linger_none, .{socket.handle}) catch |err| switch (err) {
        // Darwin refuses an option on a connection that has ended.
        error.OptionUnsupported => {},
        error.AccessDenied, error.SystemResources, error.Unexpected => aegis.assert.debug(false, "a linger the socket refused leaves its close a clean end"),
    };
}
