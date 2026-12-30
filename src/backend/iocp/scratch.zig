//! What an IOCP operation keeps while the kernel holds it: where the kernel
//! writes the outcome, and the memory a request is read from or written to
//! after the call.
const std = @import("std");
const windows = std.os.windows;
const Handle = windows.HANDLE;
const Threaded = std.Io.Threaded;

const afd = @import("../../sys/afd.zig");
const message_windows = @import("../../sys/message/windows.zig");

/// What a request's APC context is: where the kernel writes its outcome,
/// and whose request it is. The port's entry hands the context back as it
/// was given, and the request's holder is found from it by its place. The
/// status block is the head of an `OVERLAPPED`, which Winsock's two calls
/// take in place of the block and the context apart.
pub const Status = extern struct {
    overlapped: message_windows.Overlapped = .{},
    owner: Owner,

    pub const Owner = enum(u8) { operation, batch };
};

pub const Scratch = struct {
    /// Where the kernel writes the outcome.
    status: Status = .{ .owner = .operation },
    /// The port of the loop that submitted it, which finishes it: the
    /// loop's own field, so its address tells the loops apart where they
    /// share a host's port.
    owner: *const Handle,
    /// The handle the kernel holds the call on.
    target: Handle = undefined,
    stage: Stage = .main,
    /// A multi-message send: messages sent so far.
    sent: u32 = 0,
    request: Request = .{ .none = {} },
};

pub const Stage = enum(u8) {
    /// One request, whose outcome is the result.
    main,
    /// An accept waiting for a connection.
    listen,
    /// An accept taking the connection the wait reported.
    accept,
    /// A send of several datagrams, one request each.
    send,
    /// A wait packet: an object's signal, or a timer of its own.
    packet,
    /// Readiness of a socket.
    poll,
    /// A Unix socket's receive, which does not wait.
    take,
    /// A Unix socket's wait for the next `take`.
    ready,
};

/// The memory a request is read from or written to after the call.
pub const Request = union {
    none: void,
    receive: Receive(Threaded.max_iovecs_len),
    send: struct { info: windows.AFD.SEND_INFO, buffers: [Threaded.max_iovecs_len]windows.AFD.WSABUF(.@"const"), splat: [Threaded.splat_buffer_size]u8 },
    datagram_in: DatagramIn,
    datagram_out: DatagramOut,
    connect_ip: afd.ConnectInfo(Threaded.PosixAddress),
    accept: struct { response: afd.ListenResponse, info: windows.AFD.ACCEPT_INFO, socket: Handle },
    poll: afd.PollInfo,
    offset: i64,
    packet: struct { packet: Handle, timer: ?Handle },
};

/// A stream's receive into `room` buffers at most, and the poll that waits
/// for a Unix socket's.
pub fn Receive(comptime room: usize) type {
    return struct { info: windows.AFD.RECV_INFO, buffers: [room]windows.AFD.WSABUF(.@"var"), poll: afd.PollInfo };
}

pub const DatagramIn = struct {
    info: windows.AFD.RECV_DATAGRAM_INFO,
    buffer: [1]windows.AFD.WSABUF(.@"var"),
    address: Threaded.PosixAddress,
    address_len: windows.ULONG,
    /// The same request as Winsock takes it, for a receive with room for
    /// control data (`carried`).
    message: message_windows.Message,
    carried: bool,
};

pub const DatagramOut = struct {
    info: windows.AFD.SEND_DATAGRAM_INFO,
    buffer: [1]windows.AFD.WSABUF(.@"const"),
    address: Threaded.PosixAddress,
    /// The same request as Winsock takes it, for a send with control data.
    message: message_windows.Message,
};
