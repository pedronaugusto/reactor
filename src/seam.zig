//! The seam in front of reactor's raw socket calls, the ones no `Io` slot
//! makes: setting a socket's options, peeking at it, and making a socket of
//! its own for what comes before a connect (a bind, an interface, an
//! option). What a test makes of
//! a call instead, and how a raw call finds the test's hook in the `Io` it
//! was given.
//!
//! A module of its own, imported by reactor and by `reactor.testing` and
//! exported by neither, as airlock's seam is: production reactor asks only
//! whether an `Io` carries a hook, and the test module is the one place
//! that builds one. The `Io` carries it as a layer whose `netShutdown` is
//! `hookedShutdown` and whose state is a `HookedState`. A layered vtable is
//! a copy per layer type, so a raw call compares the slot, never the
//! vtable's address.
const std = @import("std");
const Io = std.Io;

/// What a look at an idle socket finds (`reactor.net.peek`).
pub const Peek = enum {
    /// Nothing waiting: the peer has said nothing.
    idle,
    /// Bytes waiting.
    readable,
    /// The peer closed it, or it failed.
    closed,
};

/// The options asked of a socket, as the hook is told them: each null where
/// it was not asked; keepalive as on or off, its probes left out.
pub const Asked = struct {
    nodelay: ?bool = null,
    keepalive: ?bool = null,
    send_buffer: ?u32 = null,
    receive_buffer: ?u32 = null,
    traffic_class: ?u8 = null,
    ttl: ?u8 = null,
    multicast_interface: ?Io.net.Interface = null,
    multicast_ttl: ?u8 = null,
    multicast_loopback: ?bool = null,
    /// Asked of a socket not yet bound: its port shared, IPv6 alone, its
    /// one interface.
    share_port: ?bool = null,
    ip6_only: ?bool = null,
    interface: Io.net.Interface = .none,
    /// What was asked to come with each datagram (`reactor.net.bindDatagrams`).
    datagrams: ?DatagramAsks = null,

    /// Whether anything is asked.
    pub fn any(a: Asked) bool {
        return !std.meta.eql(a, .{});
    }
};

/// What a datagram socket is asked to say of each datagram, and to do: the
/// fields of `reactor.net.DatagramOptions`.
pub const DatagramAsks = struct {
    marks: bool = false,
    coalesced: bool = false,
    unfragmented: bool = false,
    local_address: bool = false,
    time: bool = false,
};

/// What the system took of `DatagramAsks`: false for what was not asked too.
pub const DatagramsTook = struct {
    marks: bool = false,
    coalesced: bool = false,
    unfragmented: bool = false,
    local_address: bool = false,
    time: bool = false,
    /// The most datagrams one send may be cut into; 1 where the system cuts
    /// none. Said whatever was asked.
    segments: u16 = 1,
};

/// A multicast group as a socket hears it (`reactor.net.joinGroup`).
pub const Group = struct {
    /// The group's address, of the socket's family. Its port says nothing:
    /// the port heard is the one the socket is bound to.
    address: Io.net.IpAddress,
    /// Hear this sender alone; null hears every one. Its port says nothing.
    source: ?Io.net.IpAddress = null,
    /// The interface the group is joined on; `.none` lets the system pick.
    interface: Io.net.Interface = .none,
};

/// What a socket does with a group.
pub const GroupChange = enum { join, leave };

/// Why a group was not joined or left.
pub const GroupError = error{
    /// This socket has joined it already: the same source of it, or, asked
    /// for one source, the whole group.
    AlreadyJoined,
    /// This socket has not joined it, or not this source of it.
    NotJoined,
    /// The system lets a socket join no more groups, or hear no more
    /// sources of one.
    TooManyGroups,
    /// No such interface, or, with none named, no route to pick one by.
    InterfaceUnavailable,
    /// The socket's kind has no groups, or the system no single sources
    /// (NetBSD). Linux lets a stream socket join, to no effect.
    OptionUnsupported,
    AccessDenied,
    SystemResources,
    Unexpected,
};

/// A connection on a socket reactor makes itself (`reactor.net.connect`
/// with a bind, an interface or an option before the connect), as the
/// hook is told it.
pub const Made = struct {
    /// The local endpoint to bind before the connect.
    local_address: ?Io.net.IpAddress = null,
    /// With `local_address`: share its port.
    reuse_address: bool = false,
    /// The interface to restrict the connection to.
    interface: Io.net.Interface = .none,
    mode: Io.net.Socket.Mode = .stream,
    protocol: ?Io.net.Protocol = null,
    timeout: Io.Timeout = .none,
    /// The options set on the socket before it connects.
    asked: Asked = .{},
};

/// Routes reactor's raw socket calls to a test. Under a hooked `Io` no raw
/// call runs: a simulation's handles are not the system's.
pub const Hook = struct {
    ctx: *anyopaque,
    /// The options asked of a socket, for the test to record or check.
    options: *const fn (ctx: *anyopaque, handle: Io.net.Socket.Handle, asked: Asked) void,
    /// A group a socket joins or leaves, for the test to record or refuse.
    group: *const fn (ctx: *anyopaque, handle: Io.net.Socket.Handle, change: GroupChange, group: Group) GroupError!void,
    /// A look at a socket: null is no answer, and the caller reads through
    /// its `Io` instead.
    peek: *const fn (ctx: *anyopaque, handle: Io.net.Socket.Handle) ?Peek,
    /// A connection on a socket reactor would make itself: the test makes
    /// it instead, bound, restricted and with its options as `made` asks,
    /// or ends the run where it cannot.
    connect: *const fn (ctx: *anyopaque, address: *const Io.net.IpAddress, made: Made) Io.net.IpAddress.ConnectError!Io.net.Socket,
    /// The `Io` a std-level `netShutdown` through the hooked layer goes to.
    base: Io,
};

/// The state of the layer that carries a hook.
pub const HookedState = struct { hook: *const Hook };

/// The hooked layer's `netShutdown`: a std-level shutdown passes through to
/// the hook's base.
pub fn hookedShutdown(userdata: ?*anyopaque, handle: Io.net.Socket.Handle, how: Io.net.ShutdownHow) Io.net.ShutdownError!void {
    // std.Io hands its vtable's functions the userdata the Io was made with, and an Io whose netShutdown is hookedShutdown carries a HookedState
    const state: *HookedState = @ptrCast(@alignCast(userdata.?));
    const base = state.hook.base;
    return base.vtable.netShutdown(base.userdata, handle, how);
}

/// The hook `io` carries, if it carries one: one compare.
pub fn hookOf(io: Io) ?*const Hook {
    if (io.vtable.netShutdown != &hookedShutdown) return null;
    // as above, the netShutdown just compared being hookedShutdown
    const state: *const HookedState = @ptrCast(@alignCast(io.userdata.?));
    return state.hook;
}
