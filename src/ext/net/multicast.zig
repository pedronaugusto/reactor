//! Multicast groups of a datagram socket: joined and left with one call
//! each, for IPv4 and IPv6, any source or one. What the socket itself sends
//! to groups is set by `SocketOptions.multicast`.
const std = @import("std");
const system = @import("system.zig");
const seam = @import("seam");
const Io = std.Io;
const net = Io.net;

/// A group as a socket hears it.
pub const Group = seam.Group;

/// Why a group was not joined or left.
pub const Error = seam.GroupError || error{
    /// The group's address is not a multicast one.
    NotMulticast,
    /// The group, its source and the socket are not all IPv4 or all IPv6.
    AddressFamilyUnsupported,
};

/// Joins `group`: `socket`, a datagram socket, hears what is sent to the
/// group's address and the port it is bound to, until it leaves or is
/// closed. It then hears the groups it joined and no others, where Linux by
/// default lets it hear every group any socket of the machine joined.
/// Several sources of one group are several joins; a group joined whole
/// takes none, nor the other way about (`AlreadyJoined`). Under a hooked `Io`
/// (`reactor.testing`) the hook is told, and answers.
pub fn join(io: Io, socket: net.Socket, group: Group) Error!void {
    return member(io, socket, .join, group);
}

/// Leaves `group`, given as it was joined; given with no source it ends
/// all of the group's sources.
pub fn leave(io: Io, socket: net.Socket, group: Group) Error!void {
    return member(io, socket, .leave, group);
}

fn member(io: Io, socket: net.Socket, change: seam.GroupChange, group: Group) Error!void {
    if (!isMulticast(&group.address)) return error.NotMulticast;
    const family: net.IpAddress.Family = socket.address;
    if (family != @as(net.IpAddress.Family, group.address)) return error.AddressFamilyUnsupported;
    if (group.source) |source| if (family != @as(net.IpAddress.Family, source)) return error.AddressFamilyUnsupported;
    const sys = system.of(io) orelse {
        const hook = seam.hookOf(io).?; // no system is had only under a hooked Io
        return hook.group(hook.ctx, socket.handle, change, group);
    };
    return sys.call(.multicast_member, .{ socket.handle, change, &group.address, if (group.source) |*source| source else null, group.interface.index });
}

/// Whether `address` is a group's: 224.0.0.0/4, or ff00::/8.
pub fn isMulticast(address: *const net.IpAddress) bool {
    return switch (address.*) {
        .ip4 => |a| a.bytes[0] >> 4 == 0xe,
        .ip6 => |a| a.bytes[0] == 0xff,
    };
}
