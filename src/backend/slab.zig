//! What a backend hands its kernel to name an operation: a slot in a table
//! the backend owns, and the slot's generation, never an address. A
//! completion is looked up by its key; one whose slot has been freed since,
//! or that names a slot the backend never filled, is refused rather than
//! followed, so a stale or forged completion cannot reach memory.
//!
//! Generations start at one and pass over zero as they wrap, so a key of
//! all zeros names no slot: a word that carries no key is told apart.
//!
//! The table is sized at `init` and never grows: a backend's operations in
//! flight are bounded already, and a full table is that bound reached. Its
//! memory is written a slot at a time as slots are first used (`unwritten`),
//! so a bound far above what is ever in flight costs address space alone.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// `n` of `T` for a table that takes them from the front as it needs them:
/// memory nothing has written, which the system backs with pages only as it
/// is. `gpa.alloc` writes all of it in a safe build, to mark it undefined,
/// and `gpa.free` again. Given back with `giveBack`.
pub fn unwritten(gpa: Allocator, comptime T: type, n: usize) Allocator.Error![]T {
    if (n == 0) return &.{};
    const len = std.math.mul(usize, @sizeOf(T), n) catch return error.OutOfMemory;
    const bytes = gpa.rawAlloc(len, .of(T), @returnAddress()) orelse return error.OutOfMemory;
    const first: [*]T = @ptrCast(@alignCast(bytes)); // safe: allocated with the alignment of `T`
    return first[0..n];
}

/// Frees what `unwritten` allocated.
pub fn giveBack(gpa: Allocator, comptime T: type, table: []T) void {
    if (table.len == 0) return;
    gpa.rawFree(@ptrCast(table), .of(T), @returnAddress());
}

/// The slots of a table of `T`, each found by a `Key`.
pub fn Slab(comptime T: type, comptime Generation: type) type {
    return struct {
        const Self = @This();

        slots: []Slot,
        /// The slots ever used, the first of `slots`: no other is written.
        used: u32 = 0,
        /// The used slots that are free, linked through `next_free`.
        free: ?u32 = null,
        /// Completions refused: their slot was free, or held a later
        /// generation.
        stale: u64 = 0,

        pub const Key = struct {
            index: u32,
            generation: Generation,
        };

        pub const Slot = struct {
            generation: Generation = 1,
            value: ?T = null,
            next_free: ?u32 = null,
        };

        pub fn init(gpa: Allocator, capacity: u32) Allocator.Error!Self {
            return .{ .slots = try unwritten(gpa, Slot, capacity) };
        }

        pub fn deinit(s: *Self, gpa: Allocator) void {
            giveBack(gpa, Slot, s.slots);
        }

        /// `value` in a free slot, and the key that finds it; null when
        /// every slot is taken.
        pub fn put(s: *Self, value: T) ?Key {
            const index = s.free orelse fresh: {
                if (s.used == s.slots.len) return null;
                s.slots[s.used] = .{};
                s.used += 1;
                break :fresh s.used - 1;
            };
            const slot = &s.slots[index];
            s.free = slot.next_free;
            slot.* = .{ .generation = slot.generation, .value = value };
            return .{ .index = index, .generation = slot.generation };
        }

        /// What `key` names, while its slot holds it; null, counted as
        /// stale, for a key whose slot was freed since or never filled.
        pub fn get(s: *Self, key: Key) ?T {
            if (key.index >= s.used) return s.refuse();
            const slot = &s.slots[key.index];
            if (slot.generation != key.generation) return s.refuse();
            return slot.value orelse s.refuse();
        }

        /// Where the table keeps what `key` names, to be changed there; null
        /// when it names nothing now.
        pub fn at(s: *Self, key: Key) ?*T {
            _ = s.get(key) orelse return null;
            return &s.slots[key.index].value.?;
        }

        /// The slot `key` names freed: its generation moves on, so a later
        /// completion carrying the key is refused. False, counted as stale,
        /// when the key no longer names it.
        pub fn remove(s: *Self, key: Key) bool {
            _ = s.get(key) orelse return false;
            const slot = &s.slots[key.index];
            const next = slot.generation +% 1;
            slot.* = .{ .generation = if (next == 0) 1 else next, .next_free = s.free };
            s.free = key.index;
            return true;
        }

        /// The key of the first value `matches` takes, or null: a search
        /// of every slot used, for what is looked up rarely.
        pub fn find(s: *const Self, context: anytype, comptime matches: fn (@TypeOf(context), T) bool) ?Key {
            for (s.slots[0..s.used], 0..) |slot, i| {
                const value = slot.value orelse continue;
                if (matches(context, value)) return .{ .index = @intCast(i), .generation = slot.generation };
            }
            return null;
        }

        /// Slots taken.
        pub fn count(s: *const Self) u32 {
            var n: u32 = 0;
            for (s.slots[0..s.used]) |slot| {
                if (slot.value != null) n += 1;
            }
            return n;
        }

        fn refuse(s: *Self) ?T {
            s.stale += 1;
            return null;
        }
    };
}

const testing = std.testing;

test "a key finds its value until its slot is freed, and never after, though the slot is filled again" {
    var s: Slab(u32, u8) = try .init(testing.allocator, 2);
    defer s.deinit(testing.allocator);
    const a = s.put(10).?;
    const b = s.put(20).?;
    try testing.expect(s.put(30) == null);
    try testing.expectEqual(@as(?u32, 10), s.get(a));
    try testing.expect(s.remove(a));
    const c = s.put(30).?;
    try testing.expectEqual(a.index, c.index);
    try testing.expectEqual(@as(?u32, 30), s.get(c));
    // The old key names the reused slot by its old generation: refused.
    try testing.expect(s.get(a) == null);
    try testing.expect(!s.remove(a));
    try testing.expectEqual(@as(?u32, 20), s.get(b));
    try testing.expectEqual(@as(u64, 2), s.stale);
}

test "a key no slot has, or a slot never filled, is refused and counted" {
    var s: Slab(u32, u16) = try .init(testing.allocator, 4);
    defer s.deinit(testing.allocator);
    try testing.expect(s.get(.{ .index = 9, .generation = 1 }) == null);
    try testing.expect(s.get(.{ .index = 3, .generation = 1 }) == null);
    // A key of zeros names no slot, whatever the table holds.
    _ = s.put(5).?;
    try testing.expect(s.get(.{ .index = 0, .generation = 0 }) == null);
    try testing.expectEqual(@as(u64, 3), s.stale);
    try testing.expectEqual(@as(u32, 1), s.count());
}

test "slots are used from the front, a freed one before a fresh one" {
    var s: Slab(u32, u16) = try .init(testing.allocator, 1 << 20);
    defer s.deinit(testing.allocator);
    const a = s.put(1).?;
    _ = s.put(2).?;
    try testing.expect(s.remove(a));
    _ = s.put(3).?;
    try testing.expectEqual(@as(u32, 2), s.used);
    try testing.expectEqual(@as(u32, 2), s.count());
    const found = s.find(@as(u32, 2), struct {
        fn is(wanted: u32, value: u32) bool {
            return value == wanted;
        }
    }.is).?;
    try testing.expectEqual(@as(?u32, 2), s.get(found));
}
