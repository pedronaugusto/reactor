//! A datagram with its control data, on Windows: `WSASendMsg` and
//! `WSARecvMsg`, on a socket made through Winsock, which alone they take
//! (`open`). Their documentation is Winsock's; AFD's requests behind them
//! have none.
//!
//! Each call is one of the completion port's requests like AFD's own. An
//! `OVERLAPPED` begins with the status block the kernel writes, and with no
//! event in it Winsock hands its address to the driver as the request's
//! context: so the port's entry, a cancel and the outcome are found as any
//! other request's are, given a status block that is the head of an
//! `Overlapped`.
const std = @import("std");
const aegis = @import("aegis");
const winsock = @import("../winsock.zig");
const Io = std.Io;
const net = Io.net;
const windows = std.os.windows;
const ws2_32 = windows.ws2_32;
const Threaded = Io.Threaded;
const Status = windows.NTSTATUS;

pub const Socket = winsock.Socket;

extern "ws2_32" fn bind(s: Socket, name: *const anyopaque, len: c_int) callconv(.winapi) c_int;
extern "ws2_32" fn setsockopt(s: Socket, level: c_int, name: c_int, value: *const anyopaque, len: c_int) callconv(.winapi) c_int;
extern "ws2_32" fn getsockopt(s: Socket, level: c_int, name: c_int, value: *anyopaque, len: *c_int) callconv(.winapi) c_int;
extern "ws2_32" fn WSAIoctl(s: Socket, code: u32, in: ?*const anyopaque, in_len: u32, out: ?*anyopaque, out_len: u32, returned: *u32, overlapped: ?*Overlapped, routine: ?*const anyopaque) callconv(.winapi) c_int;
extern "ws2_32" fn WSASendMsg(s: Socket, message: *const Message, flags: u32, sent: ?*u32, overlapped: *Overlapped, routine: ?*const anyopaque) callconv(.winapi) c_int;
const WSARecvMsg = fn (s: Socket, message: *Message, received: ?*u32, overlapped: *Overlapped, routine: ?*const anyopaque) callconv(.winapi) c_int;

/// `OVERLAPPED`: the status block, an offset sockets have no use for, and
/// no event.
pub const Overlapped = extern struct {
    iosb: windows.IO_STATUS_BLOCK = undefined,
    offset: u64 = 0,
    event: ?windows.HANDLE = null,
};

/// `WSABUF`, whose bytes a receive writes.
pub const Buffer = windows.AFD.WSABUF(.@"var");

/// `WSAMSG`. It and what it points at stay in place until the call ends: the
/// kernel writes the address, the control data's length and the flags then.
pub const Message = extern struct {
    name: *anyopaque,
    name_len: c_int,
    buffers: *Buffer,
    count: u32 = 1,
    control: Buffer,
    flags: u32 = 0,
};

const flag_peek: u32 = 0x2; // MSG_PEEK
/// The bytes did not fit (`MSG_TRUNC`), or the control data (`MSG_CTRUNC`).
pub const flag_truncated: u32 = 0x100;
pub const flag_control_truncated: u32 = 0x200;

/// `WSARecvMsg`, which `ws2_32` exports to nobody: asked of the first socket
/// made here. Null while there is none.
var receiver: aegis.Atomic(?*const WSARecvMsg) = .init(null);

pub const OpenError = winsock.OpenError || error{OptionUnsupported};

/// A socket whose messages carry control data, bound to nothing.
pub fn open(family: std.posix.sa_family_t, mode: net.Socket.Mode, protocol: ?net.Protocol) OpenError!Socket {
    const kind, const proto = try Threaded.posixSocketModeProtocol(family, mode, protocol);
    const handle = try winsock.open(family, @bitCast(kind), @bitCast(proto));
    errdefer winsock.close(handle);
    if (receiver.load(.acquire) == null) receiver.store(try findReceiver(handle), .release);
    return handle;
}

fn findReceiver(handle: Socket) error{SocketModeUnsupported}!*const WSARecvMsg {
    const get_extension: u32 = 0xC8000006; // SIO_GET_EXTENSION_FUNCTION_POINTER
    // WSAID_WSARECVMSG, a GUID as it lies in memory.
    const id: extern struct { a: u32, b: u16, c: u16, d: [8]u8 } = .{ .a = 0xf689d7c8, .b = 0x6f1f, .c = 0x436b, .d = .{ 0x8a, 0x53, 0xe5, 0x4f, 0xe3, 0x51, 0xc3, 0x22 } };
    var found: ?*const WSARecvMsg = null;
    var len: u32 = 0;
    if (WSAIoctl(handle, get_extension, &id, @sizeOf(@TypeOf(id)), @ptrCast(&found), @sizeOf(?*const WSARecvMsg), &len, null, null) != 0) return error.SocketModeUnsupported;
    return found orelse error.SocketModeUnsupported;
}

/// How a socket of `open`'s is bound: what Winsock keeps itself, and a
/// setting made through the driver would not reach.
pub const Bind = struct { share: bool, broadcast: bool };

/// Binds the socket, as `afd.bind` does one of its own, with the same names
/// for the refusals.
pub fn bindTo(handle: Socket, address: *const net.IpAddress, how: Bind) error{ AccessDenied, AddressInUse, AddressUnavailable, OptionUnsupported, SystemResources, Unexpected }!void {
    if (how.share and !set(handle, ws2_32.SOL.SOCKET, ws2_32.SO.REUSEADDR, 1)) return error.OptionUnsupported;
    if (how.broadcast and !set(handle, ws2_32.SOL.SOCKET, ws2_32.SO.BROADCAST, 1)) return error.OptionUnsupported;
    var storage: Threaded.PosixAddress = undefined;
    const len = Threaded.addressToPosix(address, &storage);
    if (bind(handle, &storage, @intCast(len)) == 0) return;
    return switch (winsock.lastError()) {
        10013 => error.AccessDenied, // WSAEACCES
        10048 => error.AddressInUse, // WSAEADDRINUSE
        10049 => error.AddressUnavailable, // WSAEADDRNOTAVAIL
        10055 => error.SystemResources, // WSAENOBUFS
        else => error.Unexpected,
    };
}

/// Sets an option whose value is a DWORD; false where it is refused.
pub fn set(handle: Socket, level: i32, name: u32, value: u32) bool {
    return setsockopt(handle, level, @intCast(name), &value, @sizeOf(u32)) == 0;
}

/// Whether the system has the option `name`, a DWORD.
pub fn has(handle: Socket, level: i32, name: u32) bool {
    var value: u32 = 0;
    var len: c_int = @sizeOf(u32);
    return getsockopt(handle, level, @intCast(name), &value, &len) == 0;
}

/// Asks for the time each datagram is received, taken by the system's own
/// network code (`SIO_TIMESTAMPING`); false where it has none to give.
pub fn timestamps(handle: Socket) bool {
    const timestamping: u32 = 0x980000EB; // SIO_TIMESTAMPING, _WSAIOW(IOC_VENDOR, 235)
    const config: extern struct { flags: u32, sends_buffered: u16 } = .{ .flags = 0x1, .sends_buffered = 0 }; // TIMESTAMPING_FLAG_RX
    var len: u32 = 0;
    return WSAIoctl(handle, timestamping, &config, @sizeOf(@TypeOf(config)), null, 0, &len, null, null) == 0;
}

/// Sends `message`. The status is one of the driver's: a refusal that
/// Winsock names is the driver's status of the same meaning.
pub fn send(handle: Socket, message: *const Message, overlapped: *Overlapped) Status {
    overlapped.* = .{ .iosb = .{ .u = .{ .Status = .SUCCESS }, .Information = 0 } };
    if (WSASendMsg(handle, message, 0, null, overlapped, null) == 0) return .SUCCESS;
    return refused(overlapped);
}

/// Receives into `message`; null where the socket is none of `open`'s, and
/// nothing was asked.
pub fn receive(handle: Socket, message: *Message, peek: bool, overlapped: *Overlapped) ?Status {
    const call = receiver.load(.acquire) orelse return null;
    message.flags = if (peek) flag_peek else 0;
    overlapped.* = .{ .iosb = .{ .u = .{ .Status = .SUCCESS }, .Information = 0 } };
    if (call(handle, message, null, overlapped, null) == 0) return .SUCCESS;
    const status = refused(overlapped);
    return if (status == .INVALID_HANDLE) null else status;
}

/// The status behind a call Winsock failed. After a pending one the kernel
/// may be writing the block, so it is read only for the others: there a
/// warning in it is the driver's own, of a request that ended with one, and
/// an entry follows it.
fn refused(overlapped: *const Overlapped) Status {
    const code = winsock.lastError();
    if (code == 997) return .PENDING; // WSA_IO_PENDING
    const own = overlapped.iosb.u.Status;
    if (@backingInt(own) >> 30 == 0b10) return own;
    return statusOf(code);
}

/// The status AFD's own request ends with where Winsock says `code`, so a
/// message's error is the same with control data and without.
pub fn statusOf(code: c_int) Status {
    return switch (code) {
        995 => .CANCELLED, // WSA_OPERATION_ABORTED
        10013 => .ACCESS_DENIED, // WSAEACCES
        10022 => .INVALID_PARAMETER, // WSAEINVAL
        10038, 10093 => .INVALID_HANDLE, // WSAENOTSOCK, WSANOTINITIALISED: no socket of Winsock's
        10040 => .INVALID_BUFFER_SIZE, // WSAEMSGSIZE
        10045 => .NOT_SUPPORTED, // WSAEOPNOTSUPP
        10047 => .PROTOCOL_NOT_SUPPORTED, // WSAEAFNOSUPPORT
        10049, 10050, 10051 => .NETWORK_UNREACHABLE, // WSAEADDRNOTAVAIL, WSAENETDOWN, WSAENETUNREACH
        10054 => .PORT_UNREACHABLE, // WSAECONNRESET, a datagram's port that nobody has
        10055 => .INSUFFICIENT_RESOURCES, // WSAENOBUFS
        10057 => .INVALID_CONNECTION, // WSAENOTCONN
        10060 => .IO_TIMEOUT, // WSAETIMEDOUT
        10061 => .CONNECTION_REFUSED, // WSAECONNREFUSED
        10065 => .HOST_UNREACHABLE, // WSAEHOSTUNREACH
        else => .UNSUCCESSFUL,
    };
}
