//! A service that says it is there to a multicast group, on a timer, and a
//! program that hears it, both on this machine's loopback.
const std = @import("std");
const reactor = @import("reactor");

const loopback: std.Io.net.Interface = .{ .index = 1 };
const group: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 239, 255, 77, 7 }, .port = 47_707 } };

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    // --- README:multicast ---
    // `share_port`: every program of this machine that looks for services
    // binds the same port.
    var socket = try reactor.net.bind(io, &.{ .ip4 = .unspecified(group.getPort()) }, .{ .share_port = true });
    defer socket.deinit(io);
    try reactor.net.joinGroup(io, socket.borrow().*, .{ .address = group, .interface = loopback });
    // --- README:multicast ---

    var said = try io.concurrent(announce, .{io});
    defer said.cancel(io) catch |err| if (err != error.Canceled) std.log.err("the announcer ended: {t}", .{err});
    for (0..3) |_| {
        var buffer: [64]u8 = undefined;
        const heard = try socket.borrow().receive(io, &buffer);
        std.debug.assert(std.mem.eql(u8, heard.data, "here"));
    }
}

fn announce(io: std.Io) !void {
    var socket = try reactor.net.bind(io, &.{ .ip4 = .unspecified(0) }, .{ .socket = .{ .multicast = .{ .interface = loopback, .ttl = 0 } } });
    defer socket.deinit(io);
    // --- README:interval ---
    var every: reactor.Interval = .init(io, .fromMilliseconds(20), .{});
    while (true) {
        // Due every 20 ms, however long the send took; `tick.missed` says
        // how many ticks went by unanswered.
        const tick = try every.tick(io);
        if (tick.missed > 0) std.log.info("{d} late", .{tick.missed});
        try socket.borrow().send(io, &group, "here");
    }
    // --- README:interval ---
}
