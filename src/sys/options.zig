//! Socket options: the plain `setsockopt` and `getsockopt` calls, and AFD's
//! `SOCKOPT` control on Windows, with the refusals named. Which options to
//! set, and when, is the caller's (`ext/net/options.zig`).
const builtin = @import("builtin");
const std = @import("std");
const posix = std.posix;
const net = std.Io.net;
const windows = std.os.windows;
const ws2_32 = windows.ws2_32;
const afd = @import("afd.zig");

const os = builtin.target.os.tag;
const is_windows = os == .windows;

pub const Handle = net.Socket.Handle;

/// Why an option was not set: the system has no such option, or refuses
/// its value (`OptionUnsupported`), or refuses it to this process
/// (`AccessDenied`).
pub const Error = error{ OptionUnsupported, AccessDenied, SystemResources, Unexpected };

/// An option as the system names it: its level and its number. On
/// Windows the level `afd_own` names one of AFD's own settings, by its
/// information class: the transport has no such option.
pub const Option = struct { level: i32, name: u32 };

const afd_own: i32 = -1;

/// The options reactor sets, as this system names them; null where it has
/// none.
pub const nodelay: ?Option = if (is_windows) .{ .level = ws2_32.IPPROTO.TCP, .name = ws2_32.TCP.NODELAY } else if (posixHas("TCP", "NODELAY")) .{ .level = posix.IPPROTO.TCP, .name = posix.TCP.NODELAY } else null;
pub const keepalive: ?Option = if (is_windows) .{ .level = ws2_32.SOL.SOCKET, .name = ws2_32.SO.KEEPALIVE } else if (posixHas("SO", "KEEPALIVE")) .{ .level = posix.SOL.SOCKET, .name = posix.SO.KEEPALIVE } else null;
/// The idle time before the first probe, in seconds. Linux and the BSDs
/// name it `TCP_KEEPIDLE`; Apple's systems and Windows, `TCP_KEEPALIVE`.
pub const keep_idle: ?Option = if (is_windows) .{ .level = ws2_32.IPPROTO.TCP, .name = ws2_32.TCP.KEEPALIVE } else if (posixHas("TCP", "KEEPIDLE")) .{ .level = posix.IPPROTO.TCP, .name = posix.TCP.KEEPIDLE } else if (builtin.target.os.tag.isDarwin()) .{ .level = posix.IPPROTO.TCP, .name = posix.TCP.KEEPALIVE } else null;
pub const keep_interval: ?Option = if (is_windows) .{ .level = ws2_32.IPPROTO.TCP, .name = ws2_32.TCP.KEEPINTVL } else if (posixHas("TCP", "KEEPINTVL")) .{ .level = posix.IPPROTO.TCP, .name = posix.TCP.KEEPINTVL } else null;
pub const keep_count: ?Option = if (is_windows) .{ .level = ws2_32.IPPROTO.TCP, .name = ws2_32.TCP.KEEPCNT } else if (posixHas("TCP", "KEEPCNT")) .{ .level = posix.IPPROTO.TCP, .name = posix.TCP.KEEPCNT } else null;
/// Windows keeps the send buffer in AFD, not the transport: Winsock's
/// `SO_SNDBUF` is AFD's `SEND_WINDOW_SIZE`.
pub const send_buffer: ?Option = if (is_windows) .{ .level = afd_own, .name = @backingInt(windows.AFD.INFORMATION.TYPE.SEND_WINDOW_SIZE) } else if (posixHas("SO", "SNDBUF")) .{ .level = posix.SOL.SOCKET, .name = posix.SO.SNDBUF } else null;
pub const receive_buffer: ?Option = if (is_windows) .{ .level = ws2_32.SOL.SOCKET, .name = ws2_32.SO.RCVBUF } else if (posixHas("SO", "RCVBUF")) .{ .level = posix.SOL.SOCKET, .name = posix.SO.RCVBUF } else null;
/// IPv4's type of service. Windows accepts `IP_TOS` and ignores it (its QoS
/// is the qWAVE API), so it has none here.
pub const tos: ?Option = if (is_windows) null else if (posixHas("IP", "TOS")) .{ .level = posix.IPPROTO.IP, .name = posix.IP.TOS } else null;
/// IPv6's traffic class; Windows has none, as for `tos`.
pub const tclass: ?Option = if (is_windows) null else if (posixHas("IPV6", "TCLASS")) .{ .level = posix.IPPROTO.IPV6, .name = posix.IPV6.TCLASS } else null;
pub const reuse_address: ?Option = if (is_windows) .{ .level = ws2_32.SOL.SOCKET, .name = ws2_32.SO.REUSEADDR } else if (posixHas("SO", "REUSEADDR")) .{ .level = posix.SOL.SOCKET, .name = posix.SO.REUSEADDR } else null;
/// POSIX's port sharing, set beside `reuse_address` as std's listen sets
/// it; Windows has none (its `SO_REUSEADDR` shares the port).
pub const reuse_port: ?Option = if (is_windows) null else if (posixHas("SO", "REUSEPORT")) .{ .level = posix.SOL.SOCKET, .name = posix.SO.REUSEPORT } else null;

/// Datagrams to a broadcast address let through.
pub const broadcast: ?Option = if (is_windows) .{ .level = ws2_32.SOL.SOCKET, .name = ws2_32.SO.BROADCAST } else if (posixHas("SO", "BROADCAST")) .{ .level = posix.SOL.SOCKET, .name = posix.SO.BROADCAST } else null;

/// IPv6 traffic alone, none of IPv4's by mapped addresses.
pub const ip6_only: ?Option = internet(ip6_level, 26, 27);
/// How many routers what a socket sends may pass: IPv4's time to live and
/// IPv6's hop limit.
pub const ttl4: ?Option = internet(ip4_level, 2, 4);
pub const ttl6: ?Option = internet(ip6_level, 16, 4);
/// The same of what it sends to a group.
pub const multicast_ttl4: ?Option = internet(ip4_level, 33, 10);
pub const multicast_ttl6: ?Option = internet(ip6_level, 18, 10);
/// Whether a group's datagrams come back to this machine's own members.
pub const multicast_loop4: ?Option = internet(ip4_level, 34, 11);
pub const multicast_loop6: ?Option = internet(ip6_level, 19, 11);

const ip4_level = 0;
const ip6_level = 41;

/// An option of the internet protocols', by Linux's number and by the one
/// that Windows, Apple's systems and the BSDs have in common.
fn internet(level: i32, linux: u32, others: u32) ?Option {
    if (os == .linux) return .{ .level = level, .name = linux };
    return if (is_windows or os.isBSD()) .{ .level = level, .name = others } else null;
}

/// Apple's systems: a write to a closed peer returns `EPIPE` and raises no
/// `SIGPIPE`, which a library cannot count on its program ignoring (their
/// sends have no `MSG_NOSIGNAL`).
pub const no_sigpipe: ?Option = if (posixHas("SO", "NOSIGPIPE")) .{ .level = posix.SOL.SOCKET, .name = posix.SO.NOSIGPIPE } else null;

/// How long a close waits for what was written to be sent. Windows keeps it
/// in Winsock, which `std.Io`'s sockets do not pass through.
const linger: ?Option = if (posixHas("SO", "LINGER")) .{ .level = posix.SOL.SOCKET, .name = posix.SO.LINGER } else null;

fn posixHas(comptime space: []const u8, comptime name: []const u8) bool {
    if (is_windows or os == .wasi) return false;
    if (!@hasDecl(posix, space)) return false;
    const T = @field(posix, space);
    return @TypeOf(T) == type and @hasDecl(T, name);
}

/// Sets `option` to the integer `value`, as `setsockopt` would.
pub fn set(handle: Handle, option: ?Option, value: c_int) Error!void {
    const o = option orelse return error.OptionUnsupported;
    if (is_windows) {
        var v: u32 = @bitCast(value);
        if (o.level == afd_own) return refusal(afd.setInformation(handle, @fromBackingInt(@intCast(o.name)), v));
        return refusal(afd.option(handle, .set, o.level, o.name, std.mem.asBytes(&v)).status);
    }
    return write(handle, o, std.mem.asBytes(&value));
}

/// A linger of no time: the socket's close drops what is not yet sent and
/// resets the connection.
pub fn lingerNone(handle: Handle) Error!void {
    const o = linger orelse return error.OptionUnsupported;
    const none: posix.system.linger = .{ .onoff = 1, .linger = 0 };
    return write(handle, o, std.mem.asBytes(&none));
}

/// What a socket answers to an option of another kind of socket, a Unix one
/// to TCP's. Darwin's is 102, which std has no name for: its `OPNOTSUPP` is
/// Darwin's `ENOTSUP`, 45.
const not_on_socket: posix.E = if (os.isDarwin()) @fromBackingInt(102) else .OPNOTSUPP;

fn write(handle: Handle, o: Option, bytes: []const u8) Error!void {
    return written(answered(handle, o, bytes));
}

/// What the system answers a `setsockopt`, asked again while a signal
/// interrupts it.
pub fn answered(handle: Handle, o: Option, bytes: []const u8) posix.E {
    while (true) switch (posix.errno(posix.system.setsockopt(handle, o.level, o.name, bytes.ptr, @intCast(bytes.len)))) {
        .INTR => continue,
        else => |err| return err,
    };
}

/// An answer to a `setsockopt`, its refusals named.
pub fn written(answer: posix.E) Error!void {
    return switch (answer) {
        .SUCCESS => {},
        .NOPROTOOPT, .INVAL, .OPNOTSUPP => error.OptionUnsupported,
        .ACCES, .PERM => error.AccessDenied,
        .NOBUFS, .NOMEM => error.SystemResources,
        else => |err| if (err == not_on_socket) error.OptionUnsupported else posix.unexpectedErrno(err),
    };
}

/// What an interface restricts: what a socket sends, or what it hears too.
pub const Restricts = enum { sends, both };

pub const InterfaceError = Error || error{AddressUnavailable};

/// Restricts an unbound socket of `family` to `selected`: `none` restricts
/// nothing. Windows restricts what a stream socket sends alone, so there
/// `both` is for a datagram socket. `AddressUnavailable` where the system
/// has no such interface and says so; Linux takes any number.
pub fn interface(handle: Handle, family: net.IpAddress.Family, selected: net.Interface, restricts: Restricts) InterfaceError!void {
    if (selected.isNone()) return;
    const level: i32 = if (family == .ip4) ip4_level else ip6_level;
    const index = std.mem.asBytes(&selected.index);
    if (is_windows) {
        // IP_UNICAST_IF takes IPv4's index in network order; IP_IFLIST, a
        // list of the interfaces heard, in the machine's.
        try interfaceStatus(handle, level, 31, if (family == .ip4) std.mem.nativeToBig(u32, selected.index) else selected.index);
        if (restricts == .sends) return;
        try interfaceStatus(handle, level, 28, 1);
        return interfaceStatus(handle, level, 29, selected.index);
    }
    const option: Option = if (os == .linux) .{ .level = posix.SOL.SOCKET, .name = posix.SO.BINDTOIFINDEX } else if (os.isDarwin()) .{ .level = level, .name = if (family == .ip4) 25 else 125 } else return error.OptionUnsupported;
    return switch (answered(handle, option, index)) {
        .NODEV, .NXIO, .ADDRNOTAVAIL => error.AddressUnavailable,
        else => |answer| written(answer),
    };
}

fn interfaceStatus(handle: Handle, level: i32, name: u32, value: u32) InterfaceError!void {
    var v = value;
    return switch (afd.option(handle, .set, level, name, std.mem.asBytes(&v)).status) {
        .NOT_FOUND => error.AddressUnavailable,
        else => |status| refusal(status),
    };
}

/// The integer value of `option`, as `getsockopt` reads it.
pub fn get(handle: Handle, option: ?Option) Error!c_int {
    const o = option orelse return error.OptionUnsupported;
    if (is_windows) {
        // Zeroed: a boolean is answered in its first byte alone.
        var v: u32 = 0;
        if (o.level == afd_own) {
            try refusal(afd.getInformation(handle, @fromBackingInt(@intCast(o.name)), &v));
        } else {
            const answer = afd.option(handle, .get, o.level, o.name, std.mem.asBytes(&v));
            try refusal(answer.status);
            if (answer.len == 0 or answer.len > @sizeOf(u32)) return error.Unexpected;
        }
        return @bitCast(v);
    }
    var value: c_int = 0;
    var len: posix.socklen_t = @sizeOf(c_int);
    while (true) switch (posix.errno(posix.system.getsockopt(handle, o.level, o.name, std.mem.asBytes(&value), &len))) { // the option is a c_int, its length given
        .SUCCESS => return value,
        .INTR => continue,
        .NOPROTOOPT, .INVAL, .OPNOTSUPP => return error.OptionUnsupported,
        .NOBUFS, .NOMEM => return error.SystemResources,
        else => |err| return if (err == not_on_socket) error.OptionUnsupported else posix.unexpectedErrno(err),
    };
}

/// A status of AFD's to an option, its refusals named.
pub fn refusal(status: windows.NTSTATUS) Error!void {
    if (comptime !is_windows) unreachable; // unreachable: AFD is Windows only
    return switch (status) {
        .SUCCESS => {},
        // WSAENOPROTOOPT and WSAEINVAL: an option this system lacks, or a
        // value it refuses.
        .NOT_SUPPORTED, .INVALID_PARAMETER, .INVALID_DEVICE_REQUEST => error.OptionUnsupported,
        .ACCESS_DENIED => error.AccessDenied,
        .INSUFFICIENT_RESOURCES, .NO_MEMORY => error.SystemResources,
        else => |other| windows.unexpectedStatus(other),
    };
}
