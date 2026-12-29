//! A cancel that lands in a cancelable wait after the wait publishes its
//! cancel hook and before the wait is in place (a futex waiter not linked
//! yet, a lane call not submitted yet) still ends the wait with
//! `error.Canceled`. Each wait has a test seam in that window (its
//! `window_for_test`), where the test cancels the task itself, so the
//! cancel lands there every run, not by timing. Before 0.10.2 both
//! cancels were lost: the futex waiter linked and parked with nobody left
//! to wake it, and the lane call ran on uncanceled (or, on a lane that had
//! made no thread yet, the cancel waited for an idle one forever). The
//! bound in each test only ends such a run; a passing run never reaches it.
const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const aegis = @import("aegis");

const Scheduler = @import("Scheduler.zig");
const supported = Scheduler.supported;
const Task = @import("scheduler/Task.zig");
const Runtime = @import("Runtime.zig");
const futex = @import("ops/futex.zig");
const lane_call = @import("ops/lane_call.zig");
const Lanes = @import("Lanes.zig");
const Raised = @import("sync/Raised.zig");
const blocking = @import("ext/blocking.zig").blocking;

/// The task a window cancels: armed by the task itself, taken once.
var armed: aegis.Atomic(?*Task) = .init(null);

fn cancelInWindow(t: *Task) void {
    if (armed.cmpxchgStrong(t, null, .acq_rel, .acquire) != null) return;
    t.requestCancel();
}

/// Ends a run whose cancel was lost; a passing run returns long before.
const bound: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };

fn waitInWindow(io: Io, word: *const u32) Io.Cancelable!void {
    armed.store(Scheduler.current().?, .release);
    defer armed.store(null, .release);
    return io.futexWaitTimeout(u32, word, 0, bound);
}

test "a cancel landing after a futex wait publishes its hook and before its waiter is linked ends the wait canceled" {
    if (!supported) return error.SkipZigTest;
    const runtime = try testing.allocator.create(Runtime);
    defer testing.allocator.destroy(runtime);
    runtime.init(testing.allocator, .{ .workers = 1, .max_tasks = 16, .offload = .none }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    defer runtime.deinit();
    const io = runtime.io();
    futex.window_for_test.store(&cancelInWindow, .release);
    defer futex.window_for_test.store(null, .release);
    var word: u32 = 0;
    var future = try io.concurrent(waitInWindow, .{ io, &word });
    try testing.expectError(error.Canceled, future.await(io));
    try testing.expectEqual(@as(?*Task, null), armed.load(.acquire));
}

/// The wake a window lands, taken once.
const Wake = struct {
    io: Io,
    word: *const u32,

    var armed_wake: aegis.Atomic(?*const Wake) = .init(null);

    fn inWindow() void {
        const wake = armed_wake.swap(null, .acq_rel) orelse return;
        wake.io.futexWake(u32, wake.word, 1);
    }
};

/// On a thread of `Threaded`'s: the runtime's wait, then what is left of
/// the cancel that ended it.
fn waitWokenAndCanceled(io: Io, word: *const u32) !void {
    try io.futexWait(u32, word, 0);
    try testing.expectError(error.Canceled, testing.io.checkCancel());
}

test "a thread's futex wait that a wake and a cancel reach at once is woken, and the cancel comes next" {
    if (!supported) return error.SkipZigTest;
    const runtime = try testing.allocator.create(Runtime);
    defer testing.allocator.destroy(runtime);
    runtime.init(testing.allocator, .{ .workers = 0, .max_tasks = 16, .offload = .none }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    defer runtime.deinit();
    var word: u32 = 0;
    const wake: Wake = .{ .io = runtime.io(), .word = &word };
    Wake.armed_wake.store(&wake, .release);
    futex.ended_for_test.store(&Wake.inWindow, .release);
    defer futex.ended_for_test.store(null, .release);
    var future = try testing.io.concurrent(waitWokenAndCanceled, .{ runtime.io(), &word });
    // Its kernel wait ends by the cancel, and the wake comes before it has
    // left its bucket.
    try future.cancel(testing.io);
    try testing.expect(Wake.armed_wake.load(.acquire) == null);
}

var ran: std.atomic.Value(bool) = .init(false);

fn atOnce() void {}

/// On the lane: only a cancel ends it before the bound.
fn untilCanceled() Io.Cancelable!void {
    ran.store(true, .release);
    const own = Io.Threaded.global_single_threaded.io();
    try own.sleep(bound.duration.raw, bound.duration.clock);
}

fn callInWindow(io: Io) lane_call.OffloadError!void {
    armed.store(Scheduler.current().?, .release);
    defer armed.store(null, .release);
    return blocking(io, .general, untilCanceled, .{});
}

test "a cancel landing after a lane call publishes its hook and before its job is submitted drops the call, canceled" {
    if (!supported) return error.SkipZigTest;
    const runtime = try testing.allocator.create(Runtime);
    defer testing.allocator.destroy(runtime);
    runtime.init(testing.allocator, .{ .workers = 1, .max_tasks = 16 }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    defer runtime.deinit();
    const io = runtime.io();
    // A call first, so the lane has made its threads: before 0.10.2 a cancel
    // reaching a lane that had made none waited for an idle one forever.
    try blocking(io, .general, atOnce, .{});
    lane_call.window_for_test.store(&cancelInWindow, .release);
    defer lane_call.window_for_test.store(null, .release);
    ran.store(false, .release);
    var future = try io.concurrent(callInWindow, .{io});
    try testing.expectError(error.Canceled, future.await(io));
    try testing.expect(!ran.load(.acquire));
    try testing.expectEqual(@as(?*Task, null), armed.load(.acquire));
}

fn cancelRefused(_: *Lanes, _: *Lanes.Job) void {
    const t = armed.swap(null, .acq_rel) orelse return;
    t.requestCancel();
}

fn callRefused(lanes: *Lanes) Io.Cancelable!void {
    armed.store(Scheduler.current().?, .release);
    defer armed.store(null, .release);
    return lane_call.call(lanes, .general, &untilCanceled, .{});
}

/// Ends the process of a run whose cancel waits for a thread that never
/// comes: it spins under the lane's lock, so nothing else can.
fn endUnlessDone(done: *const Raised) void {
    for (0..10_000) |_| {
        if (done.raised(.acquire)) return;
        testing.io.sleep(.fromMilliseconds(1), .awake) catch return;
    }
    std.process.exit(97);
}

test "a cancel landing after a lane that can make no thread refused a call, and before the call is over, ends it canceled" {
    if (!supported) return error.SkipZigTest;
    const runtime = try testing.allocator.create(Runtime);
    defer testing.allocator.destroy(runtime);
    runtime.init(testing.allocator, .{ .workers = 1, .max_tasks = 16 }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    defer runtime.deinit();
    const io = runtime.io();
    const lanes = &runtime.core.lanes;
    lanes.threaded[@backingInt(Lanes.Lane.general)].concurrent_limit = .nothing;
    var done: Raised = .{};
    const guard = try std.Thread.spawn(.{}, endUnlessDone, .{&done});
    defer {
        _ = done.raise(.release);
        guard.join();
    }
    Lanes.refused_for_test.store(&cancelRefused, .release);
    defer Lanes.refused_for_test.store(null, .release);
    ran.store(false, .release);
    var future = try io.concurrent(callRefused, .{lanes});
    try testing.expectError(error.Canceled, future.await(io));
    try testing.expect(!ran.load(.acquire));
    try testing.expectEqual(@as(?*Task, null), armed.load(.acquire));
}
