//! Who is at the other end of a connected Unix socket, as the system noted
//! it: each system by its own option, on Windows by a control code.
const builtin = @import("builtin");
const std = @import("std");
const posix = std.posix;
const net = std.Io.net;
const afd = @import("afd.zig");
const options = @import("options.zig");
const socket = @import("socket.zig");

const os = builtin.target.os.tag;
const Handle = net.Socket.Handle;

/// The process at the other end of a Unix socket, each part null where the
/// system does not say it.
pub const Peer = struct {
    /// Its number, which another process may have by now if it has ended.
    process: ?u32 = null,
    /// The effective user and group it had then.
    user: ?u32 = null,
    group: ?u32 = null,
};

/// `SocketUnconnected`: nobody is at the other end, nor was. `OptionUnsupported`:
/// it is no Unix socket, or this system does not say.
pub const Error = error{ SocketUnconnected, OptionUnsupported, SystemResources, Unexpected };

/// `SOL_LOCAL`, a Unix socket's own level on Apple's systems and the BSDs.
const local_level = 0;

/// The BSDs' `xucred`, whose first group is the effective one. FreeBSD's has
/// the process after the groups.
const Credentials = if (os == .freebsd)
    extern struct { version: u32, user: u32, group_count: i16, groups: [16]u32, process: extern union { unused: ?*anyopaque, id: i32 } }
else
    extern struct { version: u32, user: u32, group_count: i16, groups: [16]u32 };

pub fn of(handle: Handle) Error!Peer {
    // Another kind of socket gives the same numbers another meaning. Windows
    // may not say a socket's kind, and its number is no other's.
    const unix = socket.isUnix(handle) orelse (os == .windows);
    if (!unix) return error.OptionUnsupported;
    if (os == .windows) return windowsPeer(handle);
    if (comptime os.isDarwin()) {
        const said = try noted(handle);
        const id: ?i32 = read(i32, handle, local_level, 2) catch |err| switch (err) { // LOCAL_PEERPID
            // The other end has closed: what it was is kept, its process not.
            error.SocketUnconnected => null,
            else => |e| return e,
        };
        return .{ .process = if (id) |i| number(i) else null, .user = said.user, .group = said.groups[0] };
    }
    switch (os) {
        .linux => {
            const said = try read(extern struct { process: i32, user: u32, group: u32 }, handle, posix.SOL.SOCKET, posix.SO.PEERCRED);
            // Never connected: no process, and nobody's user.
            if (said.process == 0 and said.user == std.math.maxInt(u32)) return error.SocketUnconnected;
            return .{ .process = number(said.process), .user = said.user, .group = said.group };
        },
        .freebsd => {
            const said = try noted(handle);
            return .{ .process = number(said.process.id), .user = said.user, .group = said.groups[0] };
        },
        .netbsd => {
            const said = try read(extern struct { process: i32, user: u32, group: u32 }, handle, local_level, 3); // LOCAL_PEEREID
            return .{ .process = number(said.process), .user = said.user, .group = said.group };
        },
        .openbsd => {
            const said = try read(extern struct { user: u32, group: u32, process: i32 }, handle, posix.SOL.SOCKET, 0x1022); // SO_PEERCRED
            return .{ .process = number(said.process), .user = said.user, .group = said.group };
        },
        else => return error.OptionUnsupported,
    }
}

/// A process's number; null for none, as Linux names one of a namespace this
/// process does not see.
fn number(id: i32) ?u32 {
    return if (id > 0) @intCast(id) else null;
}

/// `LOCAL_PEERCRED`.
fn noted(handle: Handle) Error!Credentials {
    const said = try read(Credentials, handle, local_level, 1);
    return if (said.version == 0 and said.group_count > 0) said else error.OptionUnsupported;
}

/// An option read whole: one that answers with another length is not the one
/// meant.
fn read(comptime T: type, handle: Handle, level: i32, name: u32) Error!T {
    var value: T = undefined;
    var len: posix.socklen_t = @sizeOf(T);
    while (true) switch (posix.errno(posix.system.getsockopt(handle, level, name, std.mem.asBytes(&value), &len))) { // the option is a T, its length given
        .SUCCESS => return if (len == @sizeOf(T)) value else error.OptionUnsupported,
        .INTR => continue,
        .NOTCONN => return error.SocketUnconnected,
        .NOBUFS, .NOMEM => return error.SystemResources,
        .INVAL, .NOPROTOOPT, .OPNOTSUPP => return error.OptionUnsupported,
        else => |e| return posix.unexpectedErrno(e),
    };
}

/// `SIO_AF_UNIX_GETPEERPID`: the process alone. Windows writes the number
/// and says it wrote no bytes (microsoft/WSL issue 4676), so the length is no
/// sign: the number is, which is no process's while it is 0.
fn windowsPeer(handle: Handle) Error!Peer {
    const get_peer_process: u32 = 0x58000100; // _WSAIOR(IOC_VENDOR, 256)
    var id: u32 = 0;
    const answer = afd.ioctl(handle, get_peer_process, std.mem.asBytes(&id));
    switch (answer.status) {
        .INVALID_CONNECTION, .CONNECTION_INVALID, .CONNECTION_DISCONNECTED, .INVALID_DEVICE_STATE => return error.SocketUnconnected,
        else => options.refusal(answer.status) catch |err| return switch (err) {
            error.AccessDenied => error.OptionUnsupported,
            else => |e| e,
        },
    }
    if (id == 0) return error.OptionUnsupported;
    return .{ .process = id };
}
