//! The extensions and the embedding API on io_uring itself: native waits
//! on descriptors, processes and wakes, signals, receivers, deadlines and
//! connects against the real kernel, and a host loop driving a runtime
//! through its handle. Linux only; skipped where io_uring is missing or
//! refused.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const posix = std.posix;
const IpAddress = Io.net.IpAddress;

const reactor = @import("reactor.zig");
const Runtime = reactor.Runtime;
const supported = @import("Scheduler.zig").supported;
const Scheduler = @import("Scheduler.zig");
const Task = @import("scheduler/Task.zig");
const native = @import("ext/native.zig");
const shakedown = @import("shakedown");

fn runtime(r: *Runtime, workers: u16) !void {
    if (builtin.target.os.tag != .linux or !supported) return error.SkipZigTest;
    r.init(testing.allocator, .{ .workers = workers, .max_tasks = 512, .stack_size = .fromRaw(256 << 10) }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
}

fn ms(n: i64) Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(n), .clock = .awake } };
}

fn pipe() ![2]posix.fd_t {
    return Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
}

fn closeAll(fds: []const posix.fd_t) void {
    for (fds) |fd| _ = posix.system.close(fd);
}

fn writeSoon(io: Io, fd: posix.fd_t) Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(2), .awake);
    _ = posix.system.write(fd, "x", 1);
}

test "a native wait on io_uring reports the member another task made ready" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 2);
    defer r.deinit();
    const io = r.io();
    const a = try pipe();
    defer closeAll(&a);
    const b = try pipe();
    defer closeAll(&b);
    try testing.expectError(error.Timeout, reactor.waitAny(io, &.{ .{ .readable = a[0] }, .{ .readable = b[0] } }, ms(5)));
    var writer = try io.concurrent(writeSoon, .{ io, b[1] });
    try testing.expectEqual(@as(usize, 1), try reactor.waitAny(io, &.{ .{ .readable = a[0] }, .{ .readable = b[0] } }, ms(5000)));
    try writer.await(io);
    // Native: no fallback was taken.
    const before = reactor.fallbacks();
    try reactor.wait(io, .{ .writable = a[1] }, .none);
    try testing.expectEqual(before, reactor.fallbacks());
}

fn signalFromThread(w: *reactor.Wake) void {
    var threaded: Io.Threaded = .init_single_threaded;
    threaded.io().sleep(.fromMilliseconds(5), .awake) catch return;
    w.signal();
}

fn waitWake(io: Io, w: *reactor.Wake) reactor.WaitError!void {
    return reactor.wait(io, .{ .wake = w }, .none);
}

test "a Wake from a thread outside the runtime ends a task's native wait; a cancel ends another" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    var wake = try reactor.Wake.init(io);
    defer wake.deinit(io);
    const thread = try std.Thread.spawn(.{}, signalFromThread, .{&wake});
    defer thread.join();
    try reactor.wait(io, .{ .wake = &wake }, ms(5000));
    var waiting = try io.concurrent(waitWake, .{ io, &wake });
    try io.sleep(.fromMilliseconds(2), .awake);
    try testing.expectError(error.Canceled, waiting.cancel(io));
}

test "a process is waited for on its pidfd in the loop, and a child's own wait reaps it there" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    var child = try std.process.spawn(io, .{ .argv = &.{ "sleep", "0.05" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    var p = try reactor.Process.open(io, child.id.?);
    defer p.close(io);
    try reactor.wait(io, .{ .process = &p }, ms(10_000));
    const wait_lane = r.stats().lanes[@backingInt(Runtime.Lane.wait)];
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
    // The child's wait took no lane thread.
    try testing.expectEqual(wait_lane.running, r.stats().lanes[@backingInt(Runtime.Lane.wait)].running);
}

test "a signal is delivered to a runtime task waiting for it" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    var s = try reactor.Signals.start(io, &.{.user1});
    defer s.stop(io);
    try posix.raise(.USR1);
    try testing.expectEqual(reactor.Signals.Signal.user1, try s.next(io, ms(5000)));
}

/// A connected loopback TCP pair.
fn tcpPair(io: Io) ![2]Io.net.Stream {
    const address: IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var connecting = try io.concurrent(reactor.net.connect, .{ io, &server.socket.address, .{ .timeout = ms(5000) } });
    const accepted = try server.accept(io);
    var connected = try connecting.await(io);
    var stream: Io.net.Stream = undefined;
    connected.stream.take(&stream);
    return .{ accepted, stream };
}

test "a receiver on io_uring reads into the pool once the socket is readable" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    const pair = try tcpPair(io);
    defer for (pair) |s| s.close(io);
    var pool: reactor.net.Receiver.Pool = try .init(testing.allocator, io, .{ .buffer_len = .fromRaw(64), .buffers = 2 });
    defer pool.deinit(testing.allocator, io);
    var receiver: reactor.net.Receiver = .init(io, &pool, pair[0].socket.handle);
    defer receiver.deinit(io);
    try testing.expectError(error.Timeout, receiver.next(io, ms(5)));
    var out: [16]u8 = undefined;
    var writer = pair[1].writer(io, &out);
    try writer.interface.writeAll("ring");
    try writer.interface.flush();
    try testing.expectEqualStrings("ring", try receiver.next(io, ms(5000)));
}

test "native provided buffers survive a receive timeout and return after detach" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 0);
    defer r.deinit();
    const io = r.io();
    const pair = try tcpPair(io);
    defer for (pair) |stream| stream.close(io);
    var pool: reactor.net.Receiver.Pool = try .init(testing.allocator, io, .{ .buffer_len = .fromRaw(64), .buffers = 2 });
    defer pool.deinit(testing.allocator, io);
    if (pool.groups == null) return error.SkipZigTest;
    var receiver: reactor.net.Receiver = .init(io, &pool, pair[0].socket.handle);
    defer receiver.deinit(io);
    try testing.expectError(error.Timeout, receiver.next(io, ms(1)));
    var out: [16]u8 = undefined;
    var writer = pair[1].writer(io, &out);
    try writer.interface.writeAll("provided");
    try writer.interface.flush();
    const bytes = try receiver.next(io, ms(5000));
    try testing.expectEqualStrings("provided", bytes);
    try testing.expect(receiver.native_state != null);
    receiver.release(bytes);
}

/// What a thread outside the runtime received, or why it did not.
const Outside = struct {
    io: Io,
    receiver: *reactor.net.Receiver,
    text: [16]u8 = undefined,
    first: reactor.net.Receiver.NextError!usize = 0,
    second: reactor.net.Receiver.NextError!usize = 0,

    fn run(o: *Outside) void {
        o.first = o.next(ms(5000));
        // Nothing more comes: its deadline ends it.
        o.second = o.next(ms(5));
    }

    fn next(o: *Outside, timeout: Io.Timeout) reactor.net.Receiver.NextError!usize {
        const bytes = try o.receiver.next(o.io, timeout);
        @memcpy(o.text[0..bytes.len], bytes);
        return bytes.len;
    }
};

test "a thread outside the runtime receives through a pool its rings fill, and its deadline ends a wait" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    const pair = try tcpPair(io);
    defer for (pair) |stream| stream.close(io);
    var pool: reactor.net.Receiver.Pool = try .init(testing.allocator, io, .{ .buffer_len = .fromRaw(16), .buffers = 4 });
    defer pool.deinit(testing.allocator, io);
    if (pool.groups == null) return error.SkipZigTest;
    var receiver: reactor.net.Receiver = .init(io, &pool, pair[0].socket.handle);
    defer receiver.deinit(io);
    try sendAll(io, pair[1], "outside");
    var outside: Outside = .{ .io = io, .receiver = &receiver };
    const thread = try std.Thread.spawn(.{}, Outside.run, .{&outside});
    thread.join();
    try testing.expectEqualStrings("outside", outside.text[0..try outside.first]);
    try testing.expectError(error.Timeout, outside.second);
}

test "a receive on io_uring names each failure as a receive made at once does" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const Receive = @import("backend/uring/Receive.zig");
    const E = std.os.linux.E;
    const Case = struct { E, reactor.net.Receiver.NextError };
    for ([_]Case{
        .{ .TIMEDOUT, error.ConnectionTimedOut },
        .{ .NETDOWN, error.NetworkDown },
        .{ .CONNRESET, error.ConnectionResetByPeer },
        .{ .PIPE, error.SocketUnconnected },
        .{ .NOTCONN, error.SocketUnconnected },
        .{ .CANCELED, error.SocketUnconnected },
        .{ .BADF, error.SocketUnconnected },
        .{ .NOBUFS, error.SystemResources },
        .{ .ACCES, error.AccessDenied },
    }) |case| {
        const errno, const expected = case;
        const res = -@as(i32, @backingInt(errno));
        try testing.expectError(expected, Receive.came(.{ .user_data = 0, .res = res, .flags = 0 }));
    }
    try testing.expectEqual(@as(usize, 5), try Receive.came(.{ .user_data = 0, .res = 5, .flags = 0 }));
}

fn sendAll(io: Io, stream: Io.net.Stream, bytes: []const u8) !void {
    var out: [16]u8 = undefined;
    var writer = stream.writer(io, &out);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

test "a receiver nobody reads takes none of the pool's buffers, however much its peer sends" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 0);
    defer r.deinit();
    const io = r.io();
    const flooded = try tcpPair(io);
    defer for (flooded) |stream| stream.close(io);
    const quiet = try tcpPair(io);
    defer for (quiet) |stream| stream.close(io);
    var pool: reactor.net.Receiver.Pool = try .init(testing.allocator, io, .{ .buffer_len = .fromRaw(64), .buffers = 8 });
    defer pool.deinit(testing.allocator, io);
    if (pool.groups == null) return error.SkipZigTest;
    var unread: reactor.net.Receiver = .init(io, &pool, flooded[0].socket.handle);
    defer unread.deinit(io);
    var reader: reactor.net.Receiver = .init(io, &pool, quiet[0].socket.handle);
    defer reader.deinit(io);
    // Each has waited once: whatever a wait leaves behind is there.
    try testing.expectError(error.Timeout, unread.next(io, ms(1)));
    try testing.expectError(error.Timeout, reader.next(io, ms(1)));
    // Twice what the pool holds.
    try sendAll(io, flooded[1], &@as([1024]u8, @splat('f')));
    try io.sleep(.fromMilliseconds(5), .awake);
    try sendAll(io, quiet[1], "calm");
    try testing.expectEqualStrings("calm", try reader.next(io, ms(5000)));
    // What was sent waited in the socket, all of it.
    var left: usize = 1024;
    while (left > 0) {
        const bytes = try unread.next(io, ms(5000));
        try testing.expect(bytes.len <= left);
        for (bytes) |byte| try testing.expectEqual(@as(u8, 'f'), byte);
        left -= bytes.len;
    }
}

test "a receiver may be moved between receives, after one that timed out" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 0);
    defer r.deinit();
    const io = r.io();
    const pair = try tcpPair(io);
    defer for (pair) |stream| stream.close(io);
    var pool: reactor.net.Receiver.Pool = try .init(testing.allocator, io, .{ .buffer_len = .fromRaw(64), .buffers = 2 });
    defer pool.deinit(testing.allocator, io);
    if (pool.groups == null) return error.SkipZigTest;
    var places: [2]reactor.net.Receiver = .{ .init(io, &pool, pair[0].socket.handle), undefined };
    var receiver = &places[0];
    defer receiver.deinit(io);
    try testing.expectError(error.Timeout, receiver.next(io, ms(1)));
    places[1] = places[0];
    places[0] = undefined;
    receiver = &places[1];
    try sendAll(io, pair[1], "moved");
    try testing.expectEqualStrings("moved", try receiver.next(io, ms(5000)));
}

test "a reset that comes between two receives is told as one, not as the end of the stream" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    const pair = try tcpPair(io);
    defer pair[0].close(io);
    var peer_open = true;
    defer if (peer_open) pair[1].close(io);
    var pool: reactor.net.Receiver.Pool = try .init(testing.allocator, io, .{ .buffer_len = .fromRaw(64), .buffers = 4 });
    defer pool.deinit(testing.allocator, io);
    if (pool.groups == null) return error.SkipZigTest;
    var receiver: reactor.net.Receiver = .init(io, &pool, pair[0].socket.handle);
    defer receiver.deinit(io);
    try testing.expectError(error.Timeout, receiver.next(io, ms(1)));
    // Closed with bytes it never read, the peer's end resets the connection.
    try sendAll(io, pair[0], "unread");
    pair[1].close(io);
    peer_open = false;
    try io.sleep(.fromMilliseconds(5), .awake);
    try testing.expectError(error.ConnectionResetByPeer, receiver.next(io, ms(5000)));
}

test "closing a file removes an idle registration on another ring" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const Cached = struct {
        const Self = @This();
        errand: Scheduler.Errand = .{ .run = run },
        io: Io,
        fd: posix.fd_t,
        done: Io.Event = .unset,
        fn run(errand: *Scheduler.Errand, p: *Scheduler.Processor) void {
            const cached: *Self = @alignCast(@fieldParentPtr("errand", errand)); // safe: the test sends this record
            var byte: [1]u8 = undefined;
            const ring = p.loop.backend.io_uring;
            for (0..@import("backend/uring/Files.zig").earned) |_| {
                var sqe: std.os.linux.io_uring_sqe = undefined;
                sqe.prep_read(cached.fd, &byte, 0);
                ring.files.use(&ring.ring, &sqe);
            }
            cached.done.set(cached.io);
        }
    };
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "registered", .{ .read = true });
    var open = true;
    defer if (open) file.close(io);
    const ring = r.core.processors[1].loop.backend.io_uring;
    if (!ring.files.enabled) return error.SkipZigTest;
    var cached: Cached = .{ .io = io, .fd = file.handle };
    r.core.processors[1].send(&cached.errand);
    try cached.done.wait(io);
    try testing.expect(ring.files.contains(file.handle));
    file.close(io);
    open = false;
    try testing.expect(!ring.files.contains(file.handle));
}

test "a native deadline ends a read in the kernel, poisons the socket, and nothing writes the buffer after" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 0);
    defer r.deinit();
    const io = r.io();
    const pair = try tcpPair(io);
    defer for (pair) |s| s.close(io);
    var watch: reactor.net.Deadlines.Watch = .init(pair[0].socket.handle);
    var buffer: [16]u8 = @splat(0xaa);
    var data: [1][]u8 = .{&buffer};
    const read: Io.Operation = .{ .net_read = .{ .socket_handle = pair[0].socket.handle, .data = &data } };
    const at = Io.Clock.awake.now(io).addDuration(.fromMilliseconds(5));
    try testing.expectError(error.Timeout, reactor.net.Deadlines.operate(io, &watch, read, .{ .clock = .awake, .raw = at }));
    @memset(&buffer, 0xdd);
    var send: [1][]const u8 = .{"late"};
    const sent = (try io.operate(.{ .net_write = .{ .socket_handle = pair[1].socket.handle, .data = &send } })).net_write;
    // The peer was aborted: the write may be refused. Either way nothing
    // may reach the buffer.
    if (sent) |_| {} else |_| {}
    try io.sleep(.fromMilliseconds(5), .awake);
    for (buffer) |byte| try testing.expectEqual(@as(u8, 0xdd), byte);
    try testing.expectError(error.Timeout, reactor.net.Deadlines.operate(io, &watch, read, .{ .clock = .awake, .raw = at.addDuration(.fromSeconds(60)) }));
}

test "resolve on a runtime is bounded inline; blocking runs on a lane" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    var storage: [4]IpAddress = undefined;
    const found = try reactor.net.resolve(io, "localhost", 80, .{}, &storage);
    try testing.expect(found.len >= 1);
    try testing.expectEqual(@as(u16, 80), found[0].getPort());
    const before = r.stats().lanes[@backingInt(Runtime.Lane.sync)].@"inline";
    try testing.expectEqual(@as(u32, 10), try reactor.blocking(io, .sync, double, .{5}));
    try testing.expectEqual(before, r.stats().lanes[@backingInt(Runtime.Lane.sync)].@"inline");
}

fn double(x: u32) u32 {
    return 2 * x;
}

// Embedding: a host that owns its loop.

fn slowCall() u32 {
    Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(20), .awake) catch return 0;
    return 7;
}

fn laneTask(io: Io, done: *std.atomic.Value(bool)) void {
    const result = reactor.blocking(io, .general, slowCall, .{}) catch @panic("test lane unexpectedly refused");
    std.debug.assert(result == 7);
    done.store(true, .release);
}

test "a host waiting on the runtime's handle is woken when a lane call ends" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 0);
    defer r.deinit();
    const io = r.io();
    const handle = try r.backendHandle();
    var done: std.atomic.Value(bool) = .init(false);
    var task = try io.concurrent(laneTask, .{ io, &done });
    const start = Io.Clock.awake.now(io);
    // The host's own loop: wait on the handle as long as the runtime says,
    // then run what is ready.
    while (!done.load(.acquire)) {
        const wait_ms: i32 = if (r.nextTimeout()) |t| @intCast(@divTrunc(t.nanoseconds, std.time.ns_per_ms)) else 5000;
        var fds = [1]posix.pollfd{.{ .fd = handle, .events = posix.POLL.IN, .revents = 0 }};
        _ = try posix.poll(&fds, wait_ms);
        r.run(.nowait);
    }
    task.await(io);
    // Woken by the lane's completion, not by the host's own timeout.
    try testing.expect(start.durationTo(Io.Clock.awake.now(io)).nanoseconds < 2 * std.time.ns_per_s);
}

/// User threads only: io_uring can create PF_IO_WORKER kernel threads.
/// The flag is defined in Linux's include/linux/sched.h.
const ThreadSnapshot = struct {
    ids: [256]u32 = undefined,
    len: usize = 0,
};

fn threadSnapshot() !ThreadSnapshot {
    var buffer: [4096]u8 = undefined;
    const io = Io.Threaded.global_single_threaded.io();
    const dir = try Io.Dir.openDirAbsolute(io, "/proc/self/task", .{ .iterate = true });
    defer dir.close(io);
    var iterator = dir.iterate();
    var snapshot: ThreadSnapshot = .{};
    while (try iterator.next(io)) |entry| {
        var path: [64]u8 = undefined;
        const name = try std.mem.print(&path, "{s}/stat", .{entry.name});
        const text = dir.readFile(io, name, &buffer) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        const end = std.mem.findScalarLast(u8, text, ')') orelse return error.NoThreadCount;
        var fields = std.mem.tokenizeScalar(u8, text[end + 1 ..], ' ');
        for (0..6) |_| _ = fields.next() orelse return error.NoThreadCount;
        const flags = try std.fmt.parseInt(u64, fields.next() orelse return error.NoThreadCount, 10);
        if (flags & 0x10 != 0) continue;
        if (snapshot.len == snapshot.ids.len) return error.TooManyThreads;
        snapshot.ids[snapshot.len] = try std.fmt.parseInt(u32, entry.name, 10);
        snapshot.len += 1;
    }
    return snapshot;
}

fn conformance(io: Io, failure: *shakedown.conformance.Failure, done: *std.atomic.Value(bool)) anyerror!void {
    defer done.store(true, .release);
    return shakedown.conformance.run(testing.allocator, io, .{ .failure = failure });
}

test "a runtime with no thread of its own runs the conformance suite in 1 ms frames, and starts no thread" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    if (!supported) return error.SkipZigTest;
    const before = try threadSnapshot();
    var r: Runtime = undefined;
    r.init(testing.allocator, .{ .workers = 0, .offload = .none, .max_tasks = 512, .stack_size = .fromRaw(256 << 10) }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    defer r.deinit();
    const io = r.io();
    var failure: shakedown.conformance.Failure = undefined;
    var done: std.atomic.Value(bool) = .init(false);
    var suite = try io.concurrent(conformance, .{ io, &failure, &done });
    defer _ = suite.cancel(io) catch {};
    // The host's frames: a millisecond of the runtime's time each.
    var frames: usize = 0;
    while (!done.load(.acquire)) : (frames += 1) {
        r.run(.{ .until = Io.Clock.Timestamp.now(io, .awake).addDuration(.{ .raw = .fromMilliseconds(1), .clock = .awake }) });
        const current = try threadSnapshot();
        // A joined helper may disappear after the baseline snapshot. A
        // count alone also misses a new thread replacing that helper.
        for (current.ids[0..current.len]) |id| try testing.expect(std.mem.findScalar(u32, before.ids[0..before.len], id) != null);
    }
    suite.await(io) catch |err| {
        std.debug.print("{s}: {t}\n", .{ failure.check, failure.err });
        return err;
    };
    try testing.expect(frames > 0);
}

fn rawNop(_: void, sqe: *std.os.linux.io_uring_sqe) void {
    sqe.prep_nop();
}

const RawRead = struct { fd: posix.fd_t, buffer: []u8 };
fn rawRead(request: RawRead, sqe: *std.os.linux.io_uring_sqe) void {
    sqe.prep_read(request.fd, request.buffer, std.math.maxInt(u64));
}

fn rawMultishot(_: void, sqe: *std.os.linux.io_uring_sqe) void {
    sqe.prep_recv(0, &.{}, 0);
    sqe.ioprio = std.os.linux.IORING_RECV_MULTISHOT;
}

test "kernel submit returns one completion and rejects a multishot lifetime" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 0);
    defer r.deinit();
    try testing.expectEqual(@as(i32, 0), try reactor.kernel.submit(r.io(), rawNop, {}, .none));
    try testing.expectError(error.Unsupported, reactor.kernel.submit(r.io(), rawMultishot, {}, .none));
}

test "kernel submit reaps a timed out read before its buffer is poisoned" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 0);
    defer r.deinit();
    const fds = try pipe();
    defer closeAll(&fds);
    var buffer: [8]u8 = undefined;
    try testing.expectError(error.Timeout, reactor.kernel.submit(r.io(), rawRead, RawRead{ .fd = fds[0], .buffer = &buffer }, ms(1)));
    @memset(&buffer, 0xa5);
    try testing.expect(posix.system.write(fds[1], "latebyte", 8) == 8);
    try r.io().sleep(.fromMilliseconds(1), .awake);
    try testing.expectEqualSlices(u8, &@as([8]u8, @splat(0xa5)), &buffer);
}

fn pendingRead(io: Io, socket: Io.net.Socket.Handle, timeout: Io.Timeout) !usize {
    var byte: [1]u8 = undefined;
    var data: [1][]u8 = .{&byte};
    const result = try io.operateTimeout(.{ .net_read = .{ .socket_handle = socket, .data = &data } }, timeout);
    return (try result.net_read).data_len;
}

test "a socket close reports EOF while unrelated reads remain pending" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 0);
    defer r.deinit();
    const io = r.io();
    const pair = try tcpPair(io);
    defer pair[0].close(io);
    var client_open = true;
    defer if (client_open) pair[1].close(io);
    const other = try tcpPair(io);
    defer for (other) |stream| stream.close(io);
    const out: [1][]const u8 = .{"x"};
    _ = try (try io.operate(.{ .net_write = .{ .socket_handle = pair[1].socket.handle, .data = &out } })).net_write;
    try testing.expectEqual(@as(usize, 1), try pendingRead(io, pair[0].socket.handle, ms(5000)));
    var peer = try io.concurrent(pendingRead, .{ io, pair[0].socket.handle, ms(100) });
    defer _ = peer.cancel(io) catch {};
    var unrelated = try io.concurrent(pendingRead, .{ io, other[0].socket.handle, Io.Timeout.none });
    defer _ = unrelated.cancel(io) catch {};
    r.run(.nowait);
    pair[1].close(io);
    client_open = false;
    try testing.expectEqual(@as(usize, 0), try peer.await(io));
}

fn acceptOnProcessor(io: Io, server: *Io.net.Server, owner: *Scheduler.Processor, done: *Io.Event) !void {
    const Move = struct {
        after: Scheduler.After = .{ .run = moveOver },
        target: *Scheduler.Processor,
        fn moveOver(after: *Scheduler.After, task: *Task) void {
            const move: *@This() = @fieldParentPtr("after", after);
            task.processor_loop = &move.target.loop;
            move.target.pushRemote(task);
        }
    };
    var move: Move = .{ .target = owner };
    const task = Scheduler.current().?;
    task.pins += 1;
    defer task.pins -= 1;
    if (Scheduler.processor() != owner) Scheduler.park(&move.after);
    const stream = try server.accept(io);
    stream.close(io);
    done.set(io);
}

test "a listener's queued connection follows a consumer on another processor" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    var server = try (IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer server.deinit(io);
    const first_client = try server.socket.address.connect(io, .{ .mode = .stream });
    defer first_client.close(io);
    const first = try server.accept(io);
    first.close(io);
    const second_client = try server.socket.address.connect(io, .{ .mode = .stream });
    defer second_client.close(io);
    try io.sleep(.fromMilliseconds(5), .awake);
    var done: Io.Event = .unset;
    const core = native.runtimeOf(io).?;
    var accepting = try io.concurrent(acceptOnProcessor, .{ io, &server, &core.processors[1], &done });
    defer _ = accepting.cancel(io) catch {};
    try done.waitTimeout(io, ms(100));
    try accepting.await(io);
}

test "a receive says which of the group's buffers it took, and alone returns from a loop waiting for a completion" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Loop = @import("Loop.zig");
    const BufferRing = @import("sys/BufferRing.zig");
    const Receive = @import("backend/uring/Receive.zig");
    const Observed = struct {
        completion: Loop.Completion = .{ .run = complete },
        count: u32 = 0,
        fn complete(completion: *Loop.Completion, _: *Loop, _: *Loop.Op) void {
            const observed: *@This() = @fieldParentPtr("completion", completion);
            observed.count += 1;
        }
    };
    var loop: Loop = undefined;
    loop.init(testing.allocator, .{ .backend = .io_uring, .max_ops = 8 }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    defer loop.deinit();
    var sockets: [2]posix.fd_t = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sockets)));
    defer closeAll(&sockets);
    const ring = loop.backend.io_uring;
    var buffers = BufferRing.init(ring.ring.fd, .fromRaw(2), .fromRaw(1)) catch |err| switch (err) {
        error.Unsupported => return error.SkipZigTest,
        else => |e| return e,
    };
    defer buffers.deinit();
    var bytes: [64]u8 = undefined;
    linux.IoUring.buf_ring_init(buffers.br);
    linux.IoUring.buf_ring_add(buffers.br, &bytes, 1, 1, 0);
    linux.IoUring.buf_ring_advance(buffers.br, 1);
    var observed: Observed = .{};
    var request: Receive = .init(sockets[0], .fromRaw(1), bytes.len);
    var op: Loop.Op = .{ .backend = .{ .kind = .{ .raw = .{ .uring = &request.raw } } }, .completion = &observed.completion };
    try loop.submit(&op);
    defer {
        loop.cancel(&op);
        while (observed.count == 0) _ = loop.run(.nowait) catch unreachable; // unreachable: this live ring accepts its cancel
    }
    try testing.expectEqual(@as(usize, 1), linux.write(sockets[1], "x", 1));
    const until = Io.Clock.Timestamp.now(Scheduler.system(), .awake).addDuration(.{ .raw = .fromMilliseconds(500), .clock = .awake });
    const delivered = try loop.run(.{ .within = until });
    try testing.expectEqual(@as(u32, 1), observed.count);
    try testing.expectEqual(@as(u32, 1), delivered);
    const answer = op.backend.state.uring.primary;
    try testing.expectEqual(@as(i32, 1), answer.res);
    try testing.expectEqual(@as(?u32, 1), Receive.picked(answer));
    try testing.expectEqual(@as(u8, 'x'), bytes[0]);
}

test "a batch's receive canceled once its readiness is posted ends canceled, though another reader took the datagram" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Loop = @import("Loop.zig");
    const loop_internal = @import("loop/internal.zig");
    const pending = @import("backend/pending.zig");
    const Taken = struct {
        canceled: u32 = 0,
        results: u32 = 0,
        fn take(context: *anyopaque, _: pending.Token, outcome: pending.Outcome) void {
            const taken: *@This() = @ptrCast(@alignCast(context)); // safe: the sink's own context
            if (outcome == .canceled) taken.canceled += 1 else taken.results += 1;
        }
    };
    // Without deferred completions the kernel posts them at any system call;
    // with them, at one that asks. Either way the wait below asks.
    for ([_]bool{ false, true }) |off| {
        var loop: Loop = undefined;
        loop.init(testing.allocator, .{ .backend = .io_uring, .max_ops = 8, .uring_off = .{ .defer_taskrun = off } }) catch |err| switch (err) {
            error.BackendUnavailable => return error.SkipZigTest,
            else => |e| return e,
        };
        defer loop.deinit();
        var taken: Taken = .{};
        loop_internal.setBatchSink(&loop, .{ .context = &taken, .complete = Taken.take });
        var sockets: [2]posix.fd_t = undefined;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0, &sockets)));
        defer closeAll(&sockets);
        var bytes: [8]u8 = undefined;
        var messages: [1]Io.net.IncomingMessage = .{.init};
        const receive: Io.Operation = .{ .net_receive = .{ .socket_handle = sockets[0], .message_buffer = &messages, .data_buffer = &bytes, .flags = .{} } };
        var storage: [1]Io.Operation.Storage = undefined;
        var batch: Io.Batch = .init(&storage);
        storage[0] = .{ .pending = .{ .node = .{ .prev = .none, .next = .none }, .tag = .net_receive, .userdata = undefined } };
        pending.pack(&storage[0].pending, receive);
        const token: pending.Token = .of(&batch, 0);
        try testing.expect(try loop_internal.submitPending(&loop, token, receive) == null);
        _ = try loop.run(.nowait);
        // The datagram comes, its readiness is posted and not taken, and
        // another reader takes the datagram.
        try testing.expectEqual(@as(usize, 1), linux.write(sockets[1], "x", 1));
        const ring = &loop.backend.io_uring.ring;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.syscall6(.io_uring_enter, @as(u32, @bitCast(ring.fd)), 0, 1, linux.IORING_ENTER_GETEVENTS, 0, 0)));
        try testing.expect(ring.cq_ready() > 0);
        var other: [8]u8 = undefined;
        try testing.expectEqual(@as(usize, 1), linux.read(sockets[0], &other, other.len));
        loop_internal.cancelPending(&loop, token);
        for (0..4) |_| _ = try loop.run(.nowait);
        try testing.expectEqual(@as(u32, 1), taken.canceled);
        try testing.expectEqual(@as(u32, 0), taken.results);
        try testing.expectEqual(@as(u32, 0), loop.in_flight);
    }
}

test "a cancel of one of many operations the ring holds for a batch ends that one alone" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Loop = @import("Loop.zig");
    const loop_internal = @import("loop/internal.zig");
    const pending = @import("backend/pending.zig");
    const count = 32;
    const Ended = struct {
        canceled: [count]bool = @splat(false),
        others: u32 = 0,
        fn take(context: *anyopaque, token: pending.Token, outcome: pending.Outcome) void {
            const ended: *@This() = @ptrCast(@alignCast(context)); // safe: the sink's own context
            if (outcome == .canceled) ended.canceled[token.index()] = true else ended.others += 1;
        }
    };
    var loop: Loop = undefined;
    loop.init(testing.allocator, .{ .backend = .io_uring, .max_ops = count }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    defer loop.deinit();
    var ended: Ended = .{};
    loop_internal.setBatchSink(&loop, .{ .context = &ended, .complete = Ended.take });
    var sockets: [2]posix.fd_t = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sockets)));
    defer closeAll(&sockets);
    var bytes: [count][1]u8 = undefined;
    var data: [count][1][]u8 = undefined;
    var storage: [count]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    for (&storage, &data, &bytes, 0..) |*entry, *d, *byte, i| {
        d.* = .{byte};
        const read: Io.Operation = .{ .net_read = .{ .socket_handle = sockets[0], .data = d } };
        entry.* = .{ .pending = .{ .node = .{ .prev = .none, .next = .none }, .tag = .net_read, .userdata = undefined } };
        pending.pack(&entry.pending, read);
        try testing.expect(try loop_internal.submitPending(&loop, .of(&batch, @intCast(i)), read) == null);
    }
    _ = try loop.run(.nowait);
    // The odd ones first, then the rest.
    for ([_]usize{ 1, 0 }) |from| {
        var i = from;
        while (i < count) : (i += 2) loop_internal.cancelPending(&loop, .of(&batch, @intCast(i)));
        while (loop.in_flight > from * count / 2) _ = try loop.run(.once);
        for (ended.canceled, 0..) |canceled, at| try testing.expectEqual(from == 0 or at % 2 == 1, canceled);
    }
    try testing.expectEqual(@as(u32, 0), ended.others);
}

test "a ring whose table is full closes a descriptor at once" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const Loop = @import("Loop.zig");
    var loop: Loop = undefined;
    loop.init(testing.allocator, .{ .backend = .io_uring, .max_ops = 8 }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    defer loop.deinit();
    const fds = try pipe();
    defer closeAll(fds[1..]);
    const ring = loop.backend.io_uring;
    const keys = try testing.allocator.alloc(u64, ring.targets.slots.len);
    defer testing.allocator.free(keys);
    var taken: usize = 0;
    defer for (keys[0..taken]) |key| ring.release(key);
    while (ring.register(.message, .{ .message = ring })) |key| : (taken += 1) keys[taken] = key;
    var op: Loop.Op = .{ .backend = .{ .kind = .{ .close = fds[0] } } };
    try testing.expect(try loop.start(&op));
    try testing.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(fds[0], linux.F.GETFD, 0)));
    try testing.expectEqual(@as(u32, 0), loop.in_flight);
}

test "provided buffer pools register while the workers adopt their rings" {
    if (builtin.target.os.tag != .linux or !supported) return error.SkipZigTest;
    for (0..16) |_| {
        var r: Runtime = undefined;
        r.init(testing.allocator, .{ .workers = 3, .max_tasks = 8 }) catch |err| switch (err) {
            error.BackendUnavailable => return error.SkipZigTest,
            else => |e| return e,
        };
        defer r.deinit();
        const io = r.io();
        var first = try reactor.net.Receiver.Pool.init(testing.allocator, io, .{ .buffers = 8, .buffer_len = .fromRaw(64) });
        defer first.deinit(testing.allocator, io);
        var second = try reactor.net.Receiver.Pool.init(testing.allocator, io, .{ .buffers = 8, .buffer_len = .fromRaw(64) });
        defer second.deinit(testing.allocator, io);
        if (second.groups == null) return error.SkipZigTest;
        try testing.expect(first.groups != null);
        try testing.expectEqual(@as(usize, 4), second.groups.?.items.len);
    }
}

test "a completion whose key names nothing of the ring's is refused, counted, and never followed" {
    if (builtin.target.os.tag != .linux or !supported) return error.SkipZigTest;
    const Loop = @import("Loop.zig");
    const Uring = @import("backend/Uring.zig");
    const op = @import("backend/op.zig");
    var loop: Loop = undefined;
    loop.init(testing.allocator, .{ .backend = .io_uring, .max_ops = 8 }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    defer loop.deinit();
    const ring = loop.backend.io_uring;
    // A sink that a refused completion never reaches.
    const Unreached = struct {
        pub fn complete(_: @This(), _: *op.Op) void {
            @panic("a forged completion reached its operation");
        }
        pub fn completePending(_: @This(), _: anytype, _: anytype) void {
            @panic("a forged completion reached a batch");
        }
        pub fn notified(_: @This()) void {
            @panic("a forged completion woke the loop");
        }
    };
    const forged = [_]Uring.Key{
        // A slot the table has, under a generation it never gave.
        .{ .tag = .op, .generation = 7, .index = 3 },
        // A slot past the table's end.
        .{ .tag = .listener, .generation = 1, .index = 1_000_000 },
        .{ .tag = .message, .generation = 2, .index = 0 },
        .{ .tag = .auxiliary, .generation = 5, .index = 1 },
    };
    const before = ring.targets.stale;
    for (forged) |key| ring.complete(.{ .user_data = @bitCast(key), .res = 0, .flags = 0 }, Unreached{});
    try testing.expectEqual(before + forged.len, ring.targets.stale);
}

/// A loop on io_uring by itself, and the answer the kernel gives a cancel
/// that finds nothing, handed to the ring as the kernel would.
const Unfound = struct {
    const Loop = @import("Loop.zig");
    const Uring = @import("backend/Uring.zig");
    const op = @import("backend/op.zig");

    const Refused = struct {
        pub fn complete(_: @This(), _: *op.Op) void {
            @panic("a cancel's answer ended an operation the kernel holds");
        }
        pub fn completePending(_: @This(), _: anytype, _: anytype) void {
            @panic("a cancel's answer ended a batch's operation");
        }
        pub fn notified(_: @This()) void {
            @panic("a cancel's answer woke the loop");
        }
    };

    fn start(loop: *Loop) !void {
        loop.init(testing.allocator, .{ .backend = .io_uring, .max_ops = 8 }) catch |err| switch (err) {
            error.BackendUnavailable => return error.SkipZigTest,
            else => |e| return e,
        };
    }

    fn answer(loop: *Loop, data: u64, tag: Uring.Tag, err: std.os.linux.E) void {
        var key: Uring.Key = @bitCast(data);
        key.tag = tag;
        loop.backend.io_uring.complete(.{ .user_data = @bitCast(key), .res = -@as(i32, @backingInt(err)), .flags = 0 }, Refused{});
    }

    /// The next operation completed, for which the loop runs ten seconds at most.
    fn one(loop: *Loop) !*Loop.Op {
        var out: [1]*Loop.Op = undefined;
        const until = Io.Clock.Timestamp.now(Io.Threaded.global_single_threaded.io(), .awake).addDuration(.{ .raw = .fromSeconds(10), .clock = .awake });
        while (loop.reap(&out).len == 0) {
            if (Io.Clock.Timestamp.now(Io.Threaded.global_single_threaded.io(), .awake).raw.nanoseconds >= until.raw.nanoseconds) return error.NothingCompleted;
            _ = try loop.run(.{ .within = until });
        }
        return out[0];
    }
};

test "a cancel the kernel finds nothing for is asked for again while its operation goes on, and never after" {
    if (builtin.target.os.tag != .linux or !supported) return error.SkipZigTest;
    var loop: Unfound.Loop = undefined;
    try Unfound.start(&loop);
    defer loop.deinit();
    const fds = try pipe();
    defer closeAll(&fds);
    var byte: [1]u8 = undefined;
    var data: [1][]u8 = .{&byte};
    var read: Unfound.Loop.Op = .{ .backend = .{ .kind = .{ .io = .{ .file_read_streaming = .{ .file = .{ .handle = fds[0], .flags = .{ .nonblocking = false } }, .data = &data } } } } };
    try loop.submit(&read);
    try testing.expectEqual(@as(u32, 0), try loop.run(.nowait));
    // As a cancel leaves it whose request the kernel answered with nothing found.
    read.backend.state.canceled = true;
    const asked = read.backend.state.uring.key;
    Unfound.answer(&loop, asked, .ignore, .NOENT);
    try testing.expectEqual(&read, try Unfound.one(&loop));
    try testing.expectError(error.Canceled, read.backend.result.io);

    // The operation is over: the same answer names nothing, asks for nothing, and is no stray completion.
    const ring = loop.backend.io_uring;
    const stale = ring.targets.stale;
    const queued = ring.ring.sq_ready();
    Unfound.answer(&loop, asked, .ignore, .NOENT);
    try testing.expectEqual(queued, ring.ring.sq_ready());
    try testing.expectEqual(stale, ring.targets.stale);
}

/// A Unix listener whose backlog is full: the next connect to it waits.
const Full = struct {
    tmp: testing.TmpDir,
    path: [Io.net.UnixAddress.max_len]u8,
    address: Io.net.UnixAddress,
    listener: Io.net.Server,
    held: [2]Io.net.Stream,
    made: usize,

    const sys = Io.Threaded.global_single_threaded.io();

    fn start(f: *Full) !void {
        f.tmp = testing.tmpDir(.{});
        errdefer f.tmp.cleanup();
        f.address = try .init(try std.mem.print(&f.path, ".zig-cache/tmp/{s}/full", .{&f.tmp.sub_path}));
        f.listener = try f.address.listen(sys, .{ .kernel_backlog = 1 });
        f.made = 0;
        errdefer f.closeListener();
        // The two connections its backlog holds.
        while (f.made < f.held.len) : (f.made += 1) f.held[f.made] = try f.address.connect(sys);
    }

    fn closeListener(f: *Full) void {
        for (f.held[0..f.made]) |stream| stream.close(sys);
        f.listener.deinit(sys);
    }

    fn stop(f: *Full) void {
        f.closeListener();
        f.tmp.cleanup();
    }

    fn socket() !posix.fd_t {
        const made = std.os.linux.socket(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM | std.os.linux.SOCK.CLOEXEC, 0);
        try testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(made));
        return @intCast(made);
    }
};

test "an abort or a close submitted with a connect that waits for a full backlog ends it" {
    if (builtin.target.os.tag != .linux or !supported) return error.SkipZigTest;
    var full: Full = undefined;
    try full.start();
    defer full.stop();
    for ([_]bool{ false, true }) |closes| {
        var loop: Unfound.Loop = undefined;
        try Unfound.start(&loop);
        defer loop.deinit();
        const fd = try Full.socket();
        defer if (!closes) closeAll(&.{fd});
        var connect: Unfound.Loop.Op = .{ .backend = .{ .kind = .{ .connect = .{ .socket = fd, .address = .{ .unix = &full.address } } } } };
        var end: Unfound.Loop.Op = .{ .backend = .{ .kind = if (closes) .{ .close = fd } else .{ .abort = fd } } };
        // Both go to the kernel at once: the connect has not settled into
        // where a cancel by its descriptor finds it.
        try loop.submit(&connect);
        try loop.submit(&end);
        const first = try Unfound.one(&loop);
        const last = try Unfound.one(&loop);
        try testing.expect(first != last);
        try testing.expectError(error.ConnectionResetByPeer, connect.backend.result.connect);
    }
}

test "a connect whose linked deadline the kernel refused has it all the same, and ends without it" {
    if (builtin.target.os.tag != .linux or !supported) return error.SkipZigTest;
    var full: Full = undefined;
    try full.start();
    defer full.stop();
    // The deadline comes, or a cancel does long before it.
    for ([_]i64{ 50, 3_600_000 }) |after_ms| {
        var loop: Unfound.Loop = undefined;
        try Unfound.start(&loop);
        defer loop.deinit();
        const fd = try Full.socket();
        defer closeAll(&.{fd});
        var connect: Unfound.Loop.Op = .{ .backend = .{ .kind = .{ .connect = .{ .socket = fd, .address = .{ .unix = &full.address } } } } };
        try loop.submit(&connect);
        try testing.expectEqual(@as(u32, 0), try loop.run(.nowait));
        // As a submission leaves it that the kernel cut between the two.
        const at = Io.Clock.Timestamp.now(Full.sys, .awake).addDuration(.{ .raw = .fromMilliseconds(after_ms), .clock = .awake });
        const ownership = &connect.backend.state.uring;
        connect.backend.linked = .of(at);
        ownership.timespec = .{ .sec = @intCast(@divTrunc(at.raw.nanoseconds, std.time.ns_per_s)), .nsec = @intCast(@mod(at.raw.nanoseconds, std.time.ns_per_s)) };
        ownership.timeout_pending = true;
        Unfound.answer(&loop, ownership.key, .auxiliary, .INVAL);
        try testing.expect(ownership.timeout_pending);
        const deadline_comes = after_ms == 50;
        if (!deadline_comes) loop.cancel(&connect);
        try testing.expectEqual(&connect, try Unfound.one(&loop));
        try testing.expectError(error.Canceled, connect.backend.result.connect);
        try testing.expectEqual(deadline_comes, ownership.timed_out);
    }
}

test "a connect whose deadline the kernel found nothing to end at ends all the same" {
    if (builtin.target.os.tag != .linux or !supported) return error.SkipZigTest;
    var full: Full = undefined;
    try full.start();
    defer full.stop();

    var loop: Unfound.Loop = undefined;
    try Unfound.start(&loop);
    defer loop.deinit();
    if (!loop.backend.io_uring.features.linked_timeout) return error.SkipZigTest;
    const fd = try Full.socket();
    defer closeAll(&.{fd});
    var connect: Unfound.Loop.Op = .{ .backend = .{ .kind = .{ .connect = .{ .socket = fd, .address = .{ .unix = &full.address } } } } };
    connect.backend.linked = .of(Io.Clock.Timestamp.now(Full.sys, .awake).addDuration(.{ .raw = .fromSeconds(3600), .clock = .awake }));
    try loop.submit(&connect);
    try testing.expectEqual(@as(u32, 0), try loop.run(.nowait));
    Unfound.answer(&loop, connect.backend.state.uring.key, .auxiliary, .NOENT);
    try testing.expectEqual(&connect, try Unfound.one(&loop));
    try testing.expectError(error.Canceled, connect.backend.result.connect);
    try testing.expect(connect.backend.state.uring.timed_out);
}
