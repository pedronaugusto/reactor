//! A file sent to a socket by the kernel through a runtime's `netWriteFile`
//! (Linux and Darwin): over loopback TCP with a small send buffer and a
//! slow reader, the socket in non-blocking mode and in blocking mode, on
//! each backend the system has; what the writer and the reader hold goes
//! first; the end of the file; and where the kernel's call is not taken.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const posix = std.posix;
const Io = std.Io;
const net = Io.net;

const reactor = @import("reactor.zig");
const Scheduler = @import("Scheduler.zig");
const supported = Scheduler.supported;
const sendfile = @import("sys/sendfile.zig");

const small: reactor.Runtime.Options = .{ .max_tasks = 64, .stack_size = .fromRaw(256 << 10), .offload = .none };

const size = 1 << 20;

const backends: []const reactor.Runtime.Options = switch (builtin.target.os.tag) {
    .linux => &.{ with(.io_uring), with(.epoll) },
    else => &.{with(.kqueue)},
};

fn with(backend: @FieldType(reactor.Runtime.Options, "backend")) reactor.Runtime.Options {
    var options = small;
    options.backend = backend;
    return options;
}

fn setMode(fd: posix.fd_t, blocking: bool) !void {
    const bit: usize = 1 << @bitOffsetOf(posix.O, "NONBLOCK");
    const old = posix.system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
    if (posix.errno(old) != .SUCCESS) return error.Fcntl;
    const flags = if (blocking) @as(usize, @intCast(old)) & ~bit else @as(usize, @intCast(old)) | bit;
    if (posix.errno(posix.system.fcntl(fd, posix.F.SETFL, flags)) != .SUCCESS) return error.Fcntl;
}

fn setBuffer(fd: posix.fd_t, option: u32, bytes: c_int) void {
    _ = posix.system.setsockopt(fd, posix.SOL.SOCKET, option, std.mem.asBytes(&bytes), @sizeOf(c_int));
}

/// The file's contents: a pattern no two nearby offsets share.
fn byteAt(i: usize) u8 {
    return @truncate((i *% 2654435761) >> 13);
}

fn makeFile(io: Io, dir: Io.Dir) !Io.File {
    const file = try dir.createFile(io, "sent", .{ .read = true });
    errdefer file.close(io);
    var chunk: [4096]u8 = undefined;
    var at: usize = 0;
    while (at < size) : (at += chunk.len) {
        for (&chunk, 0..) |*b, i| b.* = byteAt(at + i);
        try file.writePositionalAll(io, &chunk, at);
    }
    return file;
}

/// Reads to the end of the stream in small reads, sleeping now and then so
/// the sender finds the socket full, and checks every byte.
fn drain(io: Io, stream: net.Stream, header: []const u8) !void {
    var buffer: [8192]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    const head = try reader.interface.take(header.len);
    try testing.expectEqualStrings(header, head);
    var at: usize = 0;
    var reads: usize = 0;
    while (true) {
        const got = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        for (got, 0..) |b, i| if (b != byteAt(at + i)) return error.Corrupt;
        at += got.len;
        reader.interface.toss(got.len);
        reads += 1;
        if (reads % 64 == 0) try io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expectEqual(@as(usize, size), at);
}

/// Sends the file with `header` before it, through the slot itself (a
/// `Writer` would fall back to copying through memory unseen).
fn sendAll(io: Io, socket: net.Socket.Handle, header: []const u8, file_reader: *Io.File.Reader) !void {
    // Some of the file in the reader's buffer goes first, with the header.
    _ = try file_reader.interface.peek(100);
    const buffered = file_reader.interface.buffered().len;
    var first = true;
    while (true) {
        const n = io.vtable.netWriteFile(io.userdata, socket, if (first) header else "", file_reader, .unlimited) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (first) try testing.expectEqual(header.len + buffered, n);
        first = false;
    }
    try testing.expectEqual(@as(u64, size), file_reader.pos);
}

fn exchange(io: Io, file: Io.File, blocking: bool) !void {
    var listener = try (net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const server = try listener.accept(io);
    defer server.close(io);
    try setMode(client.socket.handle, blocking);
    setBuffer(client.socket.handle, posix.SO.SNDBUF, 16 << 10);

    var reading = try io.concurrent(drain, .{ io, server, "head" });
    defer reading.cancel(io) catch {};
    var buffer: [4096]u8 = undefined;
    var file_reader = file.reader(io, &buffer);
    try sendAll(io, client.socket.handle, "head", &file_reader);
    try client.shutdown(io, .send);
    try reading.await(io);
}

fn modes(io: Io, file: Io.File) !void {
    try exchange(io, file, false);
    try exchange(io, file, true);
}

test "a file goes to a socket by the kernel, in non-blocking and in blocking mode, on every backend" {
    if (!sendfile.supported or !supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try makeFile(testing.io, tmp.dir);
    defer file.close(testing.io);
    for (backends) |options| {
        var r: reactor.Runtime = undefined;
        r.init(testing.allocator, options) catch |err| switch (err) {
            error.BackendUnavailable => continue,
            else => return err,
        };
        defer r.deinit();
        var task = try r.io().concurrent(modes, .{ r.io(), file });
        try task.await(r.io());
    }
}

test "a reader at the end of its file ends the stream, and one the kernel cannot send from is copied" {
    if (!sendfile.supported or !supported) return error.SkipZigTest;
    var r: reactor.Runtime = undefined;
    try r.init(testing.allocator, small);
    defer r.deinit();
    const io = r.io();
    var task = try io.concurrent(struct {
        fn run(inner: Io) !void {
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            const file = try tmp.dir.createFile(inner, "empty", .{ .read = true });
            defer file.close(inner);
            var listener = try (net.IpAddress{ .ip4 = .loopback(0) }).listen(inner, .{ .reuse_address = true });
            defer listener.deinit(inner);
            const client = try listener.socket.address.connect(inner, .{ .mode = .stream });
            defer client.close(inner);
            const server = try listener.accept(inner);
            defer server.close(inner);
            var buffer: [64]u8 = undefined;

            var positional = file.reader(inner, &buffer);
            try testing.expectError(error.EndOfStream, inner.vtable.netWriteFile(inner.userdata, client.socket.handle, "", &positional, .unlimited));
            try testing.expectEqual(@as(?u64, 0), positional.size);

            // A streaming reader: Linux sends from the file's own position,
            // Darwin's call has none and the writer copies.
            var streaming = file.readerStreaming(inner, &buffer);
            const result = inner.vtable.netWriteFile(inner.userdata, client.socket.handle, "", &streaming, .unlimited);
            if (sendfile.needs_offset) try testing.expectError(error.Unimplemented, result) else try testing.expectError(error.EndOfStream, result);

            // Nothing asked for, nothing sent.
            try testing.expectEqual(@as(usize, 0), try inner.vtable.netWriteFile(inner.userdata, client.socket.handle, "", &positional, .nothing));
        }
    }.run, .{io});
    try task.await(io);
}

/// A connection over loopback with small buffers, and a file to send on it.
const Sending = struct {
    listener: net.Server,
    client: net.Stream,
    server: net.Stream,

    fn open(io: Io, blocking: bool) !Sending {
        var listener = try (net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
        errdefer listener.deinit(io);
        const client = try listener.socket.address.connect(io, .{ .mode = .stream });
        errdefer client.close(io);
        const server = try listener.accept(io);
        try setMode(client.socket.handle, blocking);
        setBuffer(client.socket.handle, posix.SO.SNDBUF, 16 << 10);
        setBuffer(server.socket.handle, posix.SO.RCVBUF, 16 << 10);
        return .{ .listener = listener, .client = client, .server = server };
    }

    fn close(s: *Sending, io: Io) void {
        s.server.close(io);
        s.client.close(io);
        s.listener.deinit(io);
    }
};

fn in(io: Io, milliseconds: i64) Io.Clock.Timestamp {
    return .{ .clock = .awake, .raw = Io.Clock.awake.now(io).addDuration(.fromMilliseconds(milliseconds)) };
}

/// Sends `file` under one deadline until an error ends it.
fn sendUntil(io: Io, watch: *reactor.net.Deadlines.Watch, file: Io.File, deadline: Io.Clock.Timestamp) !void {
    var buffer: [4096]u8 = undefined;
    var file_reader = file.reader(io, &buffer);
    _ = try file_reader.interface.peek(100);
    var header: []const u8 = "head";
    while (true) {
        const n = try reactor.net.Deadlines.sendFile(io, watch, header, &file_reader, .unlimited, deadline);
        header = header[@min(n, header.len)..];
    }
}

/// Ends a send its deadline did not, so that a fault fails its test and does
/// not hang it: sets `rescued`.
fn rescue(io: Io, socket: net.Socket.Handle, rescued: *Io.Event) Io.Cancelable!void {
    try io.sleep(.fromSeconds(5), .awake);
    rescued.set(io);
    reactor.net.abort(io, socket);
}

/// Sends until the socket has taken nothing for a quarter of a second: both
/// ends' buffers are full, and only a peer that reads makes room.
fn fill(io: Io, socket: net.Socket.Handle, file: Io.File) !void {
    var file_reader = file.reader(io, &.{});
    while (true) {
        reactor.wait(io, .{ .writable = socket }, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(250) } }) catch |err| switch (err) {
            error.Timeout => return,
            else => |e| return e,
        };
        _ = try io.vtable.netWriteFile(io.userdata, socket, "", &file_reader, .unlimited);
    }
}

/// The peer reads nothing: the send ends at its deadline, not before, and the
/// socket is poisoned and ended.
fn unread(io: Io, file: Io.File, blocking: bool) !void {
    var s: Sending = try .open(io, blocking);
    defer s.close(io);
    try fill(io, s.client.socket.handle, file);
    var rescued: Io.Event = .unset;
    var rescuing = try io.concurrent(rescue, .{ io, s.client.socket.handle, &rescued });
    defer rescuing.cancel(io) catch {}; // canceled: the deadline was first
    var watch: reactor.net.Deadlines.Watch = .init(s.client.socket.handle);
    const deadline = in(io, 60);
    // Nothing in memory goes before the file: the send is the kernel's.
    var file_reader = file.reader(io, &.{});
    try testing.expectError(error.Timeout, reactor.net.Deadlines.sendFile(io, &watch, "", &file_reader, .unlimited, deadline));
    try testing.expect(!rescued.isSet());
    try testing.expectEqual(@as(u64, 0), file_reader.pos);
    try testing.expect(Io.Clock.awake.now(io).nanoseconds >= deadline.raw.nanoseconds);
    try testing.expect(watch.fired.raised(.acquire));
    try testing.expectError(error.Timeout, reactor.net.Deadlines.sendFile(io, &watch, "", &file_reader, .unlimited, in(io, 60_000)));
    // The peer finds the connection ended behind what was sent.
    var buffer: [4096]u8 = undefined;
    var reader = s.server.reader(io, &buffer);
    _ = reader.interface.discardRemaining() catch |err| switch (err) {
        error.ReadFailed => try testing.expectEqual(error.ConnectionResetByPeer, reader.err.?),
    };
}

fn unreadModes(io: Io, file: Io.File) !void {
    try unread(io, file, false);
    try unread(io, file, true);
}

/// Reads a little every few milliseconds until the stream ends.
fn trickle(io: Io, stream: net.Stream) !void {
    var buffer: [4096]u8 = undefined;
    var reader = stream.reader(io, &buffer);
    while (true) {
        const got = reader.interface.peekGreedy(1) catch return;
        reader.interface.toss(got.len);
        try io.sleep(.fromMilliseconds(5), .awake);
    }
}

fn slow(io: Io, file: Io.File) !void {
    var s: Sending = try .open(io, false);
    defer s.close(io);
    var reading = try io.concurrent(trickle, .{ io, s.server });
    defer reading.cancel(io) catch {};
    var watch: reactor.net.Deadlines.Watch = .init(s.client.socket.handle);
    try testing.expectError(error.Timeout, sendUntil(io, &watch, file, in(io, 60)));
}

fn whole(io: Io, file: Io.File) !void {
    var s: Sending = try .open(io, false);
    defer s.close(io);
    var reading = try io.concurrent(drain, .{ io, s.server, "head" });
    defer reading.cancel(io) catch {};
    var watch: reactor.net.Deadlines.Watch = .init(s.client.socket.handle);
    try testing.expectError(error.EndOfStream, sendUntil(io, &watch, file, in(io, 60_000)));
    try s.client.shutdown(io, .send);
    try reading.await(io);
}

/// A socket with room, and a deadline that has passed, on each clock a
/// deadline may be of: nothing is sent.
fn late(io: Io, file: Io.File) !void {
    for ([_]Io.Clock{ .awake, .real, .boot }) |clock| for (0..8) |_| {
        var s: Sending = try .open(io, false);
        defer s.close(io);
        var watch: reactor.net.Deadlines.Watch = .init(s.client.socket.handle);
        var file_reader = file.reader(io, &.{});
        const passed: Io.Clock.Timestamp = .{ .clock = clock, .raw = clock.now(io).addDuration(.fromMilliseconds(-1)) };
        try testing.expectError(error.Timeout, reactor.net.Deadlines.sendFile(io, &watch, "", &file_reader, .unlimited, passed));
        try testing.expectEqual(@as(u64, 0), file_reader.pos);
    };
}

/// `run` on a task of a runtime on each backend, and with `outside` on a
/// thread of its own too, which runs none of its tasks (this one, which made
/// the runtime, is its root).
fn onEach(run: *const fn (Io, Io.File) anyerror!void, outside: bool) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try makeFile(testing.io, tmp.dir);
    defer file.close(testing.io);
    for (backends) |options| {
        var r: reactor.Runtime = undefined;
        r.init(testing.allocator, options) catch |err| switch (err) {
            error.BackendUnavailable => continue,
            else => return err,
        };
        defer r.deinit();
        var task = try r.io().concurrent(call, .{ run, r.io(), file });
        try task.await(r.io());
        if (!outside) continue;
        var away: Away = .{ .run = run, .io = r.io(), .file = file };
        const thread = try std.Thread.spawn(.{}, Away.call, .{&away});
        // The root waits in the runtime, whose tasks go on meanwhile.
        away.done.waitUncancelable(r.io());
        thread.join();
        try away.outcome;
    }
}

/// A run on a thread outside the runtime.
const Away = struct {
    run: *const fn (Io, Io.File) anyerror!void,
    io: Io,
    file: Io.File,
    done: Io.Event = .unset,
    outcome: anyerror!void = error.NotRun,

    fn call(a: *Away) void {
        a.outcome = if (Scheduler.current() != null) error.OnATask else a.run(a.io, a.file);
        a.done.set(a.io);
    }
};

fn call(run: *const fn (Io, Io.File) anyerror!void, io: Io, file: Io.File) anyerror!void {
    return run(io, file);
}

test "a file sent under a deadline ends at it when the peer reads nothing" {
    if (!sendfile.supported or !supported) return error.SkipZigTest;
    try onEach(unreadModes, true);
}

test "a file sent under a deadline ends at it when the peer reads too slowly" {
    if (!sendfile.supported or !supported) return error.SkipZigTest;
    try onEach(slow, false);
}

test "a file sent under a deadline arrives whole behind its header" {
    if (!sendfile.supported or !supported) return error.SkipZigTest;
    try onEach(whole, false);
}

test "a file sent under a deadline that has passed sends nothing" {
    if (!sendfile.supported or !supported) return error.SkipZigTest;
    try onEach(late, true);
}

test "a file is not sent by the kernel under a deadline off a runtime" {
    if (!sendfile.supported) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try makeFile(io, tmp.dir);
    defer file.close(io);
    var s: Sending = try .open(io, true);
    defer s.close(io);
    var watch: reactor.net.Deadlines.Watch = .init(s.client.socket.handle);
    var file_reader = file.reader(io, &.{});
    try testing.expectError(error.Unimplemented, reactor.net.Deadlines.sendFile(io, &watch, "", &file_reader, .unlimited, in(io, 1000)));
    try testing.expect(!watch.fired.raised(.acquire));
}
