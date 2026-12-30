//! One datagram, waited for no longer than a test will wait, on any `Io`:
//! std's `Threaded` bounds no receive on Windows, where a deadline races it.
const std = @import("std");
const reactor = @import("../reactor.zig");
const Io = std.Io;

/// What `socket` hears within `ms`, held in `buffer`; null for nothing, and
/// the socket is then not to be used again (`Deadlines`).
pub fn receive(io: Io, socket: *const Io.net.Socket, buffer: []u8, ms: i64) !?[]const u8 {
    var messages: [1]Io.net.IncomingMessage = .{.init};
    const count = try receiveMany(io, socket, &messages, buffer, ms) orelse return null;
    try std.testing.expectEqual(@as(usize, 1), count);
    return messages[0].data;
}

/// As `receive`, several datagrams with their control data: how many came.
pub fn receiveMany(io: Io, socket: *const Io.net.Socket, messages: []Io.net.IncomingMessage, buffer: []u8, ms: i64) !?usize {
    var watch: reactor.net.Deadlines.Watch = .init(socket.handle);
    const deadline: Io.Clock.Timestamp = .{ .clock = .awake, .raw = Io.Clock.awake.now(io).addDuration(.fromMilliseconds(ms)) };
    const operation: Io.Operation = .{ .net_receive = .{ .socket_handle = socket.handle, .message_buffer = messages, .data_buffer = buffer, .flags = .{} } };
    const result = reactor.net.Deadlines.operate(io, &watch, operation, deadline) catch |err| switch (err) {
        error.Timeout => return null,
        else => return err,
    };
    const failed, const count = result.net_receive;
    if (failed) |err| return err;
    return count;
}
