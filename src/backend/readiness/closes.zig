//! Which descriptors have been closed since a loop registered them. A
//! readiness backend keeps a descriptor registered with its kernel poller
//! from its first wait until it is closed, across waits; the kernel drops a
//! registration when the descriptor closes, and the number may then come
//! back for another file. A close made through any loop (or announced with
//! `Loop.closing`) moves its descriptor's epoch, and a loop that finds a
//! record's epoch behind ends what waited on the closed descriptor and
//! registers the new one afresh.
//!
//! Descriptors are the process's, so this table is too: a close through one
//! loop is seen by every loop. Each number has an epoch of its own, so a
//! close says nothing of any other descriptor. The numbers the system hands
//! out first are in the program's own memory; those past `chunk_len` get
//! theirs a chunk at a time, from the system, when a loop first registers
//! one of them (`reserve`), and keep it for the process's life.
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;

/// How many times a descriptor's number has closed: compared, never counted
/// on, so it wraps.
pub const Epoch = aegis.units.Count(struct {}, u32);

const Cell = aegis.Atomic(Epoch);

/// The numbers one chunk of the table holds.
pub const chunk_len = 1 << 16;
const Chunk = [chunk_len]Cell;

var first: Chunk = @splat(.init(.fromRaw(0)));
/// The chunks after the first, up to the highest number a descriptor has.
var rest: [(1 << 31) / chunk_len - 1]aegis.Atomic(?*Chunk) = @splat(.init(null));

/// `fd`'s number; null for what is none: a handle that is no number
/// (Windows', which no readiness backend registers), or one below zero.
fn numberOf(fd: Io.File.Handle) ?u32 {
    if (comptime @typeInfo(Io.File.Handle) != .int) return null;
    return if (fd < 0) null else @intCast(fd);
}

/// The epoch of `fd`'s number; null while its chunk is not there, so no
/// loop has registered it.
fn cellOf(fd: Io.File.Handle) ?*Cell {
    const number = numberOf(fd) orelse return null;
    const index = number / chunk_len;
    const chunk = if (index == 0) &first else rest[index - 1].load(.acquire) orelse return null;
    return &chunk[number % chunk_len];
}

/// Before a loop registers `fd`: its number has an epoch from here on.
pub fn reserve(fd: Io.File.Handle) error{SystemResources}!void {
    const index = (numberOf(fd) orelse return) / chunk_len;
    if (index == 0 or rest[index - 1].load(.acquire) != null) return;
    const chunk = std.heap.page_allocator.create(Chunk) catch return error.SystemResources;
    @memset(chunk, .init(.fromRaw(0)));
    // Another loop may have made it meanwhile: that one stands.
    if (rest[index - 1].cmpxchgStrong(null, chunk, .acq_rel, .acquire) != null) std.heap.page_allocator.destroy(chunk);
}

/// Before `fd` is closed: every loop's record of it becomes stale. A number
/// no loop has registered has none.
pub fn bump(fd: Io.File.Handle) void {
    const cell = cellOf(fd) orelse return;
    _ = cell.fetchAddWrapping(.fromRaw(1), .release);
}

/// The epoch a registration of `fd` made now belongs to.
pub fn epoch(fd: Io.File.Handle) Epoch {
    const cell = cellOf(fd) orelse return .fromRaw(0);
    return cell.load(.acquire);
}
