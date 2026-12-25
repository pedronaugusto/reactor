//! The runtime's tasks, timers, futexes, groups and cancellation, on the
//! seeded fake (`Driver`, virtual time) and on real worker threads over the
//! idle fake (`Threads`, real time); shakedown's conformance suite on both.
const builtin = @import("builtin");
const std = @import("std");
const cancel = @import("testing/cancel.zig");
const current_thread = @import("testing/thread.zig");
const getaddrinfo = @import("sys/getaddrinfo.zig");
const stub = @import("ops/resolve.zig");
const reactor = @import("reactor.zig");
const testing = std.testing;
const Io = std.Io;
const shakedown = @import("shakedown");

const Scheduler = @import("Scheduler.zig");
const Task = @import("scheduler/Task.zig");
const supported = Scheduler.supported;
const Driver = @import("testing/Driver.zig");
const Threads = @import("testing/Threads.zig");

fn skipWithoutFibers() !void {
    if (!supported) return error.SkipZigTest;
}

const Runtime = @import("Runtime.zig");
const blocking = @import("ext/blocking.zig").blocking;

const options = @import("runtime/options.zig");

const small: Runtime.Options = .{ .max_tasks = 256, .stack_size = .fromRaw(256 << 10), .offload = .none };

test "default workers: a quarter of the CPUs on Darwin, all but the home thread elsewhere" {
    try testing.expectEqual(@as(u16, 0), options.defaultWorkers(.macos, 1));
    try testing.expectEqual(@as(u16, 1), options.defaultWorkers(.macos, 2));
    try testing.expectEqual(@as(u16, 2), options.defaultWorkers(.macos, 8));
    try testing.expectEqual(@as(u16, 4), options.defaultWorkers(.macos, 16));
    try testing.expectEqual(@as(u16, 8), options.defaultWorkers(.macos, 32));
    try testing.expectEqual(@as(u16, 0), options.defaultWorkers(.linux, 1));
    try testing.expectEqual(@as(u16, 7), options.defaultWorkers(.linux, 8));
    try testing.expectEqual(@as(u16, 255), options.defaultWorkers(.linux, 4096));
    try testing.expectEqual(@as(u16, 15), options.defaultWorkers(.windows, 16));
}

test "a sleep on the driver moves virtual time by exactly its length" {
    try skipWithoutFibers();
    var d: Driver = undefined;
    try d.init(testing.allocator, 1, small);
    defer d.deinit();
    const io = d.io();
    const before = d.elapsed();
    try io.sleep(.fromMilliseconds(250), .awake);
    const slept = d.elapsed() - before;
    try testing.expect(slept >= 250 * std.time.ns_per_ms);
    try testing.expect(slept < 251 * std.time.ns_per_ms);
}

/// Locks of standard error by a task whose cancel is in already.
const CanceledLock = struct {
    fn wait(io: Io) Io.Cancelable!void {
        cancel.requested(io);
        _ = try io.vtable.lockStderr(io.userdata, null);
        io.unlockStderr();
    }

    fn look(io: Io) Io.Cancelable!void {
        cancel.requested(io);
        _ = try io.vtable.tryLockStderr(io.userdata, null) orelse return;
        io.unlockStderr();
    }
};

test "a lock of standard error that ends canceled holds nothing" {
    try skipWithoutFibers();
    var d: Driver = undefined;
    try d.init(testing.allocator, 1, small);
    defer d.deinit();
    const io = d.io();
    // The runtime's first use of it: the look at the terminal is a
    // cancelation point, with the lock held.
    inline for (.{ CanceledLock.wait, CanceledLock.look }) |lock| {
        var locking = try io.concurrent(lock, .{io});
        try testing.expectError(error.Canceled, locking.cancel(io));
        try testing.expect(d.runtime.core.stderr.holder.load(.acquire) == .none);
        try testing.expect(d.runtime.core.stderr.mutex.tryLock());
        d.runtime.core.stderr.mutex.unlock(io);
    }
    try testing.expect(try io.vtable.tryLockStderr(io.userdata, null) != null);
    io.unlockStderr();
}

fn raiseFlag(flag: *std.atomic.Value(bool)) void {
    flag.store(true, .release);
}

/// Awaits batches whose one operation completes at once until the task it
/// started has run; false when that one never did.
fn awaitUntilOther(io: Io, concurrently: bool) !bool {
    var ran: std.atomic.Value(bool) = .init(false);
    var other = try io.concurrent(raiseFlag, .{&ran});
    defer other.await(io);
    const handle: Io.File.Handle = if (builtin.target.os.tag == .windows) @ptrFromInt(42) else 42; // safe: a read of nothing never uses its descriptor
    const nothing: [1][]u8 = .{&.{}};
    var storage: [1]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    defer batch.cancel(io);
    for (0..2000) |_| {
        if (ran.load(.acquire)) return true;
        _ = batch.add(.{ .file_read_streaming = .{ .file = .{ .handle = handle, .flags = .{ .nonblocking = false } }, .data = &nothing } });
        if (concurrently) try batch.awaitConcurrent(io, .none) else try batch.awaitAsync(io);
        while (batch.next()) |_| {}
    }
    return false;
}

test "a task whose batches complete at once lets another task run, and ends at its cancel" {
    try skipWithoutFibers();
    var d: Driver = undefined;
    try d.init(testing.allocator, 1, small);
    defer d.deinit();
    const io = d.io();
    for ([_]bool{ false, true }) |concurrently| {
        var awaiting = try io.concurrent(awaitUntilOther, .{ io, concurrently });
        try testing.expect(try awaiting.await(io));
        // Canceled before it runs: its first await ends it.
        var canceled = try io.concurrent(awaitUntilOther, .{ io, concurrently });
        try testing.expectError(error.Canceled, canceled.cancel(io));
    }
}

fn addOne(x: u32) u32 {
    return x + 1;
}

test "concurrent runs a task whose result await returns" {
    try skipWithoutFibers();
    var d: Driver = undefined;
    try d.init(testing.allocator, 2, small);
    defer d.deinit();
    const io = d.io();
    var f = try io.concurrent(addOne, .{41});
    try testing.expectEqual(@as(u32, 42), f.await(io));
}

test "a stack the system refuses to make usable refuses the spawn, and a later spawn takes it" {
    try skipWithoutFibers();
    // The refusal is made real by mapping a file opened only for reading
    // over the stack's address space, which no system makes writable: the
    // first commit's mprotect fails there with EACCES. (A hole in the range
    // is no refusal on FreeBSD, whose mprotect skips it.) Windows releases
    // a reservation only whole, and OpenBSD commits by mapping in place.
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .openbsd) return error.SkipZigTest;
    var d: Driver = undefined;
    try d.init(testing.allocator, 3, .{ .max_tasks = 2, .stack_size = .fromRaw(256 << 10), .offload = .none });
    defer d.deinit();
    const io = d.io();
    const stacks = &d.runtime.core.scheduler.stacks;
    try testing.expectEqual(@as(u32, 0), stacks.reached());
    // The first stack a task takes is the pool's first.
    const first = stacks.stackOf(0);
    const range: []align(std.heap.page_size_min) u8 = @as([*]align(std.heap.page_size_min) u8, @ptrFromInt(first.base))[0 .. first.end - first.base]; // safe: the pool's first stack, never handed out
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const file = try tmp.dir.createFile(testing.io, "pages", .{});
        defer file.close(testing.io);
        try file.setLength(testing.io, range.len);
    }
    const read_only = try tmp.dir.openFile(testing.io, "pages", .{});
    defer read_only.close(testing.io);
    _ = try std.posix.mmap(range.ptr, range.len, .{ .READ = true }, .{ .TYPE = .SHARED, .FIXED = true }, read_only.handle, 0);
    try testing.expectError(error.ConcurrencyUnavailable, io.concurrent(addOne, .{41}));
    // `async` runs the function where it is, as std's does.
    var inline_future = io.async(addOne, .{1});
    try testing.expectEqual(@as(u32, 2), inline_future.await(io));
    try testing.expectEqual(@as(u32, 0), stacks.inUse());
    // The address space back, as the reservation had it: the stack is made.
    _ = try std.posix.mmap(range.ptr, range.len, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true }, -1, 0);
    var f = try io.concurrent(addOne, .{41});
    try testing.expectEqual(@as(u32, 42), f.await(io));
}

fn sleeper(io: Io, ms: i64, out: *u32) Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(ms), .awake);
    out.* += 1;
}

test "a group's tasks all run, and its await waits for them" {
    try skipWithoutFibers();
    var d: Driver = undefined;
    try d.init(testing.allocator, 3, small);
    defer d.deinit();
    const io = d.io();
    var count: u32 = 0;
    var group: Io.Group = .init;
    for (0..10) |i| group.async(io, sleeper, .{ io, @as(i64, @intCast(i)) * 3, &count });
    try group.await(io);
    try testing.expectEqual(@as(u32, 10), count);
}

fn sleepLong(io: Io) Io.Cancelable!void {
    try io.sleep(.fromSeconds(3600), .awake);
}

const Spinner = struct {
    io: Io,
    group: *Io.Group,
    started: std.atomic.Value(u32) = .init(0),
    ended: std.atomic.Value(u32) = .init(0),

    /// Computes through cancelation points without waiting: a member its
    /// group's cancel reaches only there. Once canceled it starts another
    /// member, which is born canceled.
    fn spin(sp: *Spinner) Io.Cancelable!void {
        _ = sp.started.fetchAdd(1, .release);
        defer _ = sp.ended.fetchAdd(1, .release);
        while (true) sp.io.checkCancel() catch {
            sp.group.async(sp.io, sleepLong, .{sp.io});
            return error.Canceled;
        };
    }
};

/// `computing`: the cancel comes once every spinner is computing, in real
/// time; on the driver, whose time stands still while tasks compute, it
/// comes before they start.
fn groupCancelReachesEveryMember(io: Io, computing: bool) !void {
    var group: Io.Group = .init;
    var sp: Spinner = .{ .io = io, .group = &group };
    for (0..4) |_| group.async(io, sleepLong, .{io});
    for (0..3) |_| try group.concurrent(io, Spinner.spin, .{&sp});
    // Every spinner computing: none of them has waited.
    if (computing) while (sp.started.load(.acquire) < 3) try io.sleep(.fromMilliseconds(1), .awake);
    group.cancel(io);
    try testing.expectEqual(@as(u32, 3), sp.ended.load(.acquire));
    try testing.expect(group.token.load(.acquire) == null);
    // The group is its owner's again, its cancel gone with its members.
    var count: u32 = 0;
    group.async(io, sleeper, .{ io, 1, &count });
    try group.await(io);
    try testing.expectEqual(@as(u32, 1), count);
}

test "a group's cancel reaches members that wait, that never waited, and that start after it" {
    try skipWithoutFibers();
    {
        var d: Driver = undefined;
        try d.init(testing.allocator, 5, small);
        defer d.deinit();
        try groupCancelReachesEveryMember(d.io(), false);
        try testing.expect(d.elapsed() < std.time.ns_per_s);
    }
    var t: Threads = undefined;
    try t.init(testing.allocator, .{ .workers = 3, .max_tasks = 256, .stack_size = .fromRaw(256 << 10) });
    defer t.deinit();
    for (0..20) |_| try groupCancelReachesEveryMember(t.io(), true);
}

fn awaitThenCancelled(io: Io, group: *Io.Group, out: *?Io.Cancelable!void) void {
    out.* = group.await(io);
}

test "a group awaited by a task that is canceled cancels its members, waited or not" {
    try skipWithoutFibers();
    var t: Threads = undefined;
    try t.init(testing.allocator, .{ .workers = 3, .max_tasks = 256, .stack_size = .fromRaw(256 << 10) });
    defer t.deinit();
    const io = t.io();
    for (0..20) |_| {
        var group: Io.Group = .init;
        var sp: Spinner = .{ .io = io, .group = &group };
        for (0..4) |_| group.async(io, sleepLong, .{io});
        for (0..2) |_| try group.concurrent(io, Spinner.spin, .{&sp});
        while (sp.started.load(.acquire) < 2) try io.sleep(.fromMilliseconds(1), .awake);
        var result: ?Io.Cancelable!void = null;
        var awaiting = try io.concurrent(awaitThenCancelled, .{ io, &group, &result });
        try io.sleep(.fromMilliseconds(1), .awake);
        awaiting.cancel(io);
        try testing.expectError(error.Canceled, result.?);
        try testing.expectEqual(@as(u32, 2), sp.ended.load(.acquire));
        try testing.expect(group.token.load(.acquire) == null);
    }
}

/// A task awaiting another as its own cancel comes.
const Awaiter = struct {
    io: Io,
    /// What the awaited task ended with, and what the awaiter's next
    /// cancelation point reports: a look for a cancel, or a wait for one,
    /// which may come after the awaited task has ended.
    awaited: anyerror!void = error.TestUnexpectedResult,
    after: Io.Cancelable!void = {},

    fn ofCancelable(a: *Awaiter) void {
        a.run(sleepLong);
        a.after = a.io.checkCancel();
    }

    fn ofProtected(a: *Awaiter) void {
        a.run(sleepProtected);
        a.after = a.io.sleep(.fromSeconds(10), .awake);
    }

    fn run(a: *Awaiter, comptime function: fn (Io) Io.Cancelable!void) void {
        var task = a.io.concurrent(function, .{a.io}) catch |err| {
            a.awaited = err;
            return;
        };
        a.awaited = task.await(a.io);
    }
};

fn sleepProtected(io: Io) Io.Cancelable!void {
    const before = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(before);
    try io.sleep(.fromMilliseconds(5), .awake);
}

/// The cancel comes before the task runs, and while it awaits.
fn cancelAwaiters(io: Io) !void {
    for ([_]i64{ 0, 1 }) |ms| {
        // The awaited task ends canceled, and that was the cancel.
        var a: Awaiter = .{ .io = io };
        var cancelable = try io.concurrent(Awaiter.ofCancelable, .{&a});
        if (ms > 0) try io.sleep(.fromMilliseconds(ms), .awake);
        cancelable.cancel(io);
        try testing.expectError(error.Canceled, a.awaited);
        try a.after;
        // It never saw the cancel, which is the awaiter's still.
        var b: Awaiter = .{ .io = io };
        var protected = try io.concurrent(Awaiter.ofProtected, .{&b});
        if (ms > 0) try io.sleep(.fromMilliseconds(ms), .awake);
        protected.cancel(io);
        try b.awaited;
        try testing.expectError(error.Canceled, b.after);
    }
}

test "a cancel of a task that awaits another reaches the one it awaits, as on Threaded" {
    try cancelAwaiters(testing.io);
    try skipWithoutFibers();
    {
        var d: Driver = undefined;
        try d.init(testing.allocator, 5, small);
        defer d.deinit();
        try cancelAwaiters(d.io());
        // No sleep the cancel should have ended ran on.
        try testing.expect(d.elapsed() < std.time.ns_per_s);
    }
    var t: Threads = undefined;
    try t.init(testing.allocator, .{ .workers = 3, .max_tasks = 64, .stack_size = .fromRaw(256 << 10) });
    defer t.deinit();
    for (0..50) |_| try cancelAwaiters(t.io());
}

fn awaitChain(io: Io, left: u32) anyerror!void {
    if (left == 0) return sleepLong(io);
    var next = try io.concurrent(awaitChain, .{ io, left - 1 });
    return next.await(io);
}

test "a cancel goes down a chain of awaiting tasks to the last" {
    try skipWithoutFibers();
    var d: Driver = undefined;
    try d.init(testing.allocator, 6, small);
    defer d.deinit();
    const io = d.io();
    var chain = try io.concurrent(awaitChain, .{ io, 200 });
    try io.sleep(.fromMilliseconds(1), .awake);
    try testing.expectError(error.Canceled, chain.cancel(io));
    try testing.expect(d.elapsed() < std.time.ns_per_s);
}

test "cancel ends a task's sleep at once" {
    try skipWithoutFibers();
    var d: Driver = undefined;
    try d.init(testing.allocator, 4, small);
    defer d.deinit();
    const io = d.io();
    var f = try io.concurrent(sleepLong, .{io});
    try io.sleep(.fromMilliseconds(1), .awake);
    try testing.expectError(error.Canceled, f.cancel(io));
    try testing.expect(d.elapsed() < std.time.ns_per_s);
}

test "shakedown's conformance suite passes on the driver" {
    try skipWithoutFibers();
    for (0..8) |seed| {
        var d: Driver = undefined;
        try d.init(testing.allocator, seed, small);
        defer d.deinit();
        var failure: shakedown.conformance.Failure = undefined;
        shakedown.conformance.run(testing.allocator, d.io(), .{ .failure = &failure }) catch {
            std.debug.print("seed {d}: {s}: {t}\n", .{ seed, failure.check, failure.err });
            return error.Nonconforming;
        };
    }
}

test "a fake loop leaves streaming file reads to the file lane" {
    try skipWithoutFibers();
    var d: Driver = undefined;
    try d.init(testing.allocator, 17, small);
    defer d.deinit();
    const io = d.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "stream", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "abcd", 0);
    try io.vtable.fileSeekTo(io.userdata, file, 1);
    var bytes: [2]u8 = @splat(0);
    const result = try io.operate(.{ .file_read_streaming = .{ .file = file, .data = &.{&bytes} } });
    try testing.expectEqual(@as(usize, 2), try result.file_read_streaming);
    try testing.expectEqualStrings("bc", &bytes);
}

test "shakedown's conformance suite passes on real worker threads" {
    try skipWithoutFibers();
    var t: Threads = undefined;
    try t.init(testing.allocator, .{ .workers = 3, .max_tasks = 256, .stack_size = .fromRaw(256 << 10) });
    defer t.deinit();
    var failure: shakedown.conformance.Failure = undefined;
    shakedown.conformance.run(testing.allocator, t.io(), .{ .failure = &failure }) catch {
        std.debug.print("{s}: {t}\n", .{ failure.check, failure.err });
        return error.Nonconforming;
    };
}

fn parkMany(io: Io, n: usize, home: std.Thread.Id) !void {
    var word: u32 = 0;
    for (0..n) |_| {
        // A wait that returns at once is still a trip through the scheduler.
        try io.futexWaitTimeout(u32, &word, 0, .{ .duration = .{ .raw = .fromNanoseconds(1), .clock = .awake } });
        if (current_thread.now() != home) return error.RootMigrated;
    }
}

fn busy(io: Io, stop: *std.atomic.Value(bool)) Io.Cancelable!void {
    while (!stop.load(.acquire)) try io.sleep(.fromMicroseconds(50), .awake);
}

test "the root never leaves the home thread, however often it waits" {
    try skipWithoutFibers();
    var t: Threads = undefined;
    try t.init(testing.allocator, .{ .workers = 4, .max_tasks = 64, .stack_size = .fromRaw(256 << 10) });
    defer t.deinit();
    const io = t.io();
    var stop: std.atomic.Value(bool) = .init(false);
    var group: Io.Group = .init;
    for (0..8) |_| try group.concurrent(io, busy, .{ io, &stop });
    try parkMany(io, 2000, current_thread.now());
    stop.store(true, .release);
    try group.await(io);
}

test "shakedown's conformance suite passes with shared-nothing processors" {
    try skipWithoutFibers();
    var t: Threads = undefined;
    try t.init(testing.allocator, .{ .workers = 3, .scheduling = .per_core, .max_tasks = 256, .stack_size = .fromRaw(256 << 10) });
    defer t.deinit();
    var failure: shakedown.conformance.Failure = undefined;
    shakedown.conformance.run(testing.allocator, t.io(), .{ .failure = &failure }) catch {
        std.debug.print("{s}: {t}\n", .{ failure.check, failure.err });
        return error.Nonconforming;
    };
}

/// An allocator that refuses everything once sealed: the runtime must not
/// allocate after `init`.
const Sealed = struct {
    backing: std.mem.Allocator,
    sealed: bool = false,

    fn allocator(s: *Sealed) std.mem.Allocator {
        return .{ .ptr = s, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn of(context: *anyopaque) *Sealed {
        return @ptrCast(@alignCast(context));
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const s = of(context);
        if (s.sealed) @panic("the runtime allocated after init");
        return s.backing.rawAlloc(len, alignment, ret);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) bool {
        const s = of(context);
        if (s.sealed) @panic("the runtime allocated after init");
        return s.backing.rawResize(memory, alignment, new_len, ret);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret: usize) ?[*]u8 {
        const s = of(context);
        if (s.sealed) @panic("the runtime allocated after init");
        return s.backing.rawRemap(memory, alignment, new_len, ret);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        of(context).backing.rawFree(memory, alignment, ret);
    }
};

test "after init the runtime allocates nothing: the conformance suite with the allocator sealed" {
    try skipWithoutFibers();
    var sealed: Sealed = .{ .backing = testing.allocator };
    var d: Driver = undefined;
    try d.initWith(testing.allocator, sealed.allocator(), 11, small);
    defer d.deinit();
    sealed.sealed = true;
    defer sealed.sealed = false;
    var failure: shakedown.conformance.Failure = undefined;
    shakedown.conformance.run(testing.allocator, d.io(), .{ .failure = &failure }) catch {
        std.debug.print("{s}: {t}\n", .{ failure.check, failure.err });
        return error.Nonconforming;
    };
}

fn fromAnotherThread(io: Io, out: *u32) void {
    var f = io.concurrent(addOne, .{41}) catch return;
    out.* = f.await(io);
    // Nothing cancels a thread outside the runtime.
    io.sleep(.fromMilliseconds(1), .awake) catch unreachable; // unreachable: no cancel reaches this thread
}

test "a thread outside the runtime uses its Io: a task started, awaited, and a sleep" {
    try skipWithoutFibers();
    var t: Threads = undefined;
    try t.init(testing.allocator, .{ .workers = 2, .max_tasks = 64, .stack_size = .fromRaw(256 << 10) });
    defer t.deinit();
    var out: u32 = 0;
    const thread = try std.Thread.spawn(.{}, fromAnotherThread, .{ t.io(), &out });
    thread.join();
    try testing.expectEqual(@as(u32, 42), out);
}

fn wakeFromThread(io: Io, word: *std.atomic.Value(u32)) void {
    io.sleep(.fromMilliseconds(2), .awake) catch unreachable; // unreachable: no cancel reaches this thread
    word.store(1, .release);
    io.futexWake(u32, &word.raw, 1);
}

test "a futex wake from a thread outside the runtime reaches a waiting task" {
    try skipWithoutFibers();
    var t: Threads = undefined;
    try t.init(testing.allocator, .{ .workers = 1, .max_tasks = 64, .stack_size = .fromRaw(256 << 10) });
    defer t.deinit();
    const io = t.io();
    var word: std.atomic.Value(u32) = .init(0);
    const thread = try std.Thread.spawn(.{}, wakeFromThread, .{ io, &word });
    defer thread.join();
    while (word.load(.acquire) == 0) try io.futexWait(u32, &word.raw, 0);
}

/// Tasks that each hold a processor, with no call into their `Io`, until all
/// have come: they do only when each has a processor of its own.
const Meeting = struct {
    expected: u32,
    arrived: std.atomic.Value(u32) = .init(0),
    given_up: std.atomic.Value(bool) = .init(false),

    fn come(m: *Meeting) void {
        _ = m.arrived.fetchAdd(1, .acq_rel);
        const until = Io.Clock.awake.now(testing.io).nanoseconds + 5 * std.time.ns_per_s;
        while (m.arrived.load(.acquire) < m.expected and !m.given_up.load(.acquire)) {
            if (Io.Clock.awake.now(testing.io).nanoseconds > until) m.given_up.store(true, .release);
            std.Thread.yield() catch std.atomic.spinLoopHint();
        }
    }

    fn comeFromOutside(m: *Meeting, io: Io) void {
        var first = io.concurrent(come, .{m}) catch @panic("the runtime has room");
        var second = io.concurrent(come, .{m}) catch @panic("the runtime has room");
        first.await(io);
        second.await(io);
    }
};

/// A task that parks deep and then shallow, so its stack is held for a trim,
/// and once woken says so with no call into its `Io`.
const Trimmed = struct {
    io: Io,
    entered: Io.Event = .unset,
    deep: Io.Event = .unset,
    parking: Io.Event = .unset,
    go: Io.Event = .unset,
    ran: std.atomic.Value(bool) = .init(false),
    task: ?*Task = null,

    noinline fn park(c: *Trimmed) void {
        var bytes: [192 << 10]u8 = undefined;
        const memory: *volatile [192 << 10]u8 = &bytes;
        for (0..bytes.len / 4096) |page| memory[page * 4096] = 73;
        // The array's address leaves the function: the optimizer keeps it
        // whole on the stack, so this park is as deep as it is long.
        std.mem.doNotOptimizeAway(&bytes);
        c.entered.set(c.io);
        c.deep.waitUncancelable(c.io);
        std.mem.doNotOptimizeAway(memory[0]);
    }

    fn run(c: *Trimmed) void {
        c.task = Scheduler.current();
        c.park();
        c.parking.set(c.io);
        c.go.waitUncancelable(c.io);
        c.ran.store(true, .release);
    }
};

test "a task held for its stack's trim wakes a sleeping worker when it is made ready behind a task that computes" {
    try skipWithoutFibers();
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var t: Threads = undefined;
    try t.init(testing.allocator, .{ .workers = 1, .max_tasks = 8, .stack_size = .fromRaw(512 << 10), .offload = .none });
    defer t.deinit();
    const io = t.io();
    var c: Trimmed = .{ .io = io };
    var running = try io.concurrent(Trimmed.run, .{&c});
    defer {
        c.go.set(io);
        running.await(io);
    }
    // This task runs again only once that one has parked: both are this
    // processor's, whose LIFO slot no other takes from.
    c.entered.waitUncancelable(io);
    c.deep.set(io);
    c.parking.waitUncancelable(io);
    try testing.expect(c.task.?.execution.trim_pending);
    try testing.expectEqual(Scheduler.processor(), Scheduler.processorOf(c.task.?));
    try untilWorkersSleep(&t);
    c.go.set(io);
    const until = Io.Clock.awake.now(testing.io).nanoseconds + 5 * std.time.ns_per_s;
    while (!c.ran.load(.acquire) and Io.Clock.awake.now(testing.io).nanoseconds < until) std.atomic.spinLoopHint();
    try testing.expect(c.ran.load(.acquire));
}

/// Until every worker waits in its kernel.
fn untilWorkersSleep(t: *Threads) !void {
    const s = &t.runtime.core.scheduler;
    for (0..5000) |_| {
        if (s.shared.idle_count.load(.acquire).raw() == s.processors.len - 1) return;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.WorkersNeverSlept;
}

test "a burst of tasks wakes as many sleeping workers as it has work for" {
    try skipWithoutFibers();
    var t: Threads = undefined;
    try t.init(testing.allocator, .{ .workers = 4, .max_tasks = 64, .stack_size = .fromRaw(256 << 10), .offload = .none });
    defer t.deinit();
    const io = t.io();
    try untilWorkersSleep(&t);
    // One for each worker, and one the home processor runs.
    var meeting: Meeting = .{ .expected = 5 };
    var group: Io.Group = .init;
    for (0..meeting.expected) |_| try group.concurrent(io, Meeting.come, .{&meeting});
    try group.await(io);
    try testing.expect(!meeting.given_up.load(.acquire));
}

test "tasks started together by a thread outside the runtime each wake a worker" {
    try skipWithoutFibers();
    var t: Threads = undefined;
    try t.init(testing.allocator, .{ .workers = 4, .max_tasks = 64, .stack_size = .fromRaw(256 << 10), .offload = .none });
    defer t.deinit();
    try untilWorkersSleep(&t);
    // This thread waits outside the scheduler: only workers run them.
    var meeting: Meeting = .{ .expected = 2 };
    const thread = try std.Thread.spawn(.{}, Meeting.comeFromOutside, .{ &meeting, t.io() });
    thread.join();
    try testing.expect(!meeting.given_up.load(.acquire));
}

fn connectBriefly(io: Io, rounds: usize, failures: *std.atomic.Value(u32)) Io.Cancelable!void {
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(9) };
    for (0..rounds) |_| {
        if (address.connect(io, .{ .mode = .stream, .timeout = .{ .duration = .{ .raw = .fromMicroseconds(200), .clock = .awake } } })) |stream| {
            stream.close(io);
        } else |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Timeout => {},
            else => _ = failures.fetchAdd(1, .monotonic),
        }
    }
}

test "a deadline's timer is disarmed on the processor that armed it, wherever its task was woken" {
    try skipWithoutFibers();
    // The runtime makes its own sockets only where it has a backend.
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var t: Threads = undefined;
    // Parked: every connect waits for its deadline, as no kernel answers it.
    try t.initParking(testing.allocator, .{ .workers = 3, .max_tasks = 128, .stack_size = .fromRaw(256 << 10) });
    defer t.deinit();
    const io = t.io();
    var failures: std.atomic.Value(u32) = .init(0);
    var group: Io.Group = .init;
    // The idle fake never completes a connect: every one ends at its
    // deadline, and other processors are free to steal the woken task.
    for (0..32) |_| try group.concurrent(io, connectBriefly, .{ io, 20, &failures });
    try group.await(io);
    try testing.expectEqual(@as(u32, 0), failures.load(.monotonic));
}

fn waitOnLane(gate: *std.atomic.Value(u32)) void {
    const sys = Io.Threaded.global_single_threaded.io();
    while (gate.load(.acquire) == 0) sys.futexWaitUncancelable(u32, &gate.raw, 0);
}

fn laneCall(io: Io, gate: *std.atomic.Value(u32)) void {
    blocking(io, .general, waitOnLane, .{gate}) catch @panic("test lane unexpectedly refused");
}

test "calls beyond a lane's cap wait their turn, never inline on a worker" {
    try skipWithoutFibers();
    var t: Threads = undefined;
    try t.init(testing.allocator, .{ .workers = 2, .max_tasks = 1100, .stack_size = .fromRaw(64 << 10), .offload = .{ .owned = .{ .general = 1 } } });
    defer t.deinit();
    const io = t.io();
    var gate: std.atomic.Value(u32) = .init(0);
    var group: Io.Group = .init;
    // More calls than the lane's queue once held: the first holds the lane
    // until all have been made.
    for (0..1050) |_| try group.concurrent(io, laneCall, .{ io, &gate });
    while (t.runtime.stats().lanes[@backingInt(Runtime.Lane.general)].queued < 1049) try io.sleep(.fromMilliseconds(1), .awake);
    gate.store(1, .release);
    Io.Threaded.global_single_threaded.io().futexWake(u32, &gate.raw, std.math.maxInt(u32));
    try group.await(io);
    try testing.expectEqual(@as(u64, 0), t.runtime.stats().lanes[@backingInt(Runtime.Lane.general)].@"inline");
}

/// An executor that counts the calls handed to it.
const Counting = shakedown.Layer(std.atomic.Value(u32), .{ .groupConcurrent = struct {
    fn groupConcurrent(userdata: ?*anyopaque, group: *Io.Group, context: []const u8, alignment: std.mem.Alignment, start: *const fn (*const anyopaque) void) Io.ConcurrentError!void {
        const layer = Counting.of(userdata);
        _ = layer.state.fetchAdd(1, .monotonic);
        return layer.base.vtable.groupConcurrent(layer.base.userdata, group, context, alignment, start);
    }
}.groupConcurrent });

test "an injected executor carries every lane call" {
    try skipWithoutFibers();
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var counting: Counting = .init(threaded.io(), .init(0));
    var t: Threads = undefined;
    try t.init(testing.allocator, .{ .workers = 1, .max_tasks = 64, .stack_size = .fromRaw(256 << 10), .offload = .{ .injected = .{ .io = counting.io(), .capacity = 128 } } });
    defer t.deinit();
    const io = t.io();
    for (0..5) |i| try testing.expectEqual(@as(u32, @intCast(i)) + 1, try blocking(io, .sync, addOne, .{@as(u32, @intCast(i))}));
    try testing.expectEqual(@as(u32, 5), counting.state.load(.monotonic));
}

fn manyCalls(io: Io, rounds: usize) !void {
    for (0..rounds) |_| if (try blocking(io, .general, addOne, .{0}) != 1) return error.WrongResult;
}

test "lane calls one after another from a task and from the root keep their frames" {
    try skipWithoutFibers();
    for ([_]u16{ 0, 3 }) |workers| {
        var t: Threads = undefined;
        try t.init(testing.allocator, .{ .workers = workers, .max_tasks = 64, .stack_size = .fromRaw(256 << 10) });
        defer t.deinit();
        const io = t.io();
        // A value the caller keeps in a register across every switch.
        const me = current_thread.now();
        var task = try io.concurrent(manyCalls, .{ io, 5000 });
        try task.await(io);
        try manyCalls(io, 5000);
        try testing.expectEqual(me, current_thread.now());
    }
}

test "process spawn on a lane has space for std's temporary arena" {
    try skipWithoutFibers();
    var t: Threads = undefined;
    try t.init(testing.allocator, .{ .workers = 0, .max_tasks = 16, .stack_size = .fromRaw(256 << 10) });
    defer t.deinit();
    const io = t.io();
    var child = try std.process.spawn(io, .{ .argv = if (builtin.target.os.tag == .windows) &.{ "C:\\Windows\\System32\\cmd.exe", "/c", @as([4096]u8, @splat(' ')) ++ "exit 0" } else &.{ "/bin/sh", "-c", @as([4096]u8, @splat(' ')) ++ "exit 0" } });
    errdefer child.kill(io);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
}

test "a canceled libc lookup detaches while its bounded storage stays alive" {
    try skipWithoutFibers();
    const Slow = struct {
        var runtime_io: Io = undefined;
        var started: Io.Event = .unset;
        var release: Io.Event = .unset;
        var finished: std.atomic.Value(bool) = .init(false);
        fn lookup(_: []const u8, port: u16, _: ?Io.net.IpAddress.Family, out: []Io.net.IpAddress, _: ?*[254]u8) getaddrinfo.Error!getaddrinfo.Result {
            started.set(runtime_io);
            release.waitUncancelable(testing.io);
            out[0] = .{ .ip4 = .loopback(port) };
            finished.store(true, .release);
            return .{ .addresses = out[0..1] };
        }
        fn run(t: *Threads) !usize {
            var out: [2]Io.net.IpAddress = undefined;
            return (try t.runtime.core.lookup.resolve(&t.runtime.core.lanes, lookup, try .init("slow.example"), .{ .port = 80 }, &out)).count;
        }
    };
    var t: Threads = undefined;
    try t.init(testing.allocator, .{ .workers = 1, .max_tasks = 16, .max_lookups = 1, .stack_size = .fromRaw(256 << 10) });
    defer t.deinit();
    Slow.runtime_io = t.io();
    var task = try t.io().concurrent(Slow.run, .{&t});
    defer Slow.release.set(testing.io);
    try Slow.started.wait(t.io());
    try testing.expectError(error.Canceled, task.cancel(t.io()));
    try testing.expect(!Slow.finished.load(.acquire));
    var second = try t.io().concurrent(Slow.run, .{&t});
    try testing.expectError(error.SystemResources, second.await(t.io()));
    Slow.release.set(testing.io);
}

test "a lookup whose lane can make no thread ends with SystemResources" {
    try skipWithoutFibers();
    const Never = struct {
        fn lookup(_: []const u8, _: u16, _: ?Io.net.IpAddress.Family, _: []Io.net.IpAddress, _: ?*[254]u8) getaddrinfo.Error!getaddrinfo.Result {
            @panic("a refused lookup ran");
        }
        fn run(t: *Threads) !usize {
            var out: [2]Io.net.IpAddress = undefined;
            return (try t.runtime.core.lookup.resolve(&t.runtime.core.lanes, lookup, try .init("refused.example"), .{ .port = 80 }, &out)).count;
        }
    };
    var t: Threads = undefined;
    try t.init(testing.allocator, .{ .workers = 1, .max_tasks = 16, .max_lookups = 1, .stack_size = .fromRaw(256 << 10) });
    defer t.deinit();
    t.runtime.core.lanes.threaded[@backingInt(Runtime.Lane.lookup)].concurrent_limit = .nothing;
    // Twice: a refused lookup gives its record back.
    for (0..2) |_| {
        var task = try t.io().concurrent(Never.run, .{&t});
        try testing.expectError(error.SystemResources, task.await(t.io()));
    }
}

test "a runtime on a libc target answers an absolute name the hosts file has from it, as its relative name, ranked as std's Io ranks it" {
    try skipWithoutFibers();
    if (!getaddrinfo.available) return error.SkipZigTest;
    var hosts: [8]Io.net.IpAddress = undefined;
    var canonical: stub.Name = .{};
    // A machine whose hosts file lacks `localhost` has nothing to compare.
    const n = (try stub.absoluteInHosts(testing.io, "localhost.", 80, null, &hosts, &canonical)) orelse return error.SkipZigTest;
    // Ranked by RFC 6724 on std's `Io`, as `net.resolve` there ranks them.
    try stub.order.sort(testing.io, hosts[0..n]);
    // Over the kernel's queue: the ranking connects a datagram socket for
    // each address, which the idle test backend (`Threads`) never completes.
    var t: Runtime = undefined;
    t.init(testing.allocator, .{ .workers = 1, .max_tasks = 16, .stack_size = .fromRaw(256 << 10) }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer t.deinit();
    const Lookup = struct {
        // On a task of the runtime's, as its lookups run.
        fn run(io: Io, out: *[8]Io.net.IpAddress) !usize {
            return (try reactor.net.resolve(io, "localhost.", 80, .{}, out)).len;
        }
    };
    var out: [8]Io.net.IpAddress = undefined;
    var task = try t.io().concurrent(Lookup.run, .{ t.io(), &out });
    const found = try task.await(t.io());
    try testing.expectEqual(n, found);
    for (hosts[0..n], out[0..n]) |want, got| try testing.expect(want.eql(&got));
}

fn parkForDump(io: Io, event: *Io.Event) Io.Cancelable!void {
    try event.wait(io);
}

test "dump streams a parked task without visiting its live stack" {
    try skipWithoutFibers();
    var t: Threads = undefined;
    try t.init(testing.allocator, .{ .workers = 0, .max_tasks = 4, .stack_size = .fromRaw(256 << 10), .offload = .none });
    defer t.deinit();
    const io = t.io();
    var event: Io.Event = .unset;
    var task = try io.concurrent(parkForDump, .{ io, &event });
    defer task.cancel(io) catch {};
    t.runtime.run(.nowait);
    var buffer: [4096]u8 = undefined;
    var writer = Io.Writer.fixed(&buffer);
    try t.runtime.dump(&writer);
    const text = writer.buffered();
    try testing.expect(std.mem.find(u8, text, "state=waiting") != null);
    try testing.expect(std.mem.find(u8, text, "kind=future") != null);
    try testing.expect(t.runtime.core.scheduler.records.items[0].highWater() > 0);
    event.set(io);
    try task.await(io);
}

fn countOne(count: *std.atomic.Value(u32)) void {
    _ = count.fetchAdd(1, .monotonic);
}

test "a processor takes its share of the global queue under one hold of its lock" {
    try skipWithoutFibers();
    var t: Threads = undefined;
    try t.init(testing.allocator, .{ .workers = 0, .max_tasks = 1024, .stack_size = .fromRaw(64 << 10), .offload = .none });
    defer t.deinit();
    const s = &t.runtime.core.scheduler;
    s.scheduling = .stealing;
    const io = t.io();
    var count: std.atomic.Value(u32) = .init(0);
    var group: Io.Group = .init;
    // More than the processor's own queue holds: the rest is in the global
    // one, 128 tasks at a time.
    for (0..600) |_| try group.concurrent(io, countOne, .{&count});
    const p = &s.processors[0];
    const queued = s.injectedLen();
    const held = p.local.len();
    // `takeInjected` holds the lock once.
    const first = s.takeInjected(p).?;
    const taken = queued - s.injectedLen();
    try testing.expect(taken > 1);
    try testing.expectEqual(held + taken - 1, p.local.len());
    // Under `per_core` nobody could take them back: one at a time.
    s.scheduling = .per_core;
    const second = s.takeInjected(p).?;
    try testing.expectEqual(queued - taken - 1, s.injectedLen());
    s.scheduling = .stealing;
    p.pushLocal(first, .completed);
    p.pushLocal(second, .completed);
    try group.await(io);
    try testing.expectEqual(@as(u32, 600), count.load(.monotonic));
}

test "a processor with no other to take work from asks its kernel once an idle pass" {
    try skipWithoutFibers();
    var d: Driver = undefined;
    try d.init(testing.allocator, 11, small);
    defer d.deinit();
    const io = d.io();
    const before = d.fake.polls;
    const sleeps = 100;
    for (0..sleeps) |_| try io.sleep(.fromMilliseconds(1), .awake);
    // One wait each, and every 61st pass a poll of its own; a poll before
    // each wait would make it twice as many.
    try testing.expect(d.fake.polls - before <= sleeps + sleeps / 2);
}

test "global lane completions wake a host driving the home loop" {
    try skipWithoutFibers();
    var t: Threads = undefined;
    try t.init(testing.allocator, .{ .workers = 0, .max_tasks = 16, .stack_size = .fromRaw(256 << 10) });
    defer t.deinit();
    // Exercise the global queue, as an unpinned migrating task uses it.
    t.runtime.core.scheduler.scheduling = .stealing;
    const io = t.io();
    const system = Io.Threaded.global_single_threaded.io();
    var gate: std.atomic.Value(u32) = .init(0);
    var task = try io.concurrent(laneCall, .{ io, &gate });
    t.runtime.run(.nowait);
    gate.store(1, .release);
    system.futexWake(u32, &gate.raw, 1);
    const until = Io.Clock.awake.now(system).addDuration(.fromSeconds(2));
    while (t.fakes[0].woken.load(.acquire) == .idle and Io.Clock.awake.now(system).nanoseconds < until.nanoseconds)
        try system.sleep(.fromMilliseconds(1), .awake);
    const queued = t.runtime.core.scheduler.injectedLen();
    const woken = t.fakes[0].woken.load(.acquire);
    task.await(io);
    try testing.expect(queued > 0);
    try testing.expect(woken == .woken);
}

fn capturedChild(io: Io) !void {
    for (0..4) |mask| {
        const commands = if (builtin.target.os.tag == .windows) [_][]const u8{ "exit 0", "echo output", "echo error 1>&2", "echo output & echo error 1>&2" } else [_][]const u8{ "exit 0", "printf output", "printf error >&2", "printf output; printf error >&2" };
        const result = try std.process.run(testing.allocator, io, .{
            .argv = if (builtin.target.os.tag == .windows) &.{ "cmd.exe", "/c", commands[mask] } else &.{ "/bin/sh", "-c", commands[mask] },
            .timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } },
        });
        defer testing.allocator.free(result.stdout);
        defer testing.allocator.free(result.stderr);
        try testing.expectEqual(@as(u8, 0), result.term.exited);
        try testing.expect(if (mask & 1 != 0) std.mem.startsWith(u8, result.stdout, "output") else result.stdout.len == 0);
        try testing.expect(if (mask & 2 != 0) std.mem.startsWith(u8, result.stderr, "error") else result.stderr.len == 0);
    }
}

test "r6: a native child drains empty and nonempty stdout and stderr before waiting" {
    if (!supported) return error.SkipZigTest;
    var runtime: Runtime = undefined;
    try runtime.init(testing.allocator, .{ .workers = 0, .max_tasks = 16 });
    defer runtime.deinit();
    var task = try runtime.io().concurrent(capturedChild, .{runtime.io()});
    try task.await(runtime.io());
}

test "r6: repeated native measured runtime lifetimes reclaim every task" {
    try skipWithoutFibers();
    for (0..32) |_| {
        var r: Runtime = undefined;
        try r.init(std.heap.page_allocator, .{ .workers = 0, .max_tasks = 32, .measure_stacks = true });
        defer r.deinit();
        const io = r.io();
        var result = try io.concurrent(addOne, .{41});
        try testing.expectEqual(@as(u32, 42), result.await(io));
        var count: u32 = 0;
        var group: Io.Group = .init;
        defer group.cancel(io);
        for (0..8) |_| try group.concurrent(io, sleeper, .{ io, @as(i64, 1), &count });
        try group.await(io);
        try testing.expectEqual(@as(u32, 8), count);
        try testing.expect(r.stats().stack_high_water.? > 0);
    }
}

test "a task's file calls by path fit its stack: stat, open and rename" {
    try skipWithoutFibers();
    // The native backend with a worker, so the monitor is on and a file
    // call may run on the worker; the stack the default one.
    var r: Runtime = undefined;
    r.init(testing.allocator, .{ .workers = 1, .max_tasks = 16 }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer r.deinit();
    const io = r.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a", .data = "abc" });
    var task = try io.concurrent(struct {
        fn run(task_io: Io, dir: Io.Dir) !u64 {
            const before = try dir.statFile(task_io, "a", .{});
            const file = try dir.openFile(task_io, "a", .{});
            file.close(task_io);
            try dir.rename("a", dir, "b", task_io);
            const after = try dir.statFile(task_io, "b", .{});
            try testing.expectEqual(before.size, after.size);
            return after.size;
        }
    }.run, .{ io, tmp.dir });
    try testing.expectEqual(@as(u64, 3), try task.await(io));
}
