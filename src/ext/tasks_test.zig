const std = @import("std");
const testing = std.testing;
const reactor = @import("../reactor.zig");
const Scheduler = @import("../Scheduler.zig");
const Driver = @import("../testing/Driver.zig");

fn stackSize() usize {
    const t = Scheduler.current().?;
    const p = Scheduler.processor().?;
    return p.scheduler.stackOf(t).size().raw();
}

test "per-task sizes use init-reserved classes, remain bounded, and recycle" {
    var d: Driver = undefined;
    try d.init(testing.allocator, 0, .{ .max_tasks = 4, .stack_classes = &.{ .{ .size = .fromRaw(64 << 10), .count = 2 }, .{ .size = .fromRaw(2 << 20), .count = 1 } }, .offload = .none });
    defer d.deinit();
    const io = d.io();
    var small = try reactor.concurrent(io, stackSize, .{}, .{ .stack_size = .fromRaw(64 << 10) });
    var large = try reactor.concurrent(io, stackSize, .{}, .{ .stack_size = .fromRaw(2 << 20) });
    try testing.expectError(error.ConcurrencyUnavailable, reactor.concurrent(io, stackSize, .{}, .{ .stack_size = .fromRaw(4 << 20) }));
    try testing.expectEqual(@as(usize, 64 << 10), small.await(io));
    try testing.expectEqual(@as(usize, 2 << 20), large.await(io));
    var recycled = try reactor.concurrent(io, stackSize, .{}, .{ .stack_size = .fromRaw(2 << 20) });
    try testing.expectEqual(@as(usize, 2 << 20), recycled.await(io));
}

fn record(order: *[11]u8, used: *usize, value: u8) void {
    order[used.*] = value;
    used.* += 1;
}

test "latency tasks run ahead while normal work gets a turn after eight" {
    var d: Driver = undefined;
    try d.init(testing.allocator, 1, .{ .max_tasks = 16, .offload = .none });
    defer d.deinit();
    const io = d.io();
    var order: [11]u8 = undefined;
    var used: usize = 0;
    var normal = try io.concurrent(record, .{ &order, &used, @as(u8, 0) });
    var high: [10]std.Io.Future(void) = undefined;
    for (&high) |*future| future.* = try reactor.concurrent(io, record, .{ &order, &used, @as(u8, 1) }, .{ .priority = .latency });
    normal.await(io);
    for (&high) |*future| future.await(io);
    try testing.expectEqual(@as(usize, 11), used);
    try testing.expectEqualSlices(u8, &.{ 1, 1, 1, 1, 1, 1, 1, 1, 0, 1, 1 }, &order);
}

test "injected latency tasks give globally queued normal work a turn after eight" {
    var driver: Driver = undefined;
    try driver.init(testing.allocator, 2, .{ .max_tasks = 16, .offload = .none });
    defer driver.deinit();
    // Exercise the global queue deterministically, driven only by the home loop.
    driver.runtime.core.scheduler.scheduling = .stealing;
    const runtime = &driver.runtime;
    const Context = struct {
        const Self = @This();
        io: std.Io,
        order: [11]u8 = undefined,
        used: usize = 0,
        normal: std.Io.Future(void) = undefined,
        high: [10]std.Io.Future(void) = undefined,
        failed: bool = false,

        fn enqueue(c: *Self) void {
            c.normal = c.io.concurrent(record, .{ &c.order, &c.used, @as(u8, 0) }) catch {
                c.failed = true;
                return;
            };
            for (&c.high) |*future| future.* = reactor.concurrent(c.io, record, .{ &c.order, &c.used, @as(u8, 1) }, .{ .priority = .latency }) catch {
                c.failed = true;
                return;
            };
        }
    };
    var c: Context = .{ .io = runtime.io() };
    // Enqueue outside every scheduler before the host drives its started loop.
    const thread = try std.Thread.spawn(.{}, Context.enqueue, .{&c});
    thread.join();
    try testing.expect(!c.failed);
    c.normal.await(c.io);
    for (&c.high) |*future| future.await(c.io);
    try testing.expectEqual(@as(usize, 11), c.used);
    try testing.expectEqualSlices(u8, &.{ 1, 1, 1, 1, 1, 1, 1, 1, 0, 1, 1 }, &c.order);
}

test "foreign Io refuses options it cannot honor and supports defaults" {
    try testing.expectError(error.ConcurrencyUnavailable, reactor.concurrent(testing.io, record, undefined, .{ .stack_size = .fromRaw(1024) }));
    try testing.expectError(error.ConcurrencyUnavailable, reactor.concurrent(testing.io, record, undefined, .{ .home_thread = true }));
    var order: [11]u8 = undefined;
    var used: usize = 0;
    var future = try reactor.concurrent(testing.io, record, .{ &order, &used, @as(u8, 7) }, .{});
    future.await(testing.io);
    try testing.expectEqual(@as(u8, 7), order[0]);
}
