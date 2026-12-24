//! What epoll and kqueue share: a backend that is told when a descriptor is
//! ready, and makes the call itself.
//!
//! An operation is tried at once (a socket's call never waits: it passes
//! `MSG_DONTWAIT`); only when it would wait does it join the waiters of its
//! descriptor's record, which registers the descriptor with the poller,
//! edge-triggered and for good: no system call per wait, one per
//! descriptor's life. Each readiness event makes the waiting calls, oldest
//! first, until one would wait again. A descriptor in blocking mode (a pipe
//! or a terminal std opened) is called only once it is ready: a read takes
//! what is there, or waits again where a loop on another processor took it
//! first (`calls.make`), and a write moves the room the poller counted for a pipe
//! or a socket (`calls.counts_room`; asked of the poller at once when none
//! is known), else `calls.atomic_write` once `poll(2)` says it is writable.
//!
//! Records outlive their waits, so a record is checked against the
//! descriptor's close epoch (closes.zig) before it is trusted, and lets go
//! of a descriptor that keeps reporting readiness with nobody waiting
//! (it moved to another processor's poller). Completions made outside a
//! poll (a cancel, a close ending other operations, a batch operation done
//! at once) wait in `done` for the next poll, which then does not wait.
//!
//! `real` and `boot` timers are kept per clock, the poller arming one kernel
//! timer per clock for the earliest.
//!
//! A poller provides: `name` (its field in an operation's scratch),
//! `max_events`, `init`, `deinit`, `register`, `deregister`, `full`,
//! `wait` (its own events), `decode`, `wake`, `woken`, `handle`,
//! `armClock` and `clockFired`.
const std = @import("std");
const assert = aegis.assert.invariant;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const posix = std.posix;

const op = @import("op.zig");
const pending = @import("pending.zig");
const slab = @import("slab.zig");
const Wait = @import("wait.zig").Wait;
const calls = @import("readiness/calls.zig");
const socket = @import("../sys/socket.zig");
const closes = @import("readiness/closes.zig");
const records_ = @import("readiness/records.zig");
const kernel_time = @import("kernel_time.zig");
const KernelTime = kernel_time.KernelTime;

pub const Waiter = @import("readiness/Waiter.zig");
const aegis = @import("aegis");
pub const Direction = records_.Direction;
pub const Directions = records_.Directions;
pub const How = Waiter.How;
pub const Clock = Waiter.Clock;
const Record = records_.Records(Waiter).Record;

/// What a poller's event says.
pub const Decoded = union(enum) {
    ignore,
    wake,
    clock: Clock,
    record: struct {
        key: u64,
        read: bool = false,
        write: bool = false,
        /// A priority condition, or a failure.
        priority: bool = false,
        /// The poller refused the registration of this direction.
        refused: ?Direction = null,
        /// Bytes there to read, where the poller says (kqueue).
        available: ?u64 = null,
        /// Room for a write, where the poller says (kqueue on Darwin,
        /// `calls.counts_room`).
        room: ?u64 = null,
        /// The read side ended: queued bytes are followed by EOF.
        read_ended: bool = false,
    },
};

/// Why a poller's `deregister` is called.
pub const Leaving = enum {
    /// The descriptor stays open: the registration is removed.
    open,
    /// The descriptor is about to close, which removes it anyway.
    closing,
};

pub const InitError = error{ BackendUnavailable, SystemResources, Unexpected } || Allocator.Error;
pub const RegisterError = error{ Unpollable, SystemResources, Unexpected };
pub const SubmitError = error{ SystemResources, Unexpected };
pub const PollError = error{ SystemResources, Unexpected };

/// Before `fd` is closed other than through a loop: every loop's record of
/// it becomes stale.
pub const forget = closes.bump;

/// What a waiting operation's action came to.
const Outcome = union(enum) {
    /// It would wait.
    wait,
    /// Done; what it says of what is left (`calls.progress`).
    done: calls.Progress,
};

/// What a waiting operation is asked to do.
const Action = enum {
    /// Make the call; false when it would wait.
    attempt,
    /// Make the call, which may not wait: the descriptor cannot be waited
    /// on (not pollable, or its registration was refused).
    attempt_unwaitable,
    /// The descriptor was closed or aborted under it.
    closed,
    /// Its timer is due.
    fired,
};

/// A connect's result once its socket, put in non-blocking mode for it, is
/// back in blocking mode: a socket that cannot be put back fails a connect
/// that succeeded, as its caller asked for one that blocks; a connect that
/// failed reports its own error.
fn restored(result: op.ConnectError!void, fd: posix.fd_t) op.ConnectError!void {
    const back = calls.makeBlocking(fd);
    try result;
    return back;
}

/// What `action` does to `o`, which `w` waits for.
fn actOn(o: *op.Op, w: *Waiter, fd: posix.fd_t, action: Action, room: usize) Outcome {
    switch (action) {
        .closed => o.result = closedUnder(o),
        .fired => o.result = .{ .timer = {} },
        .attempt, .attempt_unwaitable => {
            const may_wait = action == .attempt;
            switch (o.kind) {
                .raw => unreachable, // unreachable: raw requests require io_uring or IOCP

                .io => |operation| {
                    const result = calls.make(operation, room, may_wait) orelse if (may_wait) return .wait else failure(operation);
                    o.result = .{ .io = result };
                    return .{ .done = calls.progress(operation, result) };
                },
                .accept => o.result = .{ .accept = calls.accept(fd) orelse if (may_wait) return .wait else error.SystemResources },
                .connect => {
                    const result: op.ConnectError!void = if (may_wait) calls.connected(fd) else error.Unexpected;
                    o.result = .{ .connect = if (w.restore) restored(result, fd) else result };
                },
                // A registration refused because the descriptor is
                // not open is ready, as `poll` says (`POLLNVAL`).
                .wait => o.result = .{ .wait = if (may_wait or calls.ready(fd, w.direction)) {} else error.Unsupported },
                else => unreachable, // unreachable: only these wait on a descriptor
            }
        },
    }
    return .{ .done = .other };
}

pub fn Readiness(comptime Poller: type) type {
    return struct {
        const Self = @This();
        const Records = records_.Records(Waiter);
        const List = records_.List(Waiter);

        /// A batch operation waiting, from a pool sized at `init` and
        /// written only as far as it is used (`slab.unwritten`).
        pub const Entry = struct {
            waiter: Waiter = .{},
            token: pending.Token = undefined,
            outcome: pending.Outcome = undefined,

            fn of(w: *Waiter) *Entry {
                assert(w.owner == .batch, "w.owner == .batch");
                return @alignCast(@fieldParentPtr("waiter", w)); // safe: a waiter with no operation is an entry's
            }
        };

        pub const Fifo = struct {
            head: ?*Waiter = null,
            tail: ?*Waiter = null,

            fn push(f: *Fifo, w: *Waiter) void {
                w.next = null;
                if (f.tail) |t| t.next = w else f.head = w;
                f.tail = w;
            }

            fn pop(f: *Fifo) ?*Waiter {
                const w = f.head orelse return null;
                f.head = w.next;
                if (f.head == null) f.tail = null;
                w.next = null;
                return w;
            }
        };

        gpa: Allocator,
        poller: Poller,
        records: Records,
        entries: []Entry,
        /// The entries ever used, the first of `entries`.
        entries_used: usize = 0,
        /// The used entries that are free.
        free_entries: ?*Waiter = null,
        /// Completions made outside a poll, delivered by the next.
        done: Fifo = .{},
        timers: [2]List = .{ .{}, .{} },
        /// The deadline each clock's kernel timer is armed for.
        armed: [2]?KernelTime = .{ null, null },
        /// A wake event taken by a pump outside `poll` (one that made room
        /// for a change, or asked a write's room): the next poll returns
        /// without waiting, as the wake asked.
        woke: bool = false,
        /// The clocks whose kernel timer an event said has fired, until the
        /// pump that took it looks at their timers.
        fired: [2]bool = .{ false, false },

        /// Tables for `max_ops` operations in flight.
        pub fn init(gpa: Allocator, max_ops: u32) InitError!Self {
            var poller = try Poller.init();
            errdefer poller.deinit();
            var records = try Records.init(gpa, max_ops);
            errdefer records.deinit(gpa);
            const entries = try slab.unwritten(gpa, Entry, max_ops);
            return .{ .gpa = gpa, .poller = poller, .records = records, .entries = entries };
        }

        pub fn deinit(self: *Self) void {
            self.poller.deinit();
            self.records.deinit(self.gpa);
            slab.giveBack(self.gpa, Entry, self.entries);
            self.* = undefined;
        }

        /// A free entry's waiter; null when every entry is taken.
        fn takeEntry(self: *Self) ?*Waiter {
            if (self.free_entries) |w| {
                self.free_entries = w.next;
                return w;
            }
            if (self.entries_used == self.entries.len) return null;
            const e = &self.entries[self.entries_used];
            self.entries_used += 1;
            e.* = .{};
            return &e.waiter;
        }

        // Operations.

        fn waiterOf(o: *op.Op) *Waiter {
            return &@field(o.state.storage.scratch, Poller.name);
        }

        /// The operation whose scratch holds `w`.
        fn opOf(w: *Waiter) *op.Op {
            assert(w.owner == .operation, "w.owner == .operation");
            const scratch: *op.Scratch = @alignCast(@fieldParentPtr(Poller.name, w));
            const storage: *op.State.Storage = @alignCast(@fieldParentPtr("scratch", scratch));
            const state: *op.State = @alignCast(@fieldParentPtr("storage", storage));
            return @alignCast(@fieldParentPtr("state", state));
        }

        /// Starts `o`; true when it completed at once (its result is set).
        pub fn submit(self: *Self, o: *op.Op) SubmitError!bool {
            o.state.storage.scratch = @unionInit(op.Scratch, Poller.name, .{
                .owner = .operation,
            });
            const w = waiterOf(o);
            switch (o.kind) {
                .raw => unreachable, // unreachable: raw requests require io_uring or IOCP
                .io => |operation| {
                    const fd, const direction = calls.subject(operation);
                    const how = calls.howOf(operation);
                    try self.nonblockingToSend(operation, fd);
                    if (self.now(operation, fd, direction, how)) |result| {
                        o.result = .{ .io = result };
                        return true;
                    }
                    return self.park(w, fd, direction, how);
                },
                .accept => |fd| {
                    const index = try self.recordFor(fd);
                    const r = self.records.at(index);
                    if (!r.nonblocking) {
                        _ = calls.makeNonblocking(fd) catch |err| {
                            o.result = .{ .accept = err };
                            return true;
                        };
                        r.nonblocking = true;
                    }
                    if (calls.accept(fd)) |result| {
                        o.result = .{ .accept = result };
                        return true;
                    }
                    return self.park(w, fd, .read, .call);
                },
                .connect => |c| {
                    w.restore = !c.nonblocking and (calls.makeNonblocking(c.socket) catch |err| {
                        o.result = .{ .connect = err };
                        return true;
                    });
                    if (calls.connect(c.socket, c.address)) |result| {
                        o.result = .{ .connect = if (w.restore) restored(result, c.socket) else result };
                        return true;
                    }
                    return self.park(w, c.socket, .write, .connect);
                },
                .read_at => |r| {
                    o.result = .{ .read_at = calls.readAt(r.file, r.buffer, r.offset) };
                    return true;
                },
                .write_at => |r| {
                    o.result = .{ .write_at = calls.writeAt(r.file, r.bytes, r.offset) };
                    return true;
                },
                .sync => |fd| {
                    o.result = .{ .sync = calls.sync(fd) };
                    return true;
                },
                .close => |fd| {
                    self.close(fd);
                    o.result = .{ .close = {} };
                    return true;
                },
                .abort => |fd| {
                    o.result = .{ .abort = if (self.records.find(fd)) |index| self.endAll(index) else 0 };
                    return true;
                },
                .timer => |deadline| {
                    const clock: Clock = switch (deadline.clock) {
                        .real => .real,
                        .boot => .boot,
                        else => unreachable, // unreachable: the loop keeps every other clock on its wheel
                    };
                    // Before the timer is listed: the events this takes may
                    // fire the clock's.
                    try self.room();
                    w.clock = clock;
                    w.deadline = kernel_time.of(deadline.raw);
                    w.place = .timer;
                    self.timers[@backingInt(clock)].append(w);
                    const armed = self.armed[@backingInt(clock)];
                    if (armed == null or w.deadline.compare(armed.?) == .lt) self.arm(clock, w.deadline) catch |err| {
                        self.timers[@backingInt(clock)].remove(w);
                        w.place = .none;
                        return err;
                    };
                    return false;
                },
                .wait => |what| {
                    const fd, const direction: Direction = switch (what) {
                        .readable => |fd| .{ fd, .read },
                        .writable => |fd| .{ fd, .write },
                        .priority => |fd| .{ fd, .priority },
                        .object => unreachable, // unreachable: Windows objects never reach a POSIX backend
                    };
                    // A number no descriptor has is ready, as `poll` says.
                    if (Poller.rearms and fd >= 0) return self.parkAfresh(w, fd, direction, .readiness);
                    if (calls.ready(fd, direction)) {
                        o.result = .{ .wait = {} };
                        return true;
                    }
                    return self.park(w, fd, direction, .readiness);
                },
            }
        }

        /// Whether `fd` is known not to be ready `direction`'s way: a call
        /// found it so, and no event has said otherwise since.
        fn notReady(self: *Self, fd: posix.fd_t, direction: Direction) bool {
            const index = self.records.find(fd) orelse return false;
            const r = self.records.at(index);
            return r.epoch == closes.epoch(fd) and r.registered.has(directions(direction)) and !r.ready.has(directions(direction));
        }

        /// What a completed call on `r`'s descriptor says of what is left;
        /// true when it drained it.
        fn advance(self: *Self, r: *Records.Record, direction: Direction, p: calls.Progress) bool {
            _ = self;
            // A terminal edge covers the remaining bytes and every later
            // EOF read. Clearing it after a short read would wait forever.
            if (direction == .read and r.read_ended) return false;
            const drained = switch (p) {
                .other => false,
                .short_write => true,
                .wrote => |n| wrote: {
                    const left = r.room orelse break :wrote false;
                    r.room = left -| n;
                    break :wrote r.room.? == 0 and (r.room_counted orelse false);
                },
                .read => |read| drained: {
                    if (r.available) |available| {
                        if (read.got >= available) break :drained true;
                        r.available = available - read.got;
                        break :drained false;
                    }
                    // Without a count, a short read drains a TCP socket
                    // alone (`calls.isTcp`), and only where nothing but the
                    // end of the bytes stops it: not control data, nor the
                    // mark urgent data leaves.
                    if (read.got >= read.asked or read.control or r.urgent) break :drained false;
                    if (r.tcp == null) r.tcp = calls.isTcp(r.fd);
                    break :drained r.tcp.?;
                },
            };
            if (drained) {
                r.ready = r.ready.without(directions(direction));
                if (direction == .read) r.available = 0;
            }
            return drained;
        }

        /// A socket about to be written is in non-blocking mode where its
        /// send would otherwise wait for room (`socket.send_honors_dontwait`),
        /// once for the record. A socket that cannot be recorded or switched
        /// fails the submission: in blocking mode its send could hold the
        /// loop's thread until the peer reads, which on a loop whose reader
        /// is another of its tasks is forever.
        fn nonblockingToSend(self: *Self, operation: Io.Operation, fd: posix.fd_t) SubmitError!void {
            if (comptime socket.send_honors_dontwait) return;
            switch (operation) {
                .net_write, .net_send => {},
                else => return,
            }
            const index = try self.recordFor(fd);
            const r = self.records.at(index);
            if (r.nonblocking) return;
            _ = try calls.makeNonblocking(fd);
            r.nonblocking = true;
        }

        /// `operation` made now if it can be without waiting; what its call
        /// says of what is left is kept for the descriptor's next. One known
        /// not to be ready waits for the event without a call.
        fn now(self: *Self, operation: Io.Operation, fd: posix.fd_t, direction: Direction, how: How) ?Io.Operation.Result {
            if (how == .call and self.notReady(fd, direction)) return null;
            const result = self.attempt(operation, fd, direction, how) orelse return null;
            switch (calls.progress(operation, result)) {
                .other => {},
                else => |p| if (self.records.find(fd)) |index| {
                    _ = self.advance(self.records.at(index), direction, p);
                },
            }
            return result;
        }

        fn attempt(self: *Self, operation: Io.Operation, fd: posix.fd_t, direction: Direction, how: How) ?Io.Operation.Result {
            // A read finds out itself whether there is anything.
            if (how == .call or direction == .read) return calls.make(operation, calls.atomic_write, true);
            if (calls.counts_room) switch (self.askRoom(fd)) {
                .room => |n| return calls.make(operation, n, true),
                .full => return null,
                .unknown => {},
            };
            return if (calls.ready(fd, direction)) calls.make(operation, calls.atomic_write, true) else null;
        }

        const Room = union(enum) {
            /// Nothing counted: the descriptor is asked with `poll(2)`.
            unknown,
            /// Counted, and taken up.
            full,
            room: usize,
        };

        /// The room for a write in blocking mode to `fd`, which the poller
        /// counts for a pipe or a socket (`calls.counts_room`). When none
        /// is known yet, the poller is asked: the write filter registered
        /// anew and its events taken without waiting, where a writable
        /// descriptor's comes back at once with its room (kqueue's
        /// `kevent64` with `KEVENT_FLAG_IMMEDIATE`, cheaper than `poll`).
        fn askRoom(self: *Self, fd: posix.fd_t) Room {
            const index = self.recordFor(fd) catch return .unknown;
            const r = self.records.at(index);
            if (r.room == null) {
                if (!counts(r)) return .unknown;
                const generation = r.generation;
                // The events either takes may let the record go.
                self.room() catch return .unknown;
                if (!self.holds(fd, index, generation)) return .unknown;
                r.registered = self.poller.register(fd, (@as(u64, generation) << 32) | index, r.registered, .write) catch return .unknown;
                _ = self.pump(.nowait) catch return .unknown;
                if (!self.holds(fd, index, generation)) return .unknown;
            }
            const n = countedRoom(r) orelse return .unknown;
            return if (n == 0) .full else .{ .room = n };
        }

        /// Whether record `index` is still the one of `fd` it was at
        /// `generation`.
        fn holds(self: *Self, fd: posix.fd_t, index: u32, generation: u32) bool {
            return self.records.find(fd) == index and self.records.at(index).generation == generation;
        }

        /// Asks for `o` to end; its completion arrives at the next poll,
        /// unless it completed already (then that result stands).
        pub fn cancel(self: *Self, o: *op.Op) void {
            const w = waiterOf(o);
            switch (w.place) {
                .none, .done => return,
                .record => {
                    const r = self.records.at(w.record);
                    r.waiters[@backingInt(w.direction)].remove(w);
                    o.result = if (w.restore) .{ .connect = restored(error.Canceled, r.fd) } else canceled(o);
                },
                .timer => {
                    self.timers[@backingInt(w.clock)].remove(w);
                    o.result = canceled(o);
                },
            }
            self.finish(w);
        }

        /// A batch's operation, kept in its storage under `token`.
        pub fn submitPending(self: *Self, token: pending.Token, operation: Io.Operation) SubmitError!void {
            const fd, const direction = calls.subject(operation);
            const how = calls.howOf(operation);
            try self.nonblockingToSend(operation, fd);
            const w = self.takeEntry() orelse return error.SystemResources;
            const e = Entry.of(w);
            e.* = .{ .token = token };
            if (self.now(operation, fd, direction, how)) |result| {
                e.outcome = .{ .result = result };
                return self.finish(&e.waiter);
            }
            _ = self.park(&e.waiter, fd, direction, how) catch |err| {
                e.waiter.next = self.free_entries;
                self.free_entries = &e.waiter;
                return err;
            };
        }

        pub fn cancelPending(self: *Self, token: pending.Token) void {
            const fd, const direction = calls.subject(pending.unpack(token.pending()));
            const index = self.records.find(fd) orelse return;
            const list = &self.records.at(index).waiters[@backingInt(direction)];
            var it = list.head;
            while (it) |w| : (it = w.next) {
                if (w.owner == .operation or !Entry.of(w).token.eql(token)) continue;
                list.remove(w);
                Entry.of(w).outcome = .canceled;
                return self.finish(w);
            }
        }

        /// From any thread: ends a waiting `poll`.
        pub fn wake(self: *Self) void {
            self.poller.wake();
        }

        /// Readable when a poll has work: the poller's own descriptor.
        pub fn handle(self: *Self) Io.File.Handle {
            return self.poller.handle();
        }

        /// The next poll returns without waiting: completions were made outside
        /// one, or a wake was taken there, whose event no longer makes
        /// `handle` readable.
        pub fn hasCompletions(self: *const Self) bool {
            return self.done.head != null or self.woke;
        }

        /// Delivers completions to `sink`, waiting as `wait` allows.
        pub fn poll(self: *Self, wait: Wait, sink: anytype) PollError!void {
            var timeout = if (self.hasCompletions()) Wait.nowait else wait;
            while (try self.pump(timeout) == Poller.max_events) timeout = .nowait;
            // A wake this poll took, or one taken before it, is answered by
            // its return.
            self.woke = false;
            while (self.done.pop()) |w| {
                w.place = .none;
                if (w.owner == .operation) {
                    sink.complete(opOf(w));
                } else {
                    const e = Entry.of(w);
                    const token = e.token;
                    const outcome = e.outcome;
                    w.next = self.free_entries;
                    self.free_entries = w;
                    sink.completePending(token, outcome);
                }
            }
        }

        // Waiting.

        /// `w` waits for `fd` to be ready `direction`'s way. True when an
        /// operation cannot (its descriptor cannot be polled) and was made
        /// in place, its result set.
        fn park(self: *Self, w: *Waiter, fd: posix.fd_t, direction: Direction, how: How) SubmitError!bool {
            const index = try self.recordToWaitOn(fd, direction);
            const r = self.records.at(index);
            w.direction = direction;
            if (!r.registered.has(directions(direction))) {
                const key = (@as(u64, r.generation) << 32) | index;
                r.registered = self.poller.register(fd, key, r.registered, direction) catch |err| switch (err) {
                    error.Unpollable => {
                        // Always ready (a regular file): made in place.
                        // An operation's result is taken at once; a batch
                        // entry's goes out with the next poll.
                        _ = self.act(w, fd, .attempt_unwaitable, calls.atomic_write);
                        if (w.owner == .operation) return true;
                        self.finish(w);
                        return false;
                    },
                    error.SystemResources => return error.SystemResources,
                    error.Unexpected => return error.Unexpected,
                };
            }
            w.how = how;
            w.direction = direction;
            w.record = index;
            w.place = .record;
            r.idle_events = 0;
            // It waits because the descriptor is not ready this way.
            r.ready = r.ready.without(directions(direction));
            if (direction == .read) r.available = 0;
            r.waiters[@backingInt(direction)].append(w);
            return false;
        }

        /// The record of `fd`, with room in the poller's changelist for its
        /// registration where it is not registered `direction`'s way yet.
        /// Making the room takes events, which may let go of the record
        /// found: it is looked up again after. One registered that way needs
        /// no room, and none is made, as an event taken now would be the one
        /// the caller is about to wait for.
        fn recordToWaitOn(self: *Self, fd: posix.fd_t, direction: Direction) SubmitError!u32 {
            while (true) {
                const index = try self.recordFor(fd);
                if (self.records.at(index).registered.has(directions(direction)) or !self.poller.full()) return index;
                try self.room();
            }
        }

        /// Parks `w` with the descriptor registered anew, so the poller
        /// reports it at its next wait if it is ready now (`Poller.rearms`):
        /// the readiness question without a call of its own.
        fn parkAfresh(self: *Self, w: *Waiter, fd: posix.fd_t, direction: Direction, how: How) SubmitError!bool {
            // Before the record is found: the events it takes may let go of
            // records. An event of `fd`'s among them is reported again.
            try self.room();
            const index = try self.recordFor(fd);
            const r = self.records.at(index);
            if (r.registered.has(directions(direction))) {
                const key = (@as(u64, r.generation) << 32) | index;
                r.registered = self.poller.register(fd, key, r.registered, direction) catch |err| switch (err) {
                    // Closed since it was registered, with a plain `close`,
                    // and its number nobody's or a file's that has no
                    // readiness: the registration went with it, and `park`
                    // finds there is none to make.
                    error.Unpollable => .{},
                    error.SystemResources => return error.SystemResources,
                    error.Unexpected => return error.Unexpected,
                };
            }
            return self.park(w, fd, direction, how);
        }

        fn act(self: *Self, w: *Waiter, fd: posix.fd_t, action: Action, limit: usize) Outcome {
            _ = self;
            if (w.owner == .operation) return actOn(opOf(w), w, fd, action, limit);
            const e = Entry.of(w);
            switch (action) {
                .closed => e.outcome = .canceled,
                .fired => unreachable, // unreachable: a batch has no timers here
                .attempt, .attempt_unwaitable => {
                    const operation = pending.unpack(e.token.pending());
                    const result = calls.make(operation, limit, action == .attempt) orelse if (action == .attempt) return .wait else failure(operation);
                    e.outcome = .{ .result = result };
                    return .{ .done = calls.progress(operation, result) };
                },
            }
            return .{ .done = .other };
        }

        /// The record of `fd`, made if there is none, and checked against
        /// the descriptor's close epoch.
        fn recordFor(self: *Self, fd: posix.fd_t) SubmitError!u32 {
            const epoch = closes.epoch(fd);
            if (self.records.find(fd)) |index| {
                const r = self.records.at(index);
                if (r.epoch != epoch) {
                    // Closed and opened again since it was registered: the
                    // kernel has dropped that registration.
                    _ = self.endAll(index);
                    r.registered = .{};
                    r.nonblocking = false;
                    r.ready = .both;
                    r.available = null;
                    r.room = null;
                    r.room_counted = null;
                    r.tcp = null;
                    r.urgent = false;
                    r.read_ended = false;
                    r.generation +%= 1;
                    r.epoch = epoch;
                }
                return index;
            }
            try closes.reserve(fd);
            const index = self.records.insert(fd) orelse blk: {
                // An idle record's place is taken. The events that making
                // room for its deregistration takes may let go of one by
                // themselves.
                try self.room();
                if (self.records.insert(fd)) |freed| break :blk freed;
                self.release(self.records.idleOne() orelse return error.SystemResources);
                break :blk self.records.insert(fd).?;
            };
            self.records.at(index).epoch = epoch;
            return index;
        }

        /// Whether letting go of `r` deregisters its descriptor: it is the
        /// one registered, not one opened since under its number.
        fn deregisters(r: anytype) bool {
            return r.epoch == closes.epoch(r.fd) and !r.registered.none();
        }

        /// Frees an idle record, deregistering its descriptor where it needs
        /// it, for which the poller's changelist has room.
        fn release(self: *Self, index: u32) void {
            const r = self.records.at(index);
            assert(r.idle(), "r.idle()");
            if (deregisters(r)) {
                assert(!self.poller.full(), "!self.poller.full()");
                self.poller.deregister(r.fd, r.registered, .open);
            }
            self.records.remove(index);
        }

        /// Room for a change in the poller's next call: a kqueue changelist
        /// that is full goes to the kernel now. That takes events, which are
        /// acted on: waiters complete, and idle records are let go, so a
        /// record found before is not to be trusted after. Letting go of
        /// many may fill the changelist again.
        fn room(self: *Self) SubmitError!void {
            while (self.poller.full()) _ = try self.pump(.nowait);
        }

        fn arm(self: *Self, clock: Clock, deadline: ?KernelTime) SubmitError!void {
            try self.room();
            try self.poller.armClock(clock, deadline);
            self.armed[@backingInt(clock)] = deadline;
        }

        fn finish(self: *Self, w: *Waiter) void {
            w.place = .done;
            w.record = records_.none;
            self.done.push(w);
        }

        // Closing.

        /// Ends what waits on `fd`, lets go of its record, and closes it.
        fn close(self: *Self, fd: posix.fd_t) void {
            if (self.records.find(fd)) |index| {
                _ = self.endAll(index);
                self.poller.deregister(fd, self.records.at(index).registered, .closing);
                self.records.remove(index);
            }
            closes.bump(fd);
            calls.close(fd);
        }

        /// Ends everything waiting on record `index` as if its descriptor
        /// had been closed under it; how many.
        fn endAll(self: *Self, index: u32) usize {
            const r = self.records.at(index);
            var n: usize = 0;
            for (&r.waiters) |*list| while (list.pop()) |w| {
                _ = self.act(w, r.fd, .closed, 0);
                self.finish(w);
                n += 1;
            };
            return n;
        }

        // Events.

        /// Asks the poller for events (handing it its queued changes), and
        /// acts on each; how many it returned.
        fn pump(self: *Self, timeout: Wait) PollError!usize {
            const events = try self.poller.wait(timeout);
            for (events) |*event| self.handleEvent(Poller.decode(event));
            // Arming a clock's next timer may hand over a full changelist,
            // which takes the next events into the buffer these are read
            // from: once all of them are.
            for ([_]Clock{ .real, .boot }) |clock| {
                if (!self.fired[@backingInt(clock)]) continue;
                self.fired[@backingInt(clock)] = false;
                self.expire(clock);
            }
            return events.len;
        }

        fn handleEvent(self: *Self, decoded: Decoded) void {
            switch (decoded) {
                .ignore => {},
                .wake => {
                    self.poller.woken();
                    self.woke = true;
                },
                .clock => |clock| self.fired[@backingInt(clock)] = true,
                .record => |e| {
                    const index: u32 = @truncate(e.key);
                    if (index >= self.records.used) return;
                    const r = self.records.at(index);
                    if (!r.in_use or r.generation != @as(u32, @intCast(e.key >> 32))) return;
                    if (e.refused) |direction| {
                        r.registered = r.registered.without(directions(direction));
                        return self.serve(index, direction, .attempt_unwaitable);
                    }
                    // Ready again, waited on or not: the next call tries.
                    if (e.read) {
                        r.ready = r.ready.with(.{ .read = true });
                        r.available = e.available;
                        r.read_ended = r.read_ended or e.read_ended;
                    }
                    if (e.write) {
                        r.ready = r.ready.with(.{ .write = true });
                        r.room = e.room;
                    }
                    if (e.priority) {
                        r.ready = r.ready.with(.{ .priority = true });
                        r.urgent = true;
                    }
                    if (r.idle()) {
                        r.idle_events += 1;
                        // Let go where the changelist has room now: a full
                        // one is not handed over from inside the events it
                        // gave, and the next event tries again.
                        if (r.idle_events >= 2 and !(deregisters(r) and self.poller.full())) self.release(index);
                        return;
                    }
                    r.idle_events = 0;
                    if (e.read) self.serve(index, .read, .attempt);
                    if (e.write) self.serve(index, .write, .attempt);
                    if (e.priority) self.serve(index, .priority, .attempt);
                },
            }
        }

        /// The descriptor of record `index` became ready `direction`'s way
        /// (or can no longer be waited on): its waiters' calls, oldest
        /// first, until one would wait.
        fn serve(self: *Self, index: u32, direction: Direction, action: Action) void {
            const r = self.records.at(index);
            const list = &r.waiters[@backingInt(direction)];
            var first = true;
            var it = list.head;
            while (it) |w| {
                const next = w.next;
                // A descriptor in blocking mode is written within the room
                // counted for it, and otherwise again only while it is still
                // ready; a read finds that out itself.
                const counted = if (w.how == .ready_then_call and direction == .write) countedRoom(r) else null;
                if (w.how == .ready_then_call and action == .attempt) {
                    if (counted) |n| {
                        if (n == 0) return;
                    } else if (direction == .write and !first and !calls.ready(r.fd, direction)) return;
                }
                const limit = if (counted) |n| (if (n > 0) n else calls.atomic_write) else calls.atomic_write;
                switch (self.act(w, r.fd, action, limit)) {
                    .done => |p| {
                        list.remove(w);
                        self.finish(w);
                        // Nothing left for the next: it waits for an event.
                        if (self.advance(r, direction, p)) return;
                    },
                    .wait => {
                        if (w.how == .call) {
                            r.ready = r.ready.without(directions(direction));
                            if (direction == .read) r.available = 0;
                        }
                        return;
                    },
                }
                first = false;
                it = next;
            }
        }

        /// The kernel timer of `clock` fired (or the clock was set): every
        /// timer due fires, and the kernel timer is armed for the next.
        fn expire(self: *Self, clock: Clock) void {
            self.poller.clockFired(clock);
            const io_clock: Io.Clock = switch (clock) {
                .real => .real,
                .boot => .boot,
            };
            const time = kernel_time.now(io_clock, Io.Threaded.global_single_threaded.io());
            const list = &self.timers[@backingInt(clock)];
            var earliest: ?KernelTime = null;
            var it = list.head;
            while (it) |w| {
                it = w.next;
                if (w.deadline.compare(time) != .gt) {
                    list.remove(w);
                    _ = self.act(w, -1, .fired, 0);
                    self.finish(w);
                } else if (earliest == null or w.deadline.compare(earliest.?) == .lt) earliest = w.deadline;
            }
            self.arm(clock, earliest) catch {
                // No room for the kernel timer now: the next poll's events
                // bring another chance, as the clock fires again unarmed.
                self.armed[@backingInt(clock)] = null;
            };
        }
    };
}

/// Whether the room the poller counts for `r`'s descriptor is room a write
/// in blocking mode takes without waiting (asked once per descriptor).
fn counts(r: *Record) bool {
    if (comptime !calls.counts_room) return false;
    if (r.room_counted == null) r.room_counted = calls.roomCounted(r.fd);
    return r.room_counted.?;
}

/// The room counted for a write in blocking mode to `r`'s descriptor, less
/// what writes moved since; null where none is counted.
fn countedRoom(r: *Record) ?usize {
    const n = r.room orelse return null;
    if (!counts(r)) return null;
    return @intCast(@min(n, std.math.maxInt(usize)));
}

fn directions(d: Direction) Directions {
    return switch (d) {
        .read => .{ .read = true },
        .write => .{ .write = true },
        .priority => .{ .priority = true },
    };
}

// Results.

/// The result of an operation cancelled before it completed.
fn canceled(o: *op.Op) op.Result {
    return switch (o.kind) {
        .raw => unreachable, // unreachable: raw requests never enter a readiness backend

        .io => .{ .io = error.Canceled },
        .accept => .{ .accept = error.Canceled },
        .connect => .{ .connect = error.Canceled },
        .read_at => .{ .read_at = error.Canceled },
        .write_at => .{ .write_at = error.Canceled },
        .sync => .{ .sync = error.Canceled },
        .close => .{ .close = {} },
        .abort => .{ .abort = 0 },
        .timer => .{ .timer = error.Canceled },
        .wait => .{ .wait = error.Canceled },
    };
}

/// The result of an operation whose descriptor was closed (or aborted)
/// under it, as io_uring reports a cancel nobody here asked for.
fn closedUnder(o: *op.Op) op.Result {
    return switch (o.kind) {
        .raw => unreachable, // unreachable: raw requests never enter a readiness backend

        .io => |operation| .{
            .io = switch (operation) {
                .file_read_streaming => .{ .file_read_streaming = error.SocketUnconnected },
                .file_write_streaming => .{ .file_write_streaming = error.BrokenPipe },
                .net_read => .{ .net_read = error.SocketUnconnected },
                .net_write => .{ .net_write = error.SocketUnconnected },
                .net_receive => .{ .net_receive = .{ error.SocketUnconnected, 0 } },
                .net_send => .{ .net_send = .{ error.SocketUnconnected, 0 } },
                .device_io_control => unreachable, // unreachable: never waits on a loop
            },
        },
        .accept => .{ .accept = error.SocketNotListening },
        .connect => .{ .connect = error.ConnectionResetByPeer },
        .wait => .{ .wait = error.Canceled },
        else => unreachable, // unreachable: only these wait on a descriptor
    };
}

/// The result of an operation that could neither complete nor wait.
fn failure(operation: Io.Operation) Io.Operation.Result {
    return switch (operation) {
        .file_read_streaming => .{ .file_read_streaming = error.SystemResources },
        .file_write_streaming => .{ .file_write_streaming = error.SystemResources },
        .net_read => .{ .net_read = error.SystemResources },
        .net_write => .{ .net_write = error.SystemResources },
        .net_receive => .{ .net_receive = .{ error.SystemResources, 0 } },
        .net_send => .{ .net_send = .{ error.SystemResources, 0 } },
        .device_io_control => unreachable, // unreachable: never waits on a loop
    };
}
