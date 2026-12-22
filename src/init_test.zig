//! A runtime's one step into being: `init` starts it whole, or leaves
//! nothing.
const std = @import("std");
const testing = std.testing;

const Core = @import("runtime/Core.zig");
const Runtime = @import("Runtime.zig");
const Scheduler = @import("Scheduler.zig");

const options: Runtime.Options = .{
    .workers = 2,
    .monitor = true,
    .max_tasks = 4,
    .stack_size = .fromRaw(256 << 10),
    .stack_classes = &.{.{ .size = .fromRaw(512 << 10), .count = 1 }},
};

/// The threads the system has left for the runtime under test.
const Threads = struct {
    var left: usize = 0;
    var refused: bool = false;

    fn granted() bool {
        if (left == 0) {
            refused = true;
            return false;
        }
        left -= 1;
        return true;
    }
};

fn nothingLeft(gpa: *const testing.FailingAllocator, lending: @TypeOf(Scheduler.lending.load(.monotonic))) !void {
    try testing.expectEqual(gpa.allocated_bytes, gpa.freed_bytes);
    // The calling thread holds no processor, so it can home another runtime.
    try testing.expect(Scheduler.processor() == null);
    try testing.expect(Scheduler.lending.load(.monotonic).eql(lending));
}

fn one() u32 {
    return 1;
}

/// A runtime just made runs a task with no other call first.
fn runs(r: *Runtime) !void {
    const io = r.io();
    var future = try io.concurrent(one, .{});
    try testing.expectEqual(@as(u32, 1), future.await(io));
}

test "a failed init at each allocation and each thread leaves nothing" {
    if (!Scheduler.supported) return error.SkipZigTest;
    const lending = Scheduler.lending.load(.monotonic);
    var allocation: usize = 0;
    while (true) : (allocation += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = allocation });
        var r: Runtime = undefined;
        if (r.init(failing.allocator(), options)) {
            defer r.deinit();
            try runs(&r);
        } else |err| {
            if (err == error.BackendUnavailable) return error.SkipZigTest;
            try testing.expectEqual(@as(Runtime.InitError, error.OutOfMemory), err);
        }
        try nothingLeft(&failing, lending);
        if (!failing.has_induced_failure) break;
    }
    try testing.expect(allocation > 0);

    Core.thread_for_test.store(&Threads.granted, .release);
    defer Core.thread_for_test.store(null, .release);
    var threads: usize = 0;
    while (true) : (threads += 1) {
        Threads.left = threads;
        Threads.refused = false;
        var counting: testing.FailingAllocator = .init(testing.allocator, .{});
        var r: Runtime = undefined;
        if (r.init(counting.allocator(), options)) {
            defer r.deinit();
            try testing.expect(!Threads.refused);
            try runs(&r);
        } else |err| try testing.expectEqual(@as(Runtime.InitError, error.SystemResources), err);
        try nothingLeft(&counting, lending);
        if (!Threads.refused) break;
    }
    // Two workers and the monitor.
    try testing.expectEqual(@as(usize, 3), threads);
}
