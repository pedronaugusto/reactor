//! Batches: `batchAwaitAsync`, `batchAwaitConcurrent` and `batchCancel`.
//!
//! A submitted operation goes to the kernel and its storage becomes a
//! `pending` entry that keeps the operation packed (backend/pending.zig).
//! Completions arrive on the processor whose kernel queue holds them; the
//! task that owns the batch is held on that processor while any are
//! pending, so the processor is the only one touching the batch's lists
//! then, and the task is never running when it does.
//!
//! The timeout rule: `batchAwaitConcurrent` never returns `Timeout` while
//! the kernel holds an operation. It cancels every pending one and waits
//! for each to come back first; one that completed meanwhile is moved to
//! `completed` and the call succeeds; cancelled ones return to `submitted`,
//! whole, so a second await submits them again. The same holds for every
//! error an await returns (`Canceled`, `ConcurrencyUnavailable`): the kernel
//! holds nothing of the batch once it returns, so a caller may drop the batch
//! then, as std's `operateTimeout` does with its batch on its stack.
const builtin = @import("builtin");
const std = @import("std");
const assert = aegis.assert.invariant;
const Io = std.Io;

const Loop = @import("../Loop.zig");
const backend = @import("../backend.zig");
const pending = backend.pending;
const loop_internal = @import("../loop/internal.zig");
const Task = @import("../scheduler/Task.zig");
const Processor = @import("../Scheduler.zig").Processor;
const Scheduler = @import("../Scheduler.zig");
const perform = @import("perform.zig");
const aegis = @import("aegis");

const Index = Io.Operation.OptionalIndex;

/// The task a batch's pending operations hold on their processor, kept in the
/// one word std's `Io.Batch` keeps for its implementation; null while
/// nothing is pending.
fn ownerOf(batch: *const Io.Batch) ?*Task {
    // std.Io implementation contract: Io.Batch keeps one opaque word for its implementation, where this runtime keeps the task its pending operations hold
    return @ptrCast(@alignCast(batch.userdata orelse return null));
}

const Until = enum { any, empty };

/// What a park reports: an `any` wait may be canceled, an `empty` one not.
fn Parked(comptime until: Until) type {
    return switch (until) {
        .any => error{Canceled}!Ended,
        .empty => Ended,
    };
}

/// How a wait on a batch ended, when not canceled.
const Ended = enum { completed, timed_out };

/// What a batch's completions do with an operation the kernel gave back
/// cancelled: complete it, or, while its task drains the batch, return it
/// to `submitted` or to `unused`.
const Where = enum { complete, to_submitted, to_unused };

/// A task waiting on or draining a batch, kept on the task (`Task.BatchWait`)
/// while it does, where the batch's completions find it.
const Waiter = struct {
    node: Task.BatchWait,
    hook: Task.Hook = .{ .cancel = cancelHook },
    message: Scheduler.CancelMessage,
    task: *Task,
    processor: *Processor,
    where: Where,
    /// While it is parked: what it waits for.
    parked: ?Until = null,
    woken: bool = false,
    outcome: enum { completed, canceled, timed_out } = .completed,
    deadline: perform.Deadline = .{ .fire = timedOut },

    fn wake(w: *Waiter, outcome: @FieldType(Waiter, "outcome")) void {
        if (w.woken) return;
        w.woken = true;
        w.outcome = outcome;
        w.processor.scheduler.ready(w.task, .completed);
    }

    /// The running task's, for `batch`.
    fn of(batch: *Io.Batch, where: Where) Waiter {
        const p = Scheduler.processor().?;
        const t = p.current.?;
        return .{ .node = .{ .batch = batch }, .message = .{ .task = t }, .task = t, .processor = p, .where = where };
    }

    /// Kept on the task, where the batch's completions find it, until `leave`.
    fn enter(w: *Waiter) void {
        assert(w.task.batch_wait == null, "w.task.batch_wait == null");
        w.task.batch_wait = &w.node;
    }

    fn leave(w: *Waiter) void {
        w.task.batch_wait = null;
    }

    /// The waiter the batch's completions find on `t`, when `t` waits on
    /// or drains `batch`.
    fn on(t: *Task, batch: *const Io.Batch) ?*Waiter {
        const node = t.batch_wait orelse return null;
        if (node.batch != batch) return null;
        return @alignCast(@fieldParentPtr("node", node)); // safe: the field belongs to this record
    }

    /// Parks until the batch has a completion (`any`) or nothing pending
    /// (`empty`); `any` waits are cancelable, and end at `deadline`.
    fn park(w: *Waiter, comptime until: Until, deadline: ?Io.Clock.Timestamp) Parked(until) {
        const t = w.task;
        if (until == .any) try t.enterWait(&w.hook);
        w.woken = false;
        w.outcome = .completed;
        w.parked = until;
        defer w.parked = null;
        if (deadline) |d| {
            // No room for the timer: timed out now (the task is running, so
            // there is no one to wake).
            if (!w.deadline.arm(d)) {
                w.woken = true;
                w.outcome = .timed_out;
            }
        }
        if (!w.woken) Scheduler.park(null);
        w.deadline.disarm();
        Scheduler.leaveWait(t);
        return switch (w.outcome) {
            .completed => .completed,
            .timed_out => .timed_out,
            .canceled => if (until == .any) t.acknowledge() else aegis.assert.never("an empty wait enters no hook a cancel reaches"),
        };
    }

    /// From any thread; acts on the batch's processor.
    fn cancelHook(hook: *Task.Hook, _: *Task) void {
        const w: *Waiter = @alignCast(@fieldParentPtr("hook", hook)); // safe: the field belongs to this record
        if (Scheduler.processor() == w.processor) return w.wake(.canceled);
        w.processor.pushCancel(&w.message);
    }

    fn timedOut(d: *perform.Deadline) void {
        const w: *Waiter = @alignCast(@fieldParentPtr("deadline", d)); // safe: the field belongs to this record
        w.wake(.timed_out);
    }
};

// An await is a cancelation point at entry when the batch has an operation to
// make or to wait for, as std's is, and one that ends without parking is paid
// for by the task's budget: a task whose operations all complete at once is
// canceled and yields as one that waits.

pub fn awaitAsync(borrowed: Io, batch: *Io.Batch) Io.Cancelable!void {
    const t = Scheduler.current() orelse return borrowed.vtable.batchAwaitAsync(borrowed.userdata, batch);
    if (idle(batch)) return;
    if (t.takeCancel()) return takeBack(batch, error.Canceled);
    drain(borrowed, batch, false) catch |err| switch (err) {
        error.ConcurrencyUnavailable => unreachable, // unreachable: only asked for concurrency
        error.Canceled => |e| return takeBack(batch, e),
    };
    if (ready(batch)) return Scheduler.spend();
    switch (wait(batch, .any, null) catch |err| return takeBack(batch, err)) {
        .completed => {},
        .timed_out => unreachable, // unreachable: no timer armed
    }
}

pub fn awaitConcurrent(borrowed: Io, batch: *Io.Batch, timeout: Io.Timeout) Io.Batch.AwaitConcurrentError!void {
    const t = Scheduler.current() orelse return borrowed.vtable.batchAwaitConcurrent(borrowed.userdata, batch, aegis.units.clampTimeout(timeout));
    if (idle(batch)) return;
    if (t.takeCancel()) return takeBack(batch, error.Canceled);
    if (try awaitSingle(batch, timeout)) return;
    drain(borrowed, batch, true) catch |err| return takeBack(batch, err);
    if (ready(batch)) return Scheduler.spend();
    const p = Scheduler.processor().?;
    switch (wait(batch, .any, perform.deadline(p, timeout)) catch |err| return takeBack(batch, err)) {
        .completed => return,
        .timed_out => {},
    }
    // Nothing completed in time: take every pending operation back from
    // the kernel before reporting it.
    drainAll(batch, .to_submitted);
    if (batch.completed.head != .none) return;
    return error.Timeout;
}

/// A thread outside the runtime whose calls cannot run as std's code
/// (IOCP, where std's APC calls are refused on a bound socket): each
/// submitted operation through `io`'s own `operate`, in order, each to its
/// end. Nothing is left pending.
pub fn awaitEach(io: Io, batch: *Io.Batch) Io.Cancelable!void {
    var index = batch.submitted.head;
    errdefer batch.submitted.head = index;
    while (index != .none) {
        const storage = &batch.storage[index.toIndex()];
        const next = storage.submission.node.next;
        const result = try io.vtable.operate(io.userdata, storage.submission.operation);
        complete(batch, index, result);
        index = next;
    }
    batch.submitted = .{ .head = .none, .tail = .none };
}

pub fn cancel(borrowed: Io, batch: *Io.Batch) void {
    _ = Scheduler.current() orelse return borrowed.vtable.batchCancel(borrowed.userdata, batch);
    if (batch.pending.head != .none) drainAll(batch, .to_unused);
    batch.userdata = null;
}

/// An await ending in `err`: every operation the kernel still holds is taken
/// back to `submitted`, whole, before it returns, so the kernel writes into
/// no storage the caller has let go of (the uplink client's canceled HTTP/2
/// request, whose read went on after its frame was gone).
fn takeBack(batch: *Io.Batch, err: anytype) @TypeOf(err) {
    if (batch.pending.head != .none) drainAll(batch, .to_submitted);
    return err;
}

/// Nothing submitted and nothing pending: an await has nothing to do.
fn idle(batch: *const Io.Batch) bool {
    return batch.submitted.head == .none and batch.pending.head == .none;
}

fn ready(batch: *const Io.Batch) bool {
    return batch.completed.head != .none or batch.pending.head == .none;
}

/// Cancels every pending operation and waits until the kernel has given
/// all of them back, each to `where`. The drain is kept on the task from
/// the first cancel: under pressure, a cancel's submission can deliver
/// completions at once.
fn drainAll(batch: *Io.Batch, where: Where) void {
    var w: Waiter = .of(batch, where);
    w.enter();
    defer w.leave();
    const p = w.processor;
    var index = batch.pending.head;
    while (index != .none) : (index = batch.storage[index.toIndex()].pending.node.next) {
        loop_internal.cancelPending(&p.loop, .of(batch, index.toIndex()));
    }
    while (batch.pending.head != .none) _ = w.park(.empty, null);
}

/// Parks until the batch has a completion (`any`) or nothing pending
/// (`empty`); `any` waits are cancelable, and end at `deadline`.
fn wait(batch: *Io.Batch, comptime until: Until, deadline: ?Io.Clock.Timestamp) Parked(until) {
    var w: Waiter = .of(batch, .complete);
    w.enter();
    defer w.leave();
    return w.park(until, deadline);
}

/// Hands every submitted operation to the kernel, or completes it at
/// once (nothing to move; device control, which has no evented form).
fn drain(borrowed: Io, batch: *Io.Batch, concurrency: bool) (Io.ConcurrentError || Io.Cancelable)!void {
    const p = Scheduler.processor().?;
    const t = p.current.?;
    var index = batch.submitted.head;
    errdefer batch.submitted.head = index;
    while (index != .none) {
        const i = index.toIndex();
        const storage = &batch.storage[i];
        const next = storage.submission.node.next;
        const operation = storage.submission.operation;
        if (trivial(operation)) |result| {
            complete(batch, index, result);
        } else if (!loop_internal.canPend(&p.loop, operation)) {
            // No evented form here (device control; on IOCP a handle opened
            // for synchronous calls): std's own call, which may wait.
            if (concurrency) return error.ConcurrencyUnavailable;
            const result = try borrowed.vtable.operate(borrowed.userdata, operation);
            complete(batch, index, result);
        } else {
            toPending(batch, t, index, operation);
            const fd = perform.descriptorOf(.{ .io = operation }).?;
            p.hold(fd);
            const now: ?pending.Outcome = loop_internal.submitPending(&p.loop, .of(batch, i), operation) catch .{ .result = failure(operation) };
            // Finished at once (IOCP's skip on success), or refused.
            if (now) |outcome| {
                p.release(fd);
                removePending(batch, index);
                complete(batch, index, switch (outcome) {
                    .result => |result| result,
                    .canceled => closedUnder(operation),
                });
                release(batch);
            }
        }
        index = next;
    }
    batch.submitted = .{ .head = .none, .tail = .none };
}

fn trivial(operation: Io.Operation) ?Io.Operation.Result {
    return switch (operation) {
        .file_read_streaming => |o| if (total(o.data) == 0) .{ .file_read_streaming = 0 } else null,
        else => null,
    };
}

fn total(data: []const []u8) usize {
    var n: usize = 0;
    for (data) |d| n += d.len;
    return n;
}

/// The result of an operation the kernel could not take.
fn failure(operation: Io.Operation) Io.Operation.Result {
    return switch (operation) {
        .file_read_streaming => .{ .file_read_streaming = error.SystemResources },
        .file_write_streaming => .{ .file_write_streaming = error.SystemResources },
        .net_read => .{ .net_read = error.SystemResources },
        .net_write => .{ .net_write = error.SystemResources },
        .net_receive => .{ .net_receive = .{ error.SystemResources, 0 } },
        .net_send => .{ .net_send = .{ error.SystemResources, 0 } },
        .device_io_control => device("INSUFFICIENT_RESOURCES"),
    };
}

/// The result of an operation the kernel cancelled although nobody asked
/// this batch to: its descriptor was closed under it.
fn closedUnder(tag: Io.Operation.Tag) Io.Operation.Result {
    return switch (tag) {
        .file_read_streaming => .{ .file_read_streaming = error.SocketUnconnected },
        .file_write_streaming => .{ .file_write_streaming = error.BrokenPipe },
        .net_read => .{ .net_read = error.SocketUnconnected },
        .net_write => .{ .net_write = error.SocketUnconnected },
        .net_receive => .{ .net_receive = .{ error.SocketUnconnected, 0 } },
        .net_send => .{ .net_send = .{ error.SocketUnconnected, 0 } },
        .device_io_control => device("CANCELLED"),
    };
}

/// Windows: device control's result, a status block. Elsewhere device
/// control never waits in a batch.
fn device(comptime status: []const u8) Io.Operation.Result {
    if (builtin.target.os.tag == .windows) return .{ .device_io_control = .{ .u = .{ .Status = @field(std.os.windows.NTSTATUS, status) }, .Information = 0 } };
    unreachable; // unreachable: device control waits in a batch only on Windows
}

// The batch's lists.

fn toPending(batch: *Io.Batch, t: *Task, index: Index, operation: Io.Operation) void {
    const storage = &batch.storage[index.toIndex()];
    const was_empty = batch.pending.head == .none;
    storage.* = .{ .pending = .{ .node = .{ .prev = batch.pending.tail, .next = .none }, .tag = operation, .userdata = undefined } };
    pending.pack(&storage.pending, operation);
    switch (batch.pending.tail) {
        .none => batch.pending.head = index,
        else => |tail| batch.storage[tail.toIndex()].pending.node.next = index,
    }
    batch.pending.tail = index;
    if (was_empty) {
        // Held on this processor until the kernel has given everything back.
        t.pins += 1;
        batch.userdata = t;
    }
}

fn removePending(batch: *Io.Batch, index: Index) void {
    const node = batch.storage[index.toIndex()].pending.node;
    switch (node.prev) {
        .none => batch.pending.head = node.next,
        else => |prev| batch.storage[prev.toIndex()].pending.node.next = node.next,
    }
    switch (node.next) {
        .none => batch.pending.tail = node.prev,
        else => |next| batch.storage[next.toIndex()].pending.node.prev = node.prev,
    }
}

fn complete(batch: *Io.Batch, index: Index, result: Io.Operation.Result) void {
    switch (batch.completed.tail) {
        .none => batch.completed.head = index,
        else => |tail| batch.storage[tail.toIndex()].completion.node.next = index,
    }
    batch.storage[index.toIndex()] = .{ .completion = .{ .node = .{ .next = .none }, .result = result } };
    batch.completed.tail = index;
}

fn resubmit(batch: *Io.Batch, index: Index, operation: Io.Operation) void {
    switch (batch.submitted.tail) {
        .none => batch.submitted.head = index,
        else => |tail| batch.storage[tail.toIndex()].submission.node.next = index,
    }
    batch.storage[index.toIndex()] = .{ .submission = .{ .node = .{ .next = .none }, .operation = operation } };
    batch.submitted.tail = index;
}

fn unuse(batch: *Io.Batch, index: Index) void {
    const tail = batch.unused.tail;
    switch (tail) {
        .none => batch.unused.head = index,
        else => batch.storage[tail.toIndex()].unused.next = index,
    }
    batch.storage[index.toIndex()] = .{ .unused = .{ .prev = tail, .next = .none } };
    batch.unused.tail = index;
}

/// The batch has nothing pending: let go of its task.
fn release(batch: *Io.Batch) void {
    if (batch.pending.head != .none) return;
    const t = ownerOf(batch) orelse return;
    t.pins -= 1;
    batch.userdata = null;
}

/// A completion from the kernel, on the batch's processor: the sink every
/// processor's loop delivers batch completions to.
pub fn completed(context: *anyopaque, token: pending.Token, outcome: pending.Outcome) void {
    _ = context;
    const batch = token.batch();
    const index: Index = .fromIndex(token.index());
    const w = Waiter.on(ownerOf(batch).?, batch);
    const where: Where = if (w) |x| x.where else .complete;
    const entry = batch.storage[index.toIndex()].pending;
    Scheduler.processor().?.release(perform.descriptorOf(.{ .io = pending.unpack(&entry) }).?);
    removePending(batch, index);
    switch (outcome) {
        .result => |result| complete(batch, index, result),
        .canceled => switch (where) {
            .to_submitted => resubmit(batch, index, pending.unpack(&entry)),
            .to_unused => unuse(batch, index),
            .complete => complete(batch, index, closedUnder(entry.tag)),
        },
    }
    release(batch);
    const waiter = w orelse return;
    switch (waiter.parked orelse return) {
        .any => if (ready(batch)) waiter.wake(.completed),
        .empty => if (batch.pending.head == .none) waiter.wake(.completed),
    }
}

/// A fresh one-operation timed batch can use the loop's linked timeout.
/// Leave its submission intact until all kernel completions are drained.
fn awaitSingle(batch: *Io.Batch, timeout: Io.Timeout) Io.Batch.AwaitConcurrentError!bool {
    if (comptime builtin.target.os.tag != .linux) return false;
    if (timeout == .none or batch.pending.head != .none or batch.completed.head != .none or batch.submitted.head == .none or batch.submitted.head != batch.submitted.tail) return false;
    const p = Scheduler.processor().?;
    if (p.loop.backend != .io_uring or !p.loop.backend.io_uring.features.linked_timeout) return false;
    const index = batch.submitted.head;
    const operation = batch.storage[index.toIndex()].submission.operation;
    if (!loop_internal.canPend(&p.loop, operation)) return false;
    var op: Loop.Op = .{ .backend = .{ .kind = .{ .io = operation } } };
    perform.run(&op, .{ .deadline = perform.deadline(p, timeout) }) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        error.Timeout => error.Timeout,
        error.SystemResources => error.ConcurrencyUnavailable,
    };
    const result = try op.backend.result.io;
    complete(batch, index, result);
    batch.submitted = .{ .head = .none, .tail = .none };
    return true;
}
