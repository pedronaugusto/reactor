//! The futex wait table: buckets of waiters keyed by address, one lock per
//! bucket. A waiter is a parked task or a thread outside the runtime (which
//! waits on a kernel futex of its own), so a wake from either side reaches
//! the other.
//!
//! A task inserts itself under the bucket lock and the lock is released
//! only once the task is off its stack, so a wake can never resume a task
//! still switching away. A timed wait arms a timer on the task's processor
//! and holds the task there until it has disarmed it.
//!
//! A cancelable wait publishes its cancel hook before the waiter is in its
//! bucket, so a cancel can reach a waiter not linked yet: the hook records
//! it on the waiter, under the bucket lock, and the wait finds it there
//! before it links, instead of parking with nobody left to wake it.
const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;

const Task = @import("../scheduler/Task.zig");
const Scheduler = @import("../Scheduler.zig");
const perform = @import("perform.zig");

pub const bucket_count = 1024;

/// Tests only: called by a cancelable wait of a task between publishing its
/// cancel hook and linking its waiter, where a test lands a cancel.
pub var window_for_test: aegis.Atomic(?*const fn (t: *Task) void) = .init(null);

/// Tests only: called by a cancelable wait of a thread once its kernel wait
/// has ended and before it leaves its bucket, where a test lands a wake.
pub var ended_for_test: aegis.Atomic(?*const fn () void) = .init(null);

pub const Table = struct {
    buckets: [bucket_count]Bucket = @splat(.init(.{})),

    fn bucket(table: *Table, ptr: *const u32) *Bucket {
        const address: usize = @intFromPtr(ptr); // safe: hashed, never dereferenced
        const h = (address >> 2) *% 0x9E3779B97F4A7C15;
        return &table.buckets[@intCast(h >> (@bitSizeOf(usize) - 10))];
    }
};

/// A bucket's waiters, oldest first. Its sections are a few link stores:
/// the spin lock never covers a park, a wake or a call out.
const Chain = struct {
    head: ?*Waiter = null,
    tail: ?*Waiter = null,

    fn append(c: *Chain, w: *Waiter) void {
        w.next = null;
        w.prev = c.tail;
        if (c.tail) |t| t.next = w else c.head = w;
        c.tail = w;
        w.linked = true;
    }

    fn remove(c: *Chain, w: *Waiter) void {
        if (w.prev) |p| p.next = w.next else c.head = w.next;
        if (w.next) |n| n.prev = w.prev else c.tail = w.prev;
        w.next = null;
        w.prev = null;
        w.linked = false;
    }
};

const Bucket = aegis.Guarded(Chain);

const Outcome = enum(u8) { waiting, woken, canceled, timed_out };

/// Whether a thread waiting off the runtime has been woken.
const Woken = enum(u32) { waiting, woken };

const Waiter = struct {
    next: ?*Waiter = null,
    prev: ?*Waiter = null,
    ptr: *const u32,
    linked: bool = false,
    outcome: Outcome = .waiting,
    /// The parked task, or null for a thread outside the runtime.
    task: ?*Task,
    /// A thread's: set when it is woken.
    word: aegis.Atomic(Woken) = .init(.waiting),
    bucket: *Bucket,
    /// The task's own, which wakes it: it may wait through another
    /// runtime's `Io`. Null for a thread.
    scheduler: ?*Scheduler,
    hook: Task.Hook = .{ .cancel = cancelHook },
    deadline: perform.Deadline = .{ .fire = timedOut },

    /// A cancel of the waiting task: out of the bucket, and runnable. One
    /// not linked yet and not woken has not parked: the cancel is recorded
    /// on it, and its wait returns it instead of linking.
    fn cancelHook(hook: *Task.Hook, t: *Task) void {
        const w: *Waiter = @alignCast(@fieldParentPtr("hook", hook)); // safe: the field belongs to this record
        var held = w.bucket.acquire();
        const was = w.linked;
        if (was) held.value().remove(w);
        if (w.outcome == .waiting) w.outcome = .canceled;
        held.deinit();
        if (was) w.scheduler.?.ready(t, .woken);
    }

    fn timedOut(d: *perform.Deadline) void {
        const w: *Waiter = @alignCast(@fieldParentPtr("deadline", d)); // safe: the field belongs to this record
        var held = w.bucket.acquire();
        const was = w.linked;
        if (was) {
            held.value().remove(w);
            w.outcome = .timed_out;
        }
        held.deinit();
        if (was) w.scheduler.?.ready(w.task.?, .completed);
    }
};

/// The parked task's guard, released once the task is off its stack, which
/// still holds the guard.
const Release = struct {
    after: Scheduler.After = .{ .run = unlockAfterPark },
    handoff: *Bucket.Handoff,

    fn unlockAfterPark(after: *Scheduler.After, t: *Task) void {
        _ = t;
        const release: *Release = @fieldParentPtr("after", after);
        release.handoff.release();
    }
};

/// What a wait reports: `error.Canceled` where it is `cancelable`, and
/// nothing where it is not.
pub fn Waited(comptime cancelable: bool) type {
    return if (cancelable) error{Canceled}!void else void;
}

/// Waits while `ptr.*` is `expected`, until a wake, `timeout`, a cancel
/// (when `cancelable`), or spuriously. Only `error.Canceled` is reported.
pub fn wait(table: *Table, ptr: *const u32, expected: u32, timeout: Io.Timeout, comptime cancelable: bool) Waited(cancelable) {
    const b = table.bucket(ptr);
    const p = Scheduler.processor() orelse return waitThread(b, ptr, expected, timeout, cancelable);
    const t = p.current orelse return waitThread(b, ptr, expected, timeout, cancelable);
    var w: Waiter = .{ .ptr = ptr, .task = t, .bucket = b, .scheduler = p.scheduler };
    if (cancelable) try t.enterWait(&w.hook);
    if (builtin.is_test and cancelable) if (window_for_test.load(.acquire)) |window| window(t);
    var held = b.acquire();
    // A cancel that came after the hook was published and before the
    // waiter is linked found it unlinked and left it here.
    if (cancelable and w.outcome == .canceled) {
        held.deinit();
        t.leaveWait();
        return t.acknowledge();
    }
    if (@atomicLoad(u32, ptr, .seq_cst) != expected) {
        held.deinit();
        t.leaveWait();
        Scheduler.spend();
        return;
    }
    held.value().append(&w);
    if (perform.deadline(p, timeout)) |deadline| w.deadline.arm(deadline);
    // Released once the task is off its stack, by the scheduler: a declared hand-off.
    var handoff = held.handOff();
    var release: Release = .{ .handoff = &handoff };
    Scheduler.park(&release.after);
    // Back on the processor that armed the timer: disarm it there.
    w.deadline.disarm();
    t.leaveWait();
    // Only a cancelable wait entered the hook a cancel reaches.
    if (cancelable and w.outcome == .canceled) return t.acknowledge();
}

/// A thread outside the runtime waits on a kernel futex of its own. A
/// thread `Io.Threaded` runs a task on (a lane's) is cancelled by
/// `Threaded`'s own mechanism. One a waker took from its bucket is woken
/// whatever else ended its wait, as a task is: the wake was meant for one
/// waiter, and a canceled one would leave with it.
fn waitThread(b: *Bucket, ptr: *const u32, expected: u32, timeout: Io.Timeout, comptime cancelable: bool) Waited(cancelable) {
    var w: Waiter = .{ .ptr = ptr, .task = null, .bucket = b, .scheduler = null };
    var held = b.acquire();
    if (@atomicLoad(u32, ptr, .seq_cst) != expected) {
        held.deinit();
        return;
    }
    held.value().append(&w);
    held.deinit();
    const sys = Scheduler.system();
    const outcome: Waited(cancelable) = if (cancelable)
        w.word.waitTimeout(sys, .waiting, aegis.units.clampTimeout(timeout).toDeadline(sys))
    else
        w.word.waitUncancelable(sys, .waiting);
    if (builtin.is_test and cancelable) if (ended_for_test.load(.acquire)) |window| window();
    held = b.acquire();
    const still = w.linked;
    if (still) held.value().remove(&w);
    held.deinit();
    if (still) return outcome;
    // A waker unlinked it and will set the word: wait for that, so the
    // waker never writes to a frame that is gone.
    while (w.word.load(.acquire) == .waiting) w.word.waitUncancelable(sys, .waiting);
    // The cancel is left for the thread's next cancelation point.
    if (cancelable) outcome catch sys.recancel();
}

/// Wakes up to `max` waiters on `ptr`, oldest first.
pub fn wake(table: *Table, ptr: *const u32, max: u32) void {
    if (max == 0) return;
    const b = table.bucket(ptr);
    var woken: ?*Waiter = null;
    var last: ?*Waiter = null;
    var n: u32 = 0;
    var held = b.acquire();
    var it = held.value().head;
    while (it) |w| {
        it = w.next;
        if (w.ptr != ptr) continue;
        held.value().remove(w);
        w.outcome = .woken;
        if (last) |l| l.next = w else woken = w;
        last = w;
        n += 1;
        if (n == max) break;
    }
    held.deinit();
    // Off the bucket, each waiter is now ours alone until we wake it.
    while (woken) |w| {
        woken = w.next;
        if (w.task) |t| {
            w.scheduler.?.ready(t, .woken);
        } else {
            w.word.store(.woken, .release);
            w.word.wake(Scheduler.system(), 1);
        }
    }
}
