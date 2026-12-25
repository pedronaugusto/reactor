//! Batches: `batchAwaitAsync`, `batchAwaitConcurrent` and `batchCancel`.
//!
//! A submitted operation goes to the kernel and its storage becomes a
//! `pending` entry that keeps the operation packed (backend/pending.zig).
//! Completions arrive on the processor whose kernel queue holds them, on
//! which the batch's task is held while any are pending.
//!
//! Who owns what: the batch's lists, and the task's hold, are the task's
//! alone. Between two calls on the batch it runs its own code, where std's
//! `Batch.next` and `add` change the lists without a call into the runtime,
//! and its processor may be another thread's meanwhile (docs/design.md,
//! Lending and handoff). So the processor only leaves how an operation ended
//! in the operation's own entry, which stays pending, and chains the entry
//! to the others given back (`completed`); the task, in its next call on the
//! batch and on its processor again, takes them into the lists (`take`).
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

/// What the one word std's `Io.Batch` keeps for its implementation says while
/// the batch has operations pending: where the processor chains those the
/// kernel gives back. Null while nothing is pending.
const Held = union(enum) {
    /// The batch's task waits on it or drains it.
    waiter: *Waiter,
    /// The task is in its own code or in another call: the last operation
    /// given back that it has not taken.
    returned: Index,

    comptime {
        assert(@alignOf(Waiter) > 1, "@alignOf(Waiter) > 1");
    }

    fn of(batch: *const Io.Batch) Held {
        // std.Io implementation contract: Io.Batch keeps one opaque word for its implementation, where this runtime keeps a waiter's address or an index with the low bit set
        const word = @intFromPtr(batch.userdata.?); // safe: an address, or an index beside its flag, read back as `keep` wrote it
        if (word & 1 == 0) return .{ .waiter = @ptrFromInt(word) };
        return .{ .returned = @fromBackingInt(@intCast(word >> 1)) };
    }

    fn keep(held: Held, batch: *Io.Batch) void {
        batch.userdata = switch (held) {
            .waiter => |w| w,
            .returned => |index| @ptrFromInt((@as(usize, @backingInt(index)) << 1) | 1),
        };
    }
};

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

/// What becomes of an operation the kernel gave back cancelled: complete it,
/// or, when its task drained the batch, return it to `submitted` or to
/// `unused`.
const Where = enum { complete, to_submitted, to_unused };

/// A task waiting on or draining a batch, kept in the batch's word (`Held`)
/// while it does, where the batch's completions find it.
const Waiter = struct {
    batch: *Io.Batch,
    hook: Task.Hook = .{ .cancel = cancelHook },
    message: Scheduler.CancelMessage,
    task: *Task,
    processor: *Processor,
    /// The last operation given back since it was entered.
    returned: Index = .none,
    /// How many are still to be given back before it is woken.
    awaited: u32,
    parked: bool = false,
    woken: bool = false,
    outcome: enum { completed, canceled, timed_out } = .completed,
    deadline: perform.Deadline = .{ .fire = timedOut },

    fn wake(w: *Waiter, outcome: @FieldType(Waiter, "outcome")) void {
        if (w.woken) return;
        w.woken = true;
        w.outcome = outcome;
        w.processor.scheduler.ready(w.task, .completed);
    }

    /// The running task's, for `batch`, to wake once `awaited` operations
    /// have been given back.
    fn of(batch: *Io.Batch, awaited: u32) Waiter {
        const p = Scheduler.processor().?;
        const t = p.current.?;
        return .{ .batch = batch, .message = .{ .task = t }, .task = t, .processor = p, .awaited = awaited };
    }

    /// Kept in the batch, where its completions find it, until `leave`. What
    /// was given back before is taken already.
    fn enter(w: *Waiter) void {
        assert(Held.of(w.batch).returned == .none, "Held.of(w.batch).returned == .none");
        const held: Held = .{ .waiter = w };
        held.keep(w.batch);
    }

    /// What was given back meanwhile goes into the batch's lists, the
    /// canceled `where`.
    fn leave(w: *Waiter, where: Where) void {
        const held: Held = .{ .returned = w.returned };
        held.keep(w.batch);
        take(w.batch, where);
    }

    /// On the processor: one more operation was given back.
    fn arrived(w: *Waiter) void {
        if (w.awaited == 0) return;
        w.awaited -= 1;
        if (w.awaited == 0 and w.parked) w.wake(.completed);
    }

    /// Parks until what is awaited was given back; `any` waits are
    /// cancelable, and end at `deadline`.
    fn park(w: *Waiter, comptime until: Until, deadline: ?Io.Clock.Timestamp) Parked(until) {
        const t = w.task;
        if (until == .any) try t.enterWait(&w.hook);
        w.woken = w.awaited == 0;
        w.outcome = .completed;
        w.parked = true;
        defer w.parked = false;
        if (deadline) |d| w.deadline.arm(d);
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
    switch (wait(batch, null) catch |err| return takeBack(batch, err)) {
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
    switch (wait(batch, perform.deadline(p, timeout)) catch |err| return takeBack(batch, err)) {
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

/// The one operation submitted; null when there are several, or none.
pub fn only(batch: *const Io.Batch) ?Io.Operation {
    const index = batch.submitted.head;
    if (index == .none or index != batch.submitted.tail) return null;
    return batch.storage[index.toIndex()].submission.operation;
}

/// `only`'s operation, run by the caller, has ended with `result`.
pub fn completeOnly(batch: *Io.Batch, result: Io.Operation.Result) void {
    const index = batch.submitted.head;
    batch.submitted = .{ .head = .none, .tail = .none };
    complete(batch, index, result);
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
pub fn idle(batch: *const Io.Batch) bool {
    return batch.submitted.head == .none and batch.pending.head == .none;
}

/// Whether an await has something to return with, what was given back until
/// now taken.
fn ready(batch: *Io.Batch) bool {
    take(batch, .complete);
    return batch.completed.head != .none or batch.pending.head == .none;
}

/// Cancels every operation the kernel holds and waits until it has given all
/// of them back, each canceled one to `where`. The waiter is kept in the
/// batch from the first cancel.
fn drainAll(batch: *Io.Batch, where: Where) void {
    take(batch, .complete);
    if (batch.pending.head == .none) return;
    var w: Waiter = .of(batch, 0);
    w.enter();
    defer w.leave(where);
    // No backend gives an operation back inside a cancel (io_uring keeps
    // what it drains under pressure until its next poll), so every entry
    // here still holds its operation.
    var index = batch.pending.head;
    while (index != .none) : (index = batch.storage[index.toIndex()].pending.node.next) {
        w.awaited += 1;
        loop_internal.cancelPending(&w.processor.loop, .of(batch, index.toIndex()));
    }
    while (w.awaited > 0) _ = w.park(.empty, null);
}

/// Parks until the kernel gives an operation back; cancelable, and ends at
/// `deadline`.
fn wait(batch: *Io.Batch, deadline: ?Io.Clock.Timestamp) error{Canceled}!Ended {
    var w: Waiter = .of(batch, 1);
    w.enter();
    defer w.leave(.complete);
    return w.park(.any, deadline);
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
                settle(batch, index, outcome, .complete);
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

// The batch's lists: the task's alone, in a call on its processor.

/// Moves what the kernel gave back until now into the lists, oldest first,
/// the canceled `where`. Before every look at the lists: the processor
/// touches none of them (`completed`).
fn take(batch: *Io.Batch, where: Where) void {
    if (batch.pending.head == .none) return;
    var last = Held.of(batch).returned;
    if (last == .none) return;
    const none: Held = .{ .returned = .none };
    none.keep(batch);
    // Each entry links to the one given back before it: turned round first.
    var oldest: Index = .none;
    while (last != .none) {
        const previous = pending.relink(&batch.storage[last.toIndex()].pending, oldest);
        oldest = last;
        last = previous;
    }
    while (oldest != .none) {
        const index = oldest;
        const entry = &batch.storage[index.toIndex()].pending;
        oldest = pending.relink(entry, .none);
        settle(batch, index, pending.outcomeOf(entry), where);
    }
}

/// The pending operation at `index` ended with `outcome`: it leaves for the
/// list its end names, and the last one lets go of the task.
fn settle(batch: *Io.Batch, index: Index, outcome: pending.Outcome, where: Where) void {
    const entry = batch.storage[index.toIndex()].pending;
    removePending(batch, index);
    switch (outcome) {
        .result => |result| complete(batch, index, result),
        .canceled => switch (where) {
            .to_submitted => resubmit(batch, index, pending.unpack(&entry)),
            .to_unused => unuse(batch, index),
            .complete => complete(batch, index, closedUnder(entry.tag)),
        },
    }
    if (batch.pending.head != .none) return;
    Scheduler.current().?.pins -= 1;
    batch.userdata = null;
}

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
        // Held on this processor until the task has taken everything back.
        t.pins += 1;
        const held: Held = .{ .returned = .none };
        held.keep(batch);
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

/// A completion from the kernel, on the batch's processor, whichever thread
/// holds it: the sink every processor's loop delivers batch completions to.
/// The batch's task may be running its own code on another thread, so this
/// writes the entry, which is the kernel holder's until the task takes it,
/// and the batch's word, which only the runtime reads; no list.
pub fn completed(context: *anyopaque, token: pending.Token, outcome: pending.Outcome) void {
    _ = context;
    const batch = token.batch();
    const index: Index = .fromIndex(token.index());
    const entry = token.pending();
    Scheduler.processor().?.release(perform.descriptorOf(.{ .io = pending.unpack(entry) }).?);
    switch (Held.of(batch)) {
        .waiter => |w| {
            pending.finish(entry, outcome, w.returned);
            w.returned = index;
            w.arrived();
        },
        .returned => |last| {
            pending.finish(entry, outcome, last);
            const held: Held = .{ .returned = index };
            held.keep(batch);
        },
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
