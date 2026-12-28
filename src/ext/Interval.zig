//! A repeating timer on any `Io`: a tick every period, due on the period's
//! grid whatever the work between two ticks took. It is a value: no task,
//! no allocation, nothing to close.
//!
//! ```zig
//! var every: reactor.Interval = .init(io, .fromSeconds(1), .{});
//! while (true) {
//!     const tick = try every.tick(io);
//!     if (tick.missed > 0) log.warn("{d} ticks late", .{tick.missed});
//!     try report(io);
//! }
//! ```
//!
//! One task waits on an `Interval` at a time.
const std = @import("std");
const aegis = @import("aegis");
const clock = @import("../clock.zig");
const Io = std.Io;

const Interval = @This();

/// When the next tick is due. A caller may set it: the grid starts anew
/// there.
next: Io.Clock.Timestamp,
/// The time between two ticks: at least a nanosecond, at most 584 years.
period: clock.Span,
missed: Missed,

/// A time on the clock the ticks are due by, whichever that is.
const Point = aegis.units.Instant(.any, .nanosecond, i96);

/// What becomes of the ticks that were due before anyone waited for them: a
/// tick is missed when the next one is due too.
pub const Missed = enum {
    /// One tick, which says how many it stands for; the next is due on the
    /// grid.
    skip,
    /// Each of them, at once, until the timer has caught up. For work that
    /// must be done a number of times.
    burst,
    /// One tick, and the grid starts anew from when it was given: never two
    /// ticks closer than a period.
    delay,
};

pub const Options = struct {
    /// The first tick; null is one period from now.
    first: ?Io.Timestamp = null,
    missed: Missed = .skip,
    /// The clock the ticks are due by: `.awake` stands still while the
    /// machine sleeps, `.boot` does not, and `.real` is stepped by whoever
    /// sets it. A processor's clock cannot be slept on.
    clock: Io.Clock = .awake,
};

pub const Tick = struct {
    /// When the tick was due.
    due: Io.Clock.Timestamp,
    /// How many ticks before the next are passed over with this one: under
    /// `skip` those it stands for, under `delay` those the new grid leaves
    /// out, under `burst` none.
    missed: u64,
};

/// A timer that ticks every `period`. A period of zero or less is one
/// nanosecond: every tick is due at once.
pub fn init(io: Io, period: Io.Duration, options: Options) Interval {
    const asked = clock.spanOf(period);
    const length: clock.Span = if (asked.isPositive()) asked else .fromRaw(1);
    const first = options.first orelse later(.fromTimestamp(options.clock.now(io), .exact), length);
    return .{ .next = first.withClock(options.clock), .period = length, .missed = options.missed };
}

/// `period` after `from`, or the end of time.
fn later(from: Point, period: clock.Span) Io.Timestamp {
    return from.saturatingAdd(period.convert(.nanosecond, i96, .exact)).toTimestamp();
}

/// Waits for the next tick and takes it. A cancel takes nothing: the tick
/// stays due, and the next call gives it.
pub fn tick(i: *Interval, io: Io) Io.Cancelable!Tick {
    while (true) {
        try i.next.wait(io);
        // An `Io` whose sleep ends early waits again.
        return i.take(io) orelse continue;
    }
}

/// The next tick where it is due, without waiting; null where it is not.
pub fn take(i: *Interval, io: Io) ?Tick {
    const next = i.next;
    const due: Point = .fromTimestamp(next.raw, .exact);
    const now: Point = .fromTimestamp(next.clock.now(io), .exact);
    if (now.compare(due) == .lt) return null;
    const length = i.period.convert(.nanosecond, i96, .exact);
    const passed = due.saturatingDurationTo(now).ratio(length) catch 0; // a period of zero, set by hand, passes over none
    const from = switch (i.missed) {
        .burst => due,
        .skip => due.saturatingAdd(length.saturatingMul(passed)), // at most now
        .delay => if (passed > 0) now else due,
    };
    i.next.raw = later(from, i.period);
    return .{ .due = next, .missed = if (i.missed == .burst) 0 else std.math.lossyCast(u64, passed) };
}

/// The next tick as a deadline, for a call that waits for something else
/// beside it (`waitAny`, a read, a connect). When it ends in
/// `error.Timeout`, `take` has the tick.
pub fn timeout(i: *const Interval) Io.Timeout {
    return .{ .deadline = i.next };
}

/// Starts the grid anew: the next tick is one period from now.
pub fn reset(i: *Interval, io: Io) void {
    i.next.raw = later(.fromTimestamp(i.next.clock.now(io), .exact), i.period);
}
