//! A receive that never waits: what a reader that waited for readiness
//! itself makes, so a socket that turned out not to be ready costs no
//! blocked thread. Errors are std's, as `Io.Threaded` reports them.
const std = @import("std");
const posix = std.posix;
const Io = std.Io;

const max_rw = @import("file.zig").max_rw;

pub const Error = Io.Operation.NetRead.Error;

/// The bytes received now, 0 at end of stream; null when none are there.
pub fn now(socket: posix.socket_t, buffer: []u8) Error!?usize {
    while (true) {
        const rc = posix.system.recvfrom(socket, buffer.ptr, @min(buffer.len, max_rw), posix.MSG.DONTWAIT, null, null);
        switch (posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            .AGAIN => return null,
            else => |e| return failed(e),
        }
    }
}

/// What a receive that failed with `e` says, whichever way it was made.
pub fn failed(e: posix.E) Error {
    return switch (e) {
        .NOBUFS, .NOMEM => error.SystemResources,
        .NOTCONN, .PIPE => error.SocketUnconnected,
        .CONNRESET => error.ConnectionResetByPeer,
        .TIMEDOUT => error.ConnectionTimedOut,
        .NETDOWN => error.NetworkDown,
        .ACCES => error.AccessDenied,
        else => posix.unexpectedErrno(e),
    };
}
