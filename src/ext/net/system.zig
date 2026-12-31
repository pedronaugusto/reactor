//! The one door from reactor's networking to the system. Every raw call
//! `ext/net` makes (a socket made, bound or set, a peek, a lookup through
//! the C library, a named pipe made, a send or receive the kernel answers
//! in its own words) is `System.call`, and a `System` is had only from
//! `of`, which asks the `Io` for the seam's hook first: under a hooked `Io`
//! (`reactor.testing`, a simulation's sockets) there is none, and the
//! caller takes the `Io`'s own way or answers that it has none. So the
//! seam's promise, that no raw call runs under a hooked `Io`, holds by the
//! door and not by each entry point remembering to ask.
//!
//! Nothing else in `ext/net` imports `src/sys/` (the import rule in
//! `ci/layers.zig`, but for the runtime's own rings in `receiver/`, reached
//! only on a runtime's task), nor spells a raw call or the door's key (its
//! owned tokens). What `ext/net` needs of the system's words that runs
//! nothing (a constant, a type, a check on a path's length) is named here
//! too, apart from the calls.
const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;
const seam = @import("seam");

const sys_socket = @import("../../sys/socket.zig");
const afd = @import("../../sys/afd.zig");
const dial = @import("../../sys/dial.zig");
const unix_windows = @import("../../sys/winsock/unix.zig");
const getaddrinfo = @import("../../sys/getaddrinfo.zig");
const receive = @import("../../sys/receive.zig");
const options = @import("../../sys/options.zig");
const datagram = @import("../../sys/datagram.zig");
const peer = @import("../../sys/peer.zig");
const unix_datagram = @import("../../sys/unix_datagram.zig");
const message_windows = @import("../../sys/message/windows.zig");
const multicast = @import("../../sys/multicast.zig");
const message = @import("../../sys/message.zig");
const raw = @import("../../sys/raw.zig");
const pipe_windows = @import("../../sys/pipe_windows.zig");
const interfaces = @import("../../sys/interfaces.zig");
const bounded = @import("system/bounded.zig");
const wait = @import("../wait.zig");

/// Leave to make raw calls: had only from `of`, under an `Io` with no hook.
pub const System = struct {
    door_key: Key,

    /// One raw call, `c`, with `args`: what the system function returns.
    pub fn call(_: System, comptime c: Call, args: anytype) Return(c) {
        if (builtin.is_test) if (raw_calls.load(.acquire) == .forbidden) std.debug.panic("reactor: the raw call {t} under a test that forbids raw calls", .{c});
        return @call(.auto, Target(c).function, args);
    }
};

const Key = struct {};

/// Leave to make raw calls on `io`'s sockets: null under a hooked `Io`,
/// whose sockets are not the system's.
pub fn of(io: Io) ?System {
    if (seam.hookOf(io) != null) return null;
    return .{ .door_key = .{} };
}

/// Whether the sockets of `io` are the system's own, so that a program may ask
/// the system itself for what `Io` has no option for, on their handles. Not so
/// under `reactor.testing`, whose handles are a test's or a simulation's numbers:
/// to the system they are nothing, or another file. Any other `Io`'s are taken
/// to be the system's, as reactor's own calls take them.
pub fn hasSystemSockets(io: Io) bool {
    return of(io) != null;
}

/// Thrown by a test that runs reactor under a hooked `Io`: a raw call
/// reached then stops the run, named. One switch for every raw call of
/// reactor's (`sys/raw.zig`), the waits' as the networking's.
pub const raw_calls = &raw.calls;

/// Whether a raw call may run.
pub const RawCalls = raw.Calls;

/// Every raw call `ext/net` makes.
pub const Call = enum {
    socket_open,
    socket_close,
    socket_set_blocking,
    socket_local_address,
    socket_is_unix,
    unix_peer,
    unix_datagram_bind,
    unix_datagram_send,
    unix_datagram_receive,
    socket_bind_listen,
    socket_bind_datagram,
    socket_peek,
    socket_shutdown,
    socket_shutdown_how,
    afd_open,
    afd_bind,
    afd_listen,
    afd_reset,
    dial_bind,
    dial_start,
    dial_finish,
    dial_windows_connect,
    dial_local,
    unix_windows_connect,
    getaddrinfo_lookup,
    receive_now,
    option_set,
    option_linger_none,
    option_interface,
    multicast_member,
    multicast_outgoing,
    interfaces_list,
    message_receive,
    message_send,
    datagram_ask,
    message_windows_open,
    message_windows_bind,
    bounded_operate,
    pipe_create_file,
    pipe_create_named,
    pipe_security_descriptor,
    pipe_local_free,
    last_error,
    wait,
    wait_any,
};

/// The system function behind `c`; only the one asked is analyzed, so a
/// call of another system's is named here and compiled nowhere else.
fn Target(comptime c: Call) type {
    return struct {
        const function = switch (c) {
            .socket_open => sys_socket.open,
            .socket_close => sys_socket.close,
            .socket_set_blocking => sys_socket.setBlocking,
            .socket_local_address => sys_socket.localAddress,
            .socket_is_unix => sys_socket.isUnix,
            .unix_peer => peer.of,
            .unix_datagram_bind => unix_datagram.bind,
            .unix_datagram_send => unix_datagram.send,
            .unix_datagram_receive => unix_datagram.receive,
            .socket_bind_listen => sys_socket.bindListen,
            .socket_bind_datagram => sys_socket.bindDatagram,
            .socket_peek => sys_socket.peek,
            .socket_shutdown => sys_socket.shutdown,
            .socket_shutdown_how => sys_socket.shutdownHow,
            .afd_open => afd.open,
            .afd_bind => afd.bind,
            .afd_listen => afd.listen,
            .afd_reset => afd.reset,
            .dial_bind => dial.bind,
            .dial_start => dial.start,
            .dial_finish => dial.finish,
            .dial_windows_connect => dial.windowsConnect,
            .dial_local => dial.local,
            .unix_windows_connect => unix_windows.connectUnix,
            .getaddrinfo_lookup => getaddrinfo.lookup,
            .receive_now => receive.now,
            .option_set => options.set,
            .option_linger_none => options.lingerNone,
            .option_interface => options.interface,
            .multicast_member => multicast.member,
            .multicast_outgoing => multicast.outgoing,
            .interfaces_list => interfaces.list,
            .message_receive => message.receive,
            .message_send => message.send,
            .datagram_ask => datagram.ask,
            .message_windows_open => message_windows.open,
            .message_windows_bind => message_windows.bindTo,
            .bounded_operate => bounded.operate,
            .pipe_create_file => pipe_windows.CreateFileW,
            .pipe_create_named => pipe_windows.CreateNamedPipeW,
            .pipe_security_descriptor => pipe_windows.ConvertStringSecurityDescriptorToSecurityDescriptorW,
            .pipe_local_free => pipe_windows.LocalFree,
            .last_error => std.os.windows.GetLastError,
            .wait => wait.wait,
            .wait_any => wait.waitAny,
        };
    };
}

fn Return(comptime c: Call) type {
    return @typeInfo(@TypeOf(Target(c).function)).@"fn".return_type.?;
}

// The system's words that run nothing.

/// How a socket reactor makes starts: blocking or not.
pub const SocketStart = sys_socket.Start;
/// Whether a path fits a Unix socket's address here.
pub const unixPathFits = sys_socket.unixPathFits;
/// Whether a readiness loop goes by a socket's mode, and leaves one it
/// connected in non-blocking mode.
pub const called_by_mode = sys_socket.called_by_mode;
/// What a look at a socket found (`socket_peek`).
pub const Look = sys_socket.Look;
/// Whether the C library's lookup is here.
pub const getaddrinfo_available = getaddrinfo.available;
/// Stops a Debug build at a refused abortive disconnect, its status named.
pub const expectDisconnected = afd.expectDisconnected;
/// A bind's port sharing on AFD.
pub const AfdShare = afd.Share;
/// A message's receive and its errors, and the pieces one call fills.
pub const Received = message.Received;
pub const MessageError = message.Error;
pub const max_pieces = message.max_pieces;
/// Who is at a Unix socket's other end.
pub const Peer = peer.Peer;
pub const PeerError = peer.Error;
/// A Unix datagram received, and why its socket's calls failed.
pub const UnixDatagram = unix_datagram.Received;
pub const UnixDatagramBindError = unix_datagram.BindError;
pub const UnixDatagramSendError = unix_datagram.SendError;
pub const UnixDatagramReceiveError = unix_datagram.ReceiveError;
/// The machine's interfaces, and why the system gave none.
pub const Interfaces = interfaces.Interfaces;
pub const Interface = interfaces.Interface;
pub const InterfaceAddress = interfaces.Address;
pub const InterfacesError = interfaces.Error;
/// The control messages datagrams come and go with.
pub const control = datagram.control;
pub const ControlKind = datagram.Kind;
/// Whose calls a datagram socket is asked by.
pub const DatagramWay = datagram.Way;
/// What Winsock is told of a bind of its own.
pub const WinsockBind = message_windows.Bind;
/// A deadline's operation's errors, and a write's first piece.
pub const BoundedError = bounded.Error;
pub const firstChunk = bounded.firstChunk;

/// Why `option_set` set nothing.
pub const OptionError = options.Error;
/// Why `option_interface` or `multicast_outgoing` set nothing.
pub const InterfaceError = options.InterfaceError;
/// What a socket's one interface restricts.
pub const Restricts = options.Restricts;

/// The socket options `option_set` sets, each null where this system has
/// none.
pub const option = struct {
    pub const no_sigpipe = options.no_sigpipe;
    pub const nodelay = options.nodelay;
    pub const keepalive = options.keepalive;
    pub const keep_idle = options.keep_idle;
    pub const keep_interval = options.keep_interval;
    pub const keep_count = options.keep_count;
    pub const send_buffer = options.send_buffer;
    pub const receive_buffer = options.receive_buffer;
    pub const tos = options.tos;
    pub const tclass = options.tclass;
    pub const reuse_address = options.reuse_address;
    pub const reuse_port = options.reuse_port;
    pub const broadcast = options.broadcast;
    pub const ip6_only = options.ip6_only;
    pub const ttl4 = options.ttl4;
    pub const ttl6 = options.ttl6;
    pub const multicast_ttl4 = options.multicast_ttl4;
    pub const multicast_ttl6 = options.multicast_ttl6;
    pub const multicast_loop4 = options.multicast_loop4;
    pub const multicast_loop6 = options.multicast_loop6;
};

/// A named pipe's access, flags, modes and device controls.
pub const pipe = struct {
    pub const generic_read = pipe_windows.generic_read;
    pub const generic_write = pipe_windows.generic_write;
    pub const open_existing = pipe_windows.open_existing;
    pub const file_flag_overlapped = pipe_windows.file_flag_overlapped;
    pub const file_flag_first_pipe_instance = pipe_windows.file_flag_first_pipe_instance;
    pub const security_sqos_present = pipe_windows.security_sqos_present;
    pub const security_anonymous = pipe_windows.security_anonymous;
    pub const pipe_access_duplex = pipe_windows.pipe_access_duplex;
    pub const pipe_type_byte = pipe_windows.pipe_type_byte;
    pub const pipe_readmode_byte = pipe_windows.pipe_readmode_byte;
    pub const pipe_wait = pipe_windows.pipe_wait;
    pub const pipe_reject_remote_clients = pipe_windows.pipe_reject_remote_clients;
    pub const pipe_unlimited_instances = pipe_windows.pipe_unlimited_instances;
    pub const fsctl_pipe_listen = pipe_windows.fsctl_pipe_listen;
    pub const fsctl_pipe_disconnect = pipe_windows.fsctl_pipe_disconnect;
    pub const sddl_revision_1 = pipe_windows.sddl_revision_1;
};

/// What a wait (`wait`, `wait_any`) watches, why one ends, and the wake a
/// record layer's owner signals.
pub const Waitable = wait.Waitable;
pub const WaitError = wait.WaitError;
pub const Wake = wait.Wake;
