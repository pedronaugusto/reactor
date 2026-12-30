//! The runtime and the loop on IOCP itself: shakedown's conformance suite,
//! sockets, pipes, processes, cancels, timeouts and a host's own port,
//! against the real kernel. Windows only. Also tasks on Windows stacks:
//! large frames, deep recursion and stack walks inside a task.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const net = Io.net;
const shakedown = @import("shakedown");

const Runtime = @import("Runtime.zig");
const Loop = @import("Loop.zig");
const supported = @import("Scheduler.zig").supported;
const backend = @import("backend.zig");
const afd = @import("sys/afd.zig");
const sys_socket = @import("sys/socket.zig");
const cancel = @import("testing/cancel.zig");
const lookup = @import("ops/lookup/windows.zig");
const lookup_request = @import("sys/lookup_windows.zig");

fn skipOffWindows() !void {
    if (builtin.target.os.tag != .windows or !supported) return error.SkipZigTest;
}

fn runtime(r: *Runtime, workers: u16) !void {
    try skipOffWindows();
    // std's spawn finds programs on the PATH of the environment it is given.
    try r.init(testing.allocator, .{ .workers = workers, .max_tasks = 512, .stack_size = .fromRaw(256 << 10), .environ = testing.environ });
    errdefer r.deinit();
    try testing.expectEqual(@as(?backend.Kind, .iocp), r.backendKind());
}

fn conformance(io: Io) !void {
    var failure: shakedown.conformance.Failure = undefined;
    shakedown.conformance.run(testing.allocator, io, .{ .failure = &failure }) catch {
        std.debug.print("{s}: {t}\n", .{ failure.check, failure.err });
        return error.Nonconforming;
    };
}

test "shakedown's conformance suite passes on IOCP with workers" {
    var r: Runtime = undefined;
    try runtime(&r, 3);
    defer r.deinit();
    try conformance(r.io());
}

test "shakedown's conformance suite passes on IOCP with no thread of reactor's own" {
    var r: Runtime = undefined;
    try runtime(&r, 0);
    defer r.deinit();
    try conformance(r.io());
}

test "shakedown's conformance suite passes on IOCP with shared-nothing processors and no lanes" {
    try skipOffWindows();
    var r: Runtime = undefined;
    try r.init(testing.allocator, .{ .workers = 3, .scheduling = .per_core, .offload = .none, .max_tasks = 512, .stack_size = .fromRaw(256 << 10) });
    defer r.deinit();
    try conformance(r.io());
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

test "a loopback echo over AFD: listen, accept, connect, read and write" {
    var r: Runtime = undefined;
    try runtime(&r, 2);
    defer r.deinit();
    const io = r.io();
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var echo = try io.concurrent(echoOnce, .{ io, &server });
    var stream = try server.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    // The connected socket's own end is the loopback's, with a port.
    try testing.expect(stream.socket.address.ip4.bytes[0] == 127);
    try testing.expect(stream.socket.address.getPort() != 0);
    var out: [64]u8 = undefined;
    var writer = stream.writer(io, &out);
    try writer.interface.writeAll("hello, port\n");
    try writer.interface.flush();
    var buffer: [64]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    try testing.expectEqualStrings("hello, port\n", try reader.interface.takeDelimiterInclusive('\n'));
    try echo.await(io);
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

fn readOne(io: Io, socket: net.Socket.Handle, buffer: []u8) (Io.Cancelable || Io.Operation.NetRead.Error)!usize {
    var data: [1][]u8 = .{buffer};
    const result = try io.operate(.{ .net_read = .{ .socket_handle = socket, .data = &data } });
    const r = try result.net_read;
    return r.data_len;
}

fn writeAll(io: Io, socket: net.Socket.Handle, bytes: []const u8) !void {
    var data: [1][]const u8 = .{bytes};
    _ = try (try io.operate(.{ .net_write = .{ .socket_handle = socket, .data = &data } })).net_write;
}

test "a cancel ends a receive the kernel holds" {
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    const pair = try tcpPair(io);
    defer for (pair) |s| s.close(io);
    var buffer: [16]u8 = undefined;
    var reading = try io.concurrent(readOne, .{ io, pair[0].socket.handle, &buffer });
    try io.sleep(.fromMilliseconds(5), .awake);
    try testing.expectError(error.Canceled, reading.cancel(io));
    // The socket still works after the cancel.
    try writeAll(io, pair[1].socket.handle, "ok");
    try testing.expectEqual(@as(usize, 2), try readOne(io, pair[0].socket.handle, &buffer));
}

test "a receive with data waiting finishes at once, and one at end of stream reads nothing" {
    var r: Runtime = undefined;
    try runtime(&r, 0);
    defer r.deinit();
    const io = r.io();
    const pair = try tcpPair(io);
    defer pair[0].close(io);
    try writeAll(io, pair[1].socket.handle, "abc");
    try io.sleep(.fromMilliseconds(2), .awake);
    var buffer: [16]u8 = undefined;
    try testing.expectEqual(@as(usize, 3), try readOne(io, pair[0].socket.handle, &buffer));
    try testing.expectEqualStrings("abc", buffer[0..3]);
    pair[1].close(io);
    try testing.expectEqual(@as(usize, 0), try readOne(io, pair[0].socket.handle, &buffer));
}

test "after operateTimeout returns Timeout, the kernel writes nothing into the buffer" {
    var r: Runtime = undefined;
    try runtime(&r, 0);
    defer r.deinit();
    const io = r.io();
    const pair = try tcpPair(io);
    defer for (pair) |s| s.close(io);
    var buffer: [16]u8 = @splat(0xaa);
    var data: [1][]u8 = .{&buffer};
    const result = io.operateTimeout(.{ .net_read = .{ .socket_handle = pair[0].socket.handle, .data = &data } }, .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } });
    try testing.expectError(error.Timeout, result);
    // The buffer is "freed": poisoned, then data arrives on the socket.
    @memset(&buffer, 0xdd);
    try writeAll(io, pair[1].socket.handle, "late");
    try io.sleep(.fromMilliseconds(5), .awake);
    for (buffer) |b| try testing.expectEqual(@as(u8, 0xdd), b);
}

fn readUntilClosed(io: Io, socket: net.Socket.Handle, out: *(Io.Operation.NetRead.Error!usize)) Io.Cancelable!void {
    var buffer: [16]u8 = undefined;
    var data: [1][]u8 = .{&buffer};
    const result = try io.operate(.{ .net_read = .{ .socket_handle = socket, .data = &data } });
    out.* = if (result.net_read) |r| r.data_len else |err| err;
}

test "closing a socket another task is reading ends that read, on whichever processor it waits" {
    var r: Runtime = undefined;
    try runtime(&r, 3);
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

fn acceptOne(io: Io, server: *net.Server) !net.Stream {
    return server.accept(io);
}

test "a cancelled accept loses no connection: the next accept takes it" {
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var waiting = try io.concurrent(acceptOne, .{ io, &server });
    try io.sleep(.fromMilliseconds(5), .awake);
    if (waiting.cancel(io)) |stream| stream.close(io) else |err| try testing.expectEqual(error.Canceled, err);
    var client = try server.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    var accepted = try server.accept(io);
    defer accepted.close(io);
    try writeAll(io, client.socket.handle, "x");
    var buffer: [4]u8 = undefined;
    try testing.expectEqual(@as(usize, 1), try readOne(io, accepted.socket.handle, &buffer));
}

test "a listen or a bind the system refuses is named: a port held exclusively, an address not this machine's" {
    // AFD's calls exist only there.
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    const ws2_32 = std.os.windows.ws2_32;
    // The holder listens with the port to itself, as a service guarding
    // its port with `SO_EXCLUSIVEADDRUSE` does: Winsock binds it so.
    const holder = try afd.open(ws2_32.AF.INET, .stream, .tcp);
    defer sys_socket.close(holder);
    const held = try afd.bind(holder, &.{ .ip4 = .loopback(0) }, .exclusive);
    try afd.listen(holder, 1);
    // std 0.17 reports this one `Unexpected`.
    try testing.expectError(error.AccessDenied, held.listen(io, .{ .reuse_address = true }));
    // TEST-NET-1 (RFC 5737) is no machine's own.
    const elsewhere: net.IpAddress = .{ .ip4 = .{ .bytes = .{ 192, 0, 2, 1 }, .port = 0 } };
    try testing.expectError(error.AddressUnavailable, elsewhere.bind(io, .{ .mode = .dgram }));
    try testing.expectError(error.AddressUnavailable, elsewhere.listen(io, .{}));
    // A listener as std makes one: it accepts.
    var server = try (net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var stream = try server.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var accepted = try server.accept(io);
    accepted.close(io);
}

test "a listener shares its port only when it asked to, as Winsock's binds do" {
    // AFD's calls exist only there.
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    // std 0.17 binds every listener sharing its port, so a second bind
    // asking to reuse it took a listener's port from it.
    var alone = try (net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer alone.deinit(io);
    try testing.expectError(error.AccessDenied, alone.socket.address.listen(io, .{ .reuse_address = true }));
    try testing.expectError(error.AddressInUse, alone.socket.address.listen(io, .{}));
    var shared = try (net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
    defer shared.deinit(io);
    var again = try shared.socket.address.listen(io, .{ .reuse_address = true });
    again.deinit(io);
}

test "a datagram socket connects, which names its own end" {
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    const peer = try address.bind(io, .{ .mode = .dgram });
    defer peer.close(io);
    // No packet: the connect picks the route, and the end it leaves from.
    const connected = try peer.address.connect(io, .{ .mode = .dgram });
    defer connected.close(io);
    try testing.expectEqual(@as(u8, 127), connected.socket.address.ip4.bytes[0]);
    try testing.expect(connected.socket.address.getPort() != 0);
}

test "datagrams: a send and a receive with the sender's address" {
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    const a = try address.bind(io, .{ .mode = .dgram });
    defer a.close(io);
    const b = try address.bind(io, .{ .mode = .dgram });
    defer b.close(io);
    try b.send(io, &a.address, "datagram");
    var buffer: [64]u8 = undefined;
    const message = try a.receive(io, &buffer);
    try testing.expectEqualStrings("datagram", message.data);
    try testing.expectEqual(b.address.getPort(), message.from.getPort());
}

fn fromOutside(io: Io, socket: net.Socket.Handle, out: *[16]u8, n: *usize) void {
    writeAll(io, socket, "outside") catch return;
    // A read in a batch: std's batch code cannot run on the bound
    // socket here, the runtime runs it.
    var data: [1][]u8 = .{out};
    var storage: [1]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    batch.addAt(0, .{ .net_read = .{ .socket_handle = socket, .data = &data } });
    batch.awaitAsync(io) catch return;
    const completion = batch.next() orelse return;
    const result = completion.result.net_read catch return;
    n.* = result.data_len;
}

test "a thread outside the runtime reads and writes a socket the runtime's tasks bound" {
    var r: Runtime = undefined;
    try runtime(&r, 2);
    defer r.deinit();
    const io = r.io();
    const pair = try tcpPair(io);
    defer for (pair) |s| s.close(io);
    var buffer: [16]u8 = undefined;
    var n: usize = 0;
    // The outside thread's operations run on a worker, the root's on the
    // home processor: the loop whose port the socket is bound to passes
    // the other's entries on.
    const thread = try std.Thread.spawn(.{}, fromOutside, .{ io, pair[1].socket.handle, &buffer, &n });
    var got: [16]u8 = undefined;
    try testing.expectEqual(@as(usize, 7), try readOne(io, pair[0].socket.handle, &got));
    try writeAll(io, pair[0].socket.handle, "reply");
    thread.join();
    try testing.expectEqual(@as(usize, 5), n);
    try testing.expectEqualStrings("reply", buffer[0..5]);
}

/// The test's own end of a wait: a word a thread outside the runtime sets
/// once its task is done, waited on by the root in no `Io` call of the
/// runtime's (as in a join), or in one.
const Done = struct {
    word: std.atomic.Value(u32) = .init(0),

    fn set(d: *Done, io: Io) void {
        d.word.store(1, .release);
        Io.Threaded.global_single_threaded.io().futexWake(u32, &d.word.raw, 1);
        io.futexWake(u32, &d.word.raw, 1);
    }

    /// Waits in the system's own `Io` for at most `limit`: the runtime's
    /// home loop is served by nobody meanwhile. Whether it was set.
    fn awaitAway(d: *Done, limit: Io.Duration) bool {
        const system = Io.Threaded.global_single_threaded.io();
        const deadline: Io.Clock.Timestamp = .fromNow(system, .{ .raw = limit, .clock = .awake });
        while (d.word.load(.acquire) == 0) {
            if (deadline.durationFromNow(system).raw.nanoseconds <= 0) return false;
            system.futexWaitTimeout(u32, &d.word.raw, 0, .{ .deadline = deadline }) catch unreachable; // unreachable: the system's Io cancels nothing here
        }
        return true;
    }

    /// Waits in the runtime: the root's processor runs meanwhile.
    fn awaitIn(d: *Done, io: Io) void {
        while (d.word.load(.acquire) == 0) io.futexWaitUncancelable(u32, &d.word.raw, 0);
    }
};

/// Reads `socket`, to which nothing is written: the read waits in the
/// kernel until its deadline cancels it there.
fn readUntilDeadline(io: Io, socket: net.Socket.Handle) !void {
    var buffer: [8]u8 = undefined;
    var data: [1][]u8 = .{&buffer};
    try testing.expectError(error.Timeout, io.operateTimeout(.{ .net_read = .{ .socket_handle = socket, .data = &data } }, timeoutMs(10)));
}

/// Started from a thread outside the runtime, the task goes to the global
/// queue: only a worker takes it while the root is away.
fn readOnWorker(io: Io, socket: net.Socket.Handle, done: *Done, out: *anyerror!void) void {
    defer done.set(io);
    var reader = io.concurrent(readUntilDeadline, .{ io, socket }) catch |err| {
        out.* = err;
        return;
    };
    out.* = reader.await(io);
}

test "a worker's read on a socket the home loop used first ends while the root is away from the runtime" {
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    // A pair made with std's own Io: no loop has used either end.
    const system = Io.Threaded.global_single_threaded.io();
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(system, .{ .reuse_address = true });
    defer server.deinit(system);
    var client = try server.socket.address.connect(system, .{ .mode = .stream });
    defer client.close(system);
    const accepted = try server.accept(system);
    // Through the runtime from here, so its binding is forgotten at close.
    defer accepted.close(io);
    // The root uses it first, on the home loop: a write the kernel takes
    // at once.
    try writeAll(io, accepted.socket.handle, "x");
    var done: Done = .{};
    var outcome: anyerror!void = error.NotRun;
    const thread = try std.Thread.spawn(.{}, readOnWorker, .{ io, accepted.socket.handle, &done, &outcome });
    // The cancel's entry arrives on the socket's port while the root waits
    // in a call of its own.
    const in_time = done.awaitAway(.fromSeconds(2));
    done.awaitIn(io);
    thread.join();
    try outcome;
    try testing.expect(in_time);
}

/// Waits for the job to report a process joining it.
fn joinedReported(io: Io, job: *reactor.Job) !void {
    while (true) switch (try job.next(io, timeoutMs(5000))) {
        .new_process => return,
        else => {},
    };
}

fn joinedOnWorker(io: Io, job: *reactor.Job, done: *Done, out: *anyerror!void) void {
    defer done.set(io);
    var watcher = io.concurrent(joinedReported, .{ io, job }) catch |err| {
        out.* = err;
        return;
    };
    out.* = watcher.await(io);
}

test "a job's messages reach a worker's task while the root is away from the runtime" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    const handle = CreateJobObjectW(null, null) orelse return error.SystemResources;
    defer std.os.windows.CloseHandle(handle);
    var job = try reactor.Job.attach(io, handle);
    defer job.detach(io);
    var child = try std.process.spawn(testing.io, .{ .argv = &.{ "cmd.exe", "/c", "ping -n 3 127.0.0.1 >nul" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(testing.io);
    var done: Done = .{};
    var outcome: anyerror!void = error.NotRun;
    const thread = try std.Thread.spawn(.{}, joinedOnWorker, .{ io, &job, &done, &outcome });
    try testing.expect(AssignProcessToJobObject(handle, child.id.?) != .FALSE);
    const in_time = done.awaitAway(.fromSeconds(2));
    done.awaitIn(io);
    thread.join();
    try outcome;
    try testing.expect(in_time);
}

test "a child's output through its pipe, and its exit through a wait packet" {
    var r: Runtime = undefined;
    try runtime(&r, 2);
    defer r.deinit();
    const io = r.io();
    // Spawned by std's own Io: the pipe and the process are read and
    // waited on through the runtime's.
    var child = try std.process.spawn(testing.io, .{ .argv = &.{ "cmd.exe", "/c", "echo hello& exit 3" }, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore });
    defer child.kill(io);
    var buffer: [64]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buffer);
    var out: [64]u8 = undefined;
    var writer: Io.Writer = .fixed(&out);
    _ = try reader.interface.streamRemaining(&writer);
    try testing.expectEqualStrings("hello", std.mem.trimEnd(u8, writer.buffered(), "\r\n"));
    try testing.expectEqual(std.process.Child.Term{ .exited = 3 }, try child.wait(io));
}

fn waitChild(io: Io, child: *std.process.Child) std.process.Child.WaitError!std.process.Child.Term {
    return child.wait(io);
}

test "a cancel ends a wait on a child that runs on" {
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    var child = try std.process.spawn(testing.io, .{ .argv = &.{ "cmd.exe", "/c", "ping -n 30 127.0.0.1 > nul" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(io);
    var waiting = try io.concurrent(waitChild, .{ io, &child });
    try io.sleep(.fromMilliseconds(20), .awake);
    try testing.expectError(error.Canceled, waiting.cancel(io));
}

test "a 1 ms sleep on the precise timer" {
    var r: Runtime = undefined;
    try runtime(&r, 0);
    defer r.deinit();
    const io = r.io();
    var overshoot: [40]u64 = undefined;
    for (&overshoot) |*o| {
        const start = Io.Clock.awake.now(io);
        try io.sleep(.fromMilliseconds(1), .awake);
        const slept: u64 = @intCast(start.durationTo(Io.Clock.awake.now(io)).nanoseconds);
        try testing.expect(slept >= std.time.ns_per_ms);
        o.* = slept - std.time.ns_per_ms;
    }
    std.mem.sortUnstable(u64, &overshoot, {}, std.sort.asc(u64));
    std.debug.print("1 ms sleep overshoot on IOCP: p50 {d} us, p90 {d} us, max {d} us\n", .{ overshoot[20] / 1000, overshoot[36] / 1000, overshoot[39] / 1000 });
    // The port's own timeout would be a system tick, 15.6 ms.
    try testing.expect(overshoot[20] < 5 * std.time.ns_per_ms);
}

test "the loop alone on IOCP: a timer, a real-clock timer, a wake" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    var l: Loop = undefined;
    try l.init(testing.allocator, .{});
    defer l.deinit();
    const system = Io.Threaded.global_single_threaded.io();
    const now = Io.Clock.Timestamp.now(system, .awake);
    var timer: Loop.Op = .{ .backend = .{ .kind = .{ .timer = now.addDuration(.{ .raw = .fromMilliseconds(2), .clock = .awake }) } }, .user_data = 7 };
    try l.submit(&timer);
    const wall = Io.Clock.Timestamp.now(system, .real);
    var real: Loop.Op = .{ .backend = .{ .kind = .{ .timer = wall.addDuration(.{ .raw = .fromMilliseconds(3), .clock = .real }) } }, .user_data = 8 };
    try l.submit(&real);
    var out: [4]*Loop.Op = undefined;
    var seen: usize = 0;
    while (seen < 2) {
        _ = try l.run(.once);
        for (l.reap(&out)) |o| {
            try testing.expect(o.user_data == 7 or o.user_data == 8);
            seen += 1;
        }
    }
    const thread = try std.Thread.spawn(.{}, Loop.wake, .{&l});
    defer thread.join();
    try testing.expectEqual(@as(u32, 0), try l.run(.once));
}

test "a host's own port: the loop's entries handed back through complete" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const port = try sys.createPort();
    defer sys.close(port);
    var l: Loop = undefined;
    try l.init(testing.allocator, .{ .port = port });
    defer l.deinit();
    // A socket pair made with std's own Io, then read through the loop.
    const system = Io.Threaded.global_single_threaded.io();
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(system, .{ .reuse_address = true });
    defer server.deinit(system);
    var client = try server.socket.address.connect(system, .{ .mode = .stream });
    defer client.close(system);
    const accepted = try server.accept(system);
    var buffer: [8]u8 = undefined;
    var data: [1][]u8 = .{&buffer};
    var read: Loop.Op = .{ .backend = .{ .kind = .{ .io = .{ .net_read = .{ .socket_handle = accepted.socket.handle, .data = &data } } } } };
    try l.submit(&read);
    try testing.expectEqual(@as(u32, 0), try l.run(.nowait));
    try writeAll(system, client.socket.handle, "host");
    // The host's own wait: an entry of reactor's key, handed back.
    var entries: [4]Loop.PortEntry = undefined;
    const taken = try sys.remove(port, &entries, null);
    try testing.expectEqual(@as(usize, 1), taken.len);
    try testing.expectEqual(try Loop.completionKey(), taken[0].key);
    try testing.expectEqual(@as(u32, 1), l.complete(taken));
    var out: [1]*Loop.Op = undefined;
    const done = l.reap(&out);
    try testing.expectEqual(@as(usize, 1), done.len);
    try testing.expectEqual(@as(usize, 4), (try (try done[0].backend.result.io).net_read).data_len);
    // The socket was bound by the loop: closed through it.
    var close: Loop.Op = .{ .backend = .{ .kind = .{ .close = accepted.socket.handle } } };
    try l.submit(&close);
    try testing.expectEqual(@as(u32, 1), try l.run(.nowait));
}

/// A frame larger than a page: Windows probes it page by page
/// (`__chkstk`), each probe growing the stack by its guard page.
noinline fn largeFrame(seed: u8) u8 {
    var big: [64 << 10]u8 = undefined;
    @memset(&big, seed);
    std.mem.doNotOptimizeAway(&big);
    return big[big.len - 1] +% big[0];
}

noinline fn recurse(depth: u32) u32 {
    var pad: [512]u8 = undefined;
    @memset(&pad, @truncate(depth));
    std.mem.doNotOptimizeAway(&pad);
    if (depth == 0) return pad[0];
    return recurse(depth - 1) +% pad[511];
}

/// `depth` frames of its own above the walk, in every build mode: the
/// recursive call is no tail call, which an optimized build would make a
/// loop of, folding the frames into one.
noinline fn walk(depth: u32) usize {
    if (depth > 0) {
        const frames = walk(depth - 1);
        std.mem.doNotOptimizeAway(frames);
        return frames;
    }
    var addresses: [32]usize = undefined;
    const trace = std.debug.captureCurrentStackTrace(.{}, &addresses);
    return trace.return_addresses.len;
}

fn onTaskStack(out: *[3]usize) void {
    out[0] = largeFrame(3);
    out[1] = recurse(200);
    out[2] = walk(4);
}

test "a task's stack on Windows: large frames, deep recursion, a stack walk" {
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    var out: [3]usize = undefined;
    var f = try io.concurrent(onTaskStack, .{&out});
    f.await(io);
    try testing.expectEqual(@as(usize, 6), out[0]);
    // The walk sees the frames above it on the task's stack, and stops.
    try testing.expect(out[2] >= 5);
}

test "several datagrams in one send, one request each" {
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    const a = try address.bind(io, .{ .mode = .dgram });
    defer a.close(io);
    const b = try address.bind(io, .{ .mode = .dgram });
    defer b.close(io);
    const words = [_][]const u8{ "one", "two", "three" };
    var messages: [3]net.OutgoingMessage = undefined;
    for (&messages, words) |*m, w| m.* = .{ .address = &a.address, .data_ptr = w.ptr, .data_len = w.len };
    const failed, const sent = b.sendManyTimeout(io, &messages, .{}, .none);
    if (failed) |err| return err;
    try std.testing.expectEqual(messages.len, sent);
    for (words) |w| {
        var buffer: [16]u8 = undefined;
        const message = try a.receive(io, &buffer);
        try testing.expectEqualStrings(w, message.data);
    }
}

test "device control through the port: a socket's own address, asked of AFD" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    const pair = try tcpPair(io);
    defer for (pair) |s| s.close(io);
    var storage: Io.Threaded.PosixAddress = undefined;
    const result = try io.operate(.{ .device_io_control = .{
        .file = .{ .handle = pair[1].socket.handle, .flags = .{ .nonblocking = true } },
        .code = std.os.windows.IOCTL.AFD.GET_ADDRESS,
        .out = std.mem.asBytes(&storage),
    } });
    try testing.expectEqual(std.os.windows.NTSTATUS.SUCCESS, result.device_io_control.u.Status);
    try testing.expectEqual(pair[1].socket.address.getPort(), Io.Threaded.addressFromPosix(&storage).getPort());
}

test "the loop alone: a socket's readiness through AFD's poll" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    var l: Loop = undefined;
    try l.init(testing.allocator, .{});
    defer l.deinit();
    const system = Io.Threaded.global_single_threaded.io();
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(system, .{ .reuse_address = true });
    defer server.deinit(system);
    var client = try server.socket.address.connect(system, .{ .mode = .stream });
    defer client.close(system);
    const accepted = try server.accept(system);
    var writable: Loop.Op = .{ .backend = .{ .kind = .{ .wait = .{ .writable = accepted.socket.handle } } }, .user_data = 1 };
    try l.submit(&writable);
    var readable: Loop.Op = .{ .backend = .{ .kind = .{ .wait = .{ .readable = accepted.socket.handle } } }, .user_data = 2 };
    try l.submit(&readable);
    var out: [2]*Loop.Op = undefined;
    // Room to send at once; nothing to read yet.
    _ = try l.run(.once);
    var done = l.reap(&out);
    try testing.expectEqual(@as(usize, 1), done.len);
    try testing.expectEqual(@as(usize, 1), done[0].user_data);
    try done[0].backend.result.wait;
    try writeAll(system, client.socket.handle, "r");
    while (true) {
        _ = try l.run(.once);
        done = l.reap(&out);
        if (done.len > 0) break;
    }
    try testing.expectEqual(@as(usize, 2), done[0].user_data);
    try done[0].backend.result.wait;
    var close: Loop.Op = .{ .backend = .{ .kind = .{ .close = accepted.socket.handle } } };
    try l.submit(&close);
    _ = try l.run(.nowait);
}

fn readOrCancel(io: Io, socket: net.Socket.Handle, buffer: []u8) (Io.Cancelable || Io.Operation.NetRead.Error)!usize {
    return readOne(io, socket, buffer);
}

test "a cancel racing a receive's completion loses no byte" {
    var r: Runtime = undefined;
    try runtime(&r, 3);
    defer r.deinit();
    const io = r.io();
    const pair = try tcpPair(io);
    defer for (pair) |s| s.close(io);
    var received: usize = 0;
    const rounds = 300;
    for (0..rounds) |_| {
        var buffer: [8]u8 = undefined;
        var reading = try io.concurrent(readOrCancel, .{ io, pair[0].socket.handle, &buffer });
        try writeAll(io, pair[1].socket.handle, "x");
        // The byte arrives as the cancel lands: either the read has it, or
        // it stays in the socket for the next read.
        if (reading.cancel(io)) |n| received += n else |err| try testing.expectEqual(error.Canceled, err);
    }
    // Whatever the cancels left behind is still there.
    while (received < rounds) {
        var buffer: [rounds]u8 = undefined;
        received += try readOne(io, pair[0].socket.handle, &buffer);
    }
    try testing.expectEqual(@as(usize, rounds), received);
}

test "a connect timeout ends the attempt in the kernel" {
    var r: Runtime = undefined;
    try runtime(&r, 1);
    defer r.deinit();
    const io = r.io();
    // TEST-NET-1: nothing answers, so the attempt waits for the timeout.
    const address: net.IpAddress = .{ .ip4 = .{ .bytes = .{ 192, 0, 2, 1 }, .port = 9 } };
    const result = address.connect(io, .{ .mode = .stream, .timeout = .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } } });
    if (result) |stream| {
        stream.close(io);
        return error.TestUnexpectedResult;
    } else |err| switch (err) {
        error.Timeout => {},
        // A network that refuses the route at once leaves nothing to time.
        error.NetworkUnreachable, error.HostUnreachable => return error.SkipZigTest,
        else => |e| return e,
    }
}

const reactor = @import("reactor.zig");
const win32 = @import("sys/win32.zig");
const sys = @import("sys/windows.zig");
extern "kernel32" fn CreateJobObjectW(?*std.os.windows.SECURITY_ATTRIBUTES, ?[*:0]const u16) callconv(.winapi) ?std.os.windows.HANDLE;
extern "kernel32" fn AssignProcessToJobObject(std.os.windows.HANDLE, std.os.windows.HANDLE) callconv(.winapi) std.os.windows.BOOL;

fn timeoutMs(n: i64) Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(n), .clock = .awake } };
}

test "native Job messages arrive through IOCP and a detached record can be reused" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 0);
    defer r.deinit();
    const io = r.io();
    const handle = CreateJobObjectW(null, null) orelse return error.SystemResources;
    defer std.os.windows.CloseHandle(handle);
    var job = try reactor.Job.attach(io, handle);
    defer job.detach(io);
    // Retired keys in the same port cannot become messages of the next attachment.
    const retired = job.record.?.key();
    job.detach(io);
    job = try reactor.Job.attach(io, handle);
    try sys.post(job.port, retired, 42, .SUCCESS, win32.job_msg.new_process);
    try testing.expectError(error.Timeout, job.next(io, timeoutMs(20)));
    var child = try std.process.spawn(testing.io, .{ .argv = &.{ "cmd.exe", "/c", "ping -n 3 127.0.0.1 >nul" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(testing.io);
    try testing.expect(AssignProcessToJobObject(handle, child.id.?) != .FALSE);
    var joined = false;
    while (true) switch (try job.next(io, timeoutMs(5000))) {
        .new_process => joined = true,
        .active_process_zero => break,
        else => {},
    };
    try testing.expect(joined);
    _ = try child.wait(testing.io);
}

fn rawRead(io: Io, socket: net.Socket.Handle, buffer: []u8) reactor.kernel.Error!std.os.windows.IO_STATUS_BLOCK {
    var request: Receive = .{ .handle = socket, .buffer = buffer };
    return reactor.kernel.overlapped(io, Receive.start, socket, &request, timeoutMs(10));
}

test "a timed out native overlapped request drains before its frame is overwritten" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 0);
    defer r.deinit();
    const io = r.io();
    const pair = try tcpPair(io);
    defer pair[0].close(io);
    defer pair[1].close(io);
    var buffer: [32]u8 = @splat(0);
    try testing.expectError(error.Timeout, rawRead(io, pair[0].socket.handle, &buffer));
    @memset(&buffer, 0xa5);
    try writeAll(io, pair[1].socket.handle, "after");
    var received: [5]u8 = undefined;
    try testing.expectEqual(@as(usize, 5), try readOne(io, pair[0].socket.handle, &received));
    try testing.expectEqualStrings("after", &received);
    try testing.expectEqualSlices(u8, &@as([32]u8, @splat(0xa5)), &buffer);
}

test "a connection gone between its report and its accept is that connection's end, not the listener's" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const results = @import("backend/iocp/results.zig");
    for ([_]std.os.windows.NTSTATUS{ .INVALID_PARAMETER, .INVALID_CONNECTION, .CONNECTION_INVALID, .CONNECTION_RESET, .CONNECTION_ABORTED }) |status|
        try testing.expectEqual(error.ConnectionAborted, results.take(status));
    // Before a connection was reported the same status is the socket's own.
    try testing.expectEqual(error.SocketNotListening, results.accept(.INVALID_PARAMETER));
    try testing.expectEqual(error.SystemResources, results.take(.INSUFFICIENT_RESOURCES));
}

test "what Windows says of a send has one name, by AFD's status and by Winsock's code" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const results = @import("backend/iocp/results.zig");
    const statusOf = @import("sys/message_windows.zig").statusOf;
    const Status = std.os.windows.NTSTATUS;
    const Said = struct { Status, net.Socket.SendError };
    const to: net.IpAddress = .{ .ip4 = .loopback(9) };
    for ([_][]const u8{ "", "control" }) |given| {
        const message: net.OutgoingMessage = .{ .address = &to, .data_ptr = "", .data_len = 0, .control = given };
        for ([_]Said{
            .{ .ACCESS_DENIED, error.AccessDenied },
            .{ .NETWORK_ACCESS_DENIED, error.AccessDenied },
            .{ .INVALID_ADDRESS, error.NetworkUnreachable },
            .{ .INVALID_ADDRESS_COMPONENT, error.NetworkUnreachable },
            .{ .NETWORK_UNREACHABLE, error.NetworkUnreachable },
            .{ .HOST_UNREACHABLE, error.HostUnreachable },
            .{ .PROTOCOL_UNREACHABLE, error.HostUnreachable },
            .{ .PROTOCOL_NOT_SUPPORTED, error.AddressFamilyUnsupported },
            .{ statusOf(10013), error.AccessDenied }, // WSAEACCES
            .{ statusOf(10047), error.AddressFamilyUnsupported }, // WSAEAFNOSUPPORT
            .{ statusOf(10049), error.NetworkUnreachable }, // WSAEADDRNOTAVAIL
            .{ statusOf(10051), error.NetworkUnreachable }, // WSAENETUNREACH
            .{ statusOf(10065), error.HostUnreachable }, // WSAEHOSTUNREACH
        }) |said| try testing.expectEqual(said[1], results.sendOf(&message, said[0]));
    }
}

/// A lookup under way whose answer, or whose cancel, has come: its event is set.
fn answeredLookup() !lookup_request.Request {
    const event = win32.CreateEventW(null, .TRUE, .TRUE, null) orelse return error.SystemResources;
    return .{ .pending = true, .overlapped = .{ .event = event } };
}

/// `lookup.wait` on a loop with no room for it.
fn waitWithoutRoom(io: Io, loop: *Loop, request: *lookup_request.Request) lookup.Error!void {
    const room = loop.max_ops;
    loop.max_ops = 0;
    defer loop.max_ops = room;
    return lookup.wait(io, request);
}

/// Once canceled, so that the wait ends in that cancel.
fn waitCanceledWithoutRoom(io: Io, loop: *Loop, request: *lookup_request.Request) lookup.Error!void {
    if (io.sleep(.fromSeconds(60), .awake)) |_| return error.Unexpected else |err| switch (err) {
        error.Canceled => io.recancel(),
    }
    return waitWithoutRoom(io, loop, request);
}

test "a lookup the loop has no room to wait for is out of resources, and one canceled there is Canceled" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 0);
    defer r.deinit();
    const io = r.io();
    const loop = &r.core.processors[0].loop;
    var refused = try answeredLookup();
    defer refused.deinit();
    try testing.expectError(error.SystemResources, waitWithoutRoom(io, loop, &refused));
    var canceled = try answeredLookup();
    defer canceled.deinit();
    var waiting = try io.concurrent(waitCanceledWithoutRoom, .{ io, loop, &canceled });
    try testing.expectError(error.Canceled, waiting.cancel(io));
}

test "waitAny consumes one auto-reset object on a native runtime" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 0);
    defer r.deinit();
    const io = r.io();
    const first = win32.CreateEventW(null, .FALSE, .FALSE, null) orelse return error.SystemResources;
    defer std.os.windows.CloseHandle(first);
    const second = win32.CreateEventW(null, .FALSE, .FALSE, null) orelse return error.SystemResources;
    defer std.os.windows.CloseHandle(second);
    _ = win32.SetEvent(first);
    _ = win32.SetEvent(second);
    try testing.expectEqual(@as(usize, 0), try reactor.waitAny(io, &.{ .{ .object = first }, .{ .object = second } }, timeoutMs(100)));
    try testing.expectEqual(win32.wait_object_0, win32.WaitForSingleObject(second, 0));
    try testing.expect(win32.WaitForSingleObject(first, 0) != win32.wait_object_0);
}

/// An AFD receive into `buffer`, as a `kernel` call starts it.
const Receive = struct {
    handle: net.Socket.Handle,
    buffer: []u8,
    buffers: [1]std.os.windows.AFD.WSABUF(.@"var") = undefined,
    info: std.os.windows.AFD.RECV_INFO = undefined,

    fn start(q: *Receive, iosb: *std.os.windows.IO_STATUS_BLOCK, completion: reactor.kernel.Completion) std.os.windows.NTSTATUS {
        q.buffers[0] = .{ .len = @intCast(q.buffer.len), .buf = q.buffer.ptr };
        q.info = .{ .BufferArray = &q.buffers, .BufferCount = 1, .AfdFlags = .{ .OVERLAPPED = true }, .TdiFlags = .{ .NORMAL = true } };
        return std.os.windows.ntdll.NtDeviceIoControlFile(q.handle, completion.event, null, completion.context, iosb, std.os.windows.IOCTL.AFD.RECEIVE, &q.info, @sizeOf(std.os.windows.AFD.RECV_INFO), null, 0);
    }
};

test "off a runtime an overlapped call completes, times out, and hands back what came as it was canceled" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const io = testing.io;
    const pair = try tcpPair(io);
    defer pair[0].close(io);
    defer pair[1].close(io);
    var buffer: [16]u8 = undefined;
    var receive: Receive = .{ .handle = pair[0].socket.handle, .buffer = &buffer };
    try testing.expectError(error.Timeout, reactor.kernel.overlapped(io, Receive.start, receive.handle, &receive, timeoutMs(10)));
    try writeAll(io, pair[1].socket.handle, "sent");
    const got = try reactor.kernel.overlapped(io, Receive.start, receive.handle, &receive, timeoutMs(5000));
    try testing.expectEqual(std.os.windows.NTSTATUS.SUCCESS, got.u.Status);
    try testing.expectEqualStrings("sent", buffer[0..got.Information]);

    // A call that completed before its cancel keeps what it read.
    var held = try reactor.kernel.Overlapped.init();
    defer held.deinit();
    try testing.expect(held.start(Receive.start, receive.handle, &receive) == null);
    try writeAll(io, pair[1].socket.handle, "late");
    try reactor.wait(io, .{ .overlapped = &held }, timeoutMs(5000));
    held.cancel();
    const ended = held.take();
    try testing.expectEqual(std.os.windows.NTSTATUS.SUCCESS, ended.u.Status);
    try testing.expectEqualStrings("late", buffer[0..ended.Information]);
}

/// A call that ends as it starts, from a task that computes until its cancel
/// is in.
const AtOnce = struct {
    fn start(_: void, iosb: *std.os.windows.IO_STATUS_BLOCK, _: reactor.kernel.Completion) std.os.windows.NTSTATUS {
        iosb.* = .{ .u = .{ .Status = .SUCCESS }, .Information = 3 };
        return .SUCCESS;
    }

    fn late(io: Io) reactor.kernel.Error!std.os.windows.IO_STATUS_BLOCK {
        cancel.requested(io);
        return reactor.kernel.overlapped(io, start, std.os.windows.INVALID_HANDLE_VALUE, {}, .none);
    }
};

test "off a runtime a canceled task's overlapped call is Canceled even when it would end at once" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const io = testing.io;
    var calling = io.concurrent(AtOnce.late, .{io}) catch return error.SkipZigTest;
    try testing.expectError(error.Canceled, calling.cancel(io));
}

test "held overlapped calls and a Wake wait together, on a runtime and off one" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    var r: Runtime = undefined;
    try runtime(&r, 0);
    defer r.deinit();
    for ([_]Io{ testing.io, r.io() }) |io| {
        const first = try tcpPair(io);
        defer first[0].close(io);
        defer first[1].close(io);
        const second = try tcpPair(io);
        defer second[0].close(io);
        defer second[1].close(io);
        var wake = try reactor.Wake.init(io);
        defer wake.deinit(io);
        var buffers: [2][8]u8 = undefined;
        var receives: [2]Receive = .{
            .{ .handle = first[0].socket.handle, .buffer = &buffers[0] },
            .{ .handle = second[0].socket.handle, .buffer = &buffers[1] },
        };
        var held: [2]reactor.kernel.Overlapped = .{ try .init(), try .init() };
        defer for (&held) |*h| h.deinit();
        for (&held, &receives) |*h, *q| try testing.expect(h.start(Receive.start, q.handle, q) == null);
        const set: [3]reactor.Waitable = .{ .{ .overlapped = &held[0] }, .{ .overlapped = &held[1] }, .{ .wake = &wake } };
        // Nothing yet: the wait times out, and both calls stay outstanding.
        try testing.expectError(error.Timeout, reactor.waitAny(io, &set, timeoutMs(20)));
        try testing.expect(!held[0].ended() and !held[1].ended());
        wake.signal();
        try testing.expectEqual(@as(usize, 2), try reactor.waitAny(io, &set, timeoutMs(5000)));
        try writeAll(io, second[1].socket.handle, "two");
        try testing.expectEqual(@as(usize, 1), try reactor.waitAny(io, &set, timeoutMs(5000)));
        const ended = held[1].take();
        try testing.expectEqualStrings("two", buffers[1][0..ended.Information]);
        held[0].cancel();
        try reactor.wait(io, .{ .overlapped = &held[0] }, timeoutMs(5000));
        try testing.expectEqual(std.os.windows.NTSTATUS.CANCELLED, held[0].take().u.Status);
    }
}

test "calls that signal one Wake are waited on as that Wake, and ended says which" {
    if (builtin.target.os.tag != .windows) return error.SkipZigTest;
    const io = testing.io;
    var changes = try reactor.Wake.init(io);
    defer changes.deinit(io);
    var pairs: [3][2]net.Stream = undefined;
    for (&pairs) |*p| p.* = try tcpPair(io);
    defer for (&pairs) |p| {
        p[0].close(io);
        p[1].close(io);
    };
    var buffers: [3][8]u8 = undefined;
    var receives: [3]Receive = undefined;
    var held: [3]reactor.kernel.Overlapped = undefined;
    for (&held, &receives, &pairs, &buffers) |*h, *q, p, *b| {
        q.* = .{ .handle = p[0].socket.handle, .buffer = b };
        h.* = .signaling(changes.handle().?);
        try testing.expect(h.start(Receive.start, q.handle, q) == null);
    }
    try testing.expectError(error.Timeout, changes.wait(io, timeoutMs(20)));
    try writeAll(io, pairs[2][1].socket.handle, "three");
    try changes.wait(io, timeoutMs(5000));
    try testing.expect(!held[0].ended() and !held[1].ended() and held[2].ended());
    try testing.expectEqualStrings("three", buffers[2][0..held[2].take().Information]);
    for (held[0..2]) |*h| {
        h.cancel();
        while (!h.ended()) try changes.wait(io, timeoutMs(5000));
        try testing.expectEqual(std.os.windows.NTSTATUS.CANCELLED, h.take().u.Status);
    }
    for (&held) |*h| h.deinit();
}

/// What a reader of a synchronous pipe took, or that its deadline passed.
const Taken = Io.Queue(u8);

/// Takes each byte from `file`, a handle opened for synchronous calls, as a
/// program reads the standard input it inherits, and puts it in `taken`:
/// after each put it reads again at once, and that read waits until the
/// root answers (comlink's reader, which reads the next message while the
/// dispatcher answers this one).
fn takeInherited(io: Io, file: Io.File, taken: *Taken) !void {
    var buffer: [16]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    while (true) {
        const byte = reader.interface.takeByte() catch |err| switch (err) {
            error.EndOfStream => return,
            else => |e| return e,
        };
        try taken.putOne(io, byte);
    }
}

/// Writes one byte to `server` from a thread outside the runtime, once the
/// reader has had time to wait in its read.
fn writeLater(server: std.os.windows.HANDLE) void {
    testing.io.sleep(.fromMilliseconds(200), .awake) catch {};
    const file: Io.File = .{ .handle = server, .flags = .{ .nonblocking = false } };
    file.writeStreamingAll(testing.io, "x") catch {};
}

/// Ends the root's waits once 10 s have passed: a byte that never reaches
/// it fails the test rather than hangs it.
fn closeLate(io: Io, taken: *Taken) Io.Cancelable!void {
    try io.sleep(.fromSeconds(10), .awake);
    taken.close(io);
}

/// The next byte the reader took, or `error.InheritedPipeNeverRead` once
/// the deadline closed the queue.
fn nextTaken(io: Io, taken: *Taken) !u8 {
    return taken.getOne(io) catch |err| switch (err) {
        error.Closed => error.InheritedPipeNeverRead,
        error.Canceled => error.Canceled,
    };
}

/// A program's standard input as conduit and std's spawn give it: the
/// client end of a pipe opened for synchronous calls, inherited, read by a
/// task while the root waits for what it takes (comlink's reader and
/// dispatcher). Its first byte comes from a plain thread once the reader
/// waits; the root answers each byte it gets with the next, from its own
/// end, while the reader already waits in its next read. `workers`: null
/// for the runtime's default.
fn readsInheritedPipe(workers: ?u16) !void {
    // std's pipe is analyzed only for Windows.
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    try skipOffWindows();
    var r: Runtime = undefined;
    try r.init(testing.allocator, .{ .workers = workers, .environ = testing.environ });
    defer r.deinit();
    const io = r.io();
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const ends = try threaded.windowsCreatePipe(.{
        .server = .{ .mode = .{ .IO = .SYNCHRONOUS_NONALERT } },
        .client = .{ .attributes = .{ .INHERIT = true }, .mode = .{ .IO = .SYNCHRONOUS_NONALERT } },
        .outbound = true,
    });
    defer std.os.windows.CloseHandle(ends[1]);
    var storage: [4]u8 = undefined;
    var taken: Taken = .init(&storage);
    var deadline = try io.concurrent(closeLate, .{ io, &taken });
    defer deadline.cancel(io) catch {};
    var reading = try io.concurrent(takeInherited, .{ io, Io.File{ .handle = ends[1], .flags = .{ .nonblocking = false } }, &taken });
    defer reading.cancel(io) catch {};
    // Closed before the reader is cancelled: a read it still waits in ends.
    var server_open = true;
    defer if (server_open) std.os.windows.CloseHandle(ends[0]);
    const writer = try std.Thread.spawn(.{}, writeLater, .{ends[0]});
    defer writer.join();
    try testing.expectEqual(@as(u8, 'x'), try nextTaken(io, &taken));
    // Answered from the root: the reader, waiting in its next read, takes it.
    const server: Io.File = .{ .handle = ends[0], .flags = .{ .nonblocking = false } };
    try server.writeStreamingAll(testing.io, "y");
    try testing.expectEqual(@as(u8, 'y'), try nextTaken(io, &taken));
    // The pipe closed: the reader ends.
    std.os.windows.CloseHandle(ends[0]);
    server_open = false;
    try reading.await(io);
}
test "a task reads a synchronous pipe it inherits while the root waits for it, on two workers" {
    try readsInheritedPipe(2);
}

test "a task reads a synchronous pipe it inherits while the root waits for it, on the default workers" {
    try readsInheritedPipe(null);
}
