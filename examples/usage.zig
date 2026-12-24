const std = @import("std");
const reactor = @import("reactor");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    // --- README:usage ---
    var runtime: reactor.Runtime = undefined;
    runtime.init(gpa, .{}) catch |err| switch (err) {
        // No evented backend on this system yet.
        error.BackendUnavailable => return,
        else => |e| return e,
    };
    defer runtime.deinit();
    const io = runtime.io();

    // Plain std.Io code: a thousand tasks, each a stack of its own, none a
    // thread, each with a result of its own to write.
    var squares: [1000]u64 = undefined;
    var group: std.Io.Group = .init;
    for (&squares, 0..) |*square, i| group.async(io, work, .{ io, i, square });
    try group.await(io);
    var total: u64 = 0;
    for (squares) |square| total += square;
    std.debug.assert(total == 332_833_500);
    // --- README:usage ---
}

fn work(io: std.Io, i: u64, square: *u64) std.Io.Cancelable!void {
    try io.sleep(.fromMicroseconds(@intCast(i % 7)), .awake);
    square.* = i * i;
}
