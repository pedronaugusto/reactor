//! A push against a processor going idle, every order of their steps
//! searched on a model of x86's memory (total store order: Owens, Sarkar and
//! Sewell, TPHOLs 2009): a plain store waits in its core's buffer, unseen by
//! the others, until some later moment or that core's next locked
//! instruction. The steps are `Processor.pushLocal`'s, `Scheduler.notify`'s
//! and `wakeIdle`'s on one side, `Processor.spin`'s and `block`'s on the
//! other; of them all only the run queue's tail is written by a plain store.
const std = @import("std");
const testing = std.testing;
const shakedown = @import("shakedown");

/// How a push publishes the queue's tail.
const Publish = enum {
    /// A plain store on x86. On aarch64 the store and the load after it keep
    /// their order (`stlr`, `ldar`), so there it is as `seq_cst` here.
    release,
    /// A locked exchange on x86: seen by every core at once.
    seq_cst,
};

/// What both processors read and write.
const Memory = struct {
    /// Tasks in the pusher's queue, as another core sees them.
    queued: u8 = 0,
    /// Tasks pushed whose tail is still in the pusher's store buffer.
    buffered: u8 = 0,
    idle_count: u8 = 0,
    /// The idler starts out spinning, counted as looking.
    searching: u8 = 1,
    /// The idler's flag, and the wake its taker sends.
    sleeping: bool = false,
    woken: bool = false,

    fn drain(m: *Memory) void {
        m.queued += m.buffered;
        m.buffered = 0;
    }
};

/// A processor whose task pushes `left` tasks and then only computes.
const Pusher = struct {
    left: u8,
    at: enum { push, idle, searching, flag, claim, take, unclaim } = .push,

    fn enabled(p: *const Pusher) bool {
        return p.at != .push or p.left > 0;
    }

    fn step(p: *Pusher, m: *Memory, publish: Publish) void {
        p.at = switch (p.at) {
            .push => at: {
                p.left -= 1;
                m.buffered += 1;
                if (publish == .seq_cst) m.drain();
                break :at .idle;
            },
            .idle => if (m.idle_count == 0) .push else .searching,
            .searching => if (m.searching != 0) .push else .flag,
            .flag => if (m.sleeping) .claim else .push,
            .claim => at: {
                m.drain();
                m.searching += 1;
                break :at .take;
            },
            .take => at: {
                m.drain();
                if (!m.sleeping) break :at .unclaim;
                m.sleeping = false;
                m.woken = true;
                break :at .push;
            },
            .unclaim => at: {
                m.drain();
                m.searching -= 1;
                break :at .idle;
            },
        };
    }
};

/// A processor that has nothing to run, until it takes a task.
const Idler = struct {
    at: enum { stop_looking, raise, count, look, wait, uncount, lower, not_looking, steal, busy } = .stop_looking,

    fn enabled(i: *const Idler, m: *const Memory) bool {
        return switch (i.at) {
            .wait => m.woken,
            .busy => false,
            else => true,
        };
    }

    fn step(i: *Idler, m: *Memory) void {
        i.at = switch (i.at) {
            .stop_looking => at: {
                m.searching -= 1;
                break :at .raise;
            },
            .raise => at: {
                m.sleeping = true;
                break :at .count;
            },
            .count => at: {
                m.idle_count += 1;
                break :at .look;
            },
            .look => if (m.queued > 0) .uncount else .wait,
            .wait => .uncount,
            .uncount => at: {
                m.idle_count -= 1;
                break :at .lower;
            },
            .lower => at: {
                if (!m.sleeping) break :at .not_looking;
                m.sleeping = false;
                break :at .steal;
            },
            .not_looking => at: {
                m.searching -= 1;
                break :at .steal;
            },
            .steal => at: {
                if (m.queued == 0) break :at .raise;
                m.queued -= 1;
                break :at .busy;
            },
            .busy => unreachable, // unreachable: not enabled
        };
    }
};

const Step = enum { push, idle, drain };

fn pushAgainstIdle(publish: Publish, c: *shakedown.Case) !void {
    var m: Memory = .{};
    var pusher: Pusher = .{ .left = 1 + @as(u8, @intCast(c.source.below(1))) };
    var idler: Idler = .{};
    while (true) {
        var steps: [3]Step = undefined;
        var n: usize = 0;
        if (pusher.enabled()) {
            steps[n] = .push;
            n += 1;
        }
        if (idler.enabled(&m)) {
            steps[n] = .idle;
            n += 1;
        }
        if (m.buffered > 0) {
            steps[n] = .drain;
            n += 1;
        }
        if (n == 0) break;
        switch (steps[@intCast(c.source.below(n - 1))]) {
            .push => pusher.step(&m, publish),
            .idle => idler.step(&m),
            .drain => m.drain(),
        }
    }
    // Every step is made and every store seen. The idler sleeps only while
    // there is nothing it could take.
    if (idler.at == .wait and m.queued > 0) return error.AsleepBesideWork;
}

test "a tail published in one order with the idle count is never missed by a processor going idle" {
    const searched = try shakedown.explore(testing.allocator, Publish.seq_cst, pushAgainstIdle, .{});
    try testing.expect(searched.complete);
}

test "a tail published by a release store can be missed on x86 by a processor going idle" {
    var report: shakedown.CheckReport = undefined;
    try testing.expectError(error.PropertyFailed, shakedown.explore(testing.allocator, Publish.release, pushAgainstIdle, .{ .diagnostics = &report }));
    defer report.deinit();
    try testing.expectEqual(error.AsleepBesideWork, report.err);
}
