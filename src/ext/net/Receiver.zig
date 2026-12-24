//! Receives into buffers from a pool shared by every `Receiver` made with
//! it, so a connection that is idle holds no buffer: a receiver waits for
//! its socket to be readable, then takes a buffer and reads what is there.
//! A buffer is lent to the caller until `release` or the next `next`.
//! Between calls it holds at most that buffer, and nothing of the kernel's
//! or the pool's points at it, so it may be moved.
const Receiver = @This();

const builtin = @import("builtin");
const std = @import("std");
const FreeList = @import("../../sync/FreeList.zig");
const Link = FreeList.Link;
const aegis = @import("aegis");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const door = @import("system.zig");
const Scheduler = @import("../../Scheduler.zig");
const Receive = @import("../../backend/uring/Receive.zig");
const Registrations = @import("receiver/Registrations.zig");
const Groups = @import("receiver/Groups.zig");
const native = @import("../native.zig");
const timed = @import("../../ops/timeout.zig");
const perform = @import("../../ops/perform.zig");
const io_ops = @import("../../runtime/io_ops.zig");
const Loop = @import("../../Loop.zig");

pool: *Pool,
socket: Io.net.Socket.Handle,
/// The buffer the last `next` lent; not to be touched.
lent: ?u32 = null,
/// The last `next` filled its buffer: the socket most likely has more.
filled: bool = false,
/// The share of the pool `lent` goes back to, where a runtime's rings
/// provide the buffers.
native_state: if (builtin.target.os.tag == .linux) ?Native else void = if (builtin.target.os.tag == .linux) null else {},

/// Where a buffer a runtime's ring provided goes back to.
const Native = struct { group: *Groups.Group };

/// Buffers of one length, all allocated at `init`, taken and given back
/// from any thread without a lock.
/// Receivers using a pool.
const Receivers = aegis.units.Count(Receiver, u32);

pub const Pool = struct {
    memory: []u8,
    buffer_len: u32,
    /// Each buffer's next on the free list (`free`): a cell, as a buffer's
    /// link is read by a taker racing the giver.
    links: []aegis.Atomic(Link),
    /// The free buffers, linked through `links`.
    free: FreeList = .{},
    groups: if (builtin.target.os.tag == .linux) ?Groups else void = if (builtin.target.os.tag == .linux) null else {},
    fixed: if (builtin.target.os.tag == .linux) ?Registrations else void = if (builtin.target.os.tag == .linux) null else {},
    receivers: aegis.Atomic(Receivers) = .init(.fromRaw(0)),

    pub const Options = struct {
        buffer_len: aegis.units.Bytes(u32) = .fromRaw(4096),
        buffers: u32 = 4096,
        /// Pin the pool on every ring for positional READ_FIXED/WRITE_FIXED.
        /// Unsupported is reported; every operation using the pool must end before deinit.
        registered: bool = false,
    };
    pub const InitError = Groups.Error || Registrations.Error;

    pub fn init(gpa: Allocator, io: Io, options: Options) InitError!Pool {
        aegis.assert.invariant(!options.buffer_len.eql(.fromRaw(0)), "!options.buffer_len.eql(.fromRaw(0))");
        aegis.assert.invariant(options.buffers > 0, "options.buffers > 0");
        // Sizes come from the caller: a pool too large to count is too large to allocate.
        const length = options.buffer_len.convert(usize);
        const size = length.mul(options.buffers) catch return error.OutOfMemory;
        const memory = try gpa.alloc(u8, size.raw());
        errdefer gpa.free(memory);
        const links = try gpa.alloc(aegis.Atomic(Link), options.buffers);
        errdefer gpa.free(links);
        var p: Pool = .{ .memory = memory, .buffer_len = options.buffer_len.raw(), .links = links };
        if (options.registered) {
            if (builtin.target.os.tag != .linux) return error.Unsupported;
            p.fixed = try Registrations.init(gpa, io, memory);
        }
        errdefer if (builtin.target.os.tag == .linux) if (p.fixed) |*fixed| fixed.deinit(gpa, io);
        if (builtin.target.os.tag == .linux) p.groups = try Groups.init(gpa, io, memory, options.buffer_len, options.buffers);
        var i = options.buffers;
        while (i > 0) {
            i -= 1;
            p.give(i);
        }
        return p;
    }

    /// Every buffer given back; before the owning runtime stops.
    pub fn deinit(p: *Pool, gpa: Allocator, io: Io) void {
        aegis.assert.invariant(p.receivers.load(.acquire).eql(.fromRaw(0)), "p.receivers.load(.acquire).eql(.fromRaw(0))");
        if (builtin.target.os.tag == .linux) {
            if (p.groups) |*groups| groups.deinit(gpa, io);
            if (p.fixed) |*fixed| fixed.deinit(gpa, io);
        }
        gpa.free(p.memory);
        gpa.free(p.links);
        p.* = undefined;
    }

    fn buffer(p: *Pool, index: u32) []u8 {
        const start = @as(usize, index) * p.buffer_len;
        return p.memory[start..][0..p.buffer_len];
    }

    fn take(p: *Pool) ?u32 {
        if (builtin.target.os.tag == .linux) if (p.groups != null) return null;
        return p.free.pop(p.links);
    }

    fn give(p: *Pool, index: u32) void {
        p.free.push(p.links, index);
    }
};

/// A receiver of the bytes of `socket`, a connected stream socket: a receive
/// of none is the end of its stream, so a datagram socket, whose datagrams may
/// be empty, is not for it. `socket` is the runtime's until it is closed
/// through the `Io` (or announced with `Loop.closing`); closed any
/// other way, a plain `close`, and its number taken by another, a receive on
/// the new descriptor waits forever.
pub fn init(io: Io, pool: *Pool, socket: Io.net.Socket.Handle) Receiver {
    _ = io;
    _ = pool.receivers.fetchAddWrapping(.fromRaw(1), .monotonic);
    return .{ .pool = pool, .socket = socket };
}

/// Gives back a buffer still lent.
pub fn deinit(r: *Receiver, io: Io) void {
    _ = io;
    r.giveBack();
    _ = r.pool.receivers.fetchSubWrapping(.fromRaw(1), .release);
    r.* = undefined;
}

pub const NextError = Io.Operation.NetRead.Error || error{ Timeout, EndOfStream } || Io.Cancelable;

/// The next bytes the socket has, in a buffer from the pool, waiting
/// until `timeout` for them. `SystemResources` when every buffer is lent (on
/// io_uring, every buffer of the share the task's ring has of the pool, or a
/// worker's where the caller is a thread outside the runtime, or its loop has
/// no room for another operation). On io_uring the rings fill the buffers, so
/// a task of another runtime, which waits on none of them, gets `Unexpected`.
/// The bytes are borrowed until `release` or the next `next`.
pub fn next(r: *Receiver, io: Io, timeout: Io.Timeout) NextError![]const u8 {
    // A canceled task gets Canceled whether or not bytes are waiting, as std's operations
    // do (Threaded's `Syscall.start`): a loop on a socket that keeps sending is still canceled.
    try io.checkCancel();
    r.giveBack();
    if (builtin.target.os.tag == .linux) if (r.pool.groups) |*groups| return r.provided(io, groups, timeout);
    const deadline = aegis.units.clampTimeout(timeout).toDeadline(io);
    // Under a hooked `Io` (`reactor.testing`) its sockets are not the
    // system's: the `Io` reads, and waits, itself.
    const sys = door.of(io) orelse return r.through(io, deadline);
    // After a full buffer the socket is read before it is waited on, as more
    // is most likely queued; after any other, waited on first, so an idle
    // socket holds no buffer and a reply not sent yet costs no call. A read
    // on Windows waits with its buffer, so there it is waited on first always.
    var likely = r.filled and builtin.target.os.tag != .windows;
    r.filled = false;
    while (true) : (likely = false) {
        if (!likely) sys.call(.wait, .{ io, door.Waitable{ .readable = r.socket }, deadline }) catch |err| return switch (err) {
            error.Timeout => error.Timeout,
            error.Canceled => error.Canceled,
            error.Unsupported, error.Unexpected => error.Unexpected,
        };
        const index = r.pool.take() orelse if (likely) continue else return error.SystemResources;
        const n = (read(sys, io, r.socket, r.pool.buffer(index), deadline) catch |err| {
            r.pool.give(index);
            return err;
        }) orelse {
            // Empty after all, or someone else read it first: wait.
            r.pool.give(index);
            continue;
        };
        if (n == 0) {
            r.pool.give(index);
            return error.EndOfStream;
        }
        r.lent = index;
        r.filled = n == r.pool.buffer_len;
        return r.pool.buffer(index)[0..n];
    }
}

/// The next bytes in a buffer a ring provides, picked by the kernel once they
/// are there: the task's own ring, or for a thread outside the runtime a
/// worker's, as its other operations are. The request is this frame's: the kernel has
/// answered it, and any buffer it picked is lent or given back, before this
/// returns, whatever ended the wait.
fn provided(r: *Receiver, io: Io, groups: *Groups, timeout: Io.Timeout) NextError![]const u8 {
    const core = native.runtimeOf(io) orelse return error.Unexpected;
    const entered = native.enter();
    defer native.leave(entered);
    const held = Scheduler.processor();
    if (held != null and !native.taskRuntime(core)) return error.Unexpected;
    const p = held orelse io_ops.elsewhere(core);
    const group = &groups.items[p.index];
    var request: Receive = .init(r.socket, group.id, r.pool.buffer_len);
    var o: Loop.Op = .{ .backend = .{ .kind = .{ .raw = .{ .uring = &request.raw } } } };
    const at = perform.deadline(p, timeout);
    const ended: perform.Error!void = if (held != null) perform.run(&o, .{ .deadline = at }) else perform.runElsewhere(p, &o, at);
    const answer = &o.backend.state.uring;
    // A request the ring had no room for has no answer, and picked nothing.
    const picked: ?u32 = if (answer.primary_done) Receive.picked(answer.primary) else null;
    errdefer if (picked) |unused| group.give(r.pool.memory, r.pool.buffer_len, unused);
    try ended;
    const n = try Receive.came(answer.primary);
    if (n == 0) return error.EndOfStream;
    const local = picked orelse aegis.assert.never("bytes that came are in a buffer the kernel picked");
    aegis.assert.invariant(local < group.count, "local < group.count");
    const index = group.first + local;
    r.lent = index;
    r.native_state = .{ .group = group };
    return r.pool.buffer(index)[0..n];
}

/// The next bytes as the `Io` reads them, until `deadline`: a hooked
/// `Io`'s, which the system has no part in.
fn through(r: *Receiver, io: Io, deadline: Io.Timeout) NextError![]const u8 {
    const index = r.pool.take() orelse return error.SystemResources;
    const n = readThrough(io, r.socket, r.pool.buffer(index), deadline) catch |err| {
        r.pool.give(index);
        return err;
    };
    if (n == 0) {
        r.pool.give(index);
        return error.EndOfStream;
    }
    r.lent = index;
    return r.pool.buffer(index)[0..n];
}

/// Gives back the buffer `bytes` came in.
pub fn release(r: *Receiver, bytes: []const u8) void {
    const index = r.lent orelse return;
    const start = @intFromPtr(r.pool.buffer(index).ptr); // safe: an address compared, never dereferenced
    aegis.assert.invariant(@intFromPtr(bytes.ptr) >= start, "@intFromPtr(bytes.ptr) >= start"); // safe: an address compared, never dereferenced
    aegis.assert.invariant(@intFromPtr(bytes.ptr) < start + r.pool.buffer_len, "@intFromPtr(bytes.ptr) < start + r.pool.buffer_len"); // safe: an address compared, never dereferenced
    r.giveBack();
}

fn giveBack(r: *Receiver) void {
    const index = r.lent orelse return;
    r.lent = null;
    if (builtin.target.os.tag == .linux) if (r.native_state) |state| {
        r.native_state = null;
        return state.group.give(r.pool.memory, r.pool.buffer_len, index - state.group.first);
    };
    r.pool.give(index);
}

/// What the socket has now; null when nothing.
fn read(sys: door.System, io: Io, socket: Io.net.Socket.Handle, buffer: []u8, deadline: Io.Timeout) NextError!?usize {
    if (builtin.target.os.tag != .windows) return sys.call(.receive_now, .{ socket, buffer });
    return try readThrough(io, socket, buffer, deadline);
}

/// A read through the `Io`, waiting until `deadline`: 0 is the end.
fn readThrough(io: Io, socket: Io.net.Socket.Handle, buffer: []u8, deadline: Io.Timeout) NextError!usize {
    var data: [1][]u8 = .{buffer};
    const result = timed.operate(io, .{ .net_read = .{ .socket_handle = socket, .data = &data } }, deadline) catch |err| return switch (err) {
        error.ConcurrencyUnavailable => error.SystemResources,
        else => |e| e,
    };
    const r = try result.net_read;
    return r.data_len;
}
