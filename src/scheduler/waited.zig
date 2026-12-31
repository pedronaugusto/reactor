//! How long a processor has waited in its kernel, and whether it waits now,
//! in one word its owner writes and any thread reads whole.
const std = @import("std");
const clocks = @import("../clock.zig");

pub const Waited = enum(u64) {
    /// Not at all, and not now.
    none = 0,
    _,

    /// While it runs, the time it waited; while it waits, that less the time
    /// it began, both in nanoseconds and wrapping.
    const Word = packed struct(u64) { waiting: bool, ns: u63 };

    fn of(word: Word) Waited {
        return @fromBackingInt(@as(u64, @bitCast(word)));
    }

    fn parts(w: Waited) Word {
        return @bitCast(@backingInt(w));
    }

    /// Its wait begins at `now`.
    pub fn begun(w: Waited, now: clocks.Awake) Waited {
        return .of(.{ .waiting = true, .ns = w.parts().ns -% point(now) });
    }

    /// Its wait ends at `now`.
    pub fn ended(w: Waited, now: clocks.Awake) Waited {
        return .of(.{ .waiting = false, .ns = w.parts().ns +% point(now) });
    }

    /// The time it has waited by `now`, a wait under way counted so far.
    /// Never below zero: `now` may be read before the wait it is told of.
    pub fn by(w: Waited, now: clocks.Awake) clocks.Span {
        const word = w.parts();
        if (!word.waiting) return .fromRaw(word.ns);
        const signed: i63 = @bitCast(word.ns +% point(now));
        return .fromRaw(@intCast(@max(signed, 0)));
    }

    /// A point of the timeline in the word's width, which wraps after 292 years.
    fn point(now: clocks.Awake) u63 {
        return @truncate(now.raw());
    }
};

test "a wait counts while it lasts and once it is over" {
    const at = struct {
        fn at(ns: u64) clocks.Awake {
            return .fromRaw(ns);
        }
    }.at;
    var waited: Waited = .none;
    try std.testing.expectEqual(0, waited.by(at(1000)).raw());
    waited = waited.begun(at(1000));
    try std.testing.expectEqual(500, waited.by(at(1500)).raw());
    // A clock read before the wait began.
    try std.testing.expectEqual(0, waited.by(at(900)).raw());
    waited = waited.ended(at(3000));
    try std.testing.expectEqual(2000, waited.by(at(9000)).raw());
    waited = waited.begun(at(9000)).ended(at(9001));
    try std.testing.expectEqual(2001, waited.by(at(9001)).raw());
}
