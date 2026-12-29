//! A stream socket's messages with their control data, on `Io.Threaded` and
//! on a runtime: data and a descriptor passed as a control message
//! (`SCM_RIGHTS`) over a pair of Unix stream sockets, a receive that waits
//! for the sender, one that ends at its timeout, and a cancel of each.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const posix = std.posix;
const Io = std.Io;

const reactor = @import("reactor.zig");
const message = reactor.net.message;
const receive = @import("sys/receive.zig");
const calls = @import("backend/readiness/calls.zig");
const supported = @import("Scheduler.zig").supported;
const cancel = @import("testing/cancel.zig");

const is_windows = builtin.target.os.tag == .windows;

fn ms(n: i64) Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(n), .clock = .awake } };
}

const small: reactor.Runtime.Options = .{ .max_tasks = 256, .stack_size = .fromRaw(256 << 10), .offload = .none };

/// Where a control message's data starts, as `CMSG_DATA` puts it: the header
/// rounded up to a long, or to four bytes on Darwin.
const data_at = std.mem.alignForward(usize, @sizeOf(posix.system.cmsghdr), if (is_windows or builtin.target.os.tag.isDarwin()) 4 else @sizeOf(c_long));

/// A control message holding one descriptor.
const Rights = extern struct {
    header: posix.system.cmsghdr align(@alignOf(usize)),
    /// Up to `CMSG_DATA`: FreeBSD's header is 12 bytes and its data starts
    /// at the next long, where Linux's header is 16 and Darwin aligns to 4.
    gap: [data_at - @sizeOf(posix.system.cmsghdr)]u8 = @splat(0),
    fd: posix.fd_t,
    pad: [@sizeOf(usize) - @sizeOf(posix.fd_t) % @sizeOf(usize)]u8 = @splat(0),
};

fn pair() ![2]posix.fd_t {
    var ends: [2]posix.fd_t = undefined;
    if (posix.errno(posix.system.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &ends)) != .SUCCESS) return error.SocketPair;
    return ends;
}

fn closeAll(fds: []const posix.fd_t) void {
    for (fds) |fd| _ = posix.system.close(fd);
}

/// Closes sockets that `io` did operations on: a runtime keeps what it knows of
/// a descriptor until it is closed through it, and the next has its number.
fn closeThrough(io: Io, sockets: []const posix.fd_t) void {
    for (sockets) |fd| (Io.net.Socket{ .handle = fd, .address = .{ .ip4 = .unspecified(0) } }).close(io);
}

/// Sends "hello" with a pipe's write end as a control message, and reads
/// both back: the data, and a descriptor that writes into the same pipe.
fn passesData(io: Io) !void {
    const ends = try pair();
    defer closeAll(&ends);
    var pipe_ends: [2]posix.fd_t = undefined;
    if (posix.errno(posix.system.pipe(&pipe_ends)) != .SUCCESS) return error.Pipe;
    defer closeAll(&pipe_ends);

    var rights: Rights = .{
        .header = .{ .len = @offsetOf(Rights, "fd") + @sizeOf(posix.fd_t), .level = posix.SOL.SOCKET, .type = 1 }, // SCM_RIGHTS
        .fd = pipe_ends[1],
    };
    const sent = try message.send(io, ends[0], &.{"hello"}, std.mem.asBytes(&rights)[0..rights.header.len], ms(5_000));
    try testing.expectEqual(@as(usize, 5), sent);

    var data: [16]u8 = undefined;
    var room: Rights align(@alignOf(usize)) = undefined;
    const got = try message.receive(io, ends[1], &.{&data}, std.mem.asBytes(&room), .{ .timeout = ms(5_000) });
    try testing.expectEqualStrings("hello", data[0..got.data_len]);
    try testing.expect(!got.control_truncated);
    try testing.expect(got.control_len >= @offsetOf(Rights, "fd") + @sizeOf(posix.fd_t));
    try testing.expectEqual(@as(c_int, posix.SOL.SOCKET), @as(c_int, @intCast(room.header.level)));
    defer _ = posix.system.close(room.fd);

    // A child started from here does not get it, where the system can say so
    // as it comes.
    if (@hasDecl(posix.MSG, "CMSG_CLOEXEC")) {
        const flags = posix.system.fcntl(room.fd, posix.F.GETFD, @as(usize, 0));
        try testing.expectEqual(posix.E.SUCCESS, posix.errno(flags));
        try testing.expect(flags & posix.FD_CLOEXEC != 0);
    }
    // The descriptor that came is the pipe's write end.
    try testing.expectEqual(@as(isize, 1), @as(isize, @bitCast(posix.system.write(room.fd, "x", 1))));
    var byte: [1]u8 = undefined;
    try testing.expectEqual(@as(isize, 1), @as(isize, @bitCast(posix.system.read(pipe_ends[0], &byte, 1))));
}

/// A receive with nothing there ends at its timeout, and one the peer
/// answers later is woken by it.
fn waitsForData(io: Io) !void {
    const ends = try pair();
    defer closeAll(&ends);
    var data: [16]u8 = undefined;
    try testing.expectError(error.Timeout, message.receive(io, ends[1], &.{&data}, &.{}, .{ .timeout = ms(20) }));

    var later = try io.concurrent(struct {
        fn send(inner: Io, fd: posix.fd_t) !void {
            try inner.sleep(.fromMilliseconds(20), .awake);
            _ = try message.send(inner, fd, &.{"late"}, &.{}, ms(5_000));
        }
    }.send, .{ io, ends[0] });
    const got = try message.receive(io, ends[1], &.{&data}, &.{}, .{ .timeout = ms(5_000) });
    try testing.expectEqualStrings("late", data[0..got.data_len]);
    try later.await(io);

    // The end of the stream reads as no data.
    _ = posix.system.shutdown(ends[0], posix.SHUT.WR);
    const end = try message.receive(io, ends[1], &.{&data}, &.{}, .{ .timeout = ms(5_000) });
    try testing.expectEqual(@as(usize, 0), end.data_len);
}

/// Three GiB of address space, more than a system takes in one call; only
/// the pages that data comes to are ever memory.
fn vast() ![]align(std.heap.page_size_min) u8 {
    var flags: posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
    if (@hasField(posix.MAP, "NORESERVE")) flags.NORESERVE = true;
    return posix.mmap(null, 3 << 30, .{ .READ = true, .WRITE = true }, flags, -1, 0) catch return error.SkipZigTest;
}

/// Pieces longer than a call takes, alone and together, are cut to what it
/// does: a short count, which either call may always give.
fn passesVastPieces(io: Io) !void {
    const ends = try pair();
    defer closeAll(&ends);
    const bytes = try vast();
    defer posix.munmap(bytes);
    // Where a send minds the socket's mode alone, one in blocking mode waits
    // until all of it is read.
    _ = try calls.makeNonblocking(ends[0]);
    const sent = try message.send(io, ends[0], &.{ bytes, bytes }, &.{}, ms(5_000));
    try testing.expect(sent > 0 and sent < bytes.len);
    const got = try message.receive(io, ends[1], &.{ bytes, bytes }, &.{}, .{ .timeout = ms(5_000) });
    try testing.expect(got.data_len > 0 and got.data_len <= sent);
    try testing.expectEqual(@as(usize, 1), try message.send(io, ends[0], &.{"x"}, &.{}, ms(5_000)));
    const now = (try receive.now(ends[1], bytes)).?;
    try testing.expect(now > 0 and now <= sent + 1);
}

/// std's stream write and read of such pieces, on a runtime.
fn operatesVastPieces(io: Io) !void {
    const ends = try pair();
    defer closeThrough(io, &ends);
    const bytes = try vast();
    defer posix.munmap(bytes);
    const wrote = try io.operateTimeout(.{ .net_write = .{ .socket_handle = ends[0], .data = &.{ bytes, bytes } } }, ms(5_000));
    const sent = try wrote.net_write;
    try testing.expect(sent > 0 and sent < bytes.len);
    var data: [2][]u8 = .{ bytes, bytes };
    const got = try (try io.operateTimeout(.{ .net_read = .{ .socket_handle = ends[1], .data = &data } }, ms(5_000))).net_read;
    try testing.expect(got.data_len > 0 and got.data_len <= sent);
}

/// Control data with no byte of data beside it is a message the system
/// takes, sent or received, as an empty list of pieces or as empty pieces.
/// Whether a stream carries it on is the system's.
fn controlAlone(io: Io) !void {
    const ends = try pair();
    defer closeAll(&ends);
    var rights: Rights = .{
        .header = .{ .len = @offsetOf(Rights, "fd") + @sizeOf(posix.fd_t), .level = posix.SOL.SOCKET, .type = 1 }, // SCM_RIGHTS
        .fd = ends[0],
    };
    const control = std.mem.asBytes(&rights)[0..rights.header.len];
    try testing.expectEqual(@as(usize, 0), try message.send(io, ends[0], &.{}, control, ms(5_000)));
    try testing.expectEqual(@as(usize, 0), try message.send(io, ends[0], &.{""}, control, ms(5_000)));
    try testing.expectEqual(@as(usize, 1), try message.send(io, ends[0], &.{"x"}, &.{}, ms(5_000)));
    var room: Rights align(@alignOf(usize)) = undefined;
    const got = try message.receive(io, ends[1], &.{}, std.mem.asBytes(&room), .{ .timeout = ms(5_000) });
    closeCarried(&room, got.control_len);
    try testing.expectEqual(@as(usize, 0), got.data_len);
}

/// Closes the descriptor that came in `room`, where the system carried one.
fn closeCarried(room: *const Rights, control_len: usize) void {
    if (control_len >= @offsetOf(Rights, "fd") + @sizeOf(posix.fd_t)) _ = posix.system.close(room.fd);
}

/// std's stream write and read, on a runtime.
fn operatesControlAlone(io: Io) !void {
    const ends = try pair();
    defer closeThrough(io, &ends);
    var rights: Rights = .{
        .header = .{ .len = @offsetOf(Rights, "fd") + @sizeOf(posix.fd_t), .level = posix.SOL.SOCKET, .type = 1 }, // SCM_RIGHTS
        .fd = ends[0],
    };
    const control = std.mem.asBytes(&rights)[0..rights.header.len];
    const wrote = try io.operate(.{ .net_write = .{ .socket_handle = ends[0], .data = &.{""}, .control = control } });
    try testing.expectEqual(@as(usize, 0), try wrote.net_write);

    // A byte is there, which a read with room for control data alone leaves.
    try testing.expectEqual(@as(usize, 1), try message.send(io, ends[0], &.{"x"}, &.{}, ms(5_000)));
    var room: Rights align(@alignOf(usize)) = undefined;
    var no_data: [1][]u8 = .{&.{}};
    const got = try (try io.operateTimeout(.{ .net_read = .{ .socket_handle = ends[1], .data = &no_data, .control = std.mem.asBytes(&room) } }, ms(5_000))).net_read;
    closeCarried(&room, got.control_len);
    try testing.expectEqual(@as(usize, 0), got.data_len);
}

fn both(io: Io) !void {
    try passesData(io);
    try controlAlone(io);
    try waitsForData(io);
    try passesVastPieces(io);
}

test "messages carry data and control data, on Threaded and on a runtime" {
    if (is_windows) return error.SkipZigTest;
    try both(testing.io);
    if (!supported) return;
    var r: reactor.Runtime = undefined;
    try r.init(testing.allocator, small);
    defer r.deinit();
    var task = try r.io().concurrent(both, .{r.io()});
    try task.await(r.io());
    var operating = try r.io().concurrent(operatesControlAlone, .{r.io()});
    try operating.await(r.io());
    var vastly = try r.io().concurrent(operatesVastPieces, .{r.io()});
    try vastly.await(r.io());
}

/// A descriptor sent with "x", received as std's datagram receive carries it.
fn receivesRights(io: Io) !void {
    const ends = try pair();
    defer closeThrough(io, &ends);
    var rights: Rights = .{
        .header = .{ .len = @offsetOf(Rights, "fd") + @sizeOf(posix.fd_t), .level = posix.SOL.SOCKET, .type = 1 }, // SCM_RIGHTS
        .fd = ends[0],
    };
    try testing.expectEqual(@as(usize, 1), try message.send(io, ends[0], &.{"x"}, std.mem.asBytes(&rights)[0..rights.header.len], ms(5_000)));
    var room: Rights align(@alignOf(usize)) = undefined;
    var data: [16]u8 = undefined;
    var messages: [1]Io.net.IncomingMessage = .{.init};
    messages[0].control = std.mem.asBytes(&room);
    const failure, const received = (try io.operateTimeout(.{ .net_receive = .{ .socket_handle = ends[1], .message_buffer = &messages, .data_buffer = &data, .flags = .{} } }, ms(5_000))).net_receive;
    if (failure) |err| return err;
    try testing.expectEqual(@as(usize, 1), received);
    try testing.expect(messages[0].control.len >= @offsetOf(Rights, "fd") + @sizeOf(posix.fd_t));
    defer _ = posix.system.close(room.fd);
    const flags = posix.system.fcntl(room.fd, posix.F.GETFD, @as(usize, 0));
    try testing.expectEqual(posix.E.SUCCESS, posix.errno(flags));
    try testing.expect(flags & posix.FD_CLOEXEC != 0);
}

test "a descriptor that comes with a receive is close-on-exec, on each backend" {
    if (is_windows or !supported or !@hasDecl(posix.MSG, "CMSG_CLOEXEC")) return error.SkipZigTest;
    const backends: []const reactor.Loop.Backend = if (builtin.target.os.tag == .linux) &.{ .io_uring, .epoll } else &.{.auto};
    for (backends) |backend| {
        var r: reactor.Runtime = undefined;
        r.init(testing.allocator, .{ .backend = backend, .workers = 0, .max_tasks = 256, .stack_size = .fromRaw(256 << 10), .offload = .none }) catch |err| switch (err) {
            error.BackendUnavailable => continue,
            else => |e| return e,
        };
        defer r.deinit();
        var task = try r.io().concurrent(receivesRights, .{r.io()});
        try task.await(r.io());
    }
}

/// One byte and the descriptor sent with it, read as std's stream read
/// carries them.
fn readRights(io: Io, socket: posix.fd_t) !void {
    var byte: [1]u8 = undefined;
    // Room for more than the message has: the read is short.
    var rest: [16]u8 = undefined;
    var data: [2][]u8 = .{ &byte, &rest };
    var room: Rights align(@alignOf(usize)) = undefined;
    const got = try (try io.operateTimeout(.{ .net_read = .{ .socket_handle = socket, .data = &data, .control = std.mem.asBytes(&room) } }, ms(5_000))).net_read;
    try testing.expectEqual(@as(usize, 1), got.data_len);
    try testing.expect(got.control_len >= @offsetOf(Rights, "fd") + @sizeOf(posix.fd_t));
    _ = posix.system.close(room.fd);
}

test "two messages with control data queued together are two reads, on each backend" {
    if (is_windows or !supported) return error.SkipZigTest;
    const backends: []const reactor.Loop.Backend = if (builtin.target.os.tag == .linux) &.{ .io_uring, .epoll } else &.{.auto};
    for (backends) |backend| {
        var r: reactor.Runtime = undefined;
        r.init(testing.allocator, .{ .backend = backend, .workers = 0, .max_tasks = 256, .stack_size = .fromRaw(256 << 10), .offload = .none }) catch |err| switch (err) {
            error.BackendUnavailable => continue,
            else => |e| return e,
        };
        defer r.deinit();
        const io = r.io();
        const ends = try pair();
        defer closeAll(&ends);
        var pipe_ends: [2]posix.fd_t = undefined;
        if (posix.errno(posix.system.pipe(&pipe_ends)) != .SUCCESS) return error.Pipe;
        defer closeAll(&pipe_ends);
        // The first read waits; both messages are there before the loop,
        // which runs on this thread alone, looks again.
        var first = try io.concurrent(readRights, .{ io, ends[1] });
        defer first.cancel(io) catch {};
        try io.sleep(.fromMilliseconds(1), .awake);
        for (0..2) |_| {
            var rights: Rights = .{
                .header = .{ .len = @offsetOf(Rights, "fd") + @sizeOf(posix.fd_t), .level = posix.SOL.SOCKET, .type = 1 }, // SCM_RIGHTS
                .fd = pipe_ends[1],
            };
            try testing.expectEqual(@as(usize, 1), try message.send(testing.io, ends[0], &.{"x"}, std.mem.asBytes(&rights)[0..rights.header.len], ms(5_000)));
        }
        try first.await(io);
        try readRights(io, ends[1]);
    }
}

/// A task that computes until its cancel is in, then calls on a socket that
/// is ready: what a loop on a peer that keeps sending, or keeps taking, does
/// once canceled.
const Late = struct {
    fn receiveReady(io: Io, socket: posix.fd_t) message.Error!message.Received {
        cancel.requested(io);
        var data: [16]u8 = undefined;
        return message.receive(io, socket, &.{&data}, &.{}, .{});
    }

    fn sendReady(io: Io, socket: posix.fd_t) message.Error!usize {
        cancel.requested(io);
        return message.send(io, socket, &.{"x"}, &.{}, .none);
    }
};

test "a canceled task's receive and send are Canceled even when the socket is ready, as std's operations are" {
    if (is_windows) return error.SkipZigTest;
    const io = testing.io;
    const ends = try pair();
    defer closeAll(&ends);
    try testing.expectEqual(@as(usize, 7), try message.send(io, ends[0], &.{"waiting"}, &.{}, ms(5_000)));
    {
        var receiving = io.concurrent(Late.receiveReady, .{ io, ends[1] }) catch return error.SkipZigTest;
        try testing.expectError(error.Canceled, receiving.cancel(io));
    }
    {
        var sending = io.concurrent(Late.sendReady, .{ io, ends[0] }) catch return error.SkipZigTest;
        try testing.expectError(error.Canceled, sending.cancel(io));
    }
    // Nothing was taken by the canceled receive, nor sent by the canceled send.
    var data: [16]u8 = undefined;
    const got = try message.receive(io, ends[1], &.{&data}, &.{}, .{ .timeout = ms(5_000) });
    try testing.expectEqualStrings("waiting", data[0..got.data_len]);
    try testing.expectError(error.Timeout, message.receive(io, ends[1], &.{&data}, &.{}, .{ .timeout = ms(10) }));
}

fn raiseFlag(flag: *std.atomic.Value(bool)) void {
    flag.store(true, .release);
}

/// Receives, or sends, one byte at a time on a socket that is ready until the
/// task it started has run; false when that one never did.
fn callsUntilOther(io: Io, socket: posix.fd_t, receives: bool) !bool {
    var ran: std.atomic.Value(bool) = .init(false);
    var other = try io.concurrent(raiseFlag, .{&ran});
    defer other.await(io);
    var byte: [1]u8 = undefined;
    for (0..32) |_| {
        if (ran.load(.acquire)) return true;
        if (receives) {
            const got = try message.receive(io, socket, &.{&byte}, &.{}, .{ .timeout = ms(5_000) });
            try testing.expectEqual(@as(usize, 1), got.data_len);
        } else try testing.expectEqual(@as(usize, 1), try message.send(io, socket, &.{"x"}, &.{}, ms(5_000)));
    }
    return false;
}

test "a runtime's task whose receives and sends never wait lets another task run, and ends at its cancel" {
    if (is_windows or !supported) return error.SkipZigTest;
    var r: reactor.Runtime = undefined;
    // One processor, and a budget well under the calls made.
    try r.init(testing.allocator, .{ .workers = 0, .budget_ops = 8, .max_tasks = 256, .stack_size = .fromRaw(256 << 10), .offload = .none });
    defer r.deinit();
    const io = r.io();
    const ends = try pair();
    defer closeAll(&ends);
    // More than the receives take: none of them waits.
    const queued: [64]u8 = @splat('q');
    try testing.expectEqual(queued.len, try message.send(io, ends[0], &.{&queued}, &.{}, ms(5_000)));
    for ([_]bool{ true, false }) |receives| {
        const socket = if (receives) ends[1] else ends[0];
        var calling = try io.concurrent(callsUntilOther, .{ io, socket, receives });
        try testing.expect(try calling.await(io));
        // Canceled before it runs: its first call ends it.
        var canceled = try io.concurrent(callsUntilOther, .{ io, socket, receives });
        try testing.expectError(error.Canceled, canceled.cancel(io));
    }
}

test {
    _ = @import("sys/message.zig");
}
