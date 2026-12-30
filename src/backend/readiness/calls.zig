//! The calls a readiness backend makes: at once, in case the descriptor is
//! ready already, and again each time the kernel says it became ready.
//! None of them waits. Each errno is mapped as `Io.Threaded` maps it for
//! the same call, so a program sees the same errors on either `Io`.
//!
//! Sockets are read and written with `MSG_DONTWAIT`, whatever their mode,
//! except where a send ignores it (Darwin, `socket.send_honors_dontwait`):
//! the backend puts a socket there in non-blocking mode before it writes.
//! Other descriptors are called only once they are ready, in their own
//! mode: one read takes what is there (`readReady`), and one write is kept
//! within the room the kernel counted for it (`counts_room`), or else within
//! what a pipe takes whole (a write may always be short).
const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const net = Io.net;
const posix = std.posix;
const Threaded = Io.Threaded;
const E = posix.E;

const op = @import("../op.zig");
const datagram = @import("../../sys/datagram.zig");
const file = @import("../../sys/file.zig");
const sys_options = @import("../../sys/options.zig");
const sys_poll = @import("../../sys/poll.zig");
const sys_socket = @import("../../sys/socket.zig");

const Direction = @import("records.zig").Direction;
const How = @import("Waiter.zig").How;

const bug = Threaded.errnoBug;

fn unexpected(e: E) error{Unexpected} {
    return posix.unexpectedErrno(e);
}

/// The most one write to a descriptor in blocking mode moves once it is
/// writable, where no room is counted for it: what a pipe takes whole
/// (POSIX's `PIPE_BUF`; a page on Linux).
pub const atomic_write: usize = if (builtin.target.os.tag == .linux) 4096 else 512;

/// Whether the poller counts a pipe's or a socket's room for a write
/// (kqueue's `EVFILT_WRITE` on Darwin says it in `data`): a write in
/// blocking mode of up to that many bytes does not wait (unless another
/// writer takes the room first, as with any blocking write), and one call
/// moves them all instead of `atomic_write` per readiness. A terminal's count is
/// no such room (written as it counts, its output's expansion waits), so
/// only pipes and sockets are taken at their count (`roomCounted`).
/// FreeBSD's kqueue counts too, but a blocking pipe there hands a large
/// write to the reader directly (`PIPE_MINDIRECT`) and waits for it to be
/// read; epoll counts nothing.
pub const counts_room = builtin.target.os.tag.isDarwin();

const have_accept4 = !Threaded.socket_flags_unsupported;
const have_sendmmsg = builtin.target.os.tag == .linux;
const nonblock_flag: usize = 1 << @bitOffsetOf(posix.O, "NONBLOCK");

/// The descriptor an operation waits on, and which way.
pub fn subject(operation: Io.Operation) struct { Io.File.Handle, Direction } {
    return switch (operation) {
        .file_read_streaming => |o| .{ o.file.handle, .read },
        .file_write_streaming => |o| .{ o.file.handle, .write },
        .net_read => |o| .{ o.socket_handle, .read },
        .net_write => |o| .{ o.socket_handle, .write },
        .net_receive => |o| .{ o.socket_handle, .read },
        .net_send => |o| .{ o.socket_handle, .write },
        .device_io_control => |o| .{ o.file.handle, .read },
    };
}

pub fn howOf(operation: Io.Operation) How {
    return switch (operation) {
        .file_read_streaming => |o| if (o.file.flags.nonblocking) .call else .ready_then_call,
        .file_write_streaming => |o| if (o.file.flags.nonblocking) .call else .ready_then_call,
        else => .call,
    };
}

/// `operation` made now. Null when it would wait: a socket's call, which
/// passes `MSG_DONTWAIT`, or a read of a file in blocking mode that has
/// nothing (`readReady`); a file in non-blocking mode reports `WouldBlock`,
/// as std's own `Io` does. `room`: the most a write to a descriptor in
/// blocking mode moves (`atomic_write` where nothing counted its room).
/// `may_wait`: the descriptor can be waited on. A file that cannot (a
/// regular one) is read as it is.
pub fn make(operation: Io.Operation, room: usize, may_wait: bool) ?Io.Operation.Result {
    return switch (operation) {
        .net_read => |r| if (netRead(r)) |result| .{ .net_read = result } else null,
        .net_write => |w| if (netWrite(w)) |result| .{ .net_write = result } else null,
        .net_receive => |r| if (netReceive(r)) |result| .{ .net_receive = result } else null,
        .net_send => |s| if (netSend(s)) |result| .{ .net_send = result } else null,
        .file_read_streaming => |r| if (fileRead(r, may_wait)) |result| .{ .file_read_streaming = result } else null,
        .file_write_streaming => |w| .{ .file_write_streaming = fileWrite(w, room) },
        .device_io_control => unreachable, // unreachable: device control runs borrowed, never on a loop
    };
}

/// What a completed call says of what is left: a read reports how much it
/// took of what its call asked for (less means it took all there was, from
/// a TCP socket: `isTcp`) and whether it asked for control data, a stream
/// write that sent less than its call handed over filled the socket.
/// The readiness core keeps a descriptor it knows to be drained from being
/// called again before its next event. Datagram receives say nothing of
/// what remains. A file write says how much it moved, which the room
/// counted for it loses.
pub const Progress = union(enum) {
    other,
    read: struct { got: usize, asked: usize, control: bool },
    short_write,
    wrote: usize,
};

pub fn progress(operation: Io.Operation, result: Io.Operation.Result) Progress {
    return switch (operation) {
        .net_read => |r| if (result.net_read) |got| .{ .read = .{ .got = got.data_len, .asked = asked(r.data), .control = r.control.len != 0 } } else |_| .other,
        .net_write => |w| if (result.net_write) |n| (if (cutShort(w, n)) .short_write else .other) else |_| .other,
        .file_write_streaming => if (result.file_write_streaming) |n| .{ .wrote = n } else |_| .other,
        else => .other,
    };
}

/// How many bytes one call reads into `data`, which may be less than all of
/// it holds: a call takes so many pieces, and so much (`gather`).
fn asked(data: []const []u8) usize {
    var iovecs: [Threaded.max_iovecs_len]posix.iovec = undefined;
    const count = gather(&iovecs, data);
    var n: usize = 0;
    for (iovecs[0..count]) |v| n += v.len;
    return n;
}

/// Whether a write that sent `n` bytes sent less than its call handed over,
/// which may be less than all of it: a call takes so many pieces, and so
/// much.
fn cutShort(w: Io.Operation.NetWrite, n: usize) bool {
    if (n >= w.header.len + writeTotal(w.data, w.splat)) return false;
    var iovecs: [Threaded.max_iovecs_len]posix.iovec_const = undefined;
    var splat: [Threaded.splat_buffer_size]u8 = undefined;
    const count = scatter(&iovecs, &splat, w.header, w.data, w.splat, file.max_rw);
    var handed: usize = 0;
    for (iovecs[0..count]) |v| handed += v.len;
    return n < handed;
}

fn writeTotal(data: []const []const u8, splat: usize) usize {
    if (data.len == 0) return 0;
    var n: usize = 0;
    for (data[0 .. data.len - 1]) |d| n += d.len;
    return n + data[data.len - 1].len * splat;
}

/// Whether `fd` is a TCP socket, the one whose short read means it is
/// drained: a read of any other may stop at the end of a message with the
/// next one queued (a datagram, a sequenced packet, what a Unix stream
/// socket was sent with control data). Only TCP has a `TCP_NODELAY` to ask,
/// but on Darwin a connected Unix socket answers it too: there the level is
/// not looked at, and the number is `LOCAL_PEERCRED`'s. No Unix option has
/// `TCP_KEEPALIVE`'s.
pub fn isTcp(fd: posix.fd_t) bool {
    const option = (if (comptime builtin.target.os.tag.isDarwin()) sys_options.keep_idle else sys_options.nodelay) orelse return false;
    var value: i32 = 0;
    var len: posix.socklen_t = @sizeOf(i32);
    const rc = posix.system.getsockopt(fd, option.level, option.name, std.mem.asBytes(&value), &len); // the option is an int, its length given
    return posix.errno(rc) == .SUCCESS;
}

/// Whether the room the poller counts for writes to `fd` is room a write
/// in blocking mode takes without waiting: a pipe's or a socket's
/// (`counts_room`).
pub fn roomCounted(fd: posix.fd_t) bool {
    if (comptime !counts_room) return false;
    var st: std.c.Stat = undefined;
    if (posix.errno(std.c.fstat(fd, &st)) != .SUCCESS) return false;
    const mode: u32 = st.mode;
    return std.c.S.ISFIFO(mode) or std.c.S.ISSOCK(mode);
}

/// Whether `fd` is ready `direction`'s way now (an error or a hang-up
/// counts: the call then reports it). So does a descriptor that is not
/// open, a number no descriptor has included, which `poll` itself skips.
pub fn ready(fd: posix.fd_t, direction: Direction) bool {
    if (fd < 0) return true;
    // Darwin's `poll` waits off the CPU when nothing is ready: `select`.
    if (comptime builtin.target.os.tag.isDarwin()) if (direction != .priority) {
        const interest: sys_poll.Interest = if (direction == .read) .readable else .writable;
        const answer = sys_poll.descriptors(&.{.{ .handle = fd, .interest = interest }}, sys_poll.look) catch return true;
        return answer != null;
    };
    const events: i16 = switch (direction) {
        .read => posix.POLL.IN,
        .write => posix.POLL.OUT,
        .priority => posix.POLL.PRI,
    };
    var fds = [1]posix.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    while (true) {
        const rc = posix.system.poll(&fds, 1, 0);
        switch (posix.errno(rc)) {
            .SUCCESS => return rc > 0,
            .INTR => continue,
            // No room to ask: let the call answer.
            else => return true,
        }
    }
}

// Sockets.

/// A read's buffers, as many and as much of them as one call takes.
fn gather(iovecs: []posix.iovec, data: []const []u8) usize {
    var n: usize = 0;
    var room = file.max_rw;
    for (data) |d| {
        if (n == iovecs.len or room == 0) break;
        if (d.len == 0) continue;
        iovecs[n] = .{ .base = d.ptr, .len = @min(d.len, room) };
        room -= iovecs[n].len;
        n += 1;
    }
    return n;
}

/// A write's buffers as `Threaded` lays them out: the header, the data,
/// and the splat (a one-byte pattern expanded through `splat_buffer`), at
/// most `limit` bytes.
fn scatter(iovecs: []posix.iovec_const, splat_buffer: *[Threaded.splat_buffer_size]u8, header: []const u8, data: []const []const u8, splat: usize, limit: usize) usize {
    var n: usize = 0;
    var room = limit;
    const add = struct {
        fn f(v: []posix.iovec_const, count: *usize, left: *usize, bytes: []const u8) void {
            if (bytes.len == 0 or count.* == v.len or left.* == 0) return;
            const len = @min(bytes.len, left.*);
            v[count.*] = .{ .base = bytes.ptr, .len = len };
            count.* += 1;
            left.* -= len;
        }
    }.f;
    add(iovecs, &n, &room, header);
    for (data[0 .. data.len - 1]) |d| add(iovecs, &n, &room, d);
    const pattern = data[data.len - 1];
    switch (splat) {
        0 => {},
        1 => add(iovecs, &n, &room, pattern),
        else => if (pattern.len == 1) {
            const len = @min(splat, splat_buffer.len);
            @memset(splat_buffer[0..len], pattern[0]);
            var remaining = splat;
            while (remaining > 0 and n < iovecs.len and room > 0) {
                const chunk = @min(remaining, len);
                add(iovecs, &n, &room, splat_buffer[0..chunk]);
                remaining -= chunk;
            }
        } else for (0..@min(splat, iovecs.len)) |_| add(iovecs, &n, &room, pattern),
    }
    return n;
}

fn netRead(r: Io.Operation.NetRead) ?Io.Operation.NetRead.Error!net.Stream.ReadResult {
    var iovecs: [Threaded.max_iovecs_len]posix.iovec = undefined;
    var nowhere: [1]u8 = undefined;
    var count = gather(&iovecs, r.data);
    if (count == 0) {
        // Room for control data alone: Darwin takes no message without a piece.
        iovecs[0] = .{ .base = &nowhere, .len = 0 };
        count = 1;
    }
    var msg: posix.msghdr = .{ .name = null, .namelen = 0, .iov = &iovecs, .iovlen = @intCast(count), .control = if (r.control.len == 0) null else r.control.ptr, .controllen = @intCast(r.control.len), .flags = 0 };
    const flags: u32 = posix.MSG.DONTWAIT | close_on_exec;
    // One buffer and no control messages: `recv`, which costs less than
    // `recvmsg` (~7% on Darwin for a 64-byte message).
    const simple = count == 1 and r.control.len == 0;
    while (true) {
        const rc = if (simple)
            posix.system.recvfrom(r.socket_handle, iovecs[0].base, iovecs[0].len, posix.MSG.DONTWAIT, null, null)
        else
            posix.system.recvmsg(r.socket_handle, &msg, flags);
        return switch (posix.errno(rc)) {
            .SUCCESS => if (simple) .{ .data_len = @intCast(rc) } else .{ .data_len = @intCast(rc), .control_len = @intCast(msg.controllen), .control_truncated = msg.flags & posix.MSG.CTRUNC != 0 },
            .INTR => continue,
            .AGAIN => null,
            .NOBUFS, .NOMEM => error.SystemResources,
            .NOTCONN, .PIPE => error.SocketUnconnected,
            .CONNRESET => error.ConnectionResetByPeer,
            .TIMEDOUT => error.ConnectionTimedOut,
            .NETDOWN => error.NetworkDown,
            .INVAL, .FAULT, .BADF => |e| bug(e),
            else => |e| unexpected(e),
        };
    }
}

fn netWrite(w: Io.Operation.NetWrite) ?Io.Operation.NetWrite.Error!usize {
    var iovecs: [Threaded.max_iovecs_len]posix.iovec_const = undefined;
    var splat: [Threaded.splat_buffer_size]u8 = undefined;
    var count = scatter(&iovecs, &splat, w.header, w.data, w.splat, file.max_rw);
    if (count == 0) {
        if (w.control.len == 0) return 0;
        // Control data alone: Darwin takes no message without a piece.
        iovecs[0] = .{ .base = &splat, .len = 0 };
        count = 1;
    }
    const msg: posix.msghdr_const = .{ .name = null, .namelen = 0, .iov = &iovecs, .iovlen = @intCast(count), .control = if (w.control.len == 0) null else w.control.ptr, .controllen = @intCast(w.control.len), .flags = 0 };
    // One piece and no control messages: `send`, cheaper than `sendmsg`.
    const simple = count == 1 and w.control.len == 0;
    while (true) {
        const rc = if (simple)
            posix.system.sendto(w.socket_handle, iovecs[0].base, iovecs[0].len, posix.MSG.DONTWAIT | posix.MSG.NOSIGNAL, null, 0)
        else
            posix.system.sendmsg(w.socket_handle, &msg, posix.MSG.DONTWAIT | posix.MSG.NOSIGNAL);
        return switch (posix.errno(rc)) {
            .SUCCESS => @as(usize, @intCast(rc)),
            .INTR => continue,
            .AGAIN => null,
            .ALREADY => error.FastOpenAlreadyInProgress,
            .CONNRESET => error.ConnectionResetByPeer,
            .NOBUFS, .NOMEM => error.SystemResources,
            .PIPE, .NOTCONN => error.SocketUnconnected,
            .AFNOSUPPORT => error.AddressFamilyUnsupported,
            .HOSTUNREACH => error.HostUnreachable,
            .NETUNREACH => error.NetworkUnreachable,
            .TIMEDOUT => error.ConnectionTimedOut,
            .NETDOWN => error.NetworkDown,
            .ACCES, .BADF, .DESTADDRREQ, .FAULT, .INVAL, .ISCONN, .MSGSIZE, .NOTSOCK, .OPNOTSUPP => |e| bug(e),
            else => |e| unexpected(e),
        };
    }
}

/// A descriptor that comes with a message is closed at an exec, where the
/// flag exists; Darwin has none.
const close_on_exec: u32 = if (@hasDecl(posix.MSG, "CMSG_CLOEXEC")) posix.MSG.CMSG_CLOEXEC else 0;

fn receiveFlags(flags: net.ReceiveFlags) u32 {
    return close_on_exec | @as(u32, if (flags.oob) posix.MSG.OOB else 0) |
        @as(u32, if (flags.peek) posix.MSG.PEEK else 0) |
        @as(u32, if (flags.trunc) posix.MSG.TRUNC else 0);
}

/// One datagram into the first message, a receive may always fill fewer; on
/// Linux as many as wait, where the buffer has room for each whole.
fn netReceive(r: Io.Operation.NetReceive) ?struct { ?net.Socket.ReceiveError, usize } {
    if (comptime builtin.target.os.tag == .linux) {
        const several = datagram.several(r.message_buffer.len, r.data_buffer.len, r.flags);
        if (several > 1) {
            const e, const count = datagram.receiveWaiting(r.socket_handle, r.message_buffer[0..several], r.data_buffer, receiveFlags(r.flags));
            return switch (e) {
                .SUCCESS => .{ null, count },
                .AGAIN => null,
                else => .{ receiveError(e), 0 },
            };
        }
    }
    var storage: Threaded.PosixAddress = undefined;
    var iov: posix.iovec = .{ .base = r.data_buffer.ptr, .len = @min(r.data_buffer.len, file.max_rw) };
    const message = &r.message_buffer[0];
    var msg: posix.msghdr = .{ .name = &storage.any, .namelen = @sizeOf(Threaded.PosixAddress), .iov = (&iov)[0..1], .iovlen = 1, .control = message.control.ptr, .controllen = @intCast(message.control.len), .flags = 0 };
    while (true) {
        const rc = posix.system.recvmsg(r.socket_handle, &msg, receiveFlags(r.flags) | posix.MSG.DONTWAIT);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                datagram.fill(message, r.data_buffer, @intCast(rc), &storage, msg.controllen, msg.flags);
                return .{ null, 1 };
            },
            .INTR => continue,
            .AGAIN => return null,
            else => |e| return .{ receiveError(e), 0 },
        }
    }
}

fn receiveError(e: E) net.Socket.ReceiveError {
    return switch (e) {
        .NFILE => error.SystemFdQuotaExceeded,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NOBUFS, .NOMEM => error.SystemResources,
        .NOTCONN, .PIPE => error.SocketUnconnected,
        .MSGSIZE => error.MessageOversize,
        .CONNRESET => error.ConnectionResetByPeer,
        .TIMEDOUT => error.ConnectionTimedOut,
        .NETDOWN => error.NetworkDown,
        .CONNREFUSED => error.PortUnreachable,
        .BADF, .FAULT, .INVAL, .NOTSOCK, .OPNOTSUPP => bug(e),
        else => unexpected(e),
    };
}

/// std's send flags as the kernel's, never raising `SIGPIPE`.
fn sendFlags(flags: net.SendFlags) u32 {
    return @as(u32, if (@hasDecl(posix.MSG, "CONFIRM") and flags.confirm) posix.MSG.CONFIRM else 0) |
        @as(u32, if (flags.dont_route) posix.MSG.DONTROUTE else 0) |
        @as(u32, if (flags.eor) posix.MSG.EOR else 0) |
        @as(u32, if (flags.oob) posix.MSG.OOB else 0) |
        @as(u32, if (@hasDecl(posix.MSG, "FASTOPEN") and flags.fastopen) posix.MSG.FASTOPEN else 0) |
        posix.MSG.NOSIGNAL | posix.MSG.DONTWAIT;
}

/// Why `message` was not sent.
fn sendError(message: *const net.OutgoingMessage, e: E) net.Socket.SendError {
    if (message.control.len > 0) if (datagram.refusedControl(e)) |refused| return refused;
    return switch (e) {
        .ACCES => error.AccessDenied,
        .ALREADY => error.FastOpenAlreadyInProgress,
        .CONNRESET => error.ConnectionResetByPeer,
        .MSGSIZE => error.MessageOversize,
        .NOBUFS, .NOMEM => error.SystemResources,
        .PIPE, .NOTCONN => error.SocketUnconnected,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .HOSTUNREACH => error.HostUnreachable,
        .NETUNREACH => error.NetworkUnreachable,
        .TIMEDOUT => error.ConnectionTimedOut,
        .NETDOWN => error.NetworkDown,
        .CONNREFUSED => error.ConnectionRefused,
        .BADF, .DESTADDRREQ, .FAULT, .INVAL, .ISCONN, .NOTSOCK, .OPNOTSUPP => bug(e),
        else => unexpected(e),
    };
}

/// As many messages as the socket takes now; null when it takes none.
fn netSend(s: Io.Operation.NetSend) ?struct { ?net.Socket.SendError, usize } {
    var done: usize = 0;
    while (done < s.messages.len) {
        const n = (if (have_sendmmsg) sendMany(s.socket_handle, s.messages[done..], sendFlags(s.flags)) else sendOne(s.socket_handle, &s.messages[done], sendFlags(s.flags))) catch |err| switch (err) {
            error.WouldBlock => break,
            else => |e| return .{ e, done },
        };
        done += n;
    }
    if (done == 0 and s.messages.len > 0) return null;
    return .{ null, done };
}

fn sendOne(fd: posix.fd_t, message: *net.OutgoingMessage, flags: u32) (net.Socket.SendError || error{WouldBlock})!usize {
    var address: Threaded.PosixAddress = undefined;
    var iov: posix.iovec_const = .{ .base = message.data_ptr, .len = message.data_len };
    const msg: posix.msghdr_const = .{ .name = &address.any, .namelen = Threaded.addressToPosix(message.address, &address), .iov = (&iov)[0..1], .iovlen = 1, .control = if (message.control.len == 0) null else message.control.ptr, .controllen = @intCast(message.control.len), .flags = 0 };
    while (true) {
        const rc = posix.system.sendmsg(fd, &msg, flags);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                message.data_len = @intCast(rc);
                return 1;
            },
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            else => |e| return sendError(message, e),
        }
    }
}

fn sendMany(fd: posix.fd_t, messages: []net.OutgoingMessage, flags: u32) (net.Socket.SendError || error{WouldBlock})!usize {
    if (comptime !have_sendmmsg) unreachable; // unreachable: only where the kernel has sendmmsg
    var headers: [64]posix.system.mmsghdr = undefined;
    var addresses: [64]Threaded.PosixAddress = undefined;
    var iovecs: [64]posix.iovec = undefined;
    const n = @min(messages.len, headers.len);
    for (messages[0..n], headers[0..n], addresses[0..n], iovecs[0..n]) |*m, *h, *a, *v| {
        v.* = .{ .base = @constCast(m.data_ptr), .len = m.data_len };
        h.* = .{ .hdr = .{ .name = &a.any, .namelen = Threaded.addressToPosix(m.address, a), .iov = v[0..1], .iovlen = 1, .control = @constCast(m.control.ptr), .controllen = m.control.len, .flags = 0 }, .len = undefined };
    }
    while (true) {
        const rc = posix.system.sendmmsg(fd, &headers, @intCast(n), flags);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                const sent: usize = @intCast(rc);
                for (messages[0..sent], headers[0..sent]) |*m, h| m.data_len = h.len;
                return sent;
            },
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            // An error is the first message's: with one sent, their count is the answer.
            else => |e| return sendError(&messages[0], e),
        }
    }
}

// Files in streaming mode.

fn fileRead(r: Io.Operation.FileReadStreaming, may_wait: bool) ?Io.Operation.FileReadStreaming.Error!usize {
    var iovecs: [Threaded.max_iovecs_len]posix.iovec = undefined;
    const pieces = iovecs[0..gather(&iovecs, r.data)];
    if (pieces.len == 0) return 0;
    const answer = if (may_wait and !r.file.flags.nonblocking) readReady(r.file.handle, pieces) orelse return null else read(r.file.handle, pieces);
    return switch (answer) {
        .moved => |n| if (n == 0) error.EndOfStream else n,
        .failed => |e| switch (e) {
            .BADF => error.NotOpenForReading,
            .AGAIN => error.WouldBlock,
            .IO => error.InputOutput,
            .ISDIR => error.IsDir,
            .NOBUFS, .NOMEM => error.SystemResources,
            .NOTCONN => error.SocketUnconnected,
            .CONNRESET => error.ConnectionResetByPeer,
            .INVAL, .FAULT => bug(e),
            else => unexpected(e),
        },
    };
}

/// What a file's read answered.
const Answer = union(enum) { moved: usize, failed: E };

fn read(fd: posix.fd_t, pieces: []const posix.iovec) Answer {
    while (true) {
        const rc = posix.system.readv(fd, pieces.ptr, @intCast(pieces.len));
        switch (posix.errno(rc)) {
            .SUCCESS => return .{ .moved = @intCast(rc) },
            .INTR => {},
            else => |e| return .{ .failed = e },
        }
    }
}

/// A read of a file in blocking mode that does not wait: null when there is
/// nothing. A readiness event is no promise of it: loops on several
/// processors may wait on one pipe, one byte wakes them all, and one takes
/// it. Linux tells the read itself not to wait (`RWF_NOWAIT`), whoever else
/// reads. Where the system or the file has no such read, the loops of the
/// process take turns at a number, to ask whether it is ready and read. A
/// reader outside those turns (another process on the pipe, or another
/// number for it) may still come in between, and the read then waits for the
/// next writer, as it would on any `Io`, with the loop.
fn readReady(fd: posix.fd_t, pieces: []const posix.iovec) ?Answer {
    if (comptime builtin.target.os.tag == .linux) switch (readNoWait(fd, pieces)) {
        .answer => |answer| return answer,
        .nothing => return null,
        // The file takes its turn.
        .unsupported => {},
    };
    var turn = turns[@as(u32, @bitCast(fd)) % turns.len].acquireScheduling();
    defer turn.deinit();
    return if (ready(fd, .read)) read(fd, pieces) else null;
}

/// A turn at each descriptor number, shared by the numbers so far apart.
var turns: [64]aegis.Guarded(void) = @splat(.init({}));

/// What a read told not to wait came to: its answer, that nothing is there,
/// or that the kernel or the kind of file (a terminal, a pipe on an older
/// kernel) knows no such read.
const NoWait = union(enum) { answer: Answer, nothing, unsupported };

fn readNoWait(fd: posix.fd_t, pieces: []const posix.iovec) NoWait {
    const linux = std.os.linux;
    while (true) {
        const rc = linux.preadv2(fd, pieces.ptr, pieces.len, -1, linux.RWF.NOWAIT);
        switch (linux.errno(rc)) {
            .SUCCESS => return .{ .answer = .{ .moved = rc } },
            .INTR => {},
            .AGAIN => return .nothing,
            .OPNOTSUPP, .NOSYS => return .unsupported,
            else => |e| return .{ .answer = .{ .failed = e } },
        }
    }
}

fn fileWrite(w: Io.Operation.FileWriteStreaming, room: usize) Io.Operation.FileWriteStreaming.Error!usize {
    var iovecs: [Threaded.max_iovecs_len]posix.iovec_const = undefined;
    var splat: [Threaded.splat_buffer_size]u8 = undefined;
    const limit = if (w.file.flags.nonblocking) file.max_rw else @min(room, file.max_rw);
    const count = scatter(&iovecs, &splat, w.header, w.data, w.splat, limit);
    if (count == 0) return 0;
    while (true) {
        const rc = posix.system.writev(w.file.handle, &iovecs, @intCast(count));
        return switch (posix.errno(rc)) {
            .SUCCESS => @as(usize, @intCast(rc)),
            .INTR => continue,
            .AGAIN => error.WouldBlock,
            .BADF => error.NotOpenForWriting,
            .DQUOT => error.DiskQuota,
            .FBIG => error.FileTooBig,
            .IO => error.InputOutput,
            .NOSPC => error.NoSpaceLeft,
            .PERM => error.PermissionDenied,
            .PIPE => error.BrokenPipe,
            .BUSY => error.DeviceBusy,
            .NXIO => error.NoDevice,
            .ACCES => error.AccessDenied,
            .INVAL, .FAULT, .DESTADDRREQ, .CONNRESET => |e| bug(e),
            else => |e| unexpected(e),
        };
    }
}

// Accept and connect.

/// A connection from a listening socket in non-blocking mode; null when
/// none is waiting.
pub fn accept(fd: posix.fd_t) ?net.Server.AcceptError!net.Socket {
    var storage: Threaded.PosixAddress = undefined;
    var len: posix.socklen_t = @sizeOf(Threaded.PosixAddress);
    while (true) {
        const rc = if (have_accept4)
            posix.system.accept4(fd, &storage.any, &len, posix.SOCK.CLOEXEC)
        else
            posix.system.accept(fd, &storage.any, &len);
        const err: net.Server.AcceptError = switch (posix.errno(rc)) {
            .SUCCESS => {
                const accepted: posix.fd_t = @intCast(rc);
                if (!have_accept4) setCloexec(accepted) catch |e| {
                    close(accepted);
                    return e;
                };
                return .{ .handle = accepted, .address = Threaded.addressFromPosix(&storage) };
            },
            .INTR => continue,
            .AGAIN => return null,
            .CONNABORTED => error.ConnectionAborted,
            .INVAL => error.SocketNotListening,
            .MFILE => error.ProcessFdQuotaExceeded,
            .NFILE => error.SystemFdQuotaExceeded,
            .NOBUFS, .NOMEM => error.SystemResources,
            .PROTO => error.ProtocolFailure,
            .PERM => error.BlockedByFirewall,
            .BADF, .FAULT, .NOTSOCK, .OPNOTSUPP => |e| bug(e),
            else => |e| unexpected(e),
        };
        return err;
    }
}

fn setCloexec(fd: posix.fd_t) error{Unexpected}!void {
    while (true) switch (posix.errno(posix.system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC)))) {
        .SUCCESS => return,
        .INTR => continue,
        else => |e| return unexpected(e),
    };
}

fn statusFlags(fd: posix.fd_t) error{Unexpected}!usize {
    while (true) {
        const rc = posix.system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
        switch (posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => |e| return unexpected(e),
        }
    }
}

fn setStatusFlags(fd: posix.fd_t, flags: usize) error{Unexpected}!void {
    while (true) switch (posix.errno(posix.system.fcntl(fd, posix.F.SETFL, flags))) {
        .SUCCESS => return,
        .INTR => continue,
        else => |e| return unexpected(e),
    };
}

/// Puts `fd` in non-blocking mode; true when it was in blocking mode.
pub fn makeNonblocking(fd: posix.fd_t) error{Unexpected}!bool {
    const flags = try statusFlags(fd);
    if (flags & nonblock_flag != 0) return false;
    try setStatusFlags(fd, flags | nonblock_flag);
    return true;
}

/// Puts `fd` back in blocking mode; a descriptor that refuses stays as it
/// is, which reactor's own calls never mind (they pass `MSG_DONTWAIT`), and
/// the error says so to the caller that asked for blocking mode.
pub fn makeBlocking(fd: posix.fd_t) error{Unexpected}!void {
    const flags = try statusFlags(fd);
    try setStatusFlags(fd, flags & ~nonblock_flag);
}

pub const ConnectError = op.ConnectError;

/// Starts a connect on a socket in non-blocking mode; null while it is
/// under way, which ends when the socket is writable (`connected`).
/// `WouldBlock` for a Unix socket whose listener has a full backlog, on
/// Linux: nothing is under way and the socket reports nothing, so its caller
/// connects again.
pub fn connect(fd: posix.fd_t, address: op.Connect.Address) ?ConnectError!void {
    var storage: extern union { ip: Threaded.PosixAddress, unix: posix.sockaddr.un } = undefined;
    const len: posix.socklen_t = switch (address) {
        .ip => |*ip| Threaded.addressToPosix(ip, &storage.ip),
        .unix => |unix| unixToPosix(unix, &storage.unix),
    };
    const rc = posix.system.connect(fd, @ptrCast(&storage), len);
    return switch (posix.errno(rc)) {
        .SUCCESS => {},
        // Interrupted, a connect goes on by itself.
        .INPROGRESS, .INTR => null,
        else => |e| if (e == .AGAIN and address == .unix) error.WouldBlock else connectError(e),
    };
}

/// How a connect that went on in the background ended.
pub fn connected(fd: posix.fd_t) ConnectError!void {
    var err: i32 = 0;
    var len: posix.socklen_t = @sizeOf(i32);
    while (true) {
        const rc = posix.system.getsockopt(fd, posix.SOL.SOCKET, posix.SO.ERROR, std.mem.asBytes(&err), &len); // the option is an int, its length given
        switch (posix.errno(rc)) {
            .SUCCESS => break,
            .INTR => continue,
            else => |e| return unexpected(e),
        }
    }
    if (err == 0) return;
    return connectError(@fromBackingInt(@intCast(err)));
}

fn connectError(e: E) ConnectError {
    return switch (e) {
        // A fixed local port already connected to this peer: `ADDRINUSE` on
        // Darwin and the BSDs, `ADDRNOTAVAIL` on Linux.
        .ADDRINUSE, .ADDRNOTAVAIL => error.AddressUnavailable,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .ALREADY => error.ConnectionPending,
        .CONNREFUSED => error.ConnectionRefused,
        .CONNRESET => error.ConnectionResetByPeer,
        .HOSTUNREACH => error.HostUnreachable,
        .NETUNREACH => error.NetworkUnreachable,
        .TIMEDOUT => error.Timeout,
        .ACCES => error.AccessDenied,
        .NETDOWN => error.NetworkDown,
        .NOBUFS, .NOMEM => error.SystemResources,
        .LOOP => error.SymLinkLoop,
        .NOENT => error.FileNotFound,
        .NOTDIR => error.NotDir,
        .ROFS => error.ReadOnlyFileSystem,
        .PERM => error.PermissionDenied,
        .BADF, .CONNABORTED, .FAULT, .ISCONN, .NOTSOCK, .PROTOTYPE => bug(e),
        else => unexpected(e),
    };
}

fn unixToPosix(a: *const net.UnixAddress, storage: *posix.sockaddr.un) posix.socklen_t {
    storage.* = std.mem.zeroes(posix.sockaddr.un);
    storage.family = posix.AF.UNIX;
    aegis.assert.invariant(sys_socket.unixPathFits(a.path), "openUnix refused a path past the room");
    @memcpy(storage.path[0..a.path.len], a.path);
    return @intCast(@offsetOf(posix.sockaddr.un, "path") + a.path.len + 1);
}

// Positional file calls, made in place: a regular file has no readiness.

pub fn readAt(fd: posix.fd_t, buffer: []u8, offset: u64) (Io.File.ReadPositionalError || Io.Cancelable)!usize {
    return file.readAt(fd, &.{buffer}, offset);
}

pub const writeAt = file.writeAt;

pub fn sync(fd: posix.fd_t) Io.File.SyncError!void {
    while (true) {
        return switch (posix.errno(posix.system.fsync(fd))) {
            .SUCCESS => {},
            .INTR => continue,
            .IO => error.InputOutput,
            .NOSPC => error.NoSpaceLeft,
            .DQUOT => error.DiskQuota,
            .BADF, .INVAL, .ROFS => |e| bug(e),
            else => |e| unexpected(e),
        };
    }
}

/// Closes `fd`; an interrupted close counts as closed.
pub fn close(fd: posix.fd_t) void {
    _ = posix.system.close(fd);
}
