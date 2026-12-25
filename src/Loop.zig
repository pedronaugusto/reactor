//! One thread's completion engine: operations submitted, the kernel's
//! completions delivered by callback or kept for `reap`, timers on its own
//! wheel. It starts no thread, allocates nothing after `init` and installs
//! no signal handler, so any host loop can drive it: call `run(.nowait)`
//! when `backendHandle` is readable or `nextTimeout` has passed, or let
//! `run(.once)` wait in the kernel.
//!
//! One owner thread at a time; on io_uring the thread that called `init`,
//! for the loop's whole life. Only `wake` is safe from any thread.
//!
//! On epoll and kqueue a regular file has no readiness: positional reads
//! and writes, syncs, and streaming calls on such a file are made in place,
//! inside `submit`. The first operation there on a descriptor numbered past
//! 65,535 takes memory from the system for the process, once for each
//! 65,536 numbers (`backend/readiness/closes.zig`); the loop's allocator is
//! still not asked.
const Loop = @This();

const builtin = @import("builtin");
const std = @import("std");
const Raised = @import("sync/Raised.zig");
const aegis = @import("aegis");
const assert = aegis.assert.invariant;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const backends = @import("backend.zig");
const op = backends.op;
/// The descriptors an io_uring loop may hold as fixed files (`Options.kept`).
/// Absent (void) where the system has no io_uring, as `backend.Uring` is: a
/// set of descriptor numbers, which a Windows handle is not.
pub const Kept = if (op.has_uring) @import("backend/uring/Kept.zig") else void;
const clocks = @import("clock.zig");
const Wheel = @import("Wheel.zig");

pub const SqPoll = op.SqPoll;

pub const Backend = enum { auto, io_uring, epoll, kqueue, iocp };

pub const Options = struct {
    backend: Backend = .auto,
    /// Operations in flight at once, at most: one more is `QueueFull`, but
    /// for a `close` or an `abort`, which ends some. A timer the loop keeps
    /// on its own wheel is not among them: only `real` and `boot` timers are
    /// the kernel's. The tables this sizes are written
    /// only as far as they are used, so a bound seldom reached costs address
    /// space.
    max_ops: u32 = 1024,
    /// io_uring: operations in flight as a rule, which the ring's queues are
    /// sized for, memory the kernel sets aside at `init`. More wait in the
    /// kernel: no completion is dropped. Null: `max_ops`.
    usual_ops: ?u32 = null,
    /// Submission queue entries; null: from `usual_ops`.
    submission_entries: ?u16 = null,
    /// io_uring features left off even where the kernel has them (tests,
    /// bisecting).
    uring_off: UringFeatures = .{},
    /// The thread that will own the loop.
    owner: Owner = .caller,
    /// Linux only, explicitly requested; failure is reported, never downgraded.
    sqpoll: ?SqPoll = null,
    /// Minimum contiguous send eligible for SEND_ZC; null disables it.
    zero_copy_min: ?aegis.units.Bytes(usize) = null,
    registered_pools: u16 = 64,
    /// io_uring: the descriptors a fixed-file slot may stand for, which
    /// the caller records as it opens them and forgets as it closes them;
    /// null, the default, uses every descriptor by its plain number. A slot
    /// is the file it was made with: one kept past its descriptor's close
    /// would serve the next file of that number.
    kept: ?*const Kept = null,
    /// Windows: the host's completion port, which the loop shares. The host
    /// waits on it and hands the entries that carry `completionKey()` to
    /// `complete`; `run` then waits on nothing, so the host calls
    /// `run(.nowait)` for timers and work queued meanwhile.
    port: if (builtin.target.os.tag == .windows) ?std.os.windows.HANDLE else void = if (builtin.target.os.tag == .windows) null else {},
};

pub const Owner = enum {
    /// The thread calling `init`.
    caller,
    /// The first thread to call `adopt`: build a loop here, run it there.
    adopter,
};

pub const UringFeatures = packed struct {
    accept_ahead: bool = false,
    fixed_files: bool = false,
    defer_taskrun: bool = false,
    msg_ring: bool = false,
    waitid: bool = false,
    linked_timeout: bool = false,
    zero_copy: bool = false,
};

/// What runs when an operation completes, kept in the record that waits for
/// it, which `run` finds by `@fieldParentPtr`.
pub const Completion = struct {
    run: *const fn (c: *Completion, l: *Loop, o: *Op) void,
};

/// Caller-owned and pinned from `submit` until its completion is
/// delivered: the loop never copies or allocates one.
pub const Op = struct {
    // Keep the completion fields ahead of the kind, and both ahead of the
    // aligned backend scratch. Wheel cancellation then touches fewer cache
    // lines.
    /// Runs inside `run`, on the loop's thread. Null: the completion waits
    /// for `reap`.
    completion: ?*Completion = null,
    /// The caller's tag for an operation it reaps.
    user_data: usize = 0,
    /// The operation's backend half, which is all a backend sees of it: its
    /// kind, its result (valid once completed, under the field of its
    /// kind), the loop's and the backend's state from `submit` to delivery,
    /// and its linked deadline.
    backend: op.Op,

    pub const Kind = op.Kind;
    pub const Result = op.Result;
    pub const Linked = op.Linked;

    /// The operation whose backend half `o` is.
    fn of(o: *op.Op) *Op {
        return @fieldParentPtr("backend", o);
    }
};

pub const Waitable = op.Waitable;

pub const InitError = error{ BackendUnavailable, SystemResources, Unexpected } || Allocator.Error;
pub const SubmitError = error{ QueueFull, SystemResources, Unexpected };
pub const RunError = error{ SystemResources, Unexpected };

pub const RunMode = union(enum) {
    /// Submit, take what is complete, return.
    nowait,
    /// As `nowait`, but wait for at least one completion (or a `wake`) first.
    once,
    /// As `once`, but return at this deadline even with nothing done.
    within: Io.Clock.Timestamp,
    /// Run until this deadline (a frame's budget), returning early only on
    /// `wake`.
    until: Io.Clock.Timestamp,
};

/// Where a batch's completions go: the runtime's, set by it.
pub const BatchSink = struct {
    context: *anyopaque,
    complete: *const fn (context: *anyopaque, token: backends.pending.Token, outcome: backends.pending.Outcome) void,
};

/// Private: the allocator `init` took, which `deinit` frees with.
gpa: Allocator,
backend: backends.Backend,
clock: clocks.Source,
// Keep wheel heads at the start, independent of the backend union size.
wheel: Wheel align(std.atomic.cache_line),
/// Completed operations not delivered yet (finished at submit or cancel).
ready: List = .{},
/// Delivered operations without a callback, oldest first.
reaped: List = .{},
/// Submitted and not delivered yet, the wheel's timers among them.
in_flight: u32 = 0,
max_ops: u32,
woken: Raised = .{},
batch_sink: ?BatchSink = null,
/// Where the io_uring backend hands the completions it drains under
/// pressure (`installPressure`).
pressure: if (builtin.target.os.tag == .linux) backends.Uring.Pressure else void = if (builtin.target.os.tag == .linux) .{ .complete = Pressure.dispatch } else {},
owner: std.Thread.Id,

pub const List = struct {
    head: ?*Op = null,
    tail: ?*Op = null,

    fn push(l: *List, o: *Op) void {
        o.backend.state.next = null;
        if (l.tail) |t| t.backend.state.next = &o.backend else l.head = o;
        l.tail = o;
    }

    fn pop(l: *List) ?*Op {
        const o = l.head orelse return null;
        l.head = if (o.backend.state.next) |next| Op.of(next) else null;
        if (l.head == null) l.tail = null;
        o.backend.state.next = null;
        return o;
    }
};

/// Builds the backend `options` names. `.auto` is io_uring on Linux, or
/// epoll where io_uring is missing, older or refused; kqueue on macOS and
/// the BSDs. io_uring: the calling thread is the ring's only submitter for
/// the loop's life.
pub fn init(l: *Loop, gpa: Allocator, options: Options) InitError!void {
    if (options.sqpoll != null and (builtin.target.os.tag != .linux or (options.backend != .auto and options.backend != .io_uring))) return error.BackendUnavailable;
    const native: backends.Backend = switch (options.backend) {
        .auto => if (builtin.target.os.tag == .linux)
            initUring(gpa, options) catch |err| switch (err) {
                error.BackendUnavailable => if (options.sqpoll != null) return error.BackendUnavailable else try initEpoll(gpa, options),
                else => |e| return e,
            }
        else if (has_kqueue) try initKqueue(gpa, options) else if (builtin.target.os.tag == .windows) try iocpBackend(gpa, options) else return error.BackendUnavailable,
        .io_uring => try initUring(gpa, options),
        .epoll => try initEpoll(gpa, options),
        .kqueue => try initKqueue(gpa, options),
        .iocp => if (builtin.target.os.tag == .windows) try iocpBackend(gpa, options) else return error.BackendUnavailable,
    };
    l.* = .{
        .gpa = gpa,
        .backend = native,
        .clock = .system,
        .wheel = .init(clocks.Source.ticks(.system)),
        .max_ops = options.max_ops,
        .owner = std.Thread.getCurrentId(),
    };
    l.installPressure();
}

const has_kqueue = backends.Kqueue != void;

fn initUring(gpa: Allocator, options: Options) InitError!backends.Backend {
    if (builtin.target.os.tag != .linux) return error.BackendUnavailable;
    const usual = options.usual_ops orelse options.max_ops;
    const entries = options.submission_entries orelse ringEntries(usual);
    const engine = try gpa.create(backends.Uring);
    errdefer gpa.destroy(engine);
    engine.* = backends.Uring.init(gpa, .{
        .entries = entries,
        // The kernel takes at most 65,536; completions beyond the
        // queue's size wait in the kernel (none is dropped).
        .completions = std.math.ceilPowerOfTwoAssert(u32, std.math.clamp(usual, 2 * @as(u32, entries), 1 << 16)),
        .off = @bitCast(options.uring_off),
        .disabled = options.owner == .adopter,
        .sqpoll = options.sqpoll,
        .zero_copy_min = options.zero_copy_min,
        .registered_pools = options.registered_pools,
        .pending_bound = options.max_ops,
        .kept = options.kept,
    }) catch |err| return switch (err) {
        error.BackendUnavailable => error.BackendUnavailable,
        error.SystemResources => error.SystemResources,
        error.Unexpected => error.Unexpected,
        error.OutOfMemory => error.OutOfMemory,
    };
    return .{ .io_uring = engine };
}

fn initEpoll(gpa: Allocator, options: Options) InitError!backends.Backend {
    if (backends.Epoll == void) return error.BackendUnavailable;
    const engine = try gpa.create(backends.Epoll);
    errdefer gpa.destroy(engine);
    engine.* = try .init(gpa, options.max_ops);
    return .{ .epoll = engine };
}

fn initKqueue(gpa: Allocator, options: Options) InitError!backends.Backend {
    if (!has_kqueue) return error.BackendUnavailable;
    const engine = try gpa.create(backends.Kqueue);
    errdefer gpa.destroy(engine);
    engine.* = try .init(gpa, options.max_ops);
    return .{ .kqueue = engine };
}

fn iocpBackend(gpa: Allocator, options: Options) InitError!backends.Backend {
    // Batch operations in flight, at most 65,536 (as io_uring's completion
    // queue): beyond, a batch operation fails as out of resources.
    const engine = try gpa.create(backends.Iocp);
    errdefer gpa.destroy(engine);
    engine.* = try .init(gpa, .{ .port = options.port, .slots = @min(options.max_ops, 1 << 16) });
    return .{ .iocp = engine };
}

/// The calling thread becomes the loop's owner. For a loop built with
/// `owner = .adopter`, once, on the thread that will run it.
pub fn adopt(l: *Loop) void {
    l.installPressure();
    l.owner = std.Thread.getCurrentId();
    switch (l.backend) {
        .io_uring => |u| if (builtin.target.os.tag == .linux) u.enable(),
        // A poller serves whichever thread waits on it.
        .epoll, .kqueue, .iocp, .custom => {},
    }
}

pub fn deinit(l: *Loop) void {
    assert(l.in_flight == 0, "l.in_flight == 0");
    l.backend.deinit(l.gpa);
    l.* = undefined;
}

fn ringEntries(ops: u32) u16 {
    return @intCast(std.math.ceilPowerOfTwoAssert(u32, std.math.clamp(ops, 8, 4096)));
}

/// The kernel mechanism under this loop; null for a test's own backend.
pub fn kind(l: *const Loop) ?backends.Kind {
    return l.backend.kind();
}

/// Queued for the next `run`; never blocks. A timer goes on the loop's
/// wheel, which has room for every one, or, on the `real` and `boot`
/// clocks, the kernel's absolute timers. A timer on the wheel that a callback
/// submits for a time already passed fires when the loop next looks at its
/// timers, not in the look under way, so a callback that always submits its
/// timer again does not keep `run` from returning. A `close` or an `abort` is
/// taken also where the loop has `max_ops` operations, as it ends some of
/// them. An operation that completes at once (a zero-length read or write; on
/// epoll and kqueue, a call the descriptor is ready for) is delivered by the
/// next `run` like any other. A descriptor an operation names is the loop's
/// until it is closed through a `close` operation or announced with
/// `closing`; closed any other way and its number taken by another, an
/// operation on the new descriptor waits forever.
pub fn submit(l: *Loop, o: *Op) SubmitError!void {
    if (!try l.start(o)) return;
    l.in_flight += 1;
    o.backend.state.move(.finish);
    l.ready.push(o);
}

/// As `submit`, but an operation that completes at once is not queued:
/// this returns true, `o.backend.result` is set, and nothing is delivered for it.
/// A host that runs its own tasks saves a trip through its scheduler.
pub fn start(l: *Loop, o: *Op) SubmitError!bool {
    l.installPressure();
    l.assertOwner();
    assert(o.backend.state.current() == .idle, "o.backend.state.current() == .idle");
    o.backend.state = .{};
    switch (o.backend.kind) {
        .timer => |deadline| if (l.backend.kind() == null or (deadline.clock != .real and deadline.clock != .boot)) {
            o.backend.state.move(.arm);
            l.wheel.arm(&o.backend.state.storage.node, l.deadlineTick(deadline));
            l.in_flight += 1;
            return false;
        },
        .io => |*operation| if (empty(operation)) |result| {
            o.backend.result = .{ .io = result };
            return true;
        },
        .read_at => |r| if (r.buffer.len == 0) {
            o.backend.result = .{ .read_at = 0 };
            return true;
        },
        .write_at => |w| if (w.bytes.len == 0) {
            o.backend.result = .{ .write_at = 0 };
            return true;
        },
        else => {},
    }
    switch (o.backend.kind) {
        // What ends operations is never refused for their number.
        .close, .abort => {},
        else => if (l.full()) return error.QueueFull,
    }
    o.backend.state.storage = .{ .scratch = undefined };
    o.backend.state.move(.hand);
    const done = l.backend.submit(&o.backend) catch |err| {
        o.backend.state.move(.back);
        return err;
    };
    if (done) {
        o.backend.state.move(.back);
        return true;
    }
    l.in_flight += 1;
    return false;
}

/// Private: whether the backend has as many operations as it may, the
/// wheel's timers, which are not its, left out.
pub fn full(l: *const Loop) bool {
    return l.in_flight - l.wheel.count >= l.max_ops;
}

/// Before `fd` is closed other than by a `close` operation: every loop in
/// the process forgets what it knew of it. A readiness backend keeps a
/// descriptor registered across waits, and the kernel drops that
/// registration when the descriptor closes; were the number to come back
/// for another file unannounced, a loop would wait on a registration that
/// is gone. Nothing to do on io_uring. A descriptor the runtime does I/O on is the
/// runtime's: a close that is neither through its `Io` nor announced here is
/// the caller's bug, and an operation on the descriptor that takes the
/// number next waits forever. A `wait` registers its descriptor afresh each
/// time, so a descriptor the caller holds and waits on is not bound by it.
pub fn closing(fd: Io.File.Handle) void {
    if (builtin.target.os.tag == .windows) return;
    backends.readiness.forget(fd);
}

/// Asks the kernel to end `o`. Its completion still arrives: `Canceled`,
/// or its result if it won. A timer on the wheel completes at once, inside
/// this call, from another operation's callback too.
pub fn cancel(l: *Loop, o: *Op) void {
    l.assertOwner();
    switch (o.backend.state.current()) {
        .idle, .done => {},
        .timer => {
            l.wheel.disarm(&o.backend.state.storage.node);
            o.backend.state.canceled = true;
            o.backend.result = .{ .timer = error.Canceled };
            l.deliver(o);
        },
        .kernel => @call(.never_inline, cancelKernel, .{ l, o }),
    }
}

// Keep backend dispatch out of the wheel's cancellation path.
fn cancelKernel(l: *Loop, o: *Op) void {
    if (o.backend.state.canceled) return;
    o.backend.state.canceled = true;
    if (l.backend.cancel(&o.backend)) {
        o.backend.state.move(.complete);
        l.ready.push(o);
    }
}

/// Delivers completions (callbacks run, or queued for `reap`) as `mode`
/// allows and returns how many.
pub fn run(l: *Loop, mode: RunMode) RunError!u32 {
    l.installPressure();
    l.assertOwner();
    var delivered: u32 = 0;
    const deadline: ?clocks.Awake = switch (mode) {
        .until, .within => |t| l.awakeAt(t),
        else => null,
    };
    while (true) {
        delivered += l.deliverReady();
        delivered += l.expire();
        const wait: backends.Wait = switch (mode) {
            .nowait => .nowait,
            .once => if (delivered > 0) .nowait else l.waitFor(null),
            .within => if (delivered > 0) .nowait else l.waitFor(deadline),
            .until => l.waitFor(deadline),
        };
        var counted: Counted = .{ .loop = l };
        try l.backend.poll(wait, &counted);
        delivered += counted.count;
        delivered += l.expire();
        delivered += l.deliverReady();
        const woken = l.woken.take(.acq_rel);
        switch (mode) {
            .nowait => return delivered,
            .once => if (delivered > 0 or woken) return delivered,
            .within => if (delivered > 0 or woken or l.clock.awake().compare(deadline.?) != .lt) return delivered,
            .until => if (woken or l.clock.awake().compare(deadline.?) != .lt) return delivered,
        }
    }
}

/// Callback-less completions, oldest first, for the host's own scheduler.
pub fn reap(l: *Loop, out: []*Op) []*Op {
    l.assertOwner();
    var n: usize = 0;
    while (n < out.len) : (n += 1) {
        const o = l.reaped.pop() orelse break;
        o.backend.state.move(.reap);
        out[n] = o;
    }
    return out[0..n];
}

/// Readable when `run(.nowait)` has work, and no longer once it has taken
/// it: io_uring an eventfd the ring signals and `run` clears, epoll and
/// kqueue their own descriptor. For a host's epoll, GLib or CFRunLoop, which
/// only waits on it.
pub fn backendHandle(l: *Loop) error{ Unsupported, SystemResources, Unexpected }!Io.File.Handle {
    return try l.backend.handle() orelse error.Unsupported;
}

/// Whether operations or timers are in the loop: completions will come.
pub fn waiting(l: *const Loop) bool {
    return l.in_flight != 0 or l.wheel.count != 0;
}

/// The longest a host may wait before calling `run(.nowait)`; null when
/// no timer is armed and nothing is ready. Zero while the kernel has not
/// been handed an operation submitted since the loop last asked it, as by a
/// callback: only a `run` does that, and until then `backendHandle` says
/// nothing of the operation. Zero as well before io_uring's first `run`, which
/// has the ring listen for a `wake`.
pub fn nextTimeout(l: *const Loop) ?Io.Duration {
    if (l.ready.head != null or l.backend.hasCompletions() or l.backend.hasUnsent()) return .zero;
    const next = l.wheel.next() orelse return null;
    const left = l.clock.awake().durationTo(clocks.awakeAt(next)) catch return .zero; // a timer already due is zero away
    return left.toIoDuration();
}

/// From any thread: makes `backendHandle` readable and returns a waiting
/// `run`.
pub fn wake(l: *Loop) void {
    _ = l.woken.raise(.acq_rel);
    l.backend.wake();
}

/// Windows: one entry a host took from its completion port (laid out as
/// `OVERLAPPED_ENTRY`).
pub const PortEntry = if (builtin.target.os.tag == .windows) backends.Iocp.Entry else void;

/// The completion key of reactor's entries, on any port: Windows', which
/// alone has completion ports; elsewhere `error.Unsupported`.
pub fn completionKey() error{Unsupported}!usize {
    if (builtin.target.os.tag != .windows) return error.Unsupported;
    return backends.Iocp.key();
}

/// Windows, with `Options.port`: delivers the completions in `entries`, Job
/// notifications included. Pass every entry from the shared port;
/// entries belonging to the host are ignored. Delivers them as
/// `run` would (callbacks run, or queued for `reap`). Returns how many.
pub fn complete(l: *Loop, entries: []const PortEntry) u32 {
    l.assertOwner();
    var counted: Counted = .{ .loop = l };
    switch (l.backend) {
        .iocp => |b| if (builtin.target.os.tag == .windows) b.complete(entries, &counted),
        .io_uring, .epoll, .kqueue, .custom => {},
    }
    return counted.count + l.deliverReady();
}

// The loop's own.

fn assertOwner(l: *const Loop) void {
    if (builtin.optimize == .debug) assert(l.owner == std.Thread.getCurrentId(), "l.owner == std.Thread.getCurrentId()");
}

/// The result of an operation that moves no bytes, which needs no
/// syscall; null for one that does.
fn empty(operation: *const Io.Operation) ?Io.Cancelable!Io.Operation.Result {
    switch (operation.*) {
        .file_read_streaming => |o| if (total(o.data) == 0) return .{ .file_read_streaming = 0 },
        .file_write_streaming => |o| if (o.header.len == 0 and writeTotal(o.data, o.splat) == 0) return .{ .file_write_streaming = 0 },
        .net_write => |o| if (o.header.len == 0 and o.control.len == 0 and writeTotal(o.data, o.splat) == 0) return .{ .net_write = 0 },
        else => {},
    }
    return null;
}

fn total(data: []const []u8) usize {
    var n: usize = 0;
    for (data) |d| n += d.len;
    return n;
}

fn writeTotal(data: []const []const u8, splat: usize) usize {
    if (data.len == 0) return 0;
    var n: usize = 0;
    for (data[0 .. data.len - 1]) |d| n += d.len;
    return n + data[data.len - 1].len * splat;
}

/// A timestamp on any clock as a point on the loop's awake timeline.
fn awakeAt(l: *const Loop, t: Io.Clock.Timestamp) clocks.Awake {
    if (t.clock == .awake) return clocks.awakeOf(t.raw);
    return clocks.carried(t.raw, l.clock.now(t.clock), l.clock.now(.awake));
}

/// The wheel tick a timer for `t` fires at, never earlier than `t`.
fn deadlineTick(l: *const Loop, t: Io.Clock.Timestamp) clocks.Tick {
    return clocks.tickUp(l.awakeAt(t));
}

fn waitFor(l: *const Loop, deadline: ?clocks.Awake) backends.Wait {
    if (l.ready.head != null) return .nowait;
    const timer: ?clocks.Awake = if (l.wheel.count == 0) null else if (l.wheel.next()) |tick| clocks.awakeAt(tick) else null;
    const until: clocks.Awake = if (timer) |t| (if (deadline) |d| earlier(t, d) else t) else deadline orelse return .forever;
    const left = l.clock.awake().durationTo(until) catch return .nowait; // already past: no wait
    return if (left.eql(.fromRaw(0))) .nowait else .{ .up_to = left };
}

fn earlier(a: clocks.Awake, b: clocks.Awake) clocks.Awake {
    return if (a.compare(b) == .gt) b else a;
}

fn expire(l: *Loop) u32 {
    // No timer armed: no clock to read.
    if (l.wheel.count == 0) return 0;
    var fired: Fired = .{ .loop = l };
    l.wheel.advance(l.clock.ticks(), &fired);
    return fired.count;
}

fn deliverReady(l: *Loop) u32 {
    var n: u32 = 0;
    // Only what is queued now: a callback that queues more waits a turn.
    var batch = l.ready;
    l.ready = .{};
    while (batch.pop()) |o| {
        l.deliver(o);
        n += 1;
    }
    return n;
}

/// The completion reaches its owner: a callback now, or the reap queue.
fn deliver(l: *Loop, o: *Op) void {
    l.in_flight -= 1;
    if (o.completion) |c| {
        o.backend.state.move(.deliver);
        c.run(c, l, o);
    } else {
        o.backend.state.move(.keep);
        l.reaped.push(o);
    }
}

/// The sink a backend's poll delivers to.
const Counted = struct {
    loop: *Loop,
    count: u32 = 0,

    pub fn notified(c: *Counted) void {
        c.count += 1;
    }

    pub fn complete(c: *Counted, o: *op.Op) void {
        c.count += 1;
        c.loop.deliver(Op.of(o));
    }

    pub fn completePending(c: *Counted, token: backends.pending.Token, outcome: backends.pending.Outcome) void {
        c.count += 1;
        c.loop.in_flight -= 1;
        const sink = c.loop.batch_sink.?;
        sink.complete(sink.context, token, outcome);
    }
};

/// The sink the wheel fires timers into.
const Fired = struct {
    loop: *Loop,
    count: u32 = 0,

    pub fn fire(f: *Fired, node: *Wheel.Node) void {
        const storage: *op.State.Storage = @alignCast(@fieldParentPtr("node", node)); // safe: the timer owns this union's node
        const state: *op.State = @alignCast(@fieldParentPtr("storage", storage)); // safe: the storage belongs to the operation's state
        const half: *op.Op = @alignCast(@fieldParentPtr("state", state)); // safe: the state is a field of an operation
        const o = Op.of(half);
        o.backend.result = .{ .timer = {} };
        f.count += 1;
        f.loop.deliver(o);
    }
};

/// Backend pressure can release kernel references during submission, but
/// user callbacks remain owned by run's ready queue.
fn installPressure(l: *Loop) void {
    if (comptime builtin.target.os.tag == .linux) if (l.backend == .io_uring) {
        const engine = l.backend.io_uring;
        engine.pressure = &l.pressure;
    };
}
const Pressure = struct {
    loop: *Loop,
    fn dispatch(p: *backends.Uring.Pressure, cqe: std.os.linux.io_uring_cqe) void {
        const loop: *Loop = @alignCast(@fieldParentPtr("pressure", p)); // safe: the field belongs to this record
        var sink: Pressure = .{ .loop = loop };
        loop.backend.io_uring.complete(cqe, &sink);
    }
    pub fn complete(p: *Pressure, o: *op.Op) void {
        o.state.move(.complete);
        p.loop.ready.push(Op.of(o));
    }
    pub fn completePending(p: *Pressure, token: backends.pending.Token, outcome: backends.pending.Outcome) void {
        p.loop.in_flight -= 1;
        const sink = p.loop.batch_sink.?;
        sink.complete(sink.context, token, outcome);
        p.notified();
    }
    pub fn notified(p: *Pressure) void {
        _ = p.loop.woken.raise(.acq_rel);
    }
};
