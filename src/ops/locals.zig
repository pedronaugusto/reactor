//! Where the values of `TaskLocal` are kept: on the task whose code runs,
//! or on the thread, where no task a runtime started runs. A task keeps one
//! pointer to the last value set; the values stand in the frames of the
//! `with` calls under way.
//!
//! A task's are for code on its own stack alone. A scheduler that runs
//! stacks of its own inside a task (a simulation) calls from frames that are
//! not the task's, and may leave one `with` for another before the first
//! ends: such a frame has no place here.
const assert = @import("aegis").assert.invariant;
const Scheduler = @import("../Scheduler.zig");
const Local = @import("../scheduler/Local.zig");
const Task = @import("../scheduler/Task.zig");

threadlocal var of_thread: ?*Local = null;

/// `of_thread` of the calling thread, read afresh at every call, as
/// `Scheduler.seatNow` is and for its reasons.
noinline fn threadNow() *?*Local {
    return asm volatile (""
        : [address] "=r" (-> *?*Local),
        : [of_thread] "0" (&of_thread),
    );
}

/// Whose values the calling code sets and sees.
pub const Place = union(enum) {
    /// A task a runtime started, on its own stack.
    task: *Task,
    /// No such task: a runtime's root, whose stack is its thread's, or any
    /// other thread.
    thread,
    /// A stack that is not that of the task it runs in.
    foreign,

    pub fn now() Place {
        const t = Scheduler.runningTask() orelse return .thread;
        if (t.stack == null) return .thread;
        const stack = Scheduler.processorOf(t).?.scheduler.stackOf(t);
        const frame = @frameAddress();
        return if (frame >= stack.bottom and frame < stack.top) .{ .task = t } else .foreign;
    }

    /// The last value set here; null for `foreign`. For a thread, of the
    /// thread that asks.
    fn last(place: Place) ?*?*Local {
        return switch (place) {
            .task => |t| &t.locals,
            .thread => threadNow(),
            .foreign => null,
        };
    }

    /// `local` is the last value from here on, until `drop`. Not `foreign`.
    pub fn put(place: Place, local: *Local) void {
        const head = place.last().?;
        local.previous = head.*;
        head.* = local;
    }

    /// The value `put` before `local` is the last again. A task's `with`
    /// calls end in the order their frames do; a thread's do not where
    /// another scheduler moved the frame or ran another's `with` meanwhile,
    /// and to go on would leave a pointer to a frame that is gone.
    pub fn drop(place: Place, local: *Local) void {
        const head = place.last().?;
        if (head.* != local) @panic("reactor: a TaskLocal.with ended on another thread than it began on, or before one begun after it: its Io's tasks are not reactor's");
        head.* = local.previous;
    }
};

/// The value of `key` the calling code sees.
pub fn find(key: *const anyopaque) ?*const anyopaque {
    const head = Place.now().last() orelse return null;
    var at = head.*;
    while (at) |local| : (at = local.previous) if (local.key == key) return local.value;
    return null;
}

/// The calling code's values, out of sight while a task's function runs on
/// its caller's stack: a new task has none, wherever it runs.
pub const Hidden = struct {
    place: Place,
    kept: ?*Local,

    pub fn begin() Hidden {
        const place: Place = .now();
        const head = place.last() orelse return .{ .place = place, .kept = null };
        defer head.* = null;
        return .{ .place = place, .kept = head.* };
    }

    pub fn end(hidden: Hidden) void {
        const head = hidden.place.last() orelse return;
        assert(head.* == null, "head.* == null");
        head.* = hidden.kept;
    }
};
