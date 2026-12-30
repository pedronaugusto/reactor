//! A Unix stream socket connected through Winsock, as Git for Windows and
//! every Winsock program connect one: `WSASocketW` and `connect` with the
//! path as given. AFD driven directly (std 0.17's `Io.Threaded`) is refused by
//! the system in ways Winsock is not: the endpoint will not open in a
//! process that has not used AF_UNIX through Winsock, and its unnamed bind
//! fails once a listener is there. The handle is a socket std's streams
//! read, write and close.
const std = @import("std");
const winsock = @import("../winsock.zig");
const ws2_32 = std.os.windows.ws2_32;
const net = std.Io.net;

const Socket = winsock.Socket;

extern "ws2_32" fn connect(s: Socket, name: *const anyopaque, len: c_int) callconv(.winapi) c_int;

/// `address` connected. AF_UNIX through Winsock names a socket file with
/// nothing listening, and a file that is no socket, `WSAECONNREFUSED`, and
/// a directory missing on the way `WSAENETDOWN`, which Git for Windows also
/// takes for no daemon: here `ConnectionRefused` and `FileNotFound`. A path
/// longer than `sockaddr_un` holds is `FileNotFound`, as std names a path it
/// cannot convert.
pub fn connectUnix(address: *const net.UnixAddress) net.UnixAddress.ConnectError!Socket {
    var name: ws2_32.sockaddr.un = .{ .path = @splat(0) };
    if (address.path.len >= name.path.len) return error.FileNotFound;
    @memcpy(name.path[0..address.path.len], address.path);
    const handle = winsock.open(ws2_32.AF.UNIX, ws2_32.SOCK.STREAM, 0) catch |err| return switch (err) {
        error.ProtocolUnsupportedByAddressFamily, error.SocketModeUnsupported => error.Unexpected,
        else => |e| e,
    };
    errdefer winsock.close(handle);
    const len: c_int = @intCast(@offsetOf(ws2_32.sockaddr.un, "path") + address.path.len + 1);
    if (connect(handle, &name, len) != 0) return switch (winsock.lastError()) {
        10061 => error.ConnectionRefused, // WSAECONNREFUSED
        10050 => error.FileNotFound, // WSAENETDOWN
        10013 => error.AccessDenied, // WSAEACCES
        10055 => error.SystemResources, // WSAENOBUFS
        else => error.Unexpected,
    };
    return handle;
}
