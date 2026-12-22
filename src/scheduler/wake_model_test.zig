//! A push against a processor going idle, every state their steps can reach
//! on a model of x86's memory (total store order: Owens, Sarkar and Sewell,
//! TPHOLs 2009): a plain store waits in its core's buffer, unseen by the
//! others, until some later moment or that core's next locked instruction.
//! The steps are those of `Processor.pushLocal`, `gather`, `Scheduler.notify`
//! and `wakeIdle` on one side, of `Processor.steal`, `spin` and `block` on the
//! other; of them all only a push's tail is a plain store.
//!
//! The steps are written after the scheduler, not run from it. There is one
//! processor pushing and one going idle, which takes one task at a time: what
//! a woken processor passes on (`Processor.passOn`), a steal of several tasks,
//! a third processor, the global queue and the inboxes are not here.
const std = @import("std");
const testing = std.testing;

/// Where a batch has its ordered store of the tail (`RunQueue.publish`), a
/// locked exchange on x86: every store before it is seen by all once it is.
const Publish = enum {
    /// Nowhere: its pushes' release stores alone.
    never,
    /// After its first task.
    after_first,
    /// After its last, before the counts are read: the scheduler's.
    after_last,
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

    /// The oldest store in the buffer is seen.
    fn drain(m: *Memory) void {
        m.queued += 1;
        m.buffered -= 1;
    }

    /// The idler takes the oldest task it can see.
    fn take(m: *Memory) bool {
        if (m.queued == 0) return false;
        m.queued -= 1;
        return true;
    }

    /// The pusher's locked instruction.
    fn locked(m: *Memory) void {
        while (m.buffered > 0) m.drain();
    }
};

/// A processor whose task pushes `batches` batches of `size` tasks and then
/// only computes.
const Pusher = struct {
    batches: u8,
    size: u8,
    pushed: u8 = 0,
    at: enum { push, publish, idle, searching, flag, claim, take, unclaim, done } = .push,

    fn enabled(p: *const Pusher) bool {
        return p.at != .done;
    }

    /// This batch has been looked for.
    fn looked(p: *Pusher) @FieldType(Pusher, "at") {
        p.pushed = 0;
        p.batches -= 1;
        return if (p.batches == 0) .done else .push;
    }

    fn step(p: *Pusher, m: *Memory, publish: Publish) void {
        p.at = switch (p.at) {
            .push => at: {
                p.pushed += 1;
                m.buffered += 1;
                const last = p.pushed == p.size;
                if (publish == .after_first and p.pushed == 1) break :at .publish;
                if (!last) break :at .push;
                break :at if (publish == .after_last) .publish else .idle;
            },
            .publish => at: {
                m.locked();
                break :at if (p.pushed == p.size) .idle else .push;
            },
            .idle => if (m.idle_count == 0) p.looked() else .searching,
            .searching => if (m.searching != 0) p.looked() else .flag,
            .flag => if (m.sleeping) .claim else p.looked(),
            .claim => at: {
                m.locked();
                m.searching += 1;
                break :at .take;
            },
            .take => at: {
                m.locked();
                if (!m.sleeping) break :at .unclaim;
                m.sleeping = false;
                m.woken = true;
                break :at p.looked();
            },
            .unclaim => at: {
                m.locked();
                m.searching -= 1;
                break :at .idle;
            },
            .done => unreachable, // unreachable: not enabled
        };
    }
};

/// A processor that has nothing to run. It takes a task where it finds one,
/// ends it, and looks again.
const Idler = struct {
    at: enum { stop_looking, raise, count, look, wait, uncount, lower, not_looking, busy, steal, start_looking, steal_looking, found } = .stop_looking,

    fn enabled(i: *const Idler, m: *const Memory) bool {
        return switch (i.at) {
            .wait => m.woken,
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
            .wait => at: {
                m.woken = false;
                break :at .uncount;
            },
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
            .busy => .steal,
            .steal => if (m.take()) .busy else .start_looking,
            .start_looking => at: {
                // Half the processors look at once at most: one of these two.
                if (m.searching > 0) break :at .raise;
                m.searching += 1;
                break :at .steal_looking;
            },
            .steal_looking => if (m.take()) .found else .stop_looking,
            .found => at: {
                m.searching -= 1;
                break :at .busy;
            },
        };
    }
};

/// Both processors and what they share, between two steps.
const State = struct {
    memory: Memory = .{},
    pusher: Pusher,
    idler: Idler = .{},

    const Step = enum { push, idle, drain };

    /// The state after `which`, or null when that step cannot be made now.
    fn after(s: State, which: Step, publish: Publish) ?State {
        var next = s;
        switch (which) {
            .push => if (s.pusher.enabled()) next.pusher.step(&next.memory, publish) else return null,
            .idle => if (s.idler.enabled(&s.memory)) next.idler.step(&next.memory) else return null,
            .drain => if (s.memory.buffered > 0) next.memory.drain() else return null,
        }
        return next;
    }
};

/// Whether some order of the steps ends with the idler asleep beside a task
/// it could take. Each state is visited once, however many orders reach it:
/// two batches of two have under 2,000 states and over 10^16 orders.
fn missed(publish: Publish, batches: u8, size: u8) !bool {
    var states: std.array_hash_map.Auto(State, void) = .empty;
    defer states.deinit(testing.allocator);
    try states.put(testing.allocator, .{ .pusher = .{ .batches = batches, .size = size } }, {});
    var visited: usize = 0;
    while (visited < states.count()) : (visited += 1) {
        const state = states.keys()[visited];
        var last = true;
        for (std.enums.values(State.Step)) |which| {
            const next = state.after(which, publish) orelse continue;
            last = false;
            try states.put(testing.allocator, next, {});
        }
        // No step is left: the pushes are made, every store is seen, and the
        // idler waits for a wake that no one sends.
        if (last and state.memory.queued > 0) return true;
    }
    return false;
}

const most = 2;

test "a batch published in one order with the idle count is never missed by a processor going idle" {
    for (1..most + 1) |batches| for (1..most + 1) |size| {
        try testing.expect(!try missed(.after_last, @intCast(batches), @intCast(size)));
    };
}

test "a batch published by release stores alone, or before its last task, can be missed on x86 by a processor going idle" {
    for (1..most + 1) |batches| for (1..most + 1) |size| {
        try testing.expect(try missed(.never, @intCast(batches), @intCast(size)));
        // A batch of one is published after its last.
        try testing.expectEqual(size > 1, try missed(.after_first, @intCast(batches), @intCast(size)));
    };
}
