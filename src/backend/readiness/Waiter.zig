//! Who waits on a readiness backend: an operation (a waiter lives in its
//! scratch) or a batch entry, and how it waits.
const Waiter = @This();

const records = @import("records.zig");
const KernelTime = @import("../kernel_time.zig").KernelTime;
const Direction = records.Direction;

/// Its neighbours in the queue it waits in, or among the timers
/// (`Timers`).
prev: ?*Waiter = null,
next: ?*Waiter = null,
/// A timer's: the first of those below it (`Timers`).
child: ?*Waiter = null,
/// Who holds this waiter: an operation (in its scratch, where the backend
/// finds the operation again by the waiter's place in it), or a batch
/// entry.
owner: Owner = .batch,
record: u32 = records.none,
place: Place = .none,
direction: Direction = .read,
how: How = .call,
/// A connect that put its socket in non-blocking mode puts it back.
restore: bool = false,
clock: Clock = .real,
/// A timer's deadline on its clock.
deadline: KernelTime = .fromRaw(0),

pub const Place = enum(u2) { none, record, timer, done };

pub const Owner = enum(u1) { batch, operation };

/// The clocks with a kernel timer of their own.
pub const Clock = enum(u1) { real, boot };

/// How an operation is made on a descriptor that is not ready yet.
pub const How = enum(u2) {
    /// A call that never waits (a socket's): made at once, and again on
    /// each readiness until it does not report `EAGAIN`.
    call,
    /// A descriptor in blocking mode: called only once it is ready.
    ready_then_call,
    /// Readiness alone (a `wait`).
    readiness,
    /// A connect under way: its outcome once the socket is writable.
    connect,
};

/// One clock's timers, the earliest found at once: a pairing heap threaded
/// through the waiters themselves, so it needs no memory and one that is
/// canceled leaves from wherever it is. Adding one is O(1); removing one is
/// O(log n) over many. No timer is due before the one it hangs from.
pub const Timers = struct {
    /// The earliest.
    first: ?*Waiter = null,

    pub fn add(t: *Timers, w: *Waiter) void {
        w.detach();
        t.first = if (t.first) |f| meld(f, w) else w;
    }

    pub fn remove(t: *Timers, w: *Waiter) void {
        const below = gather(w.child);
        if (w.prev) |p| {
            // The one before it is the timer it hangs from, or a sibling.
            if (p.child == w) p.child = w.next else p.next = w.next;
            if (w.next) |n| n.prev = p;
            if (below) |b| t.first = meld(t.first.?, b);
        } else t.first = below;
        w.detach();
    }

    /// Two heaps as one, whose first it returns: the later hangs from the
    /// earlier.
    fn meld(a: *Waiter, b: *Waiter) *Waiter {
        const earlier, const later = if (b.deadline.compare(a.deadline) == .lt) .{ b, a } else .{ a, b };
        later.prev = earlier;
        later.next = earlier.child;
        if (earlier.child) |c| c.prev = later;
        earlier.child = later;
        return earlier;
    }

    /// `first` and its siblings, whose timer above them is gone, as one heap:
    /// melded two by two, and the pairs then from the last to the first,
    /// which is what keeps a removal O(log n).
    fn gather(first: ?*Waiter) ?*Waiter {
        var rest = first;
        // The pairs, linked by `next`, the last made first.
        var pairs: ?*Waiter = null;
        while (rest) |a| {
            const other = a.next;
            rest = if (other) |b| b.next else null;
            const pair = if (other) |b| meld(a, b) else a;
            pair.prev = null;
            pair.next = pairs;
            pairs = pair;
        }
        var all: ?*Waiter = null;
        while (pairs) |pair| {
            pairs = pair.next;
            pair.next = null;
            all = if (all) |a| meld(a, pair) else pair;
        }
        return all;
    }
};

/// In no queue and among no timers.
fn detach(w: *Waiter) void {
    w.prev = null;
    w.next = null;
    w.child = null;
}
