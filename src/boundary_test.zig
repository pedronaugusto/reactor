//! Sizes and deadlines that come from the caller, at the far end of their
//! range: refused or saturated, never wrapped.
const std = @import("std");
const testing = std.testing;
const Io = std.Io;

const Loop = @import("Loop.zig");
const Runtime = @import("Runtime.zig");
const reactor = @import("reactor.zig");
const stacks_ = @import("scheduler/stacks.zig");
const clock = @import("clock.zig");
const loop_internal = @import("loop/internal.zig");
const Fake = @import("testing/Fake.zig");

test "a task count past what slabs can number is refused" {
    // The slab count rounds the task count up; at the top of the range that sum wrapped.
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    // Linux without guard regions counts the mappings first and refuses the count itself.
    if (stacks_.init(failing.allocator(), .{ .count = std.math.maxInt(u32), .size = .fromRaw(64 << 10) })) |_| {
        return error.TestUnexpectedResult;
    } else |err| switch (err) {
        error.OutOfMemory, error.TooManyTasks => {},
        else => return err,
    }
}

test "a stack size past the address space is refused" {
    try testing.expectError(error.SystemResources, stacks_.init(testing.allocator, .{ .count = 4, .size = .fromRaw(std.math.maxInt(usize)) }));
    try testing.expectError(error.SystemResources, stacks_.init(testing.allocator, .{ .count = 4, .size = .fromRaw(1 << 62) }));
}

test "a deadline beyond the end of the timeline waits and cancels" {
    var virtual: clock.Virtual = .{};
    var fake = Fake.init(testing.allocator, .{ .seeded = .{ .seed = 1, .virtual = &virtual } });
    defer fake.deinit();
    var loop: Loop = undefined;
    loop_internal.initWith(&loop, testing.allocator, .{ .custom = fake.custom() }, .{ .virtual = &virtual }, 4);
    defer loop.deinit();
    const far: Io.Clock.Timestamp = .{ .clock = .awake, .raw = .{ .nanoseconds = std.math.maxInt(i96) } };
    var timer: Loop.Op = .{ .backend = .{ .kind = .{ .timer = far } } };
    try loop.submit(&timer);
    // Armed at the end of the timeline: a wait is long but never negative or wrapped.
    const left = loop.nextTimeout().?;
    try testing.expect(left.nanoseconds > 0);
    try testing.expectEqual(@as(u32, 0), try loop.run(.nowait));
    loop.cancel(&timer);
    var reaped: [1]*Loop.Op = undefined;
    try testing.expectEqual(@as(usize, 1), loop.reap(&reaped).len);
    try testing.expectError(error.Canceled, timer.backend.result.timer);
}

test "a worker count past the processors a runtime can number is refused" {
    var runtime: Runtime = undefined;
    try testing.expectError(error.SystemResources, runtime.init(testing.allocator, .{ .workers = std.math.maxInt(u16) }));
}

const longest: Io.Timeout = .{ .duration = .{ .raw = .max, .clock = .awake } };
const past: Io.Timeout = .{ .duration = .{ .raw = .{ .nanoseconds = std.math.minInt(i96) }, .clock = .awake } };

/// Every kind of wait with a span at each end of std's range: the longest is
/// ended by what it waits for or by a cancel, the most negative at once.
fn waitsAtTheEnds(io: Io) !void {
    var wake = try reactor.Wake.init(io);
    defer wake.deinit(io);
    try testing.expectError(error.Timeout, wake.wait(io, past));
    wake.signal();
    try wake.wait(io, longest);

    const address: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var connected = try reactor.net.connect(io, &listener.socket.address, .{ .timeout = longest });
    defer connected.stream.deinit(io);
    const accepted = try listener.accept(io);
    defer accepted.close(io);

    var pool = try reactor.net.Receiver.Pool.init(testing.allocator, io, .{ .buffers = 4 });
    defer pool.deinit(testing.allocator, io);
    var receiver = reactor.net.Receiver.init(io, &pool, accepted.socket.handle);
    defer receiver.deinit(io);
    try testing.expectError(error.Timeout, receiver.next(io, past));
    var buffer: [8]u8 = undefined;
    var writer = connected.stream.borrow().writer(io, &buffer);
    try writer.interface.writeAll("ready");
    try writer.interface.flush();
    const bytes = try receiver.next(io, longest);
    try testing.expectEqualStrings("ready", bytes);
    receiver.release(bytes);
}

test "a wait of any span ends by what it waits for, and a negative one at once" {
    try waitsAtTheEnds(testing.io);
}

test "a wait of any span on a runtime ends by what it waits for, and a negative one at once" {
    if (!@import("Scheduler.zig").supported) return error.SkipZigTest;
    var r: Runtime = undefined;
    r.init(testing.allocator, .{ .workers = 1, .max_tasks = 16, .stack_size = .fromRaw(256 << 10) }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    defer r.deinit();
    const io = r.io();
    try waitsAtTheEnds(io);
    // A sleep and a futex wait, each the runtime's own.
    try past.sleep(io);
    var sleeping = io.concurrent(Io.Timeout.sleep, .{ longest, io }) catch return error.SkipZigTest;
    try io.sleep(.fromMilliseconds(5), .awake);
    try testing.expectError(error.Canceled, sleeping.cancel(io));
    var word: u32 = 0;
    try io.futexWaitTimeout(u32, &word, 0, past);
    const Waking = struct {
        fn wake(task_io: Io, w: *u32) void {
            @atomicStore(u32, w, 1, .release);
            task_io.futexWake(u32, w, 1);
        }
    };
    var waking = try io.concurrent(Waking.wake, .{ io, &word });
    defer waking.await(io);
    while (@atomicLoad(u32, &word, .acquire) == 0) try io.futexWaitTimeout(u32, &word, 0, longest);
}

test "the timeline's points and spans clamp at their ends" {
    const end = std.math.maxInt(u64);
    try testing.expectEqual(@as(u64, 0), clock.awakeOf(.{ .nanoseconds = -1 }).raw());
    try testing.expectEqual(@as(u64, end), clock.awakeOf(.{ .nanoseconds = std.math.maxInt(i96) }).raw());
    try testing.expectEqual(@as(u64, 0), clock.spanOf(.{ .nanoseconds = std.math.minInt(i96) }).raw());
    try testing.expectEqual(@as(u64, end), clock.spanOf(.max).raw());
    try testing.expectEqual(@as(u64, 7000), clock.awakeAt(.fromRaw(7)).raw());
    try testing.expectEqual(@as(u64, end), clock.awakeAt(.fromRaw(end)).raw());
    try testing.expect(clock.spent(.zero) and clock.spent(.{ .nanoseconds = -1 }) and !clock.spent(.fromNanoseconds(1)));
}
