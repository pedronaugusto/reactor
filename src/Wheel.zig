//! A hierarchical timing wheel: 7 levels of 64 slots, level 0 one tick per
//! slot, level k 64^k ticks per slot, so 2^42 ticks before the overflow
//! list. A loop's tick is one microsecond (`clock.Tick`); inside, ticks are
//! plain integers, since the placement is bit arithmetic on one kind of number.
//!
//! Arming and disarming are O(1). A 64-bit occupancy mask per level finds
//! the next deadline with one count of trailing zeros per level, so moving
//! time forward costs per level, never per tick. A timer is placed by the
//! highest bit in which its deadline differs from the current tick; it
//! moves down at most six times before it fires, and one disarmed first
//! never moves. Timers due at the same tick fire in the order they were
//! armed.
//!
//! Single-threaded: the wheel belongs to its loop's thread.
const Wheel = @This();

const std = @import("std");
const aegis = @import("aegis");
const assert = aegis.assert.invariant;
const Tick = @import("clock.zig").Tick;

pub const levels = 7;
pub const slots_per_level = 64;
const slot_bits = 6;
const slot_mask: u64 = slots_per_level - 1;
/// Deadlines this far past the current tick wait on the overflow list.
pub const horizon_bits = levels * slot_bits;

/// One timer. Owned by its user, linked into the wheel between `arm` and
/// its firing or `disarm`; it must not move while linked.
pub const Node = struct {
    /// The tick it fires at, set by `arm`.
    deadline: Tick = .fromRaw(0),
    next: ?*Node = null,
    prev: ?*Node = null,
    place: Place = .unlinked,

    pub fn armed(n: *const Node) bool {
        return n.place != .unlinked;
    }
};

/// Where a node is linked: a level and slot, one of the lists beside them, or
/// nowhere.
pub const Place = enum(u16) {
    unlinked = std.math.maxInt(u16),
    overflow = std.math.maxInt(u16) - 1,
    due = std.math.maxInt(u16) - 2,
    firing = std.math.maxInt(u16) - 3,
    _,

    fn at(l: usize, s: usize) Place {
        return @fromBackingInt(@intCast(l * slots_per_level + s));
    }

    fn level(p: Place) usize {
        return @backingInt(p) / slots_per_level;
    }

    fn slot(p: Place) usize {
        return @backingInt(p) % slots_per_level;
    }
};

pub const List = struct {
    head: ?*Node = null,
    tail: ?*Node = null,
    /// The nodes linked.
    len: u32 = 0,

    fn append(l: *List, n: *Node) void {
        n.next = null;
        n.prev = l.tail;
        if (l.tail) |t| t.next = n else l.head = n;
        l.tail = n;
        l.len += 1;
    }

    fn remove(l: *List, n: *Node) void {
        if (n.prev) |p| p.next = n.next else l.head = n.next;
        if (n.next) |x| x.prev = n.prev else l.tail = n.prev;
        n.next = null;
        n.prev = null;
        l.len -= 1;
    }

    fn empty(l: List) bool {
        return l.head == null;
    }
};

/// The current tick: every timer left has a later deadline.
elapsed: u64,
occupied: [levels]u64 = @splat(0),
lists: [levels][slots_per_level]List = @splat(@splat(.{})),
overflow: List = .{},
/// Timers due at or before `elapsed` when armed: they fire at the next
/// `advance`, in arming order, before anything later.
due: List = .{},
/// What the `advance` under way fires next; empty between two.
firing: List = .{},
count: u32 = 0,

pub fn init(now: Tick) Wheel {
    return .{ .elapsed = now.raw() };
}

/// Links `n` to fire at `deadline`. A deadline already passed fires at the
/// next `advance`.
pub fn arm(w: *Wheel, n: *Node, deadline: Tick) void {
    assert(!n.armed(), "!n.armed()");
    n.deadline = deadline;
    w.count += 1;
    w.place(n);
}

/// Unlinks `n` if it is armed; a disarmed node may be armed again at once.
pub fn disarm(w: *Wheel, n: *Node) void {
    switch (n.place) {
        .unlinked => return,
        .overflow => w.overflow.remove(n),
        .due => w.due.remove(n),
        .firing => w.firing.remove(n),
        else => {
            const level = n.place.level();
            const slot = n.place.slot();
            const list = &w.lists[level][slot];
            list.remove(n);
            if (list.empty()) w.occupied[level] &= ~(@as(u64, 1) << @intCast(slot));
        },
    }
    n.place = .unlinked;
    w.count -= 1;
}

/// The earliest tick at which a timer may fire, or null when none is
/// armed. A slot above level 0 reports its start: `advance` there moves
/// its timers down, and the next call reports the exact tick.
pub fn next(w: *const Wheel) ?Tick {
    if (!w.due.empty() or !w.firing.empty()) return .fromRaw(w.elapsed);
    for (0..levels) |level| {
        const slot = w.firstSlot(level) orelse continue;
        if (level == 0) return .fromRaw(w.slotStart(level, slot));
        // Above level 0 the earliest deadline in a small slot is found
        // exactly, so a wait ends once, on time; a crowded slot reports
        // its start, none of its timers read, and is moved down there.
        const list = &w.lists[level][slot];
        if (list.len > exact_scan) return .fromRaw(w.slotStart(level, slot));
        var earliest: u64 = std.math.maxInt(u64);
        var it = list.head;
        while (it) |n| : (it = n.next) earliest = @min(earliest, n.deadline.raw());
        return .fromRaw(earliest);
    }
    if (!w.overflow.empty()) return .fromRaw((w.epoch() + 1) << horizon_bits);
    return null;
}

/// The most timers `next` looks through in a slot above level 0.
const exact_scan = 32;

/// Moves time to `now` and calls `sink.fire(node)` for every timer whose
/// deadline is at or before it, earliest first, unlinked before the call;
/// a fired node may be armed again from the callback, and any other node
/// disarmed there, one due at the same tick included: it does not fire. One
/// armed there for a time already passed fires at the next `advance`, so a
/// callback that arms its own node so each time does not hold this one.
pub fn advance(w: *Wheel, to: Tick, sink: anytype) void {
    const now = to.raw();
    while (w.due.head) |n| {
        w.due.remove(n);
        w.toFire(n);
    }
    w.fireAll(sink);
    if (to.compare(.fromRaw(w.elapsed)) == .lt) return;
    while (true) {
        const level, const slot, const start = w.nextSlot() orelse break;
        if (Tick.fromRaw(start).compare(to) == .gt) break;
        var list = w.lists[level][slot];
        w.lists[level][slot] = .{};
        w.occupied[level] &= ~(@as(u64, 1) << @intCast(slot));
        w.elapsed = @max(w.elapsed, start);
        // A level-0 slot is one tick: everything in it is due now. Above,
        // the slot's timers move down, so that they still fire earliest
        // first however far `now` is. All are placed before any fires, so a
        // callback finds each of them in the list its `place` names.
        while (list.head) |n| {
            list.remove(n);
            w.moveDown(n);
        }
        w.fireAll(sink);
    }
    const crossed = now >> horizon_bits != w.epoch();
    w.elapsed = now;
    if (crossed) {
        w.reinsertOverflow();
        w.fireAll(sink);
    }
}

/// Fires what `firing` holds, which no callback adds to.
fn fireAll(w: *Wheel, sink: anytype) void {
    while (w.firing.head) |n| {
        w.firing.remove(n);
        n.place = .unlinked;
        w.count -= 1;
        sink.fire(n);
    }
}

fn toFire(w: *Wheel, n: *Node) void {
    w.firing.append(n);
    n.place = .firing;
}

/// Places a node of the slot or the overflow list `advance` has reached: due
/// now, it fires in that `advance`.
fn moveDown(w: *Wheel, n: *Node) void {
    if (w.passed(n)) w.toFire(n) else w.place(n);
}

fn passed(w: *const Wheel, n: *const Node) bool {
    return n.deadline.compare(.fromRaw(w.elapsed)) != .gt;
}

fn place(w: *Wheel, n: *Node) void {
    if (w.passed(n)) {
        w.due.append(n);
        n.place = .due;
        return;
    }
    const deadline = n.deadline.raw();
    const masked = (w.elapsed ^ deadline) | slot_mask;
    const significant = 63 - @clz(masked);
    const level = significant / slot_bits;
    if (level >= levels) {
        w.overflow.append(n);
        n.place = .overflow;
        return;
    }
    const slot: usize = @intCast((deadline >> @intCast(level * slot_bits)) & slot_mask);
    w.lists[level][slot].append(n);
    w.occupied[level] |= @as(u64, 1) << @intCast(slot);
    n.place = .at(level, slot);
}

fn firstSlot(w: *const Wheel, level: usize) ?usize {
    const position: u6 = @intCast((w.elapsed >> @intCast(level * slot_bits)) & slot_mask);
    const ahead = w.occupied[level] & (~@as(u64, 0) << position);
    if (ahead == 0) return null;
    return @ctz(ahead);
}

fn nextSlot(w: *const Wheel) ?struct { usize, usize, u64 } {
    for (0..levels) |level| {
        if (w.firstSlot(level)) |slot| return .{ level, slot, w.slotStart(level, slot) };
    }
    return null;
}

fn slotStart(w: *const Wheel, level: usize, slot: usize) u64 {
    const shift: u6 = @intCast(level * slot_bits);
    const block_shift: u7 = @as(u7, shift) + slot_bits;
    const block = if (block_shift >= 64) 0 else (w.elapsed >> @intCast(block_shift)) << @intCast(block_shift);
    return block + (@as(u64, slot) << shift);
}

fn epoch(w: *const Wheel) u64 {
    return w.elapsed >> horizon_bits;
}

/// Places the overflow list again once time has entered a new horizon
/// block: a timer that now fits a level moves there, one already due fires
/// at the caller's `fireAll`.
fn reinsertOverflow(w: *Wheel) void {
    var list = w.overflow;
    w.overflow = .{};
    while (list.head) |n| {
        list.remove(n);
        w.moveDown(n);
    }
}
