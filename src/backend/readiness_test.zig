//! The readiness core on a poller the test plays, for what a kernel's queue
//! does only under load: a changelist that is full as a descriptor is
//! registered, and events that come as it is handed over.
const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const posix = std.posix;

const op = @import("op.zig");
const pending = @import("pending.zig");
const readiness = @import("readiness.zig");
const Wait = @import("wait.zig").Wait;

/// Whether this system has a readiness backend, whose waiter an operation
/// keeps.
const has_poller = op.has_epoll or op.has_kqueue;

const Scripted = struct {
    /// An operation keeps its waiter under its poller's name: here the
    /// system's own.
    pub const name = if (op.has_epoll) "epoll" else "kqueue";
    pub const max_events = 4;
    pub const rearms = true;

    /// The changelist is full, until a wait hands it over.
    crowded: bool = false,
    /// It fills as a clock's timer fires.
    crowds: bool = false,
    /// What the next wait takes, and how much of it there is.
    coming: [max_events]readiness.Decoded = @splat(.ignore),
    count: usize = 0,
    /// The buffer every wait takes its events into.
    taken: [max_events]readiness.Decoded = @splat(.ignore),
    /// The key each descriptor was last registered under.
    keys: [1024]u64 = @splat(0),
    /// How many times a descriptor was registered.
    registrations: usize = 0,

    pub fn init() readiness.InitError!Scripted {
        return .{};
    }

    pub fn deinit(p: *Scripted) void {
        p.* = undefined;
    }

    pub fn register(p: *Scripted, fd: posix.fd_t, key: u64, _: readiness.Directions, direction: readiness.Direction) readiness.RegisterError!readiness.Directions {
        p.keys[@intCast(fd)] = key;
        p.registrations += 1;
        return switch (direction) {
            .read => .{ .read = true },
            .write => .{ .write = true },
            .priority => .{ .priority = true },
        };
    }

    pub fn deregister(_: *Scripted, _: posix.fd_t, _: readiness.Directions, _: readiness.Leaving) void {}

    pub fn full(p: *const Scripted) bool {
        return p.crowded;
    }

    pub fn wait(p: *Scripted, _: Wait) readiness.PollError![]const readiness.Decoded {
        p.crowded = false;
        p.taken = p.coming;
        p.coming = @splat(.ignore);
        defer p.count = 0;
        return p.taken[0..p.count];
    }

    pub fn decode(event: *const readiness.Decoded) readiness.Decoded {
        return event.*;
    }

    pub fn woken(_: *Scripted) void {}

    pub fn armClock(_: *Scripted, _: readiness.Clock, _: anytype) readiness.SubmitError!void {}

    pub fn clockFired(p: *Scripted, _: readiness.Clock) void {
        if (p.crowds) p.crowded = true;
    }

    fn push(p: *Scripted, event: readiness.Decoded) void {
        p.coming[p.count] = event;
        p.count += 1;
    }

    fn pushReadable(p: *Scripted, fd: usize) void {
        p.push(.{ .record = .{ .key = p.keys[fd], .read = true } });
    }
};

const Completed = struct {
    count: usize = 0,

    pub fn complete(c: *Completed, _: *op.Op) void {
        c.count += 1;
    }

    pub fn completePending(c: *Completed, _: pending.Token, _: pending.Outcome) void {
        c.count += 1;
    }
};

/// Hands `o` to the core, as a loop does; it waits.
fn park(core: anytype, o: *op.Op) !void {
    o.state.storage = .{ .scratch = undefined };
    try testing.expect(!try core.submit(o));
}

test "a descriptor whose record goes as its registration makes room is still waited on" {
    if (comptime !has_poller) return error.SkipZigTest;
    var core = try readiness.Readiness(Scripted).init(testing.allocator, 4);
    defer core.deinit();
    var completed: Completed = .{};
    const fd = 9;
    var readable: op.Op = .{ .kind = .{ .wait = .{ .readable = fd } } };
    try park(&core, &readable);
    core.poller.pushReadable(fd);
    try core.poll(.nowait, &completed);
    try testing.expectEqual(@as(usize, 1), completed.count);
    // An event that finds nobody waiting; the next lets go of the record.
    core.poller.pushReadable(fd);
    try core.poll(.nowait, &completed);
    // It comes as the changelist is handed over for the write's
    // registration.
    core.poller.pushReadable(fd);
    core.poller.crowded = true;
    var writable: op.Op = .{ .kind = .{ .wait = .{ .writable = fd } } };
    try park(&core, &writable);
    core.poller.push(.{ .record = .{ .key = core.poller.keys[fd], .write = true } });
    try core.poll(.nowait, &completed);
    try testing.expectEqual(@as(usize, 2), completed.count);
    try writable.result.wait;
}

test "a full table's idle record that goes as room is made for it to go leaves its place to the next" {
    if (comptime !has_poller) return error.SkipZigTest;
    var core = try readiness.Readiness(Scripted).init(testing.allocator, 16);
    defer core.deinit();
    var completed: Completed = .{};
    // Every record taken, each idle.
    var waits: [16]op.Op = undefined;
    for (&waits, 0..) |*o, fd| {
        o.* = .{ .kind = .{ .wait = .{ .readable = @intCast(fd) } } };
        try park(&core, o);
        core.poller.pushReadable(fd);
        try core.poll(.nowait, &completed);
    }
    try testing.expectEqual(waits.len, completed.count);
    // The first is the one to go: its second event with nobody waiting comes
    // as its room is made.
    core.poller.pushReadable(0);
    try core.poll(.nowait, &completed);
    core.poller.pushReadable(0);
    core.poller.crowded = true;
    const fd = 20;
    var readable: op.Op = .{ .kind = .{ .wait = .{ .readable = fd } } };
    try park(&core, &readable);
    core.poller.pushReadable(fd);
    try core.poll(.nowait, &completed);
    try testing.expectEqual(waits.len + 1, completed.count);
    try readable.result.wait;
}

test "a wake taken as a registration makes room is still due, and the next poll answers it" {
    if (comptime !has_poller) return error.SkipZigTest;
    var core = try readiness.Readiness(Scripted).init(testing.allocator, 4);
    defer core.deinit();
    var completed: Completed = .{};
    core.poller.push(.wake);
    core.poller.crowded = true;
    var readable: op.Op = .{ .kind = .{ .wait = .{ .readable = 9 } } };
    try park(&core, &readable);
    // The poller has nothing left to say: only the core knows of it.
    try testing.expectEqual(@as(usize, 0), core.poller.count);
    try testing.expect(core.hasCompletions());
    try core.poll(.forever, &completed);
    try testing.expect(!core.hasCompletions());
    try testing.expectEqual(@as(usize, 0), completed.count);
}

/// Writes to a pipe when a test has waited on it too long, so a read stuck in
/// the kernel returns and the test can fail.
const Rescue = struct {
    fd: posix.fd_t,
    finished: std.atomic.Value(bool) = .init(false),

    fn run(r: *Rescue) void {
        for (0..200) |_| {
            if (r.finished.load(.acquire)) return;
            testing.io.sleep(.fromMilliseconds(10), .awake) catch return;
        }
        _ = posix.system.write(r.fd, "r", 1);
    }
};

test "a read of a blocking pipe whose bytes another loop took first waits again, and does not hold its thread" {
    if (comptime !has_poller) return error.SkipZigTest;
    var core = try readiness.Readiness(Scripted).init(testing.allocator, 4);
    defer core.deinit();
    var completed: Completed = .{};
    const pipe = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer for (pipe) |fd| {
        _ = posix.system.close(fd);
    };
    var bytes: [2][8]u8 = undefined;
    var data: [2][1][]u8 = .{ .{&bytes[0]}, .{&bytes[1]} };
    var reads: [2]op.Op = undefined;
    for (&reads, &data) |*o, *d| {
        o.* = .{ .kind = .{ .io = .{ .file_read_streaming = .{ .file = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } }, .data = d } } } };
        try park(&core, o);
    }
    // The event of a byte that is gone by the time it is acted on.
    core.poller.pushReadable(@intCast(pipe[0]));
    var rescue: Rescue = .{ .fd = pipe[1] };
    const thread = try std.Thread.spawn(.{}, Rescue.run, .{&rescue});
    const polled = core.poll(.nowait, &completed);
    rescue.finished.store(true, .release);
    thread.join();
    try polled;
    try testing.expectEqual(@as(usize, 0), completed.count);
    // The next is the first waiter's, and leaves nothing for the second.
    try testing.expect(posix.system.write(pipe[1], "x", 1) == 1);
    core.poller.pushReadable(@intCast(pipe[0]));
    try core.poll(.nowait, &completed);
    try testing.expectEqual(@as(usize, 1), completed.count);
    try testing.expectEqual(@as(usize, 1), try (try reads[0].result.io).file_read_streaming);
    try testing.expectEqual(@as(u8, 'x'), bytes[0][0]);
    try testing.expect(posix.system.write(pipe[1], "y", 1) == 1);
    core.poller.pushReadable(@intCast(pipe[0]));
    try core.poll(.nowait, &completed);
    try testing.expectEqual(@as(usize, 1), try (try reads[1].result.io).file_read_streaming);
    try testing.expectEqual(@as(u8, 'y'), bytes[1][0]);
}

test "a clock's timer that fires with the changelist full loses none of the events taken with it" {
    if (comptime !has_poller) return error.SkipZigTest;
    var core = try readiness.Readiness(Scripted).init(testing.allocator, 4);
    defer core.deinit();
    var completed: Completed = .{};
    var timer: op.Op = .{ .kind = .{ .timer = .{ .raw = .zero, .clock = .real } } };
    try park(&core, &timer);
    const fd = 9;
    var readable: op.Op = .{ .kind = .{ .wait = .{ .readable = fd } } };
    try park(&core, &readable);
    core.poller.crowds = true;
    core.poller.push(.{ .clock = .real });
    core.poller.pushReadable(fd);
    try core.poll(.nowait, &completed);
    try testing.expectEqual(@as(usize, 2), completed.count);
    try timer.result.timer;
    try readable.result.wait;
}

test "a clock's timers come out earliest first, however they were added and whichever were canceled" {
    if (comptime !has_poller) return error.SkipZigTest;
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    var waiters: [300]readiness.Waiter = undefined;
    var listed: [waiters.len]bool = undefined;
    var timers: readiness.Waiter.Timers = .{};
    for (0..20) |_| {
        for (&waiters, &listed) |*w, *in| {
            // Few enough deadlines that some are the same.
            w.* = .{ .deadline = .fromRaw(random.uintLessThan(u64, 200)) };
            timers.add(w);
            in.* = true;
        }
        for (&waiters, &listed) |*w, *in| {
            if (random.boolean()) continue;
            timers.remove(w);
            in.* = false;
            if (random.boolean()) continue;
            w.deadline = .fromRaw(random.uintLessThan(u64, 200));
            timers.add(w);
            in.* = true;
        }
        var last: u64 = 0;
        while (timers.first) |w| {
            try testing.expect(w.deadline.raw() >= last);
            last = w.deadline.raw();
            timers.remove(w);
            const i = w - &waiters[0];
            try testing.expect(listed[i]);
            listed[i] = false;
        }
        for (listed) |in| try testing.expect(!in);
    }
}

test "a clock's timers fire as they are due, and the kernel's is set for the next" {
    if (comptime !has_poller) return error.SkipZigTest;
    var core = try readiness.Readiness(Scripted).init(testing.allocator, 4);
    defer core.deinit();
    var completed: Completed = .{};
    const due: Io.Clock.Timestamp = .{ .raw = .fromNanoseconds(1), .clock = .real };
    const later: Io.Clock.Timestamp = .{ .raw = .fromNanoseconds(std.math.maxInt(i64)), .clock = .real };
    const latest: Io.Clock.Timestamp = .{ .raw = .fromNanoseconds(std.math.maxInt(i64) + 1), .clock = .real };
    var timers: [4]op.Op = undefined;
    for (&timers, [_]Io.Clock.Timestamp{ latest, due, later, due }) |*o, at| {
        o.* = .{ .kind = .{ .timer = at } };
        try park(&core, o);
    }
    core.poller.push(.{ .clock = .real });
    try core.poll(.nowait, &completed);
    try testing.expectEqual(@as(usize, 2), completed.count);
    try timers[1].result.timer;
    try timers[3].result.timer;
    const armed = core.armed[@backingInt(readiness.Clock.real)].?;
    try testing.expectEqual(@as(u64, std.math.maxInt(i64)), armed.raw());
    for ([_]usize{ 2, 0 }) |i| core.cancel(&timers[i]);
    try core.poll(.nowait, &completed);
    try testing.expectEqual(timers.len, completed.count);
    try testing.expectError(error.Canceled, timers[0].result.timer);
    try testing.expectError(error.Canceled, timers[2].result.timer);
}

test "a batch's read makes no call on a socket known to be empty" {
    if (comptime !has_poller) return error.SkipZigTest;
    var sockets: [2]posix.fd_t = undefined;
    try testing.expectEqual(posix.E.SUCCESS, posix.errno(posix.system.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &sockets)));
    defer for (sockets) |fd| {
        _ = posix.system.close(fd);
    };
    const fd = sockets[0];
    if (fd >= 1024) return error.SkipZigTest; // past the descriptors the script keeps
    var core = try readiness.Readiness(Scripted).init(testing.allocator, 4);
    defer core.deinit();
    var completed: Completed = .{};
    var storage: [1]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    const token: pending.Token = .of(&batch, 0);
    var buffer: [8]u8 = undefined;
    var data: [1][]u8 = .{&buffer};
    const read: Io.Operation = .{ .net_read = .{ .socket_handle = fd, .data = &data } };
    storage[0] = .{ .pending = undefined };
    pending.pack(token.pending(), read);
    const Peer = struct {
        fn send(socket: posix.fd_t, bytes: *const [2]u8) !void {
            try testing.expectEqual(posix.E.SUCCESS, posix.errno(posix.system.write(socket, bytes, bytes.len)));
        }
    };
    // Nothing is known of the socket: the call says it is empty.
    try core.submitPending(token, read);
    try testing.expect(!core.hasCompletions());
    const counted: readiness.Decoded = .{ .record = .{ .key = core.poller.keys[@intCast(fd)], .read = true, .available = 2 } };
    // An event counts two bytes, and the read it wakes takes both.
    try Peer.send(sockets[1], "ab");
    core.poller.push(counted);
    try core.poll(.nowait, &completed);
    try testing.expectEqual(@as(usize, 1), completed.count);
    // The next waits for an event: a call would have found these bytes.
    try Peer.send(sockets[1], "cd");
    try core.submitPending(token, read);
    try testing.expect(!core.hasCompletions());
    core.poller.push(counted);
    try core.poll(.nowait, &completed);
    try testing.expectEqual(@as(usize, 2), completed.count);
    try testing.expectEqualStrings("cd", buffer[0..2]);
    // An event that finds nobody waiting: the next read is made at once, and
    // what it took of the bytes counted is known to the one after.
    try Peer.send(sockets[1], "ef");
    core.poller.push(counted);
    try core.poll(.nowait, &completed);
    try core.submitPending(token, read);
    try testing.expect(core.hasCompletions());
    try core.poll(.nowait, &completed);
    try testing.expectEqual(@as(usize, 3), completed.count);
    try testing.expectEqualStrings("ef", buffer[0..2]);
    try Peer.send(sockets[1], "gh");
    try core.submitPending(token, read);
    try testing.expect(!core.hasCompletions());
    core.poller.push(counted);
    try core.poll(.nowait, &completed);
    try testing.expectEqual(@as(usize, 4), completed.count);
    try testing.expectEqualStrings("gh", buffer[0..2]);
}

test "an operation registers a descriptor only waits have registered, once, and trusts nothing learned of it before" {
    if (comptime !has_poller) return error.SkipZigTest;
    var sockets: [2]posix.fd_t = undefined;
    try testing.expectEqual(posix.E.SUCCESS, posix.errno(posix.system.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &sockets)));
    defer for (sockets) |fd| {
        _ = posix.system.close(fd);
    };
    const fd = sockets[0];
    if (fd >= 1024) return error.SkipZigTest; // past the descriptors the script keeps
    var core = try readiness.Readiness(Scripted).init(testing.allocator, 4);
    defer core.deinit();
    var completed: Completed = .{};
    var buffer: [8]u8 = undefined;
    var data: [1][]u8 = .{&buffer};
    var read: op.Op = .{ .kind = .{ .io = .{ .net_read = .{ .socket_handle = fd, .data = &data } } } };
    var readable: op.Op = .{ .kind = .{ .wait = .{ .readable = fd } } };
    // A wait that a cancel ends: the descriptor was not ready.
    try park(&core, &readable);
    core.cancel(&readable);
    try core.poll(.nowait, &completed);
    try testing.expectEqual(@as(usize, 1), core.poller.registrations);
    // The read is tried all the same, and finds what came meanwhile.
    try testing.expectEqual(posix.E.SUCCESS, posix.errno(posix.system.write(sockets[1], "ab", 2)));
    read.state.storage = .{ .scratch = undefined };
    try testing.expect(try core.submit(&read));
    try testing.expectEqual(@as(usize, 2), (try (try read.result.io).net_read).data_len);
    // One that waits registers the descriptor for itself, and the next
    // trusts that.
    for (0..2) |_| {
        try park(&core, &read);
        try testing.expectEqual(@as(usize, 2), core.poller.registrations);
        try testing.expectEqual(posix.E.SUCCESS, posix.errno(posix.system.write(sockets[1], "cd", 2)));
        core.poller.pushReadable(@intCast(fd));
        try core.poll(.nowait, &completed);
        try testing.expectEqual(@as(usize, 2), (try (try read.result.io).net_read).data_len);
    }
    try testing.expectEqual(@as(usize, 3), completed.count);
}

test "epoll sets a wait's timer again only for a nearer deadline, and after it has fired" {
    if (comptime !op.has_epoll) return error.SkipZigTest;
    const Epoll = @import("readiness/Epoll.zig");
    const clocks = @import("../clock.zig");
    const clock: clocks.Source = .system;
    var e = try Epoll.init();
    defer e.deinit();
    e.wake();
    try testing.expectEqual(@as(usize, 1), (try e.wait(.{ .up_to = .literal("60s") })).len);
    const set = e.wait_at;
    // Setting it moves `wait_at`, as no two are set at one time. One deadline
    // waited for again, and then ones ever later.
    for (0..1000) |i| {
        e.woken();
        e.wake();
        const span: clocks.Span = if (i % 2 == 0) try clock.awake().durationTo(set) else .literal("60s");
        try testing.expectEqual(@as(usize, 1), (try e.wait(.{ .up_to = span })).len);
        try testing.expectEqual(set, e.wait_at);
    }
    e.woken();
    // A nearer one ends its wait on time, each time it is waited for.
    for (0..2) |_| {
        const start = clock.awake();
        while (clocks.since(start, clock.awake()).compare(.literal("1ms")) == .lt) _ = try e.wait(.{ .up_to = .literal("1ms") });
        try testing.expect(e.wait_at.compare(set) == .lt);
        try testing.expect(clocks.since(start, clock.awake()).compare(.literal("10s")) == .lt);
    }
}
