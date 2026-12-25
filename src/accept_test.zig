//! Listener lifetime and bounded accept-ahead requests on a real ring.
const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Runtime = @import("Runtime.zig");
const Uring = @import("backend/Uring.zig");
const Accept = @import("backend/uring/Accept.zig");
const Loop = @import("Loop.zig");
const op = @import("backend/op.zig");

const Harness = struct {
    sqe: std.os.linux.io_uring_sqe = undefined,
    submissions: usize = 0,
    completed: usize = 0,
    /// The ring's table has no room for another accept.
    crowded: bool = false,
    pub fn entry(h: *Harness) *std.os.linux.io_uring_sqe {
        h.submissions += 1;
        return &h.sqe;
    }
    pub fn requestCancel(h: *Harness, data: u64) void {
        h.entry().prep_cancel(data, 0);
    }
    pub fn submitSingleAccept(h: *Harness, _: *op.Op) void {
        h.submissions += 1;
    }
    pub fn complete(h: *Harness, _: *op.Op) void {
        h.completed += 1;
    }
    pub const Key = Uring.Key;
    /// Every accept slot under one key: no completion here is looked up.
    pub fn register(h: *Harness, tag: Uring.Tag, _: Uring.Target) ?u64 {
        if (h.crowded) return null;
        return @bitCast(Key{ .tag = tag, .generation = 1 });
    }
};

test "accept-ahead listener cancellation releases its task before the listener record" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var table = try Accept.init(testing.allocator, 2, true);
    defer table.deinit(testing.allocator);
    var h: Harness = .{};
    var a: op.Op = .{ .kind = .{ .accept = 17 } };
    var b: op.Op = .{ .kind = .{ .accept = 17 } };
    try testing.expect(table.submit(&h, &a));
    try testing.expect(table.submit(&h, &b));
    try testing.expectEqual(@as(usize, 1), h.submissions);
    try testing.expect(table.cancel(&a));
    try testing.expect(table.deliver(&h));
    try testing.expectEqual(@as(usize, 1), h.completed);
    try testing.expectError(error.Canceled, a.result.accept);
    table.close(&h, 17);
    const record = &table.records[1];
    try testing.expect(record.closing);
    const cqe: std.os.linux.io_uring_cqe = .{ .user_data = 0, .res = -@as(i32, @backingInt(std.os.linux.E.CANCELED)), .flags = 0 };
    for (&record.slots) |*slot| if (slot.active) table.complete(&h, slot, cqe, &h);
    try testing.expectEqual(@as(usize, 2), h.completed);
    try testing.expectError(error.SocketNotListening, b.result.accept);
    try testing.expectEqual(@as(i32, -1), record.fd);
}

fn failedWith(e: std.os.linux.E) std.os.linux.io_uring_cqe {
    return .{ .user_data = 0, .res = -@as(i32, @backingInt(e)), .flags = 0 };
}

test "an accept made after one failed is armed afresh while those armed before still wait" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var table = try Accept.init(testing.allocator, 2, true);
    defer table.deinit(testing.allocator);
    var h: Harness = .{};
    var waiting: [4]op.Op = @splat(.{ .kind = .{ .accept = 17 } });
    try testing.expect(table.submit(&h, &waiting[0]));
    // Bursts have had it arm as many as it may.
    const record = &table.records[1];
    record.ahead = Accept.bound;
    try testing.expect(table.submit(&h, &waiting[1]));
    try testing.expectEqual(@as(usize, Accept.bound), h.submissions);
    table.complete(&h, &record.slots[0], failedWith(.MFILE), &h);
    try testing.expectEqual(@as(usize, 2), h.completed);
    for (waiting[0..2]) |*o| try testing.expectError(error.ProcessFdQuotaExceeded, o.result.accept);
    // Nothing waits: nothing is tried again unasked.
    try testing.expectEqual(@as(usize, Accept.bound), h.submissions);
    // Seven are armed yet, and the connection the failure left in the
    // backlog wakes none of them.
    try testing.expect(table.submit(&h, &waiting[2]));
    try testing.expectEqual(@as(usize, Accept.bound + 1), h.submissions);
    try testing.expect(table.submit(&h, &waiting[3]));
    // The first to come serves one waiter, and accepts stay armed for the
    // other. No connection is made: its number is only passed on.
    table.complete(&h, &record.slots[1], .{ .user_data = 0, .res = 1000, .flags = 0 }, &h);
    try testing.expectEqual(@as(usize, 3), h.completed);
    try testing.expectEqual(@as(i32, 1000), (try waiting[2].result.accept).handle);
    try testing.expectEqual(@as(usize, Accept.bound), record.pending);
    table.close(&h, 17);
    for (&record.slots) |*slot| if (slot.active) table.complete(&h, slot, failedWith(.CANCELED), &h);
    try testing.expectEqual(@as(usize, 4), h.completed);
    try testing.expectError(error.SocketNotListening, waiting[3].result.accept);
    try testing.expectEqual(@as(i32, -1), record.fd);
}

test "closing a listener ends the accept waiting on it when its armed one took a connection" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    var table = try Accept.init(testing.allocator, 2, true);
    defer table.deinit(testing.allocator);
    var h: Harness = .{};
    var a: op.Op = .{ .kind = .{ .accept = 17 } };
    try testing.expect(table.submit(&h, &a));
    table.close(&h, 17);
    const taken = linux.eventfd(0, linux.EFD.CLOEXEC);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(taken));
    table.complete(&h, &table.records[1].slots[0], .{ .user_data = 0, .res = @intCast(taken), .flags = 0 }, &h);
    try testing.expectEqual(@as(usize, 1), h.completed);
    try testing.expectError(error.SocketNotListening, a.result.accept);
    try testing.expectEqual(@as(i32, -1), table.records[1].fd);
}

test "an accept no slot can be armed for is refused, not left waiting" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var table = try Accept.init(testing.allocator, 2, true);
    defer table.deinit(testing.allocator);
    var h: Harness = .{ .crowded = true };
    var o: op.Op = .{ .kind = .{ .accept = 17 } };
    try testing.expect(!table.submit(&h, &o));
    try testing.expectEqual(@as(i32, -1), table.records[1].fd);
    // With room it is taken.
    h.crowded = false;
    try testing.expect(table.submit(&h, &o));
    try testing.expectEqual(@as(usize, 1), h.submissions);
    table.close(&h, 17);
    table.complete(&h, &table.records[1].slots[0], failedWith(.CANCELED), &h);
    try testing.expectError(error.SocketNotListening, o.result.accept);
}

/// A ring under pressure: an armed accept's completion comes as another's
/// entry is taken.
const Pressed = struct {
    ring: Harness = .{},
    table: *Accept,
    due: ?*Accept.Slot = null,

    pub const Key = Uring.Key;

    pub fn entry(p: *Pressed) *std.os.linux.io_uring_sqe {
        if (p.due) |slot| {
            p.due = null;
            p.table.complete(p, slot, .{ .user_data = 0, .res = 1000, .flags = 0 }, &p.ring);
        }
        return p.ring.entry();
    }

    pub fn requestCancel(p: *Pressed, data: u64) void {
        p.entry().prep_cancel(data, 0);
    }

    pub fn register(p: *Pressed, tag: Uring.Tag, target: Uring.Target) ?u64 {
        return p.ring.register(tag, target);
    }
};

test "a completion that comes as a listener arms leaves no more armed than it asked for" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var table = try Accept.init(testing.allocator, 2, true);
    defer table.deinit(testing.allocator);
    var p: Pressed = .{ .table = &table };
    var a: op.Op = .{ .kind = .{ .accept = 17 } };
    var b: op.Op = .{ .kind = .{ .accept = 17 } };
    try testing.expect(table.submit(&p, &a));
    const record = &table.records[1];
    record.ahead = 2;
    // The first accept takes a connection as the second's request is made.
    // Its number is only passed on.
    p.due = &record.slots[0];
    try testing.expect(table.submit(&p, &b));
    try testing.expectEqual(@as(usize, 1), p.ring.completed);
    try testing.expectEqual(@as(i32, 1000), (try a.result.accept).handle);
    try testing.expectEqual(@as(usize, 2), record.pending);
    table.close(&p, 17);
    for (&record.slots) |*slot| if (slot.active) table.complete(&p, slot, failedWith(.CANCELED), &p.ring);
    try testing.expectError(error.SocketNotListening, b.result.accept);
    try testing.expectEqual(@as(i32, -1), record.fd);
}

/// A sink that accepts again as an accept completes, as a callback may.
const Again = struct {
    table: *Accept,
    ring: *Harness,
    completed: usize = 0,

    pub fn complete(s: *Again, o: *op.Op) void {
        s.completed += 1;
        // Bounded, so a failure given to its own retry ends the test.
        if (s.completed < 4) _ = s.table.submit(s.ring, o);
    }
};

test "an accept made again from its own failure is tried, not failed with it" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var table = try Accept.init(testing.allocator, 2, true);
    defer table.deinit(testing.allocator);
    var h: Harness = .{};
    var o: op.Op = .{ .kind = .{ .accept = 17 } };
    try testing.expect(table.submit(&h, &o));
    var again: Again = .{ .table = &table, .ring = &h };
    table.complete(&h, &table.records[1].slots[0], failedWith(.MFILE), &again);
    try testing.expectEqual(@as(usize, 1), again.completed);
    try testing.expectEqual(@as(usize, 2), h.submissions);
    table.close(&h, 17);
    table.complete(&h, &table.records[1].slots[0], failedWith(.CANCELED), &h);
    try testing.expectError(error.SocketNotListening, o.result.accept);
}

test "an accept a cancel ended is work for a host's next run" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var server = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(testing.io, .{});
    defer server.deinit(testing.io);
    var l: Loop = undefined;
    l.init(testing.allocator, .{ .backend = .io_uring }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => |e| return e,
    };
    defer l.deinit();
    var o: Loop.Op = .{ .backend = .{ .kind = .{ .accept = server.socket.handle } } };
    try l.submit(&o);
    try testing.expectEqual(@as(u32, 0), try l.run(.nowait));
    l.cancel(&o);
    // The kernel holds the listener's request yet: no event of its own
    // tells the host.
    const due = l.nextTimeout();
    try testing.expectEqual(@as(u32, 1), try l.run(.nowait));
    var out: [1]*Loop.Op = undefined;
    try testing.expectError(error.Canceled, l.reap(&out)[0].backend.result.accept);
    try testing.expectEqual(@as(?Io.Duration, .zero), due);
}

fn accept(io: Io, server: *Io.net.Server) !Io.net.Stream {
    return server.accept(io);
}

test "closing one listener keeps a colliding listener reachable" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var table = try Accept.init(testing.allocator, 2, true);
    defer table.deinit(testing.allocator);
    var h: Harness = .{};
    var a: op.Op = .{ .kind = .{ .accept = 17 } };
    var b: op.Op = .{ .kind = .{ .accept = 19 } };
    try testing.expect(table.submit(&h, &a));
    try testing.expect(table.submit(&h, &b));
    table.close(&h, 17);
    const cqe: std.os.linux.io_uring_cqe = .{ .user_data = 0, .res = -@as(i32, @backingInt(std.os.linux.E.CANCELED)), .flags = 0 };
    table.complete(&h, &table.records[1].slots[0], cqe, &h);
    try testing.expect(table.contains(19));
    try testing.expect(table.cancel(&b));
    _ = table.deliver(&h);
    try testing.expectError(error.Canceled, b.result.accept);
    table.close(&h, 19);
    table.complete(&h, &table.records[0].slots[0], cqe, &h);
}

test "a ring keeps at most eight accepted sockets between accepts" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var runtime: Runtime = undefined;
    runtime.init(testing.allocator, .{ .backend = .io_uring, .workers = 0, .max_tasks = 32, .stack_size = .fromRaw(256 << 10) }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer runtime.deinit();
    const io = runtime.io();
    var server = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var first = try io.concurrent(accept, .{ io, &server });
    var first_live = true;
    defer if (first_live) {
        if (first.cancel(io)) |stream| stream.close(io) else |_| {}
    };
    try io.sleep(.fromMilliseconds(1), .awake);
    var clients: [9]Io.net.Stream = undefined;
    var made: usize = 0;
    defer for (clients[0..made]) |stream| stream.close(io);
    for (&clients) |*stream| {
        stream.* = try server.socket.address.connect(io, .{ .mode = .stream });
        made += 1;
    }
    const outcome = first.await(io);
    first_live = false;
    const taken = try outcome;
    defer taken.close(io);
    try io.sleep(.fromMilliseconds(1), .awake);
    const table = &runtime.core.processors[0].loop.backend.io_uring.accepts;
    try testing.expect(table.enabled);
    const listener = for (table.records) |*record| {
        if (record.fd == server.socket.handle) break record;
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, Accept.bound), listener.count);
    for (0..8) |_| {
        const stream = try server.accept(io);
        stream.close(io);
    }
}

test "accepting a burst keeps every connected peer" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    const perform = @import("ops/perform.zig");
    const Scheduler = @import("Scheduler.zig");
    var runtime: Runtime = undefined;
    runtime.init(testing.allocator, .{ .backend = .io_uring, .workers = 0, .max_tasks = 32, .stack_size = .fromRaw(256 << 10) }) catch |err| switch (err) {
        error.BackendUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer runtime.deinit();
    const io = runtime.io();
    var server = try (Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var first = try io.concurrent(accept, .{ io, &server });
    defer if (first.cancel(io)) |stream| stream.close(io) else |_| {};
    runtime.run(.nowait);
    var clients: [32]Io.net.Stream = undefined;
    var made: usize = 0;
    defer for (clients[0..made]) |stream| stream.close(testing.io);
    // Queue the entire burst before this ring is driven again.
    for (&clients) |*stream| {
        stream.* = try server.socket.address.connect(testing.io, .{ .mode = .stream });
        made += 1;
    }
    const accepted = try first.await(io);
    accepted.close(io);
    for (1..clients.len) |_| {
        var o: Loop.Op = .{ .backend = .{ .kind = .{ .accept = server.socket.handle } } };
        try perform.run(&o, .{ .deadline = perform.deadline(Scheduler.processor().?, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(100) } }) });
        const socket = try o.backend.result.accept;
        socket.close(io);
    }
}

test "a reserved listener slot survives an earlier slot being released" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var table = try Accept.init(testing.allocator, 2, true);
    defer table.deinit(testing.allocator);
    table.records[0].fd = 4;
    table.descriptors[0].store(.of(4), .release);
    try testing.expect(table.reserve(6));
    table.reset(&table.records[0]);
    var h: Harness = .{};
    var o: op.Op = .{ .kind = .{ .accept = 6 } };
    try testing.expect(table.submit(&h, &o));
    try testing.expectEqual(@as(i32, 6), table.records[1].fd);
    try testing.expect(table.cancel(&o));
    _ = table.deliver(&h);
    table.close(&h, 6);
    const cqe: std.os.linux.io_uring_cqe = .{ .user_data = 0, .res = -@as(i32, @backingInt(std.os.linux.E.CANCELED)), .flags = 0 };
    table.complete(&h, &table.records[1].slots[0], cqe, &h);
}

test "closing a listener before its first submit releases its reservation" {
    if (builtin.target.os.tag != .linux) return error.SkipZigTest;
    var table = try Accept.init(testing.allocator, 2, true);
    defer table.deinit(testing.allocator);
    var h: Harness = .{};
    try testing.expect(table.reserve(17));
    try testing.expect(table.contains(17));
    table.close(&h, 17);
    try testing.expect(!table.contains(17));
    try testing.expect(table.reserve(19));
    try testing.expect(table.reserve(21));
}
