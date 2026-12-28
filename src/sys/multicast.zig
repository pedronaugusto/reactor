//! A datagram socket's multicast groups: the protocol-independent calls of
//! RFC 3678 (`MCAST_JOIN_GROUP` and its kin), NetBSD's older ones, and the
//! interface a socket's own multicast goes out by. The checks of what is
//! asked are the caller's (`ext/net/multicast.zig`).
const builtin = @import("builtin");
const std = @import("std");
const posix = std.posix;
const net = std.Io.net;
const windows = std.os.windows;
const Threaded = std.Io.Threaded;
const seam = @import("seam");
const afd = @import("afd.zig");
const options = @import("options.zig");

const os = builtin.target.os.tag;
const is_windows = os == .windows;
const Handle = net.Socket.Handle;

/// Why a group was not joined or left.
pub const Error = seam.GroupError;

/// RFC 3678's `group_source_req`, whose first part is its `group_req`.
/// Darwin packs it to 4 bytes; elsewhere an address is aligned to 8.
const Request = extern struct {
    interface: u32,
    gap: [if (os.isDarwin()) 0 else 4]u8 = @splat(0),
    group: [128]u8 = @splat(0),
    source: [128]u8 = @splat(0),
};

/// Joins or leaves `group` on `index`, 0 for the system's choice: all of
/// it, or `source` alone. The addresses are of the socket's family.
pub fn member(handle: Handle, change: seam.GroupChange, group: *const net.IpAddress, source: ?*const net.IpAddress, index: u32) Error!void {
    const level: i32 = if (group.* == .ip4) 0 else 41;
    if (os == .netbsd or os == .openbsd) return older(handle, change, group, source, index, level);
    var request: Request = .{ .interface = index };
    put(&request.group, group);
    if (source) |from| put(&request.source, from);
    const name: u32 = switch (change) {
        .join => if (os == .linux) (if (source == null) 42 else 46) else if (is_windows) (if (source == null) 41 else 45) else if (source == null) 80 else 82,
        .leave => if (os == .linux) (if (source == null) 45 else 47) else if (is_windows) (if (source == null) 42 else 46) else if (source == null) 81 else 83,
    };
    const bytes = std.mem.asBytes(&request)[0..if (source == null) @offsetOf(Request, "source") else @sizeOf(Request)];
    if (is_windows) return status(handle, change, afd.option(handle, .set, level, name, bytes).status);
    // Linux lets a group joined whole be narrowed to one source, by a leave too, and says so of neither. To stop
    // ignoring a source it ignores none of changes nothing, and has this answer of a group joined whole alone.
    if (os == .linux and source != null and options.answered(handle, .{ .level = level, .name = 44 }, bytes) == .ADDRNOTAVAIL) return if (change == .join) error.AlreadyJoined else error.NotJoined;
    if (os == .linux and change == .join) {
        // By default a socket hears the groups any socket of the machine has joined: IP_MULTICAST_ALL, and from
        // Linux 4.20 IPV6_MULTICAST_ALL, which an older kernel refuses.
        const off: c_int = 0;
        options.written(options.answered(handle, .{ .level = level, .name = if (level == 0) 49 else 29 }, std.mem.asBytes(&off))) catch |err| switch (err) {
            error.OptionUnsupported => {},
            else => |e| return e,
        };
    }
    return answer(change, source != null, index, options.answered(handle, .{ .level = level, .name = name }, bytes));
}

fn put(storage: *[128]u8, address: *const net.IpAddress) void {
    var posix_address: Threaded.PosixAddress = undefined;
    const len = Threaded.addressToPosix(address, &posix_address);
    @memcpy(storage[0..len], std.mem.asBytes(&posix_address)[0..len]);
}

/// NetBSD's and OpenBSD's groups: `ip_mreq`, whose interface may be an index
/// written as an address of 0.0.0.0/8, and `ipv6_mreq`. No sources.
fn older(handle: Handle, change: seam.GroupChange, group: *const net.IpAddress, source: ?*const net.IpAddress, index: u32, level: i32) Error!void {
    if (source != null) return error.OptionUnsupported;
    const option: options.Option = .{ .level = level, .name = if (change == .join) 12 else 13 };
    return switch (group.*) {
        .ip4 => |g| {
            const request: extern struct { group: [4]u8, interface: u32 } = .{ .group = g.bytes, .interface = std.mem.nativeToBig(u32, index) };
            return answer(change, false, index, options.answered(handle, option, std.mem.asBytes(&request)));
        },
        .ip6 => |g| {
            const request: extern struct { group: [16]u8, interface: u32 } = .{ .group = g.bytes, .interface = index };
            return answer(change, false, index, options.answered(handle, option, std.mem.asBytes(&request)));
        },
    };
}

fn answer(change: seam.GroupChange, one_source: bool, index: u32, err: posix.E) Error!void {
    return switch (err) {
        .ADDRINUSE => error.AlreadyJoined,
        // A source heard already, and on the BSDs an interface that is not there.
        .ADDRNOTAVAIL => if (change == .leave) error.NotJoined else if (one_source and (os == .linux or index == 0 or hasInterface(index))) error.AlreadyJoined else error.InterfaceUnavailable,
        // One source asked of a group joined whole, or the other way about.
        .INVAL => if (change == .leave) error.NotJoined else if (one_source or os.isBSD()) error.AlreadyJoined else error.OptionUnsupported,
        .NODEV, .NXIO => error.InterfaceUnavailable,
        .TOOMANYREFS => error.TooManyGroups,
        .NOBUFS => if (os == .linux) error.TooManyGroups else error.SystemResources,
        else => options.written(err),
    };
}

fn hasInterface(index: u32) bool {
    if (!os.isBSD()) return true;
    const c = struct {
        extern "c" fn if_indextoname(index: c_uint, name: *[posix.IFNAMESIZE]u8) ?[*:0]u8;
    };
    var name: [posix.IFNAMESIZE]u8 = undefined;
    return c.if_indextoname(index, &name) != null;
}

fn status(handle: Handle, change: seam.GroupChange, given: windows.NTSTATUS) Error!void {
    return switch (given) {
        // One source, joined again.
        .ADDRESS_ALREADY_EXISTS => error.AlreadyJoined,
        // A group joined whole and asked for again, whole or for one source, or the other way about, or one source left
        // of a group not joined for any; and whatever is asked of a stream socket.
        .INVALID_PARAMETER => if (isStream(handle)) error.OptionUnsupported else if (change == .join) error.AlreadyJoined else error.NotJoined,
        .INVALID_ADDRESS => if (change == .join) error.InterfaceUnavailable else error.NotJoined,
        else => options.refusal(given),
    };
}

/// Whether Windows' `handle` is TCP's, which alone has this option.
fn isStream(handle: Handle) bool {
    _ = options.get(handle, options.nodelay) catch return false;
    return true;
}

/// The interface what the socket sends to a group goes out by; 0 gives the
/// choice back to the system, which Apple's take back for IPv4 alone.
pub fn outgoing(handle: Handle, family: net.IpAddress.Family, index: u32) options.InterfaceError!void {
    const option: options.Option = if (family == .ip4) .{ .level = 0, .name = if (os == .linux) 32 else 9 } else .{ .level = 41, .name = if (os == .linux) 17 else 9 };
    // IPv6's is an index. IPv4's was an address: Windows and NetBSD take an
    // index as one of 0.0.0.0/8, the others in an `ip_mreqn`.
    const plain: u32 = if (family == .ip4) std.mem.nativeToBig(u32, index) else index;
    const wide: extern struct { group: u32 = 0, address: u32 = 0, index: u32 } = .{ .index = index };
    if (is_windows) {
        var value = plain;
        return switch (afd.option(handle, .set, option.level, option.name, std.mem.asBytes(&value)).status) {
            .NOT_FOUND => error.AddressUnavailable,
            else => |given| options.refusal(given),
        };
    }
    if (os.isDarwin() and family == .ip6 and index == 0 and choseNone(handle, option)) return;
    // The address 0.0.0.0 gives IPv4's choice back everywhere; Apple's systems refuse the index 0.
    const bytes = if (family == .ip6 or index == 0 or os == .netbsd or os == .openbsd) std.mem.asBytes(&plain) else std.mem.asBytes(&wide);
    return switch (options.answered(handle, option, bytes)) {
        .NODEV, .NXIO, .ADDRNOTAVAIL => error.AddressUnavailable,
        // The BSDs' answer to an index past their last interface.
        .INVAL => if (index != 0 and !hasInterface(index)) error.AddressUnavailable else error.OptionUnsupported,
        else => |given| options.written(given),
    };
}

fn choseNone(handle: Handle, option: options.Option) bool {
    var index: u32 = 0;
    var len: posix.socklen_t = @sizeOf(u32);
    return posix.errno(posix.system.getsockopt(handle, option.level, option.name, std.mem.asBytes(&index), &len)) == .SUCCESS and index == 0;
}
