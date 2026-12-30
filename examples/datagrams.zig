//! A datagram socket that asks for the ECN mark, the local address and whole
//! datagrams, says what the system has of it, and takes several datagrams a
//! call with their control data.
const std = @import("std");
const reactor = @import("reactor");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var runtime: reactor.Runtime = undefined;
    runtime.init(gpa, .{}) catch |err| switch (err) {
        // No evented backend on this system yet.
        error.BackendUnavailable => return,
        else => |e| return e,
    };
    defer runtime.deinit();
    const io = runtime.io();

    // --- README:datagrams ---
    // Asked before the bind, so the first datagram has it. What this system
    // lacks is no error: `took` says what it has.
    var bound = try reactor.net.bindDatagrams(io, &.{ .ip4 = .loopback(0) }, .{ .marks = true, .local_address = true, .unfragmented = true });
    defer bound.socket.deinit(io);
    const socket = bound.socket.borrow();
    if (!bound.took.marks) std.log.info("no ECN on this system", .{});
    std.log.info("one send makes {d} datagrams at most", .{bound.took.segments});

    for ([_][]const u8{ "one", "two" }) |text| try socket.send(io, &socket.address, text);

    // Room for four datagrams of any length, and for the control data of each.
    const buffer = try gpa.alloc(u8, 4 * 65_535);
    defer gpa.free(buffer);
    var control: [4][128]u8 align(@alignOf(usize)) = undefined;
    var messages: [4]std.Io.net.IncomingMessage = @splat(.init);
    var heard: usize = 0;
    while (heard < 2) {
        for (&messages, &control) |*message, *room| message.control = room;
        const failed, const count = socket.receiveManyTimeout(io, &messages, buffer, .{}, .none);
        if (failed) |err| return err;
        // Each message's `control` holds what came with it, by the numbers in
        // `reactor.net.control`: the mark, the address it was sent to.
        for (messages[0..count]) |message| std.log.info("{s}, {d} bytes of control data", .{ message.data, message.control.len });
        heard += count;
    }
    // --- README:datagrams ---
}
