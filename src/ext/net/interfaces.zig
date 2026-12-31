//! The machine's network interfaces, listed.
const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;

const blocking = @import("../blocking.zig").blocking;
const system = @import("system.zig");

pub const Interfaces = system.Interfaces;
pub const Interface = system.Interface;
pub const InterfaceAddress = system.InterfaceAddress;

/// Why there is no list. `Unsupported` under an `Io` whose network is not
/// the system's (`reactor.testing`, a simulation).
pub const Error = system.InterfacesError || Io.Cancelable || Io.ConcurrentError;

/// The machine's network interfaces and the addresses of each, as they are
/// now, those turned off too. What `joinGroup` and a multicast sender name,
/// and the addresses a server can tell others it is reached at. The caller
/// owns the list: `deinit` with the same `gpa`.
pub fn interfaces(io: Io, gpa: std.mem.Allocator) Error!Interfaces {
    const door = system.of(io) orelse return error.Unsupported;
    // Windows asks a service of its own, which can take milliseconds.
    if (builtin.target.os.tag == .windows) return blocking(io, .general, list, .{ door, gpa });
    try io.checkCancel();
    return list(door, gpa);
}

fn list(door: system.System, gpa: std.mem.Allocator) Error!Interfaces {
    return door.call(.interfaces_list, .{gpa});
}
