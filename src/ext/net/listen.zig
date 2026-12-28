//! A listener with socket options set before it listens, when the buffers
//! count: an accepted connection's window scale is fixed from the
//! listener's (tcp(7): "must be set prior to the listen(2) or connect(2)
//! calls"), and its other options are the listener's, inherited.
const builtin = @import("builtin");
const std = @import("std");
const options_file = @import("options.zig");
const seam = @import("seam");
const system = @import("system.zig");
const Io = std.Io;
const net = Io.net;
const owned = @import("owned.zig");

/// std's `ListenOptions`, and the socket options.
pub const Options = struct {
    kernel_backlog: u31 = net.default_kernel_backlog,
    /// Bind while connections of an earlier listener wait out their
    /// `TIME_WAIT` (`SO_REUSEADDR`). As std's, it also lets a second
    /// listener share the port, unless `share_port` says otherwise.
    reuse_address: bool = false,
    /// Whether other listeners may be bound to the same address at the same
    /// time (`SO_REUSEPORT`; on Windows, `SO_REUSEADDR`). Null follows
    /// `reuse_address`, except that std's `Threaded` shares every
    /// listener's port on Windows. False refuses a second one, so a server started
    /// twice does not take the first one's connections: `AddressInUse`, or
    /// on Windows `AccessDenied` where the second asks to share. True lets
    /// in every listener that asks for it, on Linux of the same user.
    ///
    /// Which of them gets a connection is Linux's to spread among them, and
    /// no other system's promise: macOS gives every one to the listener
    /// bound last, and Windows calls it indeterminate. Several processes
    /// behind one port are a design for Linux alone.
    share_port: ?bool = null,
    /// A listener's on an IPv6 address: whether it is without IPv4's
    /// connections, so that another may listen for those on the same port.
    /// Null leaves the system's setting. `OptionUnsupported` on IPv4.
    ip6_only: ?bool = null,
    /// Take connections by this interface alone. Linux and macOS; elsewhere
    /// `OptionUnsupported`: listen at the interface's address there.
    interface: net.Interface = .none,
    mode: net.Socket.Mode = .stream,
    protocol: net.Protocol = .tcp,
    /// Set before the bind and the listen. A refused one fails the listen,
    /// named.
    socket: options_file.Options = .{},

    /// Whether std's listen has all that is asked. Its Windows one shares
    /// the port whatever it is asked (Zig 0.17.1).
    fn plain(o: Options) bool {
        const as_told = if (builtin.target.os.tag == .windows) o.share_port == null else o.shared() == o.reuse_address;
        return as_told and o.ip6_only == null and o.interface.isNone() and !o.socket.any();
    }

    /// Whether the port is shared with other listeners.
    fn shared(o: Options) bool {
        return o.share_port orelse o.reuse_address;
    }
};

pub const Error = net.IpAddress.ListenError;

/// A listener at `address`. With nothing asked that std has no word for it
/// is std's `IpAddress.listen` on `io`; else reactor makes the socket
/// itself, sets what is asked, binds and listens. Under a hooked `Io`
/// (`reactor.testing`) no system socket is made: the `Io` listens, and the
/// hook is told the options. The listener is the caller's, closed with `deinit(io)`.
pub fn listen(io: Io, address: *const net.IpAddress, options: Options) Error!owned.Server {
    const plain: net.IpAddress.ListenOptions = .{ .kernel_backlog = options.kernel_backlog, .reuse_address = options.reuse_address, .mode = options.mode, .protocol = options.protocol };
    if (options.plain()) return .init(try address.listen(io, plain));
    // A listener's send buffer would be dropped, unsaid (see the flag).
    if (options_file.send_buffer_when_connected and options.socket.send_buffer != null) return error.OptionUnsupported;
    const sys = system.of(io) orelse {
        const server = try address.listen(io, plain);
        const hook = seam.hookOf(io).?; // no system is had only under a hooked Io
        var told = options_file.told(options.socket);
        told.share_port = options.share_port;
        told.ip6_only = options.ip6_only;
        told.interface = options.interface;
        hook.options(hook.ctx, server.socket.handle, told);
        return .init(server);
    };
    try io.checkCancel();
    const windows = builtin.target.os.tag == .windows;
    if (windows and !options.interface.isNone()) return error.OptionUnsupported;
    const family = Io.Threaded.posixAddressFamily(address);
    const handle = if (windows) try sys.call(.afd_open, .{ family, options.mode, options.protocol }) else try sys.call(.socket_open, .{ family, options.mode, options.protocol, .blocking });
    errdefer sys.call(.socket_close, .{handle});
    try options_file.reusePort(sys, handle, options.reuse_address, options.shared());
    try options_file.beforeBind(sys, handle, address.*, options.ip6_only, options.interface, .both);
    try options_file.apply(sys, handle, address.*, options.socket);
    const bound = if (windows) bound: {
        const at = try sys.call(.afd_bind, .{ handle, address, system.AfdShare.of(address, options.shared()) });
        try sys.call(.afd_listen, .{ handle, options.kernel_backlog });
        break :bound at;
    } else try sys.call(.socket_bind_listen, .{ handle, address, options.kernel_backlog });
    return .init(.{
        .socket = .{ .handle = handle, .address = bound },
        .options = if (net.Server.AcceptOptions != void) .{ .mode = options.mode, .protocol = options.protocol },
    });
}
