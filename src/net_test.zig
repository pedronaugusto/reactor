//! The networking extensions on std's `Io.Threaded` (their fallbacks) and
//! on shakedown's layers, which stand in for an `Io` with no task to spare
//! and a lookup with too many answers.
const builtin = @import("builtin");
const std = @import("std");
const aegis = @import("aegis");
const testing = std.testing;
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const shakedown = @import("shakedown");

const reactor = @import("reactor.zig");
const net = reactor.net;
const stub = @import("ops/resolve.zig");
const cancel = @import("testing/cancel.zig");
const backends = @import("testing/backends.zig");
const unix_sockets = @import("testing/unix.zig");
const Raised = @import("sync/Raised.zig");
const afd = @import("sys/afd.zig");
const Seam = @import("reactor.testing").Seam;

fn ms(n: i64) Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(n), .clock = .awake } };
}

/// An `Io` with no task to spare.
const Serial = shakedown.Layer(u8, .{
    .concurrent = struct {
        fn concurrent(_: ?*anyopaque, _: usize, _: std.mem.Alignment, _: []const u8, _: std.mem.Alignment, _: *const fn (*const anyopaque, *anyopaque) void) Io.ConcurrentError!*Io.AnyFuture {
            return error.ConcurrencyUnavailable;
        }
    }.concurrent,
    .groupConcurrent = struct {
        fn groupConcurrent(_: ?*anyopaque, _: *Io.Group, _: []const u8, _: std.mem.Alignment, _: *const fn (*const anyopaque) void) Io.ConcurrentError!void {
            return error.ConcurrencyUnavailable;
        }
    }.groupConcurrent,
});

// connect

test "connect on Threaded connects, with a timeout and without" {
    const io = testing.io;
    var listener = try (try IpAddress.parse("127.0.0.1", 0)).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var connected = try net.connect(io, &listener.socket.address, .{ .timeout = ms(5000) });
    defer connected.stream.deinit(io);
    var plain = try net.connect(io, &listener.socket.address, .{});
    plain.stream.deinit(io);
}

/// That `connect` refused with `ConcurrencyUnavailable`; a connection it
/// made is a failure, closed.
fn expectRefused(io: Io, result: anytype) !void {
    if (result) |made| {
        var connected = made;
        connected.stream.deinit(io);
        return error.TestUnexpectedResult;
    } else |err| try testing.expectEqual(@as(anyerror, error.ConcurrencyUnavailable), @as(anyerror, err));
}

test "connect with a timeout and no task to spare is refused before it starts, never run unbounded" {
    const io = testing.io;
    var listener = try (try IpAddress.parse("127.0.0.1", 0)).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var serial: Serial = .init(io, 0);
    try expectRefused(io, net.connect(serial.io(), &listener.socket.address, .{ .timeout = ms(5000) }));
    // With no timeout asked, nothing needs a task: it connects.
    var plain = try net.connect(serial.io(), &listener.socket.address, .{});
    plain.stream.deinit(io);
}

test "connect with a timeout on Threaded needs no task on POSIX, where the wait keeps it" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest; // there a task keeps it
    var threaded: Io.Threaded = .init(testing.allocator, .{ .concurrent_limit = .nothing });
    defer threaded.deinit();
    const io = threaded.io();
    var listener = try (try IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    var connected = try net.connect(io, &listener.socket.address, .{ .timeout = ms(5000) });
    connected.stream.deinit(io);
}

test "a connect that signals interrupt on Threaded connects" {
    if (comptime !builtin.target.os.tag.isBSD()) return error.SkipZigTest;
    const io = testing.io;
    var listener = try (try IpAddress.parse("127.0.0.1", 0)).listen(io, .{});
    defer listener.deinit(io);
    // The signal `Io.Threaded` cancels a task with, once a connect, each a
    // little later after its start than the last, so that some land inside
    // it. One a connect: a thread sent them without end may never run.
    const Signals = struct {
        const over = std.math.maxInt(u32);
        fn send(to: std.c.pthread_t, started: *const std.atomic.Value(u32)) void {
            var last: u32 = 0;
            while (true) {
                const round = started.load(.acquire);
                if (round == over) return;
                if (round == last) {
                    std.atomic.spinLoopHint();
                    continue;
                }
                last = round;
                for (0..(round % 100) * 50) |_| std.atomic.spinLoopHint();
                _ = std.c.pthread_kill(to, .IO);
            }
        }
    };
    var started: std.atomic.Value(u32) = .init(0);
    const sender = try std.Thread.spawn(.{}, Signals.send, .{ std.c.pthread_self(), &started });
    defer sender.join();
    defer started.store(Signals.over, .release);
    for (1..1001) |round| {
        started.store(@intCast(round), .release);
        var connected = try net.connect(io, &listener.socket.address, .{ .timeout = if (round % 2 == 0) .none else ms(5000) });
        defer connected.stream.deinit(io);
        const accepted = try listener.accept(io);
        accepted.close(io);
    }
}

test "a connect that hangs ends at its deadline, and the attempt is cancelled" {
    const Hang = struct {
        var connecting: Io.Event = .unset;
        var canceled: std.atomic.Value(bool) = .init(false);
        fn connect(_: ?*anyopaque, _: *const IpAddress, _: IpAddress.ConnectOptions) IpAddress.ConnectError!Io.net.Socket {
            connecting.set(testing.io);
            var never: Io.Event = .unset;
            never.wait(testing.io) catch |err| {
                canceled.store(true, .release);
                return err;
            };
            unreachable; // unreachable: nothing sets `never`
        }
    };
    const Hanging = shakedown.Layer(u8, .{ .netConnectIp = Hang.connect });
    var clock: shakedown.Clock = .init(testing.io, .{});
    var hanging: Hanging = .init(clock.io(), 0);
    const Run = struct {
        fn run(io: Io, out: *net.ConnectError!net.Connected) void {
            const address: IpAddress = .{ .ip4 = .loopback(1) };
            out.* = net.connect(io, &address, .{ .timeout = .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } } });
        }
    };
    var result: net.ConnectError!net.Connected = undefined;
    var task = testing.io.concurrent(Run.run, .{ hanging.io(), &result }) catch return error.SkipZigTest;
    defer task.cancel(testing.io);
    try Hang.connecting.waitTimeout(testing.io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
    try clock.awaitArmed(1, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
    clock.advance(.fromMilliseconds(199));
    try testing.expect(!Hang.canceled.load(.acquire));
    clock.advance(.fromMilliseconds(1));
    task.await(testing.io);
    try testing.expectError(error.Timeout, result);
    try testing.expect(Hang.canceled.load(.acquire));
}

// resolve

/// Puts a hundred addresses one at a time, as std's libc lookup puts what
/// `getaddrinfo` answered.
fn answerMany(results: *Io.Queue(Io.net.HostName.LookupResult), options: Io.net.HostName.LookupOptions) Io.net.HostName.LookupError!void {
    const io = testing.io;
    defer results.close(io);
    for (0..100) |i| {
        results.putOne(io, .{ .address = .{ .ip4 = .{ .bytes = .{ 10, 0, 0, @intCast(i) }, .port = options.port } } }) catch |err| return switch (err) {
            error.Canceled => error.Canceled,
            error.Closed => unreachable, // unreachable: the queue is closed only by this function
        };
    }
}

const ManyAnswers = shakedown.Layer(u8, .{ .netLookup = struct {
    fn lookup(_: ?*anyopaque, _: Io.net.HostName, results: *Io.Queue(Io.net.HostName.LookupResult), options: Io.net.HostName.LookupOptions) Io.net.HostName.LookupError!void {
        return answerMany(results, options);
    }
}.lookup });

const SerialMany = shakedown.Layer(u8, .{
    .concurrent = struct {
        fn concurrent(_: ?*anyopaque, _: usize, _: std.mem.Alignment, _: []const u8, _: std.mem.Alignment, _: *const fn (*const anyopaque, *anyopaque) void) Io.ConcurrentError!*Io.AnyFuture {
            return error.ConcurrencyUnavailable;
        }
    }.concurrent,
    .netLookup = struct {
        fn lookup(_: ?*anyopaque, _: Io.net.HostName, results: *Io.Queue(Io.net.HostName.LookupResult), options: Io.net.HostName.LookupOptions) Io.net.HostName.LookupError!void {
            return answerMany(results, options);
        }
    }.lookup,
});

test "a name with more addresses than a lookup queue holds resolves without waiting on itself" {
    var many: ManyAnswers = .init(testing.io, 0);
    var storage: [32]IpAddress = undefined;
    const kept = net.resolve(many.io(), "many.example", 80, .{}, &storage) catch |err| switch (err) {
        error.ConcurrencyUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    try testing.expectEqual(storage.len, kept.len);
    try testing.expectEqualSlices(u8, &.{ 10, 0, 0, 0 }, &kept[0].ip4.bytes);

    // Never more than `max_addresses`, however many there is room for.
    var roomy: [2 * net.max_addresses]IpAddress = undefined;
    try testing.expectEqual(net.max_addresses, (try net.resolve(many.io(), "many.example", 80, .{}, &roomy)).len);

    // Without a task, libc's lookup on this one, or none at all: std's run
    // inline would fill its queue and wait forever.
    var serial: SerialMany = .init(testing.io, 0);
    if (builtin.link_libc and builtin.target.os.tag != .windows) {
        const local = try net.resolve(serial.io(), "localhost", 80, .{}, &storage);
        try testing.expectEqual(@as(u16, 80), local[0].getPort());
    } else {
        try testing.expectError(error.ConcurrencyUnavailable, net.resolve(serial.io(), "localhost", 80, .{}, &storage));
    }
    // An address needs no lookup and no task.
    const address = try net.resolve(serial.io(), "[::1]", 443, .{}, &storage);
    try testing.expectEqual(@as(u16, 443), address[0].getPort());
    try testing.expectError(error.NoAddressReturned, net.resolve(serial.io(), "127.0.0.1", 1, .{ .family = .ip6 }, &storage));
    try testing.expectError(error.InvalidHostName, net.resolve(many.io(), "bad name", 1, .{}, &storage));
}

test "a family asked for is kept even where the resolver answers both" {
    const Mixed = shakedown.Layer(u8, .{ .netLookup = struct {
        fn lookup(_: ?*anyopaque, _: Io.net.HostName, results: *Io.Queue(Io.net.HostName.LookupResult), options: Io.net.HostName.LookupOptions) Io.net.HostName.LookupError!void {
            const io = testing.io;
            defer results.close(io);
            const answers: []const Io.net.HostName.LookupResult = &.{
                .{ .address = .{ .ip6 = .{ .bytes = @as([15]u8, @splat(0)) ++ .{1}, .port = options.port } } },
                .{ .address = .{ .ip4 = .loopback(options.port) } },
            };
            results.putAll(io, answers) catch return error.Canceled;
        }
    }.lookup });
    var mixed: Mixed = .init(testing.io, 0);
    var storage: [4]IpAddress = undefined;
    const four = net.resolve(mixed.io(), "dual.example", 80, .{ .family = .ip4 }, &storage) catch |err| switch (err) {
        error.ConcurrencyUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    try testing.expectEqual(@as(usize, 1), four.len);
    try testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &four[0].ip4.bytes);
}

/// The Io's own lookup answering every name with 192.0.2.1, an address of
/// documentation's that no hosts file gives: std's lookup, which on a libc
/// target is libc's, standing in for FreeBSD's, whose hosts source does not
/// find `localhost.` (`stub.absoluteInHosts`).
const OtherLookup = shakedown.Layer(u8, .{ .netLookup = struct {
    fn lookup(_: ?*anyopaque, _: Io.net.HostName, results: *Io.Queue(Io.net.HostName.LookupResult), options: Io.net.HostName.LookupOptions) Io.net.HostName.LookupError!void {
        const io = testing.io;
        defer results.close(io);
        results.putAll(io, &.{.{ .address = .{ .ip4 = .{ .bytes = .{ 192, 0, 2, 1 }, .port = options.port } } }}) catch return error.Canceled;
    }
}.lookup });

fn expectAddresses(want: []const IpAddress, got: []const IpAddress) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expect(w.eql(&g));
}

test "on a libc target an absolute name the hosts file has is answered from it, before the Io's lookup, which a relative name and one the file lacks still reach" {
    var other: OtherLookup = .init(testing.io, 0);
    var storage: [8]IpAddress = undefined;
    const answered = net.resolve(other.io(), "absent.invalid.", 80, .{}, &storage) catch |err| switch (err) {
        error.ConcurrencyUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    const asked: []const IpAddress = &.{.{ .ip4 = .{ .bytes = .{ 192, 0, 2, 1 }, .port = 80 } }};
    try expectAddresses(asked, answered);
    try expectAddresses(asked, try net.resolve(other.io(), "localhost", 80, .{}, &storage));
    // What this machine's hosts file gives `localhost`, as the stub reads
    // it; a machine whose file lacks it (none, or no libc) asks the Io.
    var hosts: [8]IpAddress = undefined;
    var canonical: stub.Name = .{};
    const in_hosts = try stub.absoluteInHosts(testing.io, "localhost.", 80, null, &hosts, &canonical);
    // Ranked, as `net.resolve` ranks them.
    if (in_hosts) |n| try stub.order.sort(testing.io, hosts[0..n]);
    try testing.expectEqual(@as(?usize, null), try stub.absoluteInHosts(testing.io, "localhost", 80, null, &hosts, &canonical));
    const from_file = builtin.link_libc and builtin.target.os.tag != .windows and in_hosts != null;
    try expectAddresses(if (from_file) hosts[0..in_hosts.?] else asked, try net.resolve(other.io(), "localhost.", 80, .{}, &storage));
    if (from_file) try testing.expectEqualStrings("localhost", canonical.bytes[0..canonical.len]);
}

test "a host that is an address is one, IPv6 brackets allowed, and a name is not" {
    try testing.expectEqual(@as(u16, 443), net.literal("[::1]", 443).?.getPort());
    try testing.expectEqualSlices(u8, &.{ 10, 0, 0, 7 }, &net.literal("10.0.0.7", 80).?.ip4.bytes);
    try testing.expectEqual(@as(?IpAddress, null), net.literal("example.test", 80));
    try testing.expectEqual(@as(?IpAddress, null), net.literal("[example.test]", 80));
}

// Deadlines

test "a timed read over an Io without concurrent batches drains its fallback" {
    const BatchesUnavailable = shakedown.Layer(u8, .{
        .batchAwaitConcurrent = struct {
            fn awaitBatch(_: ?*anyopaque, _: *Io.Batch, _: Io.Timeout) Io.Batch.AwaitConcurrentError!void {
                return error.ConcurrencyUnavailable;
            }
        }.awaitBatch,
    });
    const base = testing.io;
    var layer: BatchesUnavailable = .init(base, 0);
    const io = layer.io();
    var listener = try (IpAddress{ .ip4 = .loopback(0) }).listen(base, .{});
    defer listener.deinit(base);
    const client = try listener.socket.address.connect(base, .{ .mode = .stream });
    defer client.close(base);
    const server = try listener.accept(base);
    defer server.close(base);
    var out = [_][]const u8{"bounded"};
    _ = try (try base.operate(.{ .net_write = .{ .socket_handle = client.socket.handle, .data = &out } })).net_write;
    var buffer: [32]u8 = @splat(0xa5);
    var data = [_][]u8{&buffer};
    const read: Io.Operation = .{ .net_read = .{ .socket_handle = server.socket.handle, .data = &data } };
    const timed = @import("ops/timeout.zig");
    const received = try (try timed.operate(io, read, ms(5000))).net_read;
    try testing.expectEqualStrings("bounded", buffer[0..received.data_len]);
    try testing.expectError(error.Timeout, timed.operate(io, read, ms(10)));
    // Every read ended before the borrowed buffer can be overwritten.
    @memset(&buffer, 0xa5);
    try base.sleep(.fromMilliseconds(20), .awake);
    for (buffer) |byte| try testing.expectEqual(@as(u8, 0xa5), byte);
}

test "a deadline passed ends the operation and poisons its socket" {
    const io = testing.io;
    var listener = try (try IpAddress.parse("127.0.0.1", 0)).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var watch: net.Deadlines.Watch = .init(stream.socket.handle);

    var buffer: [16]u8 = undefined;
    var data: [1][]u8 = .{&buffer};
    const read: Io.Operation = .{ .net_read = .{ .socket_handle = stream.socket.handle, .data = &data } };
    // A read that never gets an answer ends at its deadline.
    const start = Io.Clock.awake.now(io);
    try testing.expectError(error.Timeout, net.Deadlines.operate(io, &watch, read, .{ .clock = .awake, .raw = start.addDuration(.fromMilliseconds(40)) }));
    try testing.expect(watch.fired.raised(.acquire));
    // The socket is poisoned: the next operation reports the deadline.
    try testing.expectError(error.Timeout, net.Deadlines.operate(io, &watch, read, .{ .clock = .awake, .raw = start.addDuration(.fromSeconds(60)) }));
}

/// An `Io` with no task to spare and no bound of its own on an operation.
const Unbounding = shakedown.Layer(u8, .{
    .concurrent = struct {
        fn concurrent(_: ?*anyopaque, _: usize, _: std.mem.Alignment, _: []const u8, _: std.mem.Alignment, _: *const fn (*const anyopaque, *anyopaque) void) Io.ConcurrentError!*Io.AnyFuture {
            return error.ConcurrencyUnavailable;
        }
    }.concurrent,
    .groupConcurrent = struct {
        fn groupConcurrent(_: ?*anyopaque, _: *Io.Group, _: []const u8, _: std.mem.Alignment, _: *const fn (*const anyopaque) void) Io.ConcurrentError!void {
            return error.ConcurrencyUnavailable;
        }
    }.groupConcurrent,
    .batchAwaitConcurrent = struct {
        fn awaitBatch(_: ?*anyopaque, _: *Io.Batch, _: Io.Timeout) Io.Batch.AwaitConcurrentError!void {
            return error.ConcurrencyUnavailable;
        }
    }.awaitBatch,
});

test "a datagram send with no task to run it in and no bound of the Io's own is refused, and never starts" {
    const base = testing.io;
    var layer: Unbounding = .init(base, 0);
    const io = layer.io();
    const sender = try (IpAddress{ .ip4 = .loopback(0) }).bind(base, .{ .mode = .dgram });
    defer sender.close(base);
    const receiver = try (IpAddress{ .ip4 = .loopback(0) }).bind(base, .{ .mode = .dgram });
    defer receiver.close(base);
    var watch: net.Deadlines.Watch = .init(sender.handle);
    var outgoing: [1]Io.net.OutgoingMessage = .{.{ .address = &receiver.address, .data_ptr = "never".ptr, .data_len = 5 }};
    const send: Io.Operation = .{ .net_send = .{ .socket_handle = sender.handle, .messages = &outgoing, .flags = .{} } };
    const later = Io.Clock.awake.now(base).addDuration(.fromSeconds(5));
    try testing.expectError(error.ConcurrencyUnavailable, net.Deadlines.operate(io, &watch, send, .{ .clock = .awake, .raw = later }));
    try testing.expect(!watch.fired.raised(.acquire));
    // Nothing was sent: the receiver's deadline ends its wait empty.
    var into: net.Deadlines.Watch = .init(receiver.handle);
    var message: Io.net.IncomingMessage = .init;
    var buffer: [16]u8 = undefined;
    const receive: Io.Operation = .{ .net_receive = .{ .socket_handle = receiver.handle, .message_buffer = (&message)[0..1], .data_buffer = &buffer, .flags = .{} } };
    try testing.expectError(error.Timeout, net.Deadlines.operate(base, &into, receive, .{ .clock = .awake, .raw = Io.Clock.awake.now(base).addDuration(.fromMilliseconds(50)) }));
}

test "a datagram of no bytes is sent on a runtime, and arrives as one of its own" {
    if (!@import("Scheduler.zig").supported) return error.SkipZigTest;
    var r: reactor.Runtime = undefined;
    r.init(testing.allocator, .{ .max_tasks = 64, .stack_size = .fromRaw(256 << 10) }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    defer r.deinit();
    const io = r.io();
    const sender = try (IpAddress{ .ip4 = .loopback(0) }).bind(io, .{ .mode = .dgram });
    defer sender.close(io);
    const receiver = try (IpAddress{ .ip4 = .loopback(0) }).bind(io, .{ .mode = .dgram });
    defer receiver.close(io);
    for ([_][]const u8{ "", "after" }) |bytes| {
        try sender.send(io, &receiver.address, bytes);
        var buffer: [16]u8 = undefined;
        const got = try receiver.receiveTimeout(io, &buffer, .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } });
        try testing.expectEqualStrings(bytes, got.data);
    }
}

fn streamRead(base: Io, io: Io) !void {
    var listener = try (IpAddress{ .ip4 = .loopback(0) }).listen(base, .{});
    defer listener.deinit(base);
    const client = try listener.socket.address.connect(base, .{ .mode = .stream });
    defer client.close(base);
    const server = try listener.accept(base);
    defer server.close(base);
    var watch: net.Deadlines.Watch = .init(server.socket.handle);
    var buffer: [16]u8 = undefined;
    var data: [1][]u8 = .{&buffer};
    const read: Io.Operation = .{ .net_read = .{ .socket_handle = server.socket.handle, .data = &data } };
    // Bytes that came are read, though no task could race the read.
    var out = [_][]const u8{"served"};
    _ = try (try base.operate(.{ .net_write = .{ .socket_handle = client.socket.handle, .data = &out } })).net_write;
    const got = try (try net.Deadlines.operate(io, &watch, read, .{ .clock = .awake, .raw = Io.Clock.awake.now(base).addDuration(.fromSeconds(5)) })).net_read;
    try testing.expectEqualStrings("served", buffer[0..got.data_len]);
    try testing.expect(!watch.fired.raised(.acquire));
    // None come: the read ends at its deadline, the socket poisoned.
    const start = Io.Clock.awake.now(base);
    try testing.expectError(error.Timeout, net.Deadlines.operate(io, &watch, read, .{ .clock = .awake, .raw = start.addDuration(.fromMilliseconds(50)) }));
    try testing.expect(watch.fired.raised(.acquire));
    try testing.expect(start.durationTo(Io.Clock.awake.now(base)).nanoseconds < 5 * std.time.ns_per_s);
}

test "with no task to spare, a stream read is served when bytes come and ends at its deadline" {
    const base = testing.io;
    // Bounded by the Io where it can (Io.Threaded on POSIX)...
    var serial: Serial = .init(base, 0);
    try streamRead(base, serial.io());
    // ...and on the calling thread where it cannot.
    var unbounding: Unbounding = .init(base, 0);
    try streamRead(base, unbounding.io());
}

fn largeWrite(base: Io, io: Io) !void {
    var listener = try (IpAddress{ .ip4 = .loopback(0) }).listen(base, .{});
    defer listener.deinit(base);
    const client = try listener.socket.address.connect(base, .{ .mode = .stream });
    defer client.close(base);
    // The peer never reads: once both buffers are full nothing more is taken.
    const server = try listener.accept(base);
    defer server.close(base);
    var watch: net.Deadlines.Watch = .init(client.socket.handle);
    const chunk = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(chunk);
    @memset(chunk, 'w');
    var out = [_][]const u8{chunk};
    const write: Io.Operation = .{ .net_write = .{ .socket_handle = client.socket.handle, .data = &out } };
    const start = Io.Clock.awake.now(base);
    const deadline: Io.Clock.Timestamp = .{ .clock = .awake, .raw = start.addDuration(.fromMilliseconds(300)) };
    // Each write takes what the socket takes, and may be short; the one
    // that finds no room left waits for it until the deadline.
    var sent: usize = 0;
    const ended = while (sent < 1 << 30) {
        const result = net.Deadlines.operate(io, &watch, write, deadline) catch |err| break err;
        sent += try result.net_write;
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(error.Timeout, ended);
    try testing.expect(sent > 0);
    try testing.expect(watch.fired.raised(.acquire));
    try testing.expect(start.durationTo(Io.Clock.awake.now(base)).nanoseconds < 5 * std.time.ns_per_s);
}

test "with no task to spare, a large write to a peer that stops reading ends at its deadline" {
    const base = testing.io;
    // Bounded by the Io where it can (Io.Threaded on POSIX)...
    var serial: Serial = .init(base, 0);
    try largeWrite(base, serial.io());
    // ...and on the calling thread where it cannot.
    var unbounding: Unbounding = .init(base, 0);
    try largeWrite(base, unbounding.io());
}

fn readOutside(io: Io, out: *anyerror!void) void {
    out.* = streamRead(io, io);
}

fn writeOutside(io: Io, out: *anyerror!void) void {
    out.* = largeWrite(io, io);
}

test "a deadline of a thread outside the runtime ends its read and its write on a runtime's Io" {
    if (!@import("Scheduler.zig").supported) return error.SkipZigTest;
    var r: reactor.Runtime = undefined;
    try r.init(testing.allocator, .{ .workers = 1, .max_tasks = 64, .stack_size = .fromRaw(256 << 10) });
    defer r.deinit();
    inline for (.{ readOutside, writeOutside }) |run| {
        var result: anyerror!void = error.TestUnexpectedResult;
        const thread = try std.Thread.spawn(.{}, run, .{ r.io(), &result });
        thread.join();
        try result;
    }
}

test "a deadline ends a receive on a datagram socket no one sends to" {
    // A datagram socket has no connection a shutdown could end, so the
    // deadline ends the receive itself.
    const io = testing.io;
    const socket = try (IpAddress{ .ip4 = .loopback(0) }).bind(io, .{ .mode = .dgram });
    defer socket.close(io);
    var watch: net.Deadlines.Watch = .init(socket.handle);
    var message: Io.net.IncomingMessage = .init;
    var buffer: [64]u8 = undefined;
    const receive: Io.Operation = .{ .net_receive = .{ .socket_handle = socket.handle, .message_buffer = (&message)[0..1], .data_buffer = &buffer, .flags = .{} } };
    const start = Io.Clock.awake.now(io);
    try testing.expectError(error.Timeout, net.Deadlines.operate(io, &watch, receive, .{ .clock = .awake, .raw = start.addDuration(.fromMilliseconds(40)) }));
    try testing.expect(watch.fired.raised(.acquire));
    try testing.expect(start.durationTo(Io.Clock.awake.now(io)).nanoseconds < 5 * std.time.ns_per_s);
}

/// An `Io` whose datagram receive reports its cancel as Windows'
/// `Io.Threaded` does: inside the result, `.{ error.Canceled, 0 }`, where
/// POSIX's returns `error.Canceled`.
const CancelInside = shakedown.Layer(u8, .{
    .operate = struct {
        fn operate(_: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
            if (operation != .net_receive) return testing.io.vtable.operate(testing.io.userdata, operation);
            var never: Io.Event = .unset;
            never.wait(testing.io) catch |err| switch (err) {
                error.Canceled => return .{ .net_receive = .{ error.Canceled, 0 } },
            };
            unreachable; // unreachable: nothing sets `never`
        }
    }.operate,
});

test "a deadline ends a receive whose cancel the Io reports inside the result, as Windows' does" {
    var layer: CancelInside = .init(testing.io, 0);
    const io = layer.io();
    const socket = try (IpAddress{ .ip4 = .loopback(0) }).bind(testing.io, .{ .mode = .dgram });
    defer socket.close(testing.io);
    var watch: net.Deadlines.Watch = .init(socket.handle);
    var message: Io.net.IncomingMessage = .init;
    var buffer: [64]u8 = undefined;
    const receive: Io.Operation = .{ .net_receive = .{ .socket_handle = socket.handle, .message_buffer = (&message)[0..1], .data_buffer = &buffer, .flags = .{} } };
    const start = Io.Clock.awake.now(testing.io);
    // The cancel the deadline made is the deadline's, never a receive that
    // finished with nothing.
    try testing.expectError(error.Timeout, net.Deadlines.operate(io, &watch, receive, .{ .clock = .awake, .raw = start.addDuration(.fromMilliseconds(40)) }));
    try testing.expect(watch.fired.raised(.acquire));
}

// abort

fn readOne(io: Io, socket: Io.net.Socket.Handle) !usize {
    var buffer: [16]u8 = undefined;
    var data: [1][]u8 = .{&buffer};
    const result = try io.operate(.{ .net_read = .{ .socket_handle = socket, .data = &data } });
    return (try result.net_read).data_len;
}

test "abort ends a read another task waits in" {
    const io = testing.io;
    var listener = try (try IpAddress.parse("127.0.0.1", 0)).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var reading = io.concurrent(readOne, .{ io, stream.socket.handle }) catch return error.SkipZigTest;
    try io.sleep(.fromMilliseconds(10), .awake);
    net.abort(io, stream.socket.handle);
    // End of stream, or an error: either way, not waiting.
    if (reading.await(io)) |n| try testing.expectEqual(@as(usize, 0), n) else |_| {}
}

/// A read of one, that says when it has ended.
fn readToEnd(io: Io, socket: Io.net.Socket.Handle, over: *Raised) !usize {
    defer aegis.assert.invariant(!over.raise(.release), "one read ends once");
    return readOne(io, socket);
}

/// Aborts `socket` with this task's cancel asked for and not yet reported,
/// which the next cancelation point still reports.
fn abortCanceled(io: Io, socket: Io.net.Socket.Handle) Io.Cancelable!void {
    cancel.requested(io);
    net.abort(io, socket);
    return io.checkCancel();
}

/// `through` is the `Io` the abort is called with, over `io` or `io` itself.
fn abortWithCancelDue(io: Io, through: Io) !void {
    var listener = try (try IpAddress.parse("127.0.0.1", 0)).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var over: Raised = .{};
    var reading = io.concurrent(readToEnd, .{ io, stream.socket.handle, &over }) catch return error.SkipZigTest;
    defer if (reading.cancel(io)) |_| {} else |_| {}; // how it ended is checked below
    var aborting = io.concurrent(abortCanceled, .{ through, stream.socket.handle }) catch return error.SkipZigTest;
    try testing.expectError(error.Canceled, aborting.cancel(io));
    for (0..1000) |_| {
        if (over.raised(.acquire)) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    // Ended by the abort: the cancel here only takes what it ended with.
    if (reading.cancel(io)) |n| try testing.expectEqual(@as(usize, 0), n) else |err| try testing.expect(err != error.Canceled);
}

test "abort ends a read another task waits in when its caller's cancel is asked for, and the cancel stays asked for" {
    try abortWithCancelDue(testing.io, testing.io);
    // Under a hooked `Io` the abort is the `Io`'s own shutdown, which on
    // Windows leaves a waiting read to the peer.
    if (builtin.target.os.tag != .windows) {
        var s: Seam = undefined;
        s.init(testing.io);
        try abortWithCancelDue(testing.io, s.io());
    }
    if (!@import("Scheduler.zig").supported) return;
    var r: reactor.Runtime = undefined;
    r.init(testing.allocator, .{ .workers = 2, .max_tasks = 64 }) catch |err| switch (err) {
        error.BackendUnavailable => return,
        else => |e| return e,
    };
    defer r.deinit();
    try abortWithCancelDue(r.io(), r.io());
}

test "abort of a connection its peer reset takes the reset as the end it already is" {
    // Windows's abort is AFD's, which names a reset in its status.
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var listener = try (try IpAddress.parse("127.0.0.1", 0)).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    const peer = try listener.accept(io);
    // The peer closed lingering for no time resets the connection in place of closing it.
    const abortive: std.posix.system.linger = .{ .onoff = 1, .linger = 0 };
    try std.posix.setsockopt(peer.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.LINGER, std.mem.asBytes(&abortive));
    peer.close(io);
    try io.sleep(.fromMilliseconds(10), .awake);
    // The reset is the end the waits already had, whatever the system answers the shutdown:
    // ENOTCONN on Darwin and Linux, ECONNRESET on FreeBSD where the reset lands as it runs
    // (sys/socket.zig names both); never a refusal that stops a Debug build.
    net.abort(io, stream.socket.handle);
}

test {
    _ = @import("sys/socket.zig");
}

// reset

/// A connection over loopback whose far end takes 20 KB and is then reset:
/// the reads that follow fail before they ever say the end. On Darwin, which
/// may lose the reset of bytes no peer has acknowledged (`net.reset`), the far
/// end takes them and answers first.
fn resetIsNoEnd(io: Io) !void {
    var listener = try (try IpAddress.parse("127.0.0.1", 0)).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const peer = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer peer.close(io);
    var taken: usize = 0;
    {
        const stream = try listener.accept(io);
        defer net.reset(io, stream.socket);
        var buffer: [1024]u8 = undefined;
        var writer = stream.writer(io, &buffer);
        try writer.interface.splatByteAll('a', 20 << 10);
        try writer.interface.flush();
        if (builtin.target.os.tag.isDarwin()) {
            while (taken < 20 << 10) taken += try readOne(io, peer.socket.handle);
            var answer = peer.writer(io, &.{});
            try answer.interface.writeAll("k");
            try testing.expectEqual(1, try readOne(io, stream.socket.handle));
        }
    }
    while (readOne(io, peer.socket.handle)) |n| {
        if (n == 0) return error.CleanEnd;
        taken += n;
    } else |err| try testing.expectEqual(@as(anyerror, error.ConnectionResetByPeer), @as(anyerror, err));
    try testing.expect(taken <= 20 << 10);
}

test "a connection ended by reset is an error to its peer, never the end" {
    try resetIsNoEnd(testing.io);
}

test "a connection ended by reset is an error to its peer on a runtime too" {
    if (!@import("Scheduler.zig").supported) return error.SkipZigTest;
    var r: reactor.Runtime = undefined;
    r.init(testing.allocator, .{ .max_tasks = 64, .stack_size = .fromRaw(256 << 10) }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    defer r.deinit();
    try resetIsNoEnd(r.io());
}

test "reset of a connection its peer reset closes it" {
    const io = testing.io;
    var listener = try (try IpAddress.parse("127.0.0.1", 0)).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    net.reset(io, (try listener.accept(io)).socket);
    try io.sleep(.fromMilliseconds(10), .awake);
    net.reset(io, stream.socket);
    if (builtin.target.os.tag == .windows) return;
    const posix = std.posix;
    try testing.expectEqual(posix.E.BADF, posix.errno(posix.system.fcntl(stream.socket.handle, posix.F.GETFD, @as(usize, 0))));
}

// Receiver

test "a receiver holds no buffer while idle and lends one per read" {
    const io = testing.io;
    var listener = try (try IpAddress.parse("127.0.0.1", 0)).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const server = try listener.accept(io);
    defer server.close(io);

    var pool: net.Receiver.Pool = try .init(testing.allocator, io, .{ .buffer_len = .fromRaw(64), .buffers = 1 });
    defer pool.deinit(testing.allocator, io);
    var receiver: net.Receiver = .init(io, &pool, server.socket.handle);
    defer receiver.deinit(io);

    try testing.expectError(error.Timeout, receiver.next(io, ms(10)));
    var out: [16]u8 = undefined;
    var writer = client.writer(io, &out);
    try writer.interface.writeAll("pooled");
    try writer.interface.flush();
    const got = try receiver.next(io, ms(5000));
    try testing.expectEqualStrings("pooled", got);
    // The pool's one buffer is lent: another receiver with data waiting
    // finds none.
    var other: net.Receiver = .init(io, &pool, client.socket.handle);
    defer other.deinit(io);
    var back: [16]u8 = undefined;
    var server_writer = server.writer(io, &back);
    try server_writer.interface.writeAll("x");
    try server_writer.interface.flush();
    try testing.expectError(error.SystemResources, other.next(io, ms(5000)));
    receiver.release(got);
    const x = try other.next(io, ms(5000));
    try testing.expectEqualStrings("x", x);
    other.release(x);
    try writer.interface.writeAll("again");
    try writer.interface.flush();
    try testing.expectEqualStrings("again", try receiver.next(io, ms(5000)));
    // End of stream once the peer shuts its side.
    try client.shutdown(io, .send);
    try testing.expectError(error.EndOfStream, receiver.next(io, ms(5000)));
}

test "connect with a task for its timer and none for its attempt is refused" {
    const OneTask = struct {
        var attempts: std.atomic.Value(u32) = .init(0);
        fn concurrent(_: ?*anyopaque, group: *Io.Group, context: []const u8, alignment: std.mem.Alignment, start: *const fn (*const anyopaque) void) Io.ConcurrentError!void {
            if (attempts.fetchAdd(1, .monotonic) != 0) return error.ConcurrencyUnavailable;
            const base = testing.io;
            return base.vtable.groupConcurrent(base.userdata, group, context, alignment, start);
        }
    };
    const OnlyConnect = shakedown.Layer(u8, .{ .groupConcurrent = OneTask.concurrent });
    var layer: OnlyConnect = .init(testing.io, 0);
    var listener = try (try IpAddress.parse("127.0.0.1", 0)).listen(testing.io, .{ .reuse_address = true });
    defer listener.deinit(testing.io);
    try expectRefused(testing.io, net.connect(layer.io(), &listener.socket.address, .{ .timeout = ms(5000) }));
}

test "connect binds its requested local endpoint" {
    const io = testing.io;
    var listener = try (try IpAddress.parse("127.0.0.1", 0)).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var result = try net.connect(io, &listener.socket.address, .{ .local_address = .{ .ip4 = .loopback(0) }, .timeout = ms(5000) });
    defer result.stream.deinit(io);
    try testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &result.stream.borrow().socket.address.ip4.bytes);
    try testing.expect(result.stream.borrow().socket.address.getPort() != 0);
}

/// A Unix listener: std's on POSIX; on Windows Winsock's, as Git for
/// Windows' daemons listen (std 0.17's Windows listen drives AFD itself,
/// which the system refuses in a process that has not used AF_UNIX through
/// Winsock).
const UnixListener = if (builtin.target.os.tag == .windows) struct {
    handle: Socket,

    const Socket = std.os.windows.HANDLE;
    const ws2_32 = std.os.windows.ws2_32;
    extern "ws2_32" fn WSAStartup(version: u16, data: *anyopaque) callconv(.winapi) c_int;
    extern "ws2_32" fn socket(family: c_int, kind: c_int, protocol: c_int) callconv(.winapi) Socket;
    extern "ws2_32" fn bind(s: Socket, name: *const anyopaque, len: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn listen(s: Socket, backlog: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn accept(s: Socket, name: ?*anyopaque, len: ?*c_int) callconv(.winapi) Socket;
    extern "ws2_32" fn recv(s: Socket, buf: [*]u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn closesocket(s: Socket) callconv(.winapi) c_int;

    fn open(_: Io, address: *const Io.net.UnixAddress) !@This() {
        var data: [512]u8 align(8) = undefined;
        if (WSAStartup(0x202, &data) != 0) return error.SystemResources;
        const handle = socket(ws2_32.AF.UNIX, ws2_32.SOCK.STREAM, 0);
        if (@intFromPtr(handle) == std.math.maxInt(usize)) return error.Unexpected;
        errdefer _ = closesocket(handle);
        var name: ws2_32.sockaddr.un = .{ .path = @splat(0) };
        @memcpy(name.path[0..address.path.len], address.path);
        const len: c_int = @intCast(@offsetOf(ws2_32.sockaddr.un, "path") + address.path.len + 1);
        if (bind(handle, &name, len) != 0 or listen(handle, 4) != 0) return error.Unexpected;
        return .{ .handle = handle };
    }

    /// The first connection's first `out.len` bytes.
    fn read(l: *@This(), _: Io, out: []u8) !void {
        const peer = accept(l.handle, null, null);
        if (@intFromPtr(peer) == std.math.maxInt(usize)) return error.Unexpected;
        defer _ = closesocket(peer);
        var n: usize = 0;
        while (n < out.len) {
            const got = recv(peer, out[n..].ptr, @intCast(out.len - n), 0);
            if (got <= 0) return error.EndOfStream;
            n += @intCast(got);
        }
    }

    fn close(l: *@This(), _: Io) void {
        _ = closesocket(l.handle);
    }
} else struct {
    server: Io.net.Server,

    fn open(io: Io, address: *const Io.net.UnixAddress) !@This() {
        return .{ .server = try address.listen(io, .{}) };
    }

    /// The first connection's first `out.len` bytes.
    fn read(l: *@This(), io: Io, out: []u8) !void {
        const stream = try l.server.accept(io);
        defer stream.close(io);
        var buffer: [16]u8 = undefined;
        var reader = stream.reader(io, &buffer);
        try reader.interface.readSliceAll(out);
    }

    fn close(l: *@This(), io: Io) void {
        l.server.deinit(io);
    }
};

test "connectUnix reaches a listener, and names a refused connect and a missing path as std does, on Threaded too" {
    if (!Io.net.has_unix_sockets) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // On POSIX from the working directory, where tmpDir made it, so the path
    // fits a socket address wherever the tree is. AFD takes an absolute
    // path, written with /, as git writes a socket path; Windows takes either.
    const root = if (builtin.target.os.tag == .windows) root: {
        const real = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        std.mem.replaceScalar(u8, real, '\\', '/');
        break :root real;
    } else try gpa.print(".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer gpa.free(root);
    const path = try gpa.print("{s}/socket", .{root});
    defer gpa.free(path);
    const address = try Io.net.UnixAddress.init(path);
    // No path: a missing file on POSIX; Windows answers it as refused.
    var refused = net.connectUnix(io, &address);
    if (refused) |*stream| {
        stream.deinit(io);
        return error.TestUnexpectedResult;
    } else |err| switch (err) {
        error.FileNotFound => {},
        error.ConnectionRefused => if (builtin.target.os.tag != .windows) return err,
        else => return err,
    }
    // A directory not there on the way.
    const nowhere_path = try gpa.print("{s}/nowhere/socket", .{root});
    defer gpa.free(nowhere_path);
    const nowhere = try Io.net.UnixAddress.init(nowhere_path);
    try testing.expectError(error.FileNotFound, net.connectUnix(io, &nowhere));
    {
        var listener: UnixListener = try .open(io, &address);
        defer listener.close(io);
        var stream = try net.connectUnix(io, &address);
        defer stream.deinit(io);
        try expectNotInherited(stream.borrow().socket.handle);
        var buffer: [16]u8 = undefined;
        var writer = stream.borrow().writer(io, &buffer);
        try writer.interface.writeAll("hello");
        try writer.interface.flush();
        var got: [5]u8 = undefined;
        try listener.read(io, &got);
        try testing.expectEqualStrings("hello", &got);
    }
    // The path a listener left behind, with nothing listening at it.
    try testing.expectError(error.ConnectionRefused, net.connectUnix(io, &address));
}

extern "kernel32" fn GetHandleInformation(handle: std.os.windows.HANDLE, flags: *u32) callconv(.winapi) std.os.windows.BOOL;

/// That no process started from here inherits `socket`, on Windows, where a
/// handle says so itself.
fn expectNotInherited(socket: Io.net.Socket.Handle) !void {
    if (comptime builtin.target.os.tag != .windows) return;
    const handle_flag_inherit = 1;
    var flags: u32 = 0;
    try testing.expect(GetHandleInformation(socket, &flags) != .FALSE);
    try testing.expectEqual(@as(u32, 0), flags & handle_flag_inherit);
}

test "a Unix socket connect on the runtime reaches its listener and carries bytes, on Windows' IOCP over AFD too" {
    if (!Io.net.has_unix_sockets or !@import("Scheduler.zig").supported) return error.SkipZigTest;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = if (builtin.target.os.tag == .windows) root: {
        const real = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
        std.mem.replaceScalar(u8, real, '\\', '/');
        break :root real;
    } else try gpa.print(".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer gpa.free(root);
    const path = try gpa.print("{s}/socket", .{root});
    defer gpa.free(path);
    const address = try Io.net.UnixAddress.init(path);
    var listener: UnixListener = try .open(testing.io, &address);
    defer listener.close(testing.io);
    // The system's own backend: IOCP over AFD on Windows, where the
    // connect binds its unnamed end through AFD before it connects.
    var r: reactor.Runtime = undefined;
    r.init(gpa, .{ .max_tasks = 64, .stack_size = .fromRaw(256 << 10) }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    defer r.deinit();
    const io = r.io();
    var stream = try net.connectUnix(io, &address);
    defer stream.deinit(io);
    try expectNotInherited(stream.borrow().socket.handle);
    var buffer: [16]u8 = undefined;
    var writer = stream.borrow().writer(io, &buffer);
    try writer.interface.writeAll("hello");
    try writer.interface.flush();
    var got: [5]u8 = undefined;
    try listener.read(testing.io, &got);
    try testing.expectEqualStrings("hello", &got);
}

test "isUnix tells a Unix listener and its connection from an IP one" {
    const io = testing.io;
    var ip = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer ip.deinit(io);
    try testing.expectEqual(@as(?bool, false), net.isUnix(io, ip.socket.handle));
    const connected = try ip.socket.address.connect(io, .{ .mode = .stream });
    defer connected.close(io);
    try testing.expectEqual(@as(?bool, false), net.isUnix(io, connected.socket.handle));

    if (!Io.net.has_unix_sockets) return;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [128]u8 = undefined;
    const address = try Io.net.UnixAddress.init(try std.mem.print(&buffer, ".zig-cache/tmp/{s}/is.sock", .{&tmp.sub_path}));
    var listener = try UnixListener.open(io, &address);
    defer listener.close(io);
    try testing.expectEqual(@as(?bool, true), net.isUnix(io, if (@hasField(UnixListener, "server")) listener.server.socket.handle else listener.handle));
    var stream = try net.connectUnix(io, &address);
    defer stream.deinit(io);
    try testing.expectEqual(@as(?bool, true), net.isUnix(io, stream.borrow().socket.handle));
}

/// Checks that `peer` is this process, as far as the system says who it is.
fn expectSelf(peer: net.UnixPeer) !void {
    const process: u32, const user: ?u32, const group: ?u32 = switch (builtin.target.os.tag) {
        .windows => .{ std.os.windows.GetCurrentProcessId(), null, null },
        .linux => .{ @intCast(std.os.linux.getpid()), std.os.linux.geteuid(), std.os.linux.getegid() },
        else => .{ @intCast(std.c.getpid()), std.c.geteuid(), std.c.getegid() },
    };
    try testing.expectEqual(@as(?u32, process), peer.process);
    try testing.expectEqual(user, peer.user);
    try testing.expectEqual(group, peer.group);
}

fn knowsBothEnds(io: Io) anyerror!void {
    const far, const near = try unix_sockets.pair();
    defer near.close(io);
    {
        defer far.close(io);
        for ([_]Io.net.Stream{ far, near }, [_][]const u8{ "accepted", "connecting" }) |end, which| {
            errdefer if (builtin.target.os.tag == .windows) {
                var id: [4]u8 = @splat(0);
                const answer = afd.ioctl(end.socket.handle, 0x58000100, &id); // SIO_AF_UNIX_GETPEERPID
                std.debug.print("the {s} end: status 0x{x}, {d} bytes said, {x} there; this process is {d}\n", .{ which, @backingInt(answer.status), answer.len, &id, std.os.windows.GetCurrentProcessId() });
            };
            try expectSelf(try net.unixPeer(io, end.socket.handle));
        }
    }
    // Windows is not known to say it of an end that has gone.
    if (builtin.target.os.tag == .windows) return;
    const gone = try net.unixPeer(io, near.socket.handle);
    if (!builtin.target.os.tag.isDarwin()) return expectSelf(gone);
    try testing.expectEqual(@as(?u32, null), gone.process);
    try testing.expectEqual(@as(?u32, std.c.geteuid()), gone.user);
}

test "unixPeer names the process at each end of a Unix connection, its user and its group" {
    if (!Io.net.has_unix_sockets) return error.SkipZigTest;
    try backends.onEach(knowsBothEnds);
}

test "unixPeer of an IP socket is refused, and of a Unix one never connected says so" {
    const io = testing.io;
    var server = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer server.deinit(io);
    const connected = try server.socket.address.connect(io, .{ .mode = .stream });
    defer connected.close(io);
    try testing.expectError(error.OptionUnsupported, net.unixPeer(io, connected.socket.handle));

    // Windows' is made by a connect alone here.
    if (comptime builtin.target.os.tag == .windows) return;
    const sys_socket = @import("sys/socket.zig");
    const alone = try sys_socket.open(std.posix.AF.UNIX, .stream, null, .blocking);
    defer sys_socket.close(alone);
    try testing.expectError(error.SocketUnconnected, net.unixPeer(io, alone));
}

test "unixPathFits takes the longest path a socket address holds with the zero that ends it, and no byte more" {
    if (!Io.net.has_unix_sockets) return error.SkipZigTest;
    const room = @typeInfo(@FieldType(std.posix.sockaddr.un, "path")).array.len;
    const path: [room]u8 = @splat('a');
    try testing.expect(net.unixPathFits(path[0 .. room - 1]));
    try testing.expect(!net.unixPathFits(&path));
}

test "connectUnix names a path past the system's socket address NameTooLong before std copies it, on Threaded too" {
    if (!Io.net.has_unix_sockets) return error.SkipZigTest;
    const io = testing.io;
    const room = @typeInfo(@FieldType(std.posix.sockaddr.un, "path")).array.len;
    // std's limit is Linux's 108 on every POSIX system, where macOS and the
    // BSDs hold 104, and the system's longest path on Windows, which holds 108.
    const long: [room]u8 = @splat('a');
    try testing.expectError(error.NameTooLong, net.connectUnix(io, &try Io.net.UnixAddress.init(&long)));
    const over: [Io.net.UnixAddress.max_len]u8 = @splat('a');
    try testing.expectError(error.NameTooLong, net.connectUnix(io, &try Io.net.UnixAddress.init(&over)));
}
