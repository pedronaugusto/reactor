//! The native backends' lifetime regressions: ownership, bounded scheduling, replay and native kernel evidence.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const linux = std.os.linux;
const shakedown = @import("shakedown");
const reactor = @import("reactor.zig");
const Loop = reactor.Loop;
const loop_internal = @import("loop/internal.zig");
const Runtime = reactor.Runtime;
const Driver = @import("testing/Driver.zig");
const perform = @import("ops/perform.zig");
const stacks_ = @import("scheduler/stacks.zig");
const pending = @import("backend/pending.zig");
const UringRequest = @import("backend/op.zig").UringRequest;
const backend_op = @import("backend/op.zig");
const UringState = backend_op.UringState;

fn native(r: *Runtime, backend: Loop.Backend) !void {
    r.init(testing.allocator, .{ .workers = 0, .backend = backend, .max_tasks = 64 }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
}
fn ms(value: i64) Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(value), .clock = .awake } };
}

test "native: callback delivery permits reuse and never also enters reap" {
    const Count = struct {
        const Self = @This();
        count: usize = 0,
        completion: Loop.Completion = .{ .run = done },
        fn done(c: *Loop.Completion, loop: *Loop, op: *Loop.Op) void {
            const count: *Self = @fieldParentPtr("completion", c);
            count.count += 1;
            if (count.count < 8) {
                op.backend.kind = .{ .timer = .now(testing.io, .awake) };
                loop.submit(op) catch @panic("bounded callback resubmission failed");
            }
        }
    };
    var loop: Loop = undefined;
    loop.init(testing.allocator, .{ .max_ops = 4 }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer loop.deinit();
    var count: Count = .{};
    var op: Loop.Op = .{ .backend = .{ .kind = .{ .timer = .now(testing.io, .awake) } }, .completion = &count.completion };
    try loop.submit(&op);
    while (count.count < 8) _ = try loop.run(.once);
    var reaped: [1]*Loop.Op = undefined;
    try testing.expectEqual(@as(usize, 0), loop.reap(&reaped).len);
    try testing.expectEqual(@as(u32, 0), loop.in_flight);
}

test "native: a timer canceled from the callback of another due at its tick completes once, canceled" {
    const Pair = struct {
        const Self = @This();
        ops: [2]Loop.Op = undefined,
        first: Loop.Completion = .{ .run = cancelSecond },
        second: Loop.Completion = .{ .run = countSecond },
        fired: usize = 0,
        canceled: usize = 0,

        fn cancelSecond(c: *Loop.Completion, loop: *Loop, _: *Loop.Op) void {
            const pair: *Self = @alignCast(@fieldParentPtr("first", c)); // safe: the field belongs to this record
            pair.fired += 1;
            loop.cancel(&pair.ops[1]);
        }
        fn countSecond(c: *Loop.Completion, _: *Loop, op: *Loop.Op) void {
            const pair: *Self = @alignCast(@fieldParentPtr("second", c)); // safe: the field belongs to this record
            if (op.backend.result.timer) |_| {
                pair.fired += 1;
            } else |_| pair.canceled += 1;
        }
    };
    var loop: Loop = undefined;
    loop.init(testing.allocator, .{ .max_ops = 4 }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer loop.deinit();
    // One tick for both, not the first of a slot above level 0.
    var at = Io.Clock.Timestamp.now(testing.io, .awake).addDuration(.{ .raw = .fromMilliseconds(2), .clock = .awake });
    at.raw.nanoseconds += 5 * std.time.ns_per_us - @mod(at.raw.nanoseconds, 64 * std.time.ns_per_us);
    var pair: Pair = .{};
    pair.ops = .{
        .{ .backend = .{ .kind = .{ .timer = at } }, .completion = &pair.first },
        .{ .backend = .{ .kind = .{ .timer = at } }, .completion = &pair.second },
    };
    for (&pair.ops) |*op| try loop.submit(op);
    while (pair.fired == 0) _ = try loop.run(.once);
    _ = try loop.run(.nowait);
    try testing.expectEqual(@as(usize, 1), pair.fired);
    try testing.expectEqual(@as(usize, 1), pair.canceled);
    try testing.expectEqual(@as(u32, 0), loop.in_flight);
    try testing.expect(!loop.waiting());
}

test "native: a timer its callback submits again for a passed time leaves run(.nowait) to return" {
    const Again = struct {
        const Self = @This();
        fired: usize = 0,
        completion: Loop.Completion = .{ .run = again },

        fn again(c: *Loop.Completion, loop: *Loop, op: *Loop.Op) void {
            const a: *Self = @alignCast(@fieldParentPtr("completion", c)); // safe: the field belongs to this record
            _ = op.backend.result.timer catch return;
            a.fired += 1;
            // Ends the test where the run goes on for good.
            if (a.fired < 1000) loop.submit(op) catch @panic("a loop has room for every timer of its wheel");
        }
    };
    var loop: Loop = undefined;
    loop.init(testing.allocator, .{ .max_ops = 4 }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer loop.deinit();
    var a: Again = .{};
    var op: Loop.Op = .{ .backend = .{ .kind = .{ .timer = .{ .raw = .zero, .clock = .awake } } }, .completion = &a.completion };
    try loop.submit(&op);
    _ = try loop.run(.nowait);
    // Before the kernel is asked, and after.
    try testing.expectEqual(@as(usize, 2), a.fired);
    // The next turn is due at once.
    try testing.expectEqual(@as(?Io.Duration, .zero), loop.nextTimeout());
    loop.cancel(&op);
    try testing.expect(!loop.waiting());
}

fn ownershipProperty(_: void, c: *shakedown.Case) !void {
    // Exhaust every ordering, including a notification before the primary
    // and a linked timer before either. A frame is free only after all 3.
    var state: UringState = .{ .timeout_pending = true };
    var order = [_]u8{ 0, 1, 2 };
    for (0..3) |i| {
        const j = i + @as(usize, @intCast(c.source.below(2 - i)));
        std.mem.swap(u8, &order[i], &order[j]);
    }
    for (order, 0..) |event, i| {
        switch (event) {
            0 => state.completed(.{ .user_data = 0, .res = 100, .flags = linux.IORING_CQE_F_MORE }),
            1 => state.completed(.{ .user_data = 0, .res = 0, .flags = linux.IORING_CQE_F_NOTIF }),
            2 => state.timeout_pending = false,
            else => unreachable, // unreachable: only three event kinds
        }
        try testing.expectEqual(i == 2, state.ready());
    }
    try testing.expectEqual(@as(i32, 100), state.primary.res);
}

test "native: linked timeout and zero-copy notifications retain every completion ordering" {
    const searched = try shakedown.explore(testing.allocator, {}, ownershipProperty, .{});
    try testing.expect(searched.complete);
    try testing.expectEqual(@as(u64, 6), searched.runs);
}

fn fakeRequest(_: Io) anyerror!usize {
    var byte: [1]u8 = undefined;
    const handle: Io.File.Handle = if (builtin.target.os.tag == .windows) @ptrFromInt(42) else 42; // safe: the fake never dereferences a descriptor
    var op: Loop.Op = .{ .backend = .{ .kind = .{ .read_at = .{ .file = handle, .buffer = &byte, .offset = 0 } } } };
    try perform.run(&op, .{});
    return op.backend.result.read_at;
}

fn raceProperty(_: void, c: *shakedown.Case) !void {
    var d: Driver = undefined;
    try d.initSource(c.gpa, c.source, .{ .max_tasks = 32, .stack_size = .fromRaw(128 << 10), .offload = .none });
    defer d.deinit();
    const io = d.io();
    const n = 1 + c.source.below(7);
    var tasks: [8]Io.Future(anyerror!usize) = undefined;
    for (tasks[0..@intCast(n)]) |*task| task.* = try io.concurrent(fakeRequest, .{io});
    for (tasks[0..@intCast(n)]) |*task| {
        const result = if (c.source.below(1) == 0) task.await(io) else task.cancel(io);
        if (result) |got| try testing.expectEqual(@as(usize, 0), got) else |err| try testing.expectEqual(error.Canceled, err);
    }
    try testing.expectEqual(@as(usize, 0), d.fake.ops.items.len);
    try testing.expectEqual(@as(u32, 0), d.runtime.stats().tasks);
    try testing.expectEqual(@as(u32, 0), d.runtime.core.processors[0].loop.in_flight);
}

test "native: cancellation schedules share a shrinkable source with the production scheduler" {
    try shakedown.check(testing.allocator, {}, raceProperty, .{ .cases = 128, .regressions = &.{ "0", "7:1:0:1" } });
}

/// One to three requests, each awaited or canceled, through the production
/// scheduler on the seeded fake: `explore` makes every completion, delay
/// and cancel order the fake can, with up to `delays` choices that hold an
/// operation back or lose a cancel to a completion.
fn searchedRace(_: void, c: *shakedown.Case) !void {
    var d: Driver = undefined;
    try d.initSource(c.gpa, c.source, .{ .max_tasks = 8, .stack_size = .fromRaw(128 << 10), .offload = .none });
    defer d.deinit();
    const io = d.io();
    const n = 1 + c.source.below(2);
    var tasks: [3]Io.Future(anyerror!usize) = undefined;
    for (tasks[0..@intCast(n)]) |*task| task.* = try io.concurrent(fakeRequest, .{io});
    for (tasks[0..@intCast(n)]) |*task| {
        const result = if (c.source.below(1) == 0) task.await(io) else task.cancel(io);
        if (result) |got| try testing.expectEqual(@as(usize, 0), got) else |err| try testing.expectEqual(error.Canceled, err);
    }
    try testing.expectEqual(@as(usize, 0), d.fake.ops.items.len);
    try testing.expectEqual(@as(u32, 0), d.runtime.stats().tasks);
    try testing.expectEqual(@as(u32, 0), d.runtime.core.processors[0].loop.in_flight);
}

test "native: every completion and cancel order of up to three requests, searched through the production scheduler" {
    const searched = try shakedown.explore(testing.allocator, {}, searchedRace, .{ .max_deviations = 6 });
    try testing.expect(searched.complete);
}

fn witness(_: void, c: *shakedown.Case) !void {
    var d: Driver = undefined;
    try d.initSource(c.gpa, c.source, .{ .max_tasks = 8, .stack_size = .fromRaw(128 << 10), .offload = .none });
    defer d.deinit();
    var future = try d.io().concurrent(fakeRequest, .{d.io()});
    _ = try future.await(d.io());
    if (c.source.below(1) == 1) return error.ExpectedWitness;
}

test "native: a scheduler property failure shrinks and its tape replays" {
    var report: shakedown.CheckReport = undefined;
    try testing.expectError(error.PropertyFailed, shakedown.check(testing.allocator, {}, witness, .{ .cases = 32, .seed = 7, .diagnostics = &report, .fuzz = false }));
    defer report.deinit();
    try testing.expectEqual(error.ExpectedWitness, report.err);
    try testing.expect(report.shrink_runs > 0);
    var text: Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try (shakedown.Source.Tape{ .choices = report.tape }).format(&text.writer);
    var replay: shakedown.CheckReport = undefined;
    try testing.expectError(error.PropertyFailed, shakedown.check(testing.allocator, {}, witness, .{ .cases = 0, .regressions = &.{text.written()}, .diagnostics = &replay, .fuzz = false }));
    defer replay.deinit();
    try testing.expectEqualSlices(u64, report.tape, replay.tape);
}

test "native: each failed submission leaves no operation or frame retained" {
    for (1..9) |step| {
        var d: Driver = undefined;
        try d.init(testing.allocator, 0, .{ .max_tasks = 16, .offload = .none });
        defer d.deinit();
        d.fake.fail_submit_at = step;
        for (1..9) |attempt| {
            var task = try d.io().concurrent(fakeRequest, .{d.io()});
            const result = task.await(d.io());
            if (attempt == step) try testing.expectError(error.SystemResources, result) else try testing.expectEqual(@as(usize, 0), try result);
        }
        try testing.expectEqual(@as(usize, 0), d.fake.ops.items.len);
        try testing.expectEqual(@as(u32, 0), d.runtime.stats().tasks);
    }
}

test "native: a registered pool uses fixed reads and writes and unregisters after draining" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    try native(&r, .io_uring);
    defer r.deinit();
    var pool = reactor.net.Receiver.Pool.init(testing.allocator, r.io(), .{ .buffers = 2, .buffer_len = .fromRaw(4096), .registered = true }) catch |err| switch (err) {
        error.Unsupported => return error.SkipZigTest,
        else => return err,
    };
    defer pool.deinit(testing.allocator, r.io());
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(r.io(), "fixed-buffer", .{ .read = true });
    defer file.close(r.io());
    const ring = r.core.processors[0].loop.backend.io_uring;
    @memset(pool.memory, 0x3d);
    var write: Loop.Op = .{ .backend = .{ .kind = .{ .write_at = .{ .file = file.handle, .bytes = pool.memory[0..4096], .offset = 0 } } } };
    try testing.expect(!try ring.submit(&write.backend));
    const sqe = ring.ring.sq.sqes[(ring.ring.sq.sqe_tail -% 1) & ring.ring.sq.mask];
    try testing.expectEqual(linux.IORING_OP.WRITE_FIXED, sqe.opcode);
    // Use the ordinary loop path for delivery accounting after inspecting.
    // The ring already owns this request, so complete it with a sink here.
    const Sink = struct {
        const Self = @This();
        completed: bool = false,
        pub fn complete(self: *Self, _: *backend_op.Op) void {
            self.completed = true;
        }
        pub fn completePending(_: *Self, _: pending.Token, _: pending.Outcome) void {
            @panic("no batch in this test");
        }
        pub fn notified(_: *Self) void {}
    };
    var sink: Sink = .{};
    while (!sink.completed) try ring.poll(.forever, &sink);
    try testing.expectEqual(@as(usize, 4096), try write.backend.result.write_at);
    @memset(pool.memory[4096..], 0);
    var read: Loop.Op = .{ .backend = .{ .kind = .{ .read_at = .{ .file = file.handle, .buffer = pool.memory[4096..], .offset = 0 } } } };
    try testing.expect(!try ring.submit(&read.backend));
    try testing.expectEqual(linux.IORING_OP.READ_FIXED, ring.ring.sq.sqes[(ring.ring.sq.sqe_tail -% 1) & ring.ring.sq.mask].opcode);
    sink.completed = false;
    while (!sink.completed) try ring.poll(.forever, &sink);
    try testing.expectEqual(@as(usize, 4096), try read.backend.result.read_at);
    for (pool.memory[4096..]) |byte| try testing.expectEqual(@as(u8, 0x3d), byte);
    const slot = pool.fixed.?.items[0].index;
    try testing.expectEqual(@as(u32, 0), ring.buffers.slots[slot].users);
}

test "native: explicitly requested SQPOLL stays enabled and wakes after idle" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var loop: Loop = undefined;
    loop.init(testing.allocator, .{ .backend = .io_uring, .max_ops = 8, .sqpoll = .{ .idle = .literal("1ms") } }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer loop.deinit();
    try testing.expect(loop.backend.io_uring.ring.flags & linux.IORING_SETUP_SQPOLL != 0);
    try testing.io.sleep(.fromMilliseconds(10), .awake);
    const Request = struct {
        fn prepare(_: *UringRequest, sqe: *linux.io_uring_sqe) void {
            sqe.prep_nop();
        }
    };
    var nop: UringRequest = .{ .prepare = Request.prepare };
    var op: Loop.Op = .{ .backend = .{ .kind = .{ .raw = .{ .uring = &nop } } } };
    try loop.submit(&op);
    var reaped: [1]*Loop.Op = undefined;
    while (loop.reap(&reaped).len == 0) _ = try loop.run(.once);
    try testing.expectEqual(@as(i32, 0), (try op.backend.result.raw).uring);
}

test "native: a callback that submits what completes at once leaves run(.nowait) to return to a host with the handle" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const Again = struct {
        const Self = @This();
        ran: usize = 0,
        ending: bool = false,
        completion: Loop.Completion = .{ .run = again },
        nop: UringRequest = .{ .prepare = prepare },

        fn prepare(_: *UringRequest, sqe: *linux.io_uring_sqe) void {
            sqe.prep_nop();
        }
        fn again(c: *Loop.Completion, loop: *Loop, op: *Loop.Op) void {
            const a: *Self = @alignCast(@fieldParentPtr("completion", c)); // safe: the field belongs to this record
            a.ran += 1;
            // Ends the test where the run goes on for good.
            if (!a.ending and a.ran < 1000) loop.submit(op) catch @panic("a loop has room for its one operation");
        }
    };
    var loop: Loop = undefined;
    loop.init(testing.allocator, .{ .backend = .io_uring, .max_ops = 8 }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer loop.deinit();
    const handle = try loop.backendHandle();
    var a: Again = .{};
    var op: Loop.Op = .{ .backend = .{ .kind = .{ .raw = .{ .uring = &a.nop } } }, .completion = &a.completion };
    try loop.submit(&op);
    _ = try loop.run(.nowait);
    const ran = a.ran;
    var fds = [1]std.posix.pollfd{.{ .fd = handle, .events = std.posix.POLL.IN, .revents = 0 }};
    const readable = try std.posix.poll(&fds, 0) != 0;
    a.ending = true;
    while (loop.waiting()) _ = try loop.run(.once);
    try testing.expect(ran < 100);
    // The host is told to come back for what the last callback submitted.
    try testing.expect(readable);
}

fn boundPair(io: Io, interface: Io.net.Interface) !void {
    var listener = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var connected = try reactor.net.connect(io, &listener.socket.address, .{
        .local_address = .{ .ip4 = .loopback(0) },
        .interface = interface,
        .timeout = ms(1000),
    });
    defer connected.stream.deinit(io);
    const accepted = try listener.accept(io);
    defer accepted.close(io);
    try testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &accepted.socket.address.ip4.bytes);
    try testing.expectEqual(connected.stream.borrow().socket.address.getPort(), accepted.socket.address.getPort());
}

test "native: native and foreign dialing bind the requested address and interface" {
    const name = if (builtin.target.os.tag == .linux) "lo" else if (builtin.target.os.tag == .macos) "lo0" else return error.SkipZigTest;
    const interface_name = try Io.net.Interface.Name.fromSlice(name);
    const selected = try interface_name.resolve(testing.io);
    try boundPair(testing.io, selected);
    var r: Runtime = undefined;
    try native(&r, .auto);
    defer r.deinit();
    try boundPair(r.io(), selected);
    const target: Io.net.IpAddress = .{ .ip4 = .loopback(9) };
    try testing.expectError(error.AddressFamilyUnsupported, reactor.net.connect(r.io(), &target, .{ .local_address = .{ .ip6 = .loopback(0) } }));
}

const Step = struct { kind: u8, offset: u8, length: u8, byte: u8 };
const Observation = struct { count: usize = 0, err: ?anyerror = null, bytes: [32]u8 = @splat(0) };
fn fileSequence(io: Io, dir: Io.Dir, path: []const u8, steps: []const Step, out: []Observation) !void {
    const file = try dir.createFile(io, path, .{ .read = true });
    defer file.close(io);
    for (steps, out) |step, *observation| {
        var bytes: [32]u8 = @splat(step.byte);
        switch (step.kind) {
            0 => file.writePositionalAll(io, bytes[0..step.length], step.offset) catch |err| {
                observation.err = err;
            },
            1 => observation.count = file.readPositionalAll(io, observation.bytes[0..step.length], step.offset) catch |err| blk: {
                observation.err = err;
                break :blk 0;
            },
            2 => observation.count = (try file.stat(io)).size,
            3 => try file.setLength(io, step.offset),
            4 => {
                if (dir.openFile(io, "missing-differential", .{})) |unexpected| {
                    unexpected.close(io);
                    return error.MissingFileOpened;
                } else |err| observation.err = err;
            },
            5 => {
                if (dir.createFile(io, path, .{ .exclusive = true })) |unexpected| {
                    unexpected.close(io);
                    return error.ExclusiveFileReplaced;
                } else |err| observation.err = err;
            },
            else => unreachable, // unreachable: the generator draws six operations
        }
    }
}
fn differential(_: void, c: *shakedown.Case) !void {
    // The oracle runs on the case's own `Io`, `std.testing.io`, a new one per input.
    const oracle = testing.io;
    var r: Runtime = undefined;
    try native(&r, .auto);
    defer r.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var steps: [24]Step = undefined;
    const length: usize = 1 + @as(usize, @intCast(c.source.below(23)));
    for (steps[0..length]) |*step| step.* = .{ .kind = @intCast(c.source.below(5)), .offset = @intCast(c.source.below(63)), .length = @intCast(c.source.below(32)), .byte = @intCast(c.source.below(255)) };
    var expected: [24]Observation = @splat(.{});
    var actual: [24]Observation = @splat(.{});
    try fileSequence(oracle, tmp.dir, "oracle", steps[0..length], expected[0..length]);
    try fileSequence(r.io(), tmp.dir, "candidate", steps[0..length], actual[0..length]);
    for (expected[0..length], actual[0..length]) |a, b| {
        try testing.expectEqual(a.count, b.count);
        try testing.expectEqual(a.err, b.err);
        try testing.expectEqualSlices(u8, &a.bytes, &b.bytes);
    }
    const left = try tmp.dir.openFile(oracle, "oracle", .{});
    defer left.close(oracle);
    const right = try tmp.dir.openFile(r.io(), "candidate", .{});
    defer right.close(r.io());
    var a: [128]u8 = undefined;
    var b: [128]u8 = undefined;
    const n = try left.readPositionalAll(oracle, &a, 0);
    try testing.expectEqual(n, try right.readPositionalAll(r.io(), &b, 0));
    try testing.expectEqualSlices(u8, a[0..n], b[0..n]);
}

test "native: generated native file contents metadata and errors match Threaded" {
    try shakedown.check(testing.allocator, {}, differential, .{ .cases = 64, .regressions = &.{ "0:0:0:0:0", "3:0:3f:20:ff:1:3f:20" } });
}

fn blockedPipe(lane: Io, io: Io, file: Io.File, begun: *Io.Event) !usize {
    begun.set(io);
    var byte: [1]u8 = undefined;
    return (try lane.operate(.{ .file_read_streaming = .{ .file = file, .data = &.{&byte} } })).file_read_streaming;
}
fn onPipe(io: Io, lane: Io, file: Io.File, begun: *Io.Event) !usize {
    return reactor.blocking(io, .wait, blockedPipe, .{ lane, io, file, begun });
}
test "V3 owned lane cancellation interrupts a blocked Threaded pipe read" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var r: Runtime = undefined;
    try native(&r, .auto);
    defer r.deinit();
    const pipe = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer for (pipe) |fd| {
        _ = std.posix.system.close(fd);
    };
    var begun: Io.Event = .unset;
    const file: Io.File = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } };
    var future = try r.io().concurrent(onPipe, .{ r.io(), r.core.lanes.executor(.wait), file, &begun });
    try begun.wait(r.io());
    try r.io().sleep(.fromMilliseconds(2), .awake);
    try testing.expectError(error.Canceled, future.cancel(r.io()));
    try testing.expectEqual(@as(u64, 0), r.stats().lanes[@backingInt(Runtime.Lane.wait)].@"inline");
}

test "native: cross-ring message wake reaches the target CQ and disabled support uses eventfd" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var source: Loop = undefined;
    source.init(testing.allocator, .{ .backend = .io_uring, .max_ops = 8 }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer source.deinit();
    if (!source.backend.io_uring.features.msg_ring) return error.SkipZigTest;
    var target: Loop = undefined;
    try target.init(testing.allocator, .{ .backend = .io_uring, .max_ops = 8 });
    defer target.deinit();
    loop_internal.wakeFrom(&target, &source);
    const ring = &source.backend.io_uring.ring;
    try testing.expectEqual(linux.IORING_OP.MSG_RING, ring.sq.sqes[(ring.sq.sqe_tail -% 1) & ring.sq.mask].opcode);
    const tail = ring.sq.sqe_tail;
    for (0..1024) |_| loop_internal.wakeFrom(&target, &source);
    try testing.expectEqual(tail, ring.sq.sqe_tail);
    _ = try source.run(.nowait);
    // A DEFER_TASKRUN target must enter before remote task work is
    // published as a CQE. Its CQ head proves the message was consumed.
    const head = target.backend.io_uring.ring.cq.head.*;
    for (0..100) |_| {
        _ = try target.run(.nowait);
        if (target.backend.io_uring.ring.cq.head.* != head) break;
        _ = try source.run(.nowait);
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expect(target.backend.io_uring.ring.cq.head.* != head);
    try testing.expect(!target.backend.io_uring.wake_pending.raised(.acquire));
    // A failed source CQE must clear coalescing and use the retained
    // target's eventfd. The message is submitted at once, so aim it at a
    // descriptor that is not a ring.
    const target_fd = target.backend.io_uring.ring.fd;
    target.backend.io_uring.ring.fd = -1;
    loop_internal.wakeFrom(&target, &source);
    target.backend.io_uring.ring.fd = target_fd;
    for (0..100) |_| {
        _ = try source.run(.nowait);
        if (target.backend.io_uring.wake_pending.raised(.acquire)) break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expect(target.backend.io_uring.wake_pending.raised(.acquire));
    try testing.expect(!target.backend.io_uring.message_pending.raised(.acquire));
    _ = try target.run(.nowait);
    source.backend.io_uring.features.msg_ring = false;
    loop_internal.wakeFrom(&target, &source);
    try testing.expect(target.backend.io_uring.wake_pending.raised(.acquire));
    _ = try target.run(.nowait);
    _ = try source.run(.nowait);
}

fn ringGuard(done: *std.atomic.Value(bool)) void {
    for (0..2000) |_| {
        if (done.load(.acquire)) return;
        testing.io.sleep(.fromMilliseconds(1), .awake) catch return;
    }
    std.process.exit(97);
}
fn pressureLoop() !Loop {
    var loop: Loop = undefined;
    try loop.init(testing.allocator, .{ .backend = .io_uring, .max_ops = 128, .submission_entries = 2 });
    return loop;
}
test "native: a spawner that never returns to its loop still wakes a sleeping worker" {
    var r: Runtime = undefined;
    r.init(testing.allocator, .{ .workers = 1, .max_tasks = 64 }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer r.deinit();
    const io = r.io();
    // The worker spins briefly, then sleeps in its kernel.
    try io.sleep(.fromMilliseconds(30), .awake);
    const Mark = struct {
        fn run(flag: *std.atomic.Value(u32)) Io.Cancelable!void {
            flag.store(1, .release);
        }
    };
    var ran: std.atomic.Value(u32) = .init(0);
    var group: Io.Group = .init;
    // The second spawn pushes the first out of the LIFO slot into the
    // queue another processor can take.
    try group.concurrent(io, Mark.run, .{&ran});
    try group.concurrent(io, Mark.run, .{&ran});
    // Hold this processor with no cancelation point: only a wake sent at
    // once reaches the worker, not one waiting for the next poll.
    const system = testing.io;
    const until = Io.Clock.awake.now(system).nanoseconds + 2 * std.time.ns_per_s;
    while (ran.load(.acquire) == 0 and Io.Clock.awake.now(system).nanoseconds < until) std.atomic.spinLoopHint();
    const woken = ran.load(.acquire) != 0;
    try group.await(io);
    try testing.expect(woken);
}

test "native: full SQ and CQ drain ownership without invoking callbacks during submit" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    // A host may return an initialized empty loop by value before entry.
    var loop = pressureLoop() catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer loop.deinit();
    var done = std.atomic.Value(bool).init(false);
    const guard = try std.Thread.spawn(.{}, ringGuard, .{&done});
    defer {
        done.store(true, .release);
        guard.join();
    }
    const Counter = struct {
        count: usize = 0,
        completion: Loop.Completion = .{ .run = callback },
        fn prepare(_: *UringRequest, sqe: *linux.io_uring_sqe) void {
            sqe.prep_nop();
        }
        fn callback(c: *Loop.Completion, _: *Loop, _: *Loop.Op) void {
            const counter: *@This() = @fieldParentPtr("completion", c);
            counter.count += 1;
        }
    };
    var counter: Counter = .{};
    var nop: UringRequest = .{ .prepare = Counter.prepare };
    var ops: [128]Loop.Op = undefined;
    for (&ops) |*op| {
        op.* = .{ .backend = .{ .kind = .{ .raw = .{ .uring = &nop } } }, .completion = &counter.completion };
        try loop.submit(op);
        loop.cancel(op);
        try testing.expectEqual(@as(usize, 0), counter.count);
    }
    while (counter.count < ops.len) _ = try loop.run(.once);
    try testing.expectEqual(@as(u32, 0), loop.in_flight);
    try testing.expectEqual(@as(usize, 0), loop.backend.io_uring.active);
}

test "native: native linked connect deadline drains timer and socket before releasing the frame" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    try native(&r, .io_uring);
    defer r.deinit();
    if (!r.core.processors[0].loop.backend.io_uring.features.linked_timeout) return error.SkipZigTest;
    const io = r.io();
    // A listener nobody accepts from drops the SYN once its queue is full,
    // so the next connect waits out its deadline in the kernel.
    var server = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .kernel_backlog = 0 });
    defer server.deinit(io);
    var held: [4]?Io.net.Stream = @splat(null);
    defer for (held) |slot| if (slot) |stream| stream.close(io);
    var expired = false;
    for (&held) |*slot| {
        var connected = reactor.net.connect(io, &server.socket.address, .{ .timeout = ms(50) }) catch |err| switch (err) {
            error.Timeout => {
                expired = true;
                break;
            },
            else => return err,
        };
        var stream: Io.net.Stream = undefined;
        connected.stream.take(&stream);
        slot.* = stream;
    }
    if (!expired) return error.SkipZigTest;
    try testing.expectEqual(@as(u32, 0), r.core.processors[0].loop.in_flight);
    // The ring is whole afterwards: a connect with room in the queue works.
    const peer = try server.accept(io);
    peer.close(io);
    var later = try reactor.net.connect(io, &server.socket.address, .{ .timeout = ms(1000) });
    later.stream.deinit(io);
}

test "native: a read under a deadline drains timer and read before releasing the frame" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    try native(&r, .io_uring);
    defer r.deinit();
    var server = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(r.io(), .{});
    defer server.deinit(r.io());
    const stream = try server.socket.address.connect(r.io(), .{ .mode = .stream });
    defer stream.close(r.io());
    const peer = try server.accept(r.io());
    defer peer.close(r.io());
    const pair = [_]Io.net.Socket{ stream.socket, peer.socket };
    var byte: [1]u8 = undefined;
    var data: [1][]u8 = .{&byte};
    try testing.expectError(error.Timeout, r.io().operateTimeout(.{ .net_read = .{ .socket_handle = pair[0].handle, .data = &data } }, ms(1)));
    var storage: [1]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    defer batch.cancel(r.io());
    _ = batch.add(.{ .net_read = .{ .socket_handle = pair[0].handle, .data = &data } });
    try testing.expectError(error.Timeout, batch.awaitConcurrent(r.io(), ms(1)));
    try testing.expect(batch.pending.head == .none and batch.submitted.head != .none);
    _ = try (try r.io().operate(.{ .net_write = .{ .socket_handle = pair[1].handle, .data = &.{"z"} } })).net_write;
    try batch.awaitConcurrent(r.io(), ms(1000));
    const completion = batch.next().?;
    try testing.expectEqual(@as(usize, 1), (try completion.result.net_read).data_len);
    try testing.expectEqual(@as(u8, 'z'), byte[0]);
    try testing.expectEqual(@as(u32, 0), r.core.processors[0].loop.in_flight);
}

fn drainPayload(socket: Io.net.Socket, total: usize) !void {
    var buffer: [4096]u8 = undefined;
    var received: usize = 0;
    while (received < total) {
        var data: [1][]u8 = .{buffer[0..@min(buffer.len, total - received)]};
        const n = (try (try testing.io.operate(.{ .net_read = .{ .socket_handle = socket.handle, .data = &data } })).net_read).data_len;
        if (n == 0) return error.EndOfStream;
        for (buffer[0..n]) |byte| try testing.expectEqual(@as(u8, 0x6d), byte);
        received += n;
    }
}
test "native: native zero-copy send completes ownership before payload reuse" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var loop: Loop = undefined;
    loop.init(testing.allocator, .{ .backend = .io_uring, .max_ops = 8, .zero_copy_min = .fromRaw(1) }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer loop.deinit();
    if (!loop.backend.io_uring.features.zero_copy) return error.SkipZigTest;
    for ([_]bool{ false, true }) |invalid| {
        var server = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(testing.io, .{});
        defer server.deinit(testing.io);
        const stream = try server.socket.address.connect(testing.io, .{ .mode = .stream });
        defer stream.close(testing.io);
        const peer = try server.accept(testing.io);
        defer peer.close(testing.io);
        var payload: [64 << 10]u8 = @splat(0x6d);
        var reader = try testing.io.concurrent(drainPayload, .{ peer.socket, payload.len });
        defer _ = reader.cancel(testing.io) catch {};
        var sent: usize = 0;
        var notified = false;
        while (sent < payload.len) {
            var op: Loop.Op = .{ .backend = .{ .kind = .{ .io = .{ .net_write = .{ .socket_handle = stream.socket.handle, .data = &.{payload[sent..]} } } } } };
            try loop.submit(&op);
            try testing.expectEqual(linux.IORING_OP.SEND_ZC, loop.backend.io_uring.ring.sq.sqes[(loop.backend.io_uring.ring.sq.sqe_tail -% 1) & loop.backend.io_uring.ring.sq.mask].opcode);
            // Unknown SEND_ZC flags produce native EINVAL; ordinary SEND must
            // retry while the same operation and buffer remain retained.
            if (invalid) loop.backend.io_uring.ring.sq.sqes[(loop.backend.io_uring.ring.sq.sqe_tail -% 1) & loop.backend.io_uring.ring.sq.mask].ioprio = std.math.maxInt(u16);
            var out: [1]*Loop.Op = undefined;
            while (loop.reap(&out).len == 0) _ = try loop.run(.once);
            const n = try (try op.backend.result.io).net_write;
            try testing.expect(n > 0);
            try testing.expect(op.backend.state.uring.ready());
            if (invalid) try testing.expect(op.backend.state.uring.use_copy);
            notified = notified or op.backend.state.uring.notification_seen;
            @memset(payload[sent..][0..n], 0);
            sent += n;
        }
        try reader.await(testing.io);
        if (!invalid) try testing.expect(notified);
        try testing.expectEqual(@as(usize, 0), loop.backend.io_uring.active);
    }
}

const FaultContext = struct {
    tmp: testing.TmpDir = undefined,
    base: Io,
    pub fn setUp(self: *FaultContext, _: *shakedown.FaultIo) !void {
        self.tmp = testing.tmpDir(.{});
    }
    pub fn run(self: *FaultContext, io: Io) !void {
        const file = try self.tmp.dir.createFile(io, "faulted", .{ .read = true });
        defer file.close(io);
        try file.writePositionalAll(io, "fault payload", 0);
        var bytes: [13]u8 = undefined;
        const n = try file.readPositionalAll(io, &bytes, 0);
        if (n != bytes.len) return error.ShortRead;
        try testing.expectEqualSlices(u8, "fault payload", &bytes);
        try testing.expectEqual(@as(u64, 13), (try file.stat(io)).size);
    }
    pub fn check(self: *FaultContext, _: Io, result: anyerror!void, injected: ?shakedown.Injected) !void {
        if (injected == null) try result else if (result) |_| {} else |err| switch (err) {
            error.Canceled, error.InputOutput, error.NoSpaceLeft, error.AccessDenied, error.SystemResources => {},
            error.ShortRead => if (injected.?.fault != .short) return err,
            else => return err,
        }
        const runtime = Runtime.recognize(self.base).?;
        try testing.expectEqual(@as(u32, 0), runtime.core.processors[0].loop.in_flight);
        try testing.expectEqual(@as(u32, 0), runtime.stats().tasks);
    }
    pub fn tearDown(self: *FaultContext) void {
        self.tmp.cleanup();
    }
};
test "native: every native file fault short transfer and cancellation leaves ownership drained" {
    var r: Runtime = undefined;
    try native(&r, .auto);
    defer r.deinit();
    var context: FaultContext = .{ .base = r.io() };
    var report = try shakedown.everyFault(testing.allocator, r.io(), &context, .{ .errors = &.{ error.InputOutput, error.NoSpaceLeft, error.AccessDenied, error.SystemResources }, .max_steps = 64 });
    defer report.deinit();
    try testing.expect(report.runs > 10);
}

noinline fn touchWithoutPark() u8 {
    var data: [96 << 10]u8 = undefined;
    const bytes: *volatile [96 << 10]u8 = &data;
    for (0..data.len) |at| bytes[at] = 0x39;
    return bytes[7];
}
fn measured(io: Io) !void {
    try testing.expectEqual(@as(u8, 0x39), touchWithoutPark());
    try io.sleep(.fromMilliseconds(1), .awake);
}
test "native: diagnostic overall depth includes returned frames and survives task release" {
    var r: Runtime = undefined;
    r.init(testing.allocator, .{ .workers = 0, .max_tasks = 4, .stack_size = .fromRaw(256 << 10), .measure_stacks = true }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer r.deinit();
    var future = try r.io().concurrent(measured, .{r.io()});
    try future.await(r.io());
    const snapshot = r.stats();
    try testing.expect(snapshot.parked_high_water > 0);
    try testing.expect(snapshot.stack_high_water.? > 96 << 10);
    try testing.expect(snapshot.stack_high_water.? > snapshot.parked_high_water);
    try testing.expectEqual(@as(u32, 0), snapshot.tasks);
}

test "V3 owned Windows lane cancellation interrupts a synchronous pipe read" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    var child = try std.process.spawn(testing.io, .{ .argv = &.{ "cmd.exe", "/d", "/c", "ping -n 6 127.0.0.1 >nul" }, .stdout = .pipe });
    defer child.kill(testing.io);
    var r: Runtime = undefined;
    try native(&r, .iocp);
    defer r.deinit();
    var begun: Io.Event = .unset;
    var future = try r.io().concurrent(onPipe, .{ r.io(), r.core.lanes.executor(.wait), child.stdout.?, &begun });
    try begun.wait(r.io());
    try r.io().sleep(.fromMilliseconds(2), .awake);
    try testing.expectError(error.Canceled, future.cancel(r.io()));
    try testing.expectEqual(@as(u64, 0), r.stats().lanes[@backingInt(Runtime.Lane.wait)].@"inline");
}

fn canceledWait(io: Io, begun: *Io.Event, word: *u32) Io.Cancelable!void {
    begun.set(io);
    while (word.* == 0) try io.futexWait(u32, word, 0);
}
const NetObservation = struct { bytes: [256]u8 = @splat(0), canceled: ?anyerror = null, eof: usize = 1 };
fn networkSequence(io: Io, payload: []const u8) !NetObservation {
    var out: NetObservation = .{};
    var listener = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    const peer = try listener.accept(io);
    defer peer.close(io);
    var buffer: [256]u8 = undefined;
    var data: [1][]u8 = .{buffer[0..payload.len]};
    var storage: [1]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    // Threaded's Windows batch supports files, not network operations.
    // Compare shared stream semantics there with operate, and still assert
    // reactor's generated native batch timeout/retry below on every OS.
    const batches = builtin.target.os.tag != .windows or Runtime.recognize(io) != null;
    defer if (batches) batch.cancel(io);
    if (batches) {
        _ = batch.add(.{ .net_read = .{ .socket_handle = stream.socket.handle, .data = &data } });
        try testing.expectError(error.Timeout, batch.awaitConcurrent(io, ms(1)));
    }
    var sent: usize = 0;
    while (sent < payload.len) sent += try (try io.operate(.{ .net_write = .{ .socket_handle = peer.socket.handle, .data = &.{payload[sent..]} } })).net_write;
    const read = if (batches) result: {
        try batch.awaitConcurrent(io, ms(1000));
        break :result try batch.next().?.result.net_read;
    } else try (try io.operate(.{ .net_read = .{ .socket_handle = stream.socket.handle, .data = &data } })).net_read;
    var got = read.data_len;
    @memcpy(out.bytes[0..got], buffer[0..got]);
    while (got < payload.len) {
        var remaining: [1][]u8 = .{out.bytes[got..payload.len]};
        const n = (try (try io.operate(.{ .net_read = .{ .socket_handle = stream.socket.handle, .data = &remaining } })).net_read).data_len;
        if (n == 0) return error.EndOfStream;
        got += n;
    }
    try peer.shutdown(io, .send);
    data = .{&buffer};
    out.eof = (try (try io.operate(.{ .net_read = .{ .socket_handle = stream.socket.handle, .data = &data } })).net_read).data_len;
    var begun: Io.Event = .unset;
    var word: u32 = 0;
    var future = try io.concurrent(canceledWait, .{ io, &begun, &word });
    try begun.wait(io);
    future.cancel(io) catch |err| {
        out.canceled = err;
    };
    return out;
}
fn networkDifferential(backend: Loop.Backend, c: *shakedown.Case) !void {
    var r: Runtime = undefined;
    try native(&r, backend);
    defer r.deinit();
    var payload: [256]u8 = undefined;
    const count = 1 + @as(usize, @intCast(c.source.below(255)));
    for (payload[0..count]) |*byte| byte.* = @intCast(c.source.below(255));
    const expected = try networkSequence(testing.io, payload[0..count]);
    const actual = try networkSequence(r.io(), payload[0..count]);
    try testing.expectEqualSlices(u8, &expected.bytes, &actual.bytes);
    try testing.expectEqual(expected.canceled, actual.canceled);
    try testing.expectEqual(expected.eof, actual.eof);
    try testing.expectEqual(@as(u32, 0), r.stats().tasks);
    try testing.expectEqual(@as(u32, 0), r.core.processors[0].loop.in_flight);
}
test "native: generated streams EOF batch retry and futex cancellation match Threaded" {
    for (if (builtin.target.os.tag == .linux) @as([]const Loop.Backend, &.{ .io_uring, .epoll }) else @as([]const Loop.Backend, &.{.auto})) |backend| {
        var probe: Runtime = undefined;
        native(&probe, backend) catch |err| switch (err) {
            error.SkipZigTest => continue,
            else => return err,
        };
        probe.deinit();
        try shakedown.check(testing.allocator, backend, networkDifferential, .{ .cases = 32, .regressions = &.{ "0:7f", "ff:0:ff" } });
    }
}

test "native: canceled fixed-buffer pipe read drains before unregister and a full table rolls back" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    r.init(testing.allocator, .{ .workers = 0, .backend = .io_uring, .max_tasks = 8, .registered_pools = 1 }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer r.deinit();
    var pool = reactor.net.Receiver.Pool.init(testing.allocator, r.io(), .{ .buffers = 2, .buffer_len = .fromRaw(4096), .registered = true }) catch |err| switch (err) {
        error.Unsupported => return error.SkipZigTest,
        else => return err,
    };
    defer pool.deinit(testing.allocator, r.io());
    try testing.expectError(error.SystemResources, reactor.net.Receiver.Pool.init(testing.allocator, r.io(), .{ .buffers = 2, .buffer_len = .fromRaw(4096), .registered = true }));
    const pipe = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer for (pipe) |fd| {
        _ = linux.close(fd);
    };
    const ring = r.core.processors[0].loop.backend.io_uring;
    const index = pool.fixed.?.items[0].index;
    for (0..32) |_| {
        var data: [1][]u8 = .{pool.memory[0..4096]};
        var op: Loop.Op = .{ .backend = .{ .kind = .{ .io = .{ .file_read_streaming = .{ .file = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } }, .data = &data } } } } };
        const loop = &r.core.processors[0].loop;
        try loop.submit(&op);
        try testing.expectEqual(linux.IORING_OP.READ_FIXED, ring.ring.sq.sqes[(ring.ring.sq.sqe_tail -% 1) & ring.ring.sq.mask].opcode);
        try testing.expectEqual(@as(u32, 1), ring.buffers.slots[index].users);
        loop.cancel(&op);
        var out: [1]*Loop.Op = undefined;
        while (loop.reap(&out).len == 0) _ = try loop.run(.once);
        try testing.expectError(error.Canceled, op.backend.result.io);
        try testing.expectEqual(@as(u32, 0), ring.buffers.slots[index].users);
        @memset(pool.memory, 0xdd);
    }
}

fn stackAllocationFailures(gpa: std.mem.Allocator) !void {
    var stacks = try stacks_.init(gpa, .{ .count = 12, .size = .fromRaw(64 << 10), .classes = &.{ .{ .count = 3, .size = .fromRaw(128 << 10) }, .{ .count = 2, .size = .fromRaw(256 << 10) } } });
    defer stacks.deinit();
    const ordinary = stacks_.take(&stacks, .fromRaw(64 << 10), null).?;
    const explicit = stacks_.take(&stacks, .fromRaw(64 << 10), .fromRaw(200 << 10)).?;
    try testing.expectEqual(@as(usize, 256 << 10), explicit.size().raw());
    try testing.expectEqual(@as(u32, 2), stacks.inUse());
    stacks.give(explicit);
    stacks.give(ordinary);
}
test "native: stack class initialization rolls back every allocation failure" {
    var allocator = shakedown.alloc.NoResize.init(testing.allocator);
    try testing.checkAllAllocationFailures(allocator.allocator(), stackAllocationFailures, .{});
}

fn fixedRead(io: Io, file: Io.File, bytes: []u8) !usize {
    return file.readPositionalAll(io, bytes, 0);
}
test "native: fixed-buffer registrations survive worker adoption and owner teardown" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var runtime: Runtime = undefined;
    runtime.init(testing.allocator, .{ .workers = 2, .backend = .io_uring, .max_tasks = 8 }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer runtime.deinit();
    const io = runtime.io();
    var pool = reactor.net.Receiver.Pool.init(testing.allocator, io, .{ .buffers = 4, .buffer_len = .fromRaw(4096), .registered = true }) catch |err| switch (err) {
        error.Unsupported => return error.SkipZigTest,
        else => return err,
    };
    defer pool.deinit(testing.allocator, io);
    try testing.expectEqual(@as(usize, 3), pool.fixed.?.items.len);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "adopt", .{ .read = true });
    defer file.close(io);
    try file.writePositionalAll(io, "adopted buffers", 0);
    for (0..32) |_| {
        @memset(pool.memory, 0xdd);
        var future = try io.concurrent(fixedRead, .{ io, file, pool.memory[0..15] });
        try testing.expectEqual(@as(usize, 15), try future.await(io));
        try testing.expectEqualStrings("adopted buffers", pool.memory[0..15]);
    }
}

test "native: a kernel before the floor is refused by name, with a submission thread too, and gets epoll where none is named" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const Uring = @import("backend/Uring.zig");
    var loop: Loop = undefined;
    // Where the system refuses every ring there is no floor to hold.
    loop.init(testing.allocator, .{ .backend = .io_uring, .max_ops = 8 }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    loop.deinit();
    _ = Uring.before_floor_for_test.raise(.release);
    defer Uring.before_floor_for_test.clear(.release);
    try testing.expectError(error.BackendUnavailable, loop.init(testing.allocator, .{ .backend = .io_uring, .max_ops = 8 }));
    for ([_]Loop.Backend{ .io_uring, .auto }) |backend| {
        try testing.expectError(error.BackendUnavailable, loop.init(testing.allocator, .{ .backend = backend, .max_ops = 8, .sqpoll = .{ .idle = .literal("1ms") } }));
    }
    try loop.init(testing.allocator, .{ .max_ops = 8 });
    defer loop.deinit();
    try testing.expect(loop.backend == .epoll);
}

test "native: SQPOLL close captures published fixed-file references before unregister" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var kept = try Loop.Kept.init(testing.allocator);
    defer kept.deinit(testing.allocator);
    var loop: Loop = undefined;
    loop.init(testing.allocator, .{ .backend = .io_uring, .max_ops = 8, .sqpoll = .{ .idle = .literal("1ms") }, .kept = &kept }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer loop.deinit();
    if (!loop.backend.io_uring.features.fixed_files) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for (0..32) |_| {
        const file = try tmp.dir.createFile(testing.io, "published", .{ .read = true });
        kept.record(file.handle);
        try file.writePositionalAll(testing.io, "held", 0);
        var bytes: [4]u8 = undefined;
        // The operations before the one that earns the file its slot.
        for (1..@import("backend/uring/Files.zig").earned) |_| {
            var earlier: linux.io_uring_sqe = undefined;
            earlier.prep_read(file.handle, &bytes, 0);
            loop.backend.io_uring.files.use(&loop.backend.io_uring.ring, &earlier);
        }
        var op: Loop.Op = .{ .backend = .{ .kind = .{ .read_at = .{ .file = file.handle, .buffer = &bytes, .offset = 0 } } } };
        try loop.submit(&op);
        const ring = &loop.backend.io_uring.ring;
        try testing.expect(ring.sq.sqes[(ring.sq.sqe_tail -% 1) & ring.sq.mask].flags & linux.IOSQE_FIXED_FILE != 0);
        _ = ring.flush_sq();
        loop.backend.io_uring.files.remove(loop.backend.io_uring, file.handle);
        try testing.expectEqual(ring.sq.sqe_head, @atomicLoad(u32, ring.sq.head, .acquire));
        kept.forget(file.handle);
        file.close(testing.io);
        var out: [1]*Loop.Op = undefined;
        while (loop.reap(&out).len == 0) _ = try loop.run(.once);
        try testing.expectEqual(@as(usize, 4), try op.backend.result.read_at);
        try testing.expectEqualStrings("held", &bytes);
    }
}

test "native: SQPOLL close leaves what is queued after the published entries unpublished, and by its number" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var kept = try Loop.Kept.init(testing.allocator);
    defer kept.deinit(testing.allocator);
    var loop: Loop = undefined;
    loop.init(testing.allocator, .{ .backend = .io_uring, .max_ops = 8, .sqpoll = .{ .idle = .literal("1ms") }, .kept = &kept }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer loop.deinit();
    const engine = loop.backend.io_uring;
    if (!engine.features.fixed_files) return error.SkipZigTest;
    var done = std.atomic.Value(bool).init(false);
    const guard = try std.Thread.spawn(.{}, ringGuard, .{&done});
    defer {
        done.store(true, .release);
        guard.join();
    }
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(testing.io, "queued", .{ .read = true });
    defer file.close(testing.io);
    try file.writePositionalAll(testing.io, "held", 0);
    kept.record(file.handle);
    defer kept.forget(file.handle);
    var bytes: [2][4]u8 = undefined;
    for (1..@import("backend/uring/Files.zig").earned) |_| {
        var earlier: linux.io_uring_sqe = undefined;
        earlier.prep_read(file.handle, &bytes[0], 0);
        engine.files.use(&engine.ring, &earlier);
    }
    // The kernel's thread asleep, so that it takes nothing before it is woken.
    while (@atomicLoad(u32, engine.ring.sq.flags, .acquire) & linux.IORING_SQ_NEED_WAKEUP == 0) std.atomic.spinLoopHint();
    var reads: [2]Loop.Op = undefined;
    const ring = &engine.ring;
    for (&reads, &bytes) |*op, *buffer| {
        op.* = .{ .backend = .{ .kind = .{ .read_at = .{ .file = file.handle, .buffer = buffer, .offset = 0 } } } };
        try loop.submit(op);
        try testing.expect(ring.sq.sqes[(ring.sq.sqe_tail -% 1) & ring.sq.mask].flags & linux.IOSQE_FIXED_FILE != 0);
        // The first is published, the second only queued.
        if (op == &reads[0]) _ = ring.flush_sq();
    }
    engine.files.remove(engine, file.handle);
    try testing.expectEqual(ring.sq.sqe_tail -% 1, ring.sq.sqe_head);
    try testing.expectEqual(ring.sq.sqe_head, @atomicLoad(u32, ring.sq.head, .acquire));
    const queued = &ring.sq.sqes[ring.sq.sqe_head & ring.sq.mask];
    try testing.expectEqual(file.handle, queued.fd);
    try testing.expect(queued.flags & linux.IOSQE_FIXED_FILE == 0);
    var out: [2]*Loop.Op = undefined;
    var ended: usize = 0;
    while (ended < reads.len) {
        _ = try loop.run(.once);
        ended += loop.reap(&out).len;
    }
    for (&reads, &bytes) |*op, *buffer| {
        try testing.expectEqual(@as(usize, 4), try op.backend.result.read_at);
        try testing.expectEqualStrings("held", buffer);
    }
}

test "native: an operation a cancel interrupted in a kernel worker is canceled, and one nobody canceled is not" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const Op = @import("backend/op.zig").Op;
    const results = @import("backend/uring/results.zig");
    var buffer: [1]u8 = undefined;
    const interrupted: linux.io_uring_cqe = .{ .user_data = 0, .res = -@as(i32, @backingInt(linux.E.INTR)), .flags = 0 };
    var read: Op = .{ .kind = .{ .read_at = .{ .file = 0, .buffer = &buffer, .offset = 0 } }, .state = .{ .canceled = true } };
    try testing.expectError(error.Canceled, results.of(&read, interrupted).read_at);
    var write: Op = .{ .kind = .{ .write_at = .{ .file = 0, .bytes = &buffer, .offset = 0 } }, .state = .{ .canceled = true } };
    try testing.expectError(error.Canceled, results.of(&write, interrupted).write_at);
    var sync: Op = .{ .kind = .{ .sync = 0 }, .state = .{ .canceled = true } };
    try testing.expectError(error.Canceled, results.of(&sync, interrupted).sync);
    var raw: UringRequest = undefined;
    var pieces: Op = .{ .kind = .{ .raw = .{ .uring = &raw } }, .state = .{ .canceled = true } };
    try testing.expectError(error.Canceled, results.of(&pieces, interrupted).raw);
    const data = [_][]u8{&buffer};
    var streaming: Op = .{ .kind = .{ .io = .{ .file_read_streaming = .{ .file = .{ .handle = 0, .flags = .{ .nonblocking = false } }, .data = &data } } } };
    try testing.expectEqual(@as(usize, 0), try (try results.of(&streaming, interrupted).io).file_read_streaming);
    streaming.state.canceled = true;
    try testing.expectError(error.Canceled, results.of(&streaming, interrupted).io);
}

test "native: a wake taken by a submission short of room ends the next run and the host's wait" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var loop = pressureLoop() catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer loop.deinit();
    var done = std.atomic.Value(bool).init(false);
    const guard = try std.Thread.spawn(.{}, ringGuard, .{&done});
    defer {
        done.store(true, .release);
        guard.join();
    }
    // The first run has the ring listen for a wake.
    _ = try loop.run(.nowait);
    try testing.expectEqual(@as(?Io.Duration, null), loop.nextTimeout());
    loop.wake();
    // What a submission does that the ring has no room for.
    var cqes: [1]linux.io_uring_cqe = undefined;
    while (try loop.backend.io_uring.ring.copy_cqes(&cqes, 1) == 0) {}
    loop.pressure.complete(&loop.pressure, cqes[0]);
    try testing.expect(!loop.backend.io_uring.wake_pending.raised(.acquire));
    try testing.expectEqual(@as(?Io.Duration, .zero), loop.nextTimeout());
    try testing.expectEqual(@as(u32, 0), try loop.run(.once));
    try testing.expectEqual(@as(?Io.Duration, null), loop.nextTimeout());
}

noinline fn shallowAfterDeep(io: Io, duration: Io.Duration) !u8 {
    var address: usize = 0;
    try testing.expectEqual(@as(u8, 73), try deepLive(io, &address));
    var data: [8 << 10]u8 = undefined;
    const bytes: *volatile [8 << 10]u8 = &data;
    for (0..data.len) |at| bytes[at] = 0x52;
    try io.sleep(duration, .awake);
    for (0..data.len) |at| try testing.expectEqual(@as(u8, 0x52), bytes[at]);
    return bytes[31];
}
noinline fn deepLive(io: Io, address: *usize) !u8 {
    var data: [192 << 10]u8 = undefined;
    const bytes: *volatile [192 << 10]u8 = &data;
    for (0..data.len) |at| bytes[at] = 73;
    address.* = @intFromPtr(&data[16 << 10]); // safe: the frame remains live until this call returns
    try io.sleep(.fromMilliseconds(1), .awake);
    for (0..data.len) |at| try testing.expectEqual(@as(u8, 73), bytes[at]);
    return bytes[31];
}
test "native: idle trimming preserves live bytes and skips short shallow parks" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    for ([_]Io.Duration{ .fromMilliseconds(500), .fromMilliseconds(1500) }, 0..) |duration, at| {
        var driver: Driver = undefined;
        try driver.init(testing.allocator, 7, .{ .max_tasks = 8, .stack_size = .fromRaw(512 << 10), .offload = .none });
        defer driver.deinit();
        var task = try driver.io().concurrent(shallowAfterDeep, .{ driver.io(), duration });
        try testing.expectEqual(@as(u8, 0x52), try task.await(driver.io()));
        try testing.expectEqual(at != 0, driver.runtime.stats().stack_trims > 0);
    }
}

test "native: waking an idle trim candidate unlinks it before stack reuse" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    var driver: Driver = undefined;
    try driver.init(testing.allocator, 7, .{ .max_tasks = 1, .stack_size = .fromRaw(512 << 10), .offload = .none });
    defer driver.deinit();
    for (0..16) |_| {
        var task = try driver.io().concurrent(shallowAfterDeep, .{ driver.io(), Io.Duration.fromMilliseconds(1500) });
        driver.runtime.run(.nowait);
        driver.virtual.advance(.fromMilliseconds(2));
        driver.runtime.run(.nowait);
        try testing.expect(driver.runtime.core.processors[0].loop.in_flight >= 2);
        try testing.expectError(error.Canceled, task.cancel(driver.io()));
        // The one shared idle timer may survive its removed candidate.
        try testing.expectEqual(@as(u32, 1), driver.runtime.core.processors[0].loop.in_flight);
        driver.virtual.advance(.fromSeconds(2));
        driver.runtime.run(.nowait);
        try testing.expectEqual(@as(u32, 0), driver.runtime.core.processors[0].loop.in_flight);
        try testing.expectEqual(@as(u64, 0), driver.runtime.stats().stack_trims);
        try testing.expectEqual(@as(u32, 0), driver.runtime.stats().tasks);
    }
}

test "native: shared idle trim survives head middle and tail candidate cancellation" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    for ([_]usize{ 0, 1, 3 }) |canceled| {
        var driver: Driver = undefined;
        try driver.init(testing.allocator, 7, .{ .max_tasks = 4, .stack_size = .fromRaw(512 << 10), .offload = .none });
        defer driver.deinit();
        var tasks: [4]Io.Future(@typeInfo(@TypeOf(shallowAfterDeep)).@"fn".return_type.?) = undefined;
        for (&tasks) |*task| task.* = try driver.io().concurrent(shallowAfterDeep, .{ driver.io(), Io.Duration.fromMilliseconds(1500) });
        driver.runtime.run(.nowait);
        driver.virtual.advance(.fromMilliseconds(2));
        driver.runtime.run(.nowait);
        // Four live sleeps share exactly one idle timer.
        try testing.expectEqual(@as(u32, 5), driver.runtime.core.processors[0].loop.in_flight);
        try testing.expectError(error.Canceled, tasks[canceled].cancel(driver.io()));
        driver.virtual.advance(.fromSeconds(2));
        driver.runtime.run(.nowait);
        for (&tasks, 0..) |*task, at| if (at != canceled) {
            try testing.expectEqual(@as(u8, 0x52), try task.await(driver.io()));
        };
        try testing.expectEqual(@as(u64, 3), driver.runtime.stats().stack_trims);
        try testing.expectEqual(@as(u32, 0), driver.runtime.core.processors[0].loop.in_flight);
        try testing.expectEqual(@as(u32, 0), driver.runtime.stats().tasks);
    }
}

test "native: a runtime ended inside a worker's trim window stops that timer on the worker, the thread that owns its loop" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    // A trim timer outlives its candidate by up to a second. One armed on a
    // worker's loop at the end was canceled from the thread ending the
    // runtime, which does not own that loop. Rounds until a worker's is armed
    // at the end (the tasks go where the scheduler puts them).
    var armed_on_worker = false;
    for (0..16) |_| {
        var r: Runtime = undefined;
        r.init(testing.allocator, .{ .workers = 1, .max_tasks = 8, .stack_size = .fromRaw(512 << 10), .offload = .none }) catch |err| switch (err) {
            error.BackendUnavailable => return error.SkipZigTest,
            else => |e| return e,
        };
        defer r.deinit();
        var tasks: [4]Io.Future(@typeInfo(@TypeOf(shallowAfterDeep)).@"fn".return_type.?) = undefined;
        for (&tasks) |*task| task.* = try r.io().concurrent(shallowAfterDeep, .{ r.io(), Io.Duration.fromMilliseconds(5) });
        for (&tasks) |*task| try testing.expectEqual(@as(u8, 0x52), try task.await(r.io()));
        if (r.core.scheduler.trims.buckets[1].armed) {
            armed_on_worker = true;
            break;
        }
    }
    try testing.expect(armed_on_worker);
}

fn drainCanceledPayload(socket: Io.net.Socket) !void {
    var bytes: [4096]u8 = undefined;
    while (true) {
        var data: [1][]u8 = .{&bytes};
        const n = (try (try testing.io.operate(.{ .net_read = .{ .socket_handle = socket.handle, .data = &data } })).net_read).data_len;
        if (n == 0) return;
        for (bytes[0..n]) |byte| try testing.expectEqual(@as(u8, 0x61), byte);
    }
}
test "native: canceling native zero-copy sends drains ownership before poisoning payloads" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var loop: Loop = undefined;
    loop.init(testing.allocator, .{ .backend = .io_uring, .max_ops = 8, .zero_copy_min = .fromRaw(1) }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer loop.deinit();
    if (!loop.backend.io_uring.features.zero_copy) return error.SkipZigTest;
    for (0..32) |round| {
        var server = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(testing.io, .{});
        defer server.deinit(testing.io);
        const stream = try server.socket.address.connect(testing.io, .{ .mode = .stream });
        defer stream.close(testing.io);
        const peer = try server.accept(testing.io);
        defer peer.close(testing.io);
        var reader = try testing.io.concurrent(drainCanceledPayload, .{peer.socket});
        defer _ = reader.cancel(testing.io) catch {};
        var bytes: [64 << 10]u8 = @splat(0x61);
        var op: Loop.Op = .{ .backend = .{ .kind = .{ .io = .{ .net_write = .{ .socket_handle = stream.socket.handle, .data = &.{&bytes} } } } } };
        try loop.submit(&op);
        if (round % 2 == 0) _ = try loop.run(.nowait);
        loop.cancel(&op);
        var out: [1]*Loop.Op = undefined;
        while (loop.reap(&out).len == 0) _ = try loop.run(.once);
        if (op.backend.result.io) |result| {
            _ = try result.net_write;
        } else |err| try testing.expectEqual(error.Canceled, err);
        try testing.expect(op.backend.state.uring.ready());
        @memset(&bytes, 0xdd);
        try stream.shutdown(testing.io, .send);
        try reader.await(testing.io);
        try testing.expectEqual(@as(usize, 0), loop.backend.io_uring.active);
    }
}

fn loopAllocationFailures(gpa: std.mem.Allocator) !void {
    var loop: Loop = undefined;
    try loop.init(gpa, .{ .max_ops = 8 });
    defer loop.deinit();
    var op: Loop.Op = .{ .backend = .{ .kind = .{ .timer = .now(testing.io, .awake) } } };
    try loop.submit(&op);
    var out: [1]*Loop.Op = undefined;
    while (loop.reap(&out).len == 0) _ = try loop.run(.once);
    try testing.expectEqual(@as(u32, 0), loop.in_flight);
}
test "native: native engine initialization releases every failed allocation" {
    var probe: Loop = undefined;
    probe.init(testing.allocator, .{ .max_ops = 8 }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    probe.deinit();
    var allocator = shakedown.alloc.NoResize.init(testing.allocator);
    try testing.checkAllAllocationFailures(allocator.allocator(), loopAllocationFailures, .{});
}
