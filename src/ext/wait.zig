//! Waits on kernel objects over any `Io`: descriptors readable or
//! writable, a process ending, a Windows object, a `Wake`.
//!
//! On a runtime's task, whatever `Io` it waits through (the runtime, a
//! layer over it, another `Io`), every member that is a descriptor is a
//! readiness operation of the task's own loop, so the wait is a cancelation
//! point, costs no thread, and never holds the task's processor from its
//! other tasks. Windows objects use native wait completion packets.
//! A process on a system with no descriptor for it goes to the runtime's
//! `wait` lane. Any other `Io` waits on the calling thread, through
//! its concurrent batch where it has one and every member is a descriptor;
//! on Windows in the driver where every member is a socket; else in slices
//! of `slice` so a cancel is seen between them.
const builtin = @import("builtin");
const std = @import("std");
const assert = aegis.assert.invariant;
const Io = std.Io;
const aegis = @import("aegis");
const clock = @import("../clock.zig");
const windows = std.os.windows;

const backend = @import("../backend.zig");
const Loop = @import("../Loop.zig");
const Scheduler = @import("../Scheduler.zig");
const perform = @import("../ops/perform.zig");
const readiness = @import("../ops/readiness.zig");
const lane_call = @import("../ops/lane_call.zig");
const poll = @import("../sys/poll.zig");
const process = @import("../sys/process.zig");
const win32 = @import("../sys/win32.zig");
const native = @import("native.zig");
const Process = @import("Process.zig");
const Notify = @import("../sys/Notify.zig");
const Overlapped = @import("Overlapped.zig");
const seam = @import("seam");
const raw = @import("../sys/raw.zig");

const is_windows = builtin.target.os.tag == .windows;

/// A wake-up any thread can send to a task waiting on it: a member of a
/// `waitAny` set beside descriptors, a process, a job. It stays set until
/// the wait that reports it, which clears it; a signal while nobody waits
/// is kept for the next wait. Any `Io`: under a hooked one (`reactor.testing`,
/// a simulation's) it is a word of memory that `Io`'s futex waits on, and no
/// kernel object, since that `Io`'s waits are not the system's. A wake is
/// waited on under the `Io` it was made under, or one over the same system.
pub const Wake = struct {
    /// What a signal sets; not to be touched.
    signaled: Signaled,

    /// How a wake is signaled: a kernel object, or a word under a hooked `Io`.
    pub const Signaled = union(enum) {
        /// The kernel object waits include.
        system: Notify,
        /// Under a hooked `Io`: the word its futex waits on, and that `Io`,
        /// which a signal wakes the word's waiters through.
        hooked: Hooked,
    };

    /// A wake under a hooked `Io`: the word its futex waits on, and that `Io`.
    pub const Hooked = struct {
        io: Io,
        word: aegis.Atomic(Word) = .init(.clear),
    };

    /// Whether a hooked wake is set.
    pub const Word = enum(u32) { clear, set };

    pub const InitError = Notify.OpenError;

    pub fn init(io: Io) InitError!Wake {
        if (seam.hookOf(io) != null) return .{ .signaled = .{ .hooked = .{ .io = io } } };
        return .{ .signaled = .{ .system = try .open() } };
    }

    /// Once nothing waits on it.
    pub fn deinit(w: *Wake, io: Io) void {
        switch (w.signaled) {
            .system => |n| n.close(io),
            .hooked => {},
        }
        w.* = undefined;
    }

    pub const WaitError = error{Timeout} || Io.Cancelable;

    /// Waits until it is signaled, clearing the signal, or `timeout` passes.
    /// Any `Io`: on a runtime's task an operation of its loop, elsewhere a
    /// wait on the calling thread that a cancel ends. A wake is a member every
    /// wait takes, so nothing about it is unsupported; a failure of the system
    /// that no wait expects ends the wait as a signal would, which a caller
    /// that waits in a loop takes as a spurious wake, as with a futex.
    pub fn wait(w: *Wake, io: Io, timeout: Io.Timeout) Wake.WaitError!void {
        waitOne(io, .{ .wake = w }, timeout) catch |err| switch (err) {
            error.Timeout => return error.Timeout,
            error.Canceled => return error.Canceled,
            error.Unsupported => unreachable, // unreachable: a wake is a descriptor or an object, which every wait takes
            error.Unexpected => {},
        };
    }

    /// From any thread: the next wait that includes it returns it.
    pub fn signal(w: *Wake) void {
        switch (w.signaled) {
            .system => |n| n.set(),
            .hooked => |*h| {
                h.word.store(.set, .release);
                h.word.wake(h.io, std.math.maxInt(u32));
            },
        }
    }

    /// The kernel object a signal sets, for a program with a wait loop of its own
    /// (`poll` for readability on POSIX, a wait on the handle on Windows). A wait
    /// of reactor's clears the signal it reports; a program that waits on this
    /// itself calls `clear`. Null for a wake made under a hooked `Io`, which
    /// has no kernel object.
    pub fn handle(w: *const Wake) ?Io.File.Handle {
        return switch (w.signaled) {
            .system => |n| n.handle,
            .hooked => null,
        };
    }

    /// Clears a signal that a wait outside reactor saw.
    pub fn clear(w: *Wake) void {
        switch (w.signaled) {
            .system => |n| n.clear(),
            .hooked => |*h| h.word.store(.clear, .release),
        }
    }

    /// Whether it is signaled, without waiting or clearing it.
    fn isSet(w: *const Wake) bool {
        return switch (w.signaled) {
            .system => |n| n.isSet(),
            .hooked => |*h| h.word.load(.acquire) == .set,
        };
    }

    /// The kernel object of a wake made over the system.
    fn object(w: *const Wake) Io.File.Handle {
        return switch (w.signaled) {
            .system => |n| n.handle,
            .hooked => unreachable, // unreachable: a hooked wake is waited on under its hooked Io, which `waitAny` routes before a kernel wait
        };
    }
};

const waitOne = wait;

/// The most members one wait takes.
pub const max = 64;

/// Whether this system can report a priority event: `poll` says `POLLPRI`.
pub const has_priority = switch (builtin.target.os.tag) {
    .windows, .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => false,
    else => true,
};

/// How long one wait on the calling thread lasts before it looks for a
/// cancel, on an `Io` that is not a runtime.
pub const slice: poll.Millis = .fromRaw(5);

pub const Waitable = union(enum) {
    /// A descriptor or socket has data, end of file, or an error (inotify,
    /// kqueue, pipes, eventfd).
    readable: Io.File.Handle,
    writable: Io.File.Handle,
    /// A priority event, which `poll` reports as `POLLPRI`: urgent data on
    /// a stream socket, a change of a `cgroup.events` or sysfs attribute
    /// file (read it, then wait: a change after that read is not lost).
    /// A runtime waits for it on the task's loop on io_uring and epoll, and
    /// on the `wait` lane under kqueue, which has no filter for it. Windows
    /// has no such event and Darwin's `poll` cannot report it (its urgent
    /// data is seen through `select` alone): a wait there is `Unsupported`.
    priority: Io.File.Handle,
    /// A process has ended. It is not reaped.
    process: *const Process,
    /// Windows: any waitable object (event, process, thread, timer).
    object: if (is_windows) windows.HANDLE else noreturn,
    /// Windows: an `Overlapped` call has ended; `take` what it
    /// ended with.
    overlapped: if (is_windows) *const Overlapped else noreturn,
    /// Set by `Wake.signal`; the wait that reports it clears it.
    wake: *Wake,

    /// `Unsupported`: readiness asked of a Windows handle that is not a
    /// socket, a priority event where `has_priority` is false, or a
    /// descriptor the loop cannot watch and `poll` does not report ready.
    /// A process, a Windows object and a `Wake` are waited on everywhere,
    /// and a wait with no room in its loop waits on the `wait` lane, so
    /// `Unexpected` is a failure no wait expects.
    /// Under a hooked `Io` every member but a wake is `Unsupported`: none is
    /// a handle of that `Io`'s.
    pub const Error = error{ Unsupported, Unexpected };
};

/// What a wait can fail with. `Timeout`: the time passed with nothing ready.
pub const WaitError = Waitable.Error || error{Timeout} || Io.Cancelable;

/// Waits until `what` is ready, or `timeout` passes.
pub fn wait(io: Io, what: Waitable, timeout: Io.Timeout) WaitError!void {
    _ = try waitAny(io, &.{what}, timeout);
}

/// The lowest index of a member that is ready, waiting until one is or
/// `timeout` passes. At most `max` members. Under a hooked `Io`
/// (`reactor.testing`) a wake is waited on through that `Io`'s futex, and
/// any other member is `Unsupported`: none is a handle of that `Io`'s.
pub fn waitAny(io: Io, set: []const Waitable, asked: Io.Timeout) WaitError!usize {
    const timeout = aegis.units.clampTimeout(asked);
    assert(set.len > 0, "set.len > 0");
    assert(set.len <= max, "set.len <= max");
    // A canceled task gets Canceled whether or not a member is ready, as std's operations
    // do (Threaded's `Syscall.start`): a loop on a set that stays ready is still canceled.
    try io.checkCancel();
    const index = if (seam.hookOf(io) != null) try hooked(io, set, timeout) else index: {
        for (set) |m| if (m == .wake) assert(m.wake.signaled == .system, "a wake made under a hooked Io is waited on under it");
        break :index try waitFirst(io, set, timeout);
    };
    switch (set[index]) {
        .wake => |w| w.clear(),
        else => {},
    }
    return index;
}

/// A wait under a hooked `Io` (`reactor.testing`), whose handles are not the
/// system's, so nothing here asks the system: a wake is a word that `Io`'s
/// futex waits on. Readiness of a handle, a process, a priority event and a
/// Windows object or call have no operation of an `Io` (a zero-length read
/// or write is not one: an `Io` may complete it before the handle is
/// ready), and a set with one is `Unsupported`.
fn hooked(io: Io, set: []const Waitable, timeout: Io.Timeout) WaitError!usize {
    for (set) |m| switch (m) {
        .wake => |w| assert(w.signaled == .hooked, "a wake waited on under a hooked Io was made under one"),
        .readable, .writable, .priority, .process, .object, .overlapped => return error.Unsupported,
    };
    const deadline = timeout.toDeadline(io);
    if (set.len == 1) return hookedWake(io, &set[0].wake.signaled.hooked, deadline);
    // Several words: no futex waits on more than one, so between slices.
    while (true) {
        for (set, 0..) |m, i| if (m.wake.isSet()) return i;
        const next = sliceFor(deadline.toDurationFromNow(io)) orelse return error.Timeout;
        try io.sleep(next.toIoDuration(), .awake);
    }
}

/// A wait for one wake under a hooked `Io`, on its futex: the index, 0.
fn hookedWake(io: Io, h: *const Wake.Hooked, deadline: Io.Timeout) WaitError!usize {
    while (h.word.load(.acquire) != .set) {
        if (deadline.toDurationFromNow(io)) |left| if (clock.spent(left.raw)) return error.Timeout;
        try h.word.waitTimeout(io, .clear, deadline);
    }
    return 0;
}

fn waitFirst(io: Io, set: []const Waitable, timeout: Io.Timeout) WaitError!usize {
    const deadline = timeout.toDeadline(io);
    if (!process.is_bsd) return readyFirst(io, set, deadline);
    // A kqueue posts `NOTE_EXIT` as a process leaves, a moment before
    // `waitid` reports it: the wait goes on, for the `SIGCHLD` that follows
    // that member's end, whichever members leave meanwhile.
    var members: [max]Waitable = undefined;
    @memcpy(members[0..set.len], set);
    var leaving: [max]Process = undefined;
    var n: usize = 0;
    defer for (leaving[0..n]) |*p| p.close(io);
    while (true) {
        const index = try readyFirst(io, members[0..set.len], deadline);
        const p = switch (members[index]) {
            .process => |p| p,
            else => return index,
        };
        if (p.watch != .descriptor or process.endedUnreaped(p.id) != .running) return index;
        leaving[n] = .{ .watch = process.exiting(p.id) catch return index, .id = p.id };
        members[index] = .{ .process = &leaving[n] };
        n += 1;
    }
}

/// The lowest index of a member that is ready, as its watch says.
fn readyFirst(io: Io, set: []const Waitable, timeout: Io.Timeout) WaitError!usize {
    if (!has_priority) for (set) |m| if (m == .priority) return error.Unsupported;
    if (timeout.toDurationFromNow(io)) |remaining| if (clock.spent(remaining.raw)) {
        return try once(io, set, poll.look) orelse error.Timeout;
    };
    // A process that had ended when it was opened needs no wait.
    if (!is_windows) for (set, 0..) |m, i| switch (m) {
        .process => |p| if (p.watch == .ended) {
            if (i > 0) if (try once(io, set[0..i], poll.look)) |earlier| return earlier;
            return i;
        },
        else => {},
    };
    // On a runtime's task the wait is its loop's whatever `io` is, a layer
    // over the runtime included: a thread holding a processor never blocks
    // in the system, which would starve the processor's tasks and ring.
    const entered = native.enter();
    const core = native.heldRuntime() orelse {
        native.leave(entered);
        return sliced(io, set, timeout.toDeadline(io));
    };
    defer native.leave(entered);
    var members: [max]Loop.Waitable = undefined;
    if (descriptors(set, &members, core.backendKind())) {
        const p = Scheduler.processor().?;
        const index = readiness.first(members[0..set.len], perform.deadline(p, timeout)) catch |err| return switch (err) {
            error.Canceled => error.Canceled,
            error.Timeout => error.Timeout,
            error.Unsupported => error.Unsupported,
            error.Unexpected => error.Unexpected,
            // No room in the loop: the `wait` lane waits instead.
            error.SystemResources => return lane_call.call(&core.lanes, .wait, &sliced, .{ core.lanes.executor(.wait), set, timeout.toDeadline(io) }),
        };
        if (index > 0) if (try once(io, set[0..index], poll.look)) |earlier| return earlier;
        return index;
    }
    const lane_io = core.lanes.executor(.wait);
    return lane_call.call(&core.lanes, .wait, &sliced, .{ lane_io, set, timeout.toDeadline(io) });
}

/// Each member as a descriptor the loop can wait on; false when one is
/// not, which `kind`, the loop's backend, decides for a priority event.
fn descriptors(set: []const Waitable, out: *[max]Loop.Waitable, kind: ?backend.Kind) bool {
    if (is_windows) {
        // Separate wait packets could consume several auto-reset events or
        // semaphore counts. A kernel wait-any consumes only its winner.
        if (set.len > 1) for (set) |m| if (m == .object) return false;
        for (set, out[0..set.len]) |m, *d| d.* = switch (m) {
            .readable => |h| .{ .readable = h },
            .writable => |h| .{ .writable = h },
            .priority => unreachable, // unreachable: `readyFirst` refused it, as Windows has no priority events
            .process => |p| .{ .object = p.watch },
            .wake => |w| .{ .object = w.object() },
            .object => |h| .{ .object = h },
            .overlapped => |o| .{ .object = o.event },
        };
        return true;
    }
    for (set, out[0..set.len]) |m, *d| d.* = switch (m) {
        .readable => |h| .{ .readable = h },
        .writable => |h| .{ .writable = h },
        .priority => |h| if (kind == .kqueue) return false else .{ .priority = h },
        .process => |p| switch (p.watch) {
            .descriptor => |h| .{ .readable = h },
            .ended, .asking, .exiting => return false,
        },
        .wake => |w| .{ .readable = w.object() },
        .object, .overlapped => return false,
    };
    return true;
}

/// Waits on the calling thread until a member is ready or `deadline`
/// passes: through `io`'s own concurrent batch where every member is a
/// descriptor (`batched`), otherwise in slices between which `io` is asked
/// for a cancel.
fn sliced(io: Io, set: []const Waitable, deadline: Io.Timeout) WaitError!usize {
    if (try once(io, set, poll.look)) |i| return i;
    if (is_windows and socketsAlone(set)) return inDriver(io, set, deadline);
    if (try batched(io, set, deadline)) |i| return i;
    while (true) {
        try io.checkCancel();
        const next = sliceFor(deadline.toDurationFromNow(io)) orelse return error.Timeout;
        if (try once(io, set, next)) |i| return i;
    }
}

/// The longest one batch wait lasts when the caller gave no deadline.
const batch_bound: Io.Clock.Duration = .{ .raw = aegis.units.Duration(.second, u32).fromRaw(3600).toIoDuration(), .clock = .awake };

/// A wait through `io`'s concurrent batch: a zero-length read for each
/// readable member and a zero-length write for each writable one, which an
/// `Io` completes once its descriptor is ready, moving no bytes. `Io.Threaded`
/// waits for them in one `poll` it can interrupt for a cancel, so a blocked
/// wait costs no wake at all where slices cost one every `slice` (2 s
/// blocked: 3 context switches against 341, lookout on reactor, 2026-10-10).
/// Null when it cannot be used, and the caller slices: a member that is not
/// a descriptor (a priority event, a process with no watch descriptor, a
/// Windows object), an `Io` without concurrent batches, or one that
/// completed a member that a look then found not ready (an `Io` whose
/// zero-length operation does not wait for readiness).
fn batched(io: Io, set: []const Waitable, deadline: Io.Timeout) WaitError!?usize {
    if (is_windows) return null;
    var storage: [max]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(storage[0..set.len]);
    for (set, 0..) |m, i| {
        const handle: Io.File.Handle, const write = switch (m) {
            .readable => |h| .{ h, false },
            .writable => |h| .{ h, true },
            .wake => |w| .{ w.object(), false },
            .process => |p| switch (p.watch) {
                .descriptor => |h| .{ h, false },
                else => return null,
            },
            .priority, .object, .overlapped => return null,
        };
        const file: Io.File = .{ .handle = handle, .flags = .{ .nonblocking = false } };
        batch.addAt(@intCast(i), if (write)
            .{ .file_write_streaming = .{ .file = file, .data = &.{""} } }
        else
            .{ .file_read_streaming = .{ .file = file, .data = &.{} } });
    }
    defer batch.cancel(io);
    while (true) {
        // Never `.none`: with one member and no deadline `Io.Threaded`
        // makes the operation at once instead of polling for it.
        const bound: Io.Timeout = switch (deadline) {
            .none => .{ .deadline = .fromNow(io, batch_bound) },
            else => deadline,
        };
        batch.awaitConcurrent(io, bound) catch |err| switch (err) {
            error.Timeout => if (deadline == .none) continue else return error.Timeout,
            error.ConcurrencyUnavailable => return null,
            error.Canceled => return error.Canceled,
        };
        // `Io.Threaded` completes a member only once `poll` said it is
        // ready; another `Io` is asked again by a look, the lowest ready
        // index being the answer either way.
        if (io.vtable.batchAwaitConcurrent == threaded_batch) {
            var lowest: ?usize = null;
            while (batch.next()) |c| lowest = if (lowest) |l| @min(l, c.index) else c.index;
            if (lowest) |i| {
                if (i > 0) if (try once(io, set[0..i], poll.look)) |earlier| return earlier;
                return i;
            }
        }
        return try once(io, set, poll.look);
    }
}

const threaded_batch = Io.Threaded.global_single_threaded.io().vtable.batchAwaitConcurrent;

/// The next slice's length for what is `left` of a deadline (null: no
/// deadline): at most `slice`, rounded up to a millisecond; null once it
/// has passed.
pub fn sliceFor(left: ?Io.Clock.Duration) ?poll.Millis {
    const remaining = left orelse return slice;
    if (clock.spent(remaining.raw)) return null;
    // Beyond what a u32 of milliseconds holds is far past one slice.
    const ms = poll.Millis.fromIoDuration(remaining.raw, .up) catch return slice;
    return if (ms.compare(slice) == .gt) slice else ms;
}

/// One wait of at most `limit`: the ready member, or null.
fn once(io: Io, set: []const Waitable, limit: poll.Millis) WaitError!?usize {
    if (is_windows) return onceWindows(io, set, limit);
    var entries: [max]poll.Entry = undefined;
    var map: [max]usize = undefined;
    var n: usize = 0;
    var ended: ?usize = null;
    for (set, 0..) |m, i| {
        const entry: poll.Entry = switch (m) {
            .readable => |h| .{ .handle = h, .interest = .readable },
            .writable => |h| .{ .handle = h, .interest = .writable },
            .priority => |h| .{ .handle = h, .interest = .priority },
            .process => |p| switch (p.watch) {
                .descriptor => |h| .{ .handle = h, .interest = .readable },
                .ended => {
                    ended = i;
                    break;
                },
                .asking => {
                    if (process.endedUnreaped(p.id) != .running) {
                        ended = i;
                        break;
                    }
                    continue;
                },
                // Asked first; if it runs still, the kqueue's `SIGCHLD` says
                // when to ask again.
                .exiting => |h| if (process.endedUnreaped(p.id) != .running) {
                    ended = i;
                    break;
                } else .{ .handle = h, .interest = .readable },
            },
            .wake => |w| .{ .handle = w.object(), .interest = .readable },
            .object, .overlapped => unreachable, // unreachable: Windows' alone, which waits in `onceWindows`
        };
        entries[n] = entry;
        map[n] = i;
        n += 1;
    }
    if (n == 0) {
        if (ended) |i| return i;
        // Nothing to wait on but processes asked about: wait the slice.
        try io.sleep(limit.toIoDuration(), .awake);
        return null;
    }
    var ready = poll.descriptors(entries[0..n], if (ended != null) poll.look else limit) catch |err| return if (ended) |i| i else short(io, err, limit);
    // A `SIGCHLD` is some child's: when it is not this one's, take it and
    // look again for the others.
    while (ready) |r| {
        const queue = switch (set[map[r]]) {
            .process => |p| switch (p.watch) {
                .exiting => |h| if (process.endedUnreaped(p.id) == .running) h else break,
                else => break,
            },
            else => break,
        };
        process.drain(queue);
        ready = poll.descriptors(entries[0..n], poll.look) catch |err| return if (ended) |i| i else short(io, err, poll.look);
    }
    return if (ready) |r| map[r] else ended;
}

fn onceWindows(io: Io, set: []const Waitable, limit: poll.Millis) WaitError!?usize {
    raw.check("WaitForSingleObject");
    var handles: [max]windows.HANDLE = undefined;
    var map: [max]usize = undefined;
    var n: usize = 0;
    var sockets = false;
    for (set, 0..) |m, i| switch (m) {
        .readable, .writable => sockets = true,
        .priority => unreachable, // unreachable: `readyFirst` refused it, as Windows has no priority events
        .process => |p| {
            handles[n] = p.watch;
            map[n] = i;
            n += 1;
        },
        .overlapped => |o| {
            handles[n] = o.event;
            map[n] = i;
            n += 1;
        },
        .object => |h| {
            handles[n] = h;
            map[n] = i;
            n += 1;
        },
        .wake => |w| {
            handles[n] = w.object();
            map[n] = i;
            n += 1;
        },
    };
    if (sockets) for (set, 0..) |m, i| switch (m) {
        .readable, .writable => if (try socketsReady(io, set[i..][0..1], poll.look)) |_| return i,
        .priority => unreachable, // unreachable: `readyFirst` refused it, as Windows has no priority events
        .process => |p| if (win32.WaitForSingleObject(p.watch, 0) == win32.wait_object_0) return i,
        .object => |h| if (win32.WaitForSingleObject(h, 0) == win32.wait_object_0) return i,
        .overlapped => |o| if (win32.WaitForSingleObject(o.event, 0) == win32.wait_object_0) return i,
        .wake => |w| if (win32.WaitForSingleObject(w.object(), 0) == win32.wait_object_0) return i,
    };
    // Sockets alone: the wait for them is the driver's (`inDriver`).
    if (n == 0) return null;
    const sooner: poll.Millis = .fromRaw(1);
    const ready = poll.objects(handles[0..n], if (sockets and limit.compare(sooner) == .gt) sooner else limit) catch return error.Unexpected;
    return if (ready) |r| map[r] else null;
}

/// Whether every member is a socket's readiness.
fn socketsAlone(set: []const Waitable) bool {
    return for (set) |m| {
        if (m != .readable and m != .writable) break false;
    } else true;
}

/// A wait for Windows sockets alone, off a runtime: the driver's, so bytes
/// end it as they come, and a cancel too, where a sleep between looks lasts
/// to the system's next tick (15.6 ms) whatever comes meanwhile.
fn inDriver(io: Io, set: []const Waitable, deadline: Io.Timeout) WaitError!usize {
    while (true) {
        try io.checkCancel();
        const left = if (deadline.toDurationFromNow(io)) |left| wait: {
            if (clock.spent(left.raw)) return error.Timeout;
            // Past what this counts is far past any wait; it is asked again.
            break :wait poll.Millis.fromIoDuration(left.raw, .up) catch poll.Millis.fromRaw(std.math.maxInt(u32));
        } else null;
        if (try socketsReady(io, set, left)) |i| return i;
    }
}

/// `ms` from now, as the driver takes it: below zero, in 100 ns units.
fn relative(ms: poll.Millis) i64 {
    return -@as(i64, @intCast(clock.hectoNanoseconds(ms.convert(.nanosecond, u64, .exact)))); // safe: 2^32 ms are below 2^63 of them
}

/// The first of `set`, Windows sockets alone, that is ready within `limit`
/// (null: none): AFD's own poll.
fn socketsReady(io: Io, set: []const Waitable, limit: ?poll.Millis) WaitError!?usize {
    raw.check("AFD poll");
    var info: win32.AfdPollInfo(max) = .{ .Timeout = if (limit) |ms| relative(ms) else std.math.maxInt(i64) };
    for (set) |m| {
        const socket, const events = polled(m);
        // One asked for twice is given to the driver once, for both.
        for (info.sockets()) |*s| {
            if (s.Handle != socket) continue;
            s.Events |= events;
            break;
        } else {
            info.NumberOfHandles += 1;
            info.sockets()[info.NumberOfHandles - 1] = .{ .Handle = socket, .Events = events };
        }
    }
    const result = try io.operate(.{ .device_io_control = .{
        .file = .{ .handle = info.Handles[0].Handle, .flags = .{ .nonblocking = true } },
        .code = windows.IOCTL.AFD.POLL,
        .in = info.bytes(),
        .out = info.bytes(),
    } });
    switch (result.device_io_control.u.Status) {
        .SUCCESS => {},
        .TIMEOUT => return null,
        .INVALID_HANDLE => return error.Unsupported,
        else => return error.Unexpected,
    }
    for (set, 0..) |m, i| {
        const socket, const events = polled(m);
        for (info.sockets()) |s| if (s.Handle == socket and s.Events & events != 0) return i;
    }
    return null;
}

/// What the driver is asked of a socket's member: the socket, its events.
fn polled(m: Waitable) struct { windows.HANDLE, windows.ULONG } {
    const events = win32.afd_poll;
    return switch (m) {
        .readable => |h| .{ h, events.receive | events.disconnect | events.abort | events.accept | events.local_close },
        .writable => |h| .{ h, events.send | events.abort | events.connect_fail | events.local_close },
        .priority, .process, .object, .overlapped, .wake => unreachable, // unreachable: asked for sockets alone
    };
}

/// A look the system had no memory for this time: nothing is ready yet,
/// and the slice passes as a wait would have, so the wait goes on.
fn short(io: Io, err: poll.Error, limit: poll.Millis) WaitError!?usize {
    switch (err) {
        error.SystemResources => {
            try io.sleep(limit.toIoDuration(), .awake);
            return null;
        },
        error.Unexpected => return error.Unexpected,
    }
}
