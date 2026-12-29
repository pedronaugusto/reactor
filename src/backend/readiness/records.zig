//! A readiness backend's records: one per descriptor it has registered with
//! its kernel poller, holding who waits on it each way, found by descriptor
//! through an open-addressing table (linear probing, deletion by backward
//! shift). All of it is sized at `init`, and written only as far as it is
//! used (`slab.unwritten`); a record is freed when its descriptor closes or,
//! idle, to make room.
const std = @import("std");
const closes = @import("closes.zig");
const slab = @import("../slab.zig");
const aegis = @import("aegis");
const assert = aegis.assert.invariant;
const Allocator = std.mem.Allocator;
const posix = std.posix;

pub const none = std.math.maxInt(u32);

/// The ways a descriptor is waited on. `priority` is the exceptional
/// condition `poll` calls `POLLPRI`.
pub const Direction = enum(u2) { read, write, priority };

/// The directions a descriptor is registered for.
pub const Directions = packed struct(u3) {
    read: bool = false,
    write: bool = false,
    priority: bool = false,

    /// What a call may find ready until one says otherwise.
    pub const both: Directions = .{ .read = true, .write = true };
    pub const all: Directions = .{ .read = true, .write = true, .priority = true };

    pub fn none(d: Directions) bool {
        return @as(u3, @bitCast(d)) == 0;
    }

    pub fn has(d: Directions, other: Directions) bool {
        return @as(u3, @bitCast(d)) & @as(u3, @bitCast(other)) == @as(u3, @bitCast(other));
    }

    pub fn with(d: Directions, other: Directions) Directions {
        return @bitCast(@as(u3, @bitCast(d)) | @as(u3, @bitCast(other)));
    }

    pub fn without(d: Directions, other: Directions) Directions {
        return @bitCast(@as(u3, @bitCast(d)) & ~@as(u3, @bitCast(other)));
    }
};

/// Waiters oldest first, linked through their `prev` and `next`.
pub fn List(comptime Waiter: type) type {
    return struct {
        const Self = @This();

        head: ?*Waiter = null,
        tail: ?*Waiter = null,

        pub fn append(l: *Self, w: *Waiter) void {
            w.prev = l.tail;
            w.next = null;
            if (l.tail) |t| t.next = w else l.head = w;
            l.tail = w;
        }

        pub fn remove(l: *Self, w: *Waiter) void {
            if (w.prev) |p| p.next = w.next else l.head = w.next;
            if (w.next) |n| n.prev = w.prev else l.tail = w.prev;
            w.prev = null;
            w.next = null;
        }

        pub fn pop(l: *Self) ?*Waiter {
            const w = l.head orelse return null;
            l.remove(w);
            return w;
        }

        pub fn isEmpty(l: *const Self) bool {
            return l.head == null;
        }
    };
}

pub fn Records(comptime Waiter: type) type {
    return struct {
        const Self = @This();

        pub const Record = struct {
            fd: posix.fd_t = -1,
            /// Moves each time the record is taken for a descriptor: events
            /// the kernel queued for an earlier one carry the old value.
            generation: u32 = 0,
            /// The descriptor's close epoch when it was registered.
            epoch: closes.Epoch = .fromRaw(0),
            /// The ways the kernel reports it, by a registration an operation
            /// made: one that is not a wait trusts these alone.
            registered: Directions = .{},
            /// The ways a wait alone had it registered. Such a descriptor is
            /// its holder's, who may close it with no word to the loop: the
            /// registration goes with it, and the number to another file.
            waited: Directions = .{},
            /// An operation other than a wait has been made on the
            /// descriptor: from there on it closes through the loop.
            used: bool = false,
            /// The ways the descriptor may be ready: cleared when a call
            /// finds it is not (`EAGAIN`, or a short TCP read or stream
            /// write, which drains it), set by the next readiness event. A
            /// call the way it is not ready waits for the event without
            /// trying.
            ready: Directions = .both,
            /// Bytes the poller last said were there to read (kqueue's
            /// event says), less what reads have taken since; null where
            /// the poller does not say.
            available: ?u64 = null,
            /// Room for a write the poller last counted (kqueue's event
            /// says), less what writes have moved since; null where the
            /// poller does not say.
            room: ?u64 = null,
            /// Whether that count is room a write in blocking mode takes
            /// without waiting (a pipe's or a socket's), once asked.
            room_counted: ?bool = null,
            /// A terminal read event remains ready through the final bytes
            /// and EOF; cleared when the descriptor is replaced.
            read_ended: bool = false,
            /// Whether the descriptor is a TCP socket, once asked.
            tcp: ?bool = null,
            /// The poller has reported a priority condition: urgent data's
            /// mark stops a read short of the bytes behind it, also once the
            /// urgent byte is taken and a later wait for another has cleared
            /// `ready`. Kept until the descriptor is replaced.
            urgent: bool = false,
            /// The backend switched the descriptor to non-blocking mode: a
            /// listening socket, and where a send ignores `MSG_DONTWAIT`
            /// (`socket.send_honors_dontwait`) a socket that is written.
            nonblocking: bool = false,
            /// Events in a row that found nobody waiting: at two the record
            /// lets go of the descriptor, which is waited on elsewhere now.
            idle_events: u8 = 0,
            /// Who waits, by direction.
            waiters: [3]List(Waiter) = .{ .{}, .{}, .{} },
            next_free: u32 = none,
            in_use: bool = false,

            pub fn idle(r: *const Record) bool {
                for (&r.waiters) |*list| if (!list.isEmpty()) return false;
                return true;
            }

            /// The ways the kernel may hold a registration of it.
            pub fn known(r: *const Record) Directions {
                return r.registered.with(r.waited);
            }

            /// The kernel reports it `ways` from now on.
            pub fn report(r: *Record, ways: Directions) void {
                if (!r.used) {
                    r.waited = r.waited.with(ways);
                    return;
                }
                r.registered = r.registered.with(ways);
                r.waited = r.waited.without(ways);
            }

            /// Its first operation other than a wait: what was learned of
            /// the number before may be of a file closed since. Those who
            /// wait on it keep the key they wait under.
            pub fn adopt(r: *Record) void {
                r.used = true;
                if (r.idle()) r.generation +%= 1;
                r.forget();
            }

            /// Nothing is known of the descriptor but its number.
            pub fn forget(r: *Record) void {
                r.ready = .both;
                r.available = null;
                r.room = null;
                r.room_counted = null;
                r.read_ended = false;
                r.tcp = null;
                r.urgent = false;
                r.nonblocking = false;
            }
        };

        records: []Record,
        /// The records ever used, the first of `records`: no other is
        /// written.
        used: u32 = 0,
        /// Index + 1 of the record holding each slot's descriptor; 0: empty.
        slots: []u32,
        /// The slots in use now are the first `mask + 1`, a power of two at
        /// least twice `used` (`widen`).
        mask: usize = first_slots - 1,
        /// The used records that are free, linked through `next_free`.
        free: u32 = none,
        /// Where the search for an idle record to reuse goes on from.
        hand: u32 = 0,

        const first_slots = 32;

        pub fn init(gpa: Allocator, capacity: u32) Allocator.Error!Self {
            const n: usize = @max(capacity, first_slots / 2);
            const records = try slab.unwritten(gpa, Record, n);
            errdefer slab.giveBack(gpa, Record, records);
            const slots = try slab.unwritten(gpa, u32, std.math.ceilPowerOfTwoAssert(usize, 2 * n));
            @memset(slots[0..first_slots], 0);
            return .{ .records = records, .slots = slots };
        }

        pub fn deinit(t: *Self, gpa: Allocator) void {
            slab.giveBack(gpa, u32, t.slots);
            slab.giveBack(gpa, Record, t.records);
            t.* = undefined;
        }

        pub fn at(t: *Self, index: u32) *Record {
            return &t.records[index];
        }

        fn home(t: *const Self, fd: posix.fd_t) usize {
            const h = @as(u64, @as(u32, @bitCast(fd))) *% 0x9E3779B97F4A7C15;
            return @intCast((h >> 32) & t.mask);
        }

        /// The record of `fd`, if there is one.
        pub fn find(t: *const Self, fd: posix.fd_t) ?u32 {
            var i = t.home(fd);
            while (true) : (i = (i + 1) & t.mask) {
                const s = t.slots[i];
                if (s == 0) return null;
                if (t.records[s - 1].fd == fd) return s - 1;
            }
        }

        /// A new record for `fd`, which has none; null when all are taken.
        pub fn insert(t: *Self, fd: posix.fd_t) ?u32 {
            assert(t.find(fd) == null, "t.find(fd) == null");
            const index = if (t.free != none) t.free else fresh: {
                if (t.used == t.records.len) return null;
                t.records[t.used] = .{};
                t.used += 1;
                if (2 * @as(usize, t.used) > t.mask + 1) t.widen();
                break :fresh t.used - 1;
            };
            const r = &t.records[index];
            t.free = r.next_free;
            r.* = .{ .fd = fd, .generation = r.generation +% 1, .in_use = true };
            t.place(index);
            return index;
        }

        fn place(t: *Self, index: u32) void {
            var i = t.home(t.records[index].fd);
            while (t.slots[i] != 0) i = (i + 1) & t.mask;
            t.slots[i] = index + 1;
        }

        /// Twice the slots, every descriptor in its new place.
        fn widen(t: *Self) void {
            t.mask = 2 * t.mask + 1;
            @memset(t.slots[0 .. t.mask + 1], 0);
            for (t.records[0..t.used], 0..) |*r, i| if (r.in_use) t.place(@intCast(i));
        }

        /// Frees record `index`, which has nobody waiting.
        pub fn remove(t: *Self, index: u32) void {
            const r = &t.records[index];
            assert(r.in_use, "r.in_use");
            assert(r.idle(), "r.idle()");
            const mask = t.mask;
            var i = t.home(r.fd);
            while (t.slots[i] != index + 1) i = (i + 1) & mask;
            // Backward shift: pull later entries of the run into the hole.
            var hole = i;
            var j = (i + 1) & mask;
            while (t.slots[j] != 0) : (j = (j + 1) & mask) {
                const want = t.home(t.records[t.slots[j] - 1].fd);
                // It may move unless its home lies cyclically in (hole, j].
                const stays = if (hole <= j) (want > hole and want <= j) else (want > hole or want <= j);
                if (!stays) {
                    t.slots[hole] = t.slots[j];
                    hole = j;
                }
            }
            t.slots[hole] = 0;
            r.* = .{ .generation = r.generation, .next_free = t.free };
            t.free = index;
        }

        /// An idle record in use, searching on from where the last search
        /// stopped; null when none is idle.
        pub fn idleOne(t: *Self) ?u32 {
            for (0..t.used) |_| {
                const i = t.hand;
                t.hand = (t.hand + 1) % t.used;
                const r = &t.records[i];
                if (r.in_use and r.idle()) return i;
            }
            return null;
        }
    };
}
