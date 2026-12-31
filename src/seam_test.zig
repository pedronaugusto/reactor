//! reactor's seam: under an `Io` whose sockets are not the system's, the raw
//! socket calls ask the test's hook (`reactor.testing`) and run nothing.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const reactor = @import("reactor.zig");
const seam_testing = @import("reactor.testing");
const sys = @import("sys/options.zig");
const shakedown = @import("shakedown");
const Io = std.Io;

test "a socket's options under a hooked Io are told to the hook, and none is set" {
    const io = testing.io;
    var server = try reactor.net.listen(io, &.{ .ip4 = .loopback(0) }, .{ .reuse_address = true });
    defer server.deinit(io);
    var s: seam_testing.Seam = undefined;
    s.init(io);
    var connected = try reactor.net.connect(s.io(), &server.borrow().socket.address, .{ .socket = .{ .nodelay = true } });
    defer connected.stream.deinit(io);
    const accepted = try server.borrowMut().accept(io);
    defer accepted.close(io);
    try reactor.net.setOptions(s.io(), accepted.socket, .{ .keepalive = .off });
    const asked = s.asked();
    try testing.expectEqual(@as(usize, 2), asked.count);
    try testing.expectEqual(@as(?bool, false), asked.last.?.keepalive);
    // Nothing raw ran: the connected socket keeps the system's default.
    try testing.expectEqual(@as(c_int, 0), try sys.get(connected.stream.borrow().socket.handle, sys.nodelay));
}

test "a bind, a listen and a group under a hooked Io are told to the hook, and nothing is set" {
    const io = testing.io;
    var s: seam_testing.Seam = undefined;
    s.init(io);
    var server = try reactor.net.listen(s.io(), &.{ .ip4 = .loopback(0) }, .{ .share_port = true });
    defer server.deinit(io);
    try testing.expectEqual(@as(?bool, true), s.asked().last.?.share_port);
    var socket = try reactor.net.bind(s.io(), &.{ .ip4 = .loopback(0) }, .{ .interface = .{ .index = 1 }, .socket = .{ .ttl = .literal(9), .multicast = .{ .ttl = 2 } } });
    defer socket.deinit(io);
    const asked = s.asked();
    try testing.expectEqual(@as(usize, 2), asked.count);
    try testing.expectEqual(@as(u32, 1), asked.last.?.interface.index);
    try testing.expectEqual(@as(?u8, 9), asked.last.?.ttl);
    try testing.expectEqual(@as(?u8, 2), asked.last.?.multicast_ttl);
    try testing.expect(try sys.get(socket.borrow().handle, sys.ttl4) != 9);
    // On the loopback interface, which every machine has: with none named, one
    // that has no route to the group answers that it has no interface for it.
    const group: reactor.net.Group = .{ .address = .{ .ip4 = .{ .bytes = .{ 239, 1, 2, 3 }, .port = 0 } }, .interface = .{ .index = 1 } };
    try reactor.net.joinGroup(s.io(), socket.borrow().*, group);
    try testing.expect(s.asked().group.?.change == .join);
    // The system's socket joined nothing.
    try testing.expectError(error.NotJoined, reactor.net.leaveGroup(io, socket.borrow().*, group));
}

test "a bind for datagrams under a hooked Io tells the hook what was asked, and takes none of it" {
    const io = testing.io;
    var s: seam_testing.Seam = undefined;
    s.init(io);
    var bound = try reactor.net.bindDatagrams(s.io(), &.{ .ip4 = .loopback(0) }, .{ .bind = .{ .share_port = true }, .marks = true, .time = true });
    defer bound.socket.deinit(io);
    try testing.expectEqual(reactor.net.DatagramsTook{}, bound.took);
    const last = s.asked().last.?;
    try testing.expectEqual(@as(?bool, true), last.share_port);
    try testing.expect(last.datagrams.?.marks);
    try testing.expect(last.datagrams.?.time);
    try testing.expect(!last.datagrams.?.coalesced);
}

test "a peek under a hooked Io answers nothing; on the system it looks" {
    const io = testing.io;
    var server = try reactor.net.listen(io, &.{ .ip4 = .loopback(0) }, .{ .reuse_address = true });
    defer server.deinit(io);
    var connected = try reactor.net.connect(io, &server.borrow().socket.address, .{});
    defer connected.stream.deinit(io);
    const accepted = try server.borrowMut().accept(io);
    defer accepted.close(io);
    var s: seam_testing.Seam = undefined;
    s.init(io);
    try testing.expectEqual(@as(?reactor.net.Peek, null), reactor.net.peek(s.io(), accepted.socket.handle));
    const system: ?reactor.net.Peek = if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) null else .idle;
    try testing.expectEqual(system, reactor.net.peek(io, accepted.socket.handle));
}

fn finished(outcome: shakedown.Sim.Outcome) !void {
    if (outcome == .failed) return outcome.failed;
    try testing.expect(outcome == .finished);
}

test "a connect that makes its own socket is made on the simulation under a hooked Io: bound where asked, its port shared only as asked, its options told" {
    const sim = try shakedown.Sim.init(testing.allocator, .{ .watchdog = null });
    defer sim.deinit();
    const Work = struct {
        fn run(base: Io) !void {
            var s: seam_testing.Seam = undefined;
            s.init(base);
            const io = s.io();
            var a = try (try Io.net.IpAddress.parse("127.0.0.1", 80)).listen(base, .{});
            defer a.deinit(base);
            var b = try (try Io.net.IpAddress.parse("127.0.0.1", 81)).listen(base, .{});
            defer b.deinit(base);
            const local: Io.net.IpAddress = try .parse("127.0.0.1", 4000);
            var first = try reactor.net.connect(io, &a.socket.address, .{ .local_address = local, .reuse_address = true, .socket = .{ .receive_buffer = .fromRaw(96 << 10), .nodelay = true } });
            defer first.stream.deinit(io);
            const from_first = try a.accept(base);
            defer from_first.close(base);
            try testing.expect(from_first.socket.address.eql(&local));
            const asked = s.asked();
            try testing.expectEqual(@as(usize, 1), asked.count);
            try testing.expectEqual(@as(?u32, 96 << 10), asked.last.?.receive_buffer);
            try testing.expectEqual(@as(?bool, true), asked.last.?.nodelay);
            // Shared by both, the port binds again for another destination.
            var second = try reactor.net.connect(io, &b.socket.address, .{ .local_address = local, .reuse_address = true });
            defer second.stream.deinit(io);
            const from_second = try b.accept(base);
            defer from_second.close(base);
            try testing.expect(from_second.socket.address.eql(&local));
            // A bind that does not share it, and the same destination again, are refused.
            try testing.expectError(error.AddressUnavailable, reactor.net.connect(io, &b.socket.address, .{ .local_address = local }));
            try testing.expectError(error.AddressUnavailable, reactor.net.connect(io, &a.socket.address, .{ .local_address = local, .reuse_address = true }));
            // A bind alone tells no options.
            try testing.expectEqual(@as(usize, 1), s.asked().count);
        }
    };
    try finished(sim.run(Work.run, .{sim.io()}));
}

test "a connect that makes its own socket ends at its timeout on the simulation under a hooked Io" {
    const sim = try shakedown.Sim.init(testing.allocator, .{ .watchdog = null, .schedule = .fifo });
    defer sim.deinit();
    const address = try Io.net.IpAddress.parseIp4("10.7.0.2", 8000);
    const left = try sim.node("left", .{ .addresses = &.{try Io.net.IpAddress.parseIp4("10.7.0.1", 0)} });
    const right = try sim.node("right", .{ .addresses = &.{address} });
    const Work = struct {
        fn run(sm: *shakedown.Sim, l: *shakedown.Sim.Node, r: *shakedown.Sim.Node, addr: Io.net.IpAddress) !void {
            var server = try addr.listen(r.io(), .{});
            defer server.deinit(r.io());
            var s: seam_testing.Seam = undefined;
            s.init(l.io());
            sm.net().hold(l, r);
            const at = sm.now(.awake).nanoseconds;
            const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(250), .clock = .awake } };
            try testing.expectError(error.Timeout, reactor.net.connect(s.io(), &addr, .{ .local_address = try .parse("10.7.0.1", 0), .timeout = timeout }));
            try testing.expectEqual(250 * std.time.ns_per_ms, sm.now(.awake).nanoseconds - at);
        }
    };
    try finished(sim.run(Work.run, .{ sim, left, right, address }));
}

test "a Unix connect under a hooked Io is the simulation's, on Windows too: a listener reached, a missing path named" {
    if (!Io.net.has_unix_sockets) return error.SkipZigTest;
    const sim = try shakedown.Sim.init(testing.allocator, .{ .watchdog = null });
    defer sim.deinit();
    const Work = struct {
        fn run(base: Io) !void {
            var s: seam_testing.Seam = undefined;
            s.init(base);
            const io = s.io();
            // The socket's path is a file: its directory comes first.
            try Io.Dir.cwd().createDirPath(base, "/run");
            const address = try Io.net.UnixAddress.init("/run/r.sock");
            var server = try address.listen(base, .{});
            defer server.deinit(base);
            var stream = try reactor.net.connectUnix(io, &address);
            defer stream.deinit(io);
            const accepted = try server.accept(base);
            accepted.close(base);
            const nowhere = try Io.net.UnixAddress.init("/run/none.sock");
            try testing.expectError(error.FileNotFound, reactor.net.connectUnix(io, &nowhere));
        }
    };
    try finished(sim.run(Work.run, .{sim.io()}));
}

test "a listener with socket options under a hooked Io listens on the simulation, its options told and none set" {
    const sim = try shakedown.Sim.init(testing.allocator, .{ .watchdog = null });
    defer sim.deinit();
    const Work = struct {
        fn run(base: Io) !void {
            var s: seam_testing.Seam = undefined;
            s.init(base);
            const io = s.io();
            const address: Io.net.IpAddress = try .parse("127.0.0.1", 80);
            var server = try reactor.net.listen(io, &address, .{ .socket = .{ .receive_buffer = .fromRaw(96 << 10) } });
            defer server.deinit(io);
            const asked = s.asked();
            try testing.expectEqual(@as(usize, 1), asked.count);
            try testing.expectEqual(@as(?u32, 96 << 10), asked.last.?.receive_buffer);
            const client = try address.connect(base, .{ .mode = .stream });
            defer client.close(base);
            const accepted = try server.borrowMut().accept(io);
            accepted.close(io);
        }
    };
    try finished(sim.run(Work.run, .{sim.io()}));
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

test "a lookup with no task to run it under a hooked Io asks no system resolver" {
    var layer: Unbounding = .init(testing.io, 0);
    var s: seam_testing.Seam = undefined;
    s.init(layer.io());
    var out: [4]Io.net.IpAddress = undefined;
    try testing.expectError(error.ConcurrencyUnavailable, reactor.net.resolve(s.io(), "localhost", 80, .{}, &out));
}

test "a deadline's operation with no task to race it and no bound of the Io's under a hooked Io is refused, never run raw" {
    const base = testing.io;
    var listener = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(base, .{});
    defer listener.deinit(base);
    const client = try listener.socket.address.connect(base, .{ .mode = .stream });
    defer client.close(base);
    const server = try listener.accept(base);
    defer server.close(base);
    var layer: Unbounding = .init(base, 0);
    var s: seam_testing.Seam = undefined;
    s.init(layer.io());
    var watch: reactor.net.Deadlines.Watch = .init(server.socket.handle);
    var buffer: [16]u8 = undefined;
    var data: [1][]u8 = .{&buffer};
    const read: Io.Operation = .{ .net_read = .{ .socket_handle = server.socket.handle, .data = &data } };
    const deadline: Io.Clock.Timestamp = .{ .clock = .awake, .raw = Io.Clock.awake.now(base).addDuration(.fromMilliseconds(50)) };
    try testing.expectError(error.ConcurrencyUnavailable, reactor.net.Deadlines.operate(s.io(), &watch, read, deadline));
    try testing.expect(!watch.fired.raised(.acquire));
}

test "an abort under a hooked Io is the simulation's shutdown, on Windows too: the peer reads the end" {
    const sim = try shakedown.Sim.init(testing.allocator, .{ .watchdog = null });
    defer sim.deinit();
    const Work = struct {
        fn run(base: Io) !void {
            var s: seam_testing.Seam = undefined;
            s.init(base);
            const address: Io.net.IpAddress = try .parse("127.0.0.1", 80);
            var server = try address.listen(base, .{});
            defer server.deinit(base);
            const client = try address.connect(base, .{ .mode = .stream });
            defer client.close(base);
            const accepted = try server.accept(base);
            defer accepted.close(base);
            reactor.net.abort(s.io(), client.socket.handle);
            var buffer: [8]u8 = undefined;
            var data: [1][]u8 = .{&buffer};
            const got = try (try base.operate(.{ .net_read = .{ .socket_handle = accepted.socket.handle, .data = &data } })).net_read;
            try testing.expectEqual(@as(usize, 0), got.data_len);
        }
    };
    try finished(sim.run(Work.run, .{sim.io()}));
}

fn messagesThrough(base: Io) !void {
    var s: seam_testing.Seam = undefined;
    s.init(base);
    const io = s.io();
    const address: Io.net.IpAddress = try .parse("127.0.0.1", 80);
    var server = try address.listen(base, .{});
    defer server.deinit(base);
    const client = try address.connect(base, .{ .mode = .stream });
    defer client.close(base);
    const accepted = try server.accept(base);
    defer accepted.close(base);
    try testing.expectEqual(@as(usize, 6), try reactor.net.message.send(io, client.socket.handle, &.{"record"}, &.{}, .none));
    var buffer: [16]u8 = undefined;
    var control: [64]u8 = undefined;
    const got = try reactor.net.message.receive(io, accepted.socket.handle, &.{&buffer}, &control, .{});
    try testing.expectEqualStrings("record", buffer[0..got.data_len]);
    try testing.expectEqual(@as(usize, 0), got.control_len);
}

test "messages under a hooked Io are the simulation's reads and writes: no raw call on its sockets" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const sim = try shakedown.Sim.init(testing.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try finished(sim.run(messagesThrough, .{sim.io()}));
}

const door = @import("ext/net/system.zig");

fn send(base: Io, handle: Io.net.Socket.Handle, bytes: []const u8) !void {
    var out = [_][]const u8{bytes};
    _ = try (try base.operate(.{ .net_write = .{ .socket_handle = handle, .data = &out } })).net_write;
}

/// Every public entry point of `reactor.net` on a hooked `Io` over a
/// simulation, raw calls fatal: one that reaches the system stops the run
/// with the call's name, and one that leaves the simulation's model ends
/// it as unmodeled, named.
fn everyEntry(base: Io) !void {
    door.raw_calls.store(.forbidden, .release);
    defer door.raw_calls.store(.allowed, .release);
    var s: seam_testing.Seam = undefined;
    s.init(base);
    const io = s.io();
    const gpa = testing.allocator;
    const net = reactor.net;
    const address: Io.net.IpAddress = try .parse("127.0.0.1", 80);
    // The system's interfaces are none of the simulation's.
    try testing.expectError(error.Unsupported, net.interfaces(io, gpa));

    // listen, plain and with options; connect, plain, timed and made.
    var plain = try net.listen(io, &address, .{});
    defer plain.deinit(io);
    var server = try net.listen(io, &(try Io.net.IpAddress.parse("127.0.0.1", 81)), .{ .socket = .{ .receive_buffer = .fromRaw(64 << 10) } });
    defer server.deinit(io);
    var first = try net.connect(io, &address, .{});
    defer first.stream.deinit(io);
    var timed = try net.connect(io, &address, .{ .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } } });
    defer timed.stream.deinit(io);
    var made = try net.connect(io, &server.borrow().socket.address, .{ .socket = .{ .nodelay = true, .receive_buffer = .fromRaw(64 << 10) } });
    defer made.stream.deinit(io);
    const a = try plain.borrowMut().accept(io);
    defer a.close(io);
    const b = try plain.borrowMut().accept(io);
    defer b.close(io);
    const c = try server.borrowMut().accept(io);
    defer c.close(io);
    const client = made.stream.borrow().socket;

    // setOptions and peek.
    try net.setOptions(io, c.socket, .{ .keepalive = .off });
    try testing.expectEqual(@as(?net.Peek, null), net.peek(io, c.socket.handle));

    // resolve: an address written as the name, and a name.
    var found: [4]Io.net.IpAddress = undefined;
    try testing.expectEqual(@as(usize, 1), (try net.resolve(io, "127.0.0.1", 80, .{}, &found)).len);
    _ = net.resolve(io, "nowhere.test", 80, .{}, &found) catch {};

    // Deadlines: a read that finds bytes.
    try send(base, client.handle, "deadline");
    var watch: net.Deadlines.Watch = .init(c.socket.handle);
    var buffer: [16]u8 = undefined;
    var data: [1][]u8 = .{&buffer};
    const deadline: Io.Clock.Timestamp = .{ .clock = .awake, .raw = Io.Clock.awake.now(base).addDuration(.fromSeconds(5)) };
    const read = try (try net.Deadlines.operate(io, &watch, .{ .net_read = .{ .socket_handle = c.socket.handle, .data = &data } }, deadline)).net_read;
    try testing.expectEqualStrings("deadline", buffer[0..read.data_len]);

    // A receive group's next bytes.
    var pool = try net.Receiver.Pool.init(gpa, io, .{ .buffers = 4 });
    defer pool.deinit(gpa, io);
    var receiver = net.Receiver.init(io, &pool, c.socket.handle);
    defer receiver.deinit(io);
    try send(base, client.handle, "grouped");
    const bytes = try receiver.next(io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    try testing.expectEqualStrings("grouped", bytes);
    receiver.release(bytes);

    // Messages, where the system has them.
    if (builtin.target.os.tag != .windows) try messagesOn(io, client.handle, c.socket.handle);

    // A Unix socket.
    if (Io.net.has_unix_sockets) {
        try Io.Dir.cwd().createDirPath(base, "/run");
        const unix = try Io.net.UnixAddress.init("/run/every.sock");
        var listener = try unix.listen(base, .{});
        defer listener.deinit(base);
        var stream = try net.connectUnix(io, &unix);
        defer stream.deinit(io);
        const accepted = try listener.accept(base);
        try send(base, accepted.socket.handle, "unix");
        accepted.close(base);
        try testing.expectEqual(@as(?bool, null), net.isUnix(io, stream.borrow().socket.handle));
        try testing.expectError(error.OptionUnsupported, net.unixPeer(io, stream.borrow().socket.handle));
        try testing.expectError(error.SocketModeUnsupported, net.bindUnixDatagrams(io, null));
        // Read by the `Io` itself, whose sockets are not the system's.
        const got = try net.readUnix(io, stream.borrow().*, &buffer, .none);
        try testing.expectEqualStrings("unix", buffer[0..got]);
        var rest = net.unixReader(stream.borrow().*, io, &buffer);
        try testing.expectError(error.EndOfStream, rest.interface.takeByte());
    }

    // Named pipes: the simulation has none.
    try testing.expectError(error.NamedPipeUnsupported, net.connectPipe(io, "\\\\.\\pipe\\every", .{}));
    try testing.expectError(error.NamedPipeUnsupported, net.listenPipe(io, "\\\\.\\pipe\\every", .{ .security = .token_default }));
    var never: net.PipeListener = undefined;
    try testing.expectError(error.NamedPipeUnsupported, never.accept(io));
    const as_file: Io.File = .{ .handle = c.socket.handle, .flags = .{ .nonblocking = false } };
    net.pipe.disconnect(io, as_file);
    try testing.expect(try net.pipe.readPipe(io, as_file, &buffer, .{ .duration = .{ .raw = .fromMilliseconds(1), .clock = .awake } }) == .unbounded);

    // reset: the simulation's shutdown and close, so the peer's reads end.
    const cut = try address.connect(base, .{ .mode = .stream });
    defer cut.close(base);
    net.reset(io, (try plain.borrowMut().accept(io)).socket);
    var ended: [1][]u8 = .{&buffer};
    if ((try base.operate(.{ .net_read = .{ .socket_handle = cut.socket.handle, .data = &ended } })).net_read) |got| try testing.expectEqual(@as(usize, 0), got.data_len) else |_| {}

    // abort, last: the peer reads the end.
    net.abort(io, b.socket.handle);
    var end: [1][]u8 = .{&buffer};
    try testing.expectEqual(@as(usize, 0), (try (try base.operate(.{ .net_read = .{ .socket_handle = timed.stream.borrow().socket.handle, .data = &end } })).net_read).data_len);
}

fn messagesOn(io: Io, from: Io.net.Socket.Handle, to: Io.net.Socket.Handle) !void {
    try testing.expectEqual(@as(usize, 7), try reactor.net.message.send(io, from, &.{"message"}, &.{}, .none));
    var buffer: [16]u8 = undefined;
    var control: [64]u8 = undefined;
    const got = try reactor.net.message.receive(io, to, &.{&buffer}, &control, .{});
    try testing.expectEqualStrings("message", buffer[0..got.data_len]);
}

test "every entry point of reactor.net under a hooked Io reaches no system call, on every target" {
    const sim = try shakedown.Sim.init(testing.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try finished(sim.run(everyEntry, .{sim.io()}));
}

fn signalLater(io: Io, wake: *reactor.Wake) Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(10), .awake);
    wake.signal();
}

/// Every wait entry point of reactor on a hooked `Io` over a simulation,
/// raw calls fatal: readiness and wakes are the simulation's, and what has
/// no operation of an `Io` (a priority event, a process, a signal, a job,
/// a Windows object) is refused by name.
fn everyWait(base: Io) !void {
    door.raw_calls.store(.forbidden, .release);
    defer door.raw_calls.store(.allowed, .release);
    var s: seam_testing.Seam = undefined;
    s.init(base);
    const io = s.io();
    const short: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } };

    // A wake alone: signaled before the wait, by another task during it,
    // and not at all.
    var wake = try reactor.Wake.init(io);
    defer wake.deinit(io);
    try testing.expectEqual(@as(?Io.File.Handle, null), wake.handle());
    wake.signal();
    try wake.wait(io, .none);
    try testing.expectError(error.Timeout, wake.wait(io, short));
    var signaler = try io.concurrent(signalLater, .{ io, &wake });
    try wake.wait(io, .none);
    try signaler.await(io);
    wake.signal();
    wake.clear();
    try testing.expectError(error.Timeout, wake.wait(io, short));

    // Several wakes: the lowest set one, waited for between slices.
    var other = try reactor.Wake.init(io);
    defer other.deinit(io);
    other.signal();
    try testing.expectEqual(@as(usize, 1), try reactor.waitAny(io, &.{ .{ .wake = &wake }, .{ .wake = &other } }, .none));
    var later = try io.concurrent(signalLater, .{ io, &other });
    try testing.expectEqual(@as(usize, 1), try reactor.waitAny(io, &.{ .{ .wake = &wake }, .{ .wake = &other } }, .none));
    try later.await(io);

    // What no operation of an `Io` waits for: readiness of the
    // simulation's sockets, alone or beside a wake, priority events,
    // processes, signals, jobs and Windows objects.
    const address: Io.net.IpAddress = try .parse("127.0.0.1", 90);
    var server = try address.listen(base, .{});
    defer server.deinit(base);
    const client = try address.connect(base, .{ .mode = .stream });
    defer client.close(base);
    const accepted = try server.accept(base);
    defer accepted.close(base);
    try send(base, client.socket.handle, "x");
    try testing.expectError(error.Unsupported, reactor.wait(io, .{ .readable = accepted.socket.handle }, .none));
    try testing.expectError(error.Unsupported, reactor.wait(io, .{ .writable = accepted.socket.handle }, .none));
    try testing.expectError(error.Unsupported, reactor.waitAny(io, &.{ .{ .wake = &wake }, .{ .readable = accepted.socket.handle } }, .none));
    try testing.expectError(error.Unsupported, reactor.wait(io, .{ .priority = accepted.socket.handle }, .none));
    try testing.expectError(error.Unsupported, reactor.Process.open(io, if (builtin.target.os.tag == .windows) std.os.windows.GetCurrentProcess() else 1));
    try testing.expectError(error.Unsupported, reactor.Signals.start(io, &.{.interrupt}));
    try testing.expectError(error.Unsupported, reactor.Job.attach(io, @ptrFromInt(8)));
    if (builtin.target.os.tag == .windows) {
        try testing.expectError(error.Unsupported, reactor.wait(io, .{ .object = @ptrFromInt(8) }, .none));
        var made = false;
        try testing.expectError(error.Unsupported, reactor.kernel.overlapped(io, overlappedCall, @ptrFromInt(8), &made, .none));
        try testing.expect(!made);
    }
}

/// An overlapped call that says it was made, and that it goes on.
fn overlappedCall(made: *bool, _: *std.os.windows.IO_STATUS_BLOCK, _: reactor.kernel.Completion) std.os.windows.NTSTATUS {
    made.* = true;
    return .PENDING;
}

test "every wait of reactor under a hooked Io is the Io's own, reaching no system call, on every target" {
    const sim = try shakedown.Sim.init(testing.allocator, .{ .watchdog = null });
    defer sim.deinit();
    try finished(sim.run(everyWait, .{sim.io()}));
}
