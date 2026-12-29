//! Running a call where it holds up no worker: on a lane, the task parked
//! meanwhile; inline when the runtime has no lanes or the caller is a
//! thread outside the runtime; on the worker inside a blocking bracket,
//! which the monitor can rescue by handing on the processor; or "borrowed": std's code run on the worker
//! itself, for calls that never block.
const builtin = @import("builtin");
const std = @import("std");

const Task = @import("../scheduler/Task.zig");
const Scheduler = @import("../Scheduler.zig");
const Lanes = @import("../Lanes.zig");
const aegis = @import("aegis");

/// Tests only: called by a cancelable lane call of a task between publishing
/// its cancel hook and submitting its job, where a test lands a cancel.
pub var window_for_test: aegis.Atomic(?*const fn (t: *Task) void) = .init(null);

fn ReturnOf(comptime F: type) type {
    return @typeInfo(@typeInfo(F).pointer.child).@"fn".return_type.?;
}

/// Whether a result type can carry `error.Canceled`.
pub fn cancelable(comptime R: type) bool {
    return switch (@typeInfo(R)) {
        .error_union => |eu| for (@typeInfo(eu.error_set).error_set.error_names orelse return true) |name| {
            if (std.mem.eql(u8, name, "Canceled")) break true;
        } else false,
        else => false,
    };
}

fn isCanceled(comptime R: type, result: R) bool {
    if (comptime !cancelable(R)) return false;
    if (result) |_| return false else |err| return err == error.Canceled;
}

pub const OffloadError = error{ Canceled, ConcurrencyUnavailable };

pub fn Result(comptime F: type) type {
    const R = ReturnOf(F);
    return switch (@typeInfo(R)) {
        .error_union => |eu| (eu.error_set || OffloadError)!eu.payload,
        else => OffloadError!R,
    };
}

/// Fixed std.Io slots keep their specified result and cancellation shape.
pub fn call(lanes: *Lanes, lane: Lanes.Lane, func: anytype, args: anytype) ReturnOf(@TypeOf(func)) {
    return perform(ReturnOf(@TypeOf(func)), false, false, lanes, lane, func, args);
}

/// Termination has capacity independent of occupied ordinary wait slots.
pub fn control(lanes: *Lanes, lane: Lanes.Lane, func: anytype, args: anytype) ReturnOf(@TypeOf(func)) {
    return perform(ReturnOf(@TypeOf(func)), false, true, lanes, lane, func, args);
}

/// A refused raw call never ran; all result shapes report the refusal.
pub fn fallible(lanes: *Lanes, lane: Lanes.Lane, func: anytype, args: anytype) Result(@TypeOf(func)) {
    if (!lanes.started) return error.ConcurrencyUnavailable;
    if (Scheduler.current() == null and !lanes.inlined()) return fromThread(Result(@TypeOf(func)), true, false, lanes, lane, func, args);
    return perform(Result(@TypeOf(func)), true, false, lanes, lane, func, args);
}

/// A caller outside the fiber scheduler still submits raw work to its lane.
/// Its stack remains pinned through completion and executor group retirement.
fn fromThread(comptime R: type, comptime raw: bool, comptime control_: bool, lanes: *Lanes, lane: Lanes.Lane, func: anytype, args: anytype) R {
    const Call = struct {
        const Self = @This();
        job: Lanes.Job,
        func: @TypeOf(func),
        args: @TypeOf(args),
        result: R = undefined,
        finished: aegis.Signal(void) = .init(),

        fn run(job: *Lanes.Job) void {
            const c: *Self = @alignCast(@fieldParentPtr("job", job)); // safe: the waiting caller owns the record
            c.result = @call(.auto, c.func, c.args);
        }
        fn done(job: *Lanes.Job) void {
            const c: *Self = @alignCast(@fieldParentPtr("job", job)); // safe: the caller retains it through executor retirement
            aegis.assert.invariant(c.finished.set(Scheduler.system(), {}), "a lane call finishes once a round");
        }
    };
    var c: Call = .{
        .job = undefined,
        .func = func,
        .args = args,
    };
    while (true) {
        c.job = .{ .run = Call.run, .done = Call.done, .lane = lane, .control = control_ };
        // A new round, a new signal: the last round's set has returned (`held` below).
        c.finished = .init();
        while (!lanes.admit(&c.job)) {
            if (comptime raw) return error.ConcurrencyUnavailable;
            std.Thread.yield() catch std.atomic.spinLoopHint();
        }
        lanes.submit(&c.job);
        _ = c.finished.waitUncancelable(Scheduler.system());
        // Completion precedes the executor releasing its group token. No
        // cancelable wait may abandon the caller's frame in this interval.
        while (c.job.held()) std.Thread.yield() catch std.atomic.spinLoopHint();
        lanes.retire(&c.job);
        if (!c.job.rejected) return c.result;
        if (comptime raw) return error.ConcurrencyUnavailable;
        if (!c.job.short) @panic("reactor: admitted executor violated its capacity guarantee");
        // No thread could be had for the call (`Lanes`): a fixed signature
        // has no error for it, so it waits, as for admission.
        std.Thread.yield() catch std.atomic.spinLoopHint();
    }
}

fn perform(comptime R: type, comptime raw: bool, comptime control_: bool, lanes: *Lanes, lane: Lanes.Lane, func: anytype, args: anytype) R {
    if (comptime !raw) aegis.assert.invariant(lanes.started, "lanes.started");
    if (lanes.inlined()) return direct(lanes, lane, func, args);
    const t = Scheduler.current() orelse return fromThread(R, raw, control_, lanes, lane, func, args);
    // The caller is woken by its own scheduler: a task of another runtime
    // may call this one's lanes.
    const owner = Scheduler.processor().?.scheduler;
    const previous_lane = t.lane;
    t.lane = lane;
    defer t.lane = previous_lane;
    const Call = struct {
        const Self = @This();

        job: Lanes.Job,
        func: @TypeOf(func),
        args: @TypeOf(args),
        result: R = undefined,
        task: *Task,
        scheduler: *Scheduler,
        lanes: *Lanes,
        hook: Task.Hook = .{ .cancel = cancelHook },
        after: Scheduler.After = .{ .run = submit },

        fn run(job: *Lanes.Job) void {
            const c: *Self = @alignCast(@fieldParentPtr("job", job)); // safe: the field belongs to this record
            c.result = @call(.auto, c.func, c.args);
        }

        fn done(job: *Lanes.Job) void {
            const c: *Self = @alignCast(@fieldParentPtr("job", job)); // safe: the field belongs to this record
            c.scheduler.ready(c.task, .completed);
        }

        fn cancelHook(hook: *Task.Hook, task: *Task) void {
            _ = task;
            const c: *Self = @alignCast(@fieldParentPtr("hook", hook)); // safe: the field belongs to this record
            c.lanes.cancel(&c.job);
        }

        /// Off the task's stack: hand the call to the lane.
        fn submit(after: *Scheduler.After, task: *Task) void {
            _ = task;
            const c: *Self = @alignCast(@fieldParentPtr("after", after)); // safe: the field belongs to this record
            c.lanes.submit(&c.job);
        }
    };
    var c: Call = .{
        .job = undefined,
        .func = func,
        .args = args,
        .task = t,
        .scheduler = owner,
        .lanes = lanes,
    };
    while (true) {
        c.job = .{ .run = Call.run, .done = Call.done, .lane = lane, .priority = t.policy.priority, .control = control_ };
        while (!lanes.admit(&c.job)) {
            if (comptime raw) return error.ConcurrencyUnavailable;
            if (comptime cancelable(R)) if (t.takeCancel()) return error.Canceled;
            Scheduler.yield();
        }
        if (comptime cancelable(R)) t.enterWait(&c.hook) catch {
            c.job.pending.store(.fromRaw(0), .release);
            lanes.retire(&c.job);
            return error.Canceled;
        };
        if (builtin.is_test and comptime cancelable(R)) if (window_for_test.load(.acquire)) |window| window(t);
        Scheduler.park(&c.after);
        t.leaveWait();
        // The executor lets go of the job's group just after the call returns.
        while (c.job.held()) Scheduler.yield();
        lanes.retire(&c.job);
        if (!c.job.rejected) break;
        if (comptime raw) return error.ConcurrencyUnavailable;
        if (!c.job.short) @panic("reactor: admitted executor violated its capacity guarantee");
        // No thread could be had for the call (`Lanes`): a fixed signature
        // has no error for it, so it waits, as for admission.
        if (comptime cancelable(R)) if (t.takeCancel()) return error.Canceled;
        Scheduler.yield();
    }
    if (comptime cancelable(R)) {
        if (c.job.dropped) return t.acknowledge();
        if (isCanceled(R, c.result)) t.acknowledged();
    }
    return c.result;
}

fn direct(lanes: *Lanes, lane: Lanes.Lane, func: anytype, args: anytype) ReturnOf(@TypeOf(func)) {
    lanes.countInline(lane);
    return @call(.auto, func, args);
}

/// std's code run on the calling worker, inside a blocking call's bracket:
/// should it block, the monitor hands the worker's processor to a spare
/// thread and the task goes on wherever it lands. For calls that may block
/// on a disk but never call back into their own `Io`. A cancelation point at
/// entry, which the task's budget pays for. Null when no bracket can be had
/// here (no handoff, or not on a task): nothing ran.
pub fn onWorker(func: anytype, args: anytype) ?ReturnOf(@TypeOf(func)) {
    const R = ReturnOf(@TypeOf(func));
    // Once the bracket is published, a spare may own the processor. Read
    // the task's cancel state first, then call std without touching it.
    if (comptime cancelable(R)) {
        if (Scheduler.current()) |t| if (t.takeCancel()) return @as(R, error.Canceled);
    }
    var b = Scheduler.enterBlocking() orelse return null;
    const result = @call(.auto, func, args);
    Scheduler.leaveBlocking(&b);
    if (comptime cancelable(R)) Scheduler.spend();
    return result;
}

/// std's code, or a call of the system's made here, run on the calling
/// worker: for calls that never block and never call back into their own
/// `Io`. A cancelation point at entry, which the task's budget pays for.
pub fn borrow(func: anytype, args: anytype) ReturnOf(@TypeOf(func)) {
    const R = ReturnOf(@TypeOf(func));
    if (comptime cancelable(R)) {
        if (Scheduler.current()) |t| if (t.takeCancel()) return error.Canceled;
    }
    const result = @call(.auto, func, args);
    if (comptime cancelable(R)) Scheduler.spend();
    return result;
}
