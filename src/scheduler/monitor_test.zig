//! The monitor over processors the test plays, in real time: how often it
//! looks at one that is lent and has nothing to hand on.
const std = @import("std");
const testing = std.testing;
const aegis = @import("aegis");
const Io = std.Io;

const Monitor = @import("Monitor.zig");
const Scheduler = @import("../Scheduler.zig");
const Lease = Scheduler.Lease;
const Stage = Scheduler.Stage;

const Seat = struct { stage: aegis.Atomic(Stage) };

const Lent = struct {
    index: u16 = 0,
    lease: aegis.Atomic(Lease) = .init(.first),
    owner: aegis.Atomic(?*Seat),
    /// Odd: one task runs throughout.
    passes: aegis.Atomic(Monitor.Passes) = .init(.fromRaw(1)),
    site: aegis.Atomic(Scheduler.Site) = .init(.fromRaw(0)),
};

/// A scheduler whose one processor is lent to a task that computes, with
/// nothing queued there and nothing in its loop.
const Computing = struct {
    processors: []Lent,
    monitor: *Monitor,
    start: Io.Timestamp,
    /// How long the task computes.
    lasts: Io.Duration,
    /// Times the monitor asked to hand the processor on.
    asked: u32 = 0,

    fn clockIo() Io {
        return Io.Threaded.global_single_threaded.io();
    }

    pub fn isLent(_: *const Computing, stage: Stage) bool {
        return stage.mode() != .inside;
    }

    pub fn isBlocked(_: *const Computing, stage: Stage) bool {
        return stage.mode() == .blocked;
    }

    pub fn allIdle(_: *const Computing) bool {
        return false;
    }

    pub fn handOff(s: *Computing, _: *Lent, _: Lease, _: *Seat, _: Stage) Monitor.Answer {
        s.asked += 1;
        if (s.start.durationTo(Io.Clock.awake.now(clockIo())).nanoseconds >= s.lasts.nanoseconds) _ = s.monitor.quit.raise(.release);
        return .nothing;
    }
};

test "a processor lent for long with nothing to hand on is looked at seldom, its stall recorded once" {
    var monitor: Monitor = try .init(testing.allocator, 1, true, .fromMicroseconds(200), .fromMilliseconds(5));
    defer monitor.deinit(testing.allocator);
    // The stall is recorded by the site, once a program: a warning a test of
    // its own expects.
    monitor.logged[0] = 0;
    var seat: Seat = .{ .stage = .init(Stage.first.moved(.user)) };
    var lent = [1]Lent{.{ .owner = .init(&seat) }};
    var scheduler: Computing = .{
        .processors = &lent,
        .monitor = &monitor,
        .start = Io.Clock.awake.now(Computing.clockIo()),
        .lasts = .fromMilliseconds(100),
    };
    monitor.run(&scheduler);
    // At 200 us, after pauses that double to 10 ms, and at the report: some
    // twenty times in 100 ms, where every 20 us is thousands.
    try testing.expect(scheduler.asked > 0);
    try testing.expect(scheduler.asked <= 40);
    try testing.expectEqual(@as(u64, 1), monitor.stalls.load(.acquire).raw());
}
