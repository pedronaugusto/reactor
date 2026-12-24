//! The monitor on the readiness backends: a worker stuck in a blocking
//! file call loses its processor to a spare thread, so the tasks it held
//! go on; a task that holds its processor without switching out is
//! recorded as a stall.
const builtin = @import("builtin");
const std = @import("std");
const current_thread = @import("testing/thread.zig");
const testing = std.testing;
const Io = std.Io;
const posix = std.posix;

const Runtime = @import("Runtime.zig");
const Loop = @import("Loop.zig");
const Scheduler = @import("Scheduler.zig");
const supported = @import("Scheduler.zig").supported;

const readiness: ?Loop.Backend = switch (builtin.target.os.tag) {
    .linux => .epoll,
    .macos, .ios, .tvos, .watchos, .visionos, .freebsd, .netbsd, .openbsd, .dragonfly => .kqueue,
    else => null,
};

const libc = struct {
    extern "c" fn mkfifo(path: [*:0]const u8, mode: posix.mode_t) c_int;
};

/// A named pipe at `path`: opening it for reading waits, in the kernel,
/// until someone opens it for writing.
fn makeFifo(path: [:0]const u8) !void {
    const rc = switch (builtin.target.os.tag) {
        .linux => std.os.linux.mknodat(std.os.linux.AT.FDCWD, path, std.os.linux.S.IFIFO | 0o600, 0),
        .windows => return error.SkipZigTest,
        else => libc.mkfifo(path, 0o600),
    };
    if (posix.errno(rc) != .SUCCESS) return error.NoFifo;
}

const Rendezvous = struct {
    path: [:0]const u8,
    /// The processor the blocked open began on.
    blocked_on: u16 = 0,
};

/// Opens the pipe for writing, which lets the reader's open return.
fn writeSide(io: Io, rendezvous: *Rendezvous) !void {
    const file = try Io.Dir.cwd().openFile(io, rendezvous.path, .{ .mode = .write_only });
    file.close(io);
}

/// On a worker: starts the writer, which waits in this processor's LIFO
/// slot (no other worker can steal it from there), then opens the pipe
/// for reading, which blocks the thread until the writer runs. Only a
/// handoff of this processor lets the writer run.
fn readSide(io: Io, rendezvous: *Rendezvous) !void {
    rendezvous.blocked_on = Scheduler.processor().?.index;
    var writer = try io.concurrent(writeSide, .{ io, rendezvous });
    // A reader's open that fails (a file system that refuses to open a
    // pipe) still takes the writer back: a task never awaited or canceled
    // keeps its stack past the runtime's stop.
    const file = Io.Dir.cwd().openFile(io, rendezvous.path, .{ .mode = .read_only }) catch |err| {
        writer.cancel(io) catch {};
        return err;
    };
    file.close(io);
    try writer.await(io);
}

/// A thread outside the runtime starts the reader, so a worker takes it:
/// the home thread meanwhile waits in no `Io` call, and runs nothing.
fn fromOutside(io: Io, rendezvous: *Rendezvous, out: *anyerror!void) void {
    var reader = io.concurrent(readSide, .{ io, rendezvous }) catch |err| {
        out.* = err;
        return;
    };
    out.* = reader.await(io);
}

test "a worker stuck in a blocking file call hands its processor to a spare, and the tasks queued there run" {
    const backend = readiness orelse return error.SkipZigTest;
    if (!supported) return error.SkipZigTest;
    var r: Runtime = undefined;
    r.init(testing.allocator, .{ .backend = backend, .workers = 2, .max_tasks = 64, .stack_size = .fromRaw(256 << 10) }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    defer r.deinit();
    const io = r.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buffer);
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.mem.printSentinel(&path_buffer, "{s}/pipe", .{dir_buffer[0..dir_len]}, 0);
    try makeFifo(path);
    for (0..3) |_| {
        var rendezvous: Rendezvous = .{ .path = path };
        var outcome: anyerror!void = error.NotRun;
        const thread = try std.Thread.spawn(.{}, fromOutside, .{ io, &rendezvous, &outcome });
        thread.join();
        try outcome;
        try testing.expect(rendezvous.blocked_on != 0);
    }
    try testing.expect(r.stats().handoffs >= 3);
}

fn fifoRuntime(r: *Runtime, workers: u16) !void {
    const backend = readiness orelse return error.SkipZigTest;
    if (!supported) return error.SkipZigTest;
    r.init(testing.allocator, .{ .backend = backend, .workers = workers, .max_tasks = 64, .stack_size = .fromRaw(256 << 10) }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
}

test "the root stuck in a blocking file call lends the home processor to a spare, and has it back; a task's call on the home thread goes to a lane" {
    var r: Runtime = undefined;
    try fifoRuntime(&r, 1);
    defer r.deinit();
    const io = r.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buffer);
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.mem.printSentinel(&path_buffer, "{s}/pipe", .{dir_buffer[0..dir_len]}, 0);
    try makeFifo(path);
    const home = current_thread.now();
    const rounds = 3;
    for (0..rounds) |_| {
        // The root's own reader: the writer waits in the home processor's
        // LIFO slot, which only a handoff lets run.
        var rendezvous: Rendezvous = .{ .path = path };
        try readSide(io, &rendezvous);
        try testing.expectEqual(@as(u16, 0), rendezvous.blocked_on);
        try testing.expectEqual(home, current_thread.now());
        // A task on the home processor: its call goes to a lane, where the
        // task waits, and the home thread goes back to the root beneath it,
        // which only it can resume (a call that blocked the thread would
        // hold the root until it returned).
        var task = try io.concurrent(readSide, .{ io, &rendezvous });
        try task.await(io);
        try testing.expectEqual(home, current_thread.now());
    }
    const stats = r.stats();
    // At least one handoff for each of the root's three opens, its writer
    // run only by one. No exact count: any lending that outlasts
    // `handoff_after` while the processor has work is handed on, and on a
    // slow machine some do (the root's code between two calls, or the
    // writer's open on the spare while the root asks for the home processor
    // back), so the count says how slow the machine was.
    try testing.expect(stats.handoffs >= 3);
    // And at most one for each time a task lent a processor: the monitor
    // hands a lending on once, the spare then the processor's owner. A task
    // lends at its start, inside a blocking call, and after each runtime call
    // returns to its code (`Scheduler.callOut`, `enterBlocking`, the slots'
    // `toUser`): one start and two for each call at most. Before the loop the
    // root lends once at `init` and calls `realPath`; each round has three
    // tasks started (two writers, the task) and fourteen calls: the root's
    // own reader four (`concurrent`, open, close, `await`) and its writer's
    // two, the root's `concurrent` and `await` of the task, the task's four
    // and its writer's two. A monitor that hands one lending on again and
    // again fails this.
    const lendings = 1 + 2 * 1 + rounds * (3 + 2 * 14);
    try testing.expect(stats.handoffs <= lendings);
    // The task's open went to the general lane, which grows to two threads
    // for each call it runs and three more before the first starts
    // (`Lanes`), and never shrinks. Had the call lent the home processor
    // instead, no call of this test would reach a lane: none starts a thread.
    // Not an exact count either: the writer's open joins it on the lane only
    // when the writer runs on the home thread, which a handoff can move.
    try testing.expect(stats.lanes[@backingInt(Runtime.Lane.general)].threads >= 5);
    // And at most what two calls at once grow it to: only the task and its
    // writer, each one call at a time, reach the lane together.
    try testing.expect(stats.lanes[@backingInt(Runtime.Lane.general)].threads <= 7);
}

/// A task that computes without calling into the runtime until a task it
/// started has run. The started task waits behind it on its processor (the
/// LIFO slot, which no other processor takes from; under `per_core`, any
/// queue): only a handoff of the processor lets it run.
const Computing = struct {
    done: std.atomic.Value(bool) = .init(false),
    /// The processor the computing task began and ended on.
    began_on: u16 = 0,
    ended_on: u16 = 0,

    fn mark(c: *Computing) void {
        c.done.store(true, .release);
    }

    fn run(c: *Computing, io: Io) !void {
        c.began_on = Scheduler.processor().?.index;
        var marker = try io.concurrent(mark, .{c});
        while (!c.done.load(.acquire)) std.atomic.spinLoopHint();
        // Back in the runtime: on a processor again.
        marker.await(io);
        c.ended_on = Scheduler.processor().?.index;
    }

    fn outside(c: *Computing, io: Io, out: *anyerror!void) void {
        var task = io.concurrent(run, .{ c, io }) catch |err| {
            out.* = err;
            return;
        };
        out.* = task.await(io);
    }
};

fn computingRuntime(r: *Runtime, scheduling: Scheduler.Scheduling) !void {
    const backend = readiness orelse return error.SkipZigTest;
    if (!supported) return error.SkipZigTest;
    r.init(testing.allocator, .{ .backend = backend, .workers = 2, .max_tasks = 64, .stack_size = .fromRaw(256 << 10), .scheduling = scheduling }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
}

test "a task computing past handoff_after loses its processor to a spare, and the task queued behind it runs" {
    var r: Runtime = undefined;
    try computingRuntime(&r, .stealing);
    defer r.deinit();
    for (0..3) |_| {
        var c: Computing = .{};
        var outcome: anyerror!void = error.NotRun;
        // From a thread outside the runtime, so a worker runs it.
        const thread = try std.Thread.spawn(.{}, Computing.outside, .{ &c, r.io(), &outcome });
        thread.join();
        try outcome;
    }
    try testing.expect(r.stats().handoffs >= 3);
}

test "under per_core a computing task's queue goes on on a spare, and the task comes back to its processor" {
    var r: Runtime = undefined;
    try computingRuntime(&r, .per_core);
    defer r.deinit();
    for (0..3) |_| {
        var c: Computing = .{};
        var outcome: anyerror!void = error.NotRun;
        const thread = try std.Thread.spawn(.{}, Computing.outside, .{ &c, r.io(), &outcome });
        thread.join();
        try outcome;
        try testing.expectEqual(c.began_on, c.ended_on);
    }
    try testing.expect(r.stats().handoffs >= 3);
}

test "the root computing in its host lends the home processor, and the task it started runs meanwhile" {
    var r: Runtime = undefined;
    try computingRuntime(&r, .stealing);
    defer r.deinit();
    const io = r.io();
    const home = current_thread.now();
    for (0..3) |_| {
        var c: Computing = .{};
        // The root's own: the marker waits in the home processor's LIFO
        // slot while the host computes.
        try c.run(io);
        try testing.expectEqual(@as(u16, 0), c.began_on);
        try testing.expectEqual(@as(u16, 0), c.ended_on);
        try testing.expectEqual(home, current_thread.now());
    }
    try testing.expect(r.stats().handoffs >= 3);
}

test "computing tasks on every processor at once, round after round: each processor keeps one owner as it moves" {
    var r: Runtime = undefined;
    try computingRuntime(&r, .stealing);
    defer r.deinit();
    for (0..20) |_| {
        var cs: [4]Computing = @splat(.{});
        var outcomes: [4]anyerror!void = @splat(error.NotRun);
        var threads: [4]std.Thread = undefined;
        for (&threads, &cs, &outcomes) |*t, *c, *o| t.* = try std.Thread.spawn(.{}, Computing.outside, .{ c, r.io(), o });
        for (threads) |t| t.join();
        for (outcomes) |o| try o;
    }
    try testing.expect(r.stats().handoffs >= 20);
}

/// Two reads in one batch: the first completes and is taken, and the second
/// while the task runs its own code, on the spare its processor went to.
const TwoReads = struct {
    fn outside(io: Io, out: *anyerror!void) void {
        var task = io.concurrent(run, .{io}) catch |err| {
            out.* = err;
            return;
        };
        out.* = task.await(io);
    }

    fn run(io: Io) !void {
        var pipes: [2][2]posix.fd_t = undefined;
        for (&pipes, 0..) |*pipe, i| {
            errdefer for (pipes[0..i]) |made| close(io, made);
            pipe.* = try Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
        }
        defer for (pipes) |pipe| close(io, pipe);
        var bytes: [2][1]u8 = undefined;
        var data: [2][1][]u8 = .{ .{&bytes[0]}, .{&bytes[1]} };
        var storage: [2]Io.Operation.Storage = undefined;
        var batch: Io.Batch = .init(&storage);
        defer batch.cancel(io);
        for (pipes, &data, 0..) |pipe, *d, i| batch.addAt(@intCast(i), .{ .file_read_streaming = .{ .file = end(pipe[0]), .data = d } });
        try send(pipes[0][1], 'a');
        try batch.awaitAsync(io);
        try expectNext(&batch, 0);
        // The task's own code from here: no call into the runtime until the
        // spare has taken the second byte and had time to say so.
        try send(pipes[1][1], 'b');
        const clock_io = Io.Threaded.global_single_threaded.io();
        const start = Io.Clock.awake.now(clock_io);
        while (try holds(pipes[1][0])) {
            if (start.durationTo(Io.Clock.awake.now(clock_io)).nanoseconds > 10 * std.time.ns_per_s) return error.NeverHandedOff;
            std.atomic.spinLoopHint();
        }
        const taken = Io.Clock.awake.now(clock_io);
        while (taken.durationTo(Io.Clock.awake.now(clock_io)).nanoseconds < std.time.ns_per_ms) {
            // The lists are the task's: nothing is added to them under it.
            try testing.expect(batch.next() == null);
            std.atomic.spinLoopHint();
        }
        try batch.awaitAsync(io);
        try expectNext(&batch, 1);
        try testing.expect(batch.next() == null);
        try testing.expectEqualStrings("ab", &.{ bytes[0][0], bytes[1][0] });
    }

    fn end(fd: posix.fd_t) Io.File {
        return .{ .handle = fd, .flags = .{ .nonblocking = false } };
    }

    fn close(io: Io, pipe: [2]posix.fd_t) void {
        for (pipe) |fd| end(fd).close(io);
    }

    fn send(fd: posix.fd_t, byte: u8) !void {
        const bytes: [1]u8 = .{byte};
        if (posix.system.write(fd, &bytes, 1) != 1) return error.NotWritten;
    }

    fn holds(fd: posix.fd_t) !bool {
        var set: [1]posix.pollfd = .{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        return try posix.poll(&set, 0) != 0;
    }

    fn expectNext(batch: *Io.Batch, index: u32) !void {
        const done = batch.next() orelse return error.NothingCompleted;
        try testing.expectEqual(index, done.index);
        try testing.expectEqual(@as(usize, 1), try done.result.file_read_streaming);
    }
};

test "a batch's read that ends while its task computes on a processor handed on is in the batch at the task's next await, and not before" {
    if (readiness == null) return error.SkipZigTest;
    var r: Runtime = undefined;
    try computingRuntime(&r, .stealing);
    defer r.deinit();
    for (0..20) |_| {
        var outcome: anyerror!void = error.NotRun;
        // From a thread outside the runtime, so a worker runs it.
        const thread = try std.Thread.spawn(.{}, TwoReads.outside, .{ r.io(), &outcome });
        thread.join();
        try outcome;
    }
    try testing.expect(r.stats().handoffs >= 20);
}

/// Computes until the monitor has found the home processor, which the calling
/// root lends, with nothing to hand on, and backed off from it.
fn computeUntilBackedOff(r: *Runtime) !void {
    const clock_io = Io.Threaded.global_single_threaded.io();
    const start = Io.Clock.awake.now(clock_io);
    while (!r.core.processors[0].remote.unhanded.raised(.acquire)) {
        if (start.durationTo(Io.Clock.awake.now(clock_io)).nanoseconds > 10 * std.time.ns_per_s) return error.MonitorNeverBackedOff;
        std.atomic.spinLoopHint();
    }
}

/// Whether the monitor was told of the home processor since its word was
/// `before`: woken, or, awake already for a look of its own, left with the
/// flag taken.
fn monitorTold(r: *Runtime, before: anytype) bool {
    return !r.core.scheduler.monitor.?.word.load(.acquire).eql(before) or !r.core.processors[0].remote.unhanded.raised(.acquire);
}

test "work the owner leaves in its processor as it computes on wakes a monitor that had backed off" {
    var r: Runtime = undefined;
    try computingRuntime(&r, .stealing);
    defer r.deinit();
    const io = r.io();
    for (0..3) |_| {
        try computeUntilBackedOff(&r);
        // In the home processor's LIFO slot, which no other processor takes
        // from. The call's way out tells the monitor, which left to itself
        // looks again up to 10 ms on.
        var c: Computing = .{};
        const before = r.core.scheduler.monitor.?.word.load(.acquire);
        var marker = try io.concurrent(Computing.mark, .{&c});
        const told = monitorTold(&r, before);
        while (!c.done.load(.acquire)) std.atomic.spinLoopHint();
        marker.await(io);
        try testing.expect(told);
    }
    try testing.expect(r.stats().handoffs >= 3);
}

/// Work another thread hands the home processor while its root computes.
const Handed = struct {
    errand: Scheduler.Errand = .{ .run = serve },
    runtime: *Runtime,
    told: bool = false,
    served: std.atomic.Value(bool) = .init(false),

    fn serve(errand: *Scheduler.Errand, _: *Scheduler.Processor) void {
        const h: *Handed = @alignCast(@fieldParentPtr("errand", errand)); // safe: the field belongs to this record
        h.served.store(true, .release);
    }

    fn give(h: *Handed) void {
        const before = h.runtime.core.scheduler.monitor.?.word.load(.acquire);
        h.runtime.core.processors[0].send(&h.errand);
        h.told = monitorTold(h.runtime, before);
    }
};

test "work another thread hands a lent processor wakes a monitor that had backed off" {
    var r: Runtime = undefined;
    try computingRuntime(&r, .stealing);
    defer r.deinit();
    for (0..3) |_| {
        try computeUntilBackedOff(&r);
        var handed: Handed = .{ .runtime = &r };
        const thread = try std.Thread.spawn(.{}, Handed.give, .{&handed});
        thread.join();
        // Only the processor's owner serves it: a spare, as the root computes.
        while (!handed.served.load(.acquire)) std.atomic.spinLoopHint();
        try testing.expect(handed.told);
        // The root's again, for the next round.
        try r.io().sleep(.fromMicroseconds(1), .awake);
    }
    try testing.expect(r.stats().handoffs >= 3);
}

fn spinUntilStall(r: *Runtime) !void {
    const clock_io = Io.Threaded.global_single_threaded.io();
    const start = Io.Clock.awake.now(clock_io);
    while (r.stats().stalls == 0) {
        if (start.durationTo(Io.Clock.awake.now(clock_io)).nanoseconds > 2 * std.time.ns_per_s) return error.StallNotRecorded;
        std.atomic.spinLoopHint();
    }
}

test "a task that holds its processor past report_after without switching out is recorded as a stall" {
    const backend = readiness orelse return error.SkipZigTest;
    if (!supported) return error.SkipZigTest;
    var r: Runtime = undefined;
    // Its processor is handed on only long after the report.
    r.init(testing.allocator, .{ .backend = backend, .workers = 1, .max_tasks = 64, .stack_size = .fromRaw(256 << 10), .report_after = .fromMilliseconds(5), .handoff_after = .fromSeconds(60) }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    defer r.deinit();
    const io = r.io();
    var task = try io.concurrent(spinUntilStall, .{&r});
    try task.await(io);
    try testing.expect(r.stats().stalls >= 1);
}

const windows = std.os.windows;
const Pipe = struct {
    extern "kernel32" fn CreateNamedPipeW([*:0]const u16, u32, u32, u32, u32, u32, u32, ?*windows.SECURITY_ATTRIBUTES) callconv(.winapi) windows.HANDLE;
    extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*windows.SECURITY_ATTRIBUTES, u32, u32, ?windows.HANDLE) callconv(.winapi) windows.HANDLE;

    fn send(handle: windows.HANDLE) !void {
        var status: windows.IO_STATUS_BLOCK = undefined;
        const byte = [_]u8{'x'};
        try testing.expectEqual(windows.NTSTATUS.SUCCESS, windows.ntdll.NtWriteFile(handle, null, null, null, &status, &byte, 1, null, null));
    }

    fn read(io: Io, file: Io.File, writer: windows.HANDLE) !void {
        var sending = try io.concurrent(send, .{writer});
        defer sending.cancel(io) catch {};
        var byte: [1]u8 = undefined;
        try testing.expectEqual(@as(usize, 1), try file.readStreaming(io, &.{&byte}));
        try testing.expectEqual(@as(u8, 'x'), byte[0]);
        try sending.await(io);
    }

    fn outside(io: Io, file: Io.File, writer: windows.HANDLE, result: *anyerror!void) void {
        var reading = io.concurrent(read, .{ io, file, writer }) catch |err| {
            result.* = err;
            return;
        };
        result.* = reading.await(io);
    }
};

test "a synchronous Windows pipe read hands its IOCP processor to a spare" {
    if (builtin.target.os.tag != .windows or !supported) return error.SkipZigTest;
    var r: Runtime = undefined;
    try r.init(testing.allocator, .{ .workers = 1, .max_tasks = 64, .stack_size = .fromRaw(256 << 10) });
    defer r.deinit();
    const io = r.io();
    const name = std.unicode.utf8ToUtf16LeStringLiteral("\\\\.\\pipe\\reactor-handoff");
    const server = Pipe.CreateNamedPipeW(name, 1, 0, 1, 64, 64, 0, null);
    try testing.expect(server != windows.INVALID_HANDLE_VALUE);
    const file: Io.File = .{ .handle = server, .flags = .{ .nonblocking = false } };
    defer file.close(io);
    const client = Pipe.CreateFileW(name, 0x40000000, 0, null, 3, 0, null);
    try testing.expect(client != windows.INVALID_HANDLE_VALUE);
    defer windows.CloseHandle(client);
    var outcome: anyerror!void = error.NotRun;
    const thread = try std.Thread.spawn(.{}, Pipe.outside, .{ io, file, client, &outcome });
    thread.join();
    try outcome;
    try testing.expect(r.stats().handoffs > 0);
}
