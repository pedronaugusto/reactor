//! Winsock started, and a socket made through it: for what the system does
//! for a socket Winsock knows and refuses one opened by AFD directly, a Unix
//! socket's connect (`unix_windows.zig`) and messages with control data
//! (`message_windows.zig`). The handle is AFD's like any other: it is read,
//! written, bound to a port and closed as one.
const std = @import("std");
const aegis = @import("aegis");
const windows = std.os.windows;

pub const Socket = windows.HANDLE;

const invalid_socket: Socket = @ptrFromInt(std.math.maxInt(usize)); // safe: INVALID_SOCKET, a number no handle has

extern "ws2_32" fn WSAStartup(version: u16, data: *anyopaque) callconv(.winapi) c_int;
extern "ws2_32" fn WSASocketW(family: c_int, kind: c_int, protocol: c_int, info: ?*anyopaque, group: u32, flags: u32) callconv(.winapi) Socket;
extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
extern "ws2_32" fn closesocket(s: Socket) callconv(.winapi) c_int;

/// `WSASocketW`'s flags: a socket as `socket` makes one, but no process this
/// one starts inherits it, as none does any other socket of reactor's or
/// std's. A child that did would keep the connection open past its close.
const overlapped: u32 = 0x01; // WSA_FLAG_OVERLAPPED
const no_handle_inherit: u32 = 0x80; // WSA_FLAG_NO_HANDLE_INHERIT

/// Winsock started once for the process and left running: a socket made
/// here outlives the call, and `WSACleanup` would reset it.
var started: aegis.Atomic(enum(u8) { no, yes }) = .init(.no);

fn start() error{SystemResources}!void {
    if (started.load(.acquire) == .yes) return;
    var data: [512]u8 align(8) = undefined;
    if (WSAStartup(0x202, &data) != 0) return error.SystemResources;
    // A second start from a racing thread only counts Winsock up once more.
    started.store(.yes, .release);
}

pub const OpenError = error{ AddressFamilyUnsupported, ProtocolUnsupportedByAddressFamily, SocketModeUnsupported, ProcessFdQuotaExceeded, SystemResources, Unexpected };

/// A socket of Winsock's, for overlapped calls and bound to nothing. The
/// caller closes it: by `close` where the call that made it fails, else as
/// any socket is closed.
pub fn open(family: c_int, kind: c_int, protocol: c_int) OpenError!Socket {
    try start();
    const handle = WSASocketW(family, kind, protocol, null, 0, overlapped | no_handle_inherit);
    if (handle != invalid_socket) return handle;
    return switch (lastError()) {
        10047 => error.AddressFamilyUnsupported, // WSAEAFNOSUPPORT
        10041, 10043 => error.ProtocolUnsupportedByAddressFamily, // WSAEPROTOTYPE, WSAEPROTONOSUPPORT
        10044 => error.SocketModeUnsupported, // WSAESOCKTNOSUPPORT
        10024 => error.ProcessFdQuotaExceeded, // WSAEMFILE
        10055 => error.SystemResources, // WSAENOBUFS
        else => error.Unexpected,
    };
}

/// Closes a socket nothing has used yet, Winsock's record of it too.
pub fn close(handle: Socket) void {
    _ = closesocket(handle); // it fails for no socket of `open`'s
}

/// Why the last call of Winsock's on this thread failed.
pub fn lastError() c_int {
    return WSAGetLastError();
}
