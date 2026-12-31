//! A Unix datagram socket's calls, each made now and never waited for: its
//! bind to a path, `sendmsg` to one, and `recvmsg` with the sender's. POSIX;
//! std's datagrams have an IP address at each end.
const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
const posix = std.posix;
const net = std.Io.net;
const message = @import("message.zig");
const socket = @import("socket.zig");

const Handle = net.Socket.Handle;

/// A path's room in the system's address.
const room = @typeInfo(@FieldType(posix.sockaddr.un, "path")).array.len;
const path_at = @offsetOf(posix.sockaddr.un, "path");

/// std's names for what a path can be refused with.
pub const BindError = net.UnixAddress.ListenError || error{ NameTooLong, SocketModeUnsupported, ProtocolUnsupportedBySystem, ProtocolUnsupportedByAddressFamily };

/// Why a datagram did not go. `WouldBlock`: the other socket's queue is full,
/// or this one's. `ConnectionRefused`: nobody is bound at the path any more.
/// `SocketModeUnsupported`: the socket there is not a datagram one.
pub const SendError = error{
    WouldBlock,
    FileNotFound,
    NotDir,
    SymLinkLoop,
    NameTooLong,
    ConnectionRefused,
    AccessDenied,
    SocketModeUnsupported,
    MessageOversize,
    SystemResources,
    Unexpected,
};

pub const ReceiveError = error{ SystemResources, Unexpected };

pub const Received = struct {
    /// Bytes of the datagram written into the caller's; 0 is an empty one, as
    /// no datagram ends a socket.
    data_len: usize,
    /// The datagram was longer than its room, and the rest is lost.
    truncated: bool,
    /// Bytes of control data written into the caller's room.
    control_len: usize,
    /// The control data was more than its room, and was cut.
    control_truncated: bool,
    /// `from`'s bytes; not to be read past `path_len`.
    path: [room]u8,
    path_len: usize,

    /// The path the sender is bound to, in this result's own bytes, which a
    /// reply goes to; null for a sender with none.
    pub fn from(r: *const Received) ?net.UnixAddress {
        return if (r.path_len == 0) null else .{ .path = r.path[0..r.path_len] };
    }
};

/// `address` as the system takes it, and its length: a path with the zero that
/// ends it, an abstract name (Linux) as long as it is. An empty path is the
/// family alone, for which Linux finds a free abstract name.
fn told(address: *const net.UnixAddress, storage: *posix.sockaddr.un) error{NameTooLong}!posix.socklen_t {
    if (!socket.unixPathFits(address.path)) return error.NameTooLong;
    storage.* = .{ .path = @splat(0) };
    @memcpy(storage.path[0..address.path.len], address.path);
    const end: usize = if (address.isAbstract()) 0 else 1;
    return @intCast(path_at + address.path.len + end);
}

pub fn bind(handle: Handle, address: *const net.UnixAddress) BindError!void {
    if (builtin.target.os.tag == .windows) aegis.assert.never("Windows has no Unix datagram socket to bind");
    var storage: posix.sockaddr.un = undefined;
    const len = try told(address, &storage);
    while (true) switch (posix.errno(posix.system.bind(handle, @ptrCast(&storage), len))) { // safe: a Unix address is a socket address, its length given
        .SUCCESS => return,
        .INTR => {},
        .ACCES => return error.AccessDenied,
        .PERM => return error.PermissionDenied,
        .ADDRINUSE => return error.AddressInUse,
        .ADDRNOTAVAIL => return error.AddressUnavailable,
        .AFNOSUPPORT => return error.AddressFamilyUnsupported,
        .NOBUFS, .NOMEM => return error.SystemResources,
        .LOOP => return error.SymLinkLoop,
        .NOENT => return error.FileNotFound,
        .NOTDIR => return error.NotDir,
        .ROFS => return error.ReadOnlyFileSystem,
        .NAMETOOLONG => return error.NameTooLong,
        else => |e| return posix.unexpectedErrno(e),
    };
}

/// One datagram to the socket bound to `to`, whole or not at all.
pub fn send(handle: Handle, to: *const net.UnixAddress, data: []const u8, control: []const u8) SendError!void {
    if (builtin.target.os.tag == .windows) aegis.assert.never("Windows has no Unix datagram socket to send from");
    var storage: posix.sockaddr.un = undefined;
    const len = try told(to, &storage);
    const iovecs: [1]posix.iovec_const = .{.{ .base = data.ptr, .len = data.len }};
    const msg: posix.msghdr_const = .{
        .name = @ptrCast(&storage), // safe: a Unix address is a socket address, its length given
        .namelen = len,
        .iov = &iovecs,
        .iovlen = 1,
        .control = if (control.len == 0) null else control.ptr,
        .controllen = @intCast(control.len),
        .flags = 0,
    };
    // Darwin and the BSDs refuse a full queue at once whatever the flags, and
    // under `MSG_DONTWAIT` also a send made while another thread's is on its way.
    const dont_wait: u32 = if (socket.called_by_mode) 0 else posix.MSG.DONTWAIT;
    while (true) switch (posix.errno(posix.system.sendmsg(handle, &msg, dont_wait | message.no_signal))) {
        .SUCCESS => return,
        .INTR => {},
        else => |e| return refused(e),
    };
}

fn refused(e: posix.E) SendError {
    return switch (e) {
        .AGAIN => error.WouldBlock,
        // Linux's own memory; on Darwin and the BSDs the other socket's full
        // queue, which they have no other word for.
        .NOBUFS => if (builtin.target.os.tag == .linux) error.SystemResources else error.WouldBlock,
        .NOMEM => error.SystemResources,
        .NOENT => error.FileNotFound,
        .NOTDIR => error.NotDir,
        .LOOP => error.SymLinkLoop,
        .NAMETOOLONG => error.NameTooLong,
        // `EPIPE`: the socket there is shut for receiving.
        .CONNREFUSED, .CONNRESET, .PIPE => error.ConnectionRefused,
        .ACCES, .PERM => error.AccessDenied,
        .PROTOTYPE => error.SocketModeUnsupported,
        .MSGSIZE => error.MessageOversize,
        else => posix.unexpectedErrno(e),
    };
}

/// The datagram that waits, cut to `data`; null for none.
pub fn receive(handle: Handle, data: []u8, control: []u8) ReceiveError!?Received {
    if (builtin.target.os.tag == .windows) aegis.assert.never("Windows has no Unix datagram socket to receive on");
    var storage: posix.sockaddr.un = .{ .path = @splat(0) };
    var iovecs: [1]posix.iovec = .{.{ .base = data.ptr, .len = data.len }};
    while (true) {
        var msg: posix.msghdr = .{
            .name = @ptrCast(&storage), // safe: a Unix address is a socket address, its room given
            .namelen = @sizeOf(posix.sockaddr.un),
            .iov = &iovecs,
            .iovlen = 1,
            .control = if (control.len == 0) null else control.ptr,
            .controllen = @intCast(control.len),
            .flags = 0,
        };
        const rc = posix.system.recvmsg(handle, &msg, posix.MSG.DONTWAIT | message.close_on_exec);
        switch (posix.errno(rc)) {
            .SUCCESS => return .{
                .data_len = @intCast(rc),
                .truncated = msg.flags & posix.MSG.TRUNC != 0,
                .control_len = if (control.len == 0) 0 else @intCast(msg.controllen),
                .control_truncated = msg.flags & posix.MSG.CTRUNC != 0,
                .path = storage.path,
                .path_len = pathLen(&storage.path, msg.namelen),
            },
            .INTR => {},
            .AGAIN => return null,
            .NOBUFS, .NOMEM => return error.SystemResources,
            else => |e| return posix.unexpectedErrno(e),
        }
    }
}

/// How much of `path` the system's address of `len` bytes names: up to the
/// zero that ends it, or an abstract name whole.
fn pathLen(path: *const [room]u8, len: usize) usize {
    const said = @min(len -| path_at, room);
    if (said == 0) return 0;
    if (path[0] == 0) return if (builtin.target.os.tag == .linux) said else 0;
    return std.mem.findScalar(u8, path[0..said], 0) orelse said;
}

test "an address the system wrote is read to its zero, and never past the room" {
    var path: [room]u8 = @splat('a');
    try std.testing.expectEqual(@as(usize, 0), pathLen(&path, 0));
    try std.testing.expectEqual(@as(usize, 0), pathLen(&path, path_at));
    try std.testing.expectEqual(@as(usize, room), pathLen(&path, path_at + room + 1));
    path[3] = 0;
    try std.testing.expectEqual(@as(usize, 3), pathLen(&path, path_at + 9));
    path[0] = 0;
    const abstract: usize = if (builtin.target.os.tag == .linux) 9 else 0;
    try std.testing.expectEqual(abstract, pathLen(&path, path_at + 9));
}
