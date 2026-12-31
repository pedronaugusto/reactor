//! `net.readUnix` and `net.unixReader`: a read of a socket's other end to its
//! end, no read of which waits where the system's waiting read can miss it.
//! Over TCP on loopback, which every system's test can listen on alike: the
//! fault is Unix sockets', the way round it any socket's.
const builtin = @import("builtin");
const std = @import("std");
const seam = @import("seam");
const shakedown = @import("shakedown");
const testing = std.testing;
const Io = std.Io;

const Meeting = @import("testing/Meeting.zig");
const reactor = @import("reactor.zig");
const net = reactor.net;
const misses_end = @import("ext/net/unix.zig").misses_end;

const is_windows = builtin.target.os.tag == .windows;

fn ms(n: i64) Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(n), .clock = .awake } };
}

/// An `Io` that counts a socket's reads: all of std's, those of them begun
/// with nothing there yet, neither bytes nor the end, each of which waits, and
/// on Windows the receives the driver refused for that instead.
const EarlyReads = shakedown.Layer(struct {
    reads: usize = 0,
    early: usize = 0,
    refused: usize = 0,
    /// Set at the first `early` or `refused`.
    empty: Io.Event = .unset,
}, .{ .operate = countEarly });

fn countEarly(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
    const l = EarlyReads.of(userdata);
    if (operation == .net_read) {
        l.state.reads += 1;
        reactor.wait(l.base, .{ .readable = operation.net_read.socket_handle }, ms(0)) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Timeout => {
                l.state.early += 1;
                l.state.empty.set(l.base);
            },
            error.Unsupported, error.Unexpected => {},
        };
    }
    const result = try l.base.vtable.operate(l.base.userdata, operation);
    if (is_windows) if (result == .device_io_control and result.device_io_control.u.Status == .DEVICE_NOT_READY) {
        l.state.refused += 1;
        l.state.empty.set(l.base);
    };
    return result;
}

/// Returns once a read through `layer` has found nothing there. On macOS the
/// first look asks no `Io`, and is given a while instead.
fn untilEmpty(layer: *EarlyReads, io: Io) !void {
    if (builtin.target.os.tag.isDarwin()) return io.sleep(.fromMilliseconds(50), .awake);
    try layer.state.empty.waitTimeout(io, ms(30_000));
}

/// No read over a socket `untilEmpty` saw empty waited, and one was made: on
/// Windows one the driver refused, elsewhere one of std's.
fn expectNoneWaited(layer: *const EarlyReads) !void {
    try testing.expectEqual(@as(usize, 0), layer.state.early);
    try testing.expect(0 != if (is_windows) layer.state.refused else layer.state.reads);
}

/// One client of `server`, told `answer` once its read through `layer` found
/// nothing there, and let go a while after that.
fn answerThenClose(server: *Io.net.Server, io: Io, layer: *EarlyReads, answer: []const u8) anyerror!void {
    const client = try server.accept(io);
    defer client.close(io);
    try untilEmpty(layer, io);
    var w = client.writer(io, &.{});
    try w.interface.writeAll(answer);
    try io.sleep(.fromMilliseconds(50), .awake);
}

test "readUnix has a socket's bytes and its end, however late they come, and no read of it waits" {
    const io = testing.io;
    var listener = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var layer: EarlyReads = .init(io, .{});
    var other = try io.concurrent(answerThenClose, .{ &listener, io, &layer, "said\n" });
    defer other.cancel(io) catch {}; // its failure is the read's, which the test sees
    var bytes: [16]u8 = undefined;
    var len: usize = 0;
    while (true) {
        const n = try net.readUnix(layer.io(), stream, bytes[len..], .none);
        if (n == 0) break;
        len += n;
    }
    try testing.expectEqualStrings("said\n", bytes[0..len]);
    if (misses_end) try expectNoneWaited(&layer);
}

test "unixReader has its lines and its end, and keeps why it failed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var listener = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    // Read into its buffer, a line at a time, and past it into the caller's.
    for ([_]usize{ 8, 0 }) |held| {
        const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var layer: EarlyReads = .init(io, .{});
        var other = try io.concurrent(answerThenClose, .{ &listener, io, &layer, "one\ntwo\nthree\n" });
        defer other.cancel(io) catch {}; // awaited below, but where the test failed first
        var buffer: [8]u8 = undefined;
        var r = net.unixReader(stream, layer.io(), buffer[0..held]);
        if (held != 0) {
            try testing.expectEqualStrings("one\n", try r.interface.takeDelimiterInclusive('\n'));
            try testing.expectEqualStrings("two\n", try r.interface.takeDelimiterInclusive('\n'));
        }
        const rest = try r.interface.allocRemaining(gpa, .limited(64));
        defer gpa.free(rest);
        try testing.expectEqualStrings(if (held != 0) "three\n" else "one\ntwo\nthree\n", rest);
        try other.await(io);
        if (misses_end) try expectNoneWaited(&layer);
    }
    const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var r = net.unixReader(stream, io, &.{});
    var asking = try io.concurrent(takeOne, .{&r});
    try testing.expectError(error.ReadFailed, asking.cancel(io));
    try testing.expectEqual(@as(?Io.net.Stream.Reader.Error, error.Canceled), r.err);
}

fn takeOne(r: *Io.net.Stream.Reader) Io.Reader.Error!void {
    var byte: [1]u8 = undefined;
    try r.interface.readSliceAll(&byte);
}

test "a cancel ends a readUnix with nothing to read" {
    const io = testing.io;
    var listener = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var room: [16]u8 = undefined;
    var layer: EarlyReads = .init(io, .{});
    var waiting = try io.concurrent(net.readUnix, .{ layer.io(), stream, &room, .none });
    untilEmpty(&layer, io) catch |err| {
        _ = waiting.cancel(io) catch 0; // the wait's failure is the one told
        return err;
    };
    try testing.expectError(error.Canceled, waiting.cancel(io));
    if (misses_end) try testing.expectEqual(@as(usize, 0), layer.state.early);
}

test "an answer longer than a socket holds is written whole after a readUnix of it, to a slow reader" {
    const gpa = testing.allocator;
    const io = testing.io;
    var listener = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const long = try gpa.alloc(u8, 8 << 20);
    defer gpa.free(long);
    for (long, 0..) |*byte, i| byte.* = @truncate(i / 251);
    var answering = try io.concurrent(answerAfterRead, .{ &listener, io, long });
    defer answering.cancel(io) catch {}; // awaited below, but where the test failed first
    var w = client.writer(io, &.{});
    try w.interface.writeAll("ask\n");
    try io.sleep(.fromMilliseconds(50), .awake);
    const got = try gpa.alloc(u8, long.len);
    defer gpa.free(got);
    var r = client.reader(io, &.{});
    try r.interface.readSliceAll(got);
    try answering.await(io);
    try testing.expect(std.mem.eql(u8, long, got));
}

fn answerAfterRead(listener: *Io.net.Server, io: Io, answer: []const u8) anyerror!void {
    const stream = try listener.accept(io);
    defer stream.close(io);
    var asked: [16]u8 = undefined;
    _ = try net.readUnix(io, stream, &asked, .none);
    var w = stream.writer(io, &.{});
    try w.interface.writeAll(answer);
}

fn answerOnce(listener: *Io.net.Server, io: Io) anyerror!void {
    const client = try listener.accept(io);
    defer client.close(io);
    try io.sleep(.fromMilliseconds(20), .awake);
    var w = client.writer(io, &.{});
    try w.interface.writeAll("said\n");
}

test "readUnix on a runtime has a socket's bytes and its end" {
    if (!@import("Scheduler.zig").supported) return error.SkipZigTest;
    var r: reactor.Runtime = undefined;
    r.init(testing.allocator, .{ .max_tasks = 64, .stack_size = .fromRaw(256 << 10) }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    defer r.deinit();
    const io = r.io();
    var listener = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var other = try io.concurrent(answerOnce, .{ &listener, io });
    defer other.cancel(io) catch {}; // its failure is the read's, which the test sees
    var reader = net.unixReader(stream, io, &.{});
    const said = try reader.interface.allocRemaining(testing.allocator, .limited(64));
    defer testing.allocator.free(said);
    try testing.expectEqualStrings("said\n", said);
}

/// `count` bytes, each its place in the row, sent one at a time about
/// `apart` after the last, some before it and some after.
fn sendInTurn(listener: *Io.net.Server, io: Io, count: u8, apart: Io.Duration) anyerror!void {
    const client = try listener.accept(io);
    defer client.close(io);
    var w = client.writer(io, &.{});
    for (0..count) |i| {
        const off: i96 = @as(i96, @intCast(i % 9)) - 4;
        try io.sleep(.fromNanoseconds(apart.nanoseconds + off * @divTrunc(apart.nanoseconds, 40)), .awake);
        try w.interface.writeAll(&.{@intCast(i)});
    }
}

/// Reads that give up about when each byte comes have every byte once, in its
/// turn, and then the end.
fn losesNothing(io: Io) !void {
    var listener = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    const count = 200;
    var other = try io.concurrent(sendInTurn, .{ &listener, io, count, Io.Duration.fromMilliseconds(4) });
    defer other.cancel(io) catch {}; // its failure is the read's, which the test sees
    var next: usize = 0;
    var room: [16]u8 = undefined;
    while (true) {
        const n = net.readUnix(io, stream, &room, ms(4)) catch |err| switch (err) {
            error.Timeout => continue,
            else => |e| return e,
        };
        if (n == 0) break;
        for (room[0..n]) |byte| {
            try testing.expectEqual(next, byte);
            next += 1;
        }
    }
    try testing.expectEqual(@as(usize, count), next);
}

test "a byte that comes just as a readUnix gives up is that read's or the next one's" {
    try losesNothing(testing.io);
}

test "a byte that comes just as a readUnix on a runtime gives up is that read's or the next one's" {
    if (!@import("Scheduler.zig").supported) return error.SkipZigTest;
    var r: reactor.Runtime = undefined;
    r.init(testing.allocator, .{ .max_tasks = 64, .stack_size = .fromRaw(256 << 10) }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    defer r.deinit();
    try losesNothing(r.io());
}

/// Over `io`, on the sockets of `testing.io`.
fn givesUpInTime(io: Io) !void {
    var listener = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    const client = try listener.accept(io);
    defer client.close(io);
    var room: [16]u8 = undefined;
    // Past one look again on macOS, and short of one.
    for ([_]i64{ 150, 20, 0 }) |time| {
        const began = Io.Clock.awake.now(io);
        try testing.expectError(error.Timeout, net.readUnix(io, stream, &room, ms(time)));
        try testing.expect(began.durationTo(Io.Clock.awake.now(io)).nanoseconds >= Io.Duration.fromMilliseconds(time).nanoseconds);
    }
    // A time that is past already takes what is there.
    var w = client.writer(io, &.{});
    try w.interface.writeAll("said\n");
    try reactor.wait(testing.io, .{ .readable = stream.socket.handle }, ms(30_000));
    const n = try net.readUnix(io, stream, &room, ms(0));
    try testing.expectEqualStrings("said\n", room[0..n]);
}

test "a readUnix with nothing to read gives up when its time ends, not before, and leaves the socket as it was" {
    try givesUpInTime(testing.io);
}

/// An `Io` whose timed wait looks once and is over, whatever time it was
/// given: `Io.Threaded`'s ends up to a millisecond too soon, which a late
/// wake can hide. Its state counts them.
const Hasty = shakedown.Layer(struct { waits: usize = 0 }, .{ .batchAwaitConcurrent = awaitHastily });

fn awaitHastily(userdata: ?*anyopaque, batch: *Io.Batch, timeout: Io.Timeout) Io.Batch.AwaitConcurrentError!void {
    const l = Hasty.of(userdata);
    l.state.waits += 1;
    return l.base.vtable.batchAwaitConcurrent(l.base.userdata, batch, if (timeout == .none) .none else ms(0));
}

test "a readUnix that is the Io's own read gives up when its time ends, not before, though the Io's wait is over at once" {
    if (is_windows) return error.SkipZigTest; // `Io.Threaded` bounds no read there
    // Under a hook every system reads by the `Io` itself, as Linux always does.
    const Hooked = shakedown.Layer(seam.HookedState, .{ .netShutdown = seam.hookedShutdown });
    const no_calls = struct {
        fn options(_: *anyopaque, _: Io.net.Socket.Handle, _: seam.Asked) void {}
        fn group(_: *anyopaque, _: Io.net.Socket.Handle, _: seam.GroupChange, _: seam.Group) seam.GroupError!void {}
        fn peek(_: *anyopaque, _: Io.net.Socket.Handle) ?seam.Peek {
            return null;
        }
        fn connect(_: *anyopaque, _: *const Io.net.IpAddress, _: seam.Made) Io.net.IpAddress.ConnectError!Io.net.Socket {
            return error.NetworkDown;
        }
    };
    var nothing: u8 = 0;
    const hook: seam.Hook = .{ .ctx = &nothing, .options = no_calls.options, .group = no_calls.group, .peek = no_calls.peek, .connect = no_calls.connect, .base = testing.io };
    var hasty: Hasty = .init(testing.io, .{});
    var layer: Hooked = .init(hasty.io(), .{ .hook = &hook });
    try givesUpInTime(layer.io());
    try testing.expect(hasty.state.waits > 0);
    try testing.expect(!net.hasSystemSockets(layer.io()));
    try testing.expect(net.hasSystemSockets(hasty.io()));
}

/// A Unix listener, and connections to it whose other end says nothing.
const Pairs = struct {
    tmp: testing.TmpDir,
    path_buffer: [Io.Dir.max_path_bytes]u8,
    address: Io.net.UnixAddress,
    listener: Io.net.Server,

    fn open(p: *Pairs, io: Io) !void {
        p.tmp = testing.tmpDir(.{});
        errdefer p.tmp.cleanup();
        // On POSIX from the working directory, so that it fits a socket's address
        // wherever the tree is; on Windows whole and written with /, as AFD takes it.
        const path = if (is_windows) path: {
            const len = try p.tmp.dir.realPath(testing.io, &p.path_buffer);
            std.mem.replaceScalar(u8, p.path_buffer[0..len], '\\', '/');
            p.path_buffer[len..][0..2].* = "/s".*;
            break :path p.path_buffer[0 .. len + 2];
        } else try std.mem.print(&p.path_buffer, ".zig-cache/tmp/{s}/s", .{&p.tmp.sub_path});
        p.address = try .init(path);
        // Windows opens std's Unix listener only in a process that has made a
        // Unix socket through Winsock, as this refused connect does.
        if (is_windows) if (net.connectUnix(io, &p.address)) |made| {
            var stream = made;
            stream.deinit(io);
            return error.TestUnexpectedResult;
        } else |_| {}; // nothing listens yet: refused, by whichever name
        p.listener = try p.address.listen(io, .{});
    }

    fn close(p: *Pairs, io: Io) void {
        p.listener.deinit(io);
        p.tmp.cleanup();
    }

    fn next(p: *Pairs, io: Io) ![2]Io.net.Stream {
        var near = try net.connectUnix(io, &p.address);
        const far = p.listener.accept(io) catch |err| {
            near.deinit(io);
            return err;
        };
        var kept: Io.net.Stream = undefined;
        near.take(&kept);
        return .{ kept, far };
    }
};

/// A `readUnix` in a task of its own, and how it ended.
const Reading = struct {
    stream: Io.net.Stream,
    timeout: Io.Timeout,
    room: [16]u8 = undefined,
    begun: std.atomic.Value(bool) = .init(false),
    ended: Io.Event = .unset,
    result: net.ReadUnixError!usize = 0,

    fn run(r: *Reading, io: Io) void {
        r.begun.store(true, .release);
        r.result = net.readUnix(io, r.stream, &r.room, r.timeout);
        r.ended.set(io);
    }

    /// The abort ended it, long before its own time or the test's watchdog: with
    /// the end, or with a name for a connection that is no more.
    fn expectAborted(r: *Reading, io: Io) !void {
        r.ended.waitTimeout(io, ms(10_000)) catch |err| return switch (err) {
            error.Timeout => error.AbortLeftReadWaiting,
            else => |e| e,
        };
        const n = r.result catch |err| return switch (err) {
            error.ConnectionResetByPeer, error.SocketUnconnected => {},
            else => |e| e,
        };
        try testing.expectEqual(@as(usize, 0), n);
    }
};

/// With no time to end by, and with one far past the test's.
const abort_timeouts = [_]Io.Timeout{ .none, ms(60_000) };

/// The read has begun, and has had a while to find nothing and wait.
fn abortEndsWait(io: Io, pairs: *Pairs, timeout: Io.Timeout) !void {
    const pair = try pairs.next(io);
    defer for (pair) |stream| stream.close(io);
    var reading: Reading = .{ .stream = pair[0], .timeout = timeout };
    var task = try io.concurrent(Reading.run, .{ &reading, io });
    defer task.cancel(io);
    try untilBegun(io, &reading);
    try io.sleep(.fromMilliseconds(50), .awake);
    try testing.expect(!reading.ended.isSet());
    var aborting = try io.concurrent(net.abort, .{ io, pair[0].socket.handle });
    aborting.await(io);
    try reading.expectAborted(io);
}

fn abortEndsNextRead(io: Io, pairs: *Pairs, timeout: Io.Timeout) !void {
    const pair = try pairs.next(io);
    defer for (pair) |stream| stream.close(io);
    net.abort(io, pair[0].socket.handle);
    var reading: Reading = .{ .stream = pair[0], .timeout = timeout };
    var task = try io.concurrent(Reading.run, .{ &reading, io });
    defer task.cancel(io);
    try reading.expectAborted(io);
}

/// Returns once the read has begun. It calls in between looks: a task that only
/// computes can keep the one it started from beginning (`abortsAsReadsWait`).
fn untilBegun(io: Io, reading: *const Reading) Io.Cancelable!void {
    while (!reading.begun.load(.acquire)) try io.sleep(.zero, .awake);
}

/// Aborts `reading`'s stream `after` its first step.
fn abortAfter(io: Io, reading: *const Reading, after: Io.Duration) Io.Cancelable!void {
    // Another thread takes the read in this while, as a rule: looking for it
    // without calling in lets the abort fall as the read begins to wait.
    const asked = Io.Clock.awake.now(testing.io);
    while (!reading.begun.load(.acquire)) {
        if (asked.durationTo(Io.Clock.awake.now(testing.io)).nanoseconds < std.time.ns_per_ms) std.atomic.spinLoopHint() else {
            try untilBegun(io, reading);
            break;
        }
    }
    const began = Io.Clock.awake.now(testing.io);
    while (began.durationTo(Io.Clock.awake.now(testing.io)).nanoseconds < after.nanoseconds) std.atomic.spinLoopHint();
    net.abort(io, reading.stream.socket.handle);
}

/// Rounds of an abort that falls about when the read begins to wait: from the
/// read's first step to 100 us after it. The abort is a task's of its own: a
/// runtime runs the task started last on the processor that started it, where
/// no other can take it, and the one before it, the read, on any.
fn abortsAsReadsWait(io: Io, pairs: *Pairs) !void {
    for (0..500) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        const pair = try pairs.next(io);
        defer for (pair) |stream| stream.close(io);
        var reading: Reading = .{ .stream = pair[0], .timeout = abort_timeouts[round % 2] };
        var task = try io.concurrent(Reading.run, .{ &reading, io });
        defer task.cancel(io);
        var aborting = try io.concurrent(abortAfter, .{ io, &reading, Io.Duration.fromMicroseconds(@intCast(((round / 2) % 50) * 2)) });
        defer aborting.cancel(io) catch {}; // awaited below, but where that failed first
        try aborting.await(io);
        try reading.expectAborted(io);
    }
}

test "an abort ends a readUnix that waits, with a time and with none, the next read, and one about to wait" {
    if (!Io.net.has_unix_sockets) return error.SkipZigTest;
    const io = testing.io;
    var pairs: Pairs = undefined;
    try pairs.open(io);
    defer pairs.close(io);
    for (abort_timeouts) |timeout| {
        try abortEndsWait(io, &pairs, timeout);
        try abortEndsNextRead(io, &pairs, timeout);
    }
    try abortsAsReadsWait(io, &pairs);
}

test "an abort ends a readUnix on a runtime that waits, with a time and with none, the next read, and one about to wait, on each backend" {
    if (!Io.net.has_unix_sockets or !@import("Scheduler.zig").supported) return error.SkipZigTest;
    var ran: usize = 0;
    // As it is, and with no monitor to hand on the processor of a task that
    // computes: io_uring has none either way.
    for ([_]?bool{ null, false }) |monitor| for (std.enums.values(@import("Loop.zig").Backend)) |backend| {
        if (backend == .auto) continue; // one of the others
        errdefer std.debug.print("on {t}, monitor {?}\n", .{ backend, monitor });
        var r: reactor.Runtime = undefined;
        r.init(testing.allocator, .{ .backend = backend, .monitor = monitor, .workers = 2, .max_tasks = 64, .stack_size = .fromRaw(256 << 10) }) catch |err| switch (err) {
            error.BackendUnavailable => continue,
            else => |e| return e,
        };
        defer r.deinit();
        const io = r.io();
        var pairs: Pairs = undefined;
        try pairs.open(io);
        defer pairs.close(io);
        for (abort_timeouts) |timeout| {
            try abortEndsWait(io, &pairs, timeout);
            try abortEndsNextRead(io, &pairs, timeout);
        }
        try abortsAsReadsWait(io, &pairs);
        ran += 1;
    };
    if (ran == 0) return error.SkipZigTest;
}

/// A connection over loopback, `Pairs.next`'s TCP counterpart.
fn tcpPair(io: Io, listener: *Io.net.Server) ![2]Io.net.Stream {
    const near = try listener.socket.address.connect(io, .{ .mode = .stream });
    errdefer near.close(io);
    return .{ near, try listener.accept(io) };
}

/// Each end's sending side shut, this one's `last` or first, and the connection
/// then ended by `net.abort`, or by `net.reset`: it has ended already, which
/// neither takes for a refusal.
fn endedBothWays(io: Io, pair: [2]Io.net.Stream, last: bool, by_reset: bool) !void {
    const mine, const other = pair;
    defer other.close(io);
    {
        errdefer mine.close(io);
        if (!last) try mine.shutdown(io, .send);
        try other.shutdown(io, .send);
        if (last) try mine.shutdown(io, .send);
    }
    if (by_reset) return net.reset(io, mine.socket);
    net.abort(io, mine.socket.handle);
    mine.close(io);
}

/// A task that reads its share of the bytes that wait in a connection, one a call.
const Share = struct {
    stream: Io.net.Stream,
    meeting: *Meeting,
    ended: Io.Event = .unset,
    result: Io.Reader.Error!void = {},

    const bytes = 50;

    fn run(s: *Share, io: Io) void {
        s.meeting.meet();
        s.result = s.take(io);
        s.ended.set(io);
    }

    fn take(s: *Share, io: Io) Io.Reader.Error!void {
        var reader = s.stream.reader(io, &.{});
        var byte: [1]u8 = undefined;
        for (0..bytes) |_| try reader.interface.readSliceAll(&byte);
    }
};

fn eachTakesItsShare(io: Io, pair: [2]Io.net.Stream) !void {
    defer for (pair) |stream| stream.close(io);
    var writer = pair[1].writer(io, &.{});
    try writer.interface.writeAll(&@as([2 * Share.bytes]u8, @splat('b')));
    var meeting: Meeting = .{};
    var shares: [2]Share = @splat(.{ .stream = pair[0], .meeting = &meeting });
    var one = try io.concurrent(Share.run, .{ &shares[0], io });
    defer one.cancel(io);
    var other = io.concurrent(Share.run, .{ &shares[1], io }) catch |err| {
        meeting.callOff();
        return err;
    };
    defer other.cancel(io);
    for (&shares) |*share| {
        share.ended.waitTimeout(io, ms(10_000)) catch |err| return switch (err) {
            error.Timeout => error.BytesLeftReadWaiting,
            else => |e| e,
        };
        try share.result;
    }
}

test "of the bytes that wait in a connection two tasks that read at once each get their share, on TCP and on a Unix socket, on each backend" {
    if (!Io.net.has_unix_sockets or !@import("Scheduler.zig").supported) return error.SkipZigTest;
    var ran: usize = 0;
    for (std.enums.values(@import("Loop.zig").Backend)) |backend| {
        if (backend == .auto) continue; // one of the others
        errdefer std.debug.print("on {t}\n", .{backend});
        var r: reactor.Runtime = undefined;
        r.init(testing.allocator, .{ .backend = backend, .workers = 3, .max_tasks = 64, .stack_size = .fromRaw(256 << 10) }) catch |err| switch (err) {
            error.BackendUnavailable => continue,
            else => |e| return e,
        };
        defer r.deinit();
        const io = r.io();
        var listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
        defer listener.deinit(io);
        var pairs: Pairs = undefined;
        try pairs.open(io);
        defer pairs.close(io);
        for (0..200) |round| {
            errdefer std.debug.print("round {d}\n", .{round});
            try eachTakesItsShare(io, if (round % 2 == 0) try pairs.next(io) else try tcpPair(io, &listener));
        }
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

fn endsBothWays(io: Io) !void {
    var listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    var pairs: Pairs = undefined;
    try pairs.open(io);
    defer pairs.close(io);
    for (0..100) |round| {
        try endedBothWays(io, try pairs.next(io), round % 2 == 0, round % 4 < 2);
        try endedBothWays(io, try tcpPair(io, &listener), round % 2 == 0, round % 4 < 2);
    }
}

test "an abort or a reset of a connection both ends have shut finds it ended, on TCP and on a Unix socket" {
    if (!Io.net.has_unix_sockets) return error.SkipZigTest;
    try endsBothWays(testing.io);
}

test "an abort or a reset of a connection both ends have shut finds it ended on a runtime too" {
    if (!Io.net.has_unix_sockets or !@import("Scheduler.zig").supported) return error.SkipZigTest;
    var r: reactor.Runtime = undefined;
    try startRuntime(&r);
    defer r.deinit();
    try endsBothWays(r.io());
}

fn startRuntime(r: *reactor.Runtime) !void {
    r.init(testing.allocator, .{ .workers = 2, .max_tasks = 64, .stack_size = .fromRaw(256 << 10) }) catch |err| return switch (err) {
        error.BackendUnavailable => error.SkipZigTest,
        else => |e| e,
    };
}

/// A task that writes until it cannot.
const Writing = struct {
    stream: Io.net.Stream,
    written: std.atomic.Value(usize) = .init(0),
    ended: Io.Event = .unset,

    fn run(w: *Writing, io: Io) void {
        // Less than any socket holds: macOS's Unix one takes 8 KiB.
        const block: [1 << 10]u8 = @splat(0);
        var writer = w.stream.writer(io, &.{});
        while (writer.interface.writeAll(&block)) _ = w.written.fetchAdd(1, .release) else |_| {} // ended: what this waits for
        w.ended.set(io);
    }

    /// Returns once nothing more was taken for a while: the write waits.
    fn untilFull(w: *const Writing, io: Io) !void {
        var seen: usize = 0;
        while (true) {
            try io.sleep(.fromMilliseconds(20), .awake);
            const now = w.written.load(.acquire);
            if (now == seen and now != 0) return;
            seen = now;
        }
    }
};

/// What the other end does with a write to it that waits.
const Unread = enum { stays, shuts, closes };

/// A write that waits on `pair`'s first end, aborted as the other end takes
/// none of it: it `stays`, has shut its sending side, or closes just then.
fn abortEndsWrite(io: Io, pair: [2]Io.net.Stream, unread: Unread) !void {
    const mine, const other = pair;
    defer mine.close(io);
    var writing: Writing = .{ .stream = mine };
    var task = try io.concurrent(Writing.run, .{ &writing, io });
    defer task.cancel(io);
    {
        errdefer other.close(io);
        if (unread == .shuts) try other.shutdown(io, .send);
        try writing.untilFull(io);
    }
    if (unread == .closes) {
        var closing = io.concurrent(Io.net.Stream.close, .{ &other, io }) catch |err| {
            other.close(io);
            return err;
        };
        defer closing.await(io);
        net.abort(io, mine.socket.handle);
    } else net.abort(io, mine.socket.handle);
    defer if (unread != .closes) other.close(io);
    writing.ended.waitTimeout(io, ms(10_000)) catch |err| return switch (err) {
        error.Timeout => error.AbortLeftWriteWaiting,
        else => |e| e,
    };
}

fn abortEndsWrites(io: Io) !void {
    var listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    var pairs: Pairs = undefined;
    try pairs.open(io);
    defer pairs.close(io);
    for ([_]Unread{ .stays, .shuts } ++ @as([8]Unread, @splat(.closes))) |unread| {
        try abortEndsWrite(io, try pairs.next(io), unread);
        try abortEndsWrite(io, try tcpPair(io, &listener), unread);
    }
}

test "an abort ends a write that waits, whether the other end stays, has shut its sending side or closes, on TCP and on a Unix socket" {
    if (!Io.net.has_unix_sockets) return error.SkipZigTest;
    try abortEndsWrites(testing.io);
}

test "an abort ends a write that waits on a runtime, whether the other end stays, has shut its sending side or closes" {
    if (!Io.net.has_unix_sockets or !@import("Scheduler.zig").supported) return error.SkipZigTest;
    var r: reactor.Runtime = undefined;
    try startRuntime(&r);
    defer r.deinit();
    try abortEndsWrites(r.io());
}

test "a runtime's shutdown of a connection the other end reset names it, and is never Unexpected" {
    if (!@import("Scheduler.zig").supported) return error.SkipZigTest;
    var r: reactor.Runtime = undefined;
    try startRuntime(&r);
    defer r.deinit();
    const io = r.io();
    var listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    for (std.enums.values(Io.net.ShutdownHow)) |how| {
        const mine, const other = try tcpPair(io, &listener);
        defer mine.close(io);
        net.reset(io, other.socket);
        // The reset is here once a read says so.
        var room: [1]u8 = undefined;
        var data: [1][]u8 = .{&room};
        try testing.expectError(error.ConnectionResetByPeer, mine.read(io, &data));
        // Ended, by whichever name the system has for it, or nothing left to do.
        mine.shutdown(io, how) catch |err| switch (err) {
            error.ConnectionResetByPeer, error.ConnectionAborted, error.SocketUnconnected => {},
            else => |e| return e,
        };
    }
}

/// Shuts this end's sending side `after` it was started, as the other end
/// closes with bytes unread: the answer has a name, whichever comes first.
fn shutsAsOtherCloses(io: Io, pair: [2]Io.net.Stream, after: Io.Duration, writes: bool) !void {
    const mine, const other = pair;
    defer mine.close(io);
    var other_open = true;
    defer if (other_open) other.close(io);
    var writing: Writing = .{ .stream = mine };
    var task: ?Io.Future(void) = null;
    defer if (task) |*t| t.cancel(io);
    if (writes) {
        task = try io.concurrent(Writing.run, .{ &writing, io });
        try writing.untilFull(io);
    } else {
        var writer = mine.writer(io, &.{});
        try writer.interface.writeAll("unread");
    }
    var closing = try io.concurrent(Io.net.Stream.close, .{ &other, io });
    other_open = false;
    defer closing.await(io);
    const began = Io.Clock.awake.now(testing.io);
    while (began.durationTo(Io.Clock.awake.now(testing.io)).nanoseconds < after.nanoseconds) std.atomic.spinLoopHint();
    mine.shutdown(io, .send) catch |err| switch (err) {
        error.ConnectionResetByPeer, error.ConnectionAborted, error.SocketUnconnected => {},
        else => |e| return e,
    };
    net.abort(io, mine.socket.handle);
    if (writes) writing.ended.waitTimeout(io, ms(10_000)) catch |err| return switch (err) {
        error.Timeout => error.AbortLeftWriteWaiting,
        else => |e| e,
    };
}

test "a runtime's shutdown as the other end closes with bytes unread is done or named, and never Unexpected" {
    if (!@import("Scheduler.zig").supported) return error.SkipZigTest;
    var r: reactor.Runtime = undefined;
    try startRuntime(&r);
    defer r.deinit();
    const io = r.io();
    var listener = try (try Io.net.IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    for (0..600) |round| try shutsAsOtherCloses(io, try tcpPair(io, &listener), .fromMicroseconds(@intCast(round % 100)), round % 20 == 0);
}
