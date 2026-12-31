//! What a runtime's threads are called, where they run, and what the host is
//! told of them.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const Io = std.Io;

const Runtime = @import("Runtime.zig");
const Threads = Runtime.Threads;
const Cpus = @import("sys/thread.zig").Cpus;
const Scheduler = @import("Scheduler.zig");
const Driver = @import("testing/Driver.zig");

const os = builtin.target.os.tag;

/// What the hooks saw, by thread.
const Seen = struct {
    hooks: Threads.Hooks = .{ .started = started, .ending = ending },
    lock: Io.Mutex = .init,
    names: [8][64]u8 = @splat(@splat(0)),
    cpus: [8]?Cpus = @splat(null),
    begun: usize = 0,
    ended: usize = 0,
    workers: usize = 0,

    fn started(hooks: *Threads.Hooks, thread: Threads.Thread) void {
        const seen: *Seen = @alignCast(@fieldParentPtr("hooks", hooks)); // safe: the field belongs to this record
        seen.lock.lockUncancelable(testing.io);
        defer seen.lock.unlock(testing.io);
        name(&seen.names[seen.begun]);
        if (thread.kind == .worker) {
            seen.cpus[thread.number] = Cpus.now();
            seen.workers += 1;
        }
        seen.begun += 1;
    }

    fn ending(hooks: *Threads.Hooks, _: Threads.Thread) void {
        const seen: *Seen = @alignCast(@fieldParentPtr("hooks", hooks)); // safe: the field belongs to this record
        seen.lock.lockUncancelable(testing.io);
        defer seen.lock.unlock(testing.io);
        seen.ended += 1;
    }

    fn has(seen: *const Seen, wanted: []const u8) bool {
        for (seen.names[0..seen.begun]) |*each| if (std.mem.eql(u8, std.mem.sliceTo(each, 0), wanted)) return true;
        return false;
    }
};

/// The calling thread's name, where a test reads it.
fn name(out: *[64]u8) void {
    if (os == .linux) {
        _ = std.os.linux.prctl(@backingInt(std.os.linux.PR.GET_NAME), @intFromPtr(out), 0, 0, 0);
    } else if (comptime os.isDarwin()) {
        _ = std.c.pthread_getname_np(std.c.pthread_self(), out[0..63 :0].ptr, 64);
    }
}

fn start(r: *Runtime, options: Runtime.Options) !void {
    if (!Scheduler.supported) return error.SkipZigTest;
    return r.init(testing.allocator, options) catch |err| switch (err) {
        error.BackendUnavailable => error.SkipZigTest,
        else => |e| e,
    };
}

test "each thread is named, and told of as it starts and ends" {
    var seen: Seen = .{};
    var r: Runtime = undefined;
    try start(&r, .{ .workers = 2, .monitor = true, .max_tasks = 4, .threads = .{ .name = "pool", .hooks = &seen.hooks } });
    r.deinit();
    try testing.expectEqual(2, seen.workers);
    try testing.expect(seen.begun >= 3);
    try testing.expectEqual(seen.begun, seen.ended);
    if (os == .linux or os.isDarwin()) for ([_][]const u8{ "pool-1", "pool-2", "pool-m" }) |wanted| try testing.expect(seen.has(wanted));
}

fn sees(cpus: *?Cpus) void {
    cpus.* = Cpus.now();
}

test "a worker is held to its CPU, and neither the home thread nor a lane's is" {
    if (!Threads.holds_cpus) {
        var r: Runtime = undefined;
        try testing.expectError(if (Scheduler.supported) error.CpuUnavailable else error.BackendUnavailable, r.init(testing.allocator, .{ .workers = 1, .threads = .{ .cpus = &.{0} } }));
        return;
    }
    const before = Cpus.now().?;
    const cpu = for (0..1024) |cpu| {
        if ((Threads{ .cpus = &.{@intCast(cpu)} }).available()) break @as(u16, @intCast(cpu));
    } else return error.NoCpu;
    try testing.expectEqual(before, Cpus.now().?);
    var seen: Seen = .{};
    var r: Runtime = undefined;
    try start(&r, .{ .workers = 2, .max_tasks = 8, .threads = .{ .cpus = &.{cpu}, .hooks = &seen.hooks } });
    {
        defer r.deinit();
        const io = r.io();
        var lane: ?Cpus = null;
        // From a worker, whose lane call makes the lane's threads: the home
        // thread waits outside the runtime meanwhile.
        const Call = struct {
            fn run(on: Io, out: *?Cpus) anyerror!void {
                return @import("reactor.zig").blocking(on, .general, sees, .{out});
            }
            fn outside(on: Io, out: *?Cpus, failed: *?anyerror) void {
                var task = on.concurrent(run, .{ on, out }) catch |err| {
                    failed.* = err;
                    return;
                };
                task.await(on) catch |err| {
                    failed.* = err;
                };
            }
        };
        var failed: ?anyerror = null;
        const thread = try std.Thread.spawn(.{}, Call.outside, .{ io, &lane, &failed });
        thread.join();
        if (failed) |err| return err;
        try testing.expectEqual(before, lane.?);
        try testing.expectEqual(before, Cpus.now().?);
    }
    for (seen.cpus[1..3]) |held| try testing.expectEqual(Cpus.only(cpu).?, held.?);
}

test "a CPU no machine has is refused before a thread is made" {
    if (!Threads.holds_cpus or !Scheduler.supported) return error.SkipZigTest;
    var seen: Seen = .{};
    var r: Runtime = undefined;
    try testing.expectError(error.CpuUnavailable, r.init(testing.allocator, .{ .workers = 1, .threads = .{ .cpus = &.{std.math.maxInt(u16)}, .hooks = &seen.hooks } }));
    try testing.expectEqual(0, seen.begun);
}

test "a worker's time is what it waited and what it did not" {
    if (!Scheduler.supported) return error.SkipZigTest;
    var d: Driver = undefined;
    try d.init(testing.allocator, 0, .{ .max_tasks = 4, .offload = .none, .measure_busy = true });
    defer d.deinit();
    const io = d.io();
    const before = d.runtime.worker(0).time.?;
    // Virtual time moves only while the processor waits.
    try io.sleep(.fromMilliseconds(5), .awake);
    const after = d.runtime.worker(0).time.?;
    try testing.expectEqual(5 * std.time.ns_per_ms, after.waited.nanoseconds - before.waited.nanoseconds);
    try testing.expectEqual(before.busy.nanoseconds, after.busy.nanoseconds);
    d.virtual.advance(.fromMilliseconds(3));
    try testing.expectEqual(3 * std.time.ns_per_ms, d.runtime.worker(0).time.?.busy.nanoseconds - after.busy.nanoseconds);
}

test "a worker's time is not measured unless asked, and its queue is seen all the same" {
    if (!Scheduler.supported) return error.SkipZigTest;
    var d: Driver = undefined;
    try d.init(testing.allocator, 0, .{ .max_tasks = 4, .offload = .none });
    defer d.deinit();
    const io = d.io();
    try testing.expectEqual(null, d.runtime.worker(0).time);
    try testing.expectEqual(0, d.runtime.stats().queued);
    // As one with workers does: a runtime of one processor keeps every task there.
    d.runtime.core.scheduler.scheduling = .stealing;
    var tasks: [3]Io.Future(void) = undefined;
    for (&tasks) |*task| task.* = try io.concurrent(nothing, .{});
    // The one started last runs next, and no other processor may take it.
    try testing.expectEqual(2, d.runtime.worker(0).queued);
    for (&tasks) |*task| task.await(io);
    try testing.expectEqual(0, d.runtime.worker(0).queued);
}

fn nothing() void {}
