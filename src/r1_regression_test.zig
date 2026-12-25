//! Regressions that also build on the published R2-R5 main.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const reactor = @import("reactor.zig");
const Runtime = @import("Runtime.zig");
const Scheduler = @import("Scheduler.zig");
const Raised = @import("sync/Raised.zig");
const Task = @import("scheduler/Task.zig");
const tasks = @import("ops/tasks.zig");
const Driver = @import("testing/Driver.zig");

fn init(r: *Runtime) !void {
    r.init(testing.allocator, .{ .workers = 0, .max_tasks = 32, .offload = .none }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
}

test "R1 native child wait uses no inline wait lane" {
    var r: Runtime = undefined;
    try init(&r);
    defer r.deinit();
    var child = try std.process.spawn(testing.io, .{
        .argv = if (builtin.target.os.tag == .windows) &.{ "cmd.exe", "/c", "exit 7" } else &.{ "/bin/sh", "-c", "sleep 0.02; exit 7" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    errdefer child.kill(testing.io);
    const before = r.stats().lanes[@backingInt(Runtime.Lane.wait)].@"inline";
    try testing.expectEqual(std.process.Child.Term{ .exited = 7 }, try child.wait(r.io()));
    try testing.expectEqual(before, r.stats().lanes[@backingInt(Runtime.Lane.wait)].@"inline");
}

test "R1 native open and stat use no inline file lane" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    try init(&r);
    defer r.deinit();
    if (r.backendKind() != .io_uring) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const before = r.stats().lanes[@backingInt(Runtime.Lane.general)].@"inline";
    const file = try tmp.dir.createFile(r.io(), "native", .{ .read = true });
    defer file.close(r.io());
    try file.writePositionalAll(r.io(), "native", 0);
    const opened = try tmp.dir.openFile(r.io(), "native", .{});
    defer opened.close(r.io());
    try testing.expectEqual(@as(u64, 6), (try opened.stat(r.io())).size);
    try testing.expectEqual(@as(u64, 6), (try tmp.dir.statFile(r.io(), "native", .{})).size);
    try testing.expectEqual(before, r.stats().lanes[@backingInt(Runtime.Lane.general)].@"inline");
}

noinline fn deepPark(io: Io, address: *usize) Io.Cancelable!u8 {
    var bytes: [192 << 10]u8 = @splat(73);
    const memory: *volatile [192 << 10]u8 = &bytes;
    memory[0] = 73;
    address.* = @intFromPtr(&bytes[16 << 10]); // safe: the runtime owns the mapping until deinit
    try io.sleep(.fromMilliseconds(1), .awake);
    return memory[16 << 10];
}

test "R1 ended deep stacks stay warm through immediate recycling" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var d: Driver = undefined;
    try d.init(testing.allocator, 1, .{ .max_tasks = 8, .stack_size = .fromRaw(512 << 10), .offload = .none });
    defer d.deinit();
    var address: usize = 0;
    var future = try d.io().concurrent(deepPark, .{ d.io(), &address });
    try testing.expectEqual(@as(u8, 73), try future.await(d.io()));
    const byte: *volatile u8 = @ptrFromInt(address); // safe: reserved anonymous mapping, now free in the owned stack pool
    try testing.expectEqual(@as(u8, 73), byte.*);
    try testing.expectEqual(@as(u64, 0), d.runtime.stats().stack_trims);
}

fn idleStopGuard(done: *std.atomic.Value(bool)) void {
    for (0..2000) |_| {
        if (done.load(.acquire)) return;
        testing.io.sleep(.fromMilliseconds(1), .awake) catch return;
    }
    std.process.exit(97);
}
test "R1 stopping idle ring workers needs no subsequent source poll" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var done = std.atomic.Value(bool).init(false);
    const guard = try std.Thread.spawn(.{}, idleStopGuard, .{&done});
    defer {
        done.store(true, .release);
        guard.join();
    }
    var r: Runtime = undefined;
    r.init(testing.allocator, .{ .workers = 2, .backend = .io_uring, .max_tasks = 16 }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    // Ends the workers while they sleep, before the guard's time is up.
    defer r.deinit();
    try testing.io.sleep(.fromMilliseconds(10), .awake);
}

test "R1 Linux dialing binds an interface without Threaded name lookup" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const name = try Io.net.Interface.Name.fromSlice("lo");
    const selected = try name.resolve(testing.io);
    var server = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(testing.io, .{});
    defer server.deinit(testing.io);
    var connected = try reactor.net.connect(testing.io, &server.socket.address, .{ .interface = selected });
    defer connected.stream.deinit(testing.io);
    const peer = try server.accept(testing.io);
    defer peer.close(testing.io);
    try testing.expectEqual(connected.stream.borrow().socket.address.getPort(), peer.socket.address.getPort());
}

fn groupDeep(io: Io) void {
    var address: usize = 0;
    _ = deepPark(io, &address) catch @panic("group member sleep failed");
}
test "R1 group await observes all member stacks released" {
    var runtime: Runtime = undefined;
    runtime.init(testing.allocator, .{ .workers = 2, .max_tasks = 32, .stack_size = .fromRaw(512 << 10) }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer runtime.deinit();
    const io = runtime.io();
    for (0..200) |_| {
        var group: Io.Group = .init;
        for (0..16) |_| try group.concurrent(io, groupDeep, .{io});
        try group.await(io);
        const observed = runtime.stats().tasks;
        // Let a broken before revision finish release, so the test reports
        // the assertion instead of panicking during runtime teardown.
        while (runtime.stats().tasks != 0) try testing.io.sleep(.fromMilliseconds(1), .awake);
        try testing.expectEqual(@as(u32, 0), observed);
    }
}

test "R1 group await waits for a member still returning its stack" {
    var runtime: Runtime = undefined;
    runtime.init(testing.allocator, .{ .workers = 1, .max_tasks = 8, .stack_size = .fromRaw(512 << 10) }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer runtime.deinit();
    const io = runtime.io();
    // A member counts itself in before it leaves its group and out after its
    // stack is back; stand in for one that is between the two.
    const processor = &runtime.core.processors[1];
    processor.retiring.store(.fromRaw(1), .release);
    const Release = struct {
        fn run(p: *Scheduler.Processor, released: *std.atomic.Value(bool)) void {
            const until = Io.Clock.awake.now(testing.io).nanoseconds + 20 * std.time.ns_per_ms;
            while (Io.Clock.awake.now(testing.io).nanoseconds < until) std.atomic.spinLoopHint();
            released.store(true, .release);
            p.retiring.store(.fromRaw(0), .release);
        }
    };
    var released: std.atomic.Value(bool) = .init(false);
    const thread = try std.Thread.spawn(.{}, Release.run, .{ processor, &released });
    defer thread.join();
    // A member that outlives the await's first look, so the runtime's own
    // await runs rather than std's shortcut for an empty group.
    const Nap = struct {
        fn run(i: Io) Io.Cancelable!void {
            try i.sleep(.fromMilliseconds(2), .awake);
        }
    };
    var group: Io.Group = .init;
    try group.concurrent(io, Nap.run, .{io});
    try group.await(io);
    try testing.expect(released.load(.acquire));
}

test "R1 a group that reads empty has every member's stack back" {
    var runtime: Runtime = undefined;
    runtime.init(testing.allocator, .{ .workers = 3, .max_tasks = 32, .stack_size = .fromRaw(256 << 10) }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer runtime.deinit();
    const io = runtime.io();
    const Nap = struct {
        fn run(i: Io) Io.Cancelable!void {
            try i.sleep(.fromMicroseconds(50), .awake);
        }
    };
    // std's `await` returns without the runtime once the token reads null,
    // so that read alone must find every stack back: a thread outside the
    // runtime reads the pool's count the moment it sees it (a stack given
    // back after the token went null is caught here in every run).
    const Observer = struct {
        fn run(r: *Runtime, group: *Io.Group, seen: *u32) void {
            while (group.token.load(.acquire) != null) std.atomic.spinLoopHint();
            seen.* = r.core.scheduler.stacks.inUse();
        }
    };
    for (0..500) |_| {
        var group: Io.Group = .init;
        for (0..8) |_| try group.concurrent(io, Nap.run, .{io});
        var seen: u32 = undefined;
        const observer = try std.Thread.spawn(.{}, Observer.run, .{ &runtime, &group, &seen });
        try io.sleep(.fromMicroseconds(200), .awake);
        try group.await(io);
        observer.join();
        try testing.expectEqual(@as(u32, 0), seen);
    }
}

const CrossRuntime = struct {
    mode: enum { wake, spawn },
    scheduling: Scheduler.Scheduling = .stealing,
    published: Io.Event = .unset,
    release: Io.Event = .unset,
    event: Io.Event = .unset,
    io: Io = undefined,
    expected: usize = 0,
    observed: usize = 0,
    future: ?Io.Future(usize) = null,
    failure: ?Runtime.InitError = null,
    processor: *Scheduler.Processor = undefined,

    fn owner() usize {
        return @intFromPtr(Scheduler.processor().?.scheduler); // safe: identity only, retained until both threads finish
    }
    fn waiter(c: *CrossRuntime) usize {
        c.event.waitUncancelable(c.io);
        return owner();
    }
    fn destination(c: *CrossRuntime) void {
        var r: Runtime = undefined;
        r.init(testing.allocator, .{ .workers = if (c.scheduling == .stealing) 1 else 0, .max_tasks = 8, .offload = .none, .scheduling = c.scheduling }) catch |err| {
            c.failure = err;
            c.published.set(testing.io);
            return;
        };
        defer r.deinit();
        c.processor = Scheduler.processor().?;
        c.io = r.io();
        c.expected = owner();
        switch (c.mode) {
            .wake => {
                var future = c.io.concurrent(waiter, .{c}) catch @panic("destination spawn failed");
                r.run(.nowait);
                c.published.set(testing.io);
                c.observed = future.await(c.io);
                c.release.waitUncancelable(testing.io);
            },
            .spawn => {
                c.published.set(testing.io);
                c.release.waitUncancelable(testing.io);
                c.observed = c.future.?.await(c.io);
            },
        }
    }
    fn sender(c: *CrossRuntime) Io.ConcurrentError!bool {
        const p = Scheduler.processor().?;
        const before = if (comptime builtin.target.os.tag == .linux)
            if (p.loop.backend == .io_uring) p.loop.backend.io_uring.ring.sq.sqe_tail else 0
        else
            0;
        switch (c.mode) {
            .wake => {
                // Destination waiter and root are both off-stack before waking.
                while (!c.processor.remote.sleeping.raised(.seq_cst)) std.atomic.spinLoopHint();
                c.event.set(c.io);
            },
            .spawn => c.future = try c.io.concurrent(owner, .{}),
        }
        const after = if (comptime builtin.target.os.tag == .linux)
            if (p.loop.backend == .io_uring) p.loop.backend.io_uring.ring.sq.sqe_tail else 0
        else
            0;
        return before == after;
    }
    fn check(c: *CrossRuntime) !void {
        const thread = try std.Thread.spawn(.{}, destination, .{c});
        c.published.waitUncancelable(testing.io);
        if (c.failure) |err| {
            thread.join();
            if (err == error.BackendUnavailable) return error.SkipZigTest;
            return err;
        }
        var source: Runtime = undefined;
        try init(&source);
        var sender_future = try source.io().concurrent(sender, .{c});
        const ordinary_wake = try sender_future.await(source.io());
        source.run(.nowait);
        // Keep destination storage alive while the before source drains too.
        source.deinit();
        c.release.set(testing.io);
        thread.join();
        try testing.expectEqual(c.expected, c.observed);
        if (c.scheduling == .per_core) try testing.expect(ordinary_wake);
    }
};

test "R1 cross-runtime spawning retains destination scheduler ownership" {
    var c: CrossRuntime = .{ .mode = .spawn };
    try c.check();
}

test "R1 cross-runtime wake retains destination scheduler ownership" {
    var c: CrossRuntime = .{ .mode = .wake };
    try c.check();
}

test "R1 cross-runtime pinned wake retains no source-ring target reference" {
    var c: CrossRuntime = .{ .mode = .wake, .scheduling = .per_core };
    try c.check();
}

/// A runtime on a thread of its own, whose `Io` another runtime's tasks call.
/// Its home thread waits outside the runtime: its worker runs its tasks.
const Foreign = struct {
    published: Io.Event = .unset,
    release: Io.Event = .unset,
    io: Io = undefined,
    failure: ?Runtime.InitError = null,
    /// Its tasks left once the callers are done.
    left: u32 = 0,

    fn run(f: *Foreign) void {
        f.host() catch |err| {
            f.failure = err;
            f.published.set(testing.io);
        };
    }

    fn host(f: *Foreign) Runtime.InitError!void {
        var r: Runtime = undefined;
        try r.init(testing.allocator, .{ .workers = 1, .max_tasks = 32, .offload = .none });
        defer r.deinit();
        f.io = r.io();
        f.published.set(testing.io);
        f.release.waitUncancelable(testing.io);
        f.left = r.stats().tasks;
    }

    fn start(f: *Foreign) !std.Thread {
        const thread = try std.Thread.spawn(.{}, run, .{f});
        f.published.waitUncancelable(testing.io);
        const err = f.failure orelse return thread;
        thread.join();
        return if (err == error.BackendUnavailable) error.SkipZigTest else err;
    }

    fn end(f: *Foreign, thread: std.Thread) void {
        f.release.set(testing.io);
        thread.join();
    }
};

/// Waits a task makes through another runtime's `Io`, and where it is after
/// each. A task on the wrong runtime cannot go back, and its stack would be
/// given to the wrong pool: the run ends there.
const ForeignWaits = struct {
    io: Io,
    home: *Scheduler,

    fn stillHome(w: *const ForeignWaits, comptime wait: []const u8) void {
        if (Scheduler.processor().?.scheduler != w.home) @panic("a task resumed on another runtime's processor after " ++ wait);
    }

    fn nap(io: Io) void {
        io.sleep(.fromMilliseconds(1), .awake) catch @panic("nothing cancels this sleep");
    }

    fn setAfterNap(io: Io, event: *Io.Event) void {
        nap(io);
        event.set(io);
    }

    fn run(w: *const ForeignWaits) void {
        const io = w.io;
        nap(io);
        w.stillHome("a sleep");
        var event: Io.Event = .unset;
        var setter = io.concurrent(setAfterNap, .{ io, &event }) catch @panic("the other runtime has room");
        event.waitUncancelable(io);
        w.stillHome("a futex wait");
        setter.await(io);
        w.stillHome("an await of its future");
        var word: u32 = 0;
        io.futexWaitTimeout(u32, &word, 0, .{ .duration = .{ .raw = .fromMilliseconds(1), .clock = .awake } }) catch @panic("nothing cancels this wait");
        w.stillHome("a futex wait's deadline");
        var group: Io.Group = .init;
        group.concurrent(io, nap, .{io}) catch @panic("the other runtime has room");
        group.await(io) catch @panic("nothing cancels this await");
        w.stillHome("an await of its group");
    }
};

test "a task that waits through another runtime's Io resumes on its own runtime, and each runtime has its stacks back" {
    var foreign: Foreign = .{};
    const thread = try foreign.start();
    {
        defer foreign.end(thread);
        var r: Runtime = undefined;
        r.init(testing.allocator, .{ .workers = 2, .max_tasks = 32, .offload = .none }) catch |err| switch (err) {
            error.BackendUnavailable => return error.SkipZigTest,
            else => return err,
        };
        defer r.deinit();
        const io = r.io();
        const waits: ForeignWaits = .{ .io = foreign.io, .home = &r.core.scheduler };
        var group: Io.Group = .init;
        for (0..8) |_| try group.concurrent(io, ForeignWaits.run, .{&waits});
        try group.await(io);
        try testing.expectEqual(@as(u32, 0), r.stats().tasks);
    }
    try testing.expectEqual(@as(u32, 0), foreign.left);
}

/// A thread that hands a scheduler something and is slow to look away.
const SlowVisit = struct {
    scheduler: *Scheduler,
    begun: Io.Event = .unset,
    over: Raised = .{},

    fn run(v: *SlowVisit) void {
        const visit: Scheduler.Visit = .begin(v.scheduler);
        v.begun.set(testing.io);
        testing.io.sleep(.fromMilliseconds(20), .awake) catch @panic("nothing cancels this sleep");
        _ = v.over.raise(.release);
        visit.end();
    }
};

test "a runtime's end waits for a thread of another that is still waking one of its processors" {
    var r: Runtime = undefined;
    try init(&r);
    var slow: SlowVisit = .{ .scheduler = &r.core.scheduler };
    const thread = std.Thread.spawn(.{}, SlowVisit.run, .{&slow}) catch |err| {
        r.deinit();
        return err;
    };
    defer thread.join();
    slow.begun.waitUncancelable(testing.io);
    r.deinit();
    try testing.expect(slow.over.raised(.acquire));
}

test "a task that asks another runtime's Io for random bytes leaves that runtime's generators alone" {
    var foreign: Foreign = .{};
    const thread = try foreign.start();
    defer foreign.end(thread);
    var r: Runtime = undefined;
    try init(&r);
    defer r.deinit();
    var bytes: [32]u8 = @splat(0);
    foreign.io.random(&bytes);
    try testing.expect(!std.mem.allEqual(u8, &bytes, 0));
    for (Runtime.recognize(foreign.io).?.core.csprngs) |*csprng| try testing.expect(!csprng.isInitialized());
}

fn untilEnded(future: *Task) void {
    while (future.awaiter.load(.acquire) == null) std.atomic.spinLoopHint();
}

test "an await of another runtime's future that ends as the await registers returns its result" {
    var foreign: Foreign = .{};
    const thread = try foreign.start();
    defer foreign.end(thread);
    var r: Runtime = undefined;
    try init(&r);
    defer r.deinit();
    // Ends a run whose await is never woken; a passing run returns long before.
    var done = std.atomic.Value(bool).init(false);
    const guard = try std.Thread.spawn(.{}, idleStopGuard, .{&done});
    defer {
        done.store(true, .release);
        guard.join();
    }
    const One = struct {
        fn run() u32 {
            return 1;
        }
    };
    tasks.window_for_test.store(&untilEnded, .release);
    defer tasks.window_for_test.store(null, .release);
    var future = try foreign.io.concurrent(One.run, .{});
    try testing.expectEqual(@as(u32, 1), future.await(foreign.io));
}

/// Starts another member of a group and awaits the group, as its owner may
/// while an earlier member is between its count and the group's lock.
const JoinAndAwait = struct {
    var member: Task = .{ .kind = .member };
    var awaiter: Task.Awaiter = .{ .task = null };

    fn window(g: *Io.Group) void {
        Task.window_for_test.store(null, .release);
        member.joinGroup(g);
        _ = Task.lockGroup(g);
        Task.awaitGroup(g, &awaiter);
        Task.unlockGroup(g);
    }
};

test "a group's awaiter waits for a member started as the last one before it left" {
    var group: Io.Group = .init;
    var first: Task = .{ .kind = .member };
    first.joinGroup(&group);
    Task.window_for_test.store(&JoinAndAwait.window, .release);
    defer Task.window_for_test.store(null, .release);
    try testing.expectEqual(@as(?*Task.Awaiter, null), first.leaveGroup());
    try testing.expectEqual(@as(?*Task.Awaiter, &JoinAndAwait.awaiter), JoinAndAwait.member.leaveGroup());
    Task.settleGroup(&group);
}
