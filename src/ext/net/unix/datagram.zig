//! Datagrams between the processes of one machine, by path: a Unix datagram
//! socket, which std's `Io` has no word for. A look at the socket and then a
//! wait for its readiness, so on a runtime a waiting receive holds no thread.
const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const net = Io.net;

const system = @import("../system.zig");

const is_windows = builtin.target.os.tag == .windows;

pub const Received = system.UnixDatagram;

pub const BindError = system.UnixDatagramBindError || Io.Cancelable;
pub const SendError = system.UnixDatagramSendError || Io.Cancelable;
pub const ReceiveError = system.UnixDatagramReceiveError || system.WaitError;

/// A Unix datagram socket. Its receives and sends are these alone: std's
/// have no path to give.
pub const Socket = struct {
    /// Non-blocking, the system's own.
    handle: net.Socket.Handle,

    /// Sends `data` as one datagram to the socket bound to `to`, whole or not
    /// at all, with `control` beside it (a descriptor, say), as the system
    /// lays control data out. An empty one goes too.
    ///
    /// It never waits: with the other's queue full it is `WouldBlock`, as no
    /// system says when a socket this one is not connected to has room again.
    /// A sender that must not lose the datagram asks for an answer, or tries
    /// again later. macOS takes 2048 bytes at most, longer is
    /// `MessageOversize`. A cancelation point.
    pub fn send(s: Socket, io: Io, to: *const net.UnixAddress, data: []const u8, control: []const u8) SendError!void {
        const sys = system.of(io) orelse return error.SocketModeUnsupported;
        try io.checkCancel();
        return sys.call(.unix_datagram_send, .{ s.handle, to, data, control });
    }

    /// The next datagram, its bytes in `data` and its control data in
    /// `control`, waiting for one until `timeout` passes; `from` is whom a reply
    /// goes to. What does not fit is lost, and told. Datagrams come whole and
    /// in the order sent. A descriptor that comes in `control` is closed when a
    /// child starts another program, but on Darwin, which cannot be asked for
    /// it: set `FD_CLOEXEC` there. A cancelation point, waiting or not.
    pub fn receive(s: Socket, io: Io, data: []u8, control: []u8, timeout: Io.Timeout) ReceiveError!Received {
        const sys = system.of(io) orelse return error.Unsupported;
        try io.checkCancel();
        const deadline = aegis.units.clampTimeout(timeout).toDeadline(io);
        while (true) {
            if (try sys.call(.unix_datagram_receive, .{ s.handle, data, control })) |received| return received;
            // Another reader may take it first: then the wait goes on.
            try sys.call(.wait, .{ io, system.Waitable{ .readable = s.handle }, deadline });
        }
    }
};

/// The socket with its one owner, closed by `deinit(io)`, once no receive waits
/// on it: cancel one first. The path stays, as a listener's does: delete it.
pub const Owned = aegis.own.OwnedIo(Socket, close);

fn close(s: *Socket, io: Io) void {
    // Through the `Io`, whose loop may have watched it.
    const socket: net.Socket = .{ .handle = s.handle, .address = .{ .ip4 = .loopback(0) } };
    socket.close(io);
}

/// A Unix datagram socket at `address`, where others send to it, or at none
/// (null): one that only sends, and that nobody can answer. A path in use, one
/// left by a socket that is gone too, is `AddressInUse`. On Linux a path that
/// begins with a zero is an abstract name, in no directory.
///
/// Windows has no such socket, nor has a hooked `Io` (`reactor.testing`):
/// `SocketModeUnsupported`.
pub fn bind(io: Io, address: ?*const net.UnixAddress) BindError!Owned {
    if (is_windows) return error.SocketModeUnsupported;
    const sys = system.of(io) orelse return error.SocketModeUnsupported;
    try io.checkCancel();
    const handle = try sys.call(.socket_open, .{ std.posix.AF.UNIX, net.Socket.Mode.dgram, @as(?net.Protocol, null), system.SocketStart.nonblocking });
    errdefer sys.call(.socket_close, .{handle});
    if (address) |a| try sys.call(.unix_datagram_bind, .{ handle, a });
    return .init(.{ .handle = handle });
}
