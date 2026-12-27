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
        fn peek(_: *anyopaque, _: Io.net.Socket.Handle) ?seam.Peek {
            return null;
        }
        fn connect(_: *anyopaque, _: *const Io.net.IpAddress, _: seam.Made) Io.net.IpAddress.ConnectError!Io.net.Socket {
            return error.NetworkDown;
        }
    };
    var nothing: u8 = 0;
    const hook: seam.Hook = .{ .ctx = &nothing, .options = no_calls.options, .peek = no_calls.peek, .connect = no_calls.connect, .base = testing.io };
    var hasty: Hasty = .init(testing.io, .{});
    var layer: Hooked = .init(hasty.io(), .{ .hook = &hook });
    try givesUpInTime(layer.io());
    try testing.expect(hasty.state.waits > 0);
}
