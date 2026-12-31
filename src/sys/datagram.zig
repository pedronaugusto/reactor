//! What a datagram socket can say of each datagram: the options that ask for
//! it, the control messages it comes in, and Linux's receive of many at once.
//! The control messages' payloads are the caller's to read and write.
const builtin = @import("builtin");
const std = @import("std");
const posix = std.posix;
const net = std.Io.net;
const linux = std.os.linux;
const Threaded = std.Io.Threaded;
const seam = @import("seam");
const options = @import("options.zig");
const message_windows = @import("message/windows.zig");
const Option = options.Option;

const os = builtin.target.os.tag;
const is_windows = os == .windows;
const Handle = net.Socket.Handle;

const ip4_level = 0;
const ip6_level = 41;
const udp_level = 17;
const socket_level: i32 = if (is_windows) std.os.windows.ws2_32.SOL.SOCKET else posix.SOL.SOCKET;

/// A name's number on each system; null where it has none reactor knows.
const Numbers = struct {
    linux: ?u32 = null,
    apple: ?u32 = null,
    freebsd: ?u32 = null,
    netbsd: ?u32 = null,
    openbsd: ?u32 = null,
    windows: ?u32 = null,

    fn here(n: Numbers) ?u32 {
        if (os.isDarwin()) return n.apple;
        return switch (os) {
            .linux => n.linux,
            .freebsd => n.freebsd,
            .netbsd => n.netbsd,
            .openbsd => n.openbsd,
            .windows => n.windows,
            else => null,
        };
    }
};

/// Linux's number for a time in nanoseconds, by architecture.
const linux_time: ?u32 = if (os == .linux) posix.SO.TIMESTAMPNS_OLD else null;

fn option(level: i32, comptime numbers: Numbers) ?Option {
    return if (comptime numbers.here()) |name| .{ .level = level, .name = name } else null;
}

const marks4 = option(ip4_level, .{ .linux = 13, .apple = 27, .freebsd = 68, .windows = 50 });
const marks6 = option(ip6_level, .{ .linux = 66, .apple = 35, .freebsd = 57, .netbsd = 57, .openbsd = 57, .windows = 50 });
/// `UDP_GRO`, and Windows' `UDP_RECV_MAX_COALESCED_SIZE`. Windows on ARM64
/// joins datagrams and does not say the size they had, so it is not asked.
const joined = option(udp_level, .{ .linux = 104, .windows = if (builtin.target.cpu.arch.isAARCH64()) null else 3 });
const joined_value: c_int = if (is_windows) longest else 1;
const local4 = option(ip4_level, .{ .linux = 8, .apple = 26, .freebsd = 7, .netbsd = 7, .openbsd = 7, .windows = 19 });
const local6 = option(ip6_level, .{ .linux = 49, .apple = 61, .freebsd = 36, .netbsd = 36, .openbsd = 36, .windows = 19 });
const time_asked = option(socket_level, .{ .linux = linux_time, .apple = 0x400, .freebsd = 0x400, .netbsd = 0x2000, .openbsd = 0x800 });
/// Linux's are the path MTU settings, asked for `PMTUDISC_PROBE`: whole, and
/// longer than the path is believed to take too.
const whole4 = option(ip4_level, .{ .linux = 10, .apple = 28, .freebsd = 67, .windows = 14 });
const whole6 = option(ip6_level, .{ .linux = 23, .apple = 62, .freebsd = 62, .netbsd = 62, .openbsd = 62, .windows = 14 });
const whole_value: c_int = if (os == .linux) 3 else 1;
/// Linux's IPv6 cuts a datagram longer than its own link all the same,
/// without this one (`IPV6_DONTFRAG`).
const whole6_link = option(ip6_level, .{ .linux = 62 });
/// The option a send of several segments goes by, asked only whether it is
/// there (`UDP_SEGMENT`, `UDP_SEND_MSG_SIZE`).
const segmented = option(udp_level, .{ .linux = 103, .windows = 2 });
/// How many segments a system that has them takes of one send. Linux has
/// taken 128 since 6.9, and tells nobody. Windows documents no limit; Server
/// 2025 took 2,000 of a byte each, and an older one may take fewer.
const most_segments: u16 = if (is_windows) 512 else 64;

/// A control message by the system's numbers: the level and the type its
/// header holds.
pub const Kind = struct { level: i32, type: i32 };

fn kind(level: i32, comptime numbers: Numbers) ?Kind {
    return if (comptime numbers.here()) |number| .{ .level = level, .type = @intCast(number) } else null;
}

/// The control messages a datagram comes or goes with, as this system
/// numbers them; null where it has none. The payload is laid out as the
/// system lays it out, in the machine's byte order but for addresses.
pub const control = struct {
    /// An IPv4 datagram's traffic class as it came, whose two low bits are
    /// the ECN mark (`DatagramOptions.marks`). One byte; on Windows a C
    /// int, the mark alone.
    pub const received_mark4: ?Kind = kind(ip4_level, .{ .linux = 1, .apple = 27, .freebsd = 68, .windows = 50 });
    /// An IPv6 datagram's. A C int.
    pub const received_mark6: ?Kind = kind(ip6_level, .{ .linux = 67, .apple = 36, .freebsd = 61, .netbsd = 61, .openbsd = 61, .windows = 50 });
    /// The traffic class an IPv4 datagram is sent with. A C int, on FreeBSD
    /// one byte; on Windows the ECN mark alone, which may say that the
    /// sender knows ECN (1, 2) and not that the path is full: Windows refuses
    /// a 3 (`MessageOversize`).
    pub const mark4: ?Kind = kind(ip4_level, .{ .linux = 1, .apple = 3, .freebsd = 3, .windows = 50 });
    /// The one an IPv6 datagram is sent with. A C int; on Windows the mark,
    /// as `mark4`.
    pub const mark6: ?Kind = kind(ip6_level, .{ .linux = 67, .apple = 36, .freebsd = 61, .netbsd = 61, .openbsd = 61, .windows = 50 });
    /// How long each datagram was of those one read joined, the last maybe
    /// shorter (`DatagramOptions.coalesced`). A C int. A datagram that came
    /// alone may come without it.
    pub const coalesced: ?Kind = kind(udp_level, .{ .linux = 104, .windows = 3 });
    /// How long each datagram is that a send's bytes are cut into, the last
    /// maybe shorter, at most `DatagramsTook.segments` of them. A `u16` on
    /// Linux, a `u32` on Windows.
    pub const segment: ?Kind = kind(udp_level, .{ .linux = 103, .windows = 2 });
    /// The address of this machine an IPv4 datagram came to
    /// (`DatagramOptions.local_address`), and, sent, the one it goes out
    /// from. On Linux and Apple's systems `in_pktinfo`: the interface, a
    /// `u32`, the machine's own address, which a send names, and the
    /// address in the datagram, 4 bytes each. On Windows the address and
    /// then the interface. On the BSDs the address alone.
    pub const local4: ?Kind = kind(ip4_level, .{ .linux = 8, .apple = 26, .freebsd = 7, .netbsd = 7, .openbsd = 7, .windows = 19 });
    /// An IPv6 datagram's. `in6_pktinfo` on every system: the address, 16
    /// bytes, then the interface, a `u32`.
    pub const local6: ?Kind = kind(ip6_level, .{ .linux = 50, .apple = 46, .freebsd = 46, .netbsd = 46, .openbsd = 46, .windows = 19 });
    /// When the system had the datagram (`DatagramOptions.time`). On Linux
    /// a `timespec` and on Apple's systems and the BSDs a `timeval`, both of
    /// the wall clock; on Windows a `u64`, the performance counter's ticks,
    /// 0 for a datagram no adapter brought, as over loopback.
    pub const time: ?Kind = kind(socket_level, .{ .linux = linux_time, .apple = 2, .freebsd = 2, .netbsd = 8, .openbsd = 4, .windows = 0x300A });
};

/// What a socket is asked with: the system's calls, or on Windows Winsock's,
/// for a socket made there.
pub const Way = enum { plain, winsock };

/// Asks of a socket not yet bound what `asks` says, and answers what the
/// system took. `both`: an IPv6 socket that hears IPv4 is asked for both
/// families, and yes is for the two. Windows' driver alone (`plain`)
/// carries no control data, so there only what needs none is asked.
pub fn ask(handle: Handle, family: net.IpAddress.Family, both: bool, asks: seam.DatagramAsks, way: Way) seam.DatagramsTook {
    const carries = !is_windows or way == .winsock;
    const s: Socket = .{ .handle = handle, .way = way };
    const ip6 = family == .ip6;
    const ip4 = !ip6 or both;
    return .{
        .marks = carries and asks.marks and (!ip6 or s.on(marks6, 1)) and (!ip4 or s.on(marks4, 1)),
        .coalesced = carries and asks.coalesced and s.on(joined, joined_value),
        .unfragmented = asks.unfragmented and (!ip6 or (s.on(whole6, whole_value) and (whole6_link == null or s.on(whole6_link, 1)))) and (!ip4 or s.on(whole4, whole_value)),
        .local_address = carries and asks.local_address and (!ip6 or s.on(local6, 1)) and (!ip4 or s.on(local4, 1)),
        .time = carries and asks.time and s.timed(),
        .segments = if (carries and s.cuts()) most_segments else 1,
    };
}

const Socket = struct {
    handle: Handle,
    way: Way,

    /// Whether the system took the option.
    fn on(s: Socket, wanted: ?Option, value: c_int) bool {
        if (is_windows and s.way == .winsock) {
            const o = wanted orelse return false;
            return message_windows.set(s.handle, o.level, o.name, @bitCast(value));
        }
        options.set(s.handle, wanted, value) catch |err| switch (err) {
            // Every one is a no: the caller goes on without it.
            error.OptionUnsupported, error.AccessDenied, error.SystemResources, error.Unexpected => return false,
        };
        return true;
    }

    fn timed(s: Socket) bool {
        if (is_windows) return message_windows.timestamps(s.handle);
        return s.on(time_asked, 1);
    }

    /// Whether the system cuts one send into many datagrams.
    fn cuts(s: Socket) bool {
        const o = segmented orelse return false;
        if (is_windows) return message_windows.has(s.handle, o.level, o.name);
        _ = options.get(s.handle, o) catch |err| switch (err) {
            error.OptionUnsupported, error.AccessDenied, error.SystemResources, error.Unexpected => return false,
        };
        return true;
    }
};

/// Why the system did not send `message`: the one table for a send alone,
/// for many in a call and for a batch's, on every backend of POSIX. A
/// firewall's refusal (`EPERM`) is `AccessDenied`. An address nothing can go
/// to from here (`EADDRNOTAVAIL`), for which std's sends have no name of
/// their own, is `NetworkUnreachable`.
///
/// With control data the system also refuses the two together: a segment
/// longer than the path takes, more segments than it has, a card that cannot
/// sum them, a message it does not know. Each is `MessageOversize`; without
/// control data the same answer is a bug of the caller's.
pub fn refused(message: *const net.OutgoingMessage, e: posix.E) net.Socket.SendError {
    if (message.control.len > 0) switch (e) {
        .INVAL, .IO, .NOPROTOOPT, .OPNOTSUPP => return error.MessageOversize,
        else => {},
    };
    return switch (e) {
        .ACCES, .PERM => error.AccessDenied,
        .ALREADY => error.FastOpenAlreadyInProgress,
        .CONNRESET => error.ConnectionResetByPeer,
        .MSGSIZE => error.MessageOversize,
        .NOBUFS, .NOMEM => error.SystemResources,
        .PIPE, .NOTCONN => error.SocketUnconnected,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .HOSTUNREACH => error.HostUnreachable,
        .NETUNREACH, .ADDRNOTAVAIL => error.NetworkUnreachable,
        .TIMEDOUT => error.ConnectionTimedOut,
        .NETDOWN => error.NetworkDown,
        .CONNREFUSED => error.ConnectionRefused,
        .BADF, .DESTADDRREQ, .FAULT, .INVAL, .ISCONN, .NOTSOCK, .OPNOTSUPP, .AGAIN => Threaded.errnoBug(e),
        else => posix.unexpectedErrno(e),
    };
}

/// No datagram of the internet protocols is longer, nor what a system joins
/// of several.
pub const longest = 65_535;

/// The most datagrams one call takes.
const most = 64;

/// How many datagrams `buffer_len` bytes and so many messages take of one
/// receive on Linux, each with room for the longest; below two the receive
/// is an ordinary one. A look at the queue would find its first each time,
/// and there is one urgent byte.
pub fn several(messages: usize, buffer_len: usize, flags: net.ReceiveFlags) usize {
    if (flags.peek or flags.oob) return 0;
    return @min(messages, buffer_len / longest, most);
}

/// The datagrams that wait at `fd` now, into `messages`, as many as
/// `several` allowed, each in its own `longest` bytes of `buffer`: how many
/// came. `AGAIN` when none waits. `recvmmsg`; Linux's.
pub fn receiveWaiting(fd: Handle, messages: []net.IncomingMessage, buffer: []u8, flags: u32) struct { linux.E, usize } {
    if (comptime os != .linux) unreachable; // unreachable: only where the kernel has recvmmsg
    var headers: [most]linux.mmsghdr = undefined;
    var addresses: [most]Threaded.PosixAddress = undefined;
    var iovecs: [most]posix.iovec = undefined;
    const n = @min(messages.len, buffer.len / longest, most);
    for (messages[0..n], headers[0..n], addresses[0..n], iovecs[0..n], 0..) |*m, *h, *a, *v, i| {
        v.* = .{ .base = buffer[i * longest ..].ptr, .len = longest };
        h.* = .{ .hdr = .{ .name = &a.any, .namelen = @sizeOf(Threaded.PosixAddress), .iov = v[0..1], .iovlen = 1, .control = m.control.ptr, .controllen = m.control.len, .flags = 0 }, .len = 0 };
    }
    while (true) {
        const rc = linux.recvmmsg(fd, &headers, @intCast(n), flags | linux.MSG.DONTWAIT, null);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                for (messages[0..rc], headers[0..rc], addresses[0..rc], 0..) |*m, *h, *a, i| fill(m, buffer[i * longest ..][0..longest], h.len, a, h.hdr.controllen, h.hdr.flags);
                return .{ .SUCCESS, rc };
            },
            .INTR => {},
            else => |e| return .{ e, 0 },
        }
    }
}

/// `message` as the kernel filled it: `buffer` holds the datagram, `n` bytes
/// long, which with `MSG_TRUNC` asked for is the whole length of one that was
/// cut, past the buffer's end; `control_len` is what of the caller's control
/// room it wrote.
pub fn fill(message: *net.IncomingMessage, buffer: []u8, n: usize, address: *const Threaded.PosixAddress, control_len: usize, flags: u32) void {
    message.* = .{
        .from = Threaded.addressFromPosix(address),
        .data = buffer[0..@min(n, buffer.len)],
        .control = message.control[0..@min(control_len, message.control.len)],
        .flags = .{
            .eor = flags & posix.MSG.EOR != 0,
            .trunc = flags & posix.MSG.TRUNC != 0,
            .ctrunc = flags & posix.MSG.CTRUNC != 0,
            .oob = flags & posix.MSG.OOB != 0,
            .errqueue = if (@hasDecl(posix.MSG, "ERRQUEUE")) flags & posix.MSG.ERRQUEUE != 0 else false,
        },
    };
}
