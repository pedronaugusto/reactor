//! What reactor's runtime does to a loop beyond its public interface:
//! build one over a given backend and clock, and hand a batch's
//! operations to its backend.
const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;

const aegis = @import("aegis");
const Loop = @import("../Loop.zig");
const backend = @import("../backend.zig");
const clock = @import("../clock.zig");

/// A loop over `b` and `source`, which frees with `gpa`: the runtime's tests give it the seeded
/// fake and a virtual clock.
pub fn initWith(l: *Loop, gpa: std.mem.Allocator, b: backend.Backend, source: clock.Source, max_ops: u32) void {
    l.* = .{
        .gpa = gpa,
        .backend = b,
        .clock = source,
        .wheel = .init(source.ticks()),
        .max_ops = max_ops,
        .owner = std.Thread.getCurrentId(),
    };
}

/// Where the loop's batch completions go.
pub fn setBatchSink(l: *Loop, sink: Loop.BatchSink) void {
    l.batch_sink = sink;
}

/// Whether a batch's `operation` can wait in this loop's kernel queue;
/// the rest run as std's own code.
pub fn canPend(l: *const Loop, operation: Io.Operation) bool {
    return l.backend.canPend(operation);
}

/// One operation of a batch, kept in the batch's own storage: null while
/// the kernel holds it, else its outcome, which it had at once.
pub fn submitPending(l: *Loop, token: backend.pending.Token, operation: Io.Operation) backend.SubmitError!?backend.pending.Outcome {
    if (l.full()) return error.SystemResources;
    const outcome = try l.backend.submitPending(token, operation);
    if (outcome == null) l.in_flight += 1;
    return outcome;
}

pub fn cancelPending(l: *Loop, token: backend.pending.Token) void {
    l.backend.cancelPending(token);
}

/// Submits `o`, a timer for `at`, which is always taken: one of the `real` or
/// `boot` clock's the kernel has no room for is kept on the loop's own wheel,
/// as far ahead as it is now (`onWheel`).
pub fn submitTimer(l: *Loop, o: *Loop.Op, at: Io.Clock.Timestamp) void {
    o.backend.kind = .{ .timer = at };
    l.submit(o) catch {
        o.backend.kind = .{ .timer = onWheel(l, at) };
        l.submit(o) catch aegis.assert.never("the wheel has room for every timer");
    };
}

/// `at` on the awake clock, whose timers are on the loop's wheel: right until
/// `at`'s own clock is set, which the wheel does not hear of.
pub fn onWheel(l: *const Loop, at: Io.Clock.Timestamp) Io.Clock.Timestamp {
    return .{ .clock = .awake, .raw = clock.carried(at.raw, l.clock.now(at.clock), l.clock.now(.awake)).toTimestamp() };
}

/// The caller owns source on this thread and retains both loops until all
/// source completions drain. The scheduler uses this only within one runtime;
/// independent runtimes use ordinary wake, which retains no target pointer.
pub fn wakeFrom(l: *Loop, source: *Loop) void {
    _ = l.woken.raise(.acq_rel);
    if (comptime builtin.target.os.tag == .linux) if (source != l and source.backend == .io_uring and l.backend == .io_uring) {
        if (source.backend.io_uring.messageWake(l.backend.io_uring)) return;
    };
    l.backend.wake();
}
