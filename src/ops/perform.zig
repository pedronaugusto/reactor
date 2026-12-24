//! A task waiting on one loop operation: submitted on the processor the
//! task runs on, completed there, and cancelled there; or not waiting at
//! all, when the loop makes the operation at once. A cancel from
//! another thread becomes a message to that processor, which asks its own
//! kernel queue; the operation's completion still decides the outcome, so
//! an operation that finished first keeps its result. A deadline is a
//! timer on the same processor that asks the kernel to end the operation
//! the same way.
const std = @import("std");
const aegis = @import("aegis");
const builtin = @import("builtin");
const assert = aegis.assert.invariant;
const Io = std.Io;

const Loop = @import("../Loop.zig");
const loop_internal = @import("../loop/internal.zig");
const timers = @import("../backend/op.zig");
const Task = @import("../scheduler/Task.zig");
const Processor = @import("../Scheduler.zig").Processor;
const Scheduler = @import("../Scheduler.zig");

pub const Error = error{ Canceled, Timeout, SystemResources };

pub const Options = struct {
    /// A cancel request ends the wait.
    cancelable: bool = true,
    /// The operation is ended here, and `run` returns `Timeout`, unless it
    /// completed first.
    deadline: ?Io.Clock.Timestamp = null,
};

const Waiter = struct {
    hook: Task.Hook = .{ .cancel = cancelHook },
    completion: Loop.Completion = .{ .run = done },
    message: Scheduler.CancelMessage,
    task: *Task,
    processor: *Processor,
    o: *Loop.Op,
    /// Set on the processor when this task's cancel ended the operation.
    requested: bool = false,
    timed_out: bool = false,
    deadline: Deadline = .{ .fire = expired },

    fn cancelHook(hook: *Task.Hook, _: *Task) void {
        const w: *Waiter = @alignCast(@fieldParentPtr("hook", hook)); // safe: the field belongs to this record
        if (Scheduler.processor() == w.processor) {
            w.requested = true;
            w.processor.loop.cancel(w.o);
        } else {
            w.processor.pushCancel(&w.message);
        }
    }

    fn done(c: *Loop.Completion, l: *Loop, o: *Loop.Op) void {
        _ = l;
        const w: *Waiter = @alignCast(@fieldParentPtr("completion", c)); // safe: the field belongs to this record
        if (descriptorOf(o.backend.kind)) |fd| w.processor.release(fd);
        w.processor.scheduler.ready(w.task, .completed);
    }

    fn expired(d: *Deadline) void {
        const w: *Waiter = @alignCast(@fieldParentPtr("deadline", d)); // safe: the field belongs to this record
        w.timed_out = true;
        w.processor.loop.cancel(w.o);
    }
};

/// A deadline on the running task's processor: a timer whose `fire` runs
/// there when it passes. The task is held on that processor from `arm` to
/// `disarm`, so the timer is only ever touched by the thread that owns its
/// loop; and `disarm` returns only once the loop has let go of the timer,
/// waiting for the cancel of one the kernel holds (the `real` and `boot`
/// clocks' timers are the kernel's), since the timer lives in the task's
/// frame.
pub const Deadline = struct {
    op: Loop.Op = .{ .backend = .{ .kind = .{ .timer = undefined } } },
    completion: Loop.Completion = .{ .run = callback },
    /// On the processor, when the deadline passes before `disarm`.
    fire: *const fn (d: *Deadline) void,
    processor: *Processor = undefined,
    task: *Task = undefined,
    armed: bool = false,
    /// The owner waits for the cancel of a timer the kernel holds.
    waiting: bool = false,

    /// Arms it for the running task. Its loop always takes it
    /// (`loop_internal.submitTimer`).
    pub fn arm(d: *Deadline, at: Io.Clock.Timestamp) void {
        const p = Scheduler.processor().?;
        d.processor = p;
        d.task = p.current.?;
        d.op.completion = &d.completion;
        loop_internal.submitTimer(&p.loop, &d.op, at);
        d.task.pins += 1;
        d.armed = true;
    }

    fn callback(c: *Loop.Completion, l: *Loop, o: *Loop.Op) void {
        _ = l;
        const d: *Deadline = @alignCast(@fieldParentPtr("completion", c)); // safe: the field belongs to this record
        if (d.waiting) {
            d.waiting = false;
            return d.processor.scheduler.ready(d.task, .completed);
        }
        // A canceled timer's deadline does not fire.
        if (timers.expired(o.backend.result.timer)) d.fire(d);
    }

    /// From the task that armed it: no `fire` after this, and the loop
    /// holds the timer no longer.
    pub fn disarm(d: *Deadline) void {
        if (!d.armed) return;
        d.armed = false;
        const p = d.processor;
        assert(Scheduler.processor() == p, "Scheduler.processor() == p");
        if (d.op.backend.state.current() != .idle) {
            p.loop.cancel(&d.op);
            // A wheel timer is delivered inside the cancel; the kernel's
            // comes back later.
            if (d.op.backend.state.current() != .idle) {
                d.waiting = true;
                Scheduler.park(null);
            }
        }
        d.task.pins -= 1;
    }
};

/// Runs `o` for the running task and waits for its completion. Returns
/// `Canceled` only when this task's cancel ended it, `Timeout` only when
/// the deadline did; `o.result` holds the result otherwise. The operation is
/// the task's own runtime's, whichever runtime's `Io` the task called.
pub fn run(o: *Loop.Op, options: Options) Error!void {
    const p = Scheduler.processor().?;
    const t = p.current.?;
    const previous_operation = t.operation;
    t.operation = std.meta.activeTag(o.backend.kind);
    defer t.operation = previous_operation;
    var w: Waiter = .{ .message = .{ .task = t }, .task = t, .processor = p, .o = o };
    o.completion = &w.completion;
    // The waiter is this frame's: the caller's op keeps no pointer to it.
    defer o.completion = null;
    if (options.cancelable) try t.enterWait(&w.hook);
    const fd = descriptorOf(o.backend.kind);
    if (fd) |d| p.hold(d);
    if (builtin.target.os.tag == .linux) o.backend.linked = .of(options.deadline);
    const done = p.loop.start(o) catch {
        if (fd) |d| p.release(d);
        Scheduler.leaveWait(t);
        return error.SystemResources;
    };
    if (done) {
        // Made at once (a readiness backend's call the descriptor was
        // ready for): no park, but the task's budget pays for it.
        if (fd) |d| p.release(d);
        Scheduler.leaveWait(t);
        Scheduler.spend();
        return;
    }
    if (!o.backend.state.uring.timeout_pending) if (options.deadline) |at| w.deadline.arm(at);
    Scheduler.park(null);
    w.deadline.disarm();
    Scheduler.leaveWait(t);
    if (!canceledResult(o)) return;
    if (w.requested) return t.acknowledge();
    if (w.timed_out or o.backend.state.uring.timed_out) return error.Timeout;
}

/// Runs an accept on its listener's one processor. Persistent accept queues
/// cannot follow a task when it is stolen by another worker.
pub fn accept(p: *Processor, o: *Loop.Op) Error!void {
    if (Scheduler.processor() == p) return run(o, .{});
    // The listener's processor may be another runtime's; the task is woken
    // by its own.
    const s = Scheduler.processor().?.scheduler;
    const t = Scheduler.current().?;
    const previous = t.operation;
    t.operation = .accept;
    defer t.operation = previous;
    var request: RemoteAccept = .{ .message = .{ .task = t }, .task = t, .processor = p, .scheduler = s, .op = o };
    // The request is this frame's: the caller's op keeps no pointer to it.
    defer o.completion = null;
    try t.enterWait(&request.hook);
    Scheduler.park(&request.after);
    Scheduler.leaveWait(t);
    if (request.failure) |err| {
        if (err == error.Canceled) return t.acknowledge();
        return err;
    }
    if (canceledResult(o) and request.requested) return t.acknowledge();
}

const RemoteAccept = struct {
    errand: Scheduler.Errand = .{ .run = submit },
    after: Scheduler.After = .{ .run = publish },
    completion: Loop.Completion = .{ .run = done },
    hook: Task.Hook = .{ .cancel = cancel },
    message: Scheduler.CancelMessage,
    task: *Task,
    processor: *Processor,
    /// The waiting task's.
    scheduler: *Scheduler,
    op: *Loop.Op,
    submitted: bool = false,
    requested: bool = false,
    failure: ?Error = null,

    fn publish(after: *Scheduler.After, _: *Task) void {
        const request: *RemoteAccept = @fieldParentPtr("after", after);
        request.processor.send(&request.errand);
    }

    fn submit(e: *Scheduler.Errand, p: *Processor) void {
        const request: *RemoteAccept = @alignCast(@fieldParentPtr("errand", e)); // safe: embedded errand
        if (request.requested) {
            request.failure = error.Canceled;
            return request.scheduler.ready(request.task, .completed);
        }
        const o = request.op;
        o.completion = &request.completion;
        p.hold(o.backend.kind.accept);
        p.loop.submit(o) catch {
            p.release(o.backend.kind.accept);
            request.failure = error.SystemResources;
            return request.scheduler.ready(request.task, .completed);
        };
        request.submitted = true;
    }

    fn done(c: *Loop.Completion, _: *Loop, o: *Loop.Op) void {
        const request: *RemoteAccept = @alignCast(@fieldParentPtr("completion", c)); // safe: the field belongs to this record
        request.processor.release(o.backend.kind.accept);
        request.scheduler.ready(request.task, .completed);
    }

    fn cancel(h: *Task.Hook, _: *Task) void {
        const request: *RemoteAccept = @alignCast(@fieldParentPtr("hook", h)); // safe: embedded hook
        if (Scheduler.processor() != request.processor) return request.processor.pushCancel(&request.message);
        request.requested = true;
        if (request.submitted) request.processor.loop.cancel(request.op);
    }
};

/// The descriptor an operation waits on in the kernel, which a close
/// elsewhere must end it on.
pub fn descriptorOf(kind: Loop.Op.Kind) ?Io.File.Handle {
    return switch (kind) {
        .io => |operation| switch (operation) {
            .file_read_streaming => |o| o.file.handle,
            .file_write_streaming => |o| o.file.handle,
            .device_io_control => |o| o.file.handle,
            .net_receive => |o| o.socket_handle,
            .net_send => |o| o.socket_handle,
            .net_read => |o| o.socket_handle,
            .net_write => |o| o.socket_handle,
        },
        .accept => |fd| fd,
        .connect => |c| c.socket,
        .read_at => |r| r.file,
        .write_at => |w| w.file,
        .sync => |fd| fd,
        .wait => |w| switch (w) {
            .readable, .writable, .priority => |fd| fd,
            .object => |h| if (builtin.target.os.tag == .windows) h else unreachable, // unreachable: only Windows has objects
        },
        .raw => |raw| switch (raw) {
            .uring => |request| request.descriptor,
            .windows => |request| if (builtin.target.os.tag == .windows) request.handle else unreachable, // unreachable: only Windows issues overlapped requests
        },
        .close, .abort, .timer => null,
    };
}

/// Whether a completed operation's result is the kernel's cancel.
fn canceledResult(o: *const Loop.Op) bool {
    if (!o.backend.state.canceled) return false;
    return switch (o.backend.kind) {
        .io => if (o.backend.result.io) |_| false else |err| err == error.Canceled,
        .accept => if (o.backend.result.accept) |_| false else |err| err == error.Canceled,
        .connect => if (o.backend.result.connect) |_| false else |err| err == error.Canceled,
        .read_at => if (o.backend.result.read_at) |_| false else |err| err == error.Canceled,
        .write_at => if (o.backend.result.write_at) |_| false else |err| err == error.Canceled,
        .sync => if (o.backend.result.sync) |_| false else |err| err == error.Canceled,
        .close, .abort => false,
        .timer => if (o.backend.result.timer) |_| false else |err| err == error.Canceled,
        .wait => if (o.backend.result.wait) |_| false else |err| err == error.Canceled,
        .raw => if (o.backend.result.raw) |_| false else |err| err == error.Canceled,
    };
}

/// Sleeps until `at` on the running task's processor, never less. Where the
/// kernel has no room for a `real` or `boot` timer the loop's wheel times the
/// sleep, and the clock is read again at its end: one set back meanwhile
/// makes it sleep on.
pub fn sleep(at: Io.Clock.Timestamp) Io.Cancelable!void {
    if (try sleepOnce(at)) return;
    while (true) {
        const l = &Scheduler.processor().?.loop;
        if (l.clock.now(at.clock).nanoseconds >= at.raw.nanoseconds) return;
        if (!try sleepOnce(loop_internal.onWheel(l, at))) aegis.assert.never("the wheel has room for every timer");
    }
}

/// One timer's sleep; false when the loop refused it.
fn sleepOnce(at: Io.Clock.Timestamp) Io.Cancelable!bool {
    var o: Loop.Op = .{ .backend = .{ .kind = .{ .timer = at } } };
    run(&o, .{}) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        error.SystemResources => false,
        error.Timeout => unreachable, // unreachable: no deadline given
    };
    return true;
}

/// `timeout` as a deadline on `p`'s clocks; null for `.none`. A span of any
/// length or sign is a caller's: one past the clock's range is its end.
pub fn deadline(p: *Processor, timeout: Io.Timeout) ?Io.Clock.Timestamp {
    return switch (timeout) {
        .none => null,
        .duration => |d| .{ .clock = d.clock, .raw = p.loop.clock.now(d.clock).addDuration(aegis.units.clampSpan(d.raw)) },
        .deadline => |d| d,
    };
}

/// From a thread outside the runtime: `o` runs on processor `p`, and the
/// thread waits for it on a kernel futex. Nothing cancels such a thread;
/// a deadline ends the operation as it does a task's.
pub fn runElsewhere(p: *Processor, o: *Loop.Op, at: ?Io.Clock.Timestamp) error{ Timeout, SystemResources }!void {
    var e: Elsewhere = .{ .op = o, .deadline = at };
    // The record is this frame's: the caller's op keeps no pointer to it.
    defer o.completion = null;
    p.send(&e.errand);
    const system = Scheduler.system();
    while (e.done.load(.acquire) == .waiting) e.done.waitUncancelable(system, .waiting);
    if (e.failed) return error.SystemResources;
    if (e.timed_out and canceledResult(o)) return error.Timeout;
}

/// An operation a thread outside the runtime has a processor run, and its
/// deadline's timer; only that processor's thread touches it until `done`.
const Elsewhere = struct {
    errand: Scheduler.Errand = .{ .run = start },
    finishing: Loop.Completion = .{ .run = finished },
    expiring: Loop.Completion = .{ .run = expired },
    op: *Loop.Op,
    deadline: ?Io.Clock.Timestamp,
    timer: Loop.Op = .{ .backend = .{ .kind = .{ .timer = undefined } } },
    processor: *Processor = undefined,
    /// Completions still to come: the operation's, and its timer's.
    left: u8 = 1,
    timed_out: bool = false,
    failed: bool = false,
    /// Set when the processor has finished the errand, for the waiting thread.
    done: aegis.Atomic(Task.Awaiter.Done) = .init(.waiting),

    fn start(errand: *Scheduler.Errand, p: *Processor) void {
        const e: *Elsewhere = @alignCast(@fieldParentPtr("errand", errand)); // safe: the field belongs to this record
        e.processor = p;
        const o = e.op;
        o.completion = &e.finishing;
        const fd = descriptorOf(o.backend.kind);
        if (fd) |d| p.hold(d);
        p.loop.submit(o) catch {
            if (fd) |d| p.release(d);
            e.failed = true;
            return e.signal();
        };
        const at = e.deadline orelse return;
        e.timer.completion = &e.expiring;
        loop_internal.submitTimer(&p.loop, &e.timer, at);
        e.left += 1;
    }

    fn finished(c: *Loop.Completion, l: *Loop, o: *Loop.Op) void {
        const e: *Elsewhere = @alignCast(@fieldParentPtr("finishing", c)); // safe: the field belongs to this record
        if (descriptorOf(o.backend.kind)) |fd| e.processor.release(fd);
        // The timer still armed: its cancel completes it, now or later.
        if (e.left == 2) l.cancel(&e.timer);
        e.settle();
    }

    fn expired(c: *Loop.Completion, l: *Loop, t: *Loop.Op) void {
        const e: *Elsewhere = @alignCast(@fieldParentPtr("expiring", c)); // safe: the field belongs to this record
        // A canceled timer: the operation did not time out.
        if (timers.expired(t.backend.result.timer)) {
            e.timed_out = true;
            l.cancel(e.op);
        }
        e.settle();
    }

    fn settle(e: *Elsewhere) void {
        e.left -= 1;
        if (e.left == 0) e.signal();
    }

    fn signal(e: *Elsewhere) void {
        e.done.store(.done, .release);
        e.done.wake(Scheduler.system(), 1);
    }
};
