//! Receives into buffers from a pool shared by every `Receiver` made with
//! it, so a connection that is idle holds no buffer: a receiver waits for
//! its socket to be readable, then takes a buffer and reads what is there.
//! A buffer is lent to the caller until `release` or the next `next`.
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

pool: *Pool,
socket: Io.net.Socket.Handle,
/// The buffer the last `next` lent; not to be touched.
lent: ?u32 = null,
native_state: if (builtin.target.os.tag == .linux) ?Native else void = if (builtin.target.os.tag == .linux) null else {},

/// Buffers of one length, all allocated at `init`, taken and given back
/// from any thread without a lock.
/// Receivers using a pool.
const Receivers = aegis.units.Count(Receiver, u32);

pub const Pool = struct {
    memory: []u8,
    buffer_len: u32,
    /// Each buffer's next, on the free list (`free`) or a receiver's
    /// delivered chain: a cell, as a buffer's link is read by a taker
    /// racing the giver.
    links: []aegis.Atomic(Link),
    /// The free buffers, linked through `links`.
    free: FreeList = .{},
    lengths: []u32,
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
        const lengths = try gpa.alloc(u32, options.buffers);
        errdefer gpa.free(lengths);
        var p: Pool = .{ .memory = memory, .buffer_len = options.buffer_len.raw(), .links = links, .lengths = lengths };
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
        gpa.free(p.lengths);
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

/// A receiver of `socket`'s datagrams. `socket` is the runtime's until it is
/// closed through the `Io` (or announced with `Loop.closing`); closed any
/// other way, a plain `close`, and its number taken by another, a receive on
/// the new descriptor waits forever.
pub fn init(io: Io, pool: *Pool, socket: Io.net.Socket.Handle) Receiver {
    _ = io;
    _ = pool.receivers.fetchAddWrapping(.fromRaw(1), .monotonic);
    return .{ .pool = pool, .socket = socket };
}

/// Gives back a buffer still lent.
pub fn deinit(r: *Receiver, io: Io) void {
    r.giveBack();
    if (builtin.target.os.tag == .linux) if (r.native_state) |*state| state.close(io);
    _ = r.pool.receivers.fetchSubWrapping(.fromRaw(1), .release);
    r.* = undefined;
}

pub const NextError = Io.Operation.NetRead.Error || error{ Timeout, EndOfStream } || Io.Cancelable;

/// The next bytes the socket has, in a buffer from the pool, waiting
/// until `timeout` for them. `SystemResources` when every buffer is lent.
/// The bytes are borrowed until `release` or the next `next`.
pub fn next(r: *Receiver, io: Io, timeout: Io.Timeout) NextError![]const u8 {
    // A canceled task gets Canceled whether or not bytes are waiting, as std's operations
    // do (Threaded's `Syscall.start`): a loop on a socket that keeps sending is still canceled.
    try io.checkCancel();
    r.giveBack();
    if (builtin.target.os.tag == .linux) if (r.pool.groups) |*groups| {
        const core = native.runtimeOf(io) orelse return error.Unexpected;
        if (!native.taskRuntime(core)) return error.Unexpected;
        if (r.native_state == null) {
            const p = Scheduler.processor().?;
            r.native_state = .{ .receiver = r, .owner = p, .group = &groups.items[p.index], .io = io };
            const state = &r.native_state.?;
            state.request = .{ .socket = r.socket, .group = state.group.id, .complete = Native.completed };
        }
        return r.native_state.?.next(io, timeout.toDeadline(io));
    };
    const deadline = timeout.toDeadline(io);
    // Under a hooked `Io` (`reactor.testing`) its sockets are not the
    // system's: the `Io` reads, and waits, itself.
    const sys = door.of(io) orelse return r.through(io, deadline);
    while (true) {
        sys.call(.wait, .{ io, door.Waitable{ .readable = r.socket }, deadline }) catch |err| return switch (err) {
            error.Timeout => error.Timeout,
            error.Canceled => error.Canceled,
            error.Unsupported, error.Unexpected => error.Unexpected,
        };
        const index = r.pool.take() orelse return error.SystemResources;
        const n = (read(sys, io, r.socket, r.pool.buffer(index), deadline) catch |err| {
            r.pool.give(index);
            return err;
        }) orelse {
            // Readable, but someone else read it first: wait again.
            r.pool.give(index);
            continue;
        };
        if (n == 0) {
            r.pool.give(index);
            return error.EndOfStream;
        }
        r.lent = index;
        return r.pool.buffer(index)[0..n];
    }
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
    if (builtin.target.os.tag == .linux) if (r.native_state) |*state| {
        state.group.give(r.pool.memory, r.pool.buffer_len, index - state.group.first);
        return;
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

/// What the receiver's lock guards: what the kernel request has delivered
/// and not yet been taken, and the command that serves it.
const Mailbox = struct {
    command_queued: bool = false,
    closed: bool = false,
    /// The request is over after a close: nothing more will be delivered.
    ended: bool = false,
    eof: bool = false,
    failure: ?NextError = null,
    head: ?u32 = null,
    tail: ?u32 = null,
};

/// Native requests stay pinned here until their terminal completion.
const Native = struct {
    receiver: *Receiver,
    owner: *Scheduler.Processor,
    group: *Groups.Group,
    io: Io,
    mailbox: aegis.BlockingGuarded(Mailbox) = .init(.{}),
    /// The kernel request: the owner's alone, armed, canceled and completed
    /// on its ring's thread.
    request: Receive = undefined,
    /// Signaled whenever the mailbox gains something to take, or ends.
    changed: aegis.Condition = .init(),
    command: Scheduler.Errand = .{ .run = commandRun },

    fn system() Io {
        return Io.Threaded.global_single_threaded.io();
    }

    fn send(state: *Native, close_request: bool) void {
        var held = state.mailbox.acquireUncancelable(system());
        const mailbox = held.value();
        if (close_request) mailbox.closed = true;
        if (mailbox.command_queued) {
            held.deinit(system());
            return;
        }
        mailbox.command_queued = true;
        held.deinit(system());
        if (Scheduler.processor() == state.owner) commandRun(&state.command, state.owner) else state.owner.send(&state.command);
    }

    fn commandRun(command: *Scheduler.Errand, _: *Scheduler.Processor) void {
        const state: *Native = @alignCast(@fieldParentPtr("command", command)); // safe: this command belongs to the receiver's native state
        var held = state.mailbox.acquireUncancelable(system());
        const mailbox = held.value();
        mailbox.command_queued = false;
        const closing = mailbox.closed;
        if (closing) {
            state.request.cancel(state.group.ring);
        } else if (!state.request.active and !mailbox.eof) {
            mailbox.failure = null;
            mailbox.ended = false;
            state.owner.hold(state.receiver.socket);
            state.request.arm(state.group.ring) catch {
                // No room in the ring's table: the reader is told so.
                state.owner.release(state.receiver.socket);
                mailbox.failure = error.SystemResources;
                state.changed.broadcast(state.io);
            };
        }
        if (closing and !state.request.active) {
            mailbox.ended = true;
            state.changed.broadcast(state.io);
        }
        held.deinit(system());
    }

    fn completed(request: *Receive, cqe: std.os.linux.io_uring_cqe) void {
        const state: *Native = @fieldParentPtr("request", request);
        const pool = state.receiver.pool;
        var held = state.mailbox.acquireUncancelable(system());
        const mailbox = held.value();
        const final = cqe.flags & std.os.linux.IORING_CQE_F_MORE == 0;
        if (final) state.owner.release(state.receiver.socket);
        if (cqe.flags & std.os.linux.IORING_CQE_F_BUFFER != 0) {
            const local: u32 = @as(u16, @truncate(cqe.flags >> 16));
            aegis.assert.invariant(local < state.group.count, "local < state.group.count");
            const index = state.group.first + local;
            if (cqe.res <= 0 or mailbox.closed) {
                state.group.give(pool.memory, pool.buffer_len, local);
            } else {
                pool.lengths[index] = @intCast(cqe.res);
                pool.links[index].store(.end, .monotonic);
                if (mailbox.tail) |tail| pool.links[tail].store(.of(index), .monotonic) else mailbox.head = index;
                mailbox.tail = index;
            }
        }
        if (cqe.res == 0) mailbox.eof = true;
        if (cqe.res < 0 and !mailbox.closed) mailbox.failure = switch (cqe.err()) {
            .NOBUFS, .NOMEM => error.SystemResources,
            .CANCELED, .BADF, .NOTCONN => error.SocketUnconnected,
            .CONNRESET => error.ConnectionResetByPeer,
            else => error.Unexpected,
        };
        if (final and mailbox.closed and !mailbox.command_queued) mailbox.ended = true;
        state.changed.broadcast(state.io);
        held.deinit(system());
    }

    /// What the mailbox holds for the reader: a buffer, its end, or why
    /// it failed; null when nothing yet. The mailbox's lock is held.
    fn take(state: *Native, mailbox: *Mailbox) NextError!?[]const u8 {
        if (mailbox.head) |index| {
            const pool = state.receiver.pool;
            const following = pool.links[index].load(.monotonic);
            mailbox.head = following.index();
            if (mailbox.head == null) mailbox.tail = null;
            state.receiver.lent = index;
            return pool.buffer(index)[0..pool.lengths[index]];
        }
        if (mailbox.eof) return error.EndOfStream;
        if (mailbox.failure) |failure| {
            mailbox.failure = null;
            return failure;
        }
        return null;
    }

    fn next(state: *Native, io: Io, deadline: Io.Timeout) NextError![]const u8 {
        {
            var held = state.mailbox.acquireUncancelable(system());
            defer held.deinit(system());
            if (try state.take(held.value())) |bytes| return bytes;
        }
        state.send(false);
        var held = state.mailbox.acquireUncancelable(system());
        defer held.deinit(system());
        while (true) {
            if (try state.take(held.value())) |bytes| return bytes;
            held.wait(&state.changed, io, deadline) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => return try state.take(held.value()) orelse error.Timeout,
                error.WaiterLimit => return error.SystemResources,
            };
        }
    }

    fn close(state: *Native, io: Io) void {
        state.send(true);
        var held = state.mailbox.acquireUncancelable(system());
        defer held.deinit(system());
        // One closer, and no deadline: it waits until the request is over.
        while (!held.value().ended) held.waitUncancelable(&state.changed, io, .none) catch aegis.assert.never("one closer waits, with no deadline");
        const mailbox = held.value();
        const pool = state.receiver.pool;
        while (mailbox.head) |index| {
            const following = pool.links[index].load(.monotonic);
            mailbox.head = following.index();
            state.group.give(pool.memory, pool.buffer_len, index - state.group.first);
        }
    }
};
