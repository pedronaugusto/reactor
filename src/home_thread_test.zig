//! Tasks kept on the home thread, wherever they are started and whoever
//! holds the home processor.
const std = @import("std");
const testing = std.testing;
const Io = std.Io;

const reactor = @import("reactor.zig");
const current_thread = @import("testing/thread.zig");
const Runtime = reactor.Runtime;
const Scheduler = @import("Scheduler.zig");

fn start(r: *Runtime, options: Runtime.Options) !void {
    if (!Scheduler.supported) return error.SkipZigTest;
    return r.init(testing.allocator, options) catch |err| switch (err) {
        error.BackendUnavailable => error.SkipZigTest,
        else => |e| e,
    };
}

/// Every step of a task on the thread `home`, over yields, sleeps and calls
/// on a lane.
fn stays(io: Io, home: std.Thread.Id) !void {
    for (0..20) |round| {
        try testing.expectEqual(home, current_thread.now());
        if (round % 3 == 0) try io.sleep(.fromMicroseconds(50), .awake) else try io.sleep(.zero, .awake);
        if (round % 5 == 0) try reactor.blocking(io, .general, nothing, .{});
    }
    try testing.expectEqual(home, current_thread.now());
}

fn nothing() void {}

/// From a task any worker may run.
fn startsOne(io: Io, home: std.Thread.Id) !void {
    var task = try reactor.concurrent(io, stays, .{ io, home }, .{ .home_thread = true });
    try task.await(io);
}

test "a task of the home thread never leaves it, started there or by a worker's task" {
    for ([_]Runtime.Scheduling{ .stealing, .per_core }) |scheduling| {
        var r: Runtime = undefined;
        try start(&r, .{ .workers = 3, .max_tasks = 64, .scheduling = scheduling });
        defer r.deinit();
        const io = r.io();
        const home = current_thread.now();
        var tasks: [16]Io.Future(anyerror!void) = undefined;
        for (&tasks, 0..) |*task, i| task.* = if (i % 2 == 0)
            try reactor.concurrent(io, any(stays), .{ io, home }, .{ .home_thread = true, .priority = if (i % 4 == 0) .latency else .normal })
        else
            try io.concurrent(any(startsOne), .{ io, home });
        var failed: ?anyerror = null;
        for (&tasks) |*task| task.await(io) catch |err| {
            failed = err;
        };
        if (failed) |err| return err;
    }
}

/// `f` with any error for its set, so its futures are of one type.
fn any(comptime f: anytype) fn (Io, std.Thread.Id) anyerror!void {
    return struct {
        fn run(io: Io, home: std.Thread.Id) anyerror!void {
            return f(io, home);
        }
    }.run;
}

const Aside = struct {
    ran: std.atomic.Value(bool) = .init(false),
    marked: std.atomic.Value(bool) = .init(false),
    on: std.Thread.Id = undefined,

    fn run(a: *Aside) void {
        a.on = current_thread.now();
        a.ran.store(true, .release);
    }

    fn mark(a: *Aside) void {
        a.marked.store(true, .release);
    }
};

test "a spare that holds the home processor leaves the home thread's tasks to it" {
    var r: Runtime = undefined;
    try start(&r, .{ .workers = 1, .max_tasks = 16 });
    defer r.deinit();
    // Only where a computing thread's processor is handed on.
    if (!r.core.processors[0].lends) return error.SkipZigTest;
    const io = r.io();
    const home = current_thread.now();
    for (0..3) |_| {
        var a: Aside = .{};
        var task = try reactor.concurrent(io, Aside.run, .{&a}, .{ .home_thread = true });
        // Queued behind it on the home processor, whose LIFO slot no other
        // processor takes from: it runs once a spare has the processor.
        var marker = try io.concurrent(Aside.mark, .{&a});
        while (!a.marked.load(.acquire)) std.atomic.spinLoopHint();
        // The spare looks at the other task too, before or after; this
        // thread, which alone may run it, is still here.
        const until = Io.Clock.awake.now(testing.io).addDuration(.fromMilliseconds(5));
        while (Io.Clock.awake.now(testing.io).nanoseconds < until.nanoseconds) std.atomic.spinLoopHint();
        try testing.expect(!a.ran.load(.acquire));
        task.await(io);
        marker.await(io);
        try testing.expect(a.ran.load(.acquire));
        try testing.expectEqual(home, a.on);
    }
    try testing.expect(r.stats().handoffs >= 3);
}
