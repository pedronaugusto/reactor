//! The monitor: one thread that samples the processors. A worker that has
//! lent its processor for `handoff_after` (its task running its own code,
//! or sitting in a blocking call: its seat's `stage`) loses it to a spare
//! thread when it has work, so the tasks queued there and the loop's
//! completions go on. A
//! task that has held its processor for `report_after` without switching
//! out is recorded as a stall: where it was started, and for how long.
//!
//! The samples cost the processors two stores per task switch (`passes`,
//! `site`) and nothing else: the monitor reads its own clock. It samples
//! every 20 µs while a blocking call begins or a task calls into the runtime
//! and out again across samples, and backs off to 10 ms while tasks come and
//! go or nothing is left to do but wait: a lent processor is looked at again
//! when `handoff_after` is up, a task holding one when `report_after` is. A
//! processor lent past `handoff_after` with nothing to hand on is looked at
//! seldom, until whoever gives it something wakes the monitor. It parks when
//! every processor waits in its kernel. A blocking call that begins while
//! it sleeps long wakes it; a task computing is found within the sample
//! after its lending began, so 10 ms at most after the monitor last looked.
const Monitor = @This();

/// The wakes sent to the monitor.
const Wakes = aegis.units.Count(Monitor, u32);

/// Stalls ever recorded.
const Stalls = aegis.units.Count(Stall, u64);
/// Processors' work handed to another thread.
const Handoffs = aegis.units.Count(Monitor, u64);

const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const clocks = @import("../clock.zig");
const Stage = @import("stage.zig").Stage;
const Raised = @import("../sync/Raised.zig");

/// Switches into and out of tasks on a processor: odd while one runs. The
/// processors count them and the monitor samples them.
pub const Passes = aegis.units.Count(Sample, u32);

/// What the monitor remembers of one processor between samples.
pub const Sample = struct {
    /// The owner's seat (an opaque `*Scheduler.Seat`) and its stage.
    owner: ?*const anyopaque = null,
    stage: Stage = .first,
    stage_since: clocks.Awake = .fromRaw(0),
    passes: Passes = .fromRaw(0),
    passes_since: clocks.Awake = .fromRaw(0),
    reported: bool = false,
};

/// What came of handing a lent processor on.
pub const Answer = enum {
    /// A spare thread has it.
    handed,
    /// It has nothing only its owner can do: whoever gives it something
    /// tells the monitor.
    nothing,
    /// There was no thread to hand it to, or its owner came back or changed.
    lost,
};

/// One recorded stall.
pub const Stall = struct {
    /// Where the task was started (`concurrent`, `async`, a group call);
    /// 0 for the root.
    site: usize,
    processor: u16,
    /// How long it had held the processor when recorded.
    duration: Io.Duration,
};

pub const records_kept = 32;
/// A place in the ring of the latest stalls: stepping past the last wraps
/// to the first, as the ring holds a power of two.
const RecordSlot = std.math.IntFittingRange(0, records_kept - 1);
comptime {
    if (!std.math.isPowerOfTwo(records_kept)) @compileError("the ring of stalls wraps by its slot's width");
}
const sites_logged = 64;
const shortest: clocks.Span = .literal("20us");
const no_site = std.math.maxInt(usize);
const longest: clocks.Span = .literal("10ms");

samples: []Sample,
handoff_after: clocks.Span,
report_after: ?clocks.Span,
handoff: bool,
thread: ?std.Thread = null,
/// What the monitor sleeps on: moved to wake it early, a count that wraps.
word: aegis.Atomic(Wakes) = .init(.fromRaw(0)),
/// Sleeping longer than the shortest interval, or parked: a blocking call
/// or a processor waking up wakes it.
slow: Raised = .{},
parked: Raised = .{},
stalls: aegis.Atomic(Stalls) = .init(.fromRaw(0)),
/// Set by `stop`.
quit: Raised = .{},
/// Processors handed to a spare, counted by `Scheduler.handOff` before the
/// spare is given each one.
handoffs: aegis.Atomic(Handoffs) = .init(.fromRaw(0)),
/// The latest stalls, a ring: `stalls` says how many were ever recorded.
records: [records_kept]Stall = undefined,
/// Where the next stall is recorded, over the oldest once the ring is full.
next_record: RecordSlot = 0,
/// The sites a stall was logged for (safe builds log each site once).
logged: [sites_logged]usize = @splat(no_site),

pub fn init(gpa: Allocator, processors: usize, handoff: bool, handoff_after: Io.Duration, report_after: ?Io.Duration) Allocator.Error!Monitor {
    const samples = try gpa.alloc(Sample, processors);
    @memset(samples, .{});
    return .{
        .samples = samples,
        .handoff = handoff,
        .handoff_after = clocks.spanOf(handoff_after),
        .report_after = if (report_after) |d| clocks.spanOf(d) else null,
    };
}

pub fn deinit(m: *Monitor, gpa: Allocator) void {
    gpa.free(m.samples);
    m.* = undefined;
}

fn system() Io {
    return Io.Threaded.global_single_threaded.io();
}

fn now() clocks.Awake {
    return clocks.awakeOf(Io.Clock.awake.now(system()));
}

/// From a processor: something to watch began while the monitor sleeps long.
pub fn poke(m: *Monitor) void {
    if (!m.slow.raised(.monotonic)) return;
    m.slow.clear(.monotonic);
    _ = m.word.fetchAddWrapping(.fromRaw(1), .release);
    m.word.wake(system(), 1);
}

/// At stop, before any processor's thread may end: the monitor reads their
/// seats.
pub fn stop(m: *Monitor) void {
    _ = m.quit.raise(.release);
    _ = m.word.fetchAddWrapping(.fromRaw(1), .release);
    m.word.wake(system(), 1);
    if (m.thread) |t| t.join();
    m.thread = null;
}

/// The monitor's body. `S` is the scheduler: its processors carry
/// `owner` (a seat with its `stage`), `passes` and `site`; it answers
/// `isLent`, `isBlocked`, `handOff` and `allIdle`.
pub fn run(m: *Monitor, s: anytype) void {
    var delay = shortest;
    while (!m.quit.raised(.acquire)) {
        // Before the samples: a processor given something as it is looked at
        // moves the word, and the sleep below ends at once.
        const seen = m.word.load(.acquire);
        _ = m.slow.raise(.seq_cst);
        const t = now();
        var soonest = longest;
        for (s.processors, m.samples) |*p, *sample| soonest = least(soonest, m.look(s, p, sample, t));
        delay = least(doubled(delay), soonest);
        if (soonest.eql(longest) and s.allIdle()) {
            _ = m.parked.raise(.seq_cst);
            // A processor that leaves its kernel wait after this check
            // sees `parked` and wakes the monitor.
            if (s.allIdle() and !m.quit.raised(.acquire)) m.word.waitUncancelable(system(), seen);
            m.parked.clear(.monotonic);
            delay = shortest;
            continue;
        }
        if (delay.compare(shortest) != .gt) m.slow.clear(.monotonic);
        m.word.waitTimeout(system(), seen, .{ .duration = .{ .raw = delay.toIoDuration(), .clock = .awake } }) catch aegis.assert.never("the monitor is no task: nothing cancels it");
        if (m.word.load(.acquire) != seen) delay = shortest;
    }
}

/// One processor's sample, and how long until it needs the next: `longest`
/// when nothing about it is worth a closer look.
fn look(m: *Monitor, s: anytype, p: anytype, sample: *Sample, t: clocks.Awake) clocks.Span {
    var next = longest;
    // Lent since before the last sample, in one stretch: when to look again
    // is known.
    var settled = false;
    // The word before the owner: the owner is stored first (`holdFrom`),
    // so the owner read is the word's or a later one's, and a stale pair
    // fails the claim.
    const word = p.lease.load(.acquire);
    if (p.owner.load(.acquire)) |owner| {
        const stage = owner.stage.load(.acquire);
        if (s.isLent(stage)) {
            if (sample.stage != stage or sample.owner != @as(*const anyopaque, owner)) {
                sample.stage = stage;
                sample.owner = owner;
                sample.stage_since = t;
                // A blocking call is watched from its start, a task's own code
                // once it outlasts a sample: most are over long before.
                if (s.isBlocked(stage)) next = shortest;
            } else {
                settled = true;
                if (left(clocks.since(sample.stage_since, t), m.handoff_after)) |rest| {
                    next = least(next, rest);
                } else if (m.handoff) {
                    // One it hands on it counts, before the spare has it.
                    switch (s.handOff(p, word, owner, stage)) {
                        .handed, .lost => next = shortest,
                        .nothing => {},
                    }
                }
            }
        }
    }
    const passes = p.passes.load(.acquire);
    // Odd while a task runs.
    if (passes.raw() & 1 == 0) {
        sample.passes = passes;
        return next;
    }
    if (!sample.passes.eql(passes)) {
        sample.passes = passes;
        sample.passes_since = t;
        sample.reported = false;
        return next;
    }
    // One task across samples, in the runtime or just out of it: it may lend
    // the processor for long from any moment.
    if (m.handoff and !settled) next = shortest;
    if (sample.reported) return next;
    const after = m.report_after orelse return next;
    const held = clocks.since(sample.passes_since, t);
    if (left(held, after)) |rest| return least(next, rest);
    sample.reported = true;
    m.record(.{ .site = p.site.load(.monotonic).raw(), .processor = p.index, .duration = held.toIoDuration() });
    return next;
}

/// What is left of `whole` after `gone`, at least `shortest`; null when it
/// is up.
fn left(gone: clocks.Span, whole: clocks.Span) ?clocks.Span {
    if (gone.compare(whole) != .lt) return null;
    const rest = whole.saturatingSub(gone);
    return if (rest.compare(shortest) == .lt) shortest else rest;
}

fn least(a: clocks.Span, b: clocks.Span) clocks.Span {
    return if (b.compare(a) == .lt) b else a;
}

/// Twice `delay`, at most `longest`.
fn doubled(delay: clocks.Span) clocks.Span {
    const twice = delay.mul(2) catch return longest;
    return if (twice.compare(longest) == .gt) longest else twice;
}

fn record(m: *Monitor, stall: Stall) void {
    // The monitor's thread alone records: a plain step, published.
    const n = m.stalls.load(.monotonic);
    m.records[m.next_record] = stall;
    m.next_record +%= 1;
    m.stalls.store(n.add(.fromRaw(1)) catch aegis.assert.never("no program records 2^64 stalls"), .release);
    if (builtin.optimize != .debug and builtin.optimize != .safe) return;
    for (&m.logged) |*site| {
        if (site.* == stall.site) return;
        if (site.* == no_site) {
            site.* = stall.site;
            const held = aegis.units.Duration(.microsecond, u64).fromIoDurationClamped(stall.duration, .down);
            std.log.scoped(.reactor).warn("a task started at 0x{x} held processor {d} for {f} without switching out", .{ stall.site, stall.processor, held });
            return;
        }
    }
}
