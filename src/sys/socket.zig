//! Making a socket and naming its end: the plain calls reactor's evented
//! connect needs around the kernel's asynchronous one. On Windows a socket
//! is an AFD endpoint, bound before it connects, as std binds it. Errors
//! are std's, as `Io.Threaded` reports them.
const builtin = @import("builtin");
const std = @import("std");
const posix = std.posix;
const Io = std.Io;
const net = Io.net;
const Threaded = Io.Threaded;
const windows = std.os.windows;
const ws2_32 = windows.ws2_32;
const afd = @import("afd.zig");
const aegis = @import("aegis");
const sys_windows = @import("windows.zig");
const sys_options = @import("options.zig");

const is_windows = builtin.target.os.tag == .windows;

pub const Handle = net.Socket.Handle;

pub const OpenError = error{
    AccessDenied,
    AddressUnavailable,
    AddressFamilyUnsupported,
    ProtocolUnsupportedBySystem,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
    SystemResources,
    ProtocolUnsupportedByAddressFamily,
    SocketModeUnsupported,
    Unexpected,
};

/// The mode a socket starts in: a readiness backend connects a socket in
/// non-blocking mode, then puts it back (`setBlocking`).
pub const Start = enum { blocking, nonblocking };

const nonblock_flag: usize = 1 << @bitOffsetOf(posix.O, "NONBLOCK");

/// Whether a send with `MSG_DONTWAIT` returns instead of waiting for room on
/// a socket in blocking mode. Darwin's `send`, `sendto` and `sendmsg` wait
/// anyway (its receives do not): a stream write larger than the free room in
/// the send buffer then holds the calling thread until the peer has read,
/// which on a loop whose reader is another task of that thread is forever.
pub const send_honors_dontwait = !builtin.target.os.tag.isDarwin();

/// Whether a readiness loop puts each socket it calls in non-blocking mode
/// and passes no `MSG_DONTWAIT`: on Darwin and the BSDs. Under the flag their
/// sends and receives answer `EAGAIN` while another thread is in a call on the
/// same socket, with room, bytes or the end there: a send, a receive, or a
/// shutdown, which first tells the end and then empties the socket. No event
/// follows that, as nothing changed. In non-blocking mode they wait for the
/// other call's end alone, and `EAGAIN` says there is no room or nothing to
/// read. A socket the loop connects stays in that mode. Linux's calls wait for
/// each other under the flag too.
pub const called_by_mode = builtin.target.os.tag != .linux;

/// A socket of `family`, close-on-exec, and on Darwin and the BSDs one that
/// never raises `SIGPIPE`, whichever call writes to it: Darwin's sends have
/// no `MSG_NOSIGNAL`.
pub fn open(family: posix.sa_family_t, mode: net.Socket.Mode, protocol: ?net.Protocol, start: Start) OpenError!Handle {
    if (is_windows) return openWindows(family, mode, protocol);
    const kind, const proto = Threaded.posixSocketModeProtocol(family, mode, protocol) catch |err| return switch (err) {
        error.SocketModeUnsupported => error.SocketModeUnsupported,
        error.ProtocolUnsupportedByAddressFamily => error.ProtocolUnsupportedByAddressFamily,
        else => error.Unexpected,
    };
    // Darwin takes no flags with the type: they are set after.
    const nonblock: u32 = if (start == .nonblocking) posix.SOCK.NONBLOCK else 0;
    const flags: u32 = if (Threaded.socket_flags_unsupported) 0 else posix.SOCK.CLOEXEC | nonblock;
    while (true) {
        const rc = posix.system.socket(family, kind | flags, proto);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                const fd: posix.socket_t = @intCast(rc);
                errdefer close(fd);
                if (Threaded.socket_flags_unsupported) try setCloexec(fd);
                if (@hasDecl(posix.SO, "NOSIGPIPE")) {
                    const on: c_int = 1;
                    if (posix.errno(posix.system.setsockopt(fd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, std.mem.asBytes(&on), @sizeOf(c_int))) != .SUCCESS) return error.Unexpected; // the option is an int, its length given
                }
                if (Threaded.socket_flags_unsupported and start == .nonblocking) try setStatusFlags(fd, nonblock_flag);
                return fd;
            },
            .INTR => continue,
            .AFNOSUPPORT => return error.AddressFamilyUnsupported,
            .INVAL => return error.ProtocolUnsupportedBySystem,
            .MFILE => return error.ProcessFdQuotaExceeded,
            .NFILE => return error.SystemFdQuotaExceeded,
            .NOBUFS, .NOMEM => return error.SystemResources,
            .PROTONOSUPPORT => return error.ProtocolUnsupportedByAddressFamily,
            .PROTOTYPE => return error.SocketModeUnsupported,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

/// A fresh socket opened `.nonblocking` back in blocking mode: its status
/// flags held nothing else.
pub fn setBlocking(fd: posix.socket_t) error{Unexpected}!void {
    if (comptime is_windows) unreachable; // unreachable: status flags are POSIX only
    return setStatusFlags(fd, 0);
}

fn setStatusFlags(fd: posix.fd_t, flags: usize) error{Unexpected}!void {
    while (true) switch (posix.errno(posix.system.fcntl(fd, posix.F.SETFL, flags))) {
        .SUCCESS => return,
        .INTR => continue,
        else => |err| return posix.unexpectedErrno(err),
    };
}

fn setCloexec(fd: posix.fd_t) error{Unexpected}!void {
    while (true) switch (posix.errno(posix.system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC)))) {
        .SUCCESS => return,
        .INTR => continue,
        else => |err| return posix.unexpectedErrno(err),
    };
}

fn openWindows(family: posix.sa_family_t, mode: net.Socket.Mode, protocol: ?net.Protocol) OpenError!Handle {
    const handle = afd.open(family, mode, protocol) catch |err| return switch (err) {
        error.OptionUnsupported => error.SocketModeUnsupported,
        else => |e| e,
    };
    errdefer close(handle);
    // Ephemeral port reuse is a connection's option: AFD refuses it on a
    // datagram endpoint (`STATUS_INVALID_PARAMETER`). std sets it on every
    // socket, so its UDP connect always fails; this one sets it on streams.
    if (mode == .stream) afd.setOption(handle, ws2_32.SOL.SOCKET, ws2_32.SO.REUSE_UNICASTPORT, @as(u32, 1)) catch |err| return switch (err) {
        error.SystemResources => error.SystemResources,
        error.Unexpected => error.Unexpected,
    };
    const unspecified: net.IpAddress = if (family == ws2_32.AF.INET6) .{ .ip6 = .unspecified(0) } else .{ .ip4 = .unspecified(0) };
    _ = afd.bind(handle, &unspecified, .of(&unspecified, false)) catch |err| return switch (err) {
        error.AccessDenied => error.AccessDenied,
        // Any port taken: what POSIX names a connect that finds no free
        // local port.
        error.AddressInUse, error.AddressUnavailable => error.AddressUnavailable,
        error.SystemResources => error.SystemResources,
        error.Unexpected => error.Unexpected,
    };
    return handle;
}

/// A stream socket listening at `address`, on Windows, made as std 0.17's
/// `netListenIp` makes it with the bind's refusals named (`afd.bind`),
/// where std's report all but one of them `Unexpected`.
pub fn listenIp(address: *const net.IpAddress, options: net.IpAddress.ListenOptions) net.IpAddress.ListenError!net.Socket {
    if (comptime !is_windows) unreachable; // unreachable: elsewhere the slot is std's, whose errors are named
    const handle = try afd.open(Threaded.posixAddressFamily(address), options.mode, options.protocol);
    errdefer close(handle);
    if (options.reuse_address) try afd.setOption(handle, ws2_32.SOL.SOCKET, ws2_32.SO.REUSEADDR, @as(u32, 1));
    const bound = try afd.bind(handle, address, .of(address, options.reuse_address));
    try afd.listen(handle, options.kernel_backlog);
    return .{ .handle = handle, .address = bound };
}

/// Binds the stream socket `fd` to `address` and starts it listening,
/// `backlog` connections held by the kernel; POSIX. Returns the address
/// bound. The errors are std's, as its `netListenIp` names them.
pub fn bindListen(fd: Handle, address: *const net.IpAddress, backlog: u31) net.IpAddress.ListenError!net.IpAddress {
    if (comptime is_windows) unreachable; // unreachable: AFD listens by `afd.bind` and `afd.listen`
    try bindTo(fd, address);
    while (true) switch (posix.errno(posix.system.listen(fd, backlog))) {
        .SUCCESS => break,
        .INTR => continue,
        .ADDRINUSE => return error.AddressInUse,
        .OPNOTSUPP => return error.SocketModeUnsupported,
        else => |err| return posix.unexpectedErrno(err),
    };
    return localAddress(fd);
}

/// Binds the datagram socket `fd` to `address`; POSIX. Returns the address
/// bound.
pub fn bindDatagram(fd: Handle, address: *const net.IpAddress) net.IpAddress.BindError!net.IpAddress {
    if (comptime is_windows) unreachable; // unreachable: AFD binds by `afd.bind`
    try bindTo(fd, address);
    return localAddress(fd);
}

/// The errors are std's, as its `posixBind` names them.
fn bindTo(fd: Handle, address: *const net.IpAddress) error{ AccessDenied, AddressInUse, AddressUnavailable, AddressFamilyUnsupported, SystemResources, Unexpected }!void {
    var storage: Threaded.PosixAddress = undefined;
    const len = Threaded.addressToPosix(address, &storage);
    while (true) switch (posix.errno(posix.system.bind(fd, &storage.any, len))) {
        .SUCCESS => return,
        .INTR => continue,
        .ACCES, .PERM => return error.AccessDenied,
        .ADDRINUSE => return error.AddressInUse,
        .ADDRNOTAVAIL => return error.AddressUnavailable,
        .AFNOSUPPORT => return error.AddressFamilyUnsupported,
        .NOBUFS, .NOMEM => return error.SystemResources,
        else => |err| return posix.unexpectedErrno(err),
    };
}

/// A socket bound to `address`, on Windows, made as std 0.17's `netBindIp`
/// makes it with the bind's refusals named.
pub fn bindIp(address: *const net.IpAddress, options: net.IpAddress.BindOptions) net.IpAddress.BindError!net.Socket {
    if (comptime !is_windows) unreachable; // unreachable: elsewhere the slot is std's, whose errors are named
    const handle = try afd.open(Threaded.posixAddressFamily(address), options.mode, options.protocol);
    errdefer close(handle);
    // std's own drops it, unsaid (Zig 0.17.1).
    if (options.ip6_only) |on| try sys_options.set(handle, sys_options.ip6_only, @intFromBool(on));
    const bound = try afd.bind(handle, address, .of(address, false));
    if (options.allow_broadcast) try afd.setOption(handle, ws2_32.SOL.SOCKET, ws2_32.SO.BROADCAST, @as(u32, 1));
    return .{ .handle = handle, .address = bound };
}

pub const OpenUnixError = OpenError || error{FileNotFound};

/// Whether `path` fits a socket address with the zero that ends it. std's
/// `UnixAddress.max_len` is Linux's 108 on every POSIX system, where macOS
/// and the BSDs hold 104; on Windows it is the longest path the system opens,
/// where Winsock's address, which a connect takes, holds 108.
pub fn unixPathFits(path: []const u8) bool {
    return path.len < @typeInfo(@FieldType(posix.sockaddr.un, "path")).array.len;
}

/// A Unix stream socket to connect to `address`: POSIX's. On Windows the
/// runtime connects one through Winsock (`winsock/unix.zig`), the system
/// refusing an AF_UNIX endpoint AFD is driven for directly. A path that
/// does not fit a socket address is `FileNotFound`, as on Windows: std's
/// `ConnectError` has no name for it, and the path cut to fit would name
/// another.
pub fn openUnix(address: *const net.UnixAddress, start: Start) OpenUnixError!Handle {
    if (!unixPathFits(address.path)) return error.FileNotFound;
    if (is_windows) aegis.assert.never("a Unix socket on Windows is Winsock's: unix/windows.connectUnix");
    return open(posix.AF.UNIX, .stream, null, start);
}

/// The address the socket's own end is bound to.
pub fn localAddress(fd: Handle) error{ SystemResources, Unexpected }!net.IpAddress {
    var storage: Threaded.PosixAddress = undefined;
    if (is_windows) return switch (afd.control(fd, windows.IOCTL.AFD.GET_ADDRESS, &.{}, std.mem.asBytes(&storage))) {
        .SUCCESS => Threaded.addressFromPosix(&storage),
        .INSUFFICIENT_RESOURCES, .NO_MEMORY => error.SystemResources,
        else => |status| windows.unexpectedStatus(status),
    };
    var len: posix.socklen_t = @sizeOf(Threaded.PosixAddress);
    while (true) switch (posix.errno(posix.system.getsockname(fd, &storage.any, &len))) {
        .SUCCESS => return Threaded.addressFromPosix(&storage),
        .INTR => continue,
        .NOBUFS => return error.SystemResources,
        else => |err| return posix.unexpectedErrno(err),
    };
}

/// Whether the socket is a Unix one, by its own address; null where the
/// system does not say.
pub fn isUnix(fd: Handle) ?bool {
    if (is_windows) return if (afd.familyOf(fd)) |family| family == windows.ws2_32.AF.UNIX else null;
    var storage: Threaded.PosixAddress = undefined;
    var len: posix.socklen_t = @sizeOf(Threaded.PosixAddress);
    while (true) switch (posix.errno(posix.system.getsockname(fd, &storage.any, &len))) {
        .SUCCESS => return storage.any.family == posix.AF.UNIX,
        .INTR => continue,
        else => return null,
    };
}

/// Closes the socket; on Windows forgetting its port binding first.
pub fn close(fd: Handle) void {
    if (is_windows) return sys_windows.close(fd);
    _ = posix.system.close(fd);
}

/// The connection shut down both ways, as `Io.Threaded` shuts one down, with an
/// answer it leaves unnamed named (`shutdownAnswer`). POSIX's: Windows's is AFD's
/// partial disconnect.
///
/// Darwin (27.2) answers `ENOTCONN` to a shutdown both ways of a connection
/// whose other end has shut its sending side, and leaves this end's open, with
/// a write on it waiting. So after that answer, on every system, each way is
/// shut alone: where there is no connection it changes nothing.
pub fn shutdown(fd: Handle) net.ShutdownError!void {
    const answer = shut(fd, posix.SHUT.RDWR);
    if (answer != .NOTCONN) return shutdownAnswer(answer);
    _ = shut(fd, posix.SHUT.RD); // refused: a side already shut, which no read waits on
    return shutdownAnswer(shut(fd, posix.SHUT.WR));
}

fn shut(fd: Handle, how: i32) posix.E {
    while (true) {
        const answer = posix.errno(posix.system.shutdown(fd, how));
        if (answer != .INTR) return answer;
    }
}

/// The connection shut down as `how` says, the system's refusals named.
pub fn shutdownHow(fd: Handle, how: net.ShutdownHow) net.ShutdownError!void {
    if (is_windows) return afd.shutdown(fd, how);
    return switch (how) {
        .recv => shutdownAnswer(shut(fd, posix.SHUT.RD)),
        .send => shutdownAnswer(shut(fd, posix.SHUT.WR)),
        .both => shutdown(fd),
    };
}

/// What a shutdown's answer says. FreeBSD's TCP answers `ECONNRESET` where a
/// reset drops the connection after the socket was found connected and before
/// the protocol shuts it down (`tcp_usr_shutdown`), which std reports as
/// `Unexpected` (Zig 0.17.1); the reset has ended every wait on it.
fn shutdownAnswer(answer: posix.E) net.ShutdownError!void {
    return switch (answer) {
        .SUCCESS => {},
        .CONNRESET => error.ConnectionResetByPeer,
        .NOTCONN => error.SocketUnconnected,
        .NOBUFS => error.SystemResources,
        else => posix.unexpectedErrno(answer),
    };
}

test "a shutdown's answers keep their names, a reset among them" {
    if (comptime is_windows) return error.SkipZigTest;
    try std.testing.expectEqual({}, shutdownAnswer(.SUCCESS));
    try std.testing.expectError(error.ConnectionResetByPeer, shutdownAnswer(.CONNRESET));
    try std.testing.expectError(error.SocketUnconnected, shutdownAnswer(.NOTCONN));
    try std.testing.expectError(error.SystemResources, shutdownAnswer(.NOBUFS));
}

/// What a look at a socket found: nothing waiting, bytes, or its end.
pub const Look = enum { idle, readable, closed };

/// A look at `fd` that neither waits nor takes anything: one `recv` with
/// `MSG_PEEK` and `MSG_DONTWAIT`. POSIX's: Windows and WASI have no such
/// call.
pub fn peek(fd: Handle) Look {
    var byte: [1]u8 = undefined;
    while (true) {
        // recvfrom(2) writes the peeked byte; only its count is read
        const rc = posix.system.recvfrom(fd, &byte, byte.len, posix.MSG.PEEK | posix.MSG.DONTWAIT, null, null);
        switch (posix.errno(rc)) {
            .SUCCESS => return if (rc == 0) .closed else .readable,
            .AGAIN => return .idle,
            .INTR => continue,
            else => return .closed,
        }
    }
}
