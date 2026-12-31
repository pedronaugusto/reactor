//! A datagram socket with what must be asked of it before its bind: its
//! port shared, IPv6 alone, one interface, the socket options, and what is
//! to come with each datagram.
const builtin = @import("builtin");
const std = @import("std");
const options_file = @import("options.zig");
const seam = @import("seam");
const system = @import("system.zig");
const native = @import("../native.zig");
const Io = std.Io;
const net = Io.net;
const owned = @import("owned.zig");

/// std's `BindOptions`, and what it has no word for.
pub const Options = struct {
    mode: net.Socket.Mode = .dgram,
    protocol: ?net.Protocol = null,
    /// Let other sockets that ask for it too be bound to the same address
    /// at the same time, as every hearer of a multicast group on one
    /// machine must. A group's datagram reaches each of them that joined;
    /// one for this machine alone reaches one, and Linux alone spreads
    /// those: elsewhere no system says which.
    share_port: bool = false,
    /// An IPv6 socket's: whether it is without IPv4's traffic. Null leaves
    /// the system's setting. `OptionUnsupported` on an IPv4 one.
    ip6_only: ?bool = null,
    /// Send by this interface alone. On Linux and Windows the socket hears
    /// this one alone too; on macOS it hears every one, so bind the
    /// interface's address where that matters. FreeBSD and NetBSD have no
    /// such restriction: `OptionUnsupported`.
    interface: net.Interface = .none,
    /// Let datagrams out to a broadcast address. Without it one is
    /// `AccessDenied`. On Windows only one with control data is then: the
    /// option is Winsock's own, and the driver, which takes the others,
    /// sends them.
    allow_broadcast: bool = false,
    /// Set before the bind. A refused one fails it, named.
    socket: options_file.Options = .{},

    /// Whether std's bind has all that is asked. Its Windows one drops
    /// `ip6_only`, unsaid (Zig 0.17.1).
    fn plain(o: Options) bool {
        return !o.share_port and o.interface.isNone() and !o.socket.any() and (o.ip6_only == null or builtin.target.os.tag != .windows);
    }
};

pub const Error = net.IpAddress.BindError;

/// A datagram socket at `address`. With nothing asked that std has no word
/// for it is std's `IpAddress.bind` on `io`; else reactor makes the socket,
/// sets what is asked and binds it. Under a hooked `Io` (`reactor.testing`)
/// no system socket is made: the `Io` binds, and the hook is told the rest.
/// The socket is the caller's, closed with `deinit(io)`.
pub fn bind(io: Io, address: *const net.IpAddress, options: Options) Error!owned.Socket {
    const std_options: net.IpAddress.BindOptions = .{ .ip6_only = options.ip6_only, .allow_broadcast = options.allow_broadcast, .mode = options.mode, .protocol = options.protocol };
    if (options.plain()) return .init(try address.bind(io, std_options));
    const sys = system.of(io) orelse {
        const socket = try address.bind(io, std_options);
        tell(io, socket.handle, options, null);
        return .init(socket);
    };
    try io.checkCancel();
    const made = try make(sys, address, options, null, .plain);
    return .init(made.socket);
}

/// What `bindDatagrams` is asked for beside a `bind`, each a wish:
/// `Datagrams.took` says which the system took, and none of them fails the
/// bind. The control messages they come in are `net.control`'s.
pub const DatagramOptions = struct {
    bind: Options = .{},
    /// Each datagram says the ECN mark it came with (`control.received_mark4`,
    /// `received_mark6`).
    marks: bool = false,
    /// Several datagrams of one sender may be read as one, which says how
    /// long each was (`control.coalesced`). Every receive needs room for
    /// 65,535 bytes then, or bytes are cut.
    coalesced: bool = false,
    /// What is sent goes out whole or is refused (`MessageOversize`), never
    /// cut into fragments, by this machine or a router. A protocol that looks
    /// for the longest datagram a path takes asks for it.
    unfragmented: bool = false,
    /// Each datagram says the address and the interface it came to
    /// (`control.local4`, `local6`), which a socket bound to no one address
    /// answers from.
    local_address: bool = false,
    /// Each datagram says when the system had it (`control.time`).
    time: bool = false,
};

pub const DatagramsTook = seam.DatagramsTook;

pub const Datagrams = struct {
    /// The caller's to close, with `deinit(io)`.
    socket: owned.Socket,
    took: DatagramsTook,
};

/// A datagram socket at `address` whose datagrams come with what `options`
/// asks for, from the first on: it is asked before the bind. The bind's own
/// part, `options.bind`, is refused and named as `bind`'s is; the rest the
/// system takes or leaves, and `took` says.
///
/// What comes is read from each message's `control`, given room for it, by
/// `Socket.receiveManyTimeout` or a `net_receive` operation; what does not fit is
/// `flags.ctrunc`. With `took.segments` over 1 a message sent with
/// `control.segment` is cut into that many datagrams at most. A send whose
/// control data the system refuses is `MessageOversize`.
///
/// On Windows control data is a runtime's: on any other `Io` there `took` has
/// `unfragmented` at most. Under a hooked `Io` (`reactor.testing`) the hook is
/// told what is asked, and nothing is taken.
pub fn bindDatagrams(io: Io, address: *const net.IpAddress, options: DatagramOptions) Error!Datagrams {
    const asks: seam.DatagramAsks = .{ .marks = options.marks, .coalesced = options.coalesced, .unfragmented = options.unfragmented, .local_address = options.local_address, .time = options.time };
    const sys = system.of(io) orelse {
        const socket = try address.bind(io, .{ .ip6_only = options.bind.ip6_only, .allow_broadcast = options.bind.allow_broadcast, .mode = options.bind.mode, .protocol = options.bind.protocol });
        tell(io, socket.handle, options.bind, asks);
        return .{ .socket = .init(socket), .took = .{} };
    };
    try io.checkCancel();
    const made = try make(sys, address, options.bind, asks, if (carriesByWinsock(io)) .winsock else .plain);
    return .{ .socket = .init(made.socket), .took = made.took };
}

/// Whether a socket is to be Winsock's for its messages to carry control
/// data: on Windows, where `io` is a runtime, whose port takes Winsock's
/// calls. std's `Io.Threaded` has none that carries any.
fn carriesByWinsock(io: Io) bool {
    if (builtin.target.os.tag != .windows) return false;
    const core = native.runtimeOf(io) orelse return false;
    return core.backendKind() == .iocp;
}

/// What a hooked `Io` is told of a socket its base bound.
fn tell(io: Io, handle: net.Socket.Handle, options: Options, asks: ?seam.DatagramAsks) void {
    const hook = seam.hookOf(io).?; // no system is had only under a hooked Io
    var told = options_file.told(options.socket);
    told.share_port = options.share_port;
    told.ip6_only = options.ip6_only;
    told.interface = options.interface;
    told.datagrams = asks;
    hook.options(hook.ctx, handle, told);
}

const Made = struct { socket: net.Socket, took: DatagramsTook };

/// A socket made by reactor, everything asked set, then bound.
fn make(sys: system.System, address: *const net.IpAddress, options: Options, asks: ?seam.DatagramAsks, way: system.DatagramWay) Error!Made {
    const windows = builtin.target.os.tag == .windows;
    const winsock = windows and way == .winsock;
    const family = Io.Threaded.posixAddressFamily(address);
    const handle = if (winsock)
        try sys.call(.message_windows_open, .{ family, options.mode, options.protocol })
    else if (windows)
        try sys.call(.afd_open, .{ family, options.mode, options.protocol })
    else
        try sys.call(.socket_open, .{ family, options.mode, options.protocol, .blocking });
    errdefer sys.call(.socket_close, .{handle});
    if (options.share_port and !winsock) try options_file.reuse(sys, handle);
    try options_file.beforeBind(sys, handle, address.*, options.ip6_only, options.interface, .both);
    if (options.allow_broadcast and !winsock) try sys.call(.option_set, .{ handle, system.option.broadcast, 1 });
    try options_file.apply(sys, handle, address.*, options.socket);
    const took: DatagramsTook = if (asks) |a| sys.call(.datagram_ask, .{ handle, address.*, hearsBoth(options), a, way }) else .{};
    const bound = if (winsock) bound: {
        try sys.call(.message_windows_bind, .{ handle, address, system.WinsockBind{ .share = options.share_port, .broadcast = options.allow_broadcast } });
        break :bound try sys.call(.socket_local_address, .{handle});
    } else if (windows)
        try sys.call(.afd_bind, .{ handle, address, system.AfdShare.of(address, options.share_port) })
    else
        try sys.call(.socket_bind_datagram, .{ handle, address });
    return .{ .socket = .{ .handle = handle, .address = bound }, .took = took };
}

/// Whether an IPv6 socket made so hears IPv4's datagrams too and has
/// IPv4's options for them: Linux's unless told otherwise, and Windows' where
/// asked for.
fn hearsBoth(options: Options) bool {
    return switch (builtin.target.os.tag) {
        .linux => options.ip6_only != true,
        .windows => options.ip6_only == false,
        else => false,
    };
}
