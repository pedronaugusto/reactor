//! Two connections joined into one: what comes on either goes out on the
//! other, over any `Io`.
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const net = Io.net;

const system = @import("system.zig");
const unix = @import("unix.zig");

/// How many bytes went each way.
pub const Relayed = struct {
    /// From the first stream to the second.
    forth: u64 = 0,
    /// From the second to the first.
    back: u64 = 0,
};

/// Why a relay stopped before both ends had: the first failure of either
/// stream. `ConcurrencyUnavailable`: the `Io` has no task to spare for each
/// way, and nothing was read.
pub const Error = net.Stream.Reader.Error || net.Stream.Writer.Error || net.ShutdownError || Io.ConcurrentError;

/// Copies what comes on `first` to `second` and what comes on `second` to
/// `first`, until both have ended. The end of one is handed on as it comes, a
/// shutdown of the other's sending side (a half close), while the other way
/// goes on: a client that has asked and shut its side still gets its answer.
///
/// Each way is a task with its own of `buffers`, whose length is the most one
/// read takes; a way whose reader is slow reads no further, so the other end is
/// held back as it would be without a relay. No bytes are buffered past a
/// return. The streams stay the caller's, to close: at once after an error or a
/// cancel, where bytes may have been read and not written. A stream that is
/// quiet keeps the relay for ever: a bound on that is the caller's cancel.
pub fn relay(io: Io, first: net.Stream, second: net.Stream, buffers: [2][]u8) Error!Relayed {
    for (buffers) |buffer| aegis.assert.invariant(buffer.len > 0, "a relay's way has room for a byte");
    const Ended = union(enum) { forth: Error!u64, back: Error!u64 };
    var storage: [2]Ended = undefined;
    var ways: Io.Select(Ended) = .init(io, &storage);
    // The other way of one that failed, or both of a canceled relay.
    defer ways.cancelDiscard();
    try ways.concurrent(.forth, carry, .{ io, first, second, buffers[0] });
    try ways.concurrent(.back, carry, .{ io, second, first, buffers[1] });
    var relayed: Relayed = .{};
    for (0..2) |_| switch (try ways.await()) {
        .forth => |count| relayed.forth = try count,
        .back => |count| relayed.back = try count,
    };
    return relayed;
}

/// One way, to `from`'s end: how many bytes went.
fn carry(io: Io, from: net.Stream, to: net.Stream, buffer: []u8) Error!u64 {
    // Where a system's waiting read can miss a Unix socket's end, one that
    // hears it. A socket whose kind is not said is read as one.
    const ip = unix.isUnix(io, from.socket.handle) == false;
    var count: u64 = 0;
    while (true) {
        const n = if (ip) try readIp(io, from, buffer) else try readAny(io, from, buffer);
        if (n == 0) break;
        try write(io, to, buffer[0..n]);
        count += n;
    }
    endSending(io, to) catch |err| switch (err) {
        // No connection any more: nobody to tell.
        error.SocketUnconnected => {},
        else => |e| return e,
    };
    return count;
}

fn readIp(io: Io, from: net.Stream, buffer: []u8) net.Stream.Reader.Error!usize {
    var data: [1][]u8 = .{buffer};
    return from.read(io, &data);
}

fn readAny(io: Io, from: net.Stream, buffer: []u8) net.Stream.Reader.Error!usize {
    return unix.readUnix(io, from, buffer, .none) catch |err| switch (err) {
        error.Timeout, error.ConcurrencyUnavailable => aegis.assert.never("a read with no time to keep has neither"),
        else => |e| e,
    };
}

fn write(io: Io, to: net.Stream, bytes: []const u8) net.Stream.Writer.Error!void {
    var left = bytes;
    while (left.len > 0) {
        const result = try io.operate(.{ .net_write = .{ .socket_handle = to.socket.handle, .data = &.{left} } });
        left = left[try result.net_write..];
    }
}

/// The system's own shutdown, whose answers are named where `Io.Threaded`
/// leaves a reset, and Windows a connection that is gone, `Unexpected`; under a
/// hooked `Io` (`reactor.testing`) that `Io`'s.
fn endSending(io: Io, to: net.Stream) net.ShutdownError!void {
    const sys = system.of(io) orelse return to.shutdown(io, .send);
    return sys.call(.socket_shutdown_how, .{ to.socket.handle, .send });
}
