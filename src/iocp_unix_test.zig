//! A Unix socket's reads on IOCP: no receive is left pending, as one can miss
//! the other end's end for ever. Windows only. How often that is missed is
//! counted elsewhere, in rounds by the million; here each step of the way round
//! it is made to happen, on a loop turned by hand.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const net = Io.net;

const reactor = @import("reactor.zig");
const Loop = @import("Loop.zig");
const supported = @import("Scheduler.zig").supported;
const sys = @import("sys/windows.zig");
const sys_socket = @import("sys/socket.zig");
const cancel = @import("testing/cancel.zig");

const is_windows = builtin.target.os.tag == .windows;
const Handle = net.Socket.Handle;

/// A connected Unix pair, neither end bound to a port.
fn unixPair() ![2]net.Stream {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    std.mem.replaceScalar(u8, root, '\\', '/');
    const path = try gpa.print("{s}/s", .{root});
    defer gpa.free(path);
    const address = try net.UnixAddress.init(path);
    // The system opens std's Unix listener only in a process that has made a
    // Unix socket through Winsock, as this refused connect does.
    if (reactor.net.connectUnix(io, &address)) |made| {
        var stream = made;
        stream.deinit(io);
        return error.TestUnexpectedResult;
    } else |_| {} // nothing listens yet: refused, by whichever name
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var near = try reactor.net.connectUnix(io, &address);
    const far = server.accept(io) catch |err| {
        near.deinit(io);
        return err;
    };
    var kept: net.Stream = undefined;
    near.take(&kept);
    return .{ far, kept };
}

fn tcpPair() ![2]net.Stream {
    const io = testing.io;
    var server = try (net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer server.deinit(io);
    const near = try server.socket.address.connect(io, .{ .mode = .stream });
    errdefer near.close(io);
    return .{ try server.accept(io), near };
}

fn write(stream: net.Stream, bytes: []const u8) !void {
    var w = stream.writer(testing.io, &.{});
    try w.interface.writeAll(bytes);
}

/// A read on the loop, its operation where it stays.
const Read = struct {
    bytes: [8]u8 = @splat(0),
    data: [1][]u8 = undefined,
    op: Loop.Op = undefined,

    fn start(r: *Read, l: *Loop, socket: Handle, room: usize) !void {
        r.data = .{r.bytes[0..room]};
        r.op = .{ .backend = .{ .kind = .{ .io = .{ .net_read = .{ .socket_handle = socket, .data = &r.data } } } } };
        try l.submit(&r.op);
    }

    fn endedSoon(r: *Read, l: *Loop) !bool {
        return opEndedSoon(&r.op, l);
    }

    fn turn(r: *Read, l: *Loop) !bool {
        return opTurn(&r.op, l);
    }

    fn len(r: *Read) !usize {
        const result = try r.op.backend.result.io;
        return (try result.net_read).data_len;
    }
};

/// Whether `op` ended in what the loop has by now, turned for a while.
fn opEndedSoon(op: *Loop.Op, l: *Loop) !bool {
    for (0..20) |_| {
        if (try opTurn(op, l)) return true;
        try testing.io.sleep(.fromMilliseconds(2), .awake);
    }
    return false;
}

fn opTurn(op: *Loop.Op, l: *Loop) !bool {
    _ = try l.run(.nowait);
    var out: [4]*Loop.Op = undefined;
    const done = l.reap(&out);
    for (done) |o| if (o == op) return true;
    try testing.expectEqual(@as(usize, 0), done.len);
    return false;
}

/// Long enough for what the other end did to have reached the driver.
fn settle() !void {
    try testing.io.sleep(.fromMilliseconds(20), .awake);
}

test "a Unix read on a loop takes what waits, waits for what comes, and hears the end" {
    if (!is_windows) return error.SkipZigTest;
    var l: Loop = undefined;
    try l.init(testing.allocator, .{});
    defer l.deinit();
    const pair = try unixPair();
    const socket = pair[0].socket.handle;
    defer sys_socket.close(socket);
    var peer_open = true;
    defer if (peer_open) pair[1].close(testing.io);
    try write(pair[1], "abc");
    try settle();
    var read: Read = .{};
    try read.start(&l, socket, 8);
    try testing.expect(try read.endedSoon(&l));
    try testing.expectEqualStrings("abc", read.bytes[0..try read.len()]);
    try testing.expect(sys.readsRefused(socket));
    try read.start(&l, socket, 8);
    try testing.expect(!try read.endedSoon(&l));
    try write(pair[1], "de");
    try testing.expect(try read.endedSoon(&l));
    try testing.expectEqualStrings("de", read.bytes[0..try read.len()]);
    try read.start(&l, socket, 8);
    try testing.expect(!try read.endedSoon(&l));
    pair[1].close(testing.io);
    peer_open = false;
    try testing.expect(try read.endedSoon(&l));
    try testing.expectEqual(@as(usize, 0), try read.len());
}

test "a Unix read whose bytes another reader took after the poll waits anew, and is still canceled" {
    if (!is_windows) return error.SkipZigTest;
    for ([_]bool{ false, true }) |canceled| {
        var l: Loop = undefined;
        try l.init(testing.allocator, .{});
        defer l.deinit();
        const pair = try unixPair();
        const socket = pair[0].socket.handle;
        defer sys_socket.close(socket);
        defer pair[1].close(testing.io);
        var read: Read = .{};
        try read.start(&l, socket, 8);
        try testing.expect(!try read.endedSoon(&l));
        // The poll ends now; its entry waits in the port until the loop turns.
        try write(pair[1], "abc");
        try settle();
        // Takes the bytes before that, as another reader would. Finished at
        // once, it comes back in the first turn, with nothing for the first.
        var other: Read = .{};
        try other.start(&l, socket, 8);
        if (canceled) {
            l.cancel(&read.op);
            _ = try l.run(.nowait);
            var out: [4]*Loop.Op = undefined;
            var ended = l.reap(&out).len;
            for (0..20) |_| {
                if (ended == 2) break;
                try testing.io.sleep(.fromMilliseconds(2), .awake);
                _ = try l.run(.nowait);
                ended += l.reap(&out).len;
            }
            try testing.expectEqual(@as(usize, 2), ended);
            try testing.expectError(error.Canceled, read.len());
        } else {
            try testing.expect(try other.turn(&l));
            try testing.expect(!try read.endedSoon(&l));
            try write(pair[1], "d");
            try testing.expect(try read.endedSoon(&l));
            try testing.expectEqualStrings("d", read.bytes[0..try read.len()]);
        }
        try testing.expectEqualStrings("abc", other.bytes[0..try other.len()]);
    }
}

test "a cancel ends a Unix read that waits, and takes nothing with it" {
    if (!is_windows) return error.SkipZigTest;
    var l: Loop = undefined;
    try l.init(testing.allocator, .{});
    defer l.deinit();
    const pair = try unixPair();
    const socket = pair[0].socket.handle;
    defer sys_socket.close(socket);
    defer pair[1].close(testing.io);
    var read: Read = .{};
    try read.start(&l, socket, 8);
    try testing.expect(!try read.endedSoon(&l));
    l.cancel(&read.op);
    try testing.expect(try read.endedSoon(&l));
    try testing.expectError(error.Canceled, read.len());
    try write(pair[1], "kept");
    try settle();
    try read.start(&l, socket, 8);
    try testing.expect(try read.endedSoon(&l));
    try testing.expectEqualStrings("kept", read.bytes[0..try read.len()]);
}

test "a Unix read whose both ends close between its poll and its receive ends as a closed socket's" {
    if (!is_windows) return error.SkipZigTest;
    var l: Loop = undefined;
    try l.init(testing.allocator, .{});
    defer l.deinit();
    const pair = try unixPair();
    const socket = pair[0].socket.handle;
    var read: Read = .{};
    try read.start(&l, socket, 8);
    const waited = !try read.endedSoon(&l);
    pair[1].close(testing.io);
    try settle();
    sys_socket.close(socket);
    try testing.expect(waited);
    try testing.expect(try read.endedSoon(&l));
    try testing.expectError(error.SocketUnconnected, read.len());
}

extern "kernel32" fn DuplicateHandle(from: std.os.windows.HANDLE, source: std.os.windows.HANDLE, to: std.os.windows.HANDLE, target: *std.os.windows.HANDLE, access: u32, inherit: c_int, options: u32) callconv(.winapi) c_int;

/// A second handle of `of`'s socket whose number falls in `socket`'s place in
/// the table of bound handles; the others made on the way are closed.
fn sharingPlace(socket: Handle, of: Handle) !Handle {
    const gpa = testing.allocator;
    const same_access = 2;
    const self = std.os.windows.GetCurrentProcess();
    const made = try gpa.alloc(Handle, 1 << 15);
    defer gpa.free(made);
    var n: usize = 0;
    defer for (made[0..n]) |h| std.os.windows.CloseHandle(h);
    while (n < made.len) {
        var next: Handle = undefined;
        if (DuplicateHandle(self, of, self, &next, 0, 0, same_access) == 0) return error.SystemResources;
        if (sys.sharePlace(next, socket)) return next;
        made[n] = next;
        n += 1;
    }
    return error.TestUnexpectedResult;
}

test "a Unix read that waits outlives another handle's binding and close in its place of the table" {
    if (!is_windows) return error.SkipZigTest;
    var l: Loop = undefined;
    try l.init(testing.allocator, .{});
    defer l.deinit();
    const pair = try unixPair();
    const socket = pair[0].socket.handle;
    defer sys_socket.close(socket);
    defer pair[1].close(testing.io);
    const tcp = try tcpPair();
    defer for (tcp) |s| sys_socket.close(s.socket.handle);
    var read: Read = .{};
    try read.start(&l, socket, 8);
    try testing.expect(!try read.endedSoon(&l));
    // Bound by a read of its own, which takes the place, then closed.
    const other = try sharingPlace(socket, tcp[0].socket.handle);
    var taken: Read = .{};
    write(tcp[1], "t") catch |err| {
        sys_socket.close(other);
        return err;
    };
    try settle();
    const started = taken.start(&l, other, 8);
    sys_socket.close(other);
    try started;
    try testing.expect(try taken.endedSoon(&l));
    try write(pair[1], "abc");
    try testing.expect(try read.endedSoon(&l));
    try testing.expectEqualStrings("abc", read.bytes[0..try read.len()]);
}

test "a zero-length Unix read waits and ends as a TCP one does, and takes nothing" {
    if (!is_windows) return error.SkipZigTest;
    const Seen = struct { waited: bool, len: usize, left: [3]u8 };
    var seen: [2]Seen = undefined;
    for (&seen, [_]bool{ false, true }) |*s, unix| {
        var l: Loop = undefined;
        try l.init(testing.allocator, .{});
        defer l.deinit();
        const pair = if (unix) try unixPair() else try tcpPair();
        const socket = pair[0].socket.handle;
        defer sys_socket.close(socket);
        defer pair[1].close(testing.io);
        var read: Read = .{};
        try read.start(&l, socket, 0);
        const waited = !try read.endedSoon(&l);
        try write(pair[1], "abc");
        if (waited) try testing.expect(try read.endedSoon(&l));
        try settle();
        s.* = .{ .waited = waited, .len = try read.len(), .left = undefined };
        try read.start(&l, socket, 8);
        try testing.expect(try read.endedSoon(&l));
        try testing.expectEqual(@as(usize, 3), try read.len());
        s.left = read.bytes[0..3].*;
    }
    try testing.expectEqual(seen[0], seen[1]);
}

test "a write of nothing ends having sent nothing, and the other end reads the next byte alone, on TCP and on a Unix socket" {
    if (!is_windows) return error.SkipZigTest;
    for ([_]bool{ false, true }) |unix| {
        var l: Loop = undefined;
        try l.init(testing.allocator, .{});
        defer l.deinit();
        const pair = if (unix) try unixPair() else try tcpPair();
        const socket = pair[0].socket.handle;
        defer sys_socket.close(socket);
        defer pair[1].close(testing.io);
        for ([_][]const u8{ "", "b" }) |bytes| {
            const data: [1][]const u8 = .{bytes};
            var op: Loop.Op = .{ .backend = .{ .kind = .{ .io = .{ .net_write = .{ .socket_handle = socket, .data = &data } } } } };
            try l.submit(&op);
            try testing.expect(try opEndedSoon(&op, &l));
            const result = try op.backend.result.io;
            try testing.expectEqual(bytes.len, try result.net_write);
        }
        try settle();
        var room: [4]u8 = undefined;
        var into: [1][]u8 = .{&room};
        const n = try pair[1].read(testing.io, &into);
        try testing.expectEqualStrings("b", room[0..n]);
    }
}

test "a TCP socket that gets a closed Unix socket's number is read as a TCP socket" {
    if (!is_windows) return error.SkipZigTest;
    var l: Loop = undefined;
    try l.init(testing.allocator, .{});
    defer l.deinit();
    const pair = try unixPair();
    const number = pair[0].socket.handle;
    var read: Read = .{};
    try write(pair[1], "u");
    try settle();
    try read.start(&l, number, 8);
    const ended = try read.endedSoon(&l);
    const refused = sys.readsRefused(number);
    sys_socket.close(number);
    pair[1].close(testing.io);
    try testing.expect(ended and refused);
    var pairs: [32][2]net.Stream = undefined;
    var n: usize = 0;
    defer for (pairs[0..n]) |p| for (p) |s| sys_socket.close(s.socket.handle);
    while (n < pairs.len) {
        pairs[n] = try tcpPair();
        n += 1;
        for (pairs[n - 1], 0..) |s, i| {
            if (s.socket.handle != number) continue;
            var again: Read = .{};
            try again.start(&l, number, 8);
            try testing.expect(!try again.endedSoon(&l));
            try testing.expect(!sys.readsRefused(number));
            try write(pairs[n - 1][1 - i], "t");
            try testing.expect(try again.endedSoon(&l));
            try testing.expectEqualStrings("t", again.bytes[0..try again.len()]);
            return;
        }
    }
    // The system gave the number to no socket here: what is known of a
    // number is tested without one, in sys/windows.zig.
    return error.SkipZigTest;
}

fn onRuntime(r: *reactor.Runtime) !void {
    if (!is_windows or !supported) return error.SkipZigTest;
    try r.init(testing.allocator, .{ .workers = 2, .max_tasks = 64, .stack_size = .fromRaw(256 << 10) });
}

fn readOne(io: Io, socket: Handle, buffer: []u8) (Io.Cancelable || Io.Operation.NetRead.Error)!usize {
    var data: [1][]u8 = .{buffer};
    const result = try io.operate(.{ .net_read = .{ .socket_handle = socket, .data = &data } });
    return (try result.net_read).data_len;
}

test "a Unix read on a runtime keeps its timeout, its cancel and its place in a batch, and no byte is lost" {
    var r: reactor.Runtime = undefined;
    try onRuntime(&r);
    defer r.deinit();
    const io = r.io();
    const pair = try unixPair();
    defer pair[0].close(io);
    var peer_open = true;
    defer if (peer_open) pair[1].close(testing.io);
    const socket = pair[0].socket.handle;
    var buffer: [8]u8 = undefined;
    var data: [1][]u8 = .{&buffer};
    const read: Io.Operation = .{ .net_read = .{ .socket_handle = socket, .data = &data } };
    try testing.expectError(error.Timeout, io.operateTimeout(read, .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } }));
    var received: usize = 0;
    const rounds = 300;
    for (0..rounds) |_| {
        var reading = try io.concurrent(readOne, .{ io, socket, &buffer });
        try write(pair[1], "x");
        if (reading.cancel(io)) |n| received += n else |err| try testing.expectEqual(error.Canceled, err);
    }
    while (received < rounds) received += try readOne(io, socket, &buffer);
    try testing.expectEqual(@as(usize, rounds), received);
    var storage: [1]Io.Operation.Storage = undefined;
    var batch: Io.Batch = .init(&storage);
    defer batch.cancel(io);
    batch.addAt(0, read);
    try testing.expectError(error.Timeout, batch.awaitConcurrent(io, .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } }));
    pair[1].close(testing.io);
    peer_open = false;
    try batch.awaitConcurrent(io, .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } });
    const ended = batch.next() orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 0), (try ended.result.net_read).data_len);
}

/// Connects with this task's cancel asked for and not yet reported.
fn connectCanceled(io: Io, address: *const net.UnixAddress) !void {
    cancel.requested(io);
    const stream = try address.connect(io);
    stream.close(io);
}

test "a Unix connect on a runtime is a cancelation point, whether or not a server listens" {
    var r: reactor.Runtime = undefined;
    try onRuntime(&r);
    defer r.deinit();
    const io = r.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testing.allocator.print(".zig-cache/tmp/{s}/s", .{&tmp.sub_path});
    defer testing.allocator.free(path);
    const address: net.UnixAddress = try .init(path);
    var connecting = try io.concurrent(connectCanceled, .{ io, &address });
    try testing.expectError(error.Canceled, connecting.cancel(io));
}

fn writeLong(io: Io, stream: net.Stream, bytes: []const u8) anyerror!void {
    var w = stream.writer(io, &.{});
    try w.interface.writeAll(bytes);
}

test "a runtime writes more than a Unix socket holds after a read of it, whole, to a slow reader" {
    var r: reactor.Runtime = undefined;
    try onRuntime(&r);
    defer r.deinit();
    const io = r.io();
    const pair = try unixPair();
    defer pair[0].close(io);
    defer pair[1].close(testing.io);
    try write(pair[1], "ask");
    var asked: [8]u8 = undefined;
    try testing.expectEqual(@as(usize, 3), try readOne(io, pair[0].socket.handle, &asked));
    const long = try testing.allocator.alloc(u8, 8 << 20);
    defer testing.allocator.free(long);
    for (long, 0..) |*byte, i| byte.* = @truncate(i / 251);
    const got = try testing.allocator.alloc(u8, long.len);
    defer testing.allocator.free(got);
    var writing = try io.concurrent(writeLong, .{ io, pair[0], long });
    defer writing.cancel(io) catch {}; // awaited below, but where the test failed first
    try io.sleep(.fromMilliseconds(50), .awake);
    var reader = pair[1].reader(testing.io, &.{});
    try reader.interface.readSliceAll(got);
    try writing.await(io);
    try testing.expect(std.mem.eql(u8, long, got));
}
