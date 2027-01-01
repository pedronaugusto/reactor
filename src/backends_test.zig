//! The runtime and the loop on each kernel backend this system has: epoll
//! (forced, on Linux) and kqueue (macOS, the BSDs), and io_uring for the
//! checks its own file does not make. shakedown's conformance suite,
//! sockets, pipes, files, timers on each clock, cancels, timeouts and
//! closes, against the real kernel.
const builtin = @import("builtin");
const std = @import("std");
const current_thread = @import("testing/thread.zig");
const testing = std.testing;
const Io = std.Io;
const net = Io.net;
const posix = std.posix;
const shakedown = @import("shakedown");

const Runtime = @import("Runtime.zig");
const Loop = @import("Loop.zig");
const timer_testing = @import("testing/timer.zig");
const supported = @import("Scheduler.zig").supported;
const reactor = @import("reactor.zig");
const wait_ext = @import("ext/wait.zig");
const kqueue_poller = @import("backend/readiness/Kqueue.zig");
const epoll_poller = @import("backend/readiness/Epoll.zig");
const calls = @import("backend/readiness/calls.zig");

/// The readiness backends this system has.
const readiness: []const Loop.Backend = switch (builtin.target.os.tag) {
    .linux => &.{.epoll},
    .macos, .ios, .tvos, .watchos, .visionos, .freebsd, .netbsd, .openbsd, .dragonfly => &.{.kqueue},
    else => &.{},
};

/// Every backend this system has: Windows' IOCP over AFD among them, so
/// each backend test runs there too.
const all: []const Loop.Backend = switch (builtin.target.os.tag) {
    .linux => &.{ .io_uring, .epoll },
    .windows => &.{.iocp},
    else => readiness,
};

fn runtime(r: *Runtime, backend: Loop.Backend, workers: u16) !void {
    if (!supported) return error.SkipZigTest;
    r.init(testing.allocator, .{ .backend = backend, .workers = workers, .max_tasks = 512, .stack_size = .fromRaw(256 << 10) }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
}

fn conformance(backend: Loop.Backend, workers: u16) !void {
    var r: Runtime = undefined;
    try runtime(&r, backend, workers);
    defer r.deinit();
    var failure: shakedown.conformance.Failure = undefined;
    shakedown.conformance.run(testing.allocator, r.io(), .{ .failure = &failure }) catch {
        std.debug.print("{t}, {d} workers: {s}: {t}\n", .{ backend, workers, failure.check, failure.err });
        return error.Nonconforming;
    };
}

test "shakedown's conformance suite passes on each readiness backend, with workers and with none" {
    for (readiness) |backend| {
        try conformance(backend, 3);
        try conformance(backend, 0);
    }
}

fn echoOnce(io: Io, server: *net.Server) !void {
    var stream = try server.accept(io);
    defer stream.close(io);
    var buffer: [64]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    var out: [64]u8 = undefined;
    var writer = stream.writer(io, &out);
    const line = try reader.interface.takeDelimiterInclusive('\n');
    try writer.interface.writeAll(line);
    try writer.interface.flush();
}

fn echo(backend: Loop.Backend, workers: u16) !void {
    var r: Runtime = undefined;
    try runtime(&r, backend, workers);
    defer r.deinit();
    const io = r.io();
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var task = try io.concurrent(echoOnce, .{ io, &server });
    var stream = try server.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var out: [64]u8 = undefined;
    var writer = stream.writer(io, &out);
    try writer.interface.writeAll("hello, poller\n");
    try writer.interface.flush();
    var buffer: [64]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    try testing.expectEqualStrings("hello, poller\n", try reader.interface.takeDelimiterInclusive('\n'));
    try task.await(io);
}

test "a loopback echo on each readiness backend: listen, accept, connect, read and write" {
    for (readiness) |backend| {
        try echo(backend, 2);
        try echo(backend, 0);
    }
}

/// A connected loopback TCP pair.
fn tcpPair(io: Io) ![2]net.Stream {
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var connecting = try io.concurrent(net.IpAddress.connect, .{ &server.socket.address, io, .{ .mode = .stream } });
    const accepted = try server.accept(io);
    const connected = try connecting.await(io);
    return .{ accepted, connected };
}

test "a connected TCP socket is told from a connected Unix one" {
    if (comptime readiness.len == 0) return error.SkipZigTest; // the readiness backends alone ask it
    const io = testing.io;
    const tcp = try tcpPair(io);
    defer closePair(io, tcp);
    var ends: [2]posix.fd_t = undefined;
    try testing.expectEqual(posix.E.SUCCESS, posix.errno(posix.system.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &ends)));
    defer for (ends) |fd| {
        _ = posix.system.close(fd);
    };
    try testing.expect(calls.isTcp(tcp[0].socket.handle));
    try testing.expect(!calls.isTcp(ends[0]));
}

fn readOne(io: Io, socket: net.Socket.Handle, buffer: []u8) (Io.Cancelable || Io.Operation.NetRead.Error)!usize {
    var data: [1][]u8 = .{buffer};
    const result = try io.operate(.{ .net_read = .{ .socket_handle = socket, .data = &data } });
    const got = try result.net_read;
    return got.data_len;
}

test "a cancel ends a read waiting for readiness" {
    for (readiness) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 1);
        defer r.deinit();
        const io = r.io();
        const pair = try tcpPair(io);
        defer for (pair) |s| s.close(io);
        var buffer: [16]u8 = undefined;
        var reading = try io.concurrent(readOne, .{ io, pair[0].socket.handle, &buffer });
        try io.sleep(.fromMilliseconds(5), .awake);
        try testing.expectError(error.Canceled, reading.cancel(io));
    }
}

test "after operateTimeout returns Timeout on a readiness backend, nothing writes into the buffer" {
    for (readiness) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 0);
        defer r.deinit();
        const io = r.io();
        const pair = try tcpPair(io);
        defer for (pair) |s| s.close(io);
        var buffer: [16]u8 = @splat(0xaa);
        var data: [1][]u8 = .{&buffer};
        const result = io.operateTimeout(.{ .net_read = .{ .socket_handle = pair[0].socket.handle, .data = &data } }, .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } });
        try testing.expectError(error.Timeout, result);
        @memset(&buffer, 0xdd);
        var send: [1][]const u8 = .{"late"};
        _ = try (try io.operate(.{ .net_write = .{ .socket_handle = pair[1].socket.handle, .data = &send } })).net_write;
        try io.sleep(.fromMilliseconds(5), .awake);
        for (buffer) |b| try testing.expectEqual(@as(u8, 0xdd), b);
        // The read the timeout took back is made again, and gets the bytes.
        try testing.expectEqual(@as(usize, 4), try readOne(io, pair[0].socket.handle, &buffer));
        try testing.expectEqualStrings("late", buffer[0..4]);
    }
}

test "a positional write, a sync and a positional read of a file on each readiness backend" {
    for (readiness) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 1);
        defer r.deinit();
        const io = r.io();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const file = try tmp.dir.createFile(io, "poller.bin", .{ .read = true });
        defer file.close(io);
        try file.writePositionalAll(io, "readiness bytes", 3);
        try file.sync(io);
        var buffer: [15]u8 = undefined;
        try testing.expectEqual(@as(usize, 15), try file.readPositionalAll(io, &buffer, 3));
        try testing.expectEqualStrings("readiness bytes", &buffer);
    }
}

fn raiseFlag(flag: *std.atomic.Value(bool)) void {
    flag.store(true, .release);
}

/// Reads a file's first byte until the task it started has run; false when
/// that one never did.
fn readUntilOther(io: Io, file: Io.File) !bool {
    var ran: std.atomic.Value(bool) = .init(false);
    var other = try io.concurrent(raiseFlag, .{&ran});
    defer other.await(io);
    var byte: [1]u8 = undefined;
    for (0..2000) |_| {
        if (ran.load(.acquire)) return true;
        _ = try file.readPositional(io, &.{&byte}, 0);
    }
    return false;
}

test "a task that reads a cached file lets another task run, and ends at its cancel, on each backend" {
    for (all) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 0);
        defer r.deinit();
        const io = r.io();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const file = try tmp.dir.createFile(io, "cached.bin", .{ .read = true });
        defer file.close(io);
        try file.writePositionalAll(io, "cached", 0);
        var reading = try io.concurrent(readUntilOther, .{ io, file });
        try testing.expect(try reading.await(io));
        // Canceled before it runs: its first read ends it.
        var canceled = try io.concurrent(readUntilOther, .{ io, file });
        try testing.expectError(error.Canceled, canceled.cancel(io));
    }
}

/// Two readers started one after the other by a thread outside the runtime:
/// under `per_core` the first goes to the home processor and the second to
/// its one worker.
const OutsideReads = struct {
    answers: [2]anyerror!bool = @splat(false),
    done: std.atomic.Value(bool) = .init(false),

    fn run(o: *OutsideReads, io: Io, file: Io.File) void {
        for (&o.answers) |*answer| answer.* = one(io, file);
        o.done.store(true, .release);
    }

    fn one(io: Io, file: Io.File) anyerror!bool {
        var reading = try io.concurrent(readUntilOther, .{ io, file });
        return reading.await(io);
    }
};

test "a task that reads a cached file on a worker lets another task of its processor run, on each readiness backend" {
    if (!supported) return error.SkipZigTest;
    for (readiness) |backend| {
        var r: Runtime = undefined;
        // Shared nothing: no other processor takes the task that waits its
        // turn behind the reader.
        try r.init(testing.allocator, .{ .backend = backend, .workers = 1, .scheduling = .per_core, .max_tasks = 64, .stack_size = .fromRaw(256 << 10) });
        defer r.deinit();
        const io = r.io();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const file = try tmp.dir.createFile(io, "cached.bin", .{ .read = true });
        defer file.close(io);
        try file.writePositionalAll(io, "cached", 0);
        var reads: OutsideReads = .{};
        const thread = try std.Thread.spawn(.{}, OutsideReads.run, .{ &reads, io, file });
        defer thread.join();
        // The root waits in its `Io`, so the home processor runs its reader.
        while (!reads.done.load(.acquire)) try io.sleep(.fromMilliseconds(1), .awake);
        for (reads.answers) |answer| try testing.expect(try answer);
        // Its reads never waited: what let the other task run was the budget.
        try testing.expect(r.stats().forced_yields > 0);
    }
}

fn readUntilClosed(io: Io, socket: net.Socket.Handle, out: *(Io.Operation.NetRead.Error!usize)) Io.Cancelable!void {
    var buffer: [16]u8 = undefined;
    var data: [1][]u8 = .{&buffer};
    const result = try io.operate(.{ .net_read = .{ .socket_handle = socket, .data = &data } });
    out.* = if (result.net_read) |got| got.data_len else |err| err;
}

test "closing a socket another task is reading ends that read, on whichever processor's poller it waits" {
    for (readiness) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 3);
        defer r.deinit();
        const io = r.io();
        for (0..20) |_| {
            const pair = try tcpPair(io);
            defer pair[1].close(io);
            var outcome: Io.Operation.NetRead.Error!usize = 1234;
            var reader = try io.concurrent(readUntilClosed, .{ io, pair[0].socket.handle, &outcome });
            try io.sleep(.fromMilliseconds(2), .awake);
            pair[0].close(io);
            try reader.await(io);
            try testing.expectError(error.SocketUnconnected, outcome);
        }
    }
}

test "a descriptor number closed and opened again is waited on afresh, on every processor" {
    for (readiness) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 3);
        defer r.deinit();
        const io = r.io();
        // Each pair registers its sockets on whichever pollers its reads
        // wait on; the numbers come back for the next pair.
        for (0..50) |i| {
            const pair = try tcpPair(io);
            defer for (pair) |s| s.close(io);
            var buffer: [8]u8 = undefined;
            var reading = try io.concurrent(readOne, .{ io, pair[0].socket.handle, &buffer });
            if (i % 2 == 0) try io.sleep(.fromMicroseconds(200), .awake);
            var send: [1][]const u8 = .{"ping"};
            _ = try (try io.operate(.{ .net_write = .{ .socket_handle = pair[1].socket.handle, .data = &send } })).net_write;
            try testing.expectEqual(@as(usize, 4), try reading.await(io));
        }
    }
}

/// A byte on `fd` a moment from now, so a wait on the other end parks first.
fn writeSoon(io: Io, fd: posix.fd_t) !void {
    try io.sleep(.fromMilliseconds(5), .awake);
    if (posix.system.write(fd, "x", 1) != 1) return error.NotWritten;
}

/// A new pipe, its ends at `numbers` whatever the system handed out.
fn pipeAt(numbers: [2]posix.fd_t) ![2]posix.fd_t {
    return moved(try Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true }), numbers);
}

/// A new pair of connected Unix sockets, its ends at `numbers` whatever the
/// system handed out.
fn socketsAt(numbers: [2]posix.fd_t) ![2]posix.fd_t {
    return moved(try socketPair(), numbers);
}

fn socketPair() ![2]posix.fd_t {
    var made: [2]posix.fd_t = undefined;
    try testing.expectEqual(posix.E.SUCCESS, posix.errno(posix.system.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &made)));
    return made;
}

fn moved(made: [2]posix.fd_t, numbers: [2]posix.fd_t) ![2]posix.fd_t {
    for (made, numbers) |fd, number| if (fd != number) {
        if (posix.errno(posix.system.dup2(fd, number)) != .SUCCESS) return error.NotMoved;
        _ = posix.system.close(fd);
    };
    return numbers;
}

/// Reads the byte written to `ends` once the read waits for it.
fn readSoon(io: Io, ends: [2]posix.fd_t) !void {
    var writing = try io.concurrent(writeSoon, .{ io, ends[1] });
    defer writing.cancel(io) catch {};
    var byte: [1]u8 = undefined;
    var data: [1][]u8 = .{&byte};
    const file: Io.File = .{ .handle = ends[0], .flags = .{ .nonblocking = false } };
    const result = try io.operateTimeout(.{ .file_read_streaming = .{ .file = file, .data = &data } }, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
    try testing.expectEqual(@as(usize, 1), try result.file_read_streaming);
    try writing.await(io);
}

test "a descriptor closed on a loop with no room for another operation is let go of, on each backend" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    for (all) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 0);
        defer r.deinit();
        const io = r.io();
        const loop = &r.core.processors[0].loop;
        const first = try Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
        try readSoon(io, first);
        {
            const room = loop.max_ops;
            loop.max_ops = 0;
            defer loop.max_ops = room;
            for (first) |fd| (Io.File{ .handle = fd, .flags = .{ .nonblocking = true } }).close(io);
        }
        const second = try pipeAt(first);
        defer for (second) |fd| (Io.File{ .handle = fd, .flags = .{ .nonblocking = true } }).close(io);
        try readSoon(io, second);
    }
}

test "a descriptor closed behind the loop's back, its number taken by another, is still waited on, on each readiness backend" {
    for (readiness) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 1);
        defer r.deinit();
        const io = r.io();
        const first = try Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
        var writing = try io.concurrent(writeSoon, .{ io, first[1] });
        try reactor.wait(io, .{ .readable = first[0] }, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
        try writing.await(io);
        // A plain close, which no loop hears of: the kernel drops the
        // registration, and the numbers come back for another pipe.
        for (first) |fd| _ = posix.system.close(fd);
        const second = try pipeAt(first);
        defer for (second) |fd| (Io.File{ .handle = fd, .flags = .{ .nonblocking = true } }).close(io);
        writing = try io.concurrent(writeSoon, .{ io, second[1] });
        reactor.wait(io, .{ .readable = second[0] }, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } }) catch |err| {
            std.debug.print("{t}: a wait on a number closed behind the loop's back: {t}\n", .{ backend, err });
            writing.cancel(io) catch {};
            return err;
        };
        try writing.await(io);
    }
}

test "a socket that takes a number only waited on before, and closed behind the loop's back, is read, on each readiness backend" {
    for (readiness) |backend| for ([_]bool{ true, false }) |became_ready| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 0);
        defer r.deinit();
        const io = r.io();
        const first = try Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
        if (became_ready) {
            var writing = try io.concurrent(writeSoon, .{ io, first[1] });
            try reactor.wait(io, .{ .readable = first[0] }, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
            try writing.await(io);
        } else {
            try testing.expectError(error.Timeout, reactor.wait(io, .{ .readable = first[0] }, .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } }));
        }
        // A plain close, which no loop hears of: the descriptor was its
        // holder's, and only waited on.
        for (first) |fd| _ = posix.system.close(fd);
        const second = try socketsAt(first);
        defer for (second) |fd| (Io.File{ .handle = fd, .flags = .{ .nonblocking = true } }).close(io);
        // Twice: the second read trusts what the first registered.
        for (0..2) |_| {
            var writing = try io.concurrent(writeSoon, .{ io, second[1] });
            defer writing.cancel(io) catch {};
            var byte: [1]u8 = undefined;
            var data: [1][]u8 = .{&byte};
            const result = io.operateTimeout(.{ .net_read = .{ .socket_handle = second[0], .data = &data } }, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } }) catch |err| {
                std.debug.print("{t}, ready before {}: a read on a number closed behind the loop's back: {t}\n", .{ backend, became_ready, err });
                return err;
            };
            try testing.expectEqual(@as(usize, 1), (try result.net_read).data_len);
            try writing.await(io);
        }
    };
}

test "a connect whose socket takes a number only waited on before, and closed behind the loop's back, ends, on each readiness backend" {
    for (readiness) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 0);
        defer r.deinit();
        const io = r.io();
        var server = try (net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
        defer server.deinit(io);
        const first = try socketPair();
        try reactor.wait(io, .{ .writable = first[0] }, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
        for (first) |fd| _ = posix.system.close(fd);
        // The lowest free number is the new socket's.
        var connected = try reactor.net.connect(io, &server.socket.address, .{ .timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } } });
        var stream: net.Stream = undefined;
        connected.stream.take(&stream);
        defer stream.close(io);
        try testing.expectEqual(first[0], stream.socket.handle);
    }
}

/// How long a wait on `clock` took: by that clock or by `.awake`, whichever says longer. A system
/// that sets its wall clock forward ends a wait on `.real` early by `.awake`, and one that sets it
/// back after the wait makes it short by `.real`.
const Waited = struct {
    clock: Io.Clock,
    on_clock: Io.Timestamp,
    awake: Io.Timestamp,

    fn start(io: Io, clock: Io.Clock) Waited {
        return .{ .clock = clock, .on_clock = clock.now(io), .awake = Io.Clock.awake.now(io) };
    }

    fn nanoseconds(w: Waited, io: Io) i96 {
        return @max(w.on_clock.durationTo(w.clock.now(io)).nanoseconds, w.awake.durationTo(Io.Clock.awake.now(io)).nanoseconds);
    }
};

fn sleepOn(io: Io, clock: Io.Clock, ms: i64) !i96 {
    const waited: Waited = .start(io, clock);
    try io.sleep(.fromMilliseconds(ms), clock);
    return waited.nanoseconds(io);
}

test "sleeps on the real and boot clocks wait on the kernel's own timers, and end on time" {
    for (all) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 1);
        defer r.deinit();
        const io = r.io();
        for ([_]Io.Clock{ .real, .boot }) |clock| {
            const slept = try sleepOn(io, clock, 20);
            try testing.expect(slept >= 15 * std.time.ns_per_ms);
            try testing.expect(slept < 2 * std.time.ns_per_s);
        }
        // Two at once, the later armed first: the earlier ends while the other still waits.
        var late = try io.concurrent(sleepOn, .{ io, Io.Clock.real, std.time.ms_per_hour });
        defer _ = late.cancel(io) catch 0;
        var early = try io.concurrent(sleepOn, .{ io, Io.Clock.real, 15 });
        try testing.expect(try early.await(io) >= 10 * std.time.ns_per_ms);
        try testing.expectError(error.Canceled, late.cancel(io));
    }
}

test "a sleep and a deadline last as long as asked on a loop with no room for their timers, on each backend and clock" {
    for (all) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 0);
        defer r.deinit();
        const io = r.io();
        const pair = try tcpPair(io);
        defer for (pair) |s| s.close(io);
        const loop = &r.core.processors[0].loop;
        const room = loop.max_ops;
        defer loop.max_ops = room;
        for ([_]Io.Clock{ .awake, .real, .boot }) |clock| {
            loop.max_ops = 0;
            const slept = try sleepOn(io, clock, 20);
            try testing.expect(slept >= 20 * std.time.ns_per_ms);
            // The one place is the read's, and its deadline finds none.
            loop.max_ops = 1;
            var buffer: [8]u8 = undefined;
            var data: [1][]u8 = .{&buffer};
            const waited: Waited = .start(io, clock);
            try testing.expectError(error.Timeout, io.operateTimeout(.{ .net_read = .{ .socket_handle = pair[0].socket.handle, .data = &data } }, .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = clock } }));
            try testing.expect(waited.nanoseconds(io) >= 15 * std.time.ns_per_ms);
        }
    }
}

const PerCoreReads = struct {
    /// More than a loop has room for where four of them share out twice
    /// `max_tasks`.
    const count = 400;
    const max_tasks = 512;

    fn readByte(io: Io, file: Io.File) !usize {
        var byte: [1]u8 = undefined;
        return file.readStreaming(io, &.{&byte});
    }

    fn run(io: Io, ends: [2]Io.File) !void {
        var reads: [count]Io.Future(@typeInfo(@TypeOf(readByte)).@"fn".return_type.?) = undefined;
        var started: usize = 0;
        defer for (reads[0..started]) |*read| {
            _ = read.cancel(io) catch {};
        };
        while (started < count) : (started += 1) reads[started] = try io.concurrent(readByte, .{ io, ends[0] });
        // Each waits by now, all on this task's processor.
        try io.sleep(.fromMilliseconds(20), .awake);
        try ends[1].writeStreamingAll(io, &@as([count]u8, @splat('x')));
        for (&reads) |*read| try testing.expectEqual(@as(usize, 1), try read.await(io));
    }
};

test "every task may wait on one processor's loop under per_core, on each backend" {
    if (builtin.target.os.tag == .windows or !supported) return error.SkipZigTest;
    for (all) |backend| {
        var r: Runtime = undefined;
        r.init(testing.allocator, .{ .backend = backend, .workers = 3, .scheduling = .per_core, .max_tasks = PerCoreReads.max_tasks, .stack_size = .fromRaw(256 << 10) }) catch |err| switch (err) {
            error.BackendUnavailable => return error.SkipZigTest,
            else => |e| return e,
        };
        defer r.deinit();
        const io = r.io();
        const fds = try Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
        var ends: [2]Io.File = undefined;
        for (&ends, fds) |*end, fd| end.* = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        defer for (ends) |end| end.close(io);
        var task = try io.concurrent(PerCoreReads.run, .{ io, ends });
        try task.await(io);
    }
}

fn sleepRealHour(io: Io) Io.Cancelable!void {
    try io.sleep(.fromSeconds(3600), .real);
}

test "a cancel ends a sleep on the real clock" {
    for (all) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 1);
        defer r.deinit();
        const io = r.io();
        var task = try io.concurrent(sleepRealHour, .{io});
        try io.sleep(.fromMilliseconds(2), .awake);
        try testing.expectError(error.Canceled, task.cancel(io));
    }
}

fn receiveOne(io: Io, socket: *net.Socket, buffer: []u8) !net.IncomingMessage {
    return socket.receive(io, buffer);
}

test "datagrams: a receive waits for one, a send delivers it" {
    for (all) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 1);
        defer r.deinit();
        const io = r.io();
        const any: net.IpAddress = .{ .ip4 = .loopback(0) };
        var a = try any.bind(io, .{ .mode = .dgram });
        defer a.close(io);
        var b = try any.bind(io, .{ .mode = .dgram });
        defer b.close(io);
        var buffer: [32]u8 = undefined;
        var receiving = try io.concurrent(receiveOne, .{ io, &a, &buffer });
        try io.sleep(.fromMilliseconds(2), .awake);
        try b.send(io, &a.address, "datagram");
        const message = try receiving.await(io);
        try testing.expectEqualStrings("datagram", message.data);
        try testing.expectEqual(b.address.getPort(), message.from.getPort());
    }
}

/// `operation`, handed over in a batch of one.
fn inBatch(io: Io, operation: Io.Operation) !Io.Operation.Result {
    var storage: [1]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    defer batch.cancel(io);
    batch.addAt(0, operation);
    try batch.awaitConcurrent(io, .none);
    return batch.next().?.result;
}

test "a send of no datagrams sends none and says so, alone and in a batch, and the next send goes out" {
    for (all) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 1);
        defer r.deinit();
        const io = r.io();
        const any: net.IpAddress = .{ .ip4 = .loopback(0) };
        var a = try any.bind(io, .{ .mode = .dgram });
        defer a.close(io);
        var b = try any.bind(io, .{ .mode = .dgram });
        defer b.close(io);
        const failure, const sent = b.sendManyTimeout(io, &.{}, .{}, .none);
        try testing.expectEqual(null, failure);
        try testing.expectEqual(0, sent);
        const timed_failure, const timed_sent = b.sendManyTimeout(io, &.{}, .{}, .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } });
        try testing.expectEqual(null, timed_failure);
        try testing.expectEqual(0, timed_sent);
        const batched_failure, const batched_sent = (try inBatch(io, .{ .net_send = .{ .socket_handle = b.handle, .messages = &.{}, .flags = .{} } })).net_send;
        try testing.expectEqual(null, batched_failure);
        try testing.expectEqual(0, batched_sent);
        try b.send(io, &a.address, "first");
        var buffer: [16]u8 = undefined;
        try testing.expectEqualStrings("first", (try receiveOne(io, &a, &buffer)).data);
    }
}

test "a write of nothing in a batch ends at once, with a header, pieces and a pattern all empty or none at all" {
    for (all) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 1);
        defer r.deinit();
        const io = r.io();
        const pair = try tcpPair(io);
        defer for (pair) |s| s.close(io);
        const socket = pair[0].socket.handle;
        for ([_][]const []const u8{ &.{}, &.{""}, &.{ "", "" } }) |data| {
            try testing.expectEqual(0, try (try inBatch(io, .{ .net_write = .{ .socket_handle = socket, .data = data } })).net_write);
        }
        try testing.expectEqual(0, try (try inBatch(io, .{ .net_write = .{ .socket_handle = socket, .data = &.{"never"}, .splat = 0 } })).net_write);
    }
}

test "short reads of datagrams queued together each return one, none waits for more" {
    for (all) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 1);
        defer r.deinit();
        const io = r.io();
        const any: net.IpAddress = .{ .ip4 = .loopback(0) };
        var a = try any.bind(io, .{ .mode = .dgram });
        defer a.close(io);
        var b = try any.bind(io, .{ .mode = .dgram });
        defer b.close(io);
        // The first read waits, so the socket is registered and its event
        // says what is queued.
        var buffer: [64]u8 = undefined;
        var first = try io.concurrent(readOne, .{ io, a.handle, &buffer });
        try io.sleep(.fromMilliseconds(2), .awake);
        for ([_][]const u8{ "one", "two", "three" }) |m| try b.send(io, &a.address, m);
        try testing.expectEqual(@as(usize, 3), try first.await(io));
        // Each read is short of its buffer, and the next is still there.
        try testing.expectEqual(@as(usize, 3), try readOne(io, a.handle, &buffer));
        try testing.expectEqual(@as(usize, 5), try readOne(io, a.handle, &buffer));
        // Queued before any read: each read is made at once.
        for ([_][]const u8{ "four", "five", "six" }) |m| try b.send(io, &a.address, m);
        try io.sleep(.fromMilliseconds(2), .awake);
        for ([_]usize{ 4, 4, 3 }) |len| try testing.expectEqual(len, try readOne(io, a.handle, &buffer));
    }
}

/// A receive that asks for a datagram's whole length (`MSG_TRUNC`).
fn wholeLength(socket: net.Socket.Handle, messages: []net.IncomingMessage, buffer: []u8) Io.Operation {
    return .{ .net_receive = .{ .socket_handle = socket, .message_buffer = messages, .data_buffer = buffer, .flags = .{ .trunc = true } } };
}

fn receiveCut(io: Io, socket: net.Socket.Handle, buffer: []u8) !net.IncomingMessage {
    var message: net.IncomingMessage = .init;
    const failure, const count = (try io.operate(wholeLength(socket, (&message)[0..1], buffer))).net_receive;
    if (failure) |err| return err;
    try testing.expectEqual(@as(usize, 1), count);
    return message;
}

fn receiveCutInBatch(io: Io, socket: net.Socket.Handle, buffer: []u8) !net.IncomingMessage {
    var message: net.IncomingMessage = .init;
    var storage: [1]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    batch.addAt(0, wholeLength(socket, (&message)[0..1], buffer));
    try batch.awaitConcurrent(io, .none);
    const failure, const count = batch.next().?.result.net_receive;
    if (failure) |err| return err;
    try testing.expectEqual(@as(usize, 1), count);
    return message;
}

test "a datagram cut to the buffer with its whole length asked for gives the buffer's bytes and says it was cut" {
    // Only Linux answers a receive that passes `MSG_TRUNC` with the length
    // the datagram had.
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    for (all) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 1);
        defer r.deinit();
        const io = r.io();
        const any: net.IpAddress = .{ .ip4 = .loopback(0) };
        var a = try any.bind(io, .{ .mode = .dgram });
        defer a.close(io);
        var b = try any.bind(io, .{ .mode = .dgram });
        defer b.close(io);
        var sent: [100]u8 = undefined;
        for (&sent, 0..) |*byte, i| byte.* = @truncate(i);
        inline for (.{ receiveCut, receiveCutInBatch }) |receive| {
            var buffer: [10]u8 = undefined;
            // Queued before the receive, and arriving while it waits.
            try b.send(io, &a.address, &sent);
            const queued = try receive(io, a.handle, &buffer);
            try testing.expectEqualSlices(u8, sent[0..buffer.len], queued.data);
            try testing.expect(queued.flags.trunc);
            var receiving = try io.concurrent(receive, .{ io, a.handle, &buffer });
            try io.sleep(.fromMilliseconds(2), .awake);
            try b.send(io, &a.address, &sent);
            const waited = try receiving.await(io);
            try testing.expectEqualSlices(u8, sent[0..buffer.len], waited.data);
            try testing.expect(waited.flags.trunc);
        }
    }
}

fn writeLater(io: Io, file: Io.File, bytes: []const u8) !void {
    try io.sleep(.fromMilliseconds(3), .awake);
    var w = file.writerStreaming(io, &.{});
    try w.interface.writeAll(bytes);
}

test "a pipe in blocking mode is read when it is ready, and written in pieces it takes whole" {
    // A POSIX pipe's blocking mode: Windows has no `pipe2`; its pipes are
    // pipe_test's, handoff_test's and native_test's.
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    for (all) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 1);
        defer r.deinit();
        const io = r.io();
        const fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
        const read_end: Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
        const write_end: Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
        defer read_end.close(io);
        var big: [100_000]u8 = undefined;
        for (&big, 0..) |*byte, i| byte.* = @truncate(i *% 7);
        var writer = try io.concurrent(writeLater, .{ io, write_end, @as([]const u8, &big) });
        var got: [100_000]u8 = undefined;
        var read_buffer: [512]u8 = undefined;
        var reader = read_end.readerStreaming(io, &read_buffer);
        try reader.interface.readSliceAll(&got);
        try writer.await(io);
        write_end.close(io);
        try testing.expectEqualSlices(u8, &big, &got);
        try testing.expectError(error.EndOfStream, reader.interface.takeByte());
    }
}

fn writeOnce(io: Io, file: Io.File, bytes: []const u8) !usize {
    return (try io.operate(.{ .file_write_streaming = .{ .file = file, .data = &.{bytes} } })).file_write_streaming;
}

fn writeFile(io: Io, file: Io.File, bytes: []const u8) !void {
    var w = file.writerStreaming(io, &.{});
    try w.interface.writeAll(bytes);
}

/// Drains a pipe outside the runtime when the test has stalled, so a loop
/// thread stuck in a blocking write is let go and the test can fail.
const PipeWatchdog = struct {
    fd: posix.fd_t,
    finished: std.atomic.Value(bool) = .init(false),
    stalled: std.atomic.Value(bool) = .init(false),

    fn run(w: *PipeWatchdog) void {
        const io = testing.io;
        for (0..200) |_| {
            if (w.finished.load(.acquire)) return;
            io.sleep(.fromMilliseconds(10), .awake) catch return;
        }
        while (!w.finished.load(.acquire)) {
            w.stalled.store(true, .release);
            var fds = [1]posix.pollfd{.{ .fd = w.fd, .events = posix.POLL.IN, .revents = 0 }};
            if (posix.system.poll(&fds, 1, 1) <= 0) continue;
            var scratch: [1 << 16]u8 = undefined;
            _ = posix.system.read(w.fd, &scratch, scratch.len);
        }
    }
};

test "a pipe in blocking mode takes a write as large as the room the poller counts, and a write that finds it full waits for the reader instead of holding the loop" {
    for (readiness) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 0);
        defer r.deinit();
        const io = r.io();
        const fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
        const read_end: Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
        const write_end: Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
        defer read_end.close(io);
        const big = try testing.allocator.alloc(u8, 1 << 20);
        defer testing.allocator.free(big);
        for (big, 0..) |*byte, i| byte.* = @truncate(i *% 31);
        var watchdog: PipeWatchdog = .{ .fd = fds[0] };
        const thread = try std.Thread.spawn(.{}, PipeWatchdog.run, .{&watchdog});
        defer thread.join();
        defer watchdog.finished.store(true, .release);
        // Nobody reads yet: one write moves what the pipe has room for,
        // all of it where the poller counts it.
        const first = try writeOnce(io, write_end, big);
        try testing.expect(first > 0);
        if (calls.counts_room) try testing.expect(first > calls.atomic_write);
        // The rest fills the pipe again and waits for the reader, which
        // runs on the same loop.
        var writing = try io.concurrent(writeFile, .{ io, write_end, big[first..] });
        const got = try testing.allocator.alloc(u8, big.len);
        defer testing.allocator.free(got);
        var reader = read_end.readerStreaming(io, &.{});
        try reader.interface.readSliceAll(got);
        try writing.await(io);
        write_end.close(io);
        try testing.expect(!watchdog.stalled.load(.acquire));
        try testing.expectEqualSlices(u8, big, got);
    }
}

test "a stream read fills every buffer it is given, a reader's slice and then its own buffer, on each backend" {
    for (all) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 0);
        defer r.deinit();
        const io = r.io();
        var sent: [3000]u8 = undefined;
        for (&sent, 0..) |*byte, i| byte.* = @truncate(i *% 13);

        // A socket: what one call reads is all that was there, the slice
        // filled first.
        const pair = try tcpPair(io);
        defer for (pair) |s| s.close(io);
        var w = pair[1].writer(io, &.{});
        try w.interface.writeAll(&sent);
        var slice: [100]u8 = undefined;
        var buffer: [4096]u8 = undefined;
        var data: [2][]u8 = .{ &slice, &buffer };
        // Loopback queues a write's bytes before the write returns.
        const got = (try (try io.operate(.{ .net_read = .{ .socket_handle = pair[0].socket.handle, .data = &data } })).net_read).data_len;
        try testing.expectEqual(sent.len, got);
        try testing.expectEqualSlices(u8, sent[0..100], &slice);
        try testing.expectEqualSlices(u8, sent[100..], buffer[0 .. sent.len - 100]);

        // A POSIX pipe, the same. Windows has no `pipe2`; its pipes are
        // pipe_test's, handoff_test's and native_test's.
        if (comptime builtin.target.os.tag != .windows) {
            const fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
            const read_end: Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
            const write_end: Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
            defer read_end.close(io);
            defer write_end.close(io);
            var pw = write_end.writerStreaming(io, &.{});
            try pw.interface.writeAll(&sent);
            const n = try (try io.operate(.{ .file_read_streaming = .{ .file = read_end, .data = &data } })).file_read_streaming;
            try testing.expectEqual(sent.len, n);
            try testing.expectEqualSlices(u8, sent[0..100], &slice);
            try testing.expectEqualSlices(u8, sent[100..], buffer[0 .. sent.len - 100]);
        }
    }
}

fn writeAll(io: Io, stream: net.Stream, bytes: []const u8) !void {
    var w = stream.writer(io, &.{});
    try w.interface.writeAll(bytes);
}

/// Drains `fd` outside the runtime when the test has stalled, so a loop
/// thread stuck in a blocking send is let go and the test can fail.
const Watchdog = struct {
    fd: posix.fd_t,
    finished: std.atomic.Value(bool) = .init(false),
    stalled: std.atomic.Value(bool) = .init(false),

    fn run(w: *Watchdog) void {
        const io = testing.io;
        for (0..200) |_| {
            if (w.finished.load(.acquire)) return;
            io.sleep(.fromMilliseconds(10), .awake) catch return;
        }
        while (!w.finished.load(.acquire)) {
            w.stalled.store(true, .release);
            var scratch: [1 << 16]u8 = undefined;
            const rc = posix.system.recvfrom(w.fd, &scratch, scratch.len, posix.MSG.DONTWAIT, null, null);
            if (posix.errno(rc) != .SUCCESS) io.sleep(.fromMilliseconds(1), .awake) catch return;
        }
    }
};

test "a write larger than the socket's buffers waits for the reader instead of holding the loop, with no worker to spare" {
    for (readiness) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 0);
        defer r.deinit();
        const io = r.io();
        const pair = try tcpPair(io);
        defer for (pair) |s| s.close(io);
        const big = try testing.allocator.alloc(u8, 8 << 20);
        defer testing.allocator.free(big);
        for (big, 0..) |*byte, i| byte.* = @truncate(i *% 31);
        // pair[1] is the connecting end, which comes back in blocking mode.
        var watchdog: Watchdog = .{ .fd = pair[0].socket.handle };
        const thread = try std.Thread.spawn(.{}, Watchdog.run, .{&watchdog});
        defer thread.join();
        defer watchdog.finished.store(true, .release);
        var writing = try io.concurrent(writeAll, .{ io, pair[1], big });
        const got = try testing.allocator.alloc(u8, big.len);
        defer testing.allocator.free(got);
        var reader = pair[0].reader(io, &.{});
        try reader.interface.readSliceAll(got);
        try writing.await(io);
        try testing.expect(!watchdog.stalled.load(.acquire));
        try testing.expectEqualSlices(u8, big, got);
    }
}

/// Writes nothing to `socket` over and over: each completes at once, so the
/// task spends its budget and yields, without ever waiting. Records the
/// threads it ran on other than `home`.
fn yieldAway(io: Io, socket: net.Socket.Handle, home: std.Thread.Id, stop: *std.atomic.Value(bool), away: *std.atomic.Value(u32)) !void {
    while (!stop.load(.acquire)) {
        try writeNothing(io, socket);
        if (current_thread.now() != home) _ = away.fetchAdd(1, .monotonic);
    }
}

/// An empty write on a connected socket: it completes at once on every
/// backend, IOCP's port included, where a file opened for synchronous
/// calls would go to a lane instead.
fn writeNothing(io: Io, socket: net.Socket.Handle) !void {
    _ = try (try io.operate(.{ .net_write = .{ .socket_handle = socket, .header = "", .data = &.{""}, .splat = 1 } })).net_write;
}

test "a task behind the root on the home processor is offered to an idle processor, on each backend" {
    for (all) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 1);
        defer r.deinit();
        const io = r.io();
        // A connected loopback socket: an empty write on it completes at
        // once on every backend.
        const any: net.IpAddress = .{ .ip4 = .loopback(0) };
        var server = try any.listen(io, .{ .reuse_address = true });
        defer server.deinit(io);
        const sink = try server.socket.address.connect(io, .{ .mode = .stream });
        defer sink.close(io);
        var stop: std.atomic.Value(bool) = .init(false);
        var away: std.atomic.Value(u32) = .init(0);
        // The root stays on the home processor; the task it starts queues
        // behind it there, and the idle worker takes it.
        var task = try io.concurrent(yieldAway, .{ io, sink.socket.handle, current_thread.now(), &stop, &away });
        // Bounded by time, not by a count of writes: an optimized build makes a
        // million of them in less than an idle worker takes to wake.
        const until = std.Io.Clock.awake.now(io).addDuration(.fromSeconds(5));
        while (away.load(.monotonic) == 0 and std.Io.Clock.awake.now(io).nanoseconds < until.nanoseconds) {
            // An empty write completes at once; only that it yields matters here.
            try writeNothing(io, sink.socket.handle);
        }
        stop.store(true, .release);
        try task.await(io);
        try testing.expect(away.load(.monotonic) > 0);
    }
}

fn readBatch(io: Io, sockets: [2]net.Socket.Handle, buffers: *[2][8]u8) !usize {
    var storage: [2]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    var data: [2][1][]u8 = .{ .{&buffers[0]}, .{&buffers[1]} };
    for (sockets, &data, 0..) |s, *d, i| batch.addAt(@intCast(i), .{ .net_read = .{ .socket_handle = s, .data = d } });
    var total: usize = 0;
    var seen: usize = 0;
    while (seen < 2) {
        try batch.awaitConcurrent(io, .none);
        while (batch.next()) |done| {
            total += (try done.result.net_read).data_len;
            seen += 1;
        }
    }
    return total;
}

test "a batch's reads wait for readiness and complete as their sockets are written" {
    for (readiness) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 1);
        defer r.deinit();
        const io = r.io();
        const one = try tcpPair(io);
        defer for (one) |s| s.close(io);
        const two = try tcpPair(io);
        defer for (two) |s| s.close(io);
        var buffers: [2][8]u8 = undefined;
        var reading = try io.concurrent(readBatch, .{ io, .{ one[0].socket.handle, two[0].socket.handle }, &buffers });
        try io.sleep(.fromMilliseconds(2), .awake);
        for ([_]net.Socket.Handle{ two[1].socket.handle, one[1].socket.handle }) |s| {
            var send: [1][]const u8 = .{"abc"};
            _ = try (try io.operate(.{ .net_write = .{ .socket_handle = s, .data = &send } })).net_write;
        }
        try testing.expectEqual(@as(usize, 6), try reading.await(io));
    }
}

/// Awaits a read nobody answers, until canceled; says whether the kernel still
/// held the read when the await returned, and whether it is back to submit.
fn canceledBatch(io: Io, socket: net.Socket.Handle, left: *[2]bool) !void {
    var buffer: [8]u8 = undefined;
    var data: [1][]u8 = .{&buffer};
    var storage: [1]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    batch.addAt(0, .{ .net_read = .{ .socket_handle = socket, .data = &data } });
    const result = batch.awaitConcurrent(io, .none);
    left.* = .{ batch.pending.head == .none, batch.submitted.head != .none };
    return result;
}

test "an await canceled while the kernel holds its read takes the read back before it returns" {
    for (all) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 1);
        defer r.deinit();
        const io = r.io();
        const pair = try tcpPair(io);
        defer for (pair) |s| s.close(io);
        var left: [2]bool = .{ false, false };
        var reading = try io.concurrent(canceledBatch, .{ io, pair[0].socket.handle, &left });
        try io.sleep(.fromMilliseconds(2), .awake);
        try testing.expectError(error.Canceled, reading.cancel(io));
        try testing.expectEqualSlices(bool, &.{ true, true }, &left);
        // What the read would have taken arrives after its frame is gone.
        var send: [1][]const u8 = .{"abc"};
        _ = try (try io.operate(.{ .net_write = .{ .socket_handle = pair[1].socket.handle, .data = &send } })).net_write;
        try io.sleep(.fromMilliseconds(2), .awake);
    }
}

test "a connect to a port nobody listens on is refused" {
    for (readiness) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 0);
        defer r.deinit();
        const io = r.io();
        // A port just freed: bound, then closed.
        const any: net.IpAddress = .{ .ip4 = .loopback(0) };
        var server = try any.listen(io, .{ .reuse_address = true });
        const address = server.socket.address;
        server.deinit(io);
        try testing.expectError(error.ConnectionRefused, address.connect(io, .{ .mode = .stream }));
    }
}

test "a Unix path past a socket address's room is not found on each backend, never cut short to name another" {
    if (!net.has_unix_sockets or builtin.target.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // From the working directory, where tmpDir made it: the path's length
    // is the test's, wherever the tree is.
    const room = @typeInfo(@FieldType(posix.sockaddr.un, "path")).array.len;
    const dir = try gpa.print(".zig-cache/tmp/{s}/", .{&tmp.sub_path});
    defer gpa.free(dir);
    // The longest path that fits, a listener there, and that path and one
    // byte more, which cut to fit would reach the listener.
    const short = try gpa.alloc(u8, room - 1);
    defer gpa.free(short);
    @memcpy(short[0..dir.len], dir);
    @memset(short[dir.len..], 'a');
    const long = try std.mem.concat(gpa, u8, &.{ short, "a" });
    defer gpa.free(long);
    var listener = try (try net.UnixAddress.init(short)).listen(testing.io, .{});
    defer listener.deinit(testing.io);
    const address = try net.UnixAddress.init(long);
    for (all) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 0);
        defer r.deinit();
        const io = r.io();
        try testing.expectError(error.FileNotFound, address.connect(io));
        try testing.expectError(error.NameTooLong, reactor.net.connectUnix(io, &address));
    }
}

fn connectClose(io: Io, address: net.UnixAddress) !void {
    const stream = try address.connect(io);
    stream.close(io);
}

test "connects past a Unix listener's backlog wait for its accepts, or for their cancel, on each backend" {
    // Elsewhere the system refuses a connect past the backlog.
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [net.UnixAddress.max_len]u8 = undefined;
    // From the working directory, where tmpDir made it, so it is short.
    const address = try net.UnixAddress.init(try std.mem.print(&path_buffer, ".zig-cache/tmp/{s}/full", .{&tmp.sub_path}));
    for (all) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 0);
        defer r.deinit();
        const io = r.io();
        tmp.dir.deleteFile(io, "full") catch |err| if (err != error.FileNotFound) return err;
        var listener = try address.listen(io, .{ .kernel_backlog = 1 });
        defer listener.deinit(io);
        var connects: [8]Io.Future(@typeInfo(@TypeOf(connectClose)).@"fn".return_type.?) = undefined;
        for (&connects) |*connect| connect.* = try io.concurrent(connectClose, .{ io, address });
        try io.sleep(.fromMilliseconds(5), .awake);
        // One more, behind them all, does not wait past its cancel.
        var canceled = try io.concurrent(connectClose, .{ io, address });
        try io.sleep(.fromMilliseconds(1), .awake);
        try testing.expectError(error.Canceled, canceled.cancel(io));
        for (0..connects.len) |_| {
            const stream = try listener.accept(io);
            stream.close(io);
        }
        for (&connects) |*connect| try connect.await(io);
    }
}

// The loop alone.

fn loopOf(l: *Loop, backend: Loop.Backend) !void {
    l.init(testing.allocator, .{ .backend = backend }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
}

test "the loop alone on each readiness backend: a timer, a wake, a read made at once and one that waits" {
    for (readiness) |backend| {
        var l: Loop = undefined;
        try loopOf(&l, backend);
        defer l.deinit();
        const sys = Io.Threaded.global_single_threaded.io();
        const due = Io.Clock.Timestamp.now(sys, .awake).addDuration(.{ .raw = .fromMilliseconds(2), .clock = .awake });
        var timer: Loop.Op = .{ .backend = .{ .kind = .{ .timer = due } }, .user_data = 7 };
        try l.submit(&timer);
        try timer_testing.expectDelivered(&l, due);
        var out: [4]*Loop.Op = undefined;
        try testing.expectEqual(@as(usize, 7), l.reap(&out)[0].user_data);

        var fds: [2]posix.fd_t = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
        defer for (fds) |fd| {
            _ = posix.system.close(fd);
        };
        _ = &fds;
        var buffer: [8]u8 = undefined;
        var data: [1][]u8 = .{&buffer};
        const file: Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
        var read: Loop.Op = .{ .backend = .{ .kind = .{ .io = .{ .file_read_streaming = .{ .file = file, .data = &data } } } }, .user_data = 1 };
        try l.submit(&read);
        try testing.expectEqual(@as(u32, 0), try l.run(.nowait));
        // The host's own poller sees the loop's descriptor turn readable.
        const handle = try l.backendHandle();
        _ = posix.system.write(fds[1], "x", 1);
        var pfd = [1]posix.pollfd{.{ .fd = handle, .events = posix.POLL.IN, .revents = 0 }};
        try testing.expectEqual(@as(usize, 1), try posix.poll(&pfd, 1000));
        try testing.expectEqual(@as(u32, 1), try l.run(.nowait));
        try testing.expectEqual(@as(usize, 1), (try l.reap(&out)[0].backend.result.io).file_read_streaming catch 0);

        // Data already there: made at once by `start`, nothing delivered.
        _ = posix.system.write(fds[1], "yz", 2);
        var again: Loop.Op = .{ .backend = .{ .kind = .{ .io = .{ .file_read_streaming = .{ .file = file, .data = &data } } } } };
        try testing.expect(try l.start(&again));
        try testing.expectEqual(@as(usize, 2), try (try again.backend.result.io).file_read_streaming);

        const thread = try std.Thread.spawn(.{}, Loop.wake, .{&l});
        defer thread.join();
        try testing.expectEqual(@as(u32, 0), try l.run(.once));
    }
}

fn handleReadable(handle: Io.File.Handle, wait_ms: i32) !bool {
    var pfd = [1]posix.pollfd{.{ .fd = handle, .events = posix.POLL.IN, .revents = 0 }};
    return try posix.poll(&pfd, wait_ms) != 0;
}

/// A host's own loop: waits on the handle and runs what is ready, for `n`
/// completions.
fn hostTakes(l: *Loop, handle: Io.File.Handle, n: u32) !void {
    var taken: u32 = 0;
    while (taken < n) {
        try testing.expect(try handleReadable(handle, 5000));
        taken += try l.run(.nowait);
    }
}

/// Another thread, once a host has gone to sleep on the loop's handle.
fn signalLater(fd: posix.fd_t) void {
    Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(5), .awake) catch return;
    const one: u64 = 1;
    _ = posix.system.write(fd, std.mem.asBytes(&one), 8); // eight bytes, as an eventfd is written
}

fn wakeLater(l: *Loop) void {
    Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(5), .awake) catch return;
    l.wake();
}

test "the loop's handle is readable while a run has work, and not once it has taken it, on each backend" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    for (all) |backend| {
        var l: Loop = undefined;
        try loopOf(&l, backend);
        defer l.deinit();
        errdefer std.debug.print("on {t}\n", .{backend});
        const handle = try l.backendHandle();
        const fds = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
        defer for (fds) |fd| {
            _ = posix.system.close(fd);
        };
        var out: [4]*Loop.Op = undefined;
        for (0..3) |_| {
            var buffer: [8]u8 = undefined;
            var data: [1][]u8 = .{&buffer};
            var read: Loop.Op = .{ .backend = .{ .kind = .{ .io = .{ .file_read_streaming = .{ .file = .{ .handle = fds[0], .flags = .{ .nonblocking = false } }, .data = &data } } } } };
            try l.submit(&read);
            try testing.expectEqual(@as(u32, 0), try l.run(.nowait));
            try testing.expect(!try handleReadable(handle, 0));
            _ = posix.system.write(fds[1], "x", 1);
            try hostTakes(&l, handle, 1);
            try testing.expectEqual(@as(usize, 1), try (try l.reap(&out)[0].backend.result.io).file_read_streaming);
            try testing.expect(!try handleReadable(handle, 0));
            // A wake completes nothing, and is taken by one run as well.
            l.wake();
            try testing.expect(try handleReadable(handle, 5000));
            _ = try l.run(.nowait);
            try testing.expect(!try handleReadable(handle, 0));
            // And it wakes a host already asleep.
            const other = try std.Thread.spawn(.{}, wakeLater, .{&l});
            const woken = handleReadable(handle, 5000);
            other.join();
            try testing.expect(try woken);
            _ = try l.run(.nowait);
            try testing.expect(!try handleReadable(handle, 0));
        }
    }
}

test "a wake before the loop's first run reaches a host that waits as the loop says, on each backend" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    for (all) |backend| {
        var l: Loop = undefined;
        try loopOf(&l, backend);
        defer l.deinit();
        errdefer std.debug.print("on {t}\n", .{backend});
        const handle = try l.backendHandle();
        if (l.nextTimeout() != null) _ = try l.run(.nowait);
        try testing.expectEqual(@as(?Io.Duration, null), l.nextTimeout());
        const other = try std.Thread.spawn(.{}, wakeLater, .{&l});
        const woken = handleReadable(handle, 5000);
        other.join();
        try testing.expect(try woken);
    }
}

test "an eventfd an operation waits on wakes a host asleep on the loop's handle, every time, on each backend" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    for (all) |backend| {
        var l: Loop = undefined;
        try loopOf(&l, backend);
        defer l.deinit();
        errdefer std.debug.print("on {t}\n", .{backend});
        const handle = try l.backendHandle();
        const made = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(made));
        const fd: linux.fd_t = @intCast(made);
        defer _ = linux.close(fd);
        var out: [1]*Loop.Op = undefined;
        for (0..4) |round| {
            var count: u64 = 0;
            var o: Loop.Op = .{ .backend = .{ .kind = .{ .wait = .{ .readable = fd } } } };
            try l.submit(&o);
            try testing.expectEqual(@as(u32, 0), try l.run(.nowait));
            const other = try std.Thread.spawn(.{}, signalLater, .{fd});
            const woken = handleReadable(handle, 5000);
            other.join();
            try testing.expect(try woken);
            // A host may read io_uring's own eventfd, as it once had to.
            if (backend == .io_uring and round == 1) _ = linux.read(handle, std.mem.asBytes(&count), 8); // eight bytes, as an eventfd reads
            try testing.expectEqual(@as(u32, 1), try l.run(.nowait));
            _ = try l.reap(&out)[0].backend.result.wait;
            _ = linux.read(fd, std.mem.asBytes(&count), 8); // eight bytes, as an eventfd reads
        }
    }
}

test "a host's next run comes at once for what a callback submitted after the poll, on each backend" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const Late = struct {
        const Self = @This();
        fired: usize = 0,
        read: *Loop.Op,
        completion: Loop.Completion = .{ .run = fire },

        fn fire(c: *Loop.Completion, l: *Loop, o: *Loop.Op) void {
            const late: *Self = @alignCast(@fieldParentPtr("completion", c)); // safe: the field belongs to this record
            late.fired += 1;
            // A run looks at its timers before it asks the kernel, and after:
            // the second time the read is submitted.
            l.submit(if (late.fired == 1) o else late.read) catch @panic("a loop has room for two operations");
        }
    };
    for (all) |backend| {
        var l: Loop = undefined;
        try loopOf(&l, backend);
        defer l.deinit();
        const handle = try l.backendHandle();
        const fds = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
        defer for (fds) |fd| {
            _ = posix.system.close(fd);
        };
        var buffer: [8]u8 = undefined;
        var data: [1][]u8 = .{&buffer};
        var read: Loop.Op = .{ .backend = .{ .kind = .{ .io = .{ .file_read_streaming = .{ .file = .{ .handle = fds[0], .flags = .{ .nonblocking = false } }, .data = &data } } } } };
        var late: Late = .{ .read = &read };
        var timer: Loop.Op = .{ .backend = .{ .kind = .{ .timer = .{ .raw = .zero, .clock = .awake } } }, .completion = &late.completion };
        try l.submit(&timer);
        try testing.expectEqual(@as(u32, 2), try l.run(.nowait));
        try testing.expectEqual(@as(usize, 2), late.fired);
        _ = posix.system.write(fds[1], "x", 1);
        var taken: u32 = 0;
        var slept: bool = false;
        while (taken == 0) {
            if (l.nextTimeout() == null and !try handleReadable(handle, 1000)) slept = true;
            taken += try l.run(.nowait);
        }
        try testing.expect(!slept);
        var out: [1]*Loop.Op = undefined;
        try testing.expectEqual(@as(usize, 1), try (try l.reap(&out)[0].backend.result.io).file_read_streaming);
    }
}

test "a descriptor closed outside the loop and announced with closing is waited on afresh when its number comes back" {
    for (readiness) |backend| {
        var l: Loop = undefined;
        try loopOf(&l, backend);
        defer l.deinit();
        const sys = Io.Threaded.global_single_threaded.io();
        const first = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
        // A wait registers the read end, then is cancelled.
        var waiting: Loop.Op = .{ .backend = .{ .kind = .{ .wait = .{ .readable = first[0] } } } };
        try l.submit(&waiting);
        _ = try l.run(.nowait);
        l.cancel(&waiting);
        _ = try l.run(.nowait);
        var out: [4]*Loop.Op = undefined;
        try testing.expectError(error.Canceled, l.reap(&out)[0].backend.result.wait);
        // Closed behind the loop's back, announced; the number comes back.
        Loop.closing(first[0]);
        _ = posix.system.close(first[0]);
        _ = posix.system.close(first[1]);
        const second = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
        defer for (second) |fd| {
            _ = posix.system.close(fd);
        };
        try testing.expectEqual(first[0], second[0]);
        var again: Loop.Op = .{ .backend = .{ .kind = .{ .wait = .{ .readable = second[0] } } } };
        try l.submit(&again);
        _ = try l.run(.nowait);
        _ = posix.system.write(second[1], "x", 1);
        const deadline = Io.Clock.Timestamp.now(sys, .awake).addDuration(.{ .raw = .fromSeconds(2), .clock = .awake });
        try testing.expectEqual(@as(u32, 1), try l.run(.{ .within = deadline }));
        try l.reap(&out)[0].backend.result.wait;
    }
}

test "a recycled Wake descriptor remains registered on readiness backends" {
    for (readiness) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 0);
        defer r.deinit();
        const io = r.io();
        for (0..32) |_| {
            var wake = try reactor.Wake.init(io);
            defer wake.deinit(io);
            // Register an unready descriptor before another task signals it.
            var sender = try io.concurrent(struct {
                fn send(i: Io, w: *reactor.Wake) !void {
                    try i.sleep(.fromMilliseconds(1), .awake);
                    w.signal();
                }
            }.send, .{ io, &wake });
            defer sender.cancel(io) catch {};
            try reactor.wait(io, .{ .wake = &wake }, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
            try sender.await(io);
        }
    }
}

test "r6: a short final stream read preserves EOF readiness" {
    for (readiness) |backend| {
        var l: Loop = undefined;
        try loopOf(&l, backend);
        defer l.deinit();
        const io = testing.io;
        const pair = try tcpPair(io);
        defer {
            Loop.closing(pair[0].socket.handle);
            pair[0].close(io);
        }
        var sender_open = true;
        defer if (sender_open) pair[1].close(io);
        var buffer: [64]u8 = undefined;
        var data: [1][]u8 = .{&buffer};
        var read: Loop.Op = .{ .backend = .{ .kind = .{ .io = .{ .net_read = .{ .socket_handle = pair[0].socket.handle, .data = &data } } } } };
        var out: [4]*Loop.Op = undefined;
        // Register while empty. Both the final bytes and EOF are present
        // before the next poll: an edge must cover both reads.
        try l.submit(&read);
        defer if (l.in_flight != 0) {
            l.cancel(&read);
            _ = l.run(.nowait) catch unreachable; // unreachable: cancelling this registered read needs no allocation
            _ = l.reap(&out);
        };
        try testing.expectEqual(@as(u32, 0), try l.run(.nowait));
        var writer = pair[1].writer(io, &.{});
        try writer.interface.writeAll("final bytes");
        try writer.interface.flush();
        pair[1].close(io);
        sender_open = false;
        const deadline = Io.Clock.Timestamp.now(io, .awake).addDuration(.{ .raw = .fromSeconds(2), .clock = .awake });
        try testing.expectEqual(@as(u32, 1), try l.run(.{ .within = deadline }));
        const got = (try (try l.reap(&out)[0].backend.result.io).net_read).data_len;
        try testing.expectEqualStrings("final bytes", buffer[0..got]);
        for (0..2) |_| {
            try l.submit(&read);
            const end = Io.Clock.Timestamp.now(io, .awake).addDuration(.{ .raw = .fromMilliseconds(100), .clock = .awake });
            try testing.expectEqual(@as(u32, 1), try l.run(.{ .within = end }));
            try testing.expectEqual(@as(usize, 0), (try (try l.reap(&out)[0].backend.result.io).net_read).data_len);
        }
    }
}

/// Runs `l` until `o`, the one operation it holds, is delivered.
fn finish(l: *Loop, o: *Loop.Op) !void {
    const deadline = Io.Clock.Timestamp.now(testing.io, .awake).addDuration(.{ .raw = .fromSeconds(2), .clock = .awake });
    var out: [1]*Loop.Op = undefined;
    if (try l.run(.{ .within = deadline }) == 0) {
        // Taken back, as the caller's frame holds it.
        l.cancel(o);
        _ = try l.run(.nowait);
        _ = l.reap(&out);
        return error.NeverCompleted;
    }
    try testing.expectEqual(@as(usize, 1), l.reap(&out).len);
}

/// The next read of `socket` into `data`; how much it took.
fn readNext(l: *Loop, socket: net.Socket.Handle, data: [][]u8) !usize {
    var read: Loop.Op = .{ .backend = .{ .kind = .{ .io = .{ .net_read = .{ .socket_handle = socket, .data = data } } } } };
    try l.submit(&read);
    try finish(l, &read);
    return (try (try read.backend.result.io).net_read).data_len;
}

/// A write on `socket` that `l` makes at once; how much it sent.
fn writeNow(l: *Loop, socket: net.Socket.Handle, data: []const []const u8, splat: usize) !usize {
    var write: Loop.Op = .{ .backend = .{ .kind = .{ .io = .{ .net_write = .{ .socket_handle = socket, .data = data, .splat = splat } } } } };
    if (!try l.start(&write)) {
        l.cancel(&write);
        _ = try l.run(.nowait);
        var out: [1]*Loop.Op = undefined;
        _ = l.reap(&out);
        return error.WaitedForRoom;
    }
    return try (try write.backend.result.io).net_write;
}

test "a write of more pieces than a call takes leaves the socket writable: the next is made at once" {
    for (readiness) |backend| {
        var l: Loop = undefined;
        try loopOf(&l, backend);
        defer l.deinit();
        const io = testing.io;
        const pair = try tcpPair(io);
        defer closePair(io, pair);
        // A read that waited registers the socket, so what a write says of
        // the room left is kept.
        var buffer: [8]u8 = undefined;
        var data: [1][]u8 = .{&buffer};
        var read: Loop.Op = .{ .backend = .{ .kind = .{ .io = .{ .net_read = .{ .socket_handle = pair[0].socket.handle, .data = &data } } } } };
        try l.submit(&read);
        try testing.expectEqual(@as(u32, 0), try l.run(.nowait));
        try writeAll(io, pair[1], "go");
        try finish(&l, &read);
        try testing.expectEqual(@as(usize, 2), (try (try read.backend.result.io).net_read).data_len);
        const pieces: [Io.Threaded.max_iovecs_len + 1][]const u8 = @splat("x");
        for (0..3) |_| try testing.expectEqual(@as(usize, Io.Threaded.max_iovecs_len), try writeNow(&l, pair[0].socket.handle, &pieces, 1));
        for (0..3) |_| try testing.expectEqual(@as(usize, Io.Threaded.max_iovecs_len * Io.Threaded.splat_buffer_size), try writeNow(&l, pair[0].socket.handle, &.{" "}, 4096));
    }
}

test "a read into more buffers than a call fills leaves the rest to the next read" {
    for (readiness) |backend| {
        var l: Loop = undefined;
        try loopOf(&l, backend);
        defer l.deinit();
        const io = testing.io;
        const pair = try tcpPair(io);
        defer closePair(io, pair);
        const pieces = Io.Threaded.max_iovecs_len;
        var bytes: [pieces + 1]u8 = undefined;
        var data: [bytes.len][]u8 = undefined;
        for (&data, 0..) |*d, i| d.* = bytes[i..][0..1];
        var read: Loop.Op = .{ .backend = .{ .kind = .{ .io = .{ .net_read = .{ .socket_handle = pair[0].socket.handle, .data = &data } } } } };
        try l.submit(&read);
        try testing.expectEqual(@as(u32, 0), try l.run(.nowait));
        try writeAll(io, pair[1], "0123456789");
        try finish(&l, &read);
        try testing.expectEqual(@as(usize, pieces), (try (try read.backend.result.io).net_read).data_len);
        try testing.expectEqualStrings("01234567", bytes[0..pieces]);
        try testing.expectEqual(@as(usize, 10 - pieces), try readNext(&l, pair[0].socket.handle, &data));
        try testing.expectEqualStrings("89", bytes[0 .. 10 - pieces]);
    }
}

test "a read stopped by urgent data leaves the bytes behind it to the next read" {
    for (readiness) |backend| {
        var l: Loop = undefined;
        try loopOf(&l, backend);
        defer l.deinit();
        const io = testing.io;
        const pair = try tcpPair(io);
        defer closePair(io, pair);
        var buffer: [16]u8 = undefined;
        var data: [1][]u8 = .{&buffer};
        var read: Loop.Op = .{ .backend = .{ .kind = .{ .io = .{ .net_read = .{ .socket_handle = pair[0].socket.handle, .data = &data } } } } };
        try l.submit(&read);
        try testing.expectEqual(@as(u32, 0), try l.run(.nowait));
        // All of it there before the loop looks: one event for it all.
        try writeAll(io, pair[1], "ab");
        try sendOutOfBand(pair[1].socket.handle);
        try writeAll(io, pair[1], "cd");
        try finish(&l, &read);
        try testing.expectEqualStrings("ab", buffer[0..(try (try read.backend.result.io).net_read).data_len]);
        try testing.expectEqualStrings("cd", buffer[0..try readNext(&l, pair[0].socket.handle, &data)]);
    }
}

test "a read stopped where urgent data was leaves the bytes behind it, with the next urgent byte waited for" {
    // The backend with a filter for urgent data and no count of bytes.
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    var l: Loop = undefined;
    try loopOf(&l, .epoll);
    defer l.deinit();
    const io = testing.io;
    const pair = try tcpPair(io);
    defer closePair(io, pair);
    const socket = pair[0].socket.handle;
    var urgent: Loop.Op = .{ .backend = .{ .kind = .{ .wait = .{ .priority = socket } } } };
    try l.submit(&urgent);
    try testing.expectEqual(@as(u32, 0), try l.run(.nowait));
    try writeAll(io, pair[1], "ab");
    try sendOutOfBand(pair[1].socket.handle);
    try writeAll(io, pair[1], "cd");
    try finish(&l, &urgent);
    try urgent.backend.result.wait;
    var byte: [1]u8 = undefined;
    try testing.expectEqual(posix.E.SUCCESS, posix.errno(posix.system.recvfrom(socket, &byte, 1, posix.MSG.OOB, null, null)));
    // The next urgent byte is waited for; the last one's mark is still in
    // the stream.
    try l.submit(&urgent);
    defer {
        l.cancel(&urgent);
        _ = l.run(.nowait) catch unreachable; // unreachable: cancelling this registered wait needs no allocation
        var out: [1]*Loop.Op = undefined;
        _ = l.reap(&out);
    }
    try testing.expectEqual(@as(u32, 0), try l.run(.nowait));
    var buffer: [16]u8 = undefined;
    var data: [1][]u8 = .{&buffer};
    try testing.expectEqualStrings("ab", buffer[0..try readNext(&l, socket, &data)]);
    try testing.expectEqualStrings("cd", buffer[0..try readNext(&l, socket, &data)]);
}

test "closing a descriptor leaves what waits on every other alone" {
    // Descriptors are handles there, not numbers.
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    for (readiness) |backend| {
        var l: Loop = undefined;
        try loopOf(&l, backend);
        defer l.deinit();
        const io = testing.io;
        const pair = try tcpPair(io);
        defer closePair(io, pair);
        const socket = pair[0].socket.handle;
        var buffer: [8]u8 = undefined;
        var data: [1][]u8 = .{&buffer};
        var read: Loop.Op = .{ .backend = .{ .kind = .{ .io = .{ .net_read = .{ .socket_handle = socket, .data = &data } } } } };
        try l.submit(&read);
        try testing.expectEqual(@as(u32, 0), try l.run(.nowait));
        // Numbers far above the socket's, equal to it in their low bits.
        for ([_]posix.fd_t{ 1 << 12, 1 << 16, 1 << 20 }) |apart| Loop.closing(socket + apart);
        // A wait looks the socket's record up again.
        var writable: Loop.Op = .{ .backend = .{ .kind = .{ .wait = .{ .writable = socket } } } };
        try l.submit(&writable);
        const deadline = Io.Clock.Timestamp.now(io, .awake).addDuration(.{ .raw = .fromSeconds(2), .clock = .awake });
        try testing.expectEqual(@as(u32, 1), try l.run(.{ .within = deadline }));
        var out: [2]*Loop.Op = undefined;
        const done = l.reap(&out);
        try testing.expectEqual(@as(usize, 1), done.len);
        try testing.expectEqual(&writable, done[0]);
        try writable.backend.result.wait;
        try writeAll(io, pair[1], "here");
        try finish(&l, &read);
        try testing.expectEqual(@as(usize, 4), (try (try read.backend.result.io).net_read).data_len);
    }
}

test "r6: refused IPv6 connect followed by IPv4 reuses readiness" {
    const timed = @import("reactor.zig").net;
    for (readiness) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 0);
        defer r.deinit();
        const io = r.io();
        const any: net.IpAddress = .{ .ip4 = .loopback(0) };
        var server = try any.listen(io, .{ .reuse_address = true });
        defer server.deinit(io);
        const refused: net.IpAddress = .{ .ip6 = .loopback(server.socket.address.getPort()) };
        const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } };
        try testing.expectError(error.ConnectionRefused, timed.connect(io, &refused, .{ .timeout = timeout }));
        var connected = try timed.connect(io, &server.socket.address, .{ .timeout = timeout });
        defer connected.stream.deinit(io);
    }
}

/// A wait on `w` that ends ready, with nothing else to wait for.
fn expectReady(l: *Loop, w: Loop.Waitable) !void {
    var o: Loop.Op = .{ .backend = .{ .kind = .{ .wait = w } } };
    if (!try l.start(&o)) {
        _ = try l.run(.nowait);
        var out: [1]*Loop.Op = undefined;
        try testing.expectEqual(@as(usize, 1), l.reap(&out).len);
    }
    try o.backend.result.wait;
}

test "a wait on a descriptor that is not open is ready, as a poll says, and does not panic" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    for (all) |backend| {
        var l: Loop = undefined;
        try loopOf(&l, backend);
        defer l.deinit();
        // A number no descriptor has, and one that was closed.
        try expectReady(&l, .{ .readable = -1 });
        try expectReady(&l, .{ .writable = -1 });
        const pair = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
        _ = posix.system.close(pair[1]);
        _ = posix.system.close(pair[0]);
        try expectReady(&l, .{ .readable = pair[0] });
        try expectReady(&l, .{ .writable = pair[1] });
    }
}

test "a stream read or write on a descriptor that is not open reports it, as Threaded does" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    for (all) |backend| {
        var l: Loop = undefined;
        try loopOf(&l, backend);
        defer l.deinit();
        var buffer: [8]u8 = undefined;
        var data: [1][]u8 = .{&buffer};
        // In blocking mode a call is made only once the descriptor is ready.
        const file: Io.File = .{ .handle = -1, .flags = .{ .nonblocking = false } };
        var read: Loop.Op = .{ .backend = .{ .kind = .{ .io = .{ .file_read_streaming = .{ .file = file, .data = &data } } } } };
        if (!try l.start(&read)) {
            _ = try l.run(.nowait);
            var out: [1]*Loop.Op = undefined;
            _ = l.reap(&out);
        }
        try testing.expectError(error.NotOpenForReading, (try read.backend.result.io).file_read_streaming);
        const bytes: []const []const u8 = &.{"x"};
        var write: Loop.Op = .{ .backend = .{ .kind = .{ .io = .{ .file_write_streaming = .{ .file = file, .header = &.{}, .data = bytes, .splat = 1 } } } } };
        if (!try l.start(&write)) {
            _ = try l.run(.nowait);
            var out: [1]*Loop.Op = undefined;
            _ = l.reap(&out);
        }
        try testing.expectError(error.NotOpenForWriting, (try write.backend.result.io).file_write_streaming);
    }
}

test "a wait on a descriptor waited on before and closed since is ready, its number nobody's or a regular file's" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    for (all) |backend| {
        var l: Loop = undefined;
        try loopOf(&l, backend);
        defer l.deinit();
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const file = try tmp.dir.createFile(io, "waited.bin", .{ .read = true });
        defer file.close(io);
        // Something ahead of its offset, or kqueue finds nothing to read.
        try file.writePositionalAll(io, "x", 0);
        for ([_]bool{ false, true }) |reopened| {
            const pipe = try Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
            defer _ = posix.system.close(pipe[1]);
            _ = posix.system.write(pipe[1], "x", 1);
            try expectReady(&l, .{ .readable = pipe[0] });
            // As its holder may close it, with nothing said to the loop.
            if (reopened) {
                try testing.expectEqual(posix.E.SUCCESS, posix.errno(posix.system.dup2(file.handle, pipe[0])));
            } else _ = posix.system.close(pipe[0]);
            defer if (reopened) {
                _ = posix.system.close(pipe[0]);
            };
            try expectReady(&l, .{ .readable = pipe[0] });
        }
    }
}

test "a wait on a descriptor that is not open is ready on a runtime and on Threaded" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    try reactor.wait(testing.io, .{ .readable = -1 }, .none);
    try reactor.wait(testing.io, .{ .writable = -1 }, .none);
    for (all) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 0);
        defer r.deinit();
        try reactor.wait(r.io(), .{ .readable = -1 }, .none);
        try reactor.wait(r.io(), .{ .writable = -1 }, .none);
        // Another member not ready: the one that is not open is the first.
        const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
        defer for (pipe) |fd| {
            _ = posix.system.close(fd);
        };
        try testing.expectEqual(@as(usize, 1), try reactor.waitAny(r.io(), &.{ .{ .readable = pipe[0] }, .{ .readable = -1 } }, .none));
    }
}

test "a readiness poller refuses a number no descriptor has instead of failing on it" {
    inline for (.{ kqueue_poller, epoll_poller }) |Poller| {
        if (!@hasDecl(Poller, "name")) continue;
        if (comptime !isThisSystems(Poller.name)) continue;
        var poller = Poller.init() catch return error.SkipZigTest;
        defer poller.deinit();
        try testing.expectError(error.Unpollable, poller.register(-1, 1, .{}, .read));
        try testing.expectError(error.Unpollable, poller.register(-1, 1, .{}, .write));
        // Nothing was queued or registered for it.
        poller.deregister(-1, .{}, .open);
    }
}

fn isThisSystems(comptime name: []const u8) bool {
    return for (readiness) |b| {
        if (std.mem.eql(u8, @tagName(b), name)) break true;
    } else false;
}

fn waitPriority(io: Io, handle: net.Socket.Handle, timeout: Io.Timeout) reactor.WaitError!void {
    return reactor.wait(io, .{ .priority = handle }, timeout);
}

fn sendOutOfBand(handle: net.Socket.Handle) !void {
    const byte = "!";
    const rc = posix.system.sendto(handle, byte, 1, posix.MSG.OOB, null, 0);
    try testing.expectEqual(posix.E.SUCCESS, posix.errno(rc));
}

fn within(n: i64) Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(n), .clock = .awake } };
}

/// A connected pair that closes as `Loop` wants descriptors closed.
fn closePair(io: Io, pair: [2]net.Stream) void {
    for (pair) |stream| {
        Loop.closing(stream.socket.handle);
        stream.close(io);
    }
}

/// A priority wait on `io` ends for urgent data and for nothing else.
fn expectPriorityWait(io: Io) !void {
    const pair = try tcpPair(io);
    defer closePair(io, pair);
    const watched = pair[0].socket.handle;
    var nothing = try io.concurrent(waitPriority, .{ io, watched, within(30) });
    try testing.expectError(error.Timeout, nothing.await(io));
    // Plain data makes the descriptor readable, not urgent.
    var writer = pair[1].writer(io, &.{});
    try writer.interface.writeAll("plain");
    try writer.interface.flush();
    var plain = try io.concurrent(waitPriority, .{ io, watched, within(30) });
    try testing.expectError(error.Timeout, plain.await(io));
    // Urgent data arriving while a task waits ends the wait.
    var urgent = try io.concurrent(waitPriority, .{ io, watched, within(5000) });
    try io.sleep(.fromMilliseconds(5), .awake);
    try sendOutOfBand(pair[1].socket.handle);
    try urgent.await(io);
    // A cancel ends a wait that has nothing to report.
    const quiet = try tcpPair(io);
    defer closePair(io, quiet);
    var canceled = try io.concurrent(waitPriority, .{ io, quiet[0].socket.handle, .none });
    try io.sleep(.fromMilliseconds(5), .awake);
    try testing.expectError(error.Canceled, canceled.cancel(io));
}

test "a priority wait ends for urgent data only, on a runtime of each backend" {
    if (!wait_ext.has_priority) return error.SkipZigTest;
    for (all) |backend| {
        for ([_]u16{ 0, 2 }) |workers| {
            var r: Runtime = undefined;
            try runtime(&r, backend, workers);
            defer r.deinit();
            try expectPriorityWait(r.io());
        }
    }
}

test "a priority wait on Threaded ends for urgent data only" {
    if (!wait_ext.has_priority) return error.SkipZigTest;
    const io = testing.io;
    const pair = try tcpPair(io);
    defer pair[0].close(io);
    defer pair[1].close(io);
    const watched = pair[0].socket.handle;
    try testing.expectError(error.Timeout, reactor.wait(io, .{ .priority = watched }, within(30)));
    var writer = pair[1].writer(io, &.{});
    try writer.interface.writeAll("plain");
    try writer.interface.flush();
    try testing.expectError(error.Timeout, reactor.wait(io, .{ .priority = watched }, within(30)));
    try sendOutOfBand(pair[1].socket.handle);
    try reactor.wait(io, .{ .priority = watched }, within(5000));
}

test "a priority wait is unsupported where poll cannot report one" {
    if (wait_ext.has_priority) return error.SkipZigTest;
    const io = testing.io;
    const pair = try tcpPair(io);
    defer pair[0].close(io);
    defer pair[1].close(io);
    const watched: Io.File.Handle = pair[0].socket.handle;
    try testing.expectError(error.Unsupported, reactor.wait(io, .{ .priority = watched }, .none));
    // Among other members, and when it would have to look only.
    try testing.expectError(error.Unsupported, reactor.waitAny(io, &.{ .{ .readable = watched }, .{ .priority = watched } }, within(0)));
    for (all) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 0);
        defer r.deinit();
        var task = try r.io().concurrent(waitPriority, .{ r.io(), pair[0].socket.handle, .none });
        try testing.expectError(error.Unsupported, task.await(r.io()));
    }
}

test "a priority wait on the loop alone is a readiness operation where the kernel has a filter for it" {
    for (all) |backend| {
        var l: Loop = undefined;
        try loopOf(&l, backend);
        defer l.deinit();
        const io = testing.io;
        const pair = try tcpPair(io);
        defer closePair(io, pair);
        var o: Loop.Op = .{ .backend = .{ .kind = .{ .wait = .{ .priority = pair[0].socket.handle } } } };
        const done = try l.start(&o);
        if (!done) {
            // Nothing urgent yet; then the urgent byte arrives.
            try testing.expectEqual(@as(u32, 0), try l.run(.nowait));
            try sendOutOfBand(pair[1].socket.handle);
            const sys = Io.Threaded.global_single_threaded.io();
            const deadline = Io.Clock.Timestamp.now(sys, .awake).addDuration(.{ .raw = .fromSeconds(2), .clock = .awake });
            try testing.expectEqual(@as(u32, 1), try l.run(.{ .within = deadline }));
            var out: [1]*Loop.Op = undefined;
            _ = l.reap(&out);
        }
        if (backend == .kqueue or !wait_ext.has_priority) {
            try testing.expectError(error.Unsupported, o.backend.result.wait);
        } else {
            try o.backend.result.wait;
        }
    }
}

test "a receiver that filled its buffer reads the next without waiting" {
    for (readiness) |backend| {
        var r: Runtime = undefined;
        try runtime(&r, backend, 0);
        defer r.deinit();
        const io = r.io();
        const pair = try tcpPair(io);
        defer for (pair) |stream| stream.close(io);
        var pool: reactor.net.Receiver.Pool = try .init(testing.allocator, io, .{ .buffer_len = .fromRaw(256), .buffers = 1 });
        defer pool.deinit(testing.allocator, io);
        var receiver: reactor.net.Receiver = .init(io, &pool, pair[0].socket.handle);
        defer receiver.deinit(io);
        const buffers = 16;
        var out: [64]u8 = undefined;
        var writer = pair[1].writer(io, &out);
        const sent: [buffers * 256]u8 = @splat('r');
        try writer.interface.writeAll(&sent);
        try writer.interface.flush();
        // Loopback delivers in pieces; the first read waits for one.
        try io.sleep(.fromMilliseconds(5), .awake);
        // The processor looks for a task once or twice for each wait.
        const before = r.core.processors[0].tick;
        var received: usize = 0;
        while (received < sent.len) received += (try receiver.next(io, within(10_000))).len;
        try testing.expect(r.core.processors[0].tick -% before < buffers);
        // With nothing queued it waits, and holds no buffer meanwhile.
        try testing.expectError(error.Timeout, receiver.next(io, within(1)));
        try testing.expect(receiver.lent == null);
        const free = pool.free.pop(pool.links);
        try testing.expect(free != null);
        pool.free.push(pool.links, free.?);
    }
}
