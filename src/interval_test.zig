//! `reactor.Interval` on a simulation's clock, where every time is exact,
//! and on every `Io` the system has.
const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const shakedown = @import("shakedown");
const reactor = @import("reactor.zig");
const Interval = reactor.Interval;
const backends = @import("testing/backends.zig");

const period: Io.Duration = .fromMilliseconds(10);

fn simulated(comptime check: fn (Io) anyerror!void) !void {
    const sim = try shakedown.Sim.init(testing.allocator, .{ .watchdog = null });
    defer sim.deinit();
    const outcome = sim.run(check, .{sim.io()});
    if (outcome == .failed) return outcome.failed;
    try testing.expect(outcome == .finished);
}

fn sleep(io: Io, ms: i64) !void {
    try io.sleep(.fromMilliseconds(ms), .awake);
}

/// How long after `start` something was, in milliseconds.
fn after(start: Io.Timestamp, then: Io.Timestamp) i64 {
    return start.durationTo(then).toMilliseconds();
}

/// The next `count` ticks: when each was due, and how many it passed over.
fn expectTicks(io: Io, every: *Interval, start: Io.Timestamp, due: []const i64, missed: []const u64) !void {
    for (due, missed) |at, over| {
        const tick = try every.tick(io);
        try testing.expectEqual(at, after(start, tick.due.raw));
        try testing.expectEqual(over, tick.missed);
    }
}

fn onTheGrid(io: Io) anyerror!void {
    const start = Io.Clock.awake.now(io);
    var every: Interval = .init(io, period, .{});
    try testing.expectEqual(@as(?Interval.Tick, null), every.take(io));
    for (1..6) |n| {
        const tick = try every.tick(io);
        try testing.expectEqual(@as(i64, @intCast(n * 10)), after(start, Io.Clock.awake.now(io)));
        try testing.expectEqual(@as(i64, @intCast(n * 10)), after(start, tick.due.raw));
        // Work shorter than a period moves no tick.
        try sleep(io, 7);
    }
}

test "ticks are due on the period's grid, whatever the work between them took" {
    try simulated(onTheGrid);
}

fn skipped(io: Io) anyerror!void {
    const start = Io.Clock.awake.now(io);
    var every: Interval = .init(io, period, .{});
    try sleep(io, 35);
    // Due at 10, 20 and 30: one tick for the three.
    try expectTicks(io, &every, start, &.{ 10, 40, 50 }, &.{ 2, 0, 0 });
    // A tick taken exactly as the next is due stands for both.
    try sleep(io, 20);
    try expectTicks(io, &every, start, &.{ 60, 80 }, &.{ 1, 0 });
}

test "skip gives one tick for those missed, counted, and goes on along the grid" {
    try simulated(skipped);
}

fn burst(io: Io) anyerror!void {
    const start = Io.Clock.awake.now(io);
    var every: Interval = .init(io, period, .{ .missed = .burst });
    try sleep(io, 35);
    try expectTicks(io, &every, start, &.{ 10, 20, 30 }, &.{ 0, 0, 0 });
    try testing.expectEqual(@as(i64, 35), after(start, Io.Clock.awake.now(io)));
    try expectTicks(io, &every, start, &.{40}, &.{0});
    try testing.expectEqual(@as(i64, 40), after(start, Io.Clock.awake.now(io)));
}

test "burst gives every missed tick at once, then goes on along the grid" {
    try simulated(burst);
}

fn delayed(io: Io) anyerror!void {
    const start = Io.Clock.awake.now(io);
    var every: Interval = .init(io, period, .{ .missed = .delay });
    try sleep(io, 35);
    try expectTicks(io, &every, start, &.{ 10, 45, 55 }, &.{ 2, 0, 0 });
    // Late by less than a period, no tick was missed and the grid stands.
    try sleep(io, 14);
    try expectTicks(io, &every, start, &.{ 65, 75 }, &.{ 0, 0 });
}

test "delay starts the grid anew after a missed tick, and only then" {
    try simulated(delayed);
}

fn firstAndReset(io: Io) anyerror!void {
    const start = Io.Clock.awake.now(io);
    var every: Interval = .init(io, period, .{ .first = start });
    try expectTicks(io, &every, start, &.{ 0, 10 }, &.{ 0, 0 });
    try sleep(io, 5);
    every.reset(io);
    try expectTicks(io, &every, start, &.{ 25, 35 }, &.{ 0, 0 });
}

test "the first tick is where it was asked, and a reset puts the next a period away" {
    try simulated(firstAndReset);
}

fn canceled(io: Io) anyerror!void {
    const start = Io.Clock.awake.now(io);
    var every: Interval = .init(io, period, .{});
    var waits = try io.concurrent(Interval.tick, .{ &every, io });
    try sleep(io, 5);
    try testing.expectError(error.Canceled, waits.cancel(io));
    try expectTicks(io, &every, start, &.{ 10, 20 }, &.{ 0, 0 });
}

test "a canceled wait takes no tick" {
    try simulated(canceled);
}

fn beside(io: Io) anyerror!void {
    const start = Io.Clock.awake.now(io);
    var every: Interval = .init(io, period, .{});
    var never: Io.Event = .unset;
    try testing.expectError(error.Timeout, never.waitTimeout(io, every.timeout()));
    const tick = every.take(io).?;
    try testing.expectEqual(@as(i64, 10), after(start, tick.due.raw));
    try testing.expectEqual(@as(i64, 20), after(start, every.timeout().deadline.raw));
}

test "a wait for something else ends at the tick, which is then taken" {
    try simulated(beside);
}

fn extremes(io: Io) anyerror!void {
    var never: Interval = .init(io, .max, .{});
    try testing.expectEqual(@as(?Interval.Tick, null), never.take(io));
    // Shorter than the clock can count is one nanosecond, and nothing divides by zero.
    for ([_]Io.Duration{ .zero, .fromSeconds(-1) }) |none| {
        var always: Interval = .init(io, none, .{});
        try sleep(io, 1);
        try testing.expectEqual(@as(u64, 999_999), always.take(io).?.missed);
    }
    var old: Interval = .init(io, .fromNanoseconds(1), .{ .first = .fromNanoseconds(std.math.minInt(i80)) });
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), old.take(io).?.missed);
}

test "a period of nothing, one without end and a first tick long past are kept" {
    try simulated(extremes);
}

fn threeTicks(io: Io) anyerror!void {
    var every: Interval = .init(io, .fromMilliseconds(2), .{ .missed = .burst });
    const first = every.next.raw;
    for (0..3) |n| {
        const tick = try every.tick(io);
        try testing.expectEqual(first.addDuration(.fromMilliseconds(@intCast(n * 2))), tick.due.raw);
        // Never early.
        try testing.expect(tick.due.raw.compare(.lte, Io.Clock.awake.now(io)));
    }
}

test "an interval ticks on every Io the system has, never early" {
    try backends.onEach(threeTicks);
}
