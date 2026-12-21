//! A listener owns at most eight accepts, pending or completed.
//! Ordinary accepts leave excess connections in the kernel backlog;
//! multishot accept cannot bound the sockets produced before cancellation.
//! Request storage outlives every waiting task and the terminal completion.
const Accept = @This();
const std = @import("std");
const linux = std.os.linux;
const Descriptor = @import("descriptors.zig").Descriptor;
const Cell = @import("descriptors.zig").Cell;
const posix = std.posix;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const op = @import("../op.zig");
const aegis = @import("aegis");

pub const bound = 8;
pub const Slot = struct {
    record: *Record = undefined,
    active: bool = false,
    /// Its `user_data` while armed: the key of its entry in the ring's table.
    key: u64 = 0,
    address: Io.Threaded.PosixAddress = undefined,
    address_len: posix.socklen_t = @sizeOf(Io.Threaded.PosixAddress),
};

pub const Record = struct {
    slots: [bound]Slot = @splat(.{}),
    pending: usize = 0,
    ahead: usize = 1,
    fd: linux.fd_t = -1,
    sockets: [bound]Io.net.Socket = undefined,
    count: usize = 0,
    first: usize = 0,
    armed: bool = false,
    closing: bool = false,
    /// The accepts waiting for a connection. While the listener is open one
    /// of its slots is armed for them.
    head: ?*op.Op = null,
    tail: ?*op.Op = null,
};

records: []Record,
descriptors: []Cell,
ready_head: ?*op.Op = null,
ready_tail: ?*op.Op = null,
enabled: bool,

pub fn init(gpa: Allocator, count: usize, enabled: bool) Allocator.Error!Accept {
    const records = try gpa.alloc(Record, count);
    errdefer gpa.free(records);
    @memset(records, .{});
    const cells = try gpa.alloc(Cell, count);
    for (cells) |*cell| cell.* = .init(.empty);
    return .{ .records = records, .descriptors = cells, .enabled = enabled };
}

pub fn deinit(a: *Accept, gpa: Allocator) void {
    for (a.records) |*r| a.discard(r);
    gpa.free(a.records);
    gpa.free(a.descriptors);
    a.* = undefined;
}

/// Close routing may ask from another processor.
pub fn contains(a: *const Accept, fd: linux.fd_t) bool {
    const first = @as(u32, @bitCast(fd)) % a.records.len;
    for (0..@min(8, a.records.len)) |offset| {
        const found = a.descriptors[(first + offset) % a.records.len].load(.acquire);
        if (found == .empty) return false;
        if (found == Descriptor.of(fd)) return true;
    }
    return false;
}

/// Reserves ownership without touching the ring owner's record. The runtime
/// serializes first claims across rings; the record is initialized at submit.
pub fn reserve(a: *Accept, fd: linux.fd_t) bool {
    if (!a.enabled) return false;
    const first = @as(u32, @bitCast(fd)) % a.records.len;
    for (0..@min(8, a.records.len)) |offset| {
        const descriptor = &a.descriptors[(first + offset) % a.records.len];
        const found = descriptor.load(.acquire);
        if (found == Descriptor.of(fd)) return true;
        if (found.named()) continue;
        if (descriptor.cmpxchgStrong(found, .of(fd), .acq_rel, .acquire) == null) return true;
    }
    return false;
}

fn index(a: *Accept, r: *Record) usize {
    return (@intFromPtr(r) - @intFromPtr(a.records.ptr)) / @sizeOf(Record); // safe: r is an entry in this table
}

pub fn reset(a: *Accept, r: *Record) void {
    a.descriptors[a.index(r)].store(.tombstone, .release);
    r.* = .{};
}

fn discard(_: *Accept, r: *Record) void {
    while (r.count > 0) {
        _ = linux.close(r.sockets[r.first].handle);
        r.first = (r.first + 1) % bound;
        r.count -= 1;
        if (r.count == 0) r.ahead = 1;
    }
}

fn find(a: *Accept, fd: linux.fd_t) ?*Record {
    const first = @as(u32, @bitCast(fd)) % a.records.len;
    for (0..@min(8, a.records.len)) |offset| {
        const i = (first + offset) % a.records.len;
        const found = a.descriptors[i].load(.monotonic);
        if (found == .empty) return null;
        if (found != Descriptor.of(fd)) continue;
        const r = &a.records[i];
        if (r.fd == fd and !r.closing) return r;
    }
    return null;
}

fn acquire(a: *Accept, fd: linux.fd_t) ?*Record {
    const first = @as(u32, @bitCast(fd)) % a.records.len;
    // Honor a runtime reservation before looking for another free slot.
    for (0..2) |pass| for (0..@min(8, a.records.len)) |offset| {
        const i = (first + offset) % a.records.len;
        const r = &a.records[i];
        if (r.fd != -1) continue;
        const descriptor = &a.descriptors[i];
        const reserved = descriptor.load(.acquire);
        if (pass == 0) {
            if (reserved != Descriptor.of(fd)) continue;
        } else {
            if (reserved.named()) continue;
            if (descriptor.cmpxchgStrong(reserved, .of(fd), .acq_rel, .acquire) != null) continue;
        }
        r.* = .{ .fd = fd };
        return r;
    };
    return null;
}

/// Whether `o` is a listener's: answered from what it accepted ahead, or
/// waiting on one of its armed slots. False, and nothing kept of `o`, where
/// it can be neither.
pub fn submit(a: *Accept, u: anytype, o: *op.Op) bool {
    const fd = o.kind.accept;
    if (!a.enabled and a.find(fd) == null) return false;
    const r = a.find(fd) orelse (a.acquire(fd) orelse return false);
    if (!a.enabled and !r.armed and r.count == 0) {
        a.reset(r);
        return false;
    }
    if (r.count > 0) {
        const socket = r.sockets[r.first];
        r.first = (r.first + 1) % bound;
        r.count -= 1;
        o.result = .{ .accept = socket };
        a.ready(o);
    } else {
        o.state.next = null;
        if (r.tail) |tail| tail.state.next = o else r.head = o;
        r.tail = o;
    }
    if (a.enabled) a.arm(u, r);
    if (r.head != null and !r.armed) {
        // No room in the ring's table for one slot: nothing would wake `o`,
        // the only waiter.
        aegis.assert.invariant(pop(r) == o and r.head == null, "pop(r) == o and r.head == null");
        a.reset(r);
        return false;
    }
    return true;
}

fn arm(_: *Accept, u: anytype, r: *Record) void {
    aegis.assert.invariant(!r.closing, "!r.closing");
    for (&r.slots) |*slot| {
        if (r.count + r.pending >= r.ahead) break;
        if (slot.active) continue;
        // No room in the ring's table: fewer accepts are armed ahead.
        const key = u.register(.listener, .{ .listener = slot }) orelse break;
        slot.* = .{ .record = r, .active = true, .key = key };
        // Counted before its entry is taken: a full queue may hand this
        // listener's completions back there, and they arm by the count.
        r.pending += 1;
        const sqe = u.entry();
        sqe.prep_accept(r.fd, &slot.address.any, &slot.address_len, linux.SOCK.CLOEXEC);
        sqe.user_data = key;
    }
    r.armed = r.pending != 0;
}

fn ready(a: *Accept, o: *op.Op) void {
    o.state.next = null;
    if (a.ready_tail) |tail| tail.state.next = o else a.ready_head = o;
    a.ready_tail = o;
}

fn pop(r: *Record) ?*op.Op {
    const o = r.head orelse return null;
    r.head = o.state.next;
    if (r.head == null) r.tail = null;
    o.state.next = null;
    return o;
}

/// Takes every waiter off `r`, `err` its result: the oldest, the rest linked
/// behind it.
fn fail(r: *Record, err: Io.net.Server.AcceptError) ?*op.Op {
    const oldest = r.head;
    r.head = null;
    r.tail = null;
    var it = oldest;
    while (it) |o| : (it = o.state.next) o.result = .{ .accept = err };
    return oldest;
}

pub fn deliver(a: *Accept, sink: anytype) bool {
    const any = a.ready_head != null;
    while (a.ready_head) |o| {
        a.ready_head = o.state.next;
        if (a.ready_head == null) a.ready_tail = null;
        o.state.next = null;
        sink.complete(o);
    }
    return any;
}

pub fn cancel(a: *Accept, o: *op.Op) bool {
    const r = a.find(o.kind.accept) orelse return false;
    var previous: ?*op.Op = null;
    var it = r.head;
    while (it) |current| {
        if (current == o) {
            if (previous) |p| p.state.next = o.state.next else r.head = o.state.next;
            if (r.tail == o) r.tail = previous;
            o.result = .{ .accept = error.Canceled };
            a.ready(o);
            return true;
        }
        previous = current;
        it = current.state.next;
    }
    return false;
}

pub fn close(a: *Accept, u: anytype, fd: linux.fd_t) void {
    const r = a.find(fd) orelse {
        // A canceled caller can close before its owner receives the first accept.
        const first = @as(u32, @bitCast(fd)) % a.records.len;
        for (0..@min(8, a.records.len)) |offset| {
            const i = (first + offset) % a.records.len;
            if (a.records[i].fd == -1) _ = a.descriptors[i].cmpxchgStrong(.of(fd), .tombstone, .acq_rel, .acquire);
        }
        return;
    };
    r.closing = true;
    a.discard(r);
    if (r.armed) return stop(u, r);
    aegis.assert.invariant(r.head == null, "r.head == null");
    a.reset(r);
}

/// Asks the kernel to end every armed accept of `r`, whose completions end
/// its waiters.
fn stop(u: anytype, r: *Record) void {
    for (&r.slots) |*slot| {
        if (!slot.active) continue;
        const sqe = u.entry();
        sqe.prep_cancel(slot.key, 0);
        sqe.user_data = @TypeOf(u.*).Key.ignored;
    }
}

/// A slot is retained until its sole completion, including after close. A
/// failed accept ends the accepts waiting now and leaves the listener as it
/// was: the next one is armed afresh, so it tries at once what the failure
/// left in the backlog, which wakes none of the accepts armed before.
pub fn complete(a: *Accept, u: anytype, slot: *Slot, cqe: linux.io_uring_cqe, sink: anytype) void {
    const r = slot.record;
    aegis.assert.invariant(slot.active, "slot.active");
    slot.active = false;
    r.pending -= 1;
    r.armed = r.pending != 0;
    // Delivered once the record is settled: a callback may accept again, or
    // close the listener.
    var done: ?*op.Op = null;
    if (r.closing) {
        if (cqe.res >= 0) _ = linux.close(cqe.res);
        done = fail(r, error.SocketNotListening);
    } else if (cqe.res >= 0) {
        if (pop(r)) |o| {
            o.result = .{ .accept = peer(slot, cqe.res) };
            done = o;
        } else {
            aegis.assert.invariant(r.count < bound, "r.count < bound");
            r.sockets[(r.first + r.count) % bound] = peer(slot, cqe.res);
            r.count += 1;
            // Grow only when a connection arrives before its consumer.
            // A listener keeping up pays for one request at a time.
            r.ahead = @min(bound, r.ahead * 2);
        }
    } else if (cqe.err() != .CANCELED) {
        done = fail(r, failure(cqe.err()));
    }
    if (r.closing) {
        if (r.pending == 0) a.reset(r);
    } else if (cqe.res >= 0 or r.head != null) {
        a.arm(u, r);
    }
    while (done) |o| {
        done = o.state.next;
        o.state.next = null;
        sink.complete(o);
    }
}

/// Shutdown has no live task operations; release late accepted descriptors.
pub fn drain(a: *Accept, slot: *Slot, result: i32) void {
    const r = slot.record;
    aegis.assert.invariant(slot.active, "slot.active");
    aegis.assert.invariant(r.closing, "r.closing");
    aegis.assert.invariant(r.head == null, "r.head == null");
    if (result >= 0) _ = linux.close(result);
    slot.active = false;
    r.pending -= 1;
    r.armed = r.pending != 0;
    if (!r.armed) a.reset(r);
}

fn peer(slot: *const Slot, fd: linux.fd_t) Io.net.Socket {
    return .{ .handle = fd, .address = Io.Threaded.addressFromPosix(&slot.address) };
}

fn failure(e: linux.E) Io.net.Server.AcceptError {
    return switch (e) {
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NOBUFS, .NOMEM => error.SystemResources,
        .CONNABORTED => error.ConnectionAborted,
        .CANCELED, .BADF, .INVAL => error.SocketNotListening,
        .PROTO => error.ProtocolFailure,
        .PERM => error.BlockedByFirewall,
        else => error.Unexpected,
    };
}
