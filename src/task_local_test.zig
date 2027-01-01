//! Task-local values: who sees them, and that each is gone when its `with`
//! is over.
const std = @import("std");
const testing = std.testing;
const Io = std.Io;

const reactor = @import("reactor.zig");
const shakedown = @import("shakedown");
const current_thread = @import("testing/thread.zig");
const Driver = @import("testing/Driver.zig");
const Runtime = reactor.Runtime;
const Scheduler = @import("Scheduler.zig");

var number: reactor.TaskLocal(u32) = .{};
var word: reactor.TaskLocal([]const u8) = .{};

fn start(r: *Runtime, options: Runtime.Options) !void {
    if (!Scheduler.supported) return error.SkipZigTest;
    return r.init(testing.allocator, options) catch |err| switch (err) {
        error.BackendUnavailable => error.SkipZigTest,
        else => |e| e,
    };
}

fn seen() ?u32 {
    return if (number.get()) |n| n.* else null;
}

/// `f` below a `with` of `number`, as a function a task can be started on.
fn Below(comptime f: anytype) type {
    const F = @TypeOf(f);
    const R = @typeInfo(F).@"fn".return_type.?;
    const Result = switch (@typeInfo(R)) {
        .error_union => |e| e.payload,
        else => R,
    };
    return struct {
        fn run(io: Io, value: u32, args: std.meta.ArgsTuple(F)) anyerror!Result {
            return number.with(io, value, f, args);
        }
    };
}

fn nested(io: Io) !void {
    try testing.expectEqual(1, seen());
    try testing.expectEqual(null, word.get());
    try word.with(io, "outer", struct {
        fn both(on: Io) !void {
            try testing.expectEqual(1, seen());
            try testing.expectEqualStrings("outer", word.get().?.*);
            try testing.expectEqual(2, try number.with(on, 2, seen, .{}));
            try testing.expectEqual(1, seen());
        }
    }.both, .{io});
    try testing.expectEqual(null, word.get());
    // A task started here has none, and one started there none of ours.
    var child = try io.concurrent(seen, .{});
    try testing.expectEqual(null, child.await(io));
    // Handed on in one line.
    var given = try io.concurrent(Below(seen).run, .{ io, seen().?, .{} });
    try testing.expectEqual(1, try given.await(io));
}

fn setsAndNests(io: Io) anyerror!void {
    try testing.expectEqual(null, seen());
    try number.with(io, 1, nested, .{io});
    try testing.expectEqual(null, seen());
}

test "a value is seen below its with, by its task alone, and covered by an inner one" {
    var r: Runtime = undefined;
    try start(&r, .{ .workers = 2, .max_tasks = 32 });
    defer r.deinit();
    const io = r.io();
    try setsAndNests(io);
    var tasks: [8]Io.Future(anyerror!void) = undefined;
    for (&tasks) |*task| task.* = try io.concurrent(setsAndNests, .{io});
    var failed: ?anyerror = null;
    for (&tasks) |*task| task.await(io) catch |err| {
        failed = err;
    };
    if (failed) |err| return err;
}

test "the threads of Io.Threaded each have their own" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    setsAndNests(io) catch |err| switch (err) {
        error.ConcurrencyUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    var task = try io.concurrent(setsAndNests, .{io});
    try task.await(io);
}

fn fails(io: Io) !void {
    try testing.expectEqual(7, seen());
    try io.sleep(.zero, .awake);
    return error.Refused;
}

fn waits(io: Io, begun: *Io.Event) !void {
    try testing.expectEqual(7, seen());
    begun.set(io);
    try io.sleep(.fromSeconds(3600), .awake);
}

/// What a task sees after a `with` that ended with an error, then after one
/// that ended with a cancel.
fn waysOut(io: Io, begun: *Io.Event) anyerror!?u32 {
    try testing.expectError(error.Refused, number.with(io, 7, fails, .{io}));
    if (seen()) |left| return left;
    try testing.expectError(error.Canceled, number.with(io, 7, waits, .{ io, begun }));
    return seen();
}

test "a value is taken back after an error, and after a cancel" {
    var r: Runtime = undefined;
    try start(&r, .{ .workers = 1, .max_tasks = 8 });
    defer r.deinit();
    const io = r.io();
    var begun: Io.Event = .unset;
    var task = try io.concurrent(waysOut, .{ io, &begun });
    begun.waitUncancelable(io);
    try testing.expectEqual(null, try task.cancel(io));
}

/// A task that goes to the other of two threads, the home thread and the one
/// worker: the one it began on is held until it has.
const Moving = struct {
    began: std.Thread.Id = undefined,
    begun: Io.Event = .unset,
    free: Io.Event = .unset,
    holders: std.atomic.Value(u32) = .init(0),
    looked: std.atomic.Value(bool) = .init(false),

    fn move(m: *Moving, io: Io) !?u32 {
        defer m.looked.store(true, .release);
        m.began = current_thread.now();
        m.begun.set(io);
        try m.free.wait(io);
        try testing.expect(current_thread.now() != m.began);
        return seen();
    }

    /// Two of these wait for each other without giving their threads up, so
    /// each has one of the two threads. The one where `move` began keeps it,
    /// and the other lets `move` go on.
    fn hold(m: *Moving, io: Io) void {
        _ = m.holders.fetchAdd(1, .acq_rel);
        while (m.holders.load(.acquire) != 2) std.atomic.spinLoopHint();
        if (current_thread.now() != m.began) return m.free.set(io);
        while (!m.looked.load(.acquire)) std.atomic.spinLoopHint();
    }

    fn run(m: *Moving, io: Io) anyerror!void {
        try testing.expectEqual(9, try number.with(io, 9, move, .{ m, io }));
        try testing.expectEqual(null, seen());
    }
};

test "a value goes with its task to another thread" {
    var r: Runtime = undefined;
    try start(&r, .{ .workers = 1, .max_tasks = 8 });
    defer r.deinit();
    const io = r.io();
    var moving: Moving = .{};
    var task = try io.concurrent(Moving.run, .{ &moving, io });
    moving.begun.waitUncancelable(io);
    var one = try io.concurrent(Moving.hold, .{ &moving, io });
    var other = try io.concurrent(Moving.hold, .{ &moving, io });
    one.await(io);
    other.await(io);
    try task.await(io);
}

fn onLane(io: Io) anyerror!void {
    try testing.expectEqual(3, seen());
    try testing.expectEqual(null, try reactor.blocking(io, .general, seen, .{}));
    // One of the lane's own does not stay on its thread.
    try testing.expectEqual(4, try reactor.blocking(io, .general, setsOne, .{io}));
    try testing.expectEqual(null, try reactor.blocking(io, .general, seen, .{}));
    try testing.expectEqual(3, seen());
}

fn setsOne(io: Io) ?u32 {
    return number.with(io, 4, seen, .{}) catch null;
}

test "a function on a thread for blocking calls sees none of the task that waits for it" {
    var r: Runtime = undefined;
    try start(&r, .{ .workers = 1, .max_tasks = 8 });
    defer r.deinit();
    const io = r.io();
    try number.with(io, 3, onLane, .{io});
    var task = try io.concurrent(Below(onLane).run, .{ io, 3, .{io} });
    try task.await(io);
}

test "an async function run on its caller's stack sees none of its caller's" {
    if (!Scheduler.supported) return error.SkipZigTest;
    var d: Driver = undefined;
    try d.init(testing.allocator, 0, .{ .max_tasks = 1, .offload = .none });
    defer d.deinit();
    const io = d.io();
    const Inline = struct {
        fn run(on: Io) !void {
            // The one task there may be waits; the next runs here.
            var event: Io.Event = .unset;
            var only = try on.concurrent(Io.Event.waitUncancelable, .{ &event, on });
            var next = on.async(seen, .{});
            try testing.expectEqual(null, next.any_future);
            try testing.expectEqual(null, next.await(on));
            var group: Io.Group = .init;
            var in_group: ?u32 = 0;
            group.async(on, look, .{&in_group});
            try testing.expectEqual(null, in_group);
            try group.await(on);
            try testing.expectEqual(5, seen());
            event.set(on);
            only.await(on);
        }
        fn look(out: *?u32) void {
            out.* = seen();
        }
    };
    try number.with(io, 5, Inline.run, .{io});
}

/// One simulated task: refused, and blind to the value of the task outside.
fn simulated(io: Io, outside: ?u32, ran: *u32) !void {
    for (0..3) |_| {
        try testing.expectEqual(outside, seen());
        try testing.expectError(error.NoTaskLocals, number.with(io, 8, seen, .{}));
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    ran.* += 1;
}

fn twoSimulated(io: Io, outside: ?u32, ran: *u32) !void {
    var a = try io.concurrent(simulated, .{ io, outside, ran });
    var b = try io.concurrent(simulated, .{ io, outside, ran });
    const first = a.await(io);
    const second = b.await(io);
    try first;
    try second;
}

fn simulates(outside: ?u32) anyerror!void {
    const sim = try shakedown.Sim.init(testing.allocator, .{ .seed = 1 });
    defer sim.deinit();
    var ran: u32 = 0;
    switch (sim.run(twoSimulated, .{ sim.io(), outside, &ran })) {
        .finished => {},
        else => return error.SimulationFailed,
    }
    try testing.expectEqual(2, ran);
    try testing.expectEqual(6, seen());
}

test "the tasks of a simulation inside a task have none, and leave the task its own" {
    var r: Runtime = undefined;
    try start(&r, .{ .workers = 1, .max_tasks = 8, .stack_size = .fromRaw(1 << 20) });
    defer r.deinit();
    const io = r.io();
    var task = try io.concurrent(Below(simulates).run, .{ io, 6, .{null} });
    try task.await(io);
    // On the root the value is the thread's, and there until the `with` is
    // over, which is after the simulation.
    try number.with(io, 6, simulates, .{6});
}

const Layered = shakedown.Layer(u8, .{});

test "a layer's Io does in a task, and not where the value would be the thread's" {
    var r: Runtime = undefined;
    try start(&r, .{ .workers = 1, .max_tasks = 8 });
    defer r.deinit();
    var layer: Layered = .{ .state = 0, .base = r.io() };
    const io = layer.io();
    try testing.expectError(error.NoTaskLocals, number.with(io, 1, seen, .{}));
    var task = try io.concurrent(Below(seen).run, .{ io, 1, .{} });
    try testing.expectEqual(1, try task.await(io));
}
