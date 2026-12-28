//! A datagram socket with what must be asked of it before its bind: its
//! port shared, IPv6 alone, one interface, and the socket options.
const builtin = @import("builtin");
const std = @import("std");
const options_file = @import("options.zig");
const seam = @import("seam");
const system = @import("system.zig");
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
        const hook = seam.hookOf(io).?; // no system is had only under a hooked Io
        var told = options_file.told(options.socket);
        told.share_port = options.share_port;
        told.ip6_only = options.ip6_only;
        told.interface = options.interface;
        hook.options(hook.ctx, socket.handle, told);
        return .init(socket);
    };
    try io.checkCancel();
    const windows = builtin.target.os.tag == .windows;
    const family = Io.Threaded.posixAddressFamily(address);
    const handle = if (windows) try sys.call(.afd_open, .{ family, options.mode, options.protocol }) else try sys.call(.socket_open, .{ family, options.mode, options.protocol, .blocking });
    errdefer sys.call(.socket_close, .{handle});
    if (options.share_port) try options_file.reuse(sys, handle);
    try options_file.beforeBind(sys, handle, address.*, options.ip6_only, options.interface, .both);
    if (options.allow_broadcast) try sys.call(.option_set, .{ handle, system.option.broadcast, 1 });
    try options_file.apply(sys, handle, address.*, options.socket);
    const bound = if (windows)
        try sys.call(.afd_bind, .{ handle, address, system.AfdShare.of(address, options.share_port) })
    else
        try sys.call(.socket_bind_datagram, .{ handle, address });
    return .init(.{ .handle = handle, .address = bound });
}
