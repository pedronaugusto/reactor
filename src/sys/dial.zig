//! The raw calls around a bound connection. Network policy stays in the
//! caller; these only bind and finish a nonblocking connect.
const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const windows = std.os.windows;
const net = Io.net;

pub const Error = net.IpAddress.ConnectError;

/// Binds the socket's own end to `address`, its refusals as a connect
/// names them: a port taken, or none free, is `AddressUnavailable`.
pub fn bind(socket: net.Socket.Handle, address: *const net.IpAddress) Error!void {
    var storage: Io.Threaded.PosixAddress = undefined;
    const len = Io.Threaded.addressToPosix(address, &storage);
    while (true) switch (posix.errno(posix.system.bind(socket, &storage.any, len))) {
        .SUCCESS => return,
        .INTR => continue,
        .ACCES, .PERM => return error.AccessDenied,
        .ADDRINUSE, .ADDRNOTAVAIL => return error.AddressUnavailable,
        .AFNOSUPPORT => return error.AddressFamilyUnsupported,
        .NOBUFS, .NOMEM => return error.SystemResources,
        else => |err| return posix.unexpectedErrno(err),
    };
}

/// True if connected now; false if the writable wait must finish it.
pub fn start(socket: net.Socket.Handle, address: *const net.IpAddress) Error!bool {
    var storage: Io.Threaded.PosixAddress = undefined;
    const len = Io.Threaded.addressToPosix(address, &storage);
    return switch (posix.errno(posix.system.connect(socket, &storage.any, len))) {
        .SUCCESS => true,
        .INPROGRESS, .INTR, .AGAIN => false,
        else => |err| refusedPosix(err),
    };
}

pub fn finish(socket: net.Socket.Handle) Error!void {
    var value: i32 = 0;
    var len: posix.socklen_t = @sizeOf(i32);
    while (true) switch (posix.errno(posix.system.getsockopt(socket, posix.SOL.SOCKET, posix.SO.ERROR, std.mem.asBytes(&value), &len))) { // SO_ERROR writes one int
        .SUCCESS => break,
        .INTR => continue,
        else => return error.Unexpected,
    };
    if (value != 0) return refusedPosix(@fromBackingInt(@as(u16, @intCast(value))));
}

/// Why a connect to an address of the internet failed, on POSIX: the one
/// table for the backends' connects and the ones here. A firewall's refusal
/// (`EPERM`) is `AccessDenied`.
pub fn refusedPosix(e: posix.E) Error {
    return switch (e) {
        // A fixed local port already connected to this peer: `ADDRINUSE` on
        // Darwin and the BSDs, `ADDRNOTAVAIL` on Linux.
        .ADDRINUSE, .ADDRNOTAVAIL => error.AddressUnavailable,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .ALREADY => error.ConnectionPending,
        .CONNREFUSED => error.ConnectionRefused,
        .CONNRESET => error.ConnectionResetByPeer,
        .HOSTUNREACH => error.HostUnreachable,
        .NETUNREACH => error.NetworkUnreachable,
        .TIMEDOUT => error.Timeout,
        .ACCES, .PERM => error.AccessDenied,
        .NETDOWN => error.NetworkDown,
        .NOBUFS, .NOMEM => error.SystemResources,
        .BADF, .FAULT, .ISCONN, .NOTSOCK, .PROTOTYPE => Io.Threaded.errnoBug(e),
        else => posix.unexpectedErrno(e),
    };
}

/// The same of a connect to a Unix socket's path, whose own answers come
/// first: std tells its `EPERM` from its `EACCES`.
pub fn refusedUnix(e: posix.E) (Error || net.UnixAddress.ConnectError) {
    return switch (e) {
        .PERM => error.PermissionDenied,
        .LOOP => error.SymLinkLoop,
        .NOENT => error.FileNotFound,
        .NOTDIR => error.NotDir,
        .ROFS => error.ReadOnlyFileSystem,
        else => refusedPosix(e),
    };
}

/// AFD's bound connect; std's device-control cancellation ends it.
pub fn windowsConnect(io: Io, socket: net.Socket.Handle, address: *const net.IpAddress) Error!void {
    var request: extern struct { reserved: [3]usize = @splat(0), address: Io.Threaded.PosixAddress } = .{ .address = undefined };
    const len = Io.Threaded.addressToPosix(address, &request.address);
    const bytes = std.mem.asBytes(&request)[0 .. @offsetOf(@TypeOf(request), "address") + len];
    const result = try io.operate(.{ .device_io_control = .{ .file = .{ .handle = socket, .flags = .{ .nonblocking = true } }, .code = windows.IOCTL.AFD.CONNECT, .in = bytes, .out = &.{} } });
    return switch (result.device_io_control.u.Status) {
        .SUCCESS => {},
        .CANCELLED => error.Canceled,
        else => |status| refused(status),
    };
}

/// Why AFD's connect failed, by the name the same condition has on POSIX:
/// the runtime's connect over IOCP and the one here say it alike.
pub fn refused(status: windows.NTSTATUS) Error {
    return switch (status) {
        .INSUFFICIENT_RESOURCES, .NO_MEMORY => error.SystemResources,
        .CONNECTION_REFUSED => error.ConnectionRefused,
        .CONNECTION_RESET, .REMOTE_DISCONNECT => error.ConnectionResetByPeer,
        .NETWORK_UNREACHABLE => error.NetworkUnreachable,
        .HOST_UNREACHABLE, .PROTOCOL_UNREACHABLE, .PORT_UNREACHABLE => error.HostUnreachable,
        .IO_TIMEOUT => error.Timeout,
        .ADDRESS_ALREADY_ASSOCIATED, .ADDRESS_ALREADY_EXISTS => error.AddressUnavailable,
        .INVALID_ADDRESS, .INVALID_ADDRESS_COMPONENT => error.AddressUnavailable,
        .PROTOCOL_NOT_SUPPORTED => error.AddressFamilyUnsupported,
        .ACCESS_DENIED, .NETWORK_ACCESS_DENIED => error.AccessDenied,
        else => windows.unexpectedStatus(status),
    };
}

pub fn local(io: Io, socket: net.Socket.Handle) Error!net.IpAddress {
    var address: Io.Threaded.PosixAddress = undefined;
    if (builtin.target.os.tag == .windows) {
        const result = try io.operate(.{ .device_io_control = .{ .file = .{ .handle = socket, .flags = .{ .nonblocking = true } }, .code = windows.IOCTL.AFD.GET_ADDRESS, .in = &.{}, .out = std.mem.asBytes(&address) } });
        if (result.device_io_control.u.Status != .SUCCESS) return error.Unexpected;
    } else {
        var len: posix.socklen_t = @sizeOf(Io.Threaded.PosixAddress);
        if (posix.errno(posix.system.getsockname(socket, &address.any, &len)) != .SUCCESS) return error.Unexpected;
    }
    return Io.Threaded.addressFromPosix(&address);
}
