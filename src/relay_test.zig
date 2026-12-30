//! `net.relay` over TCP and Unix sockets, on std's `Io.Threaded` and on a
//! runtime of each backend: bytes both ways past any buffer, each end handed on
//! while the other way goes on, a reset, a cancel, and no task to spare.
const builtin = @import("builtin");
const std = @import("std");
const shakedown = @import("shakedown");
const testing = std.testing;
const Io = std.Io;

const reactor = @import("reactor.zig");
const net = reactor.net;
const backends = @import("testing/backends.zig");
const unix_sockets = @import("testing/unix.zig");

fn tcpPair() ![2]Io.net.Stream {
    const io = testing.io;
    var server = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer server.deinit(io);
    const near = try server.socket.address.connect(io, .{ .mode = .stream });
    errdefer near.close(io);
    return .{ try server.accept(io), near };
}

/// A client and a server that meet over a relay: the client's own end, the
/// relay's two, and the server's.
const Line = struct {
    client: Io.net.Stream,
    first: Io.net.Stream,
    second: Io.net.Stream,
    server: Io.net.Stream,

    fn init(comptime pair: fn () anyerror![2]Io.net.Stream, io: Io) !Line {
        const first, const client = try pair();
        errdefer for ([_]Io.net.Stream{ first, client }) |s| s.close(io);
        const server, const second = try pair();
        return .{ .client = client, .first = first, .second = second, .server = server };
    }

    fn deinit(l: *Line, io: Io) void {
        for ([_]Io.net.Stream{ l.client, l.first, l.second, l.server }) |s| s.close(io);
    }
};

fn anyTcp() anyerror![2]Io.net.Stream {
    return tcpPair();
}

fn anyUnix() anyerror![2]Io.net.Stream {
    return unix_sockets.pair();
}

fn relayWith(io: Io, first: Io.net.Stream, second: Io.net.Stream) net.RelayError!net.Relayed {
    var forth: [777]u8 = undefined;
    var back: [4096]u8 = undefined;
    return net.relay(io, first, second, .{ &forth, &back });
}

/// The byte at `i` of what one end sends.
fn byteAt(i: usize, seed: u8) u8 {
    return @as(u8, @truncate(i *% 31)) +% seed;
}

fn sendPattern(io: Io, to: Io.net.Stream, len: usize, seed: u8) !void {
    var buffer: [1000]u8 = undefined;
    var sent: usize = 0;
    while (sent < len) {
        const n = @min(buffer.len, len - sent);
        for (buffer[0..n], sent..) |*b, i| b.* = byteAt(i, seed);
        var w = to.writer(io, &.{});
        try w.interface.writeAll(buffer[0..n]);
        sent += n;
    }
    try to.shutdown(io, .send);
}

/// Reads to the end: how many bytes, each checked.
fn readPattern(io: Io, from: Io.net.Stream, seed: u8) !usize {
    var buffer: [1500]u8 = undefined;
    var got: usize = 0;
    while (true) {
        const n = try net.readUnix(io, from, &buffer, .none);
        if (n == 0) return got;
        for (buffer[0..n], got..) |b, i| if (b != byteAt(i, seed)) return error.WrongByte;
        got += n;
    }
}

const question = 300_000;
const answer = 500_000;

/// Reads the question to its end, and only then answers: an end that was not
/// handed on leaves both waiting.
fn serve(io: Io, stream: Io.net.Stream) anyerror!void {
    try testing.expectEqual(@as(usize, question), try readPattern(io, stream, 1));
    try sendPattern(io, stream, answer, 2);
}

fn handsOnEachEnd(comptime pair: fn () anyerror![2]Io.net.Stream) fn (Io) anyerror!void {
    return struct {
        fn check(io: Io) anyerror!void {
            var line: Line = try .init(pair, io);
            defer line.deinit(io);
            var relayed = try io.concurrent(relayWith, .{ io, line.first, line.second });
            defer if (relayed.cancel(io)) |_| {} else |_| {}; // ended already but where a check failed, which is the test's error
            var served = try io.concurrent(serve, .{ io, line.server });
            defer served.cancel(io) catch {}; // as above
            var asked = try io.concurrent(sendAsked, .{ io, line.client });
            defer asked.cancel(io) catch {}; // as above
            try testing.expectEqual(@as(usize, answer), try readPattern(io, line.client, 2));
            try asked.await(io);
            try served.await(io);
            try testing.expectEqual(net.Relayed{ .forth = question, .back = answer }, try relayed.await(io));
        }
    }.check;
}

fn sendAsked(io: Io, stream: Io.net.Stream) anyerror!void {
    try sendPattern(io, stream, question, 1);
}

test "a relay carries both ways and hands on a half close while the answer is still to come" {
    try backends.onEach(handsOnEachEnd(anyTcp));
}

test "a relay between Unix sockets hears each end too" {
    if (!Io.net.has_unix_sockets) return error.SkipZigTest;
    try backends.onEach(handsOnEachEnd(anyUnix));
}

fn endsWithTheFirstFailure(io: Io) anyerror!void {
    const first, const client = try tcpPair();
    defer first.close(io);
    const server, const second = try tcpPair();
    defer second.close(io);
    defer server.close(io);
    var relayed = try io.concurrent(relayWith, .{ io, first, second });
    // The other way waits on a server that says nothing, and is ended with it.
    net.reset(io, client.socket);
    try testing.expectError(error.ConnectionResetByPeer, relayed.await(io));
}

test "a relay ends with the first stream that fails, whatever the other waits for" {
    try backends.onEach(endsWithTheFirstFailure);
}

fn endsByCancel(io: Io) anyerror!void {
    var line: Line = try .init(anyTcp, io);
    defer line.deinit(io);
    var relayed = try io.concurrent(relayWith, .{ io, line.first, line.second });
    try io.sleep(.fromMilliseconds(5), .awake);
    try testing.expectError(error.Canceled, relayed.cancel(io));
    // Neither end was told of an end that did not come.
    const quiet: ?net.Peek = if (builtin.target.os.tag == .windows) null else .idle; // Windows has no such look
    try testing.expectEqual(quiet, net.peek(io, line.client.socket.handle));
    try testing.expectEqual(quiet, net.peek(io, line.server.socket.handle));
}

test "a relay of two quiet streams ends by its cancel, which tells neither end anything" {
    try backends.onEach(endsByCancel);
}

/// An `Io` with no task to spare.
const Serial = shakedown.Layer(u8, .{
    .groupConcurrent = struct {
        fn groupConcurrent(_: ?*anyopaque, _: *Io.Group, _: []const u8, _: std.mem.Alignment, _: *const fn (*const anyopaque) void) Io.ConcurrentError!void {
            return error.ConcurrencyUnavailable;
        }
    }.groupConcurrent,
});

test "a relay with no task to spare is refused, and nothing was read" {
    const io = testing.io;
    var line: Line = try .init(anyTcp, io);
    defer line.deinit(io);
    var w = line.client.writer(io, &.{});
    try w.interface.writeAll("kept");
    var serial: Serial = .init(io, 0);
    try testing.expectError(error.ConcurrencyUnavailable, relayWith(serial.io(), line.first, line.second));
    var buffer: [4]u8 = undefined;
    var r = line.first.reader(io, &.{});
    try r.interface.readSliceAll(&buffer);
    try testing.expectEqualStrings("kept", &buffer);
}
