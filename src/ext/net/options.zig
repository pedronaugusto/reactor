//! Socket options std's `Io` has no word for: Nagle's algorithm, keepalive
//! and its timings, the buffer sizes, the traffic class, the time to live,
//! what a socket's own multicast goes out with. `connect` and `listen` set
//! the buffers, the traffic class and the time to live on the socket they make
//! before it connects or listens, which is when they count: the window
//! scale a connection uses is fixed by its first segment (tcp(7): "must be
//! set prior to the listen(2) or connect(2) calls"). `nodelay` and
//! keepalive count from the first write, so `connect` sets them just after
//! the `Io`'s own connect. `setOptions` sets them on a socket already made.
//!
//! A refused option is returned, named, never passed over. The kernel's own
//! adjustments stand: Linux doubles a buffer size and caps it at
//! `net.core.wmem_max` or `rmem_max`.
const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
const system = @import("system.zig");
const seam = @import("seam");
const net = std.Io.net;

/// Why an option was not set: the system has no such option or refuses its
/// value (`OptionUnsupported`), or refuses it to this process
/// (`AccessDenied`).
pub const Error = system.OptionError || error{
    /// `Multicast.interface` names an interface the system does not have.
    AddressUnavailable,
};

/// A time to live: how many routers a packet may pass. None is 0, which
/// some systems refuse.
pub const Ttl = aegis.int.Ranged(u8, 1, 255);

/// Seconds as TCP's keepalive timings take them, within Linux's bound.
pub const KeepaliveSeconds = aegis.int.Ranged(u16, 1, 32767);
/// How many unanswered probes end a connection, within Linux's bound.
pub const KeepaliveCount = aegis.int.Ranged(u8, 1, 127);

/// TCP keepalive: off, or on with its timings. A null timing leaves the
/// system's.
pub const Keepalive = union(enum) {
    off,
    on: Probes,

    pub const Probes = struct {
        /// How long a connection is idle before the first probe.
        idle: ?KeepaliveSeconds = null,
        /// How long between unanswered probes.
        interval: ?KeepaliveSeconds = null,
        /// How many unanswered probes end the connection.
        count: ?KeepaliveCount = null,
    };
};

/// What a datagram socket's own multicast goes out with.
pub const Multicast = struct {
    /// The interface it goes out by; `.none` gives the choice back to the
    /// system. Apple's systems keep the one an IPv6 socket was given:
    /// there it is `OptionUnsupported`.
    interface: ?net.Interface = null,
    /// How many routers it may pass. The system's own setting is 1, this
    /// network alone; 0 keeps it on this machine.
    ttl: ?u8 = null,
    /// Whether members on this machine hear it. The option is the sender's
    /// on POSIX and the hearer's on Windows: set on both ends it means the
    /// same everywhere.
    loopback: ?bool = null,
};

/// Windows keeps a send buffer only on a connected socket: AFD takes one
/// asked of a socket not yet connected, or of a listener, and goes on with
/// its default, and an accepted socket inherits none. There a connect sets
/// it once connected, and a listen asking for it is `OptionUnsupported`
/// (`setOptions` gives an accepted socket its own). Winsock applies
/// `SO_SNDBUF` once connected too.
pub const send_buffer_when_connected = builtin.target.os.tag == .windows;

/// The options to set; a null field leaves the system's setting.
pub const Options = struct {
    /// Turn Nagle's algorithm off (true) or on (false).
    nodelay: ?bool = null,
    keepalive: ?Keepalive = null,
    /// `SO_SNDBUF`. Sizes past `maxInt(c_int)` are asked as that.
    send_buffer: ?aegis.units.Bytes(u32) = null,
    /// `SO_RCVBUF`. Sizes past `maxInt(c_int)` are asked as that.
    receive_buffer: ?aegis.units.Bytes(u32) = null,
    /// The IP header's traffic class byte: `IP_TOS` on IPv4, `IPV6_TCLASS`
    /// on IPv6. `OptionUnsupported` on Windows, which accepts `IP_TOS` and
    /// ignores it.
    traffic_class: ?u8 = null,
    /// How many routers what the socket sends may pass: `IP_TTL` on IPv4,
    /// `IPV6_UNICAST_HOPS` on IPv6. A group's datagrams have their own
    /// (`multicast`).
    ttl: ?Ttl = null,
    /// What the socket sends to multicast groups goes out with. Groups to
    /// hear are joined, not set: `joinGroup`.
    multicast: ?Multicast = null,

    /// Whether an option is asked for that must be set before the connect
    /// or the listen: the buffers, which fix the window scale, and the
    /// traffic class and the time to live, which the first segment carries.
    /// Not Windows' send buffer (`send_buffer_when_connected`).
    pub fn beforeConnect(o: Options) bool {
        return (o.send_buffer != null and !send_buffer_when_connected) or o.receive_buffer != null or o.traffic_class != null or o.ttl != null;
    }

    /// What is set on a socket before it connects or listens: all of it
    /// but, on Windows, the send buffer.
    pub fn unconnected(o: Options) Options {
        var before = o;
        if (send_buffer_when_connected) before.send_buffer = null;
        return before;
    }

    /// What is left to set once the socket is connected: on Windows the
    /// send buffer, elsewhere nothing.
    pub fn connected(o: Options) Options {
        return if (send_buffer_when_connected) .{ .send_buffer = o.send_buffer } else .{};
    }

    /// Whether any option is asked for.
    pub fn any(o: Options) bool {
        return o.nodelay != null or o.keepalive != null or o.send_buffer != null or o.receive_buffer != null or o.traffic_class != null or o.ttl != null or o.multicast != null;
    }
};

/// Sets `options` on `socket`, a socket of `socket.address`'s family. On
/// a connected or accepted socket the buffer sizes no longer change the
/// window scale, which its first segment fixed. On Darwin and the BSDs the
/// socket is also made never to raise `SIGPIPE`, as every socket reactor
/// makes is. Under an `Io` whose sockets are not the system's (a test's
/// hook, `reactor.testing`) no raw call runs: the hook is told the options.
pub fn setOptions(io: std.Io, socket: net.Socket, options: Options) Error!void {
    const sys = system.of(io) orelse return tell(io, socket.handle, options);
    if (system.option.no_sigpipe != null) try sys.call(.option_set, .{ socket.handle, system.option.no_sigpipe, 1 });
    return apply(sys, socket.handle, socket.address, options);
}

/// `apply` behind the seam, as `setOptions` is.
pub fn applyThrough(io: std.Io, handle: net.Socket.Handle, family: net.IpAddress.Family, options: Options) Error!void {
    const sys = system.of(io) orelse return tell(io, handle, options);
    return apply(sys, handle, family, options);
}

/// The options told to the hook of `io`, which has no system.
fn tell(io: std.Io, handle: net.Socket.Handle, options: Options) void {
    const hook = seam.hookOf(io).?; // no system is had only under a hooked Io
    hook.options(hook.ctx, handle, told(options));
}

/// `options` as the seam's hook is told them.
pub fn told(options: Options) seam.Asked {
    const multicast = options.multicast orelse Multicast{};
    return .{
        .nodelay = options.nodelay,
        .keepalive = if (options.keepalive) |k| k == .on else null,
        .send_buffer = if (options.send_buffer) |size| size.raw() else null,
        .receive_buffer = if (options.receive_buffer) |size| size.raw() else null,
        .traffic_class = options.traffic_class,
        .ttl = if (options.ttl) |ttl| ttl.raw() else null,
        .multicast_interface = multicast.interface,
        .multicast_ttl = multicast.ttl,
        .multicast_loopback = multicast.loopback,
    };
}

/// Sets `options` on the socket `handle` of `family`'s address family.
pub fn apply(sys: system.System, handle: net.Socket.Handle, family: net.IpAddress.Family, options: Options) Error!void {
    if (options.nodelay) |on| try sys.call(.option_set, .{ handle, system.option.nodelay, @intFromBool(on) });
    if (options.keepalive) |k| switch (k) {
        .off => try sys.call(.option_set, .{ handle, system.option.keepalive, 0 }),
        .on => |probes| {
            try sys.call(.option_set, .{ handle, system.option.keepalive, 1 });
            if (probes.idle) |s| try sys.call(.option_set, .{ handle, system.option.keep_idle, s.raw() });
            if (probes.interval) |s| try sys.call(.option_set, .{ handle, system.option.keep_interval, s.raw() });
            if (probes.count) |n| try sys.call(.option_set, .{ handle, system.option.keep_count, n.raw() });
        },
    };
    if (options.send_buffer) |size| try sys.call(.option_set, .{ handle, system.option.send_buffer, asked(size) });
    if (options.receive_buffer) |size| try sys.call(.option_set, .{ handle, system.option.receive_buffer, asked(size) });
    if (options.traffic_class) |class| try sys.call(.option_set, .{ handle, switch (family) {
        .ip4 => system.option.tos,
        .ip6 => system.option.tclass,
    }, class });
    if (options.ttl) |ttl| try sys.call(.option_set, .{ handle, if (family == .ip4) system.option.ttl4 else system.option.ttl6, ttl.raw() });
    const multicast = options.multicast orelse return;
    if (multicast.interface) |interface| try sys.call(.multicast_outgoing, .{ handle, family, interface.index });
    if (multicast.ttl) |ttl| try sys.call(.option_set, .{ handle, if (family == .ip4) system.option.multicast_ttl4 else system.option.multicast_ttl6, ttl });
    if (multicast.loopback) |on| try sys.call(.option_set, .{ handle, if (family == .ip4) system.option.multicast_loop4 else system.option.multicast_loop6, @intFromBool(on) });
}

/// Sets what a socket not yet bound is asked and cannot be asked later:
/// IPv6 alone, and its one interface.
pub fn beforeBind(sys: system.System, handle: net.Socket.Handle, family: net.IpAddress.Family, ip6_only: ?bool, interface: net.Interface, restricts: system.Restricts) system.InterfaceError!void {
    if (ip6_only) |on| {
        if (family != .ip6) return error.OptionUnsupported;
        try sys.call(.option_set, .{ handle, system.option.ip6_only, @intFromBool(on) });
    }
    try sys.call(.option_interface, .{ handle, family, interface, restricts });
}

/// Sets the options that let a bind share its local port: `SO_REUSEADDR`,
/// and `SO_REUSEPORT` on POSIX, as std's `ListenOptions.reuse_address`.
pub fn reuse(sys: system.System, handle: net.Socket.Handle) Error!void {
    return reusePort(sys, handle, true, true);
}

/// The two apart: `address` for a port whose last connections wait out
/// their `TIME_WAIT`, `port` for one held by others at the same time. On
/// Windows, where the first needs no option, `SO_REUSEADDR` is the second.
pub fn reusePort(sys: system.System, handle: net.Socket.Handle, address: bool, port: bool) Error!void {
    const windows = builtin.target.os.tag == .windows;
    if (if (windows) port else address) try sys.call(.option_set, .{ handle, system.option.reuse_address, 1 });
    if (port and !windows) try sys.call(.option_set, .{ handle, system.option.reuse_port, 1 });
}

fn asked(size: aegis.units.Bytes(u32)) c_int {
    return @intCast(@min(size.raw(), std.math.maxInt(c_int)));
}
